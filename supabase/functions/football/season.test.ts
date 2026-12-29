// Highlightly season-cache tests: paged season loads, quota budgeting,
// partial degradation, leases and kickoff refresh — all replayed offline.
//
//   cd supabase/functions && npx -y -q deno test --no-check --allow-env \
//     football/season.test.ts

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

import { handleFootballRequest } from "../_shared/handler.ts";
import type { FunctionConfig, FunctionDeps, KVStore, RateLimiter } from "../_shared/types.ts";
import {
  HL_SEASON_FRESH_SECONDS,
  HL_SEASON_PREFIX,
  seasonCacheKey,
  seasonNeed,
  estimatedSeasonPages,
  type HLSeasonEntry,
} from "../_shared/hl_season.ts";
import { hlSeasonForDate, secondsUntilUtcMidnight } from "../_shared/fallback.ts";

// ---------------------------------------------------------------------------
// Doubles (same shape as fallback.test.ts, HL-only upstream)
// ---------------------------------------------------------------------------

const seasonFixtures = JSON.parse(readFileSync(new URL("./fixtures_season.json", import.meta.url), "utf8"));

let clock = 1_798_536_000_000; // 2026-12-29T09:20:00Z
const JWT_SECRET = "test-jwt-secret-not-a-real-one";

// HL league ids for the three supported competitions.
const HL_PL = 33973;
const HL_SL = 173537;
const HL_UCL = 2486;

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
}

type HLHandler = (url: URL) => { status: number; body: unknown };

function harness(hl: HLHandler, af?: HLHandler) {
  clock = 1_798_536_000_000;
  const calls: UpstreamCall[] = [];
  const store = new MemoryStore();
  store.nowMs = clock;
  const fetchImpl = async (input: string | URL | Request): Promise<Response> => {
    const url = new URL(String(input));
    calls.push({ url });
    const spec = url.host.includes("api-sports")
      ? af?.(url) ?? { status: 500, body: { message: "af disabled in this test" } }
      : hl(url);
    return new Response(JSON.stringify(spec.body), {
      status: spec.status,
      headers: {
        "content-type": "application/json",
        "x-ratelimit-requests-remaining": "50",
        "x-ratelimit-requests-limit": "100",
      },
    });
  };
  const config: FunctionConfig = {
    providerApiKey: "SECRET-KEY-123",
    highlightlyApiKey: "HL-KEY-123",
    jwtKeys: { jwks: [], legacySecret: JWT_SECRET },
    userRateLimit: { calls: 60, windowSeconds: 60 },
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
  const seasonRequests = () => calls.filter((c) => c.url.searchParams.has("season"));
  return { deps, store, config, invoke, advance, calls, countHL, seasonRequests };
}

/** Paged `/matches?leagueId&season` answer over a fixed fixture list. */
function seasonBody(all: unknown[], offsetParam: string | null) {
  const offset = Number(offsetParam ?? "0");
  return {
    status: 200,
    body: { data: all.slice(offset, offset + 100), pagination: { totalCount: all.length, offset, limit: 100 } },
  };
}

const synthFixture = (id: number, isoDate: string, hlLeague: number, description = "Not started") => ({
  id,
  round: "Regular Season - 20",
  date: isoDate,
  state: { clock: null, score: { current: null, penalties: null }, description },
  homeTeam: { id: 541, logo: "h.png", name: "Home" },
  awayTeam: { id: 504, logo: "a.png", name: "Away" },
  league: { id: hlLeague, logo: "l.png", name: "League", season: 2026 },
});

/** Realistic 2026-season sizes: PL 340, SL 279, UCL 234 = 10 paged requests. */
function fullSeasonFixtures(hlLeague: number, count: number, idBase: number) {
  const fixtures = [];
  for (let i = 0; i < count; i++) {
    // Kickoffs at 17:00 UTC keep every date inside its Istanbul calendar day.
    const date = new Date(Date.UTC(2027, 0, 1 + (i % 140), 17, 0, 0)).toISOString();
    fixtures.push(synthFixture(idBase + i, date, hlLeague));
  }
  return fixtures;
}

const PL_SEASON = fullSeasonFixtures(HL_PL, 340, 1_000);
const SL_SEASON = fullSeasonFixtures(HL_SL, 279, 2_000);
const UCL_SEASON = fullSeasonFixtures(HL_UCL, 234, 3_000);

function fullSeasonRouter(url: URL) {
  const leagueId = Number(url.searchParams.get("leagueId"));
  const all = leagueId === HL_PL ? PL_SEASON : leagueId === HL_SL ? SL_SEASON : UCL_SEASON;
  return seasonBody(all, url.searchParams.get("offset"));
}

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

test("season year follows the August→May European calendar", () => {
  assert.equal(hlSeasonForDate("2027-01-02"), 2026);
  assert.equal(hlSeasonForDate("2026-08-15"), 2026);
  assert.equal(hlSeasonForDate("2027-05-30"), 2026); // May belongs to the season that started in August
  assert.equal(hlSeasonForDate("2027-07-31"), 2026); // July still sits in the previous season's naming
  assert.equal(hlSeasonForDate("2027-08-01"), 2027);
});

test("seasonNeed distinguishes fresh, expired and in-play entries", () => {
  const now = clock;
  const all = { startMs: 0, endMs: Number.MAX_SAFE_INTEGER }; // any-day view
  const entry = (overrides: Partial<HLSeasonEntry>): HLSeasonEntry => ({
    fixtures: [],
    totalCount: 0,
    fetchedAtMs: now - 3600_000,
    expiresAtMs: now + 10 * 3600_000,
    ...overrides,
  });
  assert.equal(seasonNeed(null, now, all), "load");
  assert.equal(seasonNeed(entry({}), now, all), "none");
  assert.equal(seasonNeed(entry({ expiresAtMs: now - 1 }), now, all), "load");

  const settled = entry({
    fixtures: [synthFixture(1, new Date(now - 3 * 3600_000).toISOString(), HL_PL, "Finished") as never],
    totalCount: 1,
  });
  assert.equal(seasonNeed(settled, now, all), "none"); // finished matches never trigger reloads

  const inFlight = entry({
    fixtures: [synthFixture(2, new Date(now - 3600_000).toISOString(), HL_PL, "Second half") as never],
    totalCount: 1,
  });
  assert.equal(seasonNeed(inFlight, now, all), "refresh"); // kickoff passed, copy predates the whistle

  const oldCopy = entry({
    fixtures: [synthFixture(3, new Date(now - 10 * 3600_000).toISOString(), HL_PL, "Not started") as never],
    totalCount: 1,
    fetchedAtMs: now - 12 * 3600_000, // fetched before kickoff + 2 h: it cannot hold the result
  });
  assert.equal(seasonNeed(oldCopy, now, all), "refresh"); // one bounded refresh surfaces the missing whistle

  // A live match only matters while the day it belongs to is being browsed;
  // an unrelated day (past or future) never triggers a reload or a partial.
  const yesterday = { startMs: now - 2 * 86_400_000, endMs: now - 86_400_000 };
  const nextWeek = { startMs: now + 6 * 86_400_000, endMs: now + 7 * 86_400_000 };
  assert.equal(seasonNeed(inFlight, now, yesterday), "none");
  assert.equal(seasonNeed(inFlight, now, nextWeek), "none");
  assert.equal(seasonNeed(oldCopy, now, nextWeek), "none");
});

test("page estimates match the observed season sizes", () => {
  assert.equal(estimatedSeasonPages(null, HL_PL), 4);
  assert.equal(estimatedSeasonPages(null, HL_SL), 3);
  assert.equal(estimatedSeasonPages(null, HL_UCL), 3);
  assert.equal(estimatedSeasonPages(null, 999), 12); // unknown league: safety valve
  const known = { fixtures: [], totalCount: 120, fetchedAtMs: 0, expiresAtMs: Number.MAX_SAFE_INTEGER };
  assert.equal(estimatedSeasonPages(known, HL_PL), 2);
});

// ---------------------------------------------------------------------------
// E2E: season loads answer out-of-window dates cheaply
// ---------------------------------------------------------------------------

test("14 browsed days cost one season load (10 HL requests) and then nothing", async () => {
  const h = harness(fullSeasonRouter);
  for (let day = 1; day <= 14; day++) {
    const date = `2027-01-${String(day).padStart(2, "0")}`;
    const { res, json } = await h.invoke("fixtures", { date, timezone: "Europe/Istanbul" });
    assert.equal(res.status, 200, date);
    assert.equal(json.provider, "highlightly", date);
    assert.equal(json.partial, undefined, date);
  }
  assert.equal(h.countHL(), 10); // 4 + 3 + 3 pages, one season, shared by every date
  assert.equal(h.seasonRequests().length, 10);
  // Later requests keep the count: browsing is free while the entry is fresh.
  await h.invoke("fixtures", { date: "2027-01-15", timezone: "Europe/Istanbul" });
  assert.equal(h.countHL(), 10);
});

test("captured PL fixtures replay as 1/7/2 on Jan 1/2/3 (Europe/Istanbul)", async () => {
  const pl = [...seasonFixtures.pl_jan01, ...seasonFixtures.pl_jan02, ...seasonFixtures.pl_jan03];
  const h = harness((url) =>
    Number(url.searchParams.get("leagueId")) === HL_PL
      ? seasonBody(pl, url.searchParams.get("offset"))
      : seasonBody([], url.searchParams.get("offset")));
  const expected: Record<string, number> = { "2027-01-01": 1, "2027-01-02": 7, "2027-01-03": 2 };
  for (const [date, count] of Object.entries(expected)) {
    const { json } = await h.invoke("fixtures", { date, timezone: "Europe/Istanbul", league: "39" });
    assert.equal(json.data.length, count, date);
    const ids = json.data.map((row: { fixture: { id: number } }) => row.fixture.id);
    assert.equal(new Set(ids).size, ids.length, date); // no duplicates across pages
  }
  assert.equal(h.countHL(), 1); // all three days answered by one 10-fixture load
});

test("incomplete paging is never cached", async () => {
  const page1 = fullSeasonFixtures(HL_PL, 100, 1_000);
  let page = 0;
  const h = harness(() => {
    page++;
    if (page === 1) {
      return { status: 200, body: { data: page1, pagination: { totalCount: 340, offset: 0, limit: 100 } } };
    }
    // Total says 340 but the upstream stops answering with data.
    return { status: 200, body: { data: [], pagination: { totalCount: 340, offset: 100, limit: 100 } } };
  });
  const { res } = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" });
  assert.equal(res.status, 502);
  assert.equal(h.store.entries.has(`${HL_SEASON_PREFIX}${HL_PL}:2026`), false);
});

// ---------------------------------------------------------------------------
// E2E: partial degradation and quota budgeting
// ---------------------------------------------------------------------------

test("league failing with a stale copy degrades the response, not the request", async () => {
  const day = "2027-01-05";
  const h = harness((url) => {
    const leagueId = Number(url.searchParams.get("leagueId"));
    if (leagueId === HL_SL) return { status: 500, body: { message: "upstream down" } };
    const all = leagueId === HL_PL ? PL_SEASON : UCL_SEASON;
    return seasonBody(all, url.searchParams.get("offset"));
  });
  // Pre-seed a stale (expired-but-present) Süper Lig entry.
  const staleEntry: HLSeasonEntry = {
    fixtures: [synthFixture(4242, "2027-01-05T17:00:00.000Z", HL_SL, "Not started") as never],
    totalCount: 1,
    fetchedAtMs: clock - 2 * 86_400_000,
    expiresAtMs: clock - 3600_000, // logically expired, physically stored
  };
  await h.store.set(seasonCacheKey(HL_SL, 2026), staleEntry, 6 * 86_400);

  const { res, json } = await h.invoke("fixtures", { date: day, timezone: "Europe/Istanbul" });
  assert.equal(res.status, 200);
  assert.equal(json.partial, true); // SL could not be refreshed
  const ids = json.data.map((row: { fixture: { id: number } }) => row.fixture.id);
  assert.ok(ids.includes(4242)); // the failed league still shows its last known fixtures
});

test("league failing without a stale copy reports others and marks partial", async () => {
  const h = harness((url) =>
    Number(url.searchParams.get("leagueId")) === HL_SL
      ? { status: 500, body: { message: "upstream down" } }
      : seasonBody(Number(url.searchParams.get("leagueId")) === HL_PL ? PL_SEASON : UCL_SEASON,
        url.searchParams.get("offset")));
  const { res, json } = await h.invoke("fixtures", { date: "2027-01-05", timezone: "Europe/Istanbul" });
  assert.equal(res.status, 200);
  assert.equal(json.partial, true);
  assert.ok(json.data.length > 0); // other leagues: never a silent "no matches"
  assert.equal(json.data.every((row: { league: { id: number } }) => row.league.id !== 203), true);
});

test("remaining quota that cannot finish a load blocks it before spending", async () => {
  const h = harness(fullSeasonRouter);
  await h.store.set("highlightly:quota", { remainingDay: 3, limitDay: 100, remainingMinute: null, limitMinute: null, observedAtMs: clock }, 3600);
  const { res, json } = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" });
  assert.equal(res.status, 503); // PL needs 4 pages; 3 remaining - 2 guard cannot deliver one
  assert.equal(json.error.code, "quota_exhausted");
  assert.equal(h.countHL(), 0); // the load never started
});

test("quota guard state released at UTC midnight reopens season loads", async () => {
  const h = harness(fullSeasonRouter);
  const untilMidnight = secondsUntilUtcMidnight(clock);
  await h.store.set("highlightly:quota", { remainingDay: 0, limitDay: 100, remainingMinute: null, limitMinute: null, observedAtMs: clock }, untilMidnight);
  const blocked = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" });
  assert.equal(blocked.res.status, 503);
  assert.equal(h.countHL(), 0);

  // Advance past the next UTC midnight: the quota row expires with its day.
  h.advance(untilMidnight + 60);
  const after = await h.invoke("fixtures", { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" });
  assert.equal(after.res.status, 200);
  assert.equal(after.json.provider, "highlightly");
  assert.equal(h.countHL(), 4); // PL season loads once the day resets
});

// ---------------------------------------------------------------------------
// E2E: leases and kickoff refresh
// ---------------------------------------------------------------------------

test("parallel requests trigger a single season load", async () => {
  const pl = [...seasonFixtures.pl_jan01, ...seasonFixtures.pl_jan02, ...seasonFixtures.pl_jan03];
  const h = harness((url) => seasonBody(pl, url.searchParams.get("offset")));
  const params = { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" };
  const [a, b] = await Promise.all([
    h.invoke("fixtures", params),
    h.invoke("fixtures", params),
  ]);
  assert.equal(a.json.provider, "highlightly");
  assert.equal(b.json.provider, "highlightly");
  assert.equal(b.json.data.length, 7); // the waiter served the winner's season entry
  assert.equal(h.countHL(), 1); // one load, not two
});

test("kickoff-passed copy refreshes once; a leased refresh degrades to stale", async () => {
  // A finished-looking browsing case: Dec 27 sits outside the AF window on
  // Dec 29, its kickoff passed, and the cached copy predates the estimated
  // final whistle → exactly one refresh is owed.
  const liveFixture = synthFixture(999, "2026-12-27T16:00:00.000Z", HL_PL, "Second half");
  const entry: HLSeasonEntry = {
    fixtures: [liveFixture as never],
    totalCount: 1,
    fetchedAtMs: clock - 147_000_000, // fetched Dec 27 16:30Z, mid-match → predates kickoff + 2 h
    expiresAtMs: clock + HL_SEASON_FRESH_SECONDS * 1000, // nominally fresh
  };
  const params = { date: "2026-12-27", timezone: "Europe/Istanbul", league: "39" };

  const h = harness((url) => seasonBody([liveFixture], url.searchParams.get("offset")));
  await h.store.set(seasonCacheKey(HL_PL, 2026), entry, 7 * 86_400);
  const first = await h.invoke("fixtures", params);
  assert.equal(first.res.status, 200);
  assert.equal(first.json.data.length, 1);
  assert.equal(first.json.partial, undefined); // the refresh succeeded
  assert.equal(h.countHL(), 1);
  const second = await h.invoke("fixtures", params);
  assert.equal(second.json.partial, undefined); // refresh cleared the watch: no reload churn
  assert.equal(h.countHL(), 1); // one bounded refresh covered the missing result

  // The same refresh blocked by the hourly lease (another instance holds it)
  // serves the stale copy marked partial instead of failing the request.
  const h2 = harness((url) => seasonBody([liveFixture], url.searchParams.get("offset")));
  await h2.store.set(seasonCacheKey(HL_PL, 2026), entry, 7 * 86_400);
  await h2.deps.rateLimiter.consume("hl-season-refresh:33973:2026", 1, 3600);
  const leased = await h2.invoke("fixtures", params);
  assert.equal(leased.res.status, 200);
  assert.equal(leased.json.data.length, 1); // last known fixtures, not an error
  assert.equal(leased.json.partial, true); // explicitly marked as not freshly refreshed
  assert.equal(h2.countHL(), 0); // the lease holder alone pays for the refresh
});

// ---------------------------------------------------------------------------
// E2E: refresh scope and load backoff
// ---------------------------------------------------------------------------

test("a live match today never reloads a future day being browsed", async () => {
  // The cached PL list holds a match in play TODAY plus a Jan 2 fixture.
  // Browsing Jan 2 must serve from the fresh entry: the live match belongs
  // to another day and says nothing about the day being requested.
  const liveToday = synthFixture(7001, "2026-12-29T08:45:00.000Z", HL_PL, "Second half");
  const janFixture = synthFixture(7002, "2027-01-02T17:00:00.000Z", HL_PL, "Not started");
  const entry: HLSeasonEntry = {
    fixtures: [liveToday as never, janFixture as never],
    totalCount: 2,
    fetchedAtMs: clock - 2 * 3600_000,
    expiresAtMs: clock + 10 * 3600_000, // nominally fresh
  };
  const h = harness(fullSeasonRouter);
  await h.store.set(seasonCacheKey(HL_PL, 2026), entry, 7 * 86_400);
  const { res, json } = await h.invoke("fixtures",
    { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" });
  assert.equal(res.status, 200);
  assert.equal(json.data.length, 1); // only the Jan 2 fixture
  assert.equal(json.data[0].fixture.id, 7002);
  assert.equal(json.partial, undefined); // an unrelated live match never marks partial
  assert.equal(h.countHL(), 0); // and never spends quota
});

test("an incomplete season load backs off for 30 minutes", async () => {
  // Upstream advertises totalCount=100 but only ever serves one fixture,
  // so the completeness oracle never passes and nothing is cached.
  const h = harness((url) => {
    const offset = Number(url.searchParams.get("offset") ?? "0");
    const data = offset === 0 ? [synthFixture(1, "2027-01-02T17:00:00.000Z", HL_PL)] : [];
    return { status: 200, body: { data, pagination: { totalCount: 100, offset, limit: 100 } } };
  });
  const params = { date: "2027-01-02", timezone: "Europe/Istanbul", league: "39" };

  const first = await h.invoke("fixtures", params);
  assert.equal(first.res.status, 502); // nothing cached, no stale copy
  assert.equal(h.countHL(), 2); // one data page + the empty page that ends paging

  // The 120-second load lease is long expired, yet the failure backoff holds.
  h.advance(300);
  const second = await h.invoke("fixtures", params);
  assert.equal(second.res.status, 502);
  assert.equal(h.countHL(), 2); // the league stayed blocked: zero upstream calls

  // Once the 30-minute window passes, exactly one fresh attempt is allowed.
  h.advance(30 * 60 + 5);
  await h.invoke("fixtures", params);
  assert.equal(h.countHL(), 4); // and again only one attempt's worth of pages

  // A stale copy serves through the backoff, marked partial.
  const h2 = harness((url) => {
    const offset = Number(url.searchParams.get("offset") ?? "0");
    const data = offset === 0 ? [synthFixture(1, "2027-01-02T17:00:00.000Z", HL_PL)] : [];
    return { status: 200, body: { data, pagination: { totalCount: 100, offset, limit: 100 } } };
  });
  const staleEntry: HLSeasonEntry = {
    fixtures: [synthFixture(555, "2027-01-02T17:00:00.000Z", HL_PL, "Not started") as never],
    totalCount: 1,
    fetchedAtMs: clock - 2 * 86_400_000,
    expiresAtMs: clock - 3600_000, // expired → a load is owed, and it will fail
  };
  await h2.store.set(seasonCacheKey(HL_PL, 2026), staleEntry, 6 * 86_400);
  const degraded = await h2.invoke("fixtures", params);
  assert.equal(degraded.res.status, 200);
  assert.equal(degraded.json.partial, true); // stale served under a failed load
  const attempts = h2.countHL();
  h2.advance(600); // lease expired, backoff still active
  await h2.invoke("fixtures", params);
  assert.equal(h2.countHL(), attempts); // no further spend during the backoff
});

test("a live-match Saturday keeps 24 h of future-date browsing under 20 requests", async () => {
  // Simulated Saturday noon: PL and Süper Lig kickoffs are about to happen
  // TODAY, while the user browses every 10 minutes for 24 hours — a date
  // two days ahead. Live matches must not reload anything for that date;
  // the only spend is the scheduled 12 h expiry reloads.
  const h = harness(fullSeasonRouter);
  h.advance((Date.UTC(2027, 0, 1, 12, 0, 0) - clock) / 1000);
  const saturday = clock;
  const plEntry: HLSeasonEntry = {
    fixtures: [
      synthFixture(7001, "2027-01-01T15:00:00.000Z", HL_PL, "Not started") as never,
      synthFixture(7002, "2027-01-05T17:00:00.000Z", HL_PL, "Not started") as never,
    ],
    totalCount: 2,
    fetchedAtMs: saturday - 3600_000,
    expiresAtMs: saturday + 12 * 3600_000, // expires mid-simulation
  };
  const slEntry: HLSeasonEntry = {
    fixtures: [
      synthFixture(7101, "2027-01-01T18:00:00.000Z", HL_SL, "Not started") as never,
      synthFixture(7102, "2027-01-05T17:00:00.000Z", HL_SL, "Not started") as never,
    ],
    totalCount: 2,
    fetchedAtMs: saturday - 3600_000,
    expiresAtMs: saturday + 12 * 3600_000,
  };
  const uclEntry: HLSeasonEntry = {
    fixtures: [synthFixture(7201, "2027-01-05T17:00:00.000Z", HL_UCL, "Not started") as never],
    totalCount: 1,
    fetchedAtMs: saturday - 3600_000,
    expiresAtMs: saturday + 12 * 3600_000,
  };
  await h.store.set(seasonCacheKey(HL_PL, 2026), plEntry, 7 * 86_400);
  await h.store.set(seasonCacheKey(HL_SL, 2026), slEntry, 7 * 86_400);
  await h.store.set(seasonCacheKey(HL_UCL, 2026), uclEntry, 7 * 86_400);

  const params = { date: "2027-01-05", timezone: "Europe/Istanbul" };
  for (let minute = 0; minute < 24 * 60; minute += 10) {
    const { res, json } = await h.invoke("fixtures", params);
    assert.equal(res.status, 200, `minute ${minute}`);
    assert.equal(json.partial, undefined, `minute ${minute}`); // nothing ever degrades
    h.advance(600);
  }
  // Expected: exactly one coordinated 12 h expiry reload — PL 4 + SL 3 +
  // UCL 3 = 10 requests across 145 browses. Zero kickoff refreshes: the
  // live matches are not on the browsed day. The 20 bound guards against
  // hourly-reload churn regressions (the old whole-season watch cost 30+).
  assert.ok(h.countHL() <= 20, `season browsing cost ${h.countHL()} HL requests`);
});

// ---------------------------------------------------------------------------
// E2E: detail cost and in-window fallback shape
// ---------------------------------------------------------------------------

test("far-future detail skips the lineups call and caches long", async () => {
  const kickoff = new Date(clock + 3 * 86_400_000).toISOString();
  const entry = synthFixture(4242, kickoff, HL_SL, "Not started");
  const h = harness(() => ({ status: 200, body: { data: entry, pagination: null } }));
  const { res, json } = await h.invoke("fixtureDetail", { id: "4242", provider: "highlightly" });
  assert.equal(res.status, 200);
  assert.equal(json.provider, "highlightly");
  assert.equal(h.calls.every((c) => !c.url.pathname.startsWith("/lineups/")), true); // days away: lineups can only be empty
  assert.equal(h.calls.length, 1); // detail only
  const again = await h.invoke("fixtureDetail", { id: "4242", provider: "highlightly" });
  assert.equal(again.json.cached, true); // the 12 h TTL keeps the far-future answer
  assert.equal(h.calls.length, 1);
});

test("in-window AF failure falls back with one date+timezone query per league", async () => {
  // In-window days still go AF first; its 5xx triggers the per-date HL
  // fallback, which must answer with a single timezone-qualified query
  // instead of the 1–2 UTC-date queries it used before.
  const h = harness(
    () => ({ status: 200, body: { data: [], pagination: null } }),
    () => ({ status: 500, body: { message: "boom" } }),
  );
  const { res, json } = await h.invoke("fixtures", { date: "2026-12-29", timezone: "Europe/Istanbul" });
  assert.equal(res.status, 200);
  assert.equal(json.provider, "highlightly");
  const hlCalls = h.calls.filter((c) => c.url.host.includes("highlightly"));
  assert.equal(hlCalls.length, 3); // one query per league, not one per UTC date
  assert.equal(hlCalls.every((c) =>
    c.url.searchParams.get("date") === "2026-12-29"
    && c.url.searchParams.get("timezone") === "Europe/Istanbul"), true);
});
