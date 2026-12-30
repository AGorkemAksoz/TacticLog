// Highlightly Football API client + HL → API-Football response normalizer.
//
// Highlightly answers the same three surfaces the app consumes (fixture
// lists, fixture detail with events, lineups). Every payload is rewritten
// into the exact API-Football v3 wire shape the iOS client already decodes
// (APIFootballDTOs), with two provider-aware adjustments:
//   - `league.id` carries the *API-Football* league id (verified mapping in
//     fallback.ts), so competition filtering keeps working unchanged;
//   - fixture ids keep Highlightly's own space (~1.3e9) and are tagged
//     provider-side through the response envelope.
// The normalizer is total: unknown HL statuses/event types degrade to the
// same "safest value" the AF mapper uses instead of dropping fixtures.

import type { FunctionDeps, ProviderRequest, QuotaSnapshot } from "./types.ts";
import {
  AF_LEAGUE_COUNTRIES,
  AF_LEAGUE_NAMES,
  HL_LEAGUE_IDS,
  localDayBounds,
  secondsUntilUtcMidnight,
} from "./fallback.ts";

const HL_BASE = "https://soccer.highlightly.net";
const HL_PAGE_LIMIT = 100;
const HL_MAX_PAGES = 5; // safety valve: a league-date query is single-page in practice

/** Detail responses for kickoffs further out than this skip the lineups
 *  side-request (lineups appear 20–40 min before kickoff, so calling
 *  `/lineups` early spends quota for an empty answer) and are cached longer. */
export const HL_LINEUP_WINDOW_MS = 2 * 60 * 60_000;
/** Cache TTL applied to such far-future HL detail payloads (12 h). */
export const HL_FAR_FUTURE_DETAIL_TTL_SECONDS = 12 * 3600;
/** Once both XIs are complete (11+11) the lineup can only gain a coach
 *  sent off — re-fetching it every 5-min live poll is pure waste. Detail
 *  responses then reuse this payload instead of spending a `/lineups`
 *  request per poll (24 live polls: 48 HL calls → 25). */
const HL_LINEUPS_CACHE_PREFIX = "hl-lineups:";
const HL_LINEUPS_CACHE_TTL_SECONDS = 12 * 3600;

/** True when the raw `/lineups` payload lists 11 starters per side. */
function hlLineupsComplete(data: unknown): boolean {
  const typed = data as { homeTeam?: HLTeamLineup; awayTeam?: HLTeamLineup } | null;
  const starters = (side: HLTeamLineup | undefined) =>
    (side?.initialLineup ?? []).reduce((n, line) => n + (line?.length ?? 0), 0);
  return starters(typed?.homeTeam) >= 11 && starters(typed?.awayTeam) >= 11;
}

// ---------------------------------------------------------------------------
// Raw HL shapes (only the fields the normalizer reads).
// ---------------------------------------------------------------------------

interface HLTeamRef {
  id?: number;
  name?: string;
  logo?: string;
}
export interface HLFixture {
  id?: number;
  date?: string;
  round?: string | null;
  state?: { clock?: number | null; score?: { current?: string | null; penalties?: string | null } | null; description?: string };
  homeTeam?: HLTeamRef;
  awayTeam?: HLTeamRef;
  league?: { id?: number; name?: string; season?: number; logo?: string } | null;
  venue?: { name?: string | null; city?: string | null } | null;
  events?: HLEvent[] | null;
}
interface HLEvent {
  time?: string | number | null;
  type?: string | null;
  team?: HLTeamRef | null;
  player?: string | null;
  playerId?: number | null;
  assist?: string | null;
  substituted?: string | null;
}
interface HLLineupPlayer {
  id?: number;
  name?: string;
  number?: number | null;
  position?: string | null;
}
interface HLTeamLineup {
  id?: number;
  name?: string;
  logo?: string;
  formation?: string | null;
  initialLineup?: HLLineupPlayer[][] | null;
  substitutes?: HLLineupPlayer[] | null;
}
interface HLPagination {
  totalCount?: number;
  offset?: number;
  limit?: number;
}

// ---------------------------------------------------------------------------
// Fetch
// ---------------------------------------------------------------------------

export type HLOutcome =
  | { ok: true; data: unknown; pagination: HLPagination | null; quota: QuotaSnapshot | null }
  | {
    ok: false;
    kind: "rate_limited" | "timeout" | "quota" | "error";
    message: string;
    httpStatus?: number;
    retryAfterSeconds?: number;
    quota: QuotaSnapshot | null;
  };

/** Parse HL's per-UTC-day quota headers (`x-ratelimit-requests-*`). */
export function parseHLQuota(headers: Headers, nowMs: number): QuotaSnapshot | null {
  const num = (name: string): number | null => {
    const raw = headers.get(name);
    return raw === null || !/^\d+$/.test(raw) ? null : Number(raw);
  };
  const remainingDay = num("x-ratelimit-requests-remaining");
  const limitDay = num("x-ratelimit-requests-limit");
  if (remainingDay === null && limitDay === null) return null;
  return { remainingDay, limitDay, remainingMinute: null, limitMinute: null, observedAtMs: nowMs };
}

/** One HL GET. Never throws. Uses the shared timeout setting. */
export async function hlFetch(
  deps: FunctionDeps,
  path: string,
  params: Record<string, string>,
): Promise<HLOutcome> {
  const { config, log } = deps;
  const url = new URL(path, HL_BASE);
  for (const [key, value] of Object.entries(params)) url.searchParams.set(key, value);

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), config.providerTimeoutMs);
  let res: Response;
  try {
    res = await deps.fetch(url.toString(), {
      method: "GET",
      headers: { "x-rapidapi-key": config.highlightlyApiKey },
      signal: controller.signal,
    });
  } catch (err) {
    clearTimeout(timer);
    const message = err instanceof Error && err.name === "AbortError"
      ? "highlightly request timed out"
      : "highlightly unreachable";
    log(`highlightly ${path}: ${message}`);
    return { ok: false, kind: message.includes("timed out") ? "timeout" : "error", message, quota: null };
  }
  clearTimeout(timer);

  const quota = parseHLQuota(res.headers, deps.now());
  if (res.status === 429) {
    // Two very different 429s: the daily quota spent (remaining hits 0 —
    // pointless to retry before the next UTC day) versus a short per-minute
    // throttle (retry soon). Treat them apart so state and clients back off
    // by the right amount.
    if (quota?.remainingDay === 0) {
      return {
        ok: false, kind: "quota",
        message: "highlightly daily quota exhausted",
        retryAfterSeconds: secondsUntilUtcMidnight(deps.now()),
        httpStatus: 429, quota,
      };
    }
    const headerRetry = Number(res.headers.get("retry-after") ?? "");
    return {
      ok: false, kind: "rate_limited",
      message: "highlightly rate limit reached",
      retryAfterSeconds: Number.isFinite(headerRetry) && headerRetry > 0 ? headerRetry : 60,
      httpStatus: 429, quota,
    };
  }
  if (!res.ok) {
    return { ok: false, kind: "error", message: `highlightly returned HTTP ${res.status}`, httpStatus: res.status, quota };
  }
  try {
    const body = (await res.json()) as { data?: unknown; pagination?: HLPagination };
    // HL endpoints answer `{ data, pagination, plan }` (some detail/lineup
    // endpoints answer bare objects; `data ?? body` covers both shapes).
    return { ok: true, data: body?.data ?? body, pagination: body?.pagination ?? null, quota };
  } catch {
    return { ok: false, kind: "error", message: "highlightly returned malformed JSON", quota };
  }
}

// ---------------------------------------------------------------------------
// Normalizers: HL → API-Football wire shape
// ---------------------------------------------------------------------------

/** HL state → AF fixture.status short codes (mapper expectations verified
 *  against APIFootballMapper.mapStatus). */
export function hlStatusToAF(
  state: HLFixture["state"],
  onUnknown?: (description: string) => void,
): { short: string; long: string; elapsed: number | null } {
  const desc = (state?.description ?? "").toLowerCase();
  const clock = typeof state?.clock === "number" ? state.clock : null;
  if (desc.includes("finish") || desc.includes("complete")) return { short: "FT", long: "Match Finished", elapsed: clock ?? 90 };
  if (desc.includes("halftime") || desc.includes("half-time") || desc.includes("half time")) return { short: "HT", long: "Halftime", elapsed: 45 };
  // Knockout-phase states carry distinct AF codes; the iOS mapper treats
  // ET/BT/P as live and only PEN (a result) as finished, so folding these
  // into 1H/2H/NS would mis-stamp the fixture and its caches.
  if (desc.includes("extra time") || desc.includes("extra-time")) return { short: "ET", long: "Extra Time", elapsed: clock };
  if (desc.includes("break time") || desc.includes("half-time of extra")) return { short: "BT", long: "Break Time", elapsed: clock };
  if (desc.includes("penalt")) return { short: "P", long: "Penalties", elapsed: clock };
  if (desc.includes("interrupt")) return { short: "INT", long: "Interrupted", elapsed: clock };
  if (desc.includes("postpone")) return { short: "POSTP", long: "Postponed", elapsed: null };
  if (desc.includes("cancel")) return { short: "CANC", long: "Match Cancelled", elapsed: null };
  if (desc.includes("abandon")) return { short: "ABD", long: "Abandoned", elapsed: null };
  if (desc.includes("suspend")) return { short: "SUSP", long: "Match Suspended", elapsed: clock };
  if (desc.includes("first half")) return { short: "1H", long: "First Half", elapsed: clock };
  if (desc.includes("second half")) return { short: "2H", long: "Second Half", elapsed: clock };
  if (desc.includes("not started") || desc === "ns" || desc === "ns." || desc === "") {
    // Empty descriptions pre-match are normal noise, not a new state.
    return { short: "NS", long: "Not Started", elapsed: null };
  }
  if (desc.includes("in progress") || desc.includes("live") || clock !== null) {
    if (desc !== "in progress" && desc !== "live") onUnknown?.(state?.description ?? "");
    return { short: "LIVE", long: "Live", elapsed: clock };
  }
  onUnknown?.(state?.description ?? "");
  return { short: "NS", long: "Not Started", elapsed: null };
}

/** HL "2 - 4" score string → AF goals object. */
export function hlScoreToAF(current: string | null | undefined): { home: number; away: number } | null {
  const match = typeof current === "string" ? current.match(/^\s*(\d+)\s*-\s*(\d+)\s*$/) : null;
  return match ? { home: Number(match[1]), away: Number(match[2]) } : null;
}

/** HL folds stoppage time into the string ("90+3"); AF separates them. */
export function parseHLTime(time: string | number | null | undefined): { elapsed: number | null; extra: number | null } {
  const text = String(time ?? "").trim();
  const match = text.match(/^(\d{1,3})(?:\s*\+\s*(\d{1,2}))?/);
  if (!match) return { elapsed: null, extra: null };
  return { elapsed: Number(match[1]), extra: match[2] === undefined ? null : Number(match[2]) };
}

const HL_EVENT_MAP: Record<string, { type: string; detail: string }> = {
  "goal": { type: "Goal", detail: "Regular Goal" },
  "penalty": { type: "Goal", detail: "Penalty" },
  "penalty missed": { type: "Goal", detail: "Penalty Missed" },
  "own goal": { type: "Goal", detail: "Own Goal" },
  "yellow card": { type: "Card", detail: "Yellow Card" },
  "red card": { type: "Card", detail: "Red Card" },
  "second yellow card": { type: "Card", detail: "Yellow Second" },
  "second yellow": { type: "Card", detail: "Yellow Second" },
  "substitution": { type: "Subst", detail: "Substitution" },
  "var": { type: "Var", detail: "VAR Check" },
};

export function hlEventToAF(event: HLEvent): Record<string, unknown> {
  const key = (event.type ?? "").trim().toLowerCase();
  const mapped = HL_EVENT_MAP[key] ?? { type: "Unknown", detail: event.type ?? "Unknown" };
  const comments: string[] = [];
  if (event.assist) comments.push(`${event.assist} (assist)`);
  // Real HL payloads put the leaver in `player` and the newcomer in
  // `substituted` (captured 45': Lewis-Skelly out → Guimarães in), so the
  // human-readable comment must name `player` as the one coming off.
  if (event.substituted) comments.push(`${event.player ?? "?"} out, ${event.substituted} in`);
  // AF carries structured participants: goals put the assist in `assist`;
  // substitutions put the OUT (starter) player in `player` and the IN
  // (bench) player in `assist` — on both providers (HL natively marks the
  // leaver in `player` and the incoming player in `substituted`). Mirror
  // that so a single iOS mapper reads both providers.
  let assist: { id: number | null; name: string } | null = null;
  if (mapped.type === "Subst" && event.substituted) {
    assist = { id: null, name: event.substituted };
  } else if (mapped.type === "Goal" && event.assist) {
    assist = { id: null, name: event.assist };
  }
  return {
    time: (() => {
      const { elapsed, extra } = parseHLTime(event.time);
      return { elapsed, extra };
    })(),
    team: event.team ? { id: event.team.id ?? null, name: event.team.name ?? null } : null,
    player: event.player
      ? { id: event.playerId ?? null, name: event.player }
      : null,
    assist,
    type: mapped.type,
    detail: mapped.detail,
    comments: comments.length > 0 ? comments.join("; ") : null,
  };
}

const HL_POSITION_MAP: Record<string, string> = {
  goalkeeper: "G",
  defender: "D",
  midfielder: "M",
  forward: "F",
  attacker: "F",
};

/** HL groups starters by formation line; AF expresses the same geometry in
 *  `player.grid` as "row:col" (row 1 = GK line increasing outward, columns
 *  team-left → team-right). HL lines are ordered identically, so line and
 *  index map straight onto grid coordinates. Bench players carry no grid. */
function hlPlayerToAF(
  player: HLLineupPlayer,
  grid: { row: number; col: number } | null,
): Record<string, unknown> {
  const position = (player.position ?? "").trim().toLowerCase();
  return {
    player: {
      id: player.id ?? null,
      name: player.name ?? null,
      number: player.number ?? null,
      pos: HL_POSITION_MAP[position] ?? "M",
      grid: grid === null ? null : `${grid.row}:${grid.col}`,
    },
  };
}

function hlTeamLineupToAF(side: HLTeamLineup | undefined | null): Record<string, unknown> | null {
  if (!side || side.id === undefined) return null;
  const starters: Record<string, unknown>[] = [];
  (side.initialLineup ?? []).forEach((line, lineIndex) => {
    line.forEach((player, playerIndex) => {
      starters.push(hlPlayerToAF(player, { row: lineIndex + 1, col: playerIndex + 1 }));
    });
  });
  return {
    team: { id: side.id, name: side.name ?? null, logo: side.logo ?? null },
    formation: side.formation ?? null,
    startXI: starters,
    substitutes: (side.substitutes ?? []).map((player) => hlPlayerToAF(player, null)),
  };
}

export function hlLineupsToAF(lineups: unknown): Record<string, unknown>[] {
  const typed = lineups as { homeTeam?: HLTeamLineup; awayTeam?: HLTeamLineup } | null;
  const entries = [hlTeamLineupToAF(typed?.homeTeam), hlTeamLineupToAF(typed?.awayTeam)];
  return entries.filter((e): e is Record<string, unknown> => e !== null);
}

/** One HL fixture → one AF `/fixtures` list entry. */
export function hlFixtureToAF(
  entry: HLFixture,
  afLeagueID: number,
  log?: (message: string) => void,
): Record<string, unknown> {
  const status = hlStatusToAF(entry.state, log === undefined
    ? undefined
    : (d) => log(`highlightly: unrecognized fixture state "${d}"`));
  const goals = hlScoreToAF(entry.state?.score?.current);
  const finished = status.short === "FT";
  return {
    fixture: {
      id: entry.id ?? null,
      status,
      date: entry.date ?? null,
      venue: entry.venue?.name ? { name: entry.venue.name, city: entry.venue.city ?? null } : null,
      round: entry.round ?? null,
    },
    league: {
      id: afLeagueID, // AF id space: the client filters by enabled competitions
      name: AF_LEAGUE_NAMES[afLeagueID] ?? entry.league?.name ?? null,
      country: AF_LEAGUE_COUNTRIES[afLeagueID] ?? entry.league?.name ?? null,
      season: entry.league?.season ?? null,
      logo: entry.league?.logo ?? null,
      round: entry.round ?? null,
    },
    teams: {
      home: { id: entry.homeTeam?.id ?? null, name: entry.homeTeam?.name ?? null, logo: entry.homeTeam?.logo ?? null },
      away: { id: entry.awayTeam?.id ?? null, name: entry.awayTeam?.name ?? null, logo: entry.awayTeam?.logo ?? null },
    },
    goals,
    score: finished && goals ? { fulltime: goals, halftime: null } : null,
  };
}

/** HL `/matches/{id}` entry → AF `fixtureDetail` entry (events embedded,
 *  lineups attached when a lineup payload was fetched alongside). */
export function hlDetailToAF(
  entry: HLFixture,
  afLeagueID: number,
  lineupsPayload: unknown | null,
  log?: (message: string) => void,
): Record<string, unknown> {
  const detail = hlFixtureToAF(entry, afLeagueID, log);
  return {
    ...detail,
    events: (entry.events ?? []).map(hlEventToAF),
    lineups: lineupsPayload === null ? [] : hlLineupsToAF(lineupsPayload),
  };
}

// ---------------------------------------------------------------------------
// Fixture list for one local calendar day, one competition.
// ---------------------------------------------------------------------------

export type HLListResult =
  | { ok: true; fixtures: Record<string, unknown>[]; quota: QuotaSnapshot | null }
  | { ok: false; outcome: HLOutcome & { ok: false } };

/**
 * Query `leagueId + date + timezone` once — HL buckets the `date` filter in
 * the caller's timezone when `timezone` is supplied (spike §3: day-bucketing
 * verified exact), so the requested local calendar day is answered directly
 * instead of by the 1–2 UTC dates it spans. Pagination and de-dupe stay as a
 * defensive measure (HL ordering is not reliably date-ascending, spike §4),
 * and results are re-filtered to the local day so a mis-bucketed page can
 * never leak neighboring days into the answer.
 */
export async function hlFixturesForLocalDay(
  deps: FunctionDeps,
  afLeagueID: number,
  dateStr: string,
  timezone: string,
  hlLeagueID: number,
): Promise<HLListResult> {
  const depsLog = (message: string) => deps.log(message);
  const bounds = localDayBounds(dateStr, timezone);
  const byID = new Map<number, HLFixture>();
  let lastQuota: QuotaSnapshot | null = null;

  for (let page = 0; page < HL_MAX_PAGES; page++) {
    const offset = page * HL_PAGE_LIMIT;
    const outcome = await hlFetch(deps, "/matches", {
      leagueId: String(hlLeagueID),
      date: dateStr,
      timezone,
      limit: String(HL_PAGE_LIMIT),
      offset: String(offset),
    });
    if (!outcome.ok) return { ok: false, outcome };
    if (outcome.quota) lastQuota = outcome.quota;
    const data = Array.isArray(outcome.data) ? outcome.data as HLFixture[] : [];
    for (const fixture of data) {
      if (typeof fixture.id === "number") byID.set(fixture.id, fixture);
    }
    const total = outcome.pagination?.totalCount;
    if (data.length === 0 || data.length < HL_PAGE_LIMIT) break;
    if (typeof total === "number" && offset + data.length >= total) break;
    if (outcome.pagination === null) break; // no paging metadata: assume single page
  }

  const fixtures = [...byID.values()]
    .filter((f) => {
      const ms = f.date === undefined ? Number.NaN : Date.parse(f.date);
      return Number.isFinite(ms) && ms >= bounds.startMs && ms < bounds.endMs;
    })
    .map((f) => hlFixtureToAF(f, afLeagueID, depsLog))
    .sort((a, b) => {
      const date = (entry: Record<string, unknown>) => String((entry.fixture as { date?: string })?.date ?? "");
      return date(a).localeCompare(date(b));
    });
  return { ok: true, fixtures, quota: lastQuota };
}

// ---------------------------------------------------------------------------
// Operation orchestration (HL-routed list/detail/lineups/events)
// ---------------------------------------------------------------------------

export type HLServeResult =
  | {
    ok: true;
    response: unknown;
    quota: QuotaSnapshot | null;
    /** Set when the answer deliberately degraded (e.g. far-future detail
     *  served without lineups): the handler caches this long instead of
     *  running the status-based TTL policy. */
    ttlHintSeconds?: number;
  }
  | { ok: false; outcome: HLOutcome & { ok: false } };

/** Answer a (validated) request entirely from Highlightly, normalized into
 *  the AF wire shape. The handler calls this for pinned `provider=
 *  highlightly` requests and for fallback list queries. */
export async function hlServeRequest(
  deps: FunctionDeps,
  request: ProviderRequest,
): Promise<HLServeResult> {
  const quotas: QuotaSnapshot[] = [];
  const depsLog = (message: string) => deps.log(message);
  const record = (q: QuotaSnapshot | null) => {
    if (q) quotas.push(q);
  };
  const lastQuota = () => quotas.at(-1) ?? null;

  if (request.operation === "fixtures") {
    const date = request.params.date;
    if (date === undefined) return { ok: false, outcome: { ok: false, kind: "error", message: "highlightly fixtures require a date", quota: null } };
    const timezone = request.params.timezone ?? "UTC";
    const afLeagueIDs = request.params.league !== undefined
      ? [Number(request.params.league)]
      : Object.keys(HL_LEAGUE_IDS).map(Number);
    const all: Record<string, unknown>[] = [];
    for (const afID of afLeagueIDs) {
      const hlID = HL_LEAGUE_IDS[afID];
      if (hlID === undefined) continue; // unmapped league: nothing HL can answer
      const result = await hlFixturesForLocalDay(deps, afID, date, timezone, hlID);
      if (!result.ok) return { ok: false, outcome: result.outcome };
      record(result.quota);
      all.push(...result.fixtures);
    }
    all.sort((a, b) => {
      const date = (entry: Record<string, unknown>) => String((entry.fixture as { date?: string })?.date ?? "");
      return date(a).localeCompare(date(b));
    });
    return { ok: true, response: all, quota: lastQuota() };
  }

  const fixtureID = request.params.id ?? request.params.fixture;
  if (fixtureID === undefined) {
    return { ok: false, outcome: { ok: false, kind: "error", message: "highlightly fixture id missing", quota: null } };
  }

  if (request.operation === "lineups") {
    const outcome = await hlFetch(deps, `/lineups/${fixtureID}`, {});
    record(outcome.ok ? outcome.quota : outcome.quota);
    if (!outcome.ok) return { ok: false, outcome };
    return { ok: true, response: hlLineupsToAF(outcome.data), quota: lastQuota() };
  }

  if (request.operation === "events") {
    const outcome = await hlFetch(deps, `/events/${fixtureID}`, {});
    record(outcome.ok ? outcome.quota : outcome.quota);
    if (!outcome.ok) return { ok: false, outcome };
    const data = Array.isArray(outcome.data) ? outcome.data as HLEvent[] : [];
    return { ok: true, response: data.map(hlEventToAF), quota: lastQuota() };
  }

  // fixtureDetail: match entry (with events embedded) plus lineups when the
  // side is known to exist yet (pre-match lineups legitimately come back
  // empty, so a lineup failure must not sink the whole detail). Far-future
  // kickoffs skip the lineups call entirely — it can only answer empty —
  // and the degraded payload is cached long, halving the detail's HL cost
  // for scheduled matches.
  const detail = await hlFetch(deps, `/matches/${fixtureID}`, {});
  record(detail.ok ? detail.quota : detail.quota);
  if (!detail.ok) return { ok: false, outcome: detail };
  const entries = Array.isArray(detail.data) ? detail.data as HLFixture[] : detail.data ? [detail.data as HLFixture] : [];
  const entry = entries.find((e) => e && typeof e === "object" && e.id !== undefined);
  if (!entry) return { ok: true, response: [], quota: lastQuota() }; // unknown to HL

  const kickoffMs = entry.date === undefined ? Number.NaN : Date.parse(entry.date);
  const farFuture = Number.isFinite(kickoffMs) && kickoffMs - deps.now() > HL_LINEUP_WINDOW_MS;
  let lineupsPayload: unknown | null = null;
  if (!farFuture) {
    // A complete XI never reverts, so once one is cached every later poll
    // reuses it without an upstream `/lineups` call. Incomplete payloads
    // (or none yet) keep polling until both sides list 11 starters.
    const lineupCacheKey = HL_LINEUPS_CACHE_PREFIX + fixtureID;
    const cached = await deps.cache.get(lineupCacheKey).catch(() => null);
    if (cached !== null && cached.expiresAtMs > deps.now() && hlLineupsComplete(cached.value)) {
      lineupsPayload = cached.value;
    } else {
      const lineups = await hlFetch(deps, `/lineups/${fixtureID}`, {});
      record(lineups.ok ? lineups.quota : lineups.quota);
      lineupsPayload = lineups.ok ? lineups.data : null;
      if (lineups.ok && hlLineupsComplete(lineups.data)) {
        await deps.cache.set(lineupCacheKey, lineups.data, HL_LINEUPS_CACHE_TTL_SECONDS).catch(() => {});
      }
    }
  }
  const afLeagueID = entry.league?.id !== undefined ? hlToAFLeagueID(entry.league.id) : null;
  if (afLeagueID === null) {
    // Unmapped league: keep HL's own id — the client's competition filter
    // simply drops the fixture rather than mislabeling it.
    deps.log(`highlightly detail ${fixtureID}: league ${entry.league?.id} not mapped to an AF id`);
  }
  return {
    ok: true,
    response: [hlDetailToAF(entry, afLeagueID ?? (entry.league?.id ?? 0), lineupsPayload, depsLog)],
    quota: lastQuota(),
    ttlHintSeconds: farFuture ? HL_FAR_FUTURE_DETAIL_TTL_SECONDS : undefined,
  };
}

function hlToAFLeagueID(hlLeagueID: number): number | null {
  for (const [afID, hlID] of Object.entries(HL_LEAGUE_IDS)) {
    if (hlID === hlLeagueID) return Number(afID);
  }
  return null;
}
