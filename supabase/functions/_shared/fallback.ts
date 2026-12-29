// Highlightly fallback policy — pure decision functions, no I/O.
//
// Rules (EVALUATION.md §11, verified by the 2026-12 availability spike):
// - API-Football success with fixtures  → serve API-Football.
// - API-Football success, empty list    → Highlightly may still know the day
//   (user-visible "day empty" is worse than one extra fallback call).
// - Plan-window rejection, quota, 429, 5xx, timeout, unreachable → eligible.
// - HTTP 400/401/403 (bad key / bad request) → never silently fallback.
// - Highlightly is only ever queried for competitions whose AF↔HL league
//   mapping is known, so normalized fixtures always carry correct AF ids.

import type { FunctionConfig, ProviderRequest, QuotaSnapshot } from "./types.ts";
import type { ProviderOutcome } from "./provider.ts";

export const HL_QUOTA_KEY = "highlightly:quota";
export const HL_COOLDOWN_KEY = "highlightly:cooldown-until";

/** Fail-closed guard: stop fallback attempts at this remaining-day level so
 *  one bad day cannot spend the very last HL requests on doomed queries. */
export const HL_QUOTA_GUARD_REMAINING = 2;

/** API-Football free plan answers `fixtures?date=` for a rolling window of
 *  today-1 … today+1 (verified: "try from 2026-12-28 to 2026-12-30" on
 *  2026-12-29). Dates outside it skip the AF call entirely when HL is
 *  configured — the answer is deterministic and every call costs quota. */
export const AF_WINDOW_PAST_DAYS = 1;
export const AF_WINDOW_FUTURE_DAYS = 1;

/** Window (UTC days, relative to today) reported as Highlightly's supported
 *  fixture range on the `status` operation. HL coverage extends back to
 *  2019, but a conservative window keeps browsing (and quota) bounded. */
export const HL_WINDOW_PAST_DAYS = 30;
export const HL_WINDOW_FUTURE_DAYS = 30;

/** Verified AF league id → Highlightly league id (spike §league mapping). */
export const HL_LEAGUE_IDS: Record<number, number> = {
  203: 173537, // Türkiye Süper Ligi
  39: 33973, // Premier League
  2: 2486, // UEFA Champions League
};

export const AF_LEAGUE_NAMES: Record<number, string> = {
  203: "Super Lig",
  39: "Premier League",
  2: "UEFA Champions League",
};

export const AF_LEAGUE_COUNTRIES: Record<number, string> = {
  203: "Turkey",
  39: "England",
  2: "World",
};

/** Which AF competitions a fallback list query may cover, or null when the
 *  request shape is not fallback-eligible. A `league` filter must be mapped;
 *  no filter means "the app's enabled competitions" → every mapped league. */
export function hlLeagueTargets(request: ProviderRequest): number[] | null {
  if (request.operation !== "fixtures") return null;
  if (request.params.date === undefined) return null; // date-less lists (live=…, next=…) stay AF-only
  const league = request.params.league;
  if (league !== undefined) {
    const mapped = HL_LEAGUE_IDS[Number(league)];
    return mapped === undefined ? [] : [Number(league)];
  }
  return Object.keys(HL_LEAGUE_IDS).map(Number);
}

/** Whether an AF outcome (or an AF empty success) makes the request
 *  eligible for a Highlightly attempt. */
export function shouldFallbackToHighlightly(
  request: ProviderRequest,
  config: FunctionConfig,
  outcome: ProviderOutcome | null,
): boolean {
  if (config.highlightlyApiKey.length === 0) return false;
  if (request.providerRoute === "highlightly") return false; // direct route needs no fallback
  if (hlLeagueTargets(request) === null) return false;
  if (hlLeagueTargets(request)!.length === 0) return false; // unmapped league → HL cannot answer
  if (outcome === null) return true; // AF skipped (deterministic outside its window)
  if (outcome.ok) {
    // Successful but empty fixture list: HL may still hold the day.
    return request.operation === "fixtures" && Array.isArray(outcome.response) && outcome.response.length === 0;
  }
  // 400/401/403 are client/key mistakes on our side — retrying at HL would
  // mask a broken deployment instead of fixing coverage.
  if (outcome.httpStatus !== undefined && [400, 401, 403].includes(outcome.httpStatus)) return false;
  return true; // plan-window rejection, quota, 429, 5xx, timeout, unreachable
}

/** Whether the AF call can be skipped outright: date is deterministically
 *  outside the free-plan window and HL is enabled to answer instead. */
export function shouldSkipAPIFootball(
  request: ProviderRequest,
  config: FunctionConfig,
  nowMs: number,
): boolean {
  if (config.highlightlyApiKey.length === 0) return false;
  if (request.operation !== "fixtures" || request.params.date === undefined) return false;
  const targets = hlLeagueTargets(request);
  if (targets === null || targets.length === 0) return false; // HL could not answer this shape
  return !afWindowDates(nowMs).includes(request.params.date);
}

/** The AF free-plan window as YYYY-MM-DD strings (UTC). */
export function afWindowDates(nowMs: number): string[] {
  return [
    utcDateOffset(nowMs, -AF_WINDOW_PAST_DAYS),
    utcDateOffset(nowMs, 0),
    utcDateOffset(nowMs, AF_WINDOW_FUTURE_DAYS),
  ];
}

/** Deterministic error for a date the AF plan can never answer. The message
 *  keeps the "try from <d1> to <d2>" shape the client maps onto its
 *  explicit date-restriction UI state (see ProxyErrorMapper). */
export function afWindowSkipOutcome(nowMs: number): ProviderOutcome {
  const dates = afWindowDates(nowMs);
  return {
    ok: false,
    kind: "error",
    message: `date outside API-Football plan window, try from ${dates[0]} to ${dates.at(-1)}`,
    quota: null,
  };
}

export function utcDateOffset(nowMs: number, days: number): string {
  return new Date(nowMs + days * 86_400_000).toISOString().slice(0, 10);
}

/** Whole seconds from `nowMs` until the next UTC midnight — the reset
 *  boundary of both providers' daily quotas (assumption for Highlightly,
 *  observed headers reset with the UTC day). Used as the lifetime of quota
 *  state so a spent day cannot leak into the next one. */
export function secondsUntilUtcMidnight(nowMs: number): number {
  const d = new Date(nowMs);
  const midnight = Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate() + 1);
  return Math.max(1, Math.round((midnight - nowMs) / 1000));
}

/** Highlightly season year for a calendar date: the European season running
 *  August → May, named by its starting year (2027-01-06 → 2026). Dates in
 *  January–July belong to the season that started the previous August. */
export function hlSeasonForDate(dateStr: string): number {
  const [year, month] = dateStr.split("-").map(Number);
  return month >= 8 ? year : year - 1;
}

// ---------------------------------------------------------------------------
// Calendar-day ↔ UTC date math for the HL `date` (UTC-bucketed) filter.
// ---------------------------------------------------------------------------

const offsetCache = new Map<string, Intl.DateTimeFormat>();
function dayPartsFormatter(tz: string): Intl.DateTimeFormat {
  let f = offsetCache.get(tz);
  if (!f) {
    f = new Intl.DateTimeFormat("en-US", {
      timeZone: tz,
      hourCycle: "h23",
      year: "numeric", month: "2-digit", day: "2-digit",
      hour: "2-digit", minute: "2-digit", second: "2-digit",
    });
    offsetCache.set(tz, f);
  }
  return f;
}

/** Offset (ms) of `tz` from UTC at the instant `utcMs`. */
export function tzOffsetMs(tz: string, utcMs: number): number {
  const parts = dayPartsFormatter(tz).formatToParts(new Date(utcMs));
  const at = (type: string) => Number(parts.find((p) => p.type === type)!.value);
  const asUtc = Date.UTC(at("year"), at("month") - 1, at("day"), at("hour") % 24, at("minute"), at("second"));
  return asUtc - Math.floor(utcMs / 1000) * 1000;
}

function wallTimeToUtc(tz: string, year: number, month: number, day: number): number {
  const naive = Date.UTC(year, month - 1, day);
  // Two fixed-point iterations converge for every real timezone (incl. DST edges).
  let ts = naive - tzOffsetMs(tz, naive);
  ts = naive - tzOffsetMs(tz, ts);
  return ts;
}

/** `[00:00, 24:00)` of local calendar day `dateStr` in `tz`, as UTC ms. */
export function localDayBounds(dateStr: string, tz: string): { startMs: number; endMs: number } {
  const [y, m, d] = dateStr.split("-").map(Number);
  const startMs = wallTimeToUtc(tz, y, m, d);
  const endMs = wallTimeToUtc(tz, y, m, d + 1);
  return { startMs, endMs };
}

/** UTC calendar dates that can contain instants of the local day — HL's
 *  `date` parameter is UTC-bucketed, so each of these needs one query.
 *  A 24-hour window touches at most two UTC dates. */
export function utcDatesForLocalDay(dateStr: string, tz: string): string[] {
  const { startMs, endMs } = localDayBounds(dateStr, tz);
  const first = new Date(startMs).toISOString().slice(0, 10);
  const last = new Date(endMs - 1).toISOString().slice(0, 10);
  return first === last ? [first] : [first, last];
}

// ---------------------------------------------------------------------------
// `status` operation payload (consumed by RemoteMatchProvider.supportedDateRange).
// ---------------------------------------------------------------------------

export function buildStatusPayload(config: FunctionConfig, nowMs: number): unknown {
  const hl = config.highlightlyApiKey.length > 0;
  return {
    providers: {
      "api-football": {
        configured: config.providerApiKey.length > 0,
        plan: "free",
        dateRange: { from: afWindowDates(nowMs)[0], to: afWindowDates(nowMs).at(-1) },
      },
      "highlightly": {
        configured: hl,
        plan: hl ? "basic" : null,
      },
    },
    /** Effective range the proxy can answer with data, or null when only
     *  the narrow AF window is available (clients keep their local gate). */
    supportedDateRange: hl
      ? {
        from: utcDateOffset(nowMs, -HL_WINDOW_PAST_DAYS),
        to: utcDateOffset(nowMs, HL_WINDOW_FUTURE_DAYS),
      }
      : null,
  };
}

export type { QuotaSnapshot };
