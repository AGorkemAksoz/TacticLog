// Supabase Edge Function entrypoint for the football data proxy.
//
// Deploy name: `football` (POST /football with {operation, params}).
// Secrets (set with `supabase secrets set`, never in the client):
//   API_FOOTBALL_KEY   API-Football v3 key
// Managed by the platform automatically:
//   SUPABASE_JWKS          JWT signing keys (asymmetric ES256, current default)
//   SUPABASE_JWT_SECRET    legacy HS256 secret (only on legacy projects)
// Platform-level JWT verification (verify_jwt = true) stays enabled; the
// function re-verifies sessions itself as defense in depth.
//
// Cache and rate limiting are stored in Postgres (provider_cache table +
// rate_limit_consume RPC, see migrations), so they are shared across all
// Edge Function instances and survive cold starts. A small in-memory layer
// in front of Postgres absorbs bursts within one instance.

// deno-lint-ignore-file no-explicit-any
import { createClient } from "npm:@supabase/supabase-js@2";
import { handleFootballRequest } from "../_shared/handler.ts";
import { keySourceFromEnv } from "../_shared/jwt.ts";
import type { FunctionConfig, FunctionDeps, KVStore, RateLimiter } from "../_shared/types.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const admin = createClient(SUPABASE_URL, SERVICE_ROLE_KEY, {
  auth: { persistSession: false },
});

/** Postgres-backed shared cache. RLS has no policies on provider_cache,
 *  so only this service-role client can read/write it. */
const pgStore: KVStore = {
  async get(key) {
    const { data, error } = await admin
      .from("provider_cache")
      .select("value, expires_at")
      .eq("request_key", key)
      .gt("expires_at", new Date().toISOString())
      .maybeSingle();
    if (error) throw new Error(error.message);
    if (data === null) return null;
    return { value: data.value, expiresAtMs: Date.parse(data.expires_at) };
  },
  async set(key, value, ttlSeconds) {
    const { error } = await admin.from("provider_cache").upsert({
      request_key: key,
      value,
      expires_at: new Date(Date.now() + ttlSeconds * 1000).toISOString(),
      updated_at: new Date().toISOString(),
    }, { onConflict: "request_key" });
    if (error) throw new Error(error.message);
  },
};

// Tiny per-instance read-through layer: cache reads dominate every refresh
// cycle, and this keeps them off Postgres without weakening the shared view
// (Postgres remains the source of truth for misses and writes).
function withMemoryFront(store: KVStore, ttlMs: number): KVStore {
  const mem = new Map<string, { value: unknown; expiresAtMs: number }>();
  return {
    async get(key) {
      const hit = mem.get(key);
      if (hit !== undefined && hit.expiresAtMs > Date.now()) return hit;
      const fresh = await store.get(key);
      if (fresh !== null && fresh.expiresAtMs - ttlMs > Date.now()) mem.set(key, fresh);
      return fresh;
    },
    async set(key, value, ttlSeconds) {
      mem.delete(key);
      await store.set(key, value, ttlSeconds);
    },
  };
}

/** Atomic fixed-window counter in Postgres; shared across instances. */
const rateLimiter: RateLimiter = {
  async consume(bucket, maxCalls, windowSeconds) {
    const { data, error } = await admin.rpc("rate_limit_consume", {
      p_bucket: bucket,
      p_window_seconds: windowSeconds,
      p_max_calls: maxCalls,
    });
    if (error) throw new Error(error.message);
    const row = Array.isArray(data) ? data[0] : data;
    return {
      allowed: Boolean(row?.allowed),
      remaining: Number(row?.remaining ?? 0),
      retryAfterSeconds: Number(row?.retry_after_seconds ?? windowSeconds),
    };
  },
};

const intEnv = (name: string, fallback: number): number => {
  const raw = Deno.env.get(name);
  const parsed = raw === undefined ? NaN : Number(raw);
  return Number.isFinite(parsed) ? parsed : fallback;
};

const config: FunctionConfig = {
  providerApiKey: Deno.env.get("API_FOOTBALL_KEY") ?? "",
  highlightlyApiKey: Deno.env.get("HIGHLIGHTLY_API_KEY") ?? "",
  jwtKeys: keySourceFromEnv(Deno.env),
  userRateLimit: { calls: intEnv("USER_RATE_LIMIT_CALLS", 30), windowSeconds: intEnv("USER_RATE_LIMIT_WINDOW", 60) },
  quotaGuardRemaining: intEnv("QUOTA_GUARD_REMAINING", 3),
  providerCooldownSeconds: intEnv("PROVIDER_COOLDOWN_SECONDS", 60),
  staleGraceSeconds: intEnv("STALE_GRACE_SECONDS", 3600),
  ttlOverrides: {},
  providerTimeoutMs: intEnv("PROVIDER_TIMEOUT_MS", 8000),
};

const deps: FunctionDeps = {
  fetch: globalThis.fetch,
  cache: withMemoryFront(pgStore, 5_000),
  rateLimiter,
  config,
  now: () => Date.now(),
  log: (message) => console.log(`[football] ${message}`),
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: {
        "access-control-allow-origin": req.headers.get("origin") ?? "*",
        "access-control-allow-methods": "POST, OPTIONS",
        "access-control-allow-headers": "authorization, apikey, content-type",
        "access-control-max-age": "86400",
      },
    });
  }
  if (config.providerApiKey.length === 0) {
    return new Response(JSON.stringify({
      error: { code: "internal", message: "API_FOOTBALL_KEY secret not set", retryable: false },
    }), { status: 500, headers: { "content-type": "application/json" } });
  }
  if (config.jwtKeys.jwks.length === 0 && !config.jwtKeys.legacySecret) {
    return new Response(JSON.stringify({
      error: { code: "internal", message: "no JWT signing keys configured (SUPABASE_JWKS)", retryable: false },
    }), { status: 500, headers: { "content-type": "application/json" } });
  }
  return handleFootballRequest(req, deps);
});
