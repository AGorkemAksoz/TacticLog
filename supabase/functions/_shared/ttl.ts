// Cache expiry policy per operation and match status.
//
// Numbers follow the provider's own "Recommended Calls" guidance
// (leagues ≈1/hour, live fixtures ≈1/minute, lineups ≈1/15 min) with extra
// margin because the cache is shared across all users. Everything is
// overridable through config.ttlOverrides / environment.

import type { OperationName } from "./types.ts";
import { HL_LEAGUE_IDS } from "./fallback.ts";
import { FINISHED_STATUSES, LIVE_STATUSES } from "./operations.ts";

export const DEFAULT_TTL_SECONDS: Record<OperationName, number> = {
  // Provider capability payload; recomputed hourly so window dates stay fresh.
  status: 3600,
  leagues: 24 * 3600, // relatively static competition information
  fixtures: 600, // fixture lists
  fixtureDetail: 300, // base value; refined by match status below
  lineups: 900, // updated every 15 minutes upstream
  events: 15, // live-relevant; static once finished
};

const LIVE_OVERRIDES: Partial<Record<OperationName, number>> = {
  // Live TTLs are floors for freshness but capped at one upstream call per
  // five minutes: the app polls once a minute, one shared server cache means
  // a two-hour live match costs ≤ 25 provider units — inside the free plan.
  fixtures: 300,
  fixtureDetail: 300,
  lineups: 900,
  events: 300,
};

const FINISHED_OVERRIDES: Partial<Record<OperationName, number>> = {
  fixtures: 3600,
  fixtureDetail: 24 * 3600,
  lineups: 24 * 3600,
  events: 24 * 3600,
};

/** AF league ids TacticLog delivers — the Highlightly mapping table is
 *  keyed by exactly this set (Super Lig 203, PL 39, UCL 2). */
const SUPPORTED_AF_LEAGUE_IDS = new Set(Object.keys(HL_LEAGUE_IDS).map(Number));

/** Classify a /fixtures (detail or list) provider payload by status short
 *  codes. A list spans every competition the provider key exposes, but the
 *  shared day cache is only ever read back for the app's enabled
 *  competitions — so only rows from those decide the class: an off-catalogue
 *  live match must not pin the day to the live TTL, and rows without a
 *  league id (single-fixture payloads) always count. ALL relevant rows are
 *  inspected: any live fixture keeps the day refreshing, and only an
 *  all-finished list is finished (reading the first row alone pinned a day
 *  with late kick-offs to the wrong TTL). Returns undefined when no status
 *  can be determined (empty or unrecognizable payload). */
export function classifyFixtureStatus(payload: unknown): "live" | "finished" | "scheduled" | undefined {
  const shorts = fixtureRows(payload)
    .filter((entry) => {
      const leagueID = entry.league?.id;
      return typeof leagueID !== "number" || SUPPORTED_AF_LEAGUE_IDS.has(leagueID);
    })
    .map((entry) => entry.fixture?.status?.short)
    .filter((short): short is string => typeof short === "string")
    .map((short) => short.toUpperCase());
  if (shorts.length === 0) return undefined;
  if (shorts.some((short) => LIVE_STATUSES.has(short))) return "live";
  if (shorts.every((short) => FINISHED_STATUSES.has(short))) return "finished";
  return "scheduled";
}

function fixtureRows(payload: unknown): { league?: { id?: number }; fixture?: { status?: { short?: string } } }[] {
  if (!Array.isArray(payload)) return [];
  return payload.filter(
    (entry): entry is { fixture?: { status?: { short?: string } } } =>
      Boolean(entry) && typeof entry === "object" && "fixture" in entry,
  );
}

/** Effective TTL for a response.
 *  - `hint` is the validated client-side match status (may be absent).
 *  - For fixture-bearing operations the response itself wins over the hint,
 *    because the provider status is authoritative. */
export function ttlSecondsFor(
  operation: OperationName,
  payload: unknown,
  hint: string | undefined,
  overrides: Partial<Record<OperationName, number>>,
): number {
  const base = overrides[operation] ?? DEFAULT_TTL_SECONDS[operation];
  if (operation === "leagues" || operation === "fixtures") {
    if (operation === "leagues") return base;
    const status = classifyFixtureStatus(payload);
    if (status === "live") return LIVE_OVERRIDES.fixtures ?? base;
    if (status === "finished") return FINISHED_OVERRIDES.fixtures ?? base;
    return base;
  }

  const status = classifyFixtureStatus(payload) ?? mapHint(hint);
  if (status === "live") return LIVE_OVERRIDES[operation] ?? base;
  if (status === "finished") return FINISHED_OVERRIDES[operation] ?? base;
  // lineups/events for scheduled fixtures: keep the moderate base TTL;
  // lineups appear 20–40 min before kick-off, events stay empty.
  return base;
}

function mapHint(hint: string | undefined): "live" | "finished" | "scheduled" | undefined {
  switch (hint) {
    case "live": return "live";
    case "halftime": return "live";
    case "finished": return "finished";
    case "scheduled": return "scheduled";
    default: return undefined;
  }
}
