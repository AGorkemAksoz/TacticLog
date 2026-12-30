// Highlightly fallback integration tests.
//
//   cd supabase/functions && npx -y -q deno test --no-check --allow-env \
//     football/fallback.test.ts
//
// Three layers: pure policy decisions (fallback.ts), HL → API-Football
// normalization of the real payloads captured during the spike
// (fixtures_captures.json), and end-to-end handler runs against a scripted
// two-upstream fetch (AF first, fallback rules, pinned routing, guards).

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

import { handleFootballRequest } from "../_shared/handler.ts";
import type { FunctionConfig, FunctionDeps, KVStore, ProviderRequest, RateLimiter } from "../_shared/types.ts";
import type { ProviderOutcome } from "../_shared/provider.ts";
import {
  afWindowDates,
  hlLeagueTargets,
  localDayBounds,
  shouldFallbackToHighlightly,
  shouldSkipAPIFootball,
  utcDatesForLocalDay,
} from "../_shared/fallback.ts";
import { hlEventToAF, hlFixturesForLocalDay, hlLineupsToAF, hlStatusToAF } from "../_shared/highlightly.ts";

// ---------------------------------------------------------------------------
// Fixtures and doubles (same shape as handler.test.ts, two routable upstreams)
// ---------------------------------------------------------------------------

const captured = JSON.parse(readFileSync(new URL("./fixtures_captures.json", import.meta.url), "utf8"));

let clock = 1_798_536_000_000; // 2026-12-29T09:20:00Z — inside AF free window
const JWT_SECRET = "test-jwt-secret-not-a-real-one";

class MemoryStore implements KVStore {
  entries = new Map<string, { value: unknown; expiresAtMs: number }>();
  nowMs = 0;

  async get(key: string) {
    const hit = this.entries.get(key);
    if (hit === undefined) return null;
    if (hit.expiresAtMs <= this.nowMs) {
      this.entries.delete(key);
      return null;
    }
    return hit;
  }

  async set(key: string, value: unknown, ttlSeconds: number) {
    this.entries.set(key, { value, expiresAtMs: this.nowMs + ttlSeconds * 1000 });
  }
}

class MemoryRateLimiter implements RateLimiter {
  windows = new Map<string, number>();
  constructor(private nowRef: () => number) {}

  async consume(bucket: string, maxCalls: number, windowSeconds: number) {
    const key = `${bucket}:${Math.floor(this.nowRef() / 1000 / windowSeconds)}`;
    const calls = (this.windows.get(key) ?? 0) + 1;
    this.windows.set(key, calls);
    return { allowed: calls <= maxCalls, remaining: Math.max(maxCalls - calls, 0), retryAfterSeconds: 0 };
  }
}

async function makeToken(): Promise<string> {
  const b64 = (bytes: Uint8Array) =>
    btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const encode = (obj: unknown) => b64(new TextEncoder().encode(JSON.stringify(obj)));
  const header = encode({ alg: "HS256", typ: "JWT" });
  const payload = encode({
    sub: "00000000-0000-4000-8000-00000000000a",
    role: "authenticated",
    is_anonymous: true,
    exp: Math.floor(clock / 1000) + 7 * 24 * 3600,
  });
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(JWT_SECRET),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = b64(new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${header}.${payload}`))));
  return `${header}.${payload}.${sig}`;
}

interface UpstreamCall {
  url: URL;
  key: string | null;
}

interface HarnessOptions {
  af?: (url: URL) => { status: number; body: unknown; headers?: Record<string, string> };
  hl?: (url: URL) => { status: number; body: unknown; headers?: Record<string, string> };
  highlightlyApiKey?: string;
}

function harness(options: HarnessOptions = {}) {
  clock = 1_798_536_000_000;
  const calls: UpstreamCall[] = [];
  const store = new MemoryStore();
  store.nowMs = clock;
  const fetchImpl = async (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
    const url = new URL(String(input));
    const headers = (init?.headers ?? {}) as Record<string, string>;
    calls.push({ url, key: headers["x-apisports-key"] ?? headers["x-rapidapi-key"] ?? null });
    const spec = url.host.includes("api-sports")
      ? options.af?.(url) ?? { status: 200, body: afEnvelope([]) }
      : options.hl?.(url) ?? { status: 200, body: { data: [], pagination: null } };
    return new Response(JSON.stringify(spec.body), {
      status: spec.status,
      headers: { "content-type": "application/json", "x-ratelimit-requests-remaining": "50", "x-ratelimit-requests-limit": "100", ...(spec.headers ?? {}) },
    });
  };
  const config: FunctionConfig = {
    providerApiKey: "SECRET-KEY-123",
    highlightlyApiKey: options.highlightlyApiKey ?? "HL-KEY-123",
    jwtKeys: { jwks: [], legacySecret: JWT_SECRET },
    userRateLimit: { calls: 30, windowSeconds: 60 },
    quotaGuardRemaining: 3,
    providerCooldownSeconds: 60,
    staleGraceSeconds: 3600,
    ttlOverrides: {},
    providerTimeoutMs: 8000,
  };
  const deps: FunctionDeps = {
    fetch: fetchImpl,
    cache: store,
    rateLimiter: new MemoryRateLimiter(() => clock),
    config,
    now: () => clock,
    log: () => {},
  };
  const invoke = async (operation: string, params: Record<string, unknown> = {}) => {
    const token = await makeToken();
    const res = await handleFootballRequest(
      new Request("https://example.functions.supabase.co/football", {
        method: "POST",
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: JSON.stringify({ operation, params }),
      }),
      deps,
    );
    const json = res.status === 204 ? null : await res.json();
    return { res, json };
  };
  const advance = (seconds: number) => {
    clock += seconds * 1000;
    store.nowMs = clock;
  };
  const countHL = () => calls.filter((c) => c.url.host.includes("highlightly")).length;
  return { deps, store, config, invoke, advance, calls, countHL };
}

function afEnvelope(response: unknown, extra: Record<string, unknown> = {}) {
  return { errors: [], results: Array.isArray(response) ? response.length : 1, paging: { current: 1, total: 1 }, response, ...extra };
}

/** HL `{data, pagination}` success payload with quota headers implied. */
function hlBody(data: unknown, pagination: unknown = null) {
  return { status: 200, body: { data, pagination } };
}

const hlFixture = (id: number, isoDate: string, description = "Not started") => ({
  id,
  round: "Regular Season - 17",
  date: isoDate,
  state: { clock: null, score: { current: null, penalties: null }, description },
  homeTeam: { id: 541, logo: "h.png", name: "Galatasaray" },
  awayTeam: { id: 504, logo: "a.png", name: "Fenerbahce" },
  league: { id: 173537, logo: "l.png", name: "Super Lig", season: 2026 },
});

// AF answers plan-window rejections as HTTP 200 with a populated errors map.
const afWindowError = { status: 200, body: { errors: { requests: "Free plans do not have access to this date, try from 2026-12-28 to 2026-12-30." }, results: 0, response: [] } };

/** Route stub answering the season cache's paged `/matches?leagueId&season`
 *  requests with provable pagination (a `limit`-sized window over the list). */
function hlSeasonStub(allFixtures: unknown[], pageSize = 100) {
  return (url: URL) => {
    const offset = Number(url.searchParams.get("offset") ?? "0");
    return hlBody(allFixtures.slice(offset, offset + pageSize), { totalCount: allFixtures.length, offset, limit: pageSize });
  };
}

// ---------------------------------------------------------------------------
// Pure policy: shouldFallbackToHighlightly / shouldSkipAPIFootball
// ---------------------------------------------------------------------------

const fixtureRequest = (overrides: Partial<ProviderRequest> = {}): ProviderRequest => ({
  operation: "fixtures",
  path: "/fixtures",
  params: { date: "2027-01-02", timezone: "Europe/Istanbul" },
  cacheKey: "k",
  providerRoute: "auto",
  ...overrides,
});

test("fallback policy: empty AF list eligible, non-empty not", () => {
  const config = { highlightlyApiKey: "hl" } as FunctionConfig;
  const empty: ProviderOutcome = { ok: true, response: [], paging: null, quota: null };
  assert.equal(shouldFallbackToHighlightly(fixtureRequest(), config, empty), true);
  const filled: ProviderOutcome = { ok: true, response: [{ fixture: { id: 1 } }], paging: null, quota: null };
  assert.equal(shouldFallbackToHighlightly(fixtureRequest(), config, filled), false);
});

test("fallback policy: window/quota/timeout/429/5xx eligible; 400/401/403 not", () => {
  const config = { highlightlyApiKey: "hl" } as FunctionConfig;
  const eligible: ProviderOutcome[] = [
    { ok: false, kind: "error", message: "plan window", httpStatus: 477, quota: null },
    { ok: false, kind: "quota", message: "exhausted", quota: null },
    { ok: false, kind: "timeout", message: "slow", quota: null },
    { ok: false, kind: "rate_limited", message: "429", httpStatus: 429, quota: null },
    { ok: false, kind: "error", message: "unreachable", quota: null },
  ];
  for (const outcome of eligible) assert.equal(shouldFallbackToHighlightly(fixtureRequest(), config, outcome), true, outcome.kind);
  for (const status of [400, 401, 403]) {
    const outcome: ProviderOutcome = { ok: false, kind: "error", message: `HTTP ${status}`, httpStatus: status, quota: null };
    assert.equal(shouldFallbackToHighlightly(fixtureRequest(), config, outcome), false, `HTTP ${status}`);
  }
});

test("fallback policy: no key, pinned route, unmapped league, date-less stay AF-only", () => {
  const hl = { highlightlyApiKey: "hl" } as FunctionConfig;
  assert.equal(shouldFallbackToHighlightly(fixtureRequest(), { highlightlyApiKey: "" } as FunctionConfig, { ok: true, response: [], paging: null, quota: null }), false);
  assert.equal(shouldFallbackToHighlightly(fixtureRequest({ providerRoute: "highlightly" }), hl, { ok: true, response: [], paging: null, quota: null }), false);
  assert.equal(shouldFallbackToHighlightly(fixtureRequest({ params: { date: "2027-01-02", league: "135" } }), hl, { ok: true, response: [], paging: null, quota: null }), false);
  assert.equal(shouldFallbackToHighlightly(fixtureRequest({ params: { live: "all" } }), hl, { ok: true, response: [], paging: null, quota: null }), false);
  assert.equal(shouldFallbackToHighlightly(fixtureRequest({ operation: "events", params: { fixture: "5" } }), hl, { ok: true, response: [], paging: null, quota: null }), false);
});

test("league targets follow the verified AF↔HL mapping", () => {
  assert.deepEqual(hlLeagueTargets(fixtureRequest({ params: { date: "2027-01-02", league: "39" } })), [39]);
  assert.equal(hlLeagueTargets(fixtureRequest())?.length, 3);
  assert.deepEqual(hlLeagueTargets(fixtureRequest({ params: { date: "2027-01-02", league: "135" } })), []);
});

test("AF window dates and deterministic outside-date skip", () => {
  assert.deepEqual(afWindowDates(clock), ["2026-12-28", "2026-12-29", "2026-12-30"]);
  const hl = { highlightlyApiKey: "hl", providerApiKey: "af" } as FunctionConfig;
  assert.equal(shouldSkipAPIFootball(fixtureRequest({ params: { date: "2027-01-02" } }), hl, clock), true);
  assert.equal(shouldSkipAPIFootball(fixtureRequest({ params: { date: "2026-12-29" } }), hl, clock), false);
  assert.equal(shouldSkipAPIFootball(fixtureRequest({ params: { date: "2027-01-02", league: "135" } }), hl, clock), false); // unmapped league: AF still answers
  assert.equal(shouldSkipAPIFootball(fixtureRequest({ params: { date: "2027-01-02" } }), { ...hl, highlightlyApiKey: "" }, clock), false);
});

test("Istanbul day spans two UTC dates; UTC day spans one", () => {
  assert.deepEqual(utcDatesForLocalDay("2027-01-02", "Europe/Istanbul"), ["2027-01-01", "2027-01-02"]);
  assert.deepEqual(utcDatesForLocalDay("2027-01-02", "UTC"), ["2027-01-02"]);
  const bounds = localDayBounds("2027-01-02", "Europe/Istanbul");
  assert.equal(new Date(bounds.startMs).toISOString(), "2027-01-01T21:00:00.000Z");
  assert.equal(new Date(bounds.endMs).toISOString(), "2027-01-02T21:00:00.000Z");
});

// ---------------------------------------------------------------------------
// Normalizers against the captured HL payloads
// ---------------------------------------------------------------------------

test("HL status descriptions map to AF status codes", () => {
  assert.equal(hlStatusToAF({ description: "Not started" }).short, "NS");
  assert.equal(hlStatusToAF({ description: "Finished", clock: 90 }).short, "FT");
  assert.equal(hlStatusToAF({ description: "Halftime", clock: 45 }).short, "HT");
  assert.equal(hlStatusToAF({ description: "First Half", clock: 23 }).short, "1H");
  assert.equal(hlStatusToAF({ description: "Second Half", clock: 78 }).short, "2H");
  assert.equal(hlStatusToAF({ description: "Postponed" }).short, "POSTP");
  assert.equal(hlStatusToAF({ description: "Cancelled" }).short, "CANC");
  assert.equal(hlStatusToAF({ description: "Abandoned", clock: 70 }).short, "ABD");

  // Knockout-phase states: AF has dedicated codes and the iOS mapper
  // classifies each one (ET/BT/P/INT live, PEN finished). Guessing them
  // as 1H/2H/NS loses the shootout clock and mis-stamps finished matches.
  assert.equal(hlStatusToAF({ description: "Extra time", clock: 95 }).short, "ET");
  assert.equal(hlStatusToAF({ description: "Break time", clock: 90 }).short, "BT");
  assert.equal(hlStatusToAF({ description: "Penalties", clock: 120 }).short, "P");
  assert.equal(hlStatusToAF({ description: "Interrupted", clock: 67 }).short, "INT");
  assert.equal(hlStatusToAF({ description: "In progress", clock: 12 }).short, "LIVE");
});

test("hlStatusToAF logs unrecognized descriptions instead of guessing", () => {
  const logged: string[] = [];
  // An unknown label with a live clock still rides the clock heuristic —
  // but loudly, so a new HL state surfaces in proxy logs, not silently.
  assert.equal(hlStatusToAF({ description: "Warm-up", clock: 1 }, (d) => logged.push(d)).short, "LIVE");
  assert.deepEqual(logged, ["Warm-up"]);
  // Recognized and empty descriptions never spam the log.
  hlStatusToAF({ description: "Second Half", clock: 60 }, (d) => logged.push(d));
  hlStatusToAF({ description: null }, (d) => logged.push(d));
  assert.deepEqual(logged, ["Warm-up"]);
});

test("captured HL events normalize with stoppage time and team refs", () => {
  const goal = hlEventToAF({ time: "90+3", type: "Goal", player: "X", playerId: 7, assist: "Y", team: { id: 36526, name: "Arsenal" } });
  assert.deepEqual(goal.time, { elapsed: 90, extra: 3 });
  assert.equal(goal.type, "Goal");
  assert.equal(goal.detail, "Regular Goal");
  assert.deepEqual(goal.player, { id: 7, name: "X" });
  assert.deepEqual(goal.team, { id: 36526, name: "Arsenal" });
  const card = hlEventToAF({ time: "45", type: "Yellow Card", player: "Z" });
  assert.equal(card.type, "Card");
  assert.equal(card.detail, "Yellow Card");
  // HL wire truth (captured payloads): `player` is the starter coming OFF,
  // `substituted` the bench player coming ON — the comment must read that
  // way, the same direction AF uses.
  const subst = hlEventToAF({ time: "60", type: "Substitution", player: "Gallagher", substituted: "Bentancur" });
  assert.equal(subst.type, "Subst");
  assert.match(String(subst.comments), /Gallagher out, Bentancur in/);
});

test("HL events carry AF-structured assist and substitution direction", () => {
  // API-Football carries the goal assist in `assist`, and for substitutions
  // the OUT (starter) player in `player` and the IN (bench) player in
  // `assist` — verified against the live fixture 1557546 payload. HL uses
  // the same direction natively (`player` = out, `substituted` = in), so
  // hlEventToAF passes both through untouched and one iOS mapper reads
  // either provider.
  const goal = hlEventToAF({ time: "12", type: "Goal", player: "Saka", assist: "Ødegaard" }) as any;
  assert.deepEqual(goal.assist, { id: null, name: "Ødegaard" });
  const sub = hlEventToAF({ time: "60", type: "Substitution", player: "Gallagher", substituted: "Bentancur" }) as any;
  assert.equal(sub.player.name, "Gallagher", "the OUT starter stays in player");
  assert.equal(sub.assist.name, "Bentancur", "the IN bench player travels in assist, matching AF");
  const card = hlEventToAF({ time: "77", type: "Yellow Card", player: "Rice" }) as any;
  assert.equal(card.assist, null, "cards carry no assist reference");
});

test("captured HL substitution keeps OUT in player and IN in assist", () => {
  // Real event from fixtures_captures.json (Arsenal–Real Madrid): Lewis-
  // Skelly started (line 3:1) and left at 45'; Bruno Guimarães was on the
  // bench and came on. The normalized AF row must therefore travel as
  // player = Lewis-Skelly (OUT), assist = Guimarães (IN).
  const events = (captured.hl_detail_entry as any).events as any[];
  const raw = events.find((e) => e.type === "Substitution" && e.player === "Myles Lewis-Skelly");
  assert.ok(raw, "captured payload contains the 45' substitution");
  const af = hlEventToAF(raw) as any;
  assert.equal(af.type, "Subst");
  assert.equal(af.time.elapsed, 45);
  assert.equal(af.player.name, "Myles Lewis-Skelly", "OUTGOING player stays in player");
  assert.equal(af.assist.name, "Bruno Guimarães", "INCOMING player rides in assist, matching AF");
  assert.match(String(af.comments), /Lewis-Skelly out, Bruno Guimarães in/, "the comment names the leaver first");
  assert.equal(af.team.id, 36526);
});

test("captured HL lineups flatten into AF startXI/substitutes", () => {
  const af = hlLineupsToAF(captured.hl_lineups);
  assert.equal(af.length, 2);
  const home = af[0] as { team: { id: number }; formation: string; startXI: { player: { pos: string } }[]; substitutes: unknown[] };
  assert.equal(home.formation, "4-2-3-1");
  assert.equal(home.startXI.length >= 11, true); // grouped lines flattened
  const positions = new Set(home.startXI.map((p) => p.player.pos));
  for (const position of positions) assert.equal("GDMF".includes(position), true, `unexpected position ${position}`);
  assert.equal(Array.isArray(home.substitutes), true);
});

test("captured HL lineup lines survive as AF pos + grid coordinates", () => {
  // AF grid grammar: "row:col" with row 1 = the GK line increasing outward
  // and columns ordered team-left → team-right. HL groups initialLineup the
  // same way (line 0 = GK), so lines map to grid coordinates directly.
  const af = hlLineupsToAF(captured.hl_lineups);
  const home = af[0] as {
    startXI: { player: { id: number; pos?: string; position?: string; grid?: string | null } }[];
    substitutes: { player: { grid?: string | null } }[];
  };
  const gk = home.startXI.find((p) => p.player.pos === "G");
  assert.ok(gk, "starters carry AF-style pos");
  assert.equal(gk!.player.grid, "1:1");
  const defLine = home.startXI.filter((p) => String(p.player.grid ?? "").startsWith("2:")).map((p) => p.player.grid);
  assert.deepEqual(defLine, ["2:1", "2:2", "2:3", "2:4"], "line order becomes left→right columns");
  const forward = home.startXI.find((p) => p.player.name === "V. Gyökeres");
  assert.equal(forward?.player.grid, "5:1");
  assert.equal(home.substitutes.every((p) => p.player.grid == null), true, "bench carries no grid");
});

// ---------------------------------------------------------------------------
// End-to-end: handler pipeline with scripted AF + HL
// ---------------------------------------------------------------------------

test("E2E: AF window rejection falls back to HL and tags the envelope", async () => {
  const h = harness({
    af: () => afWindowError,
    hl: () => hlBody([hlFixture(1318361, "2026-12-30T17:00:00.000Z")]),
  });
  const { res, json } = await h.invoke("fixtures", { date: "2026-12-30", timezone: "Europe/Istanbul", league: "203" });
  assert.equal(res.status, 200);
  assert.equal(json.provider, "highlightly");
  assert.equal(json.data.length, 1);
  assert.equal(json.data[0].league.id, 203); // AF id space so competition filters work
  assert.equal(json.data[0].teams.home.name, "Galatasaray");
  assert.equal(h.calls.some((c) => c.url.host.includes("api-sports")), true); // AF tried first
  const hlCall = h.calls.find((c) => c.url.host.includes("highlightly"))!;
  assert.equal(hlCall.key, "HL-KEY-123");
});

test("E2E: date outside the AF window skips AF entirely when HL is configured", async () => {
  const season = [hlFixture(1318361, "2027-01-02T17:00:00.000Z")];
  const h = harness({ hl: (url) => url.searchParams.has("season") ? hlSeasonStub(season)(url) : hlBody(season) });
  const { json } = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "203" });
  assert.equal(json.provider, "highlightly");
  assert.equal(json.data.length, 1);
  assert.equal(h.calls.some((c) => c.url.host.includes("api-sports")), false);
  assert.equal(h.countHL(), 1); // one paged season load — no per-date queries at all
  assert.equal(h.calls.every((c) => c.url.searchParams.get("season") === "2026"), true);
});

test("E2E: AF success with fixtures never spends a HL call", async () => {
  const afFixture = {
    fixture: { id: 1, status: { short: "NS", long: "Not Started", elapsed: null }, date: "2026-12-29T18:00:00+00:00" },
    league: { id: 203, name: "Super Lig", country: "Turkey", season: 2026 },
    teams: { home: { id: 1, name: "A" }, away: { id: 2, name: "B" } },
  };
  const h = harness({ af: () => ({ status: 200, body: afEnvelope([afFixture]) }) });
  const { json } = await h.invoke("fixtures", { date: "2026-12-29", timezone: "Europe/Istanbul" });
  assert.equal(json.provider, "api-football");
  assert.equal(json.data.length, 1);
  assert.equal(h.countHL(), 0);
});

test("E2E: successful-but-empty AF day still consults HL", async () => {
  const h = harness({
    af: () => ({ status: 200, body: afEnvelope([]) }),
    hl: () => hlBody([hlFixture(1318361, "2026-12-29T17:00:00.000Z")]),
  });
  const { json } = await h.invoke("fixtures", { date: "2026-12-29", timezone: "Europe/Istanbul", league: "203" });
  assert.equal(json.provider, "highlightly");
  assert.equal(json.data.length, 1);
});

test("E2E: AF 400/401/403 surface as provider_error without touching HL", async () => {
  for (const status of [400, 401, 403]) {
    const h = harness({ af: () => ({ status, body: { errors: { r: "bad" } } }) });
    const { res } = await h.invoke("fixtures", { date: "2026-12-29" });
    assert.equal(res.status, 502, `HTTP ${status}`);
    assert.equal(h.countHL(), 0, `HTTP ${status}`);
  }
});

test("E2E: pinned highlightly detail normalizes captured events+lineups without AF", async () => {
  const h = harness({
    hl: (url) => url.pathname.startsWith("/lineups/") ? hlBody(captured.hl_lineups) : hlBody([captured.hl_detail_entry]),
  });
  const { json } = await h.invoke("fixtureDetail", { id: "1325474", provider: "highlightly" });
  assert.equal(json.provider, "highlightly");
  const entry = json.data[0];
  assert.equal(entry.league.id, 2); // HL 2486 → AF 2
  assert.equal(entry.fixture.status.short, "FT");
  assert.deepEqual(entry.goals, { home: 2, away: 4 });
  assert.equal(entry.events.length, 18);
  assert.equal(entry.lineups.length, 2);
  assert.equal(entry.lineups[0].formation, "4-2-3-1");
  assert.equal(h.calls.some((c) => c.url.host.includes("api-sports")), false);
});

test("E2E: 24 live HL detail polls stop re-fetching a complete lineup", async () => {
  // iOS polls a live HL fixture every 5 min (matching the proxy's live
  // TTL). Each poll outlives the previous cache entry, so 24 polls mean
  // 24 upstream trips — but once a COMPLETE 11+11 lineup has been seen,
  // re-fetching `/lineups` is pure waste: the XI never reverts. The first
  // poll pays for lineups, the rest embed the cached payload, keeping the
  // run well under budget instead of 2 per poll (48 requests).
  const h = harness({
    hl: (url) => url.pathname.startsWith("/lineups/")
      ? hlBody(captured.hl_lineups)
      : hlBody([{ ...captured.hl_detail_entry, state: { clock: 62, score: { current: "1 - 1", penalties: null }, description: "Second Half" } }]),
  });
  for (let poll = 0; poll < 24; poll++) {
    const { json } = await h.invoke("fixtureDetail", { id: "1325474", provider: "highlightly" });
    assert.equal(json.data[0].lineups.length, 2, `poll ${poll} must still carry lineups`);
    h.advance(310); // outlive the 300 s live TTL, like the 5-min iOS poll
  }
  assert.equal(h.countHL(), 25, "one lineup fetch on the first poll, then matches-only");
});

test("E2E: pinned HL and auto day requests share one season load", async () => {
  const season = [hlFixture(1318361, "2027-01-02T17:00:00.000Z")];
  const h = harness({ hl: (url) => url.searchParams.has("season") ? hlSeasonStub(season)(url) : hlBody(season) });
  const a = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "203", provider: "highlightly" });
  const b = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "203" });
  assert.equal(a.json.provider, "highlightly");
  assert.equal(b.json.provider, "highlightly"); // auto route skips AF (outside window) → season answers
  assert.equal(a.json.cached, false); // the first answer spent an HL load
  assert.equal(b.json.cached, true); // the season entry serves the second route for free
  assert.equal(h.countHL(), 1);
});

test("E2E: HL quota guard turns an uncached outside date into quota_exhausted", async () => {
  const h = harness({ af: () => afWindowError, hl: () => hlBody([hlFixture(1, "2027-01-02T17:00:00.000Z")]) });
  await h.store.set("highlightly:quota", { remainingDay: 1, limitDay: 100, remainingMinute: null, limitMinute: null, observedAtMs: clock }, 3600);
  const { res, json } = await h.invoke("fixtures", { date: "2027-01-02" });
  assert.equal(res.status, 503); // never the misleading "try from" window error
  assert.equal(json.error.code, "quota_exhausted");
  assert.ok(json.error.retryAfterSeconds > 0);
  assert.equal(h.countHL(), 0);
});

test("E2E: HL 429 records quota and starts cooldown; follow-up skips HL", async () => {
  const h = harness({ af: () => afWindowError, hl: () => ({ status: 429, body: { message: "rate limited" } }) });
  const first = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul" });
  assert.equal(first.res.status, 429); // rate_limited with a retry window, not the AF window error
  assert.equal(first.json.error.code, "rate_limited");
  assert.equal(h.countHL(), 3); // one page attempt per league, then the shared cooldown
  const quota = await h.store.get("highlightly:quota");
  assert.equal((quota!.value as { remainingDay: number }).remainingDay, 50); // from response headers
  h.advance(30); // still inside the 60s HL cooldown
  const second = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul" });
  assert.equal(second.res.status, 429);
  assert.equal(h.countHL(), 3); // cooldown honored: no second round of HL calls
});

test("E2E: status operation reports provider windows without upstream calls", async () => {
  const h = harness();
  const { json } = await h.invoke("status");
  assert.equal(json.operation, "status");
  assert.equal(json.provider, "api-football");
  assert.equal(json.data.providers["highlightly"].configured, true);
  assert.equal(json.data.providers["api-football"].configured, true);
  assert.equal(json.data.providers["api-football"].dateRange.from, "2026-12-28");
  assert.notEqual(json.data.supportedDateRange, null);
  assert.equal(h.calls.length, 0);
});

test("E2E: status reports AF-only when the HL key is missing", async () => {
  const h = harness({ highlightlyApiKey: "" });
  const { json } = await h.invoke("status");
  assert.equal(json.data.providers["highlightly"].configured, false);
  assert.equal(json.data.supportedDateRange, null);
});

test("E2E: disabled HL key keeps legacy AF-only 502 for outside dates", async () => {
  const h = harness({ af: () => afWindowError, highlightlyApiKey: "" });
  const { res, json } = await h.invoke("fixtures", { date: "2027-01-02" });
  assert.equal(res.status, 502);
  assert.match(json.error.message, /try from/); // client maps dateOutsideProviderWindow on this
  assert.equal(h.countHL(), 0);
});

test("E2E: outside-window days reuse the season entry instead of the per-day cache", async () => {
  let served = 0;
  const season = [hlFixture(1318361, "2027-01-02T17:00:00.000Z")];
  const h = harness({
    af: () => afWindowError,
    hl: (url) => {
      served++;
      return hlSeasonStub(season)(url);
    },
  });
  const params = { date: "2027-01-02", timezone: "Europe/Istanbul", league: "203" };
  const a = await h.invoke("fixtures", params);
  const b = await h.invoke("fixtures", params);
  assert.equal(a.json.cached, false);
  assert.equal(b.json.provider, "highlightly");
  assert.equal(b.json.data.length, 1);
  assert.equal(served, 1); // the loaded season answers later days for free
});

test("HL day query keeps only fixtures inside the requested local day", async () => {
  const h = harness({
    hl: () => hlBody([
      hlFixture(1, "2027-01-01T22:00:00.000Z"), // 01-02 01:00 Istanbul → inside
      hlFixture(2, "2027-01-02T22:00:00.000Z"), // 01-03 01:00 Istanbul → outside
    ]),
  });
  const result = await hlFixturesForLocalDay(h.deps, 203, "2027-01-02", "Europe/Istanbul", 173537);
  assert.equal(result.ok, true);
  if (result.ok) {
    assert.equal(result.fixtures.length, 1);
    assert.equal((result.fixtures[0].fixture as { id: number }).id, 1);
  }
});

test("HL day query paginates until totalCount is covered and de-dupes", async () => {
  const pages: Record<string, unknown[]> = {};
  const h = harness({
    hl: (url) => {
      const offset = Number(url.searchParams.get("offset") ?? "0");
      const date = url.searchParams.get("date")!;
      const store = (pages[date] ??= []);
      if (offset === 0) return { status: 200, body: { data: store.push(hlFixture(10 + store.length, `${date}T12:00:00.000Z`)) && [hlFixture(10, `${date}T12:00:00.000Z`)], pagination: { totalCount: 120, offset: 0, limit: 100 } } };
      return { status: 200, body: { data: [hlFixture(10, `${date}T12:00:00.000Z`)], pagination: { totalCount: 120, offset, limit: 100 } } };
    },
  });
  const result = await hlFixturesForLocalDay(h.deps, 203, "2027-01-02", "UTC", 173537);
  assert.equal(result.ok, true);
  if (result.ok) {
    // Same fixture id returned on both pages of one date → one entry; UTC day = one date.
    assert.equal(result.fixtures.length, 1);
  }
});
