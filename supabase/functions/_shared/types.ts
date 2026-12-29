// Shared types for the TacticLog football Edge Function.
//
// The core is runtime-agnostic (Web APIs + .ts imports only) so the exact
// code that runs on Deno is the code exercised by `node --test`. Deno-only
// wiring (Deno.serve, service-role Supabase client) lives in football/index.ts.

import type { JwtKeySource } from "./jwt.ts";

/** Normalized error codes returned to clients. */
export type TacticLogErrorCode =
  | "unauthorized" // missing/invalid/expired Supabase session token
  | "invalid_request" // unknown operation or failed parameter validation
  | "rate_limited" // per-user call budget or provider per-minute limit
  | "quota_exhausted" // provider daily quota exhausted (fail-closed)
  | "provider_error" // provider returned errors / non-2xx
  | "provider_timeout" // provider timed out
  | "internal";

export interface ApiError {
  error: {
    code: TacticLogErrorCode;
    message: string;
    /** Client may retry the same request later. */
    retryable: boolean;
    retryAfterSeconds?: number;
  };
}

/** Provider quota snapshot parsed from API-FOOTBALL response headers. */
export interface QuotaSnapshot {
  remainingDay: number | null;
  limitDay: number | null;
  remainingMinute: number | null;
  limitMinute: number | null;
  observedAtMs: number;
}

/** Cross-instance key/value store (Postgres in production). */
export interface KVStore {
  get(key: string): Promise<{ value: unknown; expiresAtMs: number } | null>;
  set(key: string, value: unknown, ttlSeconds: number): Promise<void>;
}

/** Cross-instance atomic rate-limit counter (Postgres RPC in production). */
export interface RateLimiter {
  consume(
    bucket: string,
    maxCalls: number,
    windowSeconds: number,
  ): Promise<{ allowed: boolean; remaining: number; retryAfterSeconds: number }>;
}

export interface FunctionConfig {
  /** API-FOOTBALL key. Never leaves the function boundary. */
  providerApiKey: string;
  /** Highlightly key for the fallback provider. Empty string disables the
   *  fallback entirely (the proxy then behaves exactly like AF-only). */
  highlightlyApiKey: string;
  /** Session-JWT key material: platform JWKS (asymmetric ES256, the current
   *  default) and/or the optional legacy HS256 project secret. */
  jwtKeys: JwtKeySource;
  /** Per-user call budget. */
  userRateLimit: { calls: number; windowSeconds: number };
  /** Refuse fresh provider calls below this remaining-daily-quota level. */
  quotaGuardRemaining: number;
  /** Hard cooldown applied to fresh calls after a provider 429. */
  providerCooldownSeconds: number;
  /** Stale entries remain servable this long after their logical expiry. */
  staleGraceSeconds: number;
  /** Per-operation cache TTL overrides (seconds). */
  ttlOverrides: Partial<Record<OperationName, number>>;
  /** Timeout applied to provider requests. */
  providerTimeoutMs: number;
}

export type OperationName =
  | "status"
  | "leagues"
  | "fixtures"
  | "fixtureDetail"
  | "lineups"
  | "events";

/** Which upstream serves an "auto" (default) request. */
export type ProviderRoute = "auto" | "highlightly";

/** Identifier of an upstream data provider, echoed on every success
 *  envelope so clients can tag derived data (journals) with its source. */
export type ProviderID = "api-football" | "highlightly";

/** Normalized, validated upstream request. */
export interface ProviderRequest {
  operation: OperationName;
  /** Fixed allow-listed path, e.g. "/fixtures". Empty for provider-less
   *  operations like "status". */
  path: string;
  /** Validated query parameters only. */
  params: Record<string, string>;
  /** Stable shared cache key derived from operation + params (+ route). */
  cacheKey: string;
  /** Client hint from the `provider` parameter. "auto" runs the default
   *  API-Football pipeline (with Highlightly fallback where eligible);
   *  "highlightly" pins the request to Highlightly without an AF attempt. */
  providerRoute: ProviderRoute;
  /** Optional client hint so TTLs can match match status. */
  matchStatusHint?: string;
}

export interface FunctionDeps {
  fetch: typeof globalThis.fetch;
  cache: KVStore;
  rateLimiter: RateLimiter;
  config: FunctionConfig;
  now: () => number;
  log: (message: string) => void;
}
