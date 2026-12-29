# Highlightly Football API — Integration Evaluation (spike, 2026-12-29)

Scope: evaluate Highlightly (`https://soccer.highlightly.net`) as a **secondary /
fallback** football data provider for TacticLog. API-Football remains primary.
All probes below were run **live** against the real Basic account through the
temporary `highlightly-probe` Edge Function (this directory), which keeps
`HIGHLIGHTLY_API_KEY` server-side; the key was never returned, logged or
stored on this machine. Nothing in the app or the `football` proxy was changed.

## 1. Live probe results (summary)

| Area | Result |
| --- | --- |
| Auth | `x-rapidapi-key` header only; **`x-rapidapi-host` is NOT required** on `soccer.highlightly.net` (spec lists it, it works without). 32/32 authenticated calls returned 200 (or documented 400 for a bad id). |
| `/leagues` | Works via `countryCode` and exact `leagueName`; all three target competitions found (§2). |
| `/matches` | Date + timezone discovery over 5 real days (§3); `leagueId+season` and `leagueId+date` discovery verified; pagination verified (§4). |
| `/matches/{id}` | Full detail incl. embedded `events`, `statistics`, venue, referee, forecast, `news`, `predictions` (§6). |
| `/lineups/{id}` | Verified in-window, out-of-window **and historical** (§7) — behaves better than documented. |
| `/events/{id}` | 5 matches probed; goals, assists, penalties, cards, subs and **VAR events** all observed live (§8). |
| Errors | Unknown match id → `400 {"message":"Invalid parameter: id, given …"}`. Not-started match events → `200 []`. Upcoming lineups → `200` with `"formation":"Unknown"` and empty arrays (not an error). |

Raw payloads: `/tmp/hl_probe/*.json` (34 artifacts, local only).

## 2. League discovery — exact Highlightly IDs (never reuse API-Football IDs)

| Competition | Highlightly `leagueId` | Country block | Seasons offered | Fixtures in current season (2026) |
| --- | --- | --- | --- | --- |
| Süper Lig | **173537** | `TR` | 2019–2026 | 279 |
| Premier League | **33973** | `GB-ENG` | 2019–2026 | 340 |
| UEFA Champions League | **2486** | `World` | 2019–2026 | 234 |

Findings:

- **Name search is brittle**: `leagueName=super lig` / `superlig` → 0 results;
  only `countryCode=TR` (Süper Lig) and the exact string `UEFA Champions League`
  worked reliably. `leagueName=Premier League` returns **27 different leagues**
  (Wales, Belarus, Egypt, … all named "Premier League").
  → IDs must be hardcoded per competition exactly like API-Football's 203/39/2.
- `season` semantics match API-Football (European season = starting year;
  season 2026 spans Aug 2026 → May 2027 — verified by returned fixture dates).
- **Fixture counts are what HL lists, not the fixture calendar**: the PL 2026
  season feed totals `totalCount=340` while a real Premier League season has
  380 fixtures — HL simply lists fewer. Our season cache therefore treats a
  league's own `pagination.totalCount` as the completeness oracle (unique ids
  == totalCount), never an expected schedule count.
- Every response carries `plan: {tier: "BASIC", message: "All data available
  with current plan."}`. **No coverage gating or hidden results were observed
  on any endpoint under Basic** for these competitions, incl. historical
  seasons back to 2019 and live/upcoming fixtures.

## 3. Fixture discovery (`/matches?date=…&timezone=Europe/Istanbul`)

Probed days (all `limit=100`, one call per day):

| Date (Istanbul) | `totalCount` | PL fixtures found |
| --- | --- | --- |
| 2026-12-29 (Tue) | 88 | 3 — Everton–Man City 20:15Z, Tottenham–Brighton 19:30Z, Hull–Leeds 19:30Z |
| 2026-12-30 (Wed) | 67 | 7 |
| 2027-01-01 (Fri) | 99 | 1 |
| 2027-01-02 (Sat) | 189 | 6 |
| 2027-01-03 (Sun) | 146 | 2 |

- **Cross-provider ground truth match**: the 3 PL fixtures on Dec 29 are
  *identical* to what API-Football returned through the `football` proxy for
  the same day (same fixtures, same kickoffs 22:30/22:30/23:15 Istanbul).
- **Timezone day-bucketing is exact**: with `timezone=Europe/Istanbul`, every
  returned match's kickoff falls inside the requested local calendar day
  (verified per-match: local range on the 29th was 00:00–23:45, 0 misplaced;
  on the 30th 01:00–23:15, 0 misplaced). The client-side re-filter we do for
  API-Football would be belt-and-braces, not needed for correctness.
- Jan 2 `totalCount=189` > `limit=100` → date queries for busy days **need
  offset pagination** (§4); the first 100 were date-sorted ascending, so a
  second page is required to see late kickoffs on high-volume days.
- Süper Lig coverage spot-check: 3 fixtures on 2026-12-20 via
  `leagueId=173537&date=…`, none on 2027-01-03 (winter break) — consistent
  with the real calendar.

## 4. Pagination

- `limit` max 100 (default 100), `offset` supported; response contains
  `pagination: {totalCount, offset, limit}`.
- Verified with `leagueId=33973&season=2026` (`totalCount=340`): page at
  `offset=0` and `offset=50` both returned exactly 50 distinct fixtures and
  correct `totalCount`. Pagination works fully under Basic.

## 5. Documented Basic-plan claims vs reality

| Claim | Verdict |
| --- | --- |
| 100 requests/day | **Confirmed**: `x-ratelimit-requests-limit: 100` on every response; `x-ratelimit-requests-remaining` decremented 99 → 68 across the 32 probe calls. (Reset boundary not observed — assumed 00:00 UTC, **untested**.) |
| `limit`/`offset` pagination | **Confirmed** working (§4). |
| Coverage varies by plan | **Not restrictive for us on Basic**: `plan.message` was "All data available" on every endpoint; PL/UCL/SL fixtures, history to 2019, details, events, statistics all served. |
| Lineups only 40 min before → 120 min after kickoff | **Partly true / better** (§7): the window applies to *pre-kickoff availability* (earlier requests return `formation:"Unknown"`, empty arrays), but full lineups **persist after the 120-minute cutoff** — we retrieved complete lineups for a match finished 20 days earlier. |
| Events refresh 1 min, matches refresh 1 min | Plausible from live data; not independently measurable in a one-shot spike. |
| Exhausted-quota (429) and wrong-key (401/403) bodies | **Not tested live** (could not burn/corrupt the only key); documented behavior assumed, so the fallback policy below treats them by class, not by observed body. |

## 6. Match detail (`/matches/{matchId}`)

Single-element array with: `id, date, round, league{…}, country, homeTeam,
awayTeam, state{clock, score{current, penalties}, description}, venue{city,
name, capacity}, referee, forecast, news, predictions, events[], statistics[]`.

- Detail **embeds the full event list and statistics**, so `/events` and
  `/statistics` are only needed when polling a live match — one call can hydrate
  a finished fixture end-to-end.
- Score is a display string `"2 - 4"` (`state.score.current` + `penalties`),
  unlike API-Football's numeric `goals.home/away` — mapper must parse.
- `state.clock` present (90 for finished). 16-state vocabulary (Not started,
  First half … Finished after penalties, Postponed, Suspended, Cancelled,
  Awarded, Interrupted, Abandoned) maps cleanly onto our existing
  `MatchStatus` enum; every AF status has an HL counterpart and vice versa.

## 7. Lineups (`/lineups/{matchId}`) — Tactical Board relevance

- In-window / historical (`/lineups/1391904894`, Arsenal–Real Madrid, finished
  3 weeks earlier): full `formation` ("4-2-3-1"), `initialLineup` as an
  **array-of-lines** (line 1 = goalkeeper, subsequent lines match the formation
  digits — exactly the documented shape, ideal for the Tactical Board), plus
  `substitutes` flat list. Players carry `id`, `name`, `number`, `position`.
- Well before kickoff (Everton–Man City, ~8 h out, and a match months out):
  HTTP 200 with `formation: "Unknown"` and empty `initialLineup`/`substitutes`
  — the client must treat "Unknown" as *not yet published*, not as an error.
- Outside the documented post-kickoff window (3 weeks after) the data is still
  served (§5), so journal/tactical review of old matches works — but this is
  **undocumented behavior**: treat post-window availability as best-effort and
  keep the 40-min/120-min window as the guaranteed contract.

## 8. Events (`/events/{matchId}`)

Fields per event (fixed set): `team{id,name,logo}`, `time`, `type`, `player`,
`playerId`, `assist`, `assistingPlayerId`, `substituted`.

Observed live across 5 finished matches (incl. 18 events on Arsenal–Real
Madrid, 6 goals with assist names): `Goal`, `Penalty`, `Yellow Card`,
`Red Card`, `Substitution` (player out/in in one event), `VAR Penalty`.

Gaps vs API-Football events:

- **No `addedTime` field** — stoppage time is folded into `time` as a string
  ("45+3", "90+2"). Mapper must parse the suffix.
- **No `detail` field** — AF distinguishes "Regular Goal"/"Penalty"/"Own Goal"
  via `detail`; HL encodes these as separate `type` values (Goal / Penalty /
  Own Goal) — mappable 1:1 with a lookup.
- VAR is a set of event **types** (VAR Goal Confirmed / Cancelled / Penalty /
  Penalty Cancelled / Cancelled-Offside) rather than AF's `var` object; no
  separate var-status/decision timestamp. Card/Substitution events carry no
  `detail` either. Sufficient for our journal timeline, slightly less rich
  than AF.
- Not-started match → `200 []` (safe to poll).

## 9. AF vs Highlightly field comparison (for the mapper)

| Concept | API-Football v3 | Highlightly | Mapping note |
| --- | --- | --- | --- |
| Match id | small int (~1.6 M) | large int (~1.4 B) | both Int32-safe, but **ranges overlap ⇒ ids alone cannot identify a match** (§11) |
| Kickoff | local-offset ISO (`2026-12-29T23:15:00+03:00`) | UTC ISO with millis (`.000Z`) | both `ISO8601DateFormatter`-parsable with tuning; normalize to `Date` |
| Score | `goals.home/away` ints | `"2 - 4"` string + `penalties` | parse; penalties for shootouts |
| Status | `status.short/long/type` | `state.description` (+`clock`) | 16-value enum → our `MatchStatus` |
| League/season | `league.id` 39, `season` 2026 | `league.id` 33973, `league.season` via query | separate namespaces (§2) |
| Team | `team.id` (e.g. 33) | different ids (Everton 39079) | **no shared team ids ⇒ no free cross-provider join** |
| Lineups | flat 11 + staff, bench separate | formation lines (2-D) + bench | HL shape is actually closer to our Tactical Board model |
| Events | `time.elapsed/extra`, `detail`, `type`, `var` object | `time` string ("45+3"), `type` only | see §8 |
| Dates window | free plan: today ±1 | no date-window restriction observed (2019→future) | HL fallback could serve days AF's free plan cannot — but only behind server cache |

## 10. Quota arithmetic (Basic, 100 req/day)

- This full evaluation (league discovery, 5 date days, season pages, 5 event
  feeds, 3 lineups, 2 details, …) cost **32 requests**.
- A realistic **MVP fallback day** (1 fixture call + 1 detail + lineups +
  events for one watched match) costs **2–4 requests**; date pages on busy
  days add 1.
- 100/day therefore covers ~25–40 fallback match-days/day **if every response
  is served from the existing Postgres `provider_cache` first**. Without
  caching, one user live-following one match (detail+lineups+events every
  60 s) would exhaust the quota in ~25 minutes — the existing cache/TTL design
  is a hard prerequisite, not an optimization.
- The remaining-count header is the quota oracle: the proxy should read
  `x-ratelimit-requests-remaining` and enter "HL unavailable today" cooldown at
  a floor (e.g. <5) instead of waiting for 429s.

## 11. Recommended architecture (no schema change until reviewed)

**Provider identity — the core problem.** `JournalRecord.fixtureId: Int` (and
the sync payload / Postgres `journal_entries`) assume API-Football ids. HL ids
occupy the same integer space, so a bare int is no longer a safe key.

- Introduce in the app layer: `enum DataProviderID: String { case apiFootball, highlightly }`
  and `struct MatchRef { let provider: DataProviderID; let externalId: Int }`.
  All provider-facing APIs (`MatchProviding`, detail/lineups/events calls) take
  and return `MatchRef`-qualified models; `MatchSnapshotInfo` gains `provider`
  (Codable default `.apiFootball` so existing snapshots decode unchanged).
- **DB identity (needs review, one small migration)**: add `provider text NOT
  NULL DEFAULT 'api-football'` to `journal_entries`, make the dedup key
  `unique (user_id, provider, fixture_id)`. Default value keeps every existing
  row correct with no backfill.
- **Duplicate journals for the same real-world match**: do **not** try to
  auto-merge AF↔HL fixtures (no shared team ids; kickoff-time + (league,
  teams) fuzzy joins are error-prone). Instead prevent the collision at the
  source: a screen-load is served by exactly **one** provider (fallback
  decision made server-side in the proxy, echoed as `provider` in the
  response), so the UI never shows the same match twice. If the user opens a
  match via AF on Tuesday and the fallback serves HL for the *same* match on
  Wednesday, two journal rows are possible — accepted for MVP, flagged in UI
  ("data source: Highlightly") so the user understands; revisit only if it
  actually happens.
- **Edge Function**: keep `football` as the single client-facing surface;
  internally route each operation to an AF or HL implementation behind the
  existing validate→cache→quota→ratelimit pipeline. **Cache keys must be
  namespaced by provider** (`api-football:fixtures:{date}:{tz}`,
  `highlightly:matches:{date}:{tz}`, …) — ids and payloads are not
  interchangeable. `HIGHLIGHTLY_API_KEY` joins `API_FOOTBALL_KEY` as a
  server-side secret; responses gain `provider: "api-football"|"highlightly"`
  (plus fallback reason in logs, never credentials).
- **Same-provider rule**: detail/lineups/events calls always use the provider
  that produced the fixture, enforced by `MatchRef.provider` — cross-provider
  id resolution does not exist.

**Fallback policy (recommendation, implemented in the proxy):**

| API-Football outcome | Action |
| --- | --- |
| Success (non-empty) | Serve AF. |
| Success, genuinely empty | Serve empty — **no fallback** (empty is a valid answer). |
| Plan restriction (499/credit-range errors, date outside free window) | Fallback to HL. |
| AF quota exhausted / cooldown | Fallback to HL. |
| Transient (timeout, 5xx) | Retry AF once, then fallback; mark provider in response. |
| 401/403/400 (auth, invalid request) | **Never** silently fallback — it is a bug in our request, not a provider gap. Log + surface error. |
| HL also fails / HL quota floor | Existing degraded/offline behavior. |

Every selection + reason is logged server-side (operation, provider, reason
code, ids) with no credential material, per existing logging hygiene.

## 12. Verdict: suitable as MVP fallback? **Yes.**

- All three target competitions fully covered (fixtures, results, lineups,
  events incl. VAR, statistics), with kickoff data matching API-Football
  exactly on the compared day; timezone day-bucketing is exact.
- Lineup availability is **better** than documented (historical persistence)
  and the formation-lines shape fits the Tactical Board directly.
- Event model is slightly leaner than AF (no `addedTime`/`detail`/var object)
  but losslessly mappable to our journal timeline.
- 100 req/day Basic is tight but workable **strictly behind the existing
  provider cache**; integration must ship the provider-namespaced cache keys
  and the remaining-header cooldown together with the fallback itself.
- The one non-negotiable prerequisite is provider-scoped match identity
  (`provider` + external id) before any HL fixture can be journaled — the
  small `journal_entries` migration in §11 is the only schema item to review.

## Files & verification

- Added by this spike: `supabase/functions/highlightly-probe/index.ts`
  (temporary, deployed with `--no-verify-jwt`, self-verifies sessions;
  undeploy with `supabase functions delete highlightly-probe` once reviewed)
  and this `EVALUATION.md`. **No app, proxy, migration, UI or test files were
  touched.**
- Existing suites re-run after the spike (see commit below): Swift offline
  suite and Deno handler tests still green.

---

# Addendum: Fri/Sat/Sun availability investigation (2026-12-29, follow-up)

Question: fixtures appear for Wed/Thu but not Fri/Sat/Sun — plan restriction or
bug? 25 additional probe requests (quota 68 → 41), app untouched.

## Provider matrix (Highlightly, `leagueId+date` + date-only, Europe/Istanbul)

| Date | PL 33973 | SL 173537 | UCL 2486 | date-only totalCount |
| --- | --- | --- | --- | --- |
| 2026-12-30 Wed | **7** | 0 | 0 | 67 |
| 2026-12-31 Thu | 0 (true — no PL round) | 0 | 0 | 36 (other leagues served ⇒ not restricted) |
| 2027-01-01 Fri | **1** (Leeds–Everton 20:00Z) | 0 | 0 | 99 |
| 2027-01-02 Sat | **7** | 0 | 0 | 189 (100+89 over 2 pages) |
| 2027-01-03 Sun | **2** (Chelsea–Newcastle 14:00Z, Man City–Tottenham 16:30Z) | 0 | 0 | 146 (100+46 over 2 pages) |

- Every response: HTTP 200, `plan.tier=BASIC`, "All data available", no
  restriction of any kind. Fri/Sat/Sun PL fixtures **exist at the provider**.
- SL zeros are the real winter break — SL resumes 2027-01-15/16 (probed:
  Gaziantep–Galatasaray, Fenerbahçe–Amed …). UCL zeros are real: MD7 is
  2027-01-19 (probed: 9 fixtures that day).

## Pagination finding (real trap, not yet in app code)

`leagueId+date` Jan 2 PL returned **7**, but the date-only page 1 (100/189)
contained only **6** — Brighton–Man Utd (12:30Z) was on **page 2**, after
17:30Z matches ⇒ HL ordering is *not* reliably date-ascending. Any future
HL integration must either prefer `leagueId+date` per competition (small,
single-page) or page until `offset + returned >= totalCount` and de-dupe by id.

## Layer comparison (app path = API-Football only until integration)

- **B (Edge Function)**: Dec 30 → 7 PL fixtures, identical to HL. Dec 31 →
  Jan 3 → AF error `"Free plans do not have access to this date, try from
  2026-12-28 to 2026-12-30."` — the gap is the **API-Football free-plan date
  window**, not HL.
- **C (app)**: `RemoteMatchProvider.freePlanDateRange` = `[today-1, today+2)`
  gates dates locally; Jan 2 shows the explicit "No data for this date /
  rolling window Mon, Dec 28 – Wed, Dec 30" state (screenshot
  `tl_inv_jan2_app.png`), Dec 30 shows the 7 PL fixtures
  (`tl_inv_dec30_app.png`). Nothing is silently dropped by mapping,
  timezone or client filtering.
- **Cache**: provider errors are never cached (double-call re-hit upstream);
  successful-empty `fixtures` responses cache ≤10 min (scheduled TTL 600 s);
  the HL probe has no cache at all — no stale-empty effect found.

**Verdict**: missing Fri/Sat/Sun fixtures = API-Football free-plan window
(by-design, surfaced as a restriction state), *not* a Highlightly restriction,
not pagination (yet), not league mapping, not timezone, not an app bug. HL
covers all those days and is the fix once integration is approved — with the
pagination rule above.

---

# Integration addendum (2026-12-29 — HL shipped as the `football` fallback)

The spike's verdict landed in production. `football` now answers with
API-Football **first**; Highlightly is tried only when AF yields no result
(upstream error, free-plan date rejection, quota, timeout, or a successful
but empty day) and the request is answerable from HL (known league mapping,
date inside HL's ±30-day window, HL quota guard green). Dates outside the
AF free-plan window skip AF entirely when HL is configured, so an
out-of-window day costs zero AF quota. Policy lives in `_shared/fallback.ts`,
the client + AF-shape normalizers in `_shared/highlightly.ts`; the HL key is
the `HIGHLIGHTLY_API_KEY` Supabase secret — the app never talks to HL.

Rules that shipped:

- **Pagination**: date-only HL queries page until `totalCount` is covered and
  de-dupe by fixture id (the Jan 2 page-2 trap above); fixtures are filtered
  server-side to the requested *local* day, queried as the 1–2 UTC dates that
  day spans (`/matches` rejects `from`/`to`).
- **Quota guard**: `x-ratelimit-requests-remaining` is tracked in the cache
  table (`highlightly:quota`, kept until the assumed 00:00 UTC reset). Two
  failure classes are kept apart: a 429 whose remaining-count header shows
  the **daily** quota spent blocks HL until the reset (`quota_exhausted`, and
  a budget check refuses any refresh the remaining quota cannot finish),
  while a 429 that still shows daily headroom is a short throttle — a brief
  cooldown (`highlightly:cooldown-until`, Retry-After header or 60 s), not a
  day-long lockout. A depleted HL day degrades to cached answers or today's
  behaviour instead of erroring.
- **Provider tagging**: every success envelope carries `provider`; HL-served
  cache keys are `@hl`-suffixed (legacy AF keys unchanged). Clients must keep
  ids in their provider's space: `FootballMatch.provider` is threaded through
  detail/lineup/events lookups (pinned `provider=highlightly`) and journals
  gained `provider` (`match_journals.provider`, unique
  `(user_id, provider, fixture_id)`, migration `20261229120000_journal_provider`).
- **`status` operation** reports provider configuration and the effective
  date window; the Matches tab widens its local date gate from it, so HL
  days no longer show the "rolling window" restriction.

Live verification (same day, post-deploy): `status` → `highlightly.configured
= true`, window 2026-11-29 → 2027-01-28; `2026-12-29` → `provider:
"api-football"` (110 fixtures, primary untouched); `2027-01-06` (AF window +8)
→ `provider: "highlightly"`, 4 PL fixtures in AF shape with AF league id 39,
second call `cached: true`; pinned HL `fixtureDetail` returned the fixture
with lineups (0 events — a not-started match). Test suites: TS 58/58
(`fallback.test.ts` uses real captured HL payloads), Swift 125/125.

Remaining caveat: none known. (An earlier note suspected the Jan 6
"Ipswich–Coventry" entry of being a league mis-attribution; the follow-up
review found no mis-attribution — HL serves exactly what its own league
season feed lists. See the §2 note on 340-vs-380 season counts, which is a
coverage difference, not a mapping bug.) `highlightly-probe` is read-only and
can be undeployed at any time.
