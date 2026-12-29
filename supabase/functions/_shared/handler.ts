// Football proxy request pipeline.
//
//   authenticate → validate → shared cache → cooldown/quota guards
//   → per-user rate limit → provider → normalize + cache
//
// Cache and rate-limit state live behind injected interfaces. Production
// wires them to Postgres (shared across Edge Function instances); tests wire
// them to memory. All cache/state access is fail-open: a broken store
// degrades to uncached calls, never to a failed user request.

import type { ApiError, FunctionDeps, ProviderID, ProviderRequest, QuotaSnapshot, TacticLogErrorCode } from "./types.ts";
import { validateOperation } from "./operations.ts";
import { verifySessionJwt } from "./jwt.ts";
import { ttlSecondsFor } from "./ttl.ts";
import { callProvider, PROVIDER_COOLDOWN_KEY, type ProviderOutcome } from "./provider.ts";
import type { HLServeResult } from "./highlightly.ts";
import {
  afWindowSkipOutcome,
  buildStatusPayload,
  HL_COOLDOWN_KEY,
  HL_QUOTA_GUARD_REMAINING,
  HL_QUOTA_KEY,
  secondsUntilUtcMidnight,
  shouldFallbackToHighlightly,
  shouldSkipAPIFootball,
} from "./fallback.ts";
import { hlServeRequest } from "./highlightly.ts";
import { serveFixturesFromSeasonCache } from "./hl_season.ts";

const CACHE_PREFIX = "football:cache:";
const QUOTA_KEY = "provider:quota";
const COOLDOWN_KEY = PROVIDER_COOLDOWN_KEY;
/** Key for the `status` operation's cached capability payload. */
const STATUS_CACHE_KEY = CACHE_PREFIX + "status:v1";
const STATUS_TTL_SECONDS = 3600;

interface CacheEntry {
  response: unknown;
  paging: unknown;
  /** Upstream that produced this payload. Absent on entries written before
   *  the Highlightly fallback existed → treated as "api-football". */
  provider?: ProviderID;
  /** Highlightly season-cache answer where at least one competition could
   *  not be refreshed — the client shows a notice instead of implying full
   *  coverage. */
  partial?: boolean;
  /** Logical expiry; between expiry and physical removal the entry may
   *  still be served as `stale` when the provider fails. */
  expiresAtMs: number;
}

function errorResponse(
  code: TacticLogErrorCode,
  message: string,
  status: number,
  retryable: boolean,
  retryAfterSeconds?: number,
): Response {
  const body: ApiError = { error: { code, message, retryable, retryAfterSeconds } };
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (retryAfterSeconds !== undefined) headers["retry-after"] = String(retryAfterSeconds);
  return new Response(JSON.stringify(body), { status, headers });
}

const ERROR_STATUS: Record<TacticLogErrorCode, number> = {
  unauthorized: 401,
  invalid_request: 400,
  rate_limited: 429,
  quota_exhausted: 503,
  provider_error: 502,
  provider_timeout: 504,
  internal: 500,
};

function ok(entry: CacheEntry, freshness: "hit" | "miss" | "stale", request: ProviderRequest): Response {
  return new Response(
    JSON.stringify({
      operation: request.operation,
      cached: freshness !== "miss",
      freshness,
      provider: entry.provider ?? "api-football",
      partial: entry.partial === true ? true : undefined,
      data: entry.response,
      paging: entry.paging ?? null,
    }),
    { status: 200, headers: { "content-type": "application/json", "x-tacticlog-cache": freshness } },
  );
}

export async function handleFootballRequest(req: Request, deps: FunctionDeps): Promise<Response> {
  const { cache, config, now, log } = deps;

  // Safe helpers: store failures must never break valid requests.
  const safeGet = <T>(key: string): Promise<T | null> =>
    cache.get(key).then((e) => (e === null ? null : (e.value as T))).catch((err) => {
      log(`cache get failed (${key}): ${String(err)}`);
      return null;
    });
  const safeSet = (key: string, value: unknown, ttlSeconds: number, expiresAtMs: number): Promise<void> =>
    // Physical lifetime extends past logical expiry so stale serving stays
    // possible; stores with hard TTLs evict at the physical end.
    cache.set(key, value, ttlSeconds).catch((err) => {
      log(`cache set failed (${key}): ${String(err)}`);
      void expiresAtMs;
    });

  try {
    return await route(req, deps, safeGet, safeSet);
  } catch (err) {
    log(`unhandled: ${String(err)}`);
    return errorResponse("internal", "unexpected function error", ERROR_STATUS.internal, true);
  }
}

async function route(
  req: Request,
  deps: FunctionDeps,
  safeGet: <T>(key: string) => Promise<T | null>,
  safeSet: (key: string, value: unknown, ttlSeconds: number, expiresAtMs: number) => Promise<void>,
): Promise<Response> {
  const { cache, config, now, log } = deps;

  // 1. Session: anonymous-authenticated users are fully valid callers.
  const authHeader = req.headers.get("authorization") ?? "";
  const token = authHeader.startsWith("Bearer ") ? authHeader.slice(7) : "";
  if (token.length === 0) {
    return errorResponse("unauthorized", "missing Supabase session token", ERROR_STATUS.unauthorized, false);
  }
  const claims = await verifySessionJwt(token, config.jwtKeys, now(), log);
  if (claims === null) {
    return errorResponse("unauthorized", "invalid or expired session token", ERROR_STATUS.unauthorized, false);
  }

  // 2. Body + strict operation allow-list.
  if (req.method !== "POST") {
    return errorResponse("invalid_request", "use POST with a JSON body", ERROR_STATUS.invalid_request, false);
  }
  let payload: { operation?: unknown; params?: unknown };
  try {
    payload = await req.json();
  } catch {
    return errorResponse("invalid_request", "body must be JSON", ERROR_STATUS.invalid_request, false);
  }
  const validation = validateOperation(payload.operation, payload.params);
  if (!validation.ok) {
    return errorResponse("invalid_request", validation.message, ERROR_STATUS.invalid_request, false);
  }
  const request = validation.request;

  // 2b. `status` answers provider capabilities from configuration alone —
  // no upstream call, so it never touches quota, cooldown or the provider
  // guards. Cached briefly; clients gate their date pickers on it.
  if (request.operation === "status") {
    const storedStatus = await safeGet<CacheEntry>(STATUS_CACHE_KEY);
    if (storedStatus !== null && storedStatus.expiresAtMs > now()) {
      return ok(storedStatus, "hit", request);
    }
    const statusEntry: CacheEntry = {
      response: buildStatusPayload(config, now()),
      paging: null,
      expiresAtMs: now() + STATUS_TTL_SECONDS * 1000,
    };
    await safeSet(STATUS_CACHE_KEY, statusEntry, STATUS_TTL_SECONDS, statusEntry.expiresAtMs);
    return ok(statusEntry, "miss", request);
  }

  // 3. Shared cache (keyed by normalized provider request + route).
  const cacheKey = CACHE_PREFIX + request.cacheKey;
  const stored = await cache.get(cacheKey).catch((err) => {
    log(`cache get failed: ${String(err)}`);
    return null;
  });
  let stale: CacheEntry | null =
    stored && typeof stored.value === "object" && stored.value !== null ? (stored.value as CacheEntry) : null;
  if (stale !== null && stale.expiresAtMs > now()) {
    return ok(stale, "hit", request);
  }

  // Shared helpers for both provider paths. Store failures stay fail-open.
  const consumeUserBudget = async (): Promise<{ allowed: boolean; remaining: number; retryAfterSeconds: number }> =>
    deps.rateLimiter
      .consume(`user:${claims.uid}`, config.userRateLimit.calls, config.userRateLimit.windowSeconds)
      .catch((err) => {
        log(`rate limiter failed: ${String(err)}`);
        return { allowed: true, remaining: -1, retryAfterSeconds: 0 };
      });

  type HLServeAttempt =
    | { status: "served"; result: HLServeResult }
    | { status: "blocked"; by: "quota" | "cooldown" };

  const serveHighlightly = async (): Promise<HLServeAttempt> => {
    // HL gets the same fail-closed treatment as AF: cooldown after a 429,
    // quota guard before the last requests are spent on doomed queries.
    const hlCooldown = await safeGet<number>(HL_COOLDOWN_KEY);
    if (hlCooldown !== null && hlCooldown > now()) return { status: "blocked", by: "cooldown" };
    const hlQuota = await safeGet<{ remainingDay: number | null }>(HL_QUOTA_KEY);
    if (hlQuota !== null && hlQuota.remainingDay !== null && hlQuota.remainingDay <= HL_QUOTA_GUARD_REMAINING) {
      log("highlightly quota guard active; fallback skipped");
      return { status: "blocked", by: "quota" };
    }
    return { status: "served", result: await hlServeRequest(deps, request) };
  };
  const rememberHLState = async (quota: QuotaSnapshot | null, kind?: string): Promise<void> => {
    // Daily-quota state must not outlive the UTC day it describes: keep it
    // until midnight so a spent day stays shut, and the reset day starts
    // clean without an hour of stale pessimism in the other direction.
    if (quota !== null) {
      const toMidnight = secondsUntilUtcMidnight(now());
      await safeSet(HL_QUOTA_KEY, quota, toMidnight, now() + toMidnight * 1000);
    }
    if (kind === "rate_limited") {
      await safeSet(HL_COOLDOWN_KEY, now() + config.providerCooldownSeconds * 1000,
        config.providerCooldownSeconds, now() + config.providerCooldownSeconds * 1000);
    }
  };
  const hlBlockedResponse = (by: "quota" | "cooldown"): Response =>
    by === "quota"
      ? errorResponse("quota_exhausted", "daily data limit reached; try again later",
        ERROR_STATUS.quota_exhausted, true, secondsUntilUtcMidnight(now()))
      : errorResponse("rate_limited", "highlightly provider cooling down", ERROR_STATUS.rate_limited, true,
        config.providerCooldownSeconds);

  // 3a. Season-cache route: out-of-window day queries (and HL-pinned day
  // queries) are answered from shared per-league season lists, so browsing
  // costs 0 HL requests while the lists are fresh. Results are not written
  // to the per-day cache — the season entry IS the cache, and re-filtering
  // it per request keeps kickoff-driven refreshes immediately visible.
  const seasonRoute = request.operation === "fixtures"
    && request.params.date !== undefined
    && config.highlightlyApiKey.length > 0
    && shouldSkipAPIFootball(request, config, now());
  if (seasonRoute) {
    const limit = await consumeUserBudget();
    if (!limit.allowed) {
      return errorResponse("rate_limited", "personal request budget exceeded", ERROR_STATUS.rate_limited, true,
        limit.retryAfterSeconds);
    }
    const served = await serveFixturesFromSeasonCache(deps, request);
    if (!served.ok) {
      await rememberHLState(served.quota);
      if (stale !== null) return ok(stale, "stale", request);
      if (served.reason === "error") {
        return errorResponse("provider_error", served.message, ERROR_STATUS.provider_error, true);
      }
      return hlBlockedResponse(served.reason);
    }
    await rememberHLState(served.quota);
    const entry: CacheEntry = {
      response: served.response, paging: null, provider: "highlightly",
      partial: served.partial || undefined, expiresAtMs: now(),
    };
    if (limit.remaining >= 0) log(`${request.operation}: user budget remaining ${limit.remaining}`);
    return ok(entry, served.refreshed ? "miss" : "hit", request);
  }

  // 3b. Pinned Highlightly route (`provider: "highlightly"`): the client
  // already knows this fixture came from HL — no AF attempt at all. Day
  // lists were already answered from the season cache above.
  if (request.providerRoute === "highlightly") {
    if (config.highlightlyApiKey.length === 0) {
      return errorResponse("provider_error", "highlightly provider is not configured", ERROR_STATUS.provider_error, false);
    }
    const attempt = await serveHighlightly();
    if (attempt.status === "blocked") {
      if (stale !== null) return ok(stale, "stale", request);
      return hlBlockedResponse(attempt.by);
    }
    const served = attempt.result;
    if (!served.ok) {
      await rememberHLState(served.outcome.quota, served.outcome.kind);
      if (stale !== null) return ok(stale, "stale", request);
      if (served.outcome.kind === "rate_limited") {
        return errorResponse("rate_limited", served.outcome.message, ERROR_STATUS.rate_limited, true, served.outcome.retryAfterSeconds);
      }
      if (served.outcome.kind === "quota") {
        return errorResponse("quota_exhausted", served.outcome.message, ERROR_STATUS.quota_exhausted, true,
          served.outcome.retryAfterSeconds ?? secondsUntilUtcMidnight(now()));
      }
      if (served.outcome.kind === "timeout") {
        return errorResponse("provider_timeout", served.outcome.message, ERROR_STATUS.provider_timeout, true);
      }
      return errorResponse("provider_error", served.outcome.message, ERROR_STATUS.provider_error, true);
    }
    await rememberHLState(served.quota);
    const limit = await consumeUserBudget();
    const ttl = served.ttlHintSeconds
      ?? ttlSecondsFor(request.operation, served.response, request.matchStatusHint, config.ttlOverrides);
    const entry: CacheEntry = {
      response: served.response, paging: null, provider: "highlightly", expiresAtMs: now() + ttl * 1000,
    };
    await safeSet(cacheKey, entry, ttl + config.staleGraceSeconds, entry.expiresAtMs);
    if (limit.remaining >= 0) log(`${request.operation}: user budget remaining ${limit.remaining}`);
    return ok(entry, "miss", request);
  }

  // 4. Fail-closed AF guards so one busy device cannot burn the shared
  // quota. Skipped when the date is deterministically outside the AF plan
  // window and Highlightly is configured to answer instead.
  const skipAF = shouldSkipAPIFootball(request, config, now());
  if (!skipAF) {
    const cooldownUntil = await safeGet<number>(COOLDOWN_KEY);
    if (cooldownUntil !== null && cooldownUntil > now()) {
      if (stale !== null) return ok(stale, "stale", request);
      return errorResponse(
        "rate_limited",
        "provider rate limit cooldown active",
        ERROR_STATUS.rate_limited,
        true,
        Math.ceil((cooldownUntil - now()) / 1000),
      );
    }

    const quota = await safeGet<{ remainingDay: number | null }>(QUOTA_KEY);
    if (quota !== null && quota.remainingDay !== null && quota.remainingDay <= config.quotaGuardRemaining) {
      if (stale !== null) return ok(stale, "stale", request);
      return errorResponse(
        "quota_exhausted",
        "provider daily quota exhausted; try again later",
        ERROR_STATUS.quota_exhausted,
        true,
        secondsUntilUtcMidnight(now()),
      );
    }
  }

  // 5. Per-user budget (cross-instance counter, not just in-memory).
  const limit = await consumeUserBudget();
  if (!limit.allowed) {
    return errorResponse(
      "rate_limited",
      "personal request budget exceeded",
      ERROR_STATUS.rate_limited,
      true,
      limit.retryAfterSeconds,
    );
  }

  // 6. Provider call — API-Football first, unless skipped above.
  let outcome: ProviderOutcome = skipAF ? afWindowSkipOutcome(now()) : await (async () => {
    const afOutcome = await callProvider(deps, request);
    if (!afOutcome.ok && afOutcome.quota !== null) {
      await safeSet(QUOTA_KEY, afOutcome.quota, 3600, now() + 3600_000);
    }
    if (!afOutcome.ok && afOutcome.kind === "rate_limited") {
      await safeSet(COOLDOWN_KEY, now() + config.providerCooldownSeconds * 1000,
        config.providerCooldownSeconds, now() + config.providerCooldownSeconds * 1000);
    }
    return afOutcome;
  })();

  // 6b. Highlightly fallback (policy in fallback.ts): plan-window rejections,
  // quota, 429/5xx, timeouts and successful-but-empty lists may still be
  // answered by HL; 400/401/403 never are. A HL success is cached under the
  // same request key (provider-tagged) so later requests don't re-spend HL.
  let hlBlockedBy: "quota" | "cooldown" | null = null;
  if (shouldFallbackToHighlightly(request, config, outcome)) {
    const attempt = await serveHighlightly();
    if (attempt.status === "blocked") {
      hlBlockedBy = attempt.by;
    } else {
      const served = attempt.result;
      if (served.ok) {
        await rememberHLState(served.quota);
        const ttl = served.ttlHintSeconds
          ?? ttlSecondsFor(request.operation, served.response, request.matchStatusHint, config.ttlOverrides);
        const hlEntry: CacheEntry = {
          response: served.response, paging: null, provider: "highlightly", expiresAtMs: now() + ttl * 1000,
        };
        await safeSet(cacheKey, hlEntry, ttl + config.staleGraceSeconds, hlEntry.expiresAtMs);
        if (limit.remaining >= 0) log(`${request.operation}: user budget remaining ${limit.remaining}`);
        return ok(hlEntry, "miss", request);
      }
      await rememberHLState(served.outcome.quota, served.outcome.kind);
      if (served.outcome.kind === "quota") hlBlockedBy = "quota";
      if (served.outcome.kind === "rate_limited") hlBlockedBy = "cooldown";
      log(`highlightly fallback failed (${served.outcome.kind}): ${served.outcome.message}`);
    }
  }

  // 7. Serve the API-Football outcome (success cached; errors pass through).
  if (!outcome.ok) {
    if (stale !== null) return ok(stale, "stale", request);
    // The HL fallback exists precisely so an AF hiccup does not become a
    // user-facing dead end; when HL is the side that cannot answer because
    // its daily quota is spent, say so — with the real retry time — rather
    // than echoing the (misleading) AF error.
    if (hlBlockedBy === "quota") {
      return errorResponse("quota_exhausted", "daily data limit reached; try again later",
        ERROR_STATUS.quota_exhausted, true, secondsUntilUtcMidnight(now()));
    }
    if (outcome.kind === "rate_limited") {
      return errorResponse("rate_limited", outcome.message, ERROR_STATUS.rate_limited, true, outcome.retryAfterSeconds);
    }
    if (outcome.kind === "quota") {
      return errorResponse("quota_exhausted", outcome.message, ERROR_STATUS.quota_exhausted, true,
        secondsUntilUtcMidnight(now()));
    }
    if (outcome.kind === "timeout") {
      return errorResponse("provider_timeout", outcome.message, ERROR_STATUS.provider_timeout, true,
        outcome.retryAfterSeconds);
    }
    return errorResponse("provider_error", outcome.message, ERROR_STATUS.provider_error, true);
  }

  if (outcome.quota !== null) {
    await safeSet(QUOTA_KEY, outcome.quota, 3600, now() + 3600_000);
  }
  const ttl = ttlSecondsFor(request.operation, outcome.response, request.matchStatusHint, config.ttlOverrides);
  const entry: CacheEntry = {
    response: outcome.response, paging: outcome.paging, provider: "api-football", expiresAtMs: now() + ttl * 1000,
  };
  await safeSet(cacheKey, entry, ttl + config.staleGraceSeconds, entry.expiresAtMs);

  if (limit.remaining >= 0) {
    // Only noisy in test/dev; kept cheap in production.
    log(`${request.operation}: user budget remaining ${limit.remaining}`);
  }
  return ok(entry, "miss", request);
}

/** Re-exported for callers/tests; the policy itself lives in fallback.ts. */
export { secondsUntilUtcMidnight } from "./fallback.ts";

export type { CacheEntry, ProviderRequest };
