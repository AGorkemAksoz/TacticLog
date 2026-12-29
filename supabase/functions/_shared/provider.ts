// API-FOOTBALL v3 client for the proxy. The upstream URL is a constant;
// only allow-listed paths from operations.ts can ever be requested.

import type { FunctionDeps, ProviderRequest, QuotaSnapshot } from "./types.ts";

const PROVIDER_BASE = "https://v3.football.api-sports.io";

export type ProviderOutcome =
  | { ok: true; response: unknown; paging: unknown; quota: QuotaSnapshot | null }
  | { ok: false; kind: "rate_limited" | "timeout" | "quota" | "error"; message: string; retryAfterSeconds?: number; httpStatus?: number; quota: QuotaSnapshot | null };

/** Parse the documented quota headers. Absent headers stay null. */
export function parseQuotaHeaders(headers: Headers, nowMs: number): QuotaSnapshot | null {
  const num = (name: string): number | null => {
    const raw = headers.get(name);
    return raw === null || !/^\d+$/.test(raw) ? null : Number(raw);
  };
  const quota: QuotaSnapshot = {
    remainingDay: num("x-ratelimit-requests-remaining"),
    limitDay: num("x-ratelimit-requests-limit"),
    remainingMinute: num("X-RateLimit-Remaining"),
    limitMinute: num("X-RateLimit-Limit"),
    observedAtMs: nowMs,
  };
  if (quota.remainingDay === null && quota.remainingMinute === null) return null;
  return quota;
}

const QUOTA_CACHE_KEY = "provider:quota";
export const PROVIDER_COOLDOWN_KEY = "provider:cooldown-until";

/** Perform one provider request. Never throws. */
export async function callProvider(
  deps: FunctionDeps,
  request: ProviderRequest,
): Promise<ProviderOutcome> {
  const { config, log } = deps;
  const url = new URL(request.path, PROVIDER_BASE);
  for (const [key, value] of Object.entries(request.params)) url.searchParams.set(key, value);
  // The proxy speaks UTC to the provider unless the client asked for a
  // specific timezone (validated allow-list parameter; see operations.ts).
  // Only /fixtures accepts the timezone parameter; /leagues,
  // /fixtures/lineups and /fixtures/events reject it outright.
  if (request.path === "/fixtures" && !request.params.timezone) {
    url.searchParams.set("timezone", "UTC");
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), config.providerTimeoutMs);
  let res: Response;
  try {
    res = await deps.fetch(url.toString(), {
      method: "GET",
      headers: { "x-apisports-key": config.providerApiKey },
      signal: controller.signal,
    });
  } catch (err) {
    clearTimeout(timer);
    const message = err instanceof Error && err.name === "AbortError"
      ? "provider request timed out"
      : "provider unreachable";
    log(`provider ${request.operation}: ${message}`);
    return { ok: false, kind: message.includes("timed out") ? "timeout" : "error", message, quota: null };
  }
  clearTimeout(timer);

  const quota = parseQuotaHeaders(res.headers, deps.now());

  if (res.status === 429) {
    return {
      ok: false,
      kind: "rate_limited",
      message: "provider per-minute rate limit reached",
      retryAfterSeconds: 60,
      httpStatus: 429,
      quota,
    };
  }
  if (res.status === 499) {
    return { ok: false, kind: "timeout", message: "provider request timeout (499)", retryAfterSeconds: 5, httpStatus: 499, quota };
  }
  if (!res.ok) {
    return { ok: false, kind: "error", message: `provider returned HTTP ${res.status}`, httpStatus: res.status, quota };
  }

  let body: unknown;
  try {
    body = await res.json();
  } catch {
    return { ok: false, kind: "error", message: "provider returned malformed JSON", quota };
  }

  // Documented envelope: { get, parameters, errors, results, paging, response }.
  // `errors` is [] or {} on success; a non-empty errors value explains a
  // failure even though HTTP was 200.
  const envelope = body as { errors?: unknown; response?: unknown; paging?: unknown; results?: unknown };
  const errors = envelope?.errors;
  const hasErrors = Array.isArray(errors)
    ? errors.length > 0
    : !!errors && typeof errors === "object" && Object.keys(errors).length > 0;
  if (hasErrors && (envelope.results === 0 || envelope.results === undefined)) {
    const detail = Array.isArray(errors) ? JSON.stringify(errors) : JSON.stringify(errors ?? {});
    // A daily-quota error is documented as an explicit quota message.
    if (/quota|limit reached|requests limit/i.test(detail)) {
      return { ok: false, kind: "quota", message: `provider daily quota exhausted: ${detail}`, quota };
    }
    return { ok: false, kind: "error", message: `provider rejected request: ${detail}`, quota };
  }

  return {
    ok: true,
    response: envelope?.response ?? [],
    paging: envelope?.paging,
    quota,
  };
}
