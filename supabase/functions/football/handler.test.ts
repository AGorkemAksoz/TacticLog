// Integration tests for the football Edge Function core.
//
//   cd supabase/functions && npm test
//
// These run `node --test` (Node >= 23 runs the .ts sources directly) against
// the exact modules the Deno entrypoint imports. The provider is a mocked
// fetch; the shared cache/rate-limit stores are in-memory doubles with the
// same contracts as the Postgres adapters in football/index.ts.

import { test } from "node:test";
import assert from "node:assert/strict";
import { generateKeyPairSync, sign as nodeSign } from "node:crypto";

import { handleFootballRequest } from "../_shared/handler.ts";
import { validateOperation } from "../_shared/operations.ts";
import { parseJwks, keySourceFromEnv, verifySessionJwt } from "../_shared/jwt.ts";
import type { FunctionConfig, FunctionDeps, KVStore, RateLimiter } from "../_shared/types.ts";

// ---------------------------------------------------------------------------
// Test doubles
// ---------------------------------------------------------------------------

class MemoryStore implements KVStore {
  entries = new Map<string, { value: unknown; expiresAtMs: number }>();
  nowMs = 0;
  failMode = false;

  async get(key: string) {
    if (this.failMode) throw new Error("store down");
    const hit = this.entries.get(key);
    if (hit === undefined) return null;
    if (hit.expiresAtMs <= this.nowMs) {
      this.entries.delete(key); // physical expiry
      return null;
    }
    return hit;
  }

  async set(key: string, value: unknown, ttlSeconds: number) {
    if (this.failMode) throw new Error("store down");
    this.entries.set(key, { value, expiresAtMs: this.nowMs + ttlSeconds * 1000 });
  }
}

class MemoryRateLimiter implements RateLimiter {
  windows = new Map<string, { start: number; calls: number }>();
  failures = 0;
  now: () => number;

  constructor(now: () => number) {
    this.now = now;
  }

  async consume(bucket: string, maxCalls: number, windowSeconds: number) {
    if (this.failures > 0) {
      this.failures -= 1;
      throw new Error("limiter down");
    }
    const windowStart = Math.floor(this.now() / 1000 / windowSeconds);
    const key = `${bucket}:${windowStart}`;
    const current = this.windows.get(key) ?? { start: windowStart, calls: 0 };
    current.calls += 1;
    this.windows.set(key, current);
    const retry = windowSeconds - Math.floor((this.now() / 1000) % windowSeconds);
    return {
      allowed: current.calls <= maxCalls,
      remaining: Math.max(maxCalls - current.calls, 0),
      retryAfterSeconds: current.calls <= maxCalls ? 0 : retry,
    };
  }
}

interface MockCall {
  url: URL;
  apiKeyHeader: string | null;
}

class MockProvider {
  calls: MockCall[] = [];
  /** Queue of [status, envelope, headers]; repeats the last item forever. */
  responses: Array<{ status: number; body: unknown; headers?: Record<string, string> }> = [];

  fetch = async (input: string | URL | Request, init?: RequestInit): Promise<Response> => {
    const url = new URL(String(input));
    const headers = (init?.headers ?? {}) as Record<string, string>;
    this.calls.push({ url, apiKeyHeader: headers["x-apisports-key"] ?? null });
    const spec = this.responses.length > 0
      ? (this.responses.length === 1 ? this.responses[0] : this.responses.shift()!)
      : { status: 500, body: { errors: ["no mock configured"], response: [] } };
    // String bodies are sent raw (unstructured/non-JSON provider replies).
    const payload = typeof spec.body === "string" ? spec.body : JSON.stringify(spec.body);
    return new Response(payload, {
      status: spec.status,
      headers: { "content-type": "application/json", ...(spec.headers ?? {}) },
    });
  };

  envelope(response: unknown, extra: Record<string, unknown> = {}) {
    return { get: "mock", parameters: {}, errors: [], results: Array.isArray(response) ? response.length : 1, paging: { current: 1, total: 1 }, response, ...extra };
  }
}

// ---------------------------------------------------------------------------
// Fixtures and helpers
// ---------------------------------------------------------------------------

let clock = 1_767_000_000_000; // 2026-12-29T09:20:00Z-ish, deterministic

const JWT_SECRET = "test-jwt-secret-not-a-real-one";

async function makeToken(
  overrides: { uid?: string; role?: string; expSecondsFromNow?: number; isAnonymous?: boolean } = {},
  secret: string = JWT_SECRET,
  headerExtra: Record<string, string> = {},
): Promise<string> {
  const b64 = (bytes: Uint8Array) =>
    btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const encode = (obj: unknown) => b64(new TextEncoder().encode(JSON.stringify(obj)));
  const header = encode({ alg: "HS256", typ: "JWT", ...headerExtra });
  const payload = encode({
    sub: overrides.uid ?? "00000000-0000-4000-8000-00000000000a",
    role: overrides.role ?? "authenticated",
    is_anonymous: overrides.isAnonymous ?? true,
    exp: Math.floor(clock / 1000) + (overrides.expSecondsFromNow ?? 7 * 24 * 3600),
  });
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = b64(new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`${header}.${payload}`))));
  return `${header}.${payload}.${sig}`;
}

interface Harness {
  deps: FunctionDeps;
  provider: MockProvider;
  store: MemoryStore;
  limiter: MemoryRateLimiter;
  invoke: (body: unknown, options?: { token?: string }) => Promise<Response>;
}

async function harness(
  configOverrides: Partial<FunctionConfig> = {},
): Promise<Harness> {
  clock = 1_767_000_000_000;
  const provider = new MockProvider();
  const store = new MemoryStore();
  store.nowMs = clock;
  const limiter = new MemoryRateLimiter(() => clock);
  const config: FunctionConfig = {
    providerApiKey: "SECRET-KEY-123",
    // Empty fallback key: legacy tests stay AF-only unless they opt in.
    highlightlyApiKey: "",
    jwtKeys: { jwks: [], legacySecret: JWT_SECRET },
    userRateLimit: { calls: 30, windowSeconds: 60 },
    quotaGuardRemaining: 3,
    providerCooldownSeconds: 60,
    staleGraceSeconds: 3600,
    ttlOverrides: {},
    providerTimeoutMs: 8000,
    ...configOverrides,
  };
  const deps: FunctionDeps = {
    fetch: provider.fetch,
    cache: store,
    rateLimiter: limiter,
    config,
    now: () => clock,
    log: () => {},
  };
  const token = await makeToken();
  return {
    deps,
    provider,
    store,
    limiter,
    invoke: (body, options = {}) =>
      handleFootballRequest(
        new Request("https://example.functions.supabase.co/football", {
          method: "POST",
          headers: {
            authorization: `Bearer ${options.token ?? token}`,
            "content-type": "application/json",
          },
          body: JSON.stringify(body),
        }),
        deps,
      ),
  };
}

/** Advance the shared clock and keep store expiry in sync. */
function advance(h: Harness, seconds: number) {
  clock += seconds * 1000;
  h.store.nowMs = clock;
}

const sampleFixture = (short = "NS", id = 123456) => ({
  fixture: { id, status: { short, long: "Not Started", elapsed: null, extra: null }, date: "2026-12-30T19:00:00+00:00", venue: { name: "Emirates Stadium", city: "London" } },
  league: { id: 39, name: "Premier League", country: "England", season: 2026, round: "Regular Season - 18" },
  teams: { home: { id: 42, name: "Arsenal" }, away: { id: 50, name: "Man City" } },
  goals: { home: null, away: null },
  score: { halftime: null, fulltime: null },
});

const leaguesResponse = [{
  league: { id: 39, name: "Premier League", type: "League", logo: "https://media.api-sports.io/football/leagues/39.png" },
  country: { name: "England", code: "GB-ENG", flag: null },
  seasons: [{ year: 2026, current: true, coverage: { fixtures: { events: true, lineups: true } } }],
}];

const body = (operation: string, params?: Record<string, unknown>) => ({ operation, params });

async function json(res: Response): Promise<Record<string, any>> {
  return await res.json() as Record<string, any>;
}

// ---------------------------------------------------------------------------
// 1. Authentication
// ---------------------------------------------------------------------------

test("rejects missing session token with normalized 401", async () => {
  const h = await harness();
  const res = await handleFootballRequest(
    new Request("https://x/football", { method: "POST", body: JSON.stringify(body("leagues")) }),
    h.deps,
  );
  assert.equal(res.status, 401);
  assert.equal((await json(res)).error.code, "unauthorized");
  assert.equal(h.provider.calls.length, 0);
});

test("rejects garbage and wrong-secret tokens", async () => {
  const h = await harness();
  for (const token of ["garbage", "a.b.c", await makeToken({}, "wrong-secret")]) {
    const res = await h.invoke(body("leagues"), { token });
    assert.equal(res.status, 401, `token ${token.slice(0, 12)} should be rejected`);
    assert.equal((await json(res)).error.code, "unauthorized");
  }
});

test("rejects expired tokens", async () => {
  const h = await harness();
  const token = await makeToken({ expSecondsFromNow: -10 });
  const res = await h.invoke(body("leagues"), { token });
  assert.equal(res.status, 401);
});

test("rejects anon role (session required) and service_role", async () => {
  const h = await harness();
  for (const role of ["anon", "service_role"]) {
    const token = await makeToken({ role });
    const res = await h.invoke(body("leagues"), { token });
    assert.equal(res.status, 401, `role ${role} must not call the proxy`);
  }
});

test("anonymous authenticated session is accepted end to end", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const token = await makeToken({ isAnonymous: true });
  const res = await h.invoke(body("leagues", { id: 39 }), { token });
  assert.equal(res.status, 200);
  const payload = await json(res);
  assert.equal(payload.data[0].league.id, 39);
});

// ---------------------------------------------------------------------------
// 1b. JWT signing-key compatibility (asymmetric JWKS + legacy HS256)
// ---------------------------------------------------------------------------

const b64u = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const enc64 = (obj: unknown) => b64u(new TextEncoder().encode(JSON.stringify(obj)));

/** DER ECDSA signature (node crypto) → fixed-width r‖s (JWT/Web Crypto). */
function derToRs(der: Buffer): Uint8Array {
  const offset = der[1]! >= 0x81 ? 3 : 2;
  const rLen = der[offset + 1]!;
  let r = der.subarray(offset + 2, offset + 2 + rLen);
  const sAt = offset + 2 + rLen;
  const sLen = der[sAt + 1]!;
  let s = der.subarray(sAt + 2, sAt + 2 + sLen);
  if (r[0] === 0) r = r.subarray(1);
  if (s[0] === 0) s = s.subarray(1);
  const out = new Uint8Array(64);
  out.set(r, 32 - r.length);
  out.set(s, 64 - s.length);
  return out;
}

/** An EC P-256 pair mimicking one Supabase signing key: public JWK (as
 *  published in SUPABASE_JWKS with a kid) plus a token signer. */
function makeEs256Key(kid: string) {
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const exported = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const publicJwk = { kty: "EC", crv: "P-256", kid, x: exported.x, y: exported.y, use: "sig", alg: "ES256" };
  const signToken = (claims: Record<string, unknown> = {}) => {
    const header = enc64({ alg: "ES256", typ: "JWT", kid });
    const payload = enc64({
      sub: "00000000-0000-4000-8000-00000000000a",
      role: "authenticated",
      is_anonymous: true,
      exp: Math.floor(clock / 1000) + 7 * 24 * 3600,
      ...claims,
    });
    const sig = nodeSign("sha256", Buffer.from(`${header}.${payload}`), privateKey);
    return `${header}.${payload}.${b64u(derToRs(sig))}`;
  };
  return { publicJwk, signToken };
}

test("ES256 session JWT verifies against the platform JWKS (no legacy secret)", async () => {
  const key = makeEs256Key("77:abc123");
  const h = await harness({ jwtKeys: { jwks: [key.publicJwk], legacySecret: undefined } });
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const res = await h.invoke(body("leagues"), { token: key.signToken() });
  assert.equal(res.status, 200);
});

test("ES256 token with an unknown kid is rejected", async () => {
  const configured = makeEs256Key("77:abc123");
  const signer = makeEs256Key("77:rotated-unknown"); // header.kid matches no configured key
  const h = await harness({ jwtKeys: { jwks: [configured.publicJwk], legacySecret: undefined } });
  const res = await h.invoke(body("leagues"), { token: signer.signToken() });
  assert.equal(res.status, 401);
});

test("ES256 signature forged with a different key (same kid) is rejected", async () => {
  const configured = makeEs256Key("kid-1");
  const attacker = makeEs256Key("kid-1");
  const h = await harness({ jwtKeys: { jwks: [configured.publicJwk], legacySecret: undefined } });
  const res = await h.invoke(body("leagues"), { token: attacker.signToken() });
  assert.equal(res.status, 401);
});

test("HS256 via oct JWK (kid) verifies without the legacy secret", async () => {
  const secret = "oct-key-secret-value-123";
  const jwk = { kty: "oct", kid: "legacy-1", k: b64u(new TextEncoder().encode(secret)), alg: "HS256" };
  const h = await harness({ jwtKeys: { jwks: [jwk], legacySecret: undefined } });
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const token = await makeToken({}, secret, { kid: "legacy-1" });
  const res = await h.invoke(body("leagues"), { token });
  assert.equal(res.status, 200);
});

test("legacy HS256 secret keeps working alongside an asymmetric JWKS", async () => {
  const key = makeEs256Key("77:abc123");
  const h = await harness({ jwtKeys: { jwks: [key.publicJwk], legacySecret: JWT_SECRET } });
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  // Default harness token is legacy HS256 without a kid.
  const resLegacy = await h.invoke(body("leagues"));
  assert.equal(resLegacy.status, 200);
  const resAsym = await h.invoke(body("leagues"), { token: key.signToken() });
  assert.equal(resAsym.status, 200);
});

test("no configured signing keys rejects every token", async () => {
  const h = await harness({ jwtKeys: { jwks: [] } });
  const res = await h.invoke(body("leagues"));
  assert.equal(res.status, 401);
});

test("alg none and unsupported algorithms are rejected", async () => {
  const header = enc64({ alg: "none", typ: "JWT" });
  const payload = enc64({
    sub: "u1", role: "authenticated",
    exp: Math.floor(clock / 1000) + 3600,
  });
  const keys = { jwks: [], legacySecret: JWT_SECRET };
  assert.equal(await verifySessionJwt(`${header}.${payload}.`, keys, clock), null);
  const hsHeader = enc64({ alg: "RS256", typ: "JWT" });
  assert.equal(await verifySessionJwt(`${hsHeader}.${payload}.c2ln`, keys, clock), null);
});

test("parseJwks accepts arrays, JWKS objects and survives garbage", () => {
  assert.deepEqual(parseJwks('[{"kty":"EC","kid":"a"}]'), [{ kty: "EC", kid: "a" }]);
  assert.deepEqual(parseJwks('{"keys":[{"kty":"oct","kid":"b"}]}'), [{ kty: "oct", kid: "b" }]);
  assert.deepEqual(parseJwks("not json"), []);
  assert.deepEqual(parseJwks('{"nope":1}'), []);
  assert.deepEqual(parseJwks('["string", {"kty":"EC"}]'), [{ kty: "EC" }]);
  assert.deepEqual(parseJwks(undefined), []);
});

test("keySourceFromEnv wires SUPABASE_JWKS and the optional legacy secret", () => {
  const env = (vars: Record<string, string>) => ({ get: (name: string) => vars[name] });
  const both = keySourceFromEnv(env({ SUPABASE_JWKS: '[{"kty":"EC","kid":"k"}]', SUPABASE_JWT_SECRET: "s3cr3t" }));
  assert.equal(both.jwks.length, 1);
  assert.equal(both.legacySecret, "s3cr3t");
  const asymOnly = keySourceFromEnv(env({ SUPABASE_JWKS: '[{"kty":"EC","kid":"k"}]' }));
  assert.equal(asymOnly.legacySecret, undefined);
  const empty = keySourceFromEnv(env({}));
  assert.equal(empty.jwks.length, 0);
  assert.equal(empty.legacySecret, undefined);
});

// ---------------------------------------------------------------------------
// 2. Operation allow-list + parameter validation
// ---------------------------------------------------------------------------

test("unknown operations are rejected without touching the provider", async () => {
  const h = await harness();
  for (const op of ["odds", "standings", "players", "", "statistics", "fixture"]) {
    const res = await h.invoke(body(op));
    assert.equal(res.status, 400, `${op} must be rejected`);
    assert.equal((await json(res)).error.code, "invalid_request");
  }
  assert.equal(h.provider.calls.length, 0);
});

test("parameter validation: unknown, missing, malformed", async () => {
  const h = await harness();
  const cases: Array<[string, Record<string, unknown>, string]> = [
    ["leagues", { bet: "yes" }, "unsupported parameter"],
    ["fixtureDetail", {}, "id is required"],
    ["lineups", {}, "fixture is required"],
    ["events", { fixture: "abc" }, "must be an integer"],
    ["leagues", { season: 1999 }, "between 2000 and 2100"],
    ["fixtures", { date: "2026-1-2" }, "YYYY-MM-DD"],
    ["fixtures", {}, "at least one of"],
    ["fixtures", { league: 39 }, "league requires season"],
    ["fixtures", { from: "2026-12-01" }, "from requires to"],
    ["fixtures", { ids: Array.from({ length: 21 }, (_, i) => i + 1).join("-") }, "between 1 and 20"],
    ["fixtures", { ids: "12,13" }, "separated by '-'"],
    ["fixtures", { status: "NS-MAYBE" }, "unknown status code"],
    ["leagues", { type: "cup; drop table" }, "must be one of"],
    ["fixtures", { live: "yes" }, "must be 'all'"],
    ["lineups", { fixture: 1, matchStatus: "wobble" }, "matchStatus"],
  ];
  for (const [op, params, expected] of cases) {
    const res = await h.invoke(body(op, params));
    assert.equal(res.status, 400, `${op} ${JSON.stringify(params)} must be rejected`);
    assert.match((await json(res)).error.message, new RegExp(expected));
  }
  assert.equal(h.provider.calls.length, 0);
});

test("valid parameter shapes across all five operations pass validation", () => {
  const okCases: Array<[string, Record<string, unknown>]> = [
    ["leagues", { id: 39, season: 2026, type: "league", current: "true" }],
    ["fixtures", { league: 203, season: 2026, from: "2026-12-01", to: "2026-12-08", page: 2 }],
    ["fixtures", { ids: "1-2-3", matchStatus: "live" }],
    ["fixtures", { live: "all" }],
    ["fixtures", { last: 5, team: 42 }],
    ["fixtureDetail", { id: 215662 }],
    ["lineups", { fixture: 215662, team: 42, type: "startXI" }],
    ["events", { fixture: 215662, type: "goal" }],
  ];
  for (const [op, params] of okCases) {
    const outcome = validateOperation(op, params);
    assert.ok(outcome.ok, `${op} ${JSON.stringify(params)}: ${outcome.ok ? "" : outcome.message}`);
  }
});

test("client timezone is forwarded on fixtures and isolates the shared cache", async () => {
  // A device-local day query: date is the caller's calendar day and the
  // timezone tells the provider how to interpret it. The cache key must
  // carry both so two zones never share one entry.
  const ist = validateOperation("fixtures", { date: "2026-12-29", timezone: "Europe/Istanbul" });
  const utc = validateOperation("fixtures", { date: "2026-12-29", timezone: "UTC" });
  const plain = validateOperation("fixtures", { date: "2026-12-29" });
  assert.ok(ist.ok && utc.ok && plain.ok);
  assert.ok(ist.ok && ist.request.params.timezone === "Europe/Istanbul");
  assert.ok(ist.ok && ist.request.cacheKey.includes("timezone=Europe/Istanbul"));
  assert.ok(utc.ok && utc.request.cacheKey.includes("timezone=UTC"));
  assert.ok(plain.ok && !plain.request.cacheKey.includes("timezone")); // UTC added at call time
  assert.notEqual(ist.ok && ist.request.cacheKey, utc.ok && utc.request.cacheKey);

  const h = await harness();
  h.provider.responses = [
    { status: 200, body: h.provider.envelope([]) },
    { status: 200, body: h.provider.envelope([]) },
  ];
  assert.equal((await h.invoke(body("fixtures", { date: "2026-12-29", timezone: "Europe/Istanbul" }))).status, 200);
  assert.equal((await h.invoke(body("fixtures", { date: "2026-12-29", timezone: "UTC" }))).status, 200);
  // Both hit the provider (no shared cache entry) and the client value wins
  // over the server's UTC default.
  assert.equal(h.provider.calls.length, 2);
  assert.equal(h.provider.calls[0].url.searchParams.get("timezone"), "Europe/Istanbul");
  assert.equal(h.provider.calls[1].url.searchParams.get("timezone"), "UTC");

  for (
    const bad of [
      "Not A Zone",
      "Europe/Istanbul?x=1",
      "",
      "Europe/",
      "x".repeat(80),
      "Mars/Olympus_Mons", // well-shaped but not a real IANA zone
    ]
  ) {
    const badRes = await h.invoke(body("fixtures", { date: "2026-12-29", timezone: bad }));
    assert.equal(badRes.status, 400, `timezone "${bad}" must be rejected`);
  }
  // timezone alone is not a filter — it must not unlock an unfiltered query.
  const noFilter = await h.invoke(body("fixtures", { timezone: "Europe/Istanbul" }));
  assert.equal(noFilter.status, 400);
});

test("upstream target is fixed: no user-controlled URL, key header only", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope([]) }];
  const res = await h.invoke(body("fixtures", { round: "../../leagues?x=", league: 39, season: 2026 }));
  assert.equal(res.status, 200);
  const call = h.provider.calls[0];
  assert.equal(call.url.origin, "https://v3.football.api-sports.io");
  assert.equal(call.url.pathname, "/fixtures"); // path never user-controlled
  assert.equal(call.url.searchParams.get("round"), "../../leagues?x="); // value stays data
  assert.equal(call.url.searchParams.get("timezone"), "UTC"); // server-controlled
  assert.equal(call.apiKeyHeader, "SECRET-KEY-123");
});

test("timezone is sent only on /fixtures (live API rejects it elsewhere)", async () => {
  const h = await harness();
  h.provider.responses = [
    { status: 200, body: h.provider.envelope(leaguesResponse) },
    { status: 200, body: h.provider.envelope([]) },
    { status: 200, body: h.provider.envelope([]) },
  ];
  await h.invoke(body("leagues", { id: 39, current: "true" }));
  await h.invoke(body("lineups", { fixture: 123 }));
  await h.invoke(body("events", { fixture: 123 }));
  assert.equal(h.provider.calls[0].url.pathname, "/leagues");
  assert.equal(h.provider.calls[0].url.searchParams.get("timezone"), null);
  assert.equal(h.provider.calls[1].url.pathname, "/fixtures/lineups");
  assert.equal(h.provider.calls[1].url.searchParams.get("timezone"), null);
  assert.equal(h.provider.calls[2].url.pathname, "/fixtures/events");
  assert.equal(h.provider.calls[2].url.searchParams.get("timezone"), null);
});

// ---------------------------------------------------------------------------
// 3. Shared caching
// ---------------------------------------------------------------------------

test("second identical request is a cache hit; provider called once", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const first = await json(await h.invoke(body("leagues", { id: 39 })));
  const second = await json(await h.invoke(body("leagues", { id: 39 })));
  assert.equal(first.freshness, "miss");
  assert.equal(second.freshness, "hit");
  assert.equal(second.cached, true);
  assert.deepEqual(second.data, leaguesResponse);
  assert.equal(h.provider.calls.length, 1);
});

test("cache is shared across users (keyed by normalized request)", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const tokenA = await makeToken({ uid: "aaaaaaaa-0000-4000-8000-00000000000a" });
  const tokenB = await makeToken({ uid: "bbbbbbbb-0000-4000-8000-00000000000b" });
  await h.invoke(body("fixtures", { league: 39, season: 2026 }), { token: tokenA });
  const resB = await json(await h.invoke(body("fixtures", { league: 39, season: 2026 }), { token: tokenB }));
  assert.equal(resB.freshness, "hit");
  assert.equal(h.provider.calls.length, 1);
});

test("different parameters are different cache entries", async () => {
  const h = await harness();
  h.provider.responses = [
    { status: 200, body: h.provider.envelope(leaguesResponse) },
    { status: 200, body: h.provider.envelope([]) },
  ];
  await h.invoke(body("leagues", { id: 39 }));
  const res = await json(await h.invoke(body("leagues", { id: 203 })));
  assert.equal(res.freshness, "miss");
  assert.equal(h.provider.calls.length, 2);
});

test("TTL is match-status aware", async () => {
  // Live fixture detail gets the short TTL…
  let h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope([sampleFixture("1H")]) }];
  await h.invoke(body("fixtureDetail", { id: 123456 }));
  const liveEntry = [...h.store.entries.values()].find((e) => typeof e.value === "object" && (e.value as any).response !== undefined)!;
  const liveLogical = ((liveEntry.value as any).expiresAtMs - clock) / 1000;
  assert.equal(liveLogical, 300, "live fixtureDetail caps at one upstream call per 5 min (A10)");

  // …finished fixtures get a day…
  h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope([sampleFixture("FT")]) }];
  await h.invoke(body("fixtureDetail", { id: 123456 }));
  const finishedEntry = [...h.store.entries.values()].find((e) => typeof e.value === "object" && (e.value as any).response !== undefined)!;
  assert.equal(((finishedEntry.value as any).expiresAtMs - clock) / 1000, 24 * 3600);

  // …and the matchStatus hint covers payloads without embedded status (lineups).
  h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope([{ team: { id: 42 }, formation: "4-3-3" }]) }];
  await h.invoke(body("lineups", { fixture: 123456, matchStatus: "finished" }));
  const lineupEntry = [...h.store.entries.values()].find((e) => typeof e.value === "object" && (e.value as any).response !== undefined)!;
  assert.equal(((lineupEntry.value as any).expiresAtMs - clock) / 1000, 24 * 3600);

  // leagues stay long even though they contain no fixture status.
  h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  await h.invoke(body("leagues", { id: 39 }));
  const leagueEntry = [...h.store.entries.values()].find((e) => typeof e.value === "object" && (e.value as any).response !== undefined)!;
  assert.equal(((leagueEntry.value as any).expiresAtMs - clock) / 1000, 24 * 3600);
});

test("expired entries are refetched; stale fallback serves when provider fails", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  await h.invoke(body("leagues", { id: 39 }));

  advance(h, 60); // still inside leagues TTL → hit
  const mid = await json(await h.invoke(body("leagues", { id: 39 })));
  assert.equal(mid.freshness, "hit");
  assert.equal(h.provider.calls.length, 1);

  advance(h, 24 * 3600); // logical expiry passed, physical grace remains
  h.provider.responses = [{ status: 500, body: "boom" }];
  const stale = await h.invoke(body("leagues", { id: 39 }));
  const staleBody = await json(stale);
  assert.equal(stale.status, 200);
  assert.equal(staleBody.freshness, "stale");
  assert.equal(h.provider.calls.length, 2, "stale serving only happens after a refetch attempt");
});

// ---------------------------------------------------------------------------
// 4. Rate limiting and quota protection
// ---------------------------------------------------------------------------

test("per-user budget exhaustion returns normalized 429 (cache hits exempt)", async () => {
  const h = await harness({ userRateLimit: { calls: 2, windowSeconds: 60 } });
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const r1 = await h.invoke(body("leagues", { id: 39 }));
  const hit = await h.invoke(body("leagues", { id: 39 })); // cache hit: no budget spent
  const r2 = await h.invoke(body("leagues", { id: 203 }));
  const r3 = await h.invoke(body("leagues", { id: 2 }));
  assert.equal(r1.status, 200);
  assert.equal(hit.status, 200);
  assert.equal(r2.status, 200);
  assert.equal(r3.status, 429);
  const payload = await json(r3);
  assert.equal(payload.error.code, "rate_limited");
  assert.equal(payload.error.retryable, true);
  assert.ok(Number(r3.headers.get("retry-after")) > 0);

  // A different user keeps their own budget.
  const other = await makeToken({ uid: "bbbbbbbb-0000-4000-8000-00000000000b" });
  const rOther = await h.invoke(body("events", { fixture: 999 }), { token: other });
  assert.equal(rOther.status, 200);
});

test("rate limiter outage fails open (valid requests keep working)", async () => {
  const h = await harness();
  h.limiter.failures = 5;
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  const res = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(res.status, 200);
});

test("provider 429 triggers shared cooldown; uncached calls fail fast, cache still served", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 429, body: { errors: { rateLimit: "Too many requests. You have reached your per-minute request limit." }, response: [] } }];
  const res = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(res.status, 429);
  assert.equal((await json(res)).error.code, "rate_limited");

  const callsBefore = h.provider.calls.length;
  const second = await h.invoke(body("leagues", { id: 203 })); // uncached
  assert.equal(second.status, 429);
  assert.match((await json(second)).error.message, /cooldown/);
  assert.equal(h.provider.calls.length, callsBefore, "cooldown must short-circuit the provider");
});

test("daily quota is tracked from headers and guarded before fresh calls", async () => {
  const h = await harness();
  h.provider.responses = [{
    status: 200,
    body: h.provider.envelope(leaguesResponse),
    headers: { "x-ratelimit-requests-remaining": "0", "x-ratelimit-requests-limit": "100" },
  }];
  const first = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(first.status, 200); // the call that drained the quota still succeeds

  const guarded = await h.invoke(body("leagues", { id: 203 }));
  assert.equal(guarded.status, 503);
  const payload = await json(guarded);
  assert.equal(payload.error.code, "quota_exhausted");
  assert.equal(payload.error.retryable, true);
  assert.equal(h.provider.calls.length, 1, "guard must avoid spending more quota");

  // Cached data keeps working under quota exhaustion.
  const cached = await json(await h.invoke(body("leagues", { id: 39 })));
  assert.equal(cached.freshness, "hit");
});

test("provider quota error inside a 200 envelope maps to quota_exhausted", async () => {
  const h = await harness();
  h.provider.responses = [{
    status: 200,
    body: { get: "", parameters: {}, errors: { requests: "You have reached the requests limit for the day" }, results: 0, response: [] },
  }];
  const res = await h.invoke(body("fixtures", { league: 39, season: 2026 }));
  assert.equal(res.status, 503);
  assert.equal((await json(res)).error.code, "quota_exhausted");
});

// ---------------------------------------------------------------------------
// 5. Provider failure normalization
// ---------------------------------------------------------------------------

test("provider errors, timeouts and malformed bodies are normalized", async () => {
  let h = await harness();
  h.provider.responses = [{ status: 200, body: { errors: [{ league: "The league id does not exist" }], results: 0, response: [] } }];
  let res = await h.invoke(body("leagues", { id: 99999 }));
  assert.equal(res.status, 502);
  assert.equal((await json(res)).error.code, "provider_error");

  h = await harness();
  h.provider.responses = [{ status: 500, body: "Internal Server Error" }];
  res = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(res.status, 502);
  const broken = await json(res);
  assert.equal(broken.error.code, "provider_error");
  assert.equal(broken.error.retryable, true);

  h = await harness();
  h.provider.responses = [{ status: 200, body: "{not json" }];
  res = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(res.status, 502);
});

test("network failure normalizes to provider error, not a crash", async () => {
  const h = await harness();
  h.deps.fetch = (async () => { throw new Error("network down"); }) as typeof fetch;
  const res = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(res.status, 502);
  assert.equal((await json(res)).error.code, "provider_error");
});

test("cache store outage never breaks a valid request (fail open)", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope(leaguesResponse) }];
  h.store.failMode = true;
  const res = await h.invoke(body("leagues", { id: 39 }));
  assert.equal(res.status, 200);
  const payload = await json(res);
  assert.equal(payload.freshness, "miss");
});

// ---------------------------------------------------------------------------
// 6. Response contract
// ---------------------------------------------------------------------------

test("success payload shape is stable for clients", async () => {
  const h = await harness();
  h.provider.responses = [{ status: 200, body: h.provider.envelope([sampleFixture()]) }];
  const res = await h.invoke(body("fixtureDetail", { id: 123456 }));
  assert.equal(res.headers.get("content-type"), "application/json");
  assert.equal(res.headers.get("x-tacticlog-cache"), "miss");
  const payload = await json(res);
  assert.deepEqual(Object.keys(payload).sort(), ["cached", "data", "freshness", "operation", "paging", "provider"]);
  assert.equal(payload.provider, "api-football"); // clients tag journals with this
  assert.equal(payload.operation, "fixtureDetail");
  assert.equal(payload.data[0].fixture.id, 123456);
});
