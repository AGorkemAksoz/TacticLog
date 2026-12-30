// Highlightly season cache — one shared per-(league, season) fixture list
// answers every out-of-window date without touching the HL quota again.
//
// Rationale (2026-12 quota incident): the per-date fallback spent 6 HL
// requests per browsed day (3 leagues × 2 UTC dates) with a 10-minute TTL,
// so ordinary browsing drained the 100/day Basic quota and later dates then
// failed behind the guard. The whole 2026 season is small: PL 340 + SL 279 +
// UCL 234 fixtures = 10 paged requests in total, and every date of the
// season is then answered by filtering that list for the requested local
// day — zero upstream calls while the entry is fresh (12 h) or usable as
// stale (7 days).
//
// Rules implemented here:
// - Paged `/matches?leagueId&season&limit=100&offset=n` until `totalCount`
//   is covered; stored ONLY when the collected unique ids equal totalCount
//   (a partial list could silently hide fixtures).
// - Leagues are handled independently: one failing league degrades to its
//   stale copy, or to a `partial` response listing the others — a failed
//   league is never presented as "no matches".
// - Refreshes are leased through the shared rate-limit counter so parallel
//   requests/instances trigger at most one season load; kickoff-driven
//   refreshes are capped at one per hour per league.
// - A refresh is only started when the observed remaining daily quota can
//   afford its estimated pages (plus the standing guard), and paging stops
//   mid-flight when the headers say the rest would not fit.

import type { FunctionDeps, ProviderRequest, QuotaSnapshot } from "./types.ts";
import {
  HL_COOLDOWN_KEY,
  HL_LEAGUE_IDS,
  HL_QUOTA_GUARD_REMAINING,
  HL_QUOTA_KEY,
  hlLeagueTargets,
  hlSeasonForDate,
  localDayBounds,
} from "./fallback.ts";
import { hlFetch, hlFixtureToAF, type HLOutcome, type HLFixture } from "./highlightly.ts";

/** provider_cache key namespace for season entries. */
export const HL_SEASON_PREFIX = "football:hl-season:";
export const HL_SEASON_PAGE_LIMIT = 100;
/** Safety valve for paging; the full trio needs 10 pages today. */
export const HL_SEASON_MAX_PAGES = 12;
/** Logical freshness of a season entry. */
export const HL_SEASON_FRESH_SECONDS = 12 * 3600;
/** Physical lifetime: entries stay servable as `stale` this long. */
export const HL_SEASON_STALE_USABLE_SECONDS = 7 * 86_400;
/** Lease window deduplicating concurrent cold loads of one league. */
export const HL_SEASON_LOAD_LEASE_SECONDS = 120;
/** One kickoff-driven refresh per league per this window, at most. */
export const HL_SEASON_REFRESH_BUDGET_SECONDS = 3600;
/** After an unsuccessful load (incomplete paging, non-429 failure) new
 *  loads of that league+season stay blocked for this long. */
export const HL_SEASON_LOAD_BACKOFF_SECONDS = 30 * 60;
/** How long a request waits for another instance's in-flight refresh. */
export const HL_SEASON_WAIT_MS = 2000;
const HL_SEASON_POLL_MS = 250;
/** Assumed match length for the "cached copy predates the final whistle"
 *  trigger (kickoff + 2 h). */
export const HL_SEASON_KICKOFF_WATCH_MS = 2 * 60 * 60_000;

/** Minimum pages the first (unpaged) refresh of a league is expected to
 *  need — derived from the observed season sizes (PL 340, SL 279, UCL 234)
 *  with headroom for late additions. Unknown leagues assume the valve. */
export const HL_SEASON_DEFAULT_PAGES: Record<number, number> = {
  33973: 4, // Premier League
  173537: 3, // Süper Lig
  2486: 3, // Champions League
};

export interface HLSeasonEntry {
  /** Compact HL fixtures (unique ids == totalCount). */
  fixtures: HLFixture[];
  totalCount: number;
  fetchedAtMs: number;
  /** Logical freshness deadline; stale-serving until physical removal. */
  expiresAtMs: number;
}

export function seasonCacheKey(hlLeagueID: number, season: number): string {
  return `${HL_SEASON_PREFIX}${hlLeagueID}:${season}`;
}

/** Shared backoff marker after an unsuccessful load of a league+season. */
export function seasonBackoffKey(hlLeagueID: number, season: number): string {
  return `${seasonCacheKey(hlLeagueID, season)}:backoff`;
}

// ---------------------------------------------------------------------------
// Pure decision helpers (unit-tested without I/O)
// ---------------------------------------------------------------------------

export type SeasonNeed = "none" | "load" | "refresh";

/** The requested local calendar day, in epoch ms. */
export interface DayBounds {
  startMs: number;
  endMs: number;
}

/** Whether a fixture inside the requested day may predate its outcome:
 *  kickoff has passed, the copy does not show the match as settled, and the
 *  copy was fetched before the estimated final whistle. Fixtures outside
 *  `dayBounds` never trigger a reload — a match playing today says nothing
 *  about the (past or future) day being browsed. */
function kickoffWatchNeeded(entry: HLSeasonEntry, nowMs: number, dayBounds: DayBounds): boolean {
  return entry.fixtures.some((f) => {
    const kickoff = f.date === undefined ? Number.NaN : Date.parse(f.date);
    if (!Number.isFinite(kickoff) || kickoff > nowMs) return false;
    if (kickoff < dayBounds.startMs || kickoff >= dayBounds.endMs) return false;
    const desc = (f.state?.description ?? "").toLowerCase();
    if (/finish|complete|cancel|postpone|abandon/.test(desc)) return false;
    return entry.fetchedAtMs < kickoff + HL_SEASON_KICKOFF_WATCH_MS;
  });
}

/** What the cached entry for one league+season needs before it can answer
 *  the given local day: nothing, a reload (missing/expired — serve stale
 *  meanwhile), or a kickoff-driven refresh limited to fixtures inside
 *  `dayBounds` (data nominally fresh but a match of THAT day is in the air). */
export function seasonNeed(
  entry: HLSeasonEntry | null,
  nowMs: number,
  dayBounds: DayBounds,
): SeasonNeed {
  if (entry === null) return "load";
  if (entry.expiresAtMs <= nowMs) return "load";
  if (kickoffWatchNeeded(entry, nowMs, dayBounds)) return "refresh";
  return "none";
}

/** Estimated page cost of loading a league's season. */
export function estimatedSeasonPages(entry: HLSeasonEntry | null, hlLeagueID: number): number {
  if (entry !== null) return Math.ceil(entry.totalCount / HL_SEASON_PAGE_LIMIT);
  return HL_SEASON_DEFAULT_PAGES[hlLeagueID] ?? HL_SEASON_MAX_PAGES;
}

/** Strip fields the app never reads before persisting a season list. */
function compactFixture(f: HLFixture): HLFixture {
  return {
    id: f.id,
    date: f.date,
    round: f.round ?? null,
    state: f.state
      ? { clock: f.state.clock ?? null, score: f.state.score ?? null, description: f.state.description }
      : undefined,
    homeTeam: f.homeTeam ? { id: f.homeTeam.id, name: f.homeTeam.name, logo: f.homeTeam.logo } : undefined,
    awayTeam: f.awayTeam ? { id: f.awayTeam.id, name: f.awayTeam.name, logo: f.awayTeam.logo } : undefined,
    league: f.league ? { id: f.league.id, logo: f.league.logo, season: f.league.season } : undefined,
    venue: f.venue ? { name: f.venue.name, city: f.venue.city ?? null } : undefined,
  };
}

// ---------------------------------------------------------------------------
// Paged season fetch
// ---------------------------------------------------------------------------

export interface SeasonFetchResult {
  kind: "complete" | "incomplete" | "failed";
  fixtures?: HLFixture[];
  totalCount?: number;
  quota: QuotaSnapshot | null;
  outcome?: HLOutcome & { ok: false };
}

/**
 * Page `/matches?leagueId&season` until `totalCount` unique ids are
 * collected. Completeness is provable only when the collected count equals
 * the server-reported total; anything else (error, short page, guard stop,
 * missing pagination) comes back `incomplete`/`failed` so the caller can
 * keep the previous entry instead of caching a list that hides fixtures.
 */
export async function fetchLeagueSeason(
  deps: FunctionDeps,
  hlLeagueID: number,
  season: number,
): Promise<SeasonFetchResult> {
  const collected = new Map<number, HLFixture>();
  let total: number | null = null;
  let quota: QuotaSnapshot | null = null;

  for (let page = 0; page < HL_SEASON_MAX_PAGES; page++) {
    const outcome = await hlFetch(deps, "/matches", {
      leagueId: String(hlLeagueID),
      season: String(season),
      limit: String(HL_SEASON_PAGE_LIMIT),
      offset: String(page * HL_SEASON_PAGE_LIMIT),
    });
    if (!outcome.ok) {
      if (outcome.quota) quota = outcome.quota; // 429 headers still describe the day
      return { kind: "failed", quota, outcome };
    }
    if (outcome.quota) quota = outcome.quota;
    const data = Array.isArray(outcome.data) ? (outcome.data as HLFixture[]) : [];
    for (const fixture of data) {
      if (typeof fixture.id === "number") collected.set(fixture.id, fixture);
    }
    if (typeof outcome.pagination?.totalCount === "number") total = outcome.pagination.totalCount;
    if (total === null) return { kind: "incomplete", quota }; // cannot prove completeness
    if (collected.size >= total) break;
    if (data.length === 0) {
      deps.log(`highlightly season ${hlLeagueID}: upstream ended at ${collected.size}/${total}`);
      return { kind: "incomplete", quota };
    }
    // Re-check affordability with the freshest header before the next page.
    const pagesLeft = Math.ceil((total - collected.size) / HL_SEASON_PAGE_LIMIT);
    const remaining = quota?.remainingDay ?? null;
    if (remaining !== null && remaining - pagesLeft < HL_QUOTA_GUARD_REMAINING) {
      deps.log(`highlightly season ${hlLeagueID}: quota guard stops paging at ${collected.size}/${total}`);
      return { kind: "incomplete", quota };
    }
  }

  if (total === null || collected.size !== total) {
    deps.log(`highlightly season ${hlLeagueID}: finished paging with ${collected.size}/${total ?? "?"} collected`);
    return { kind: "incomplete", quota };
  }
  return {
    kind: "complete",
    fixtures: [...collected.values()].map(compactFixture),
    totalCount: total,
    quota,
  };
}

// ---------------------------------------------------------------------------
// Serve a fixtures request from the season cache
// ---------------------------------------------------------------------------

export type HLSeasonServe =
  | {
    ok: true;
    response: Record<string, unknown>[];
    /** True when a league could not provide fresh data (served stale or
     *  dropped) — the client shows a notice instead of implying coverage. */
    partial: boolean;
    /** True when at least one league was (re)loaded from HL — the handler
     *  reports the envelope as `miss`; a pure cache answer is a `hit`. */
    refreshed: boolean;
    quota: QuotaSnapshot | null;
  }
  | {
    ok: false;
    reason: "quota" | "cooldown" | "error";
    message: string;
    quota: QuotaSnapshot | null;
  };

interface LeagueOutcome {
  afLeagueID: number;
  status: "fresh" | "stale" | "failed";
  fixtures: HLFixture[];
  blockedBy: "quota" | "cooldown" | null;
}

async function safeCacheGet<T>(deps: FunctionDeps, key: string): Promise<T | null> {
  try {
    const hit = await deps.cache.get(key);
    return hit === null ? null : (hit.value as T);
  } catch (err) {
    deps.log(`season cache get failed (${key}): ${String(err)}`);
    return null;
  }
}

async function safeCacheSet(deps: FunctionDeps, key: string, value: unknown, ttlSeconds: number): Promise<void> {
  try {
    await deps.cache.set(key, value, ttlSeconds);
  } catch (err) {
    deps.log(`season cache set failed (${key}): ${String(err)}`);
  }
}

/** Wait briefly for a lease holder (another request/instance) to publish
 *  its refresh result instead of failing the caller outright. Bounded by
 *  poll count, not the injected clock: tests run on a frozen clock. */
async function waitForEntry(deps: FunctionDeps, key: string): Promise<HLSeasonEntry | null> {
  const polls = Math.max(1, Math.ceil(HL_SEASON_WAIT_MS / HL_SEASON_POLL_MS));
  for (let attempt = 0; attempt < polls; attempt++) {
    await new Promise((resolve) => setTimeout(resolve, HL_SEASON_POLL_MS));
    const entry = await safeCacheGet<HLSeasonEntry>(deps, key);
    if (entry !== null) return entry;
  }
  return null;
}

/**
 * Answer a validated `fixtures` list request (single local day) entirely
 * from per-league season entries, refreshing them as needed under the
 * shared quota/cooldown guards. Returns AF-shaped fixtures plus a
 * `partial` flag; `ok:false` means nothing could be served and the handler
 * decides the error (quota_exhausted / rate_limited / provider_error).
 */
export async function serveFixturesFromSeasonCache(
  deps: FunctionDeps,
  request: ProviderRequest,
): Promise<HLSeasonServe> {
  const now = deps.now();
  const date = request.params.date;
  const targets = date !== undefined ? hlLeagueTargets(request) : null;
  if (date === undefined || targets === null || targets.length === 0) {
    return { ok: false, reason: "error", message: "season cache cannot answer this request", quota: null };
  }
  const timezone = request.params.timezone ?? "UTC";
  const bounds = localDayBounds(date, timezone);
  const season = hlSeasonForDate(date);

  const cooldownUntil = await safeCacheGet<number>(deps, HL_COOLDOWN_KEY);
  const cooldownActive = cooldownUntil !== null && cooldownUntil > now;
  const quotaState = await safeCacheGet<{ remainingDay: number | null }>(deps, HL_QUOTA_KEY);
  const knownRemaining = quotaState?.remainingDay ?? null;

  // Plan every league first, in deterministic order: the refresh quota
  // budget must be allocated before any page fetch can consume it.
  interface LeaguePlan {
    afLeagueID: number;
    hlLeagueID: number;
    key: string;
    entry: HLSeasonEntry | null;
    action: "serve-fresh" | "serve-stale" | "fetch" | "wait" | "fail";
    blockedBy: "quota" | "cooldown" | null;
  }
  const plans: LeaguePlan[] = [];
  let budget = knownRemaining === null
    ? Number.POSITIVE_INFINITY
    : knownRemaining - HL_QUOTA_GUARD_REMAINING;

  for (const afLeagueID of targets) {
    const hlLeagueID = HL_LEAGUE_IDS[afLeagueID];
    const key = seasonCacheKey(hlLeagueID, season);
    const entry = await safeCacheGet<HLSeasonEntry>(deps, key);
    const need = seasonNeed(entry, now, bounds);
    const plan: LeaguePlan = {
      afLeagueID, hlLeagueID, key, entry,
      action: "serve-fresh", blockedBy: null,
    };
    plans.push(plan);
    if (need === "none") continue;

    if (cooldownActive) {
      plan.action = entry !== null ? "serve-stale" : "fail";
      plan.blockedBy = "cooldown";
      continue;
    }
    // An earlier load of this league+season ended unsuccessfully (incomplete
    // paging, upstream error): stay blocked until its backoff expires so a
    // broken upstream costs one attempt per window, not one per lease.
    const backoffUntil = await safeCacheGet<number>(deps, seasonBackoffKey(hlLeagueID, season));
    if (backoffUntil !== null && backoffUntil > now) {
      plan.action = entry !== null ? "serve-stale" : "fail";
      continue;
    }
    const pages = estimatedSeasonPages(entry, hlLeagueID);
    if (Number.isFinite(budget) && pages > budget) {
      deps.log(`highlightly season ${hlLeagueID}: remaining ${knownRemaining} cannot afford ${pages} pages`);
      plan.action = entry !== null ? "serve-stale" : "fail";
      plan.blockedBy = "quota";
      continue;
    }
    budget -= pages;

    // Lease the refresh through the shared counter: one loader per league
    // per window, across every instance. Kickoff-driven refreshes get the
    // hourly budget; loads (missing/expired) use a short dedupe lease so a
    // failed load retries quickly.
    const lease = await deps.rateLimiter
      .consume(
        need === "refresh"
          ? `hl-season-refresh:${hlLeagueID}:${season}`
          : `hl-season-load:${hlLeagueID}:${season}`,
        1,
        need === "refresh" ? HL_SEASON_REFRESH_BUDGET_SECONDS : HL_SEASON_LOAD_LEASE_SECONDS,
      )
      .catch((err) => {
        deps.log(`season lease failed open: ${String(err)}`);
        return { allowed: true, remaining: 1, retryAfterSeconds: 0 };
      });
    if (lease.allowed) plan.action = "fetch";
    else if (entry === null) plan.action = "wait";
    else {
      plan.action = "serve-stale";
      plan.blockedBy = null;
    }
  }

  // Execute refreshes concurrently; leagues stay independent.
  let lastQuota: QuotaSnapshot | null = null;
  const remember = (quota: QuotaSnapshot | null) => {
    if (quota !== null) lastQuota = quota;
  };

  const outcomes: LeagueOutcome[] = await Promise.all(plans.map(async (plan): Promise<LeagueOutcome> => {
    const servedFrom = (entry: HLSeasonEntry | null, status: "fresh" | "stale"): LeagueOutcome => ({
      afLeagueID: plan.afLeagueID,
      status,
      fixtures: entry?.fixtures ?? [],
      blockedBy: plan.blockedBy,
    });
    switch (plan.action) {
      case "serve-fresh":
        return servedFrom(plan.entry, "fresh");
      case "serve-stale":
        return servedFrom(plan.entry, "stale");
      case "fail":
        return { afLeagueID: plan.afLeagueID, status: "failed", fixtures: [], blockedBy: plan.blockedBy };
      case "wait": {
        const entry = await waitForEntry(deps, plan.key);
        if (entry === null) {
          return { afLeagueID: plan.afLeagueID, status: "failed", fixtures: [], blockedBy: plan.blockedBy };
        }
        return servedFrom(entry, entry.expiresAtMs > deps.now() ? "fresh" : "stale");
      }
      case "fetch": {
        const result = await fetchLeagueSeason(deps, plan.hlLeagueID, season);
        remember(result.quota);
        if (result.kind === "complete" && result.fixtures !== undefined) {
          const entry: HLSeasonEntry = {
            fixtures: result.fixtures,
            totalCount: result.totalCount ?? result.fixtures.length,
            fetchedAtMs: deps.now(),
            expiresAtMs: deps.now() + HL_SEASON_FRESH_SECONDS * 1000,
          };
          await safeCacheSet(deps, plan.key, entry, HL_SEASON_STALE_USABLE_SECONDS);
          return { afLeagueID: plan.afLeagueID, status: "fresh", fixtures: entry.fixtures, blockedBy: null };
        }
        if (result.kind === "failed" && result.outcome !== undefined) {
          const kind = result.outcome.kind;
          if (kind === "rate_limited") {
            // Short throttle: stand every HL refresh down briefly.
            const until = deps.now() + deps.config.providerCooldownSeconds * 1000;
            await safeCacheSet(deps, HL_COOLDOWN_KEY, until, deps.config.providerCooldownSeconds);
            return { afLeagueID: plan.afLeagueID, status: plan.entry !== null ? "stale" : "failed", fixtures: plan.entry?.fixtures ?? [], blockedBy: "cooldown" };
          }
          if (kind === "quota") {
            return { afLeagueID: plan.afLeagueID, status: plan.entry !== null ? "stale" : "failed", fixtures: plan.entry?.fixtures ?? [], blockedBy: "quota" };
          }
        }
        // Reaching here means an incomplete list or a non-429 failure (5xx,
        // timeout): retrying on every lease would spend the quota on a
        // broken upstream, so block this league+season for a while. 429s are
        // handled by their own cooldown/quota state above.
        await safeCacheSet(deps, seasonBackoffKey(plan.hlLeagueID, season),
          now + HL_SEASON_LOAD_BACKOFF_SECONDS * 1000, HL_SEASON_LOAD_BACKOFF_SECONDS);
        deps.log(`highlightly season ${plan.hlLeagueID}: load unsuccessful, backing off ` +
          `${HL_SEASON_LOAD_BACKOFF_SECONDS / 60} min`);
        return { afLeagueID: plan.afLeagueID, status: plan.entry !== null ? "stale" : "failed", fixtures: plan.entry?.fixtures ?? [], blockedBy: plan.blockedBy };
      }
    }
  }));

  const usable = outcomes.filter((l): l is LeagueOutcome & { status: "fresh" | "stale" } => l.status !== "failed");
  if (usable.length === 0) {
    const blocked = outcomes.map((l) => l.blockedBy);
    const reason = blocked.includes("quota")
      ? "quota" as const
      : blocked.includes("cooldown")
        ? "cooldown" as const
        : "error" as const;
    return {
      ok: false,
      reason,
      message: `highlightly season cache unavailable (${reason})`,
      quota: lastQuota,
    };
  }

  const response = usable
    .flatMap((league) => league.fixtures
      .filter((f) => {
        const ms = f.date === undefined ? Number.NaN : Date.parse(f.date);
        return Number.isFinite(ms) && ms >= bounds.startMs && ms < bounds.endMs;
      })
      .map((f) => hlFixtureToAF(f, league.afLeagueID, (m) => deps.log(m))))
    .sort((a, b) => String((a.fixture as { date?: string })?.date ?? "")
      .localeCompare(String((b.fixture as { date?: string })?.date ?? "")));

  const partial = outcomes.some((l) => l.status !== "fresh");
  const refreshed = plans.some((p) => p.action === "fetch");
  if (partial) {
    deps.log(`highlightly season ${season}: partial response (${outcomes
      .map((l) => `${l.afLeagueID}:${l.status}`).join(", ")})`);
  }
  return { ok: true, response, partial, refreshed, quota: lastQuota };
}
