// Strict operation allow-list + parameter validation for the football proxy.
//
// Endpoint set, parameter names and value formats follow the verified
// API-FOOTBALL v3.9.3 documentation:
//   GET /leagues          id,name,country,code,season,team,type,current,search,last
//   GET /fixtures         id,ids(max 20, hyphen),live,date,league,season,team,
//                         last,next,from,to,round,status,venue,timezone
//   GET /fixtures?id=N    detail response embeds events, lineups, statistics, players
//   GET /fixtures/lineups fixture required; team,player,type optional
//   GET /fixtures/events  fixture required; team,player,type optional
// Anything beyond this allow-list is rejected before touching the provider;
// arbitrary upstream URLs are impossible by construction.

import type { OperationName, ProviderRequest, ProviderRoute } from "./types.ts";

const PATHS: Record<OperationName, string> = {
  status: "",
  leagues: "/leagues",
  fixtures: "/fixtures",
  fixtureDetail: "/fixtures",
  lineups: "/fixtures/lineups",
  events: "/fixtures/events",
};

export const OPERATIONS = Object.keys(PATHS) as OperationName[];

/** Fixture status short codes documented for /fixtures. */
const STATUS_CODES = new Set([
  "TBD", "NST", "1H", "HT", "2H", "ET", "BT", "P", "SUSP", "INT", "LIVE",
  "FIN", "AET", "PEN", "FT", "WO", "AOT", "PST", "ANC", "ABD", "AWD", "PDT",
  "CANC", "ABN", "POSTP", "NS",
]);

/** Fixture statuses that end a match (used for cache-class decisions). */
export const FINISHED_STATUSES = new Set(["FIN", "FT", "AET", "PEN", "WO"]);
// "P" is an in-progress penalty shootout and SUSP/INT unfinished fixtures
// that may resume — none of them may freeze a live day's cache.
export const LIVE_STATUSES = new Set(["1H", "2H", "LIVE", "HT", "ET", "BT", "P", "SUSP", "INT"]);

/** Status hints accepted from the client purely to pick a cache TTL.
 *  The value is never forwarded to the provider. */
const TTL_HINTS = new Set(["scheduled", "live", "halftime", "finished", "other"]);

interface ParamRule {
  /** Forward upstream under this provider name (defaults to the same key). */
  upstream?: string;
  required?: boolean;
  validate: (value: unknown) => string | null;
}

const intInRange = (min: number, max: number) => (v: unknown): string | null => {
  if (typeof v === "number" && Number.isInteger(v) && v >= min && v <= max) return null;
  if (typeof v === "string" && /^\d+$/.test(v) && +v >= min && +v <= max) return null;
  return `must be an integer between ${min} and ${max}`;
};

const dateString = (v: unknown): string | null =>
  (typeof v === "string" && /^\d{4}-\d{2}-\d{2}$/.test(v)) ? null : "must be YYYY-MM-DD";

// "UTC" or an IANA-style identifier: Region/City[/Sub] with the characters
// IANA actually uses (letters, digits, '_', '+', '-'), or a fixed offset
// like "+03:00" for devices on machines without an IANA zone. Rejects
// anything that could smuggle URL syntax upstream, and — beyond the shape —
// anything the platform's IANA database itself rejects ("Mars/Olympus_Mons"
// would otherwise reach the provider, which silently falls back to UTC).
const ianaTimezone = (v: unknown): string | null => {
  const shaped = typeof v === "string" &&
    (/^[A-Za-z][A-Za-z0-9_+-]{0,62}(?:\/[A-Za-z0-9_+-]{1,63}){0,3}$/.test(v) ||
      /^[+-]\d{2}:\d{2}$/.test(v));
  if (!shaped) {
    return "must be an IANA timezone identifier (e.g. Europe/Istanbul or UTC)";
  }
  try {
    new Intl.DateTimeFormat("en", { timeZone: v as string });
    return null;
  } catch {
    return "must be an IANA timezone identifier (e.g. Europe/Istanbul or UTC)";
  }
};

const seasonString = intInRange(2000, 2100);

const oneOf = (allowed: Set<string>, label: string) => (v: unknown): string | null =>
  (typeof v === "string" && allowed.has(v)) ? null : `must be one of: ${[...allowed].join(", ")} (${label})`;

const fixtureIds = (v: unknown): string | null => {
  if (typeof v !== "string") return "must be 'id-id-id'";
  const parts = v.split("-");
  if (parts.length < 1 || parts.length > 20) return "accepts between 1 and 20 fixture ids";
  if (parts.some((p) => !/^\d{1,10}$/.test(p))) return "ids must be digits separated by '-'";
  return null;
};

const nonEmptyString = (max: number) => (v: unknown): string | null =>
  (typeof v === "string" && v.trim().length >= 1 && v.length <= max)
    ? null
    : `must be a string of at most ${max} characters`;

const RULES: Record<OperationName, Record<string, ParamRule>> = {
  status: {},
  leagues: {
    id: { validate: intInRange(1, 100_000) },
    season: { validate: seasonString },
    type: { validate: oneOf(new Set(["league", "cup"]), "type") },
    current: { validate: oneOf(new Set(["true", "false"]), "current") },
  },
  fixtures: {
    league: { validate: intInRange(1, 100_000) },
    season: { validate: seasonString },
    team: { validate: intInRange(1, 100_000) },
    date: { validate: dateString },
    from: { validate: dateString },
    to: { validate: dateString },
    last: { validate: intInRange(1, 99) },
    next: { validate: intInRange(1, 99) },
    status: { validate: (v) => filterSet(v, STATUS_CODES, "status") },
    ids: { validate: fixtureIds },
    live: { validate: (v) => (v === "all" || fixtureIds(v) === null) ? null : "must be 'all' or league ids joined by '-'" },
    round: { validate: nonEmptyString(100) },
    page: { validate: intInRange(1, 100) },
    // IANA identifiers only (UTC, Europe/Istanbul, …). Forwarded upstream:
    // the provider interprets date/from/to boundaries in this timezone and
    // formats fixture dates with its offset, so the shared cache keys per
    // (date, timezone) pair.
    timezone: { validate: ianaTimezone },
  },
  fixtureDetail: {
    // Upper bound covers both providers' id spaces: API-Football fixtures
    // are ~7 digits, Highlightly event ids ~10 digits (1.3e9 range).
    id: { required: true, validate: intInRange(1, 2_000_000_000) },
  },
  lineups: {
    fixture: { required: true, validate: intInRange(1, 2_000_000_000) },
    team: { validate: intInRange(1, 100_000) },
    player: { validate: intInRange(1, 1_000_000) },
    type: { validate: oneOf(new Set(["startXI", "substitutes"]), "type") },
  },
  events: {
    fixture: { required: true, validate: intInRange(1, 2_000_000_000) },
    team: { validate: intInRange(1, 100_000) },
    player: { validate: intInRange(1, 1_000_000) },
    type: { validate: oneOf(new Set(["goal", "card", "subst", "var"]), "type") },
  },
};

/** Operations that accept the client-side `provider` routing hint. The
 *  value selects which upstream answers the request; it is never forwarded
 *  to a provider (see validateOperation). */
const PROVIDER_PARAM_OPS = new Set<OperationName>(["fixtures", "fixtureDetail", "lineups", "events"]);
const PROVIDER_VALUES = new Set(["api-football", "highlightly"]);

function filterSet(v: unknown, allowed: Set<string>, label: string): string | null {
  if (typeof v !== "string") return `must be '-' joined ${label} codes`;
  const parts = v.split("-").map((p) => p.toUpperCase());
  if (parts.length === 0 || parts.some((p) => !allowed.has(p))) {
    return `contains unknown ${label} code`;
  }
  return null;
}

/** Required-combination rules beyond per-parameter checks. */
function validateCombinations(op: OperationName, params: Record<string, unknown>): string | null {
  if (op === "fixtures") {
    const filters = ["league", "team", "date", "from", "to", "last", "next", "ids", "live"];
    const has = (k: string) => k !== "matchStatus" && params[k] !== undefined;
    if (!filters.some(has)) {
      return "fixtures requires at least one of: league, team, date, from, to, last, next, ids, live";
    }
    if (params.ids !== undefined) {
      const extra = Object.keys(params).filter((k) =>
        k !== "ids" && k !== "page" && k !== "matchStatus" && k !== "timezone" && k !== "provider");
      if (extra.length > 0) {
        return "ids cannot be combined with other filters";
      }
    }
    if (params.from !== undefined && params.to === undefined) return "from requires to";
    if (params.to !== undefined && params.from === undefined) return "to requires from";
    if (params.league !== undefined && params.season === undefined && params.date === undefined &&
        params.from === undefined && params.last === undefined && params.next === undefined) {
      return "league requires season, date, from/to, last or next";
    }
  }
  return null;
}

export type ValidationOutcome =
  | { ok: true; request: ProviderRequest }
  | { ok: false; message: string };

/** Validate a client-supplied {operation, params} pair and normalize the
 *  upstream request. Rejects unknown operations, unknown parameters and any
 *  value outside the documented formats. */
export function validateOperation(
  operation: unknown,
  rawParams: unknown,
): ValidationOutcome {
  if (typeof operation !== "string" || !OPERATIONS.includes(operation as OperationName)) {
    return { ok: false, message: `unknown operation; allowed: ${OPERATIONS.join(", ")}` };
  }
  const op = operation as OperationName;
  if (rawParams !== undefined && (typeof rawParams !== "object" || rawParams === null || Array.isArray(rawParams))) {
    return { ok: false, message: "params must be a JSON object" };
  }
  const params = (rawParams ?? {}) as Record<string, unknown>;

  let hint: string | undefined;
  let providerRoute = "auto" as ProviderRequest["providerRoute"];
  const upstream: Record<string, string> = {};
  const errors: string[] = [];

  for (const [key, value] of Object.entries(params)) {
    if (key === "matchStatus") {
      // Client-side TTL hint only; never forwarded upstream.
      const err = oneOf(TTL_HINTS, "matchStatus")(value);
      if (err) errors.push(`matchStatus: ${err}`);
      else hint = String(value);
      continue;
    }
    if (key === "provider") {
      // Routing hint only; never forwarded upstream. "api-football" is the
      // default pipeline (AF first, Highlightly fallback where eligible);
      // "highlightly" pins the request to the fallback provider.
      const err = oneOf(PROVIDER_VALUES, "provider")(value);
      if (err) errors.push(`provider: ${err}`);
      else if (!PROVIDER_PARAM_OPS.has(op)) errors.push(`provider is not supported for ${op}`);
      else if (String(value) === "highlightly") providerRoute = "highlightly";
      continue;
    }
    const rule = RULES[op][key];
    if (!rule) {
      errors.push(`unsupported parameter for ${op}: ${key}`);
      continue;
    }
    const err = rule.validate(value);
    if (err) errors.push(`${key}: ${err}`);
    else upstream[rule.upstream ?? key] = String(value);
  }

  for (const [key, rule] of Object.entries(RULES[op])) {
    if (rule.required && params[key] === undefined) errors.push(`${key} is required`);
  }

  if (errors.length === 0) {
    const combinationError = validateCombinations(op, params);
    if (combinationError) errors.push(combinationError);
  }

  if (errors.length > 0) return { ok: false, message: errors.join("; ") };

  return {
    ok: true,
    request: {
      operation: op,
      path: PATHS[op],
      params: upstream,
      cacheKey: normalizedCacheKey(op, upstream, providerRoute),
      providerRoute,
      matchStatusHint: hint,
    },
  };
}

/** Cache key shared across users: operation + sorted provider params, plus a
 *  route suffix only for pinned-highlightly requests so the same parameters
 *  answered by different providers never share a cache entry. Auto (AF-first)
 *  entries keep the legacy key shape. */
export function normalizedCacheKey(
  op: OperationName,
  params: Record<string, string>,
  route: ProviderRoute = "auto",
): string {
  const sorted = Object.keys(params).sort().map((k) => `${k}=${params[k]}`).join("&");
  const base = `${op}:{${sorted}}`;
  return route === "highlightly" ? `${base}@hl` : base;
}
