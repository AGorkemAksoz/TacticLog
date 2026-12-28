// Football proxy request pipeline.
//
//   authenticate → validate → shared cache → cooldown/quota guards
//   → per-user rate limit → provider → normalize + cache
//
// Cache and rate-limit state live behind injected interfaces. Production
// wires them to Postgres (shared across Edge Function instances); tests wire
// them to memory. All cache/state access is fail-open: a broken store
// degrades to uncached calls, never to a failed user request.

import type { ApiError, FunctionDeps, ProviderRequest, TacticLogErrorCode } from "./types.ts";
import { validateOperation } from "./operations.ts";
import { verifySessionJwt } from "./jwt.ts";
import { ttlSecondsFor } from "./ttl.ts";
import { callProvider, PROVIDER_COOLDOWN_KEY } from "./provider.ts";

const CACHE_PREFIX = "football:cache:";
const QUOTA_KEY = "provider:quota";
const COOLDOWN_KEY = PROVIDER_COOLDOWN_KEY;

interface CacheEntry {
  response: unknown;
  paging: unknown;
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

  // 3. Shared cache (keyed by normalized provider request).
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

  // 4. Fail-closed guards so one busy device cannot burn the shared quota.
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

  // 5. Per-user budget (cross-instance counter, not just in-memory).
  const limit = await deps.rateLimiter
    .consume(`user:${claims.uid}`, config.userRateLimit.calls, config.userRateLimit.windowSeconds)
    .catch((err) => {
      log(`rate limiter failed: ${String(err)}`);
      return { allowed: true, remaining: -1, retryAfterSeconds: 0 };
    });
  if (!limit.allowed) {
    return errorResponse(
      "rate_limited",
      "personal request budget exceeded",
      ERROR_STATUS.rate_limited,
      true,
      limit.retryAfterSeconds,
    );
  }

  // 6. Provider call.
  const outcome = await callProvider(deps, request);
  if (!outcome.ok) {
    if (outcome.quota !== null) {
      await safeSet(QUOTA_KEY, outcome.quota, 3600, now() + 3600_000);
    }
    if (outcome.kind === "rate_limited") {
      await safeSet(COOLDOWN_KEY, now() + config.providerCooldownSeconds * 1000,
        config.providerCooldownSeconds, now() + config.providerCooldownSeconds * 1000);
    }
    if (stale !== null) return ok(stale, "stale", request);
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

  // 7. Cache success and quota snapshot; both fail-open.
  if (outcome.quota !== null) {
    await safeSet(QUOTA_KEY, outcome.quota, 3600, now() + 3600_000);
  }
  const ttl = ttlSecondsFor(request.operation, outcome.response, request.matchStatusHint, config.ttlOverrides);
  const entry: CacheEntry = { response: outcome.response, paging: outcome.paging, expiresAtMs: now() + ttl * 1000 };
  await safeSet(cacheKey, entry, ttl + config.staleGraceSeconds, entry.expiresAtMs);

  if (limit.remaining >= 0) {
    // Only noisy in test/dev; kept cheap in production.
    log(`${request.operation}: user budget remaining ${limit.remaining}`);
  }
  return ok(entry, "miss", request);
}

export function secondsUntilUtcMidnight(nowMs: number): number {
  const d = new Date(nowMs);
  const midnight = Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate() + 1);
  return Math.max(1, Math.round((midnight - nowMs) / 1000));
}

export type { CacheEntry, ProviderRequest };
