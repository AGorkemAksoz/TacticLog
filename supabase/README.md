# TacticLog Supabase Backend

Migrations and database tests for the TacticLog Postgres schema.

## Layout

```
supabase/
├── config.toml                       CLI project config (not linked to a hosted project yet)
├── migrations/
│   ├── 20261228120000_initial_schema.sql      tables, constraints, composite-FK ownership, sync indexes
│   ├── 20261228120100_triggers_and_counters.sql  updated_at triggers, journal counters, sync views
│   ├── 20261228120200_row_level_security.sql  per-user RLS policies + grants
│   └── 20261228140000_sync_revisions.sql      server-maintained revision tokens for optimistic concurrency
└── tests/
    ├── package.json                  PGlite harness (no Docker needed)
    ├── run_rls_tests.mjs             applies migrations + suites on real PostgreSQL (WASM)
    └── database/
        ├── bootstrap_local_auth.sql  local emulation of auth.users / auth.uid() / roles
        ├── rls_isolation.sql         RLS + ownership integration suite
        ├── provider_infra.sql        cache/quota RPC suite
        └── sync_revisions.sql        revision-token and serialization assertions
```

## Design rules encoded in the schema

- **Ownership**: every user-owned table carries `user_id` and a composite
  foreign key `(journal_id, user_id) → match_journals (id, user_id)`, so a
  child row can never reference another user's journal even if RLS regressed.
- **Reviews** are unique per journal (`unique (journal_id)`), not per user:
  one half-time and one post-match review *per journal*.
- **Soft deletes**: `deleted_at` tombstones sync like normal rows; journal
  counters ignore them.
- **Server-authoritative clocks**: triggers overwrite `updated_at` with
  `now()`; client-sent values are ignored. Last-write-wins resolves on the
  database clock.
- **Sync cursor**: `(user_id, updated_at, id)` indexes serve the keyset pull
  `where (updated_at, id) > (cursor_ts, cursor_id)`; the id tie-break is
  required because rows written in one transaction share a timestamp.
- **Enums as text + CHECK** mirroring the Swift domain raw values.
- **Anonymous parity**: anonymous and email users are both `authenticated`
  with a real `auth.uid()`; one uniform RLS policy set covers both, and the
  anonymous→email link changes no data (ownership is keyed by uid alone).

## Running the database tests

```
cd supabase/tests
npm install
npm test
```

The harness boots PGlite (real PostgreSQL compiled to WASM), applies the
bootstrap + all migrations, and runs `rls_isolation.sql`,
`provider_infra.sql` and `sync_revisions.sql`, which impersonate users
through `request.jwt.claims` + `set role authenticated` and assert:

- full own-row CRUD for an anonymous user;
- cross-user isolation on select/update/delete and RLS `WITH CHECK` rejects;
- composite-FK protection (child cannot attach to another user's journal);
- uniqueness rules (one journal per fixture, one review per journal);
- CHECK constraints (added_time range, allowed tags, payload shape, content);
- trigger-maintained counters and soft-delete tombstones;
- server-clock overwrite of `updated_at`;
- server-maintained `revision` tokens: start at 1, bump on every update
  (including tombstone writes and restores), client values are always
  overwritten, and guarded updates accept only the seen revision;
- `added_time` / `formation` column writes and revision exposure on the
  sync pull views;
- compound `(updated_at, id)` cursor completeness for same-timestamp rows;
- anonymous→email link preserving ownership;
- hard-delete cascade and service-role visibility.

`bootstrap_local_auth.sql` is **local-only**: a hosted Supabase project
provides `auth.users`, `auth.uid()` and the roles, so the bootstrap is not
part of `supabase/migrations` and must not be applied remotely.

## Applying to a hosted project (when authorized)

1. `supabase login` and `supabase link --project-ref <ref>`
2. Enable **Anonymous sign-ins** in Auth → Providers.
3. `supabase db push` (applies `migrations/` only).
4. `supabase functions deploy football`
5. `supabase secrets set API_FOOTBALL_KEY=<key>`
   (`SUPABASE_JWKS` — or `SUPABASE_JWT_SECRET` on legacy projects — and
   `SUPABASE_SERVICE_ROLE_KEY` are managed automatically by the platform.)

`tests/database/*` are never pushed; `bootstrap_local_auth.sql` is for plain
Postgres engines only.

## Football Edge Function (`functions/football`)

A JWT-verified **allow-list proxy** in front of API-Football v3. The app
never sees the provider key, never builds provider URLs, and can only call
five normalized operations:

| Operation       | Upstream              | Required params |
|-----------------|-----------------------|-----------------|
| `leagues`       | `/leagues`            | — |
| `fixtures`      | `/fixtures`           | ≥1 filter (league+season/date, team, ids, live…) |
| `fixtureDetail` | `/fixtures`           | `id` (embeds events, lineups, statistics, players) |
| `lineups`       | `/fixtures/lineups`   | `fixture` |
| `events`        | `/fixtures/events`    | `fixture` |

Anything else — operations, parameters, value formats — is rejected with a
normalized error envelope **before** touching the provider:

```json
{ "error": { "code": "invalid_request", "message": "…", "retryable": false } }
```

Codes: `unauthorized` 401, `invalid_request` 400, `rate_limited` 429,
`quota_exhausted` 503, `provider_error` 502, `provider_timeout` 504,
`internal` 500. A `matchStatus` param is accepted as a cache-TTL hint only
and is never forwarded upstream.

**Free-plan discovery constraints (live-verified 2026-12-28).** The proxy
forwards params unchanged, so these upstream limits shape what the app may
request: `fixtures?date=` works but only for a rolling window of **today
±1 day** on the current plan (outside it the provider answers
`try from <d1> to <d2>`); `league` is rejected without `season` ("Season
field is required") and `league+season` only reaches archived seasons
2022–2024, not the current one; `live=<league-list>` works. The app
therefore discovers fixtures with **one date call per local calendar day,
carrying `timezone=<IANA id>`** (`RemoteMatchProvider`) and filters to its
competitions client-side — it must never promise unrestricted history on
this plan. The `timezone` param (allow-listed, IANA-shaped, default `UTC`
when the client omits it) makes `date` boundaries mean the *caller's*
calendar day — live-verified 2026-12-29: `date=2026-12-29` and
`date=2026-12-29&timezone=Europe/Istanbul` return different row sets, each
the fixtures inside that zone's day. The shared cache key includes the
timezone, so zones never share an entry, and the client additionally
re-filters results to the requested local window (see *Timezone strategy*
below) — it must never promise unrestricted history on this plan.

Pipeline per request:

1. **Session**: verification of the caller's Supabase session JWT, honoring
   both signing mechanisms: ES256 against the platform-provisioned
   `SUPABASE_JWKS` (asymmetric signing keys, the current default, matched by
   `kid`) and — when configured — legacy HS256 against the optional
   `SUPABASE_JWT_SECRET`. There is no hard dependency on the legacy secret.
   `alg: none`/unknown algorithms are rejected. Role must be `authenticated`
   (anonymous users included — GoTrue issues them the same role); `anon` and
   `service_role` tokens and expired tokens are rejected. Platform-level
   `verify_jwt = true` stays enabled — this is defense in depth.
2. **Validation**: strict allow-list (see above).
3. **Shared cache**: keyed by the *normalized provider request*, so all
   users share entries. Physical lifetime = TTL + stale grace; between
   logical expiry and sweep, entries serve as `freshness: "stale"` whenever
   the provider/quota would fail the request.
4. **Quota guards (fail-closed)**: the last `x-ratelimit-*` header snapshot
   is stored; fresh provider calls below the guard threshold return
   `quota_exhausted` (retry after = UTC midnight). A provider 429 sets a
   shared cooldown key so instances short-circuit instead of burning quota.
5. **Per-user budget**: atomic fixed-window counter via the
   `rate_limit_consume` RPC (Postgres, cross-instance; default 30 calls /
   60 s, env `USER_RATE_LIMIT_CALLS`/`_WINDOW`). Cache hits cost nothing.
6. **Provider call** with the key header; per-operation timeout.
7. Cache the success + quota snapshot.

**Timezone strategy (day-filtering correctness).** One calendar owns the
whole Matches flow: the device zone. The view model asks the provider for
the selected local day; `RemoteMatchProvider` formats that day's `date`
string in the same zone and sends `timezone=<IANA id>` (fixed `+HH:mm`
offset where no IANA name exists), so the upstream `date` filter answers
exactly the caller's calendar day. Kickoffs are parsed as absolute
instants and rendered in the device zone (`MatchCardView.kickoffLabel`).
The client still re-filters every response to `[startOfDay, startOfDay+1)`
of the requested window — a provider answer from another calendar or a
wrong shared cache entry can then never leak adjacent-day fixtures into
the selected day. Regression coverage lives in `RemoteMatchProviderTests`
(fixed `Europe/Istanbul`, never the machine default).

Cache and rate-limit stores are **Postgres-backed** (`provider_cache` table
+ `rate_limit_consume` RPC, zero-policy RLS: service-role only, shared
across instances and across cold starts). A 5-second in-memory read-through
layer only reduces Postgres load within one instance. All cache access is
fail-open: a broken store degrades to uncached calls, never failed requests.

TTL defaults (config overrides via env `ttlOverrides` are per operation):
`leagues` 24 h · `fixtures` 10 min (live 30 s / finished 24 h) ·
`fixtureDetail` 5 min (live 15 s / finished 24 h) · `lineups` 15 min
(finished 24 h) · `events` 15 s (finished 24 h). Fixture-bearing responses
are classified by the provider's own status short code; the client may pass
`matchStatus` as a hint where the payload has no status.

### Testing the function locally

The runtime-agnostic core (`functions/_shared/*.ts`) is exactly what the
Deno entrypoint imports; tests run it under Node's TS test runner:

```
cd supabase/functions
npm test        # node --test; 32 tests: auth incl. ES256/JWKS vs legacy
                # HS256 compatibility, allow-list, cache/TTL, cooldown,
                # quota guard, 429/error/timeout normalization
```

Deno itself is not required locally (and `supabase functions serve` needs
Docker, neither of which is installed here). Deploy-time behavior against
the real API-Football API (league coverage, seasons, live data) is
**live-pending** until the hosted project and an `API_FOOTBALL_KEY` exist.

### League ids (provider-verified via docs + fixtures coverage)

Premier League `39`, Süper Lig `203`, UEFA Champions League `2`. These are
centralized in `TacticLog/Domain/Models/CompetitionConfig.swift` on the app
side; live `/leagues` verification with a real key is still pending and the
function's `/leagues` operation exists to re-verify coverage flags at any
time without exposing the key.

## Sync design (iOS client, M2 Step 4)

Implemented in `TacticLog/Data/` (`Remote/CloudSyncGateway.swift`,
`Repositories/SyncingJournalRepository.swift`,
`Repositories/SyncRecordMapping.swift`, `Persistence/SyncMetadata.swift`).
The UI keeps talking to the unchanged `JournalRepository` protocol;
`SyncingJournalRepository` wraps `LocalJournalRepository` and adds
Supabase synchronization behind it.

### Sync flow

1. **Local-first writes.** Every repository call hits SwiftData first and
   completes offline; the record is stamped `pending`
   (`SyncStatusStorable`) and a debounced sync pass is scheduled.
2. **Triggers.** Launch, auth restore/recovery
   (`SessionStore.didChangeNotification`), foreground, connectivity
   restore (`NWPathMonitor`), explicit refresh, and any local mutation.
   Passes never overlap: a request during a running pass sets a rerun
   flag (no concurrent duplicate sync jobs).
3. **Identity claim.** Records written before a Supabase session existed
   carry the local guest UUID; the first signed-in pass re-points them to
   the Supabase user id *before* pushing (they were never pushed, so
   another account's rows can never be reassigned). UUIDs survive the
   anonymous→email upgrade, so data needs no second claim.
4. **Push (parent-before-child).** `match_journals` first, then
   notes/snapshots/reviews whose journal is confirmed `synced` (the
   composite FK target). New rows use idempotent client-UUID inserts (a
   `23505` unique violation is *not* blindly re-sent: the current remote
   row is fetched and the conflict resolved by policy, so a lost response
   is harmless). Updates are guarded by `eq(revision, baseRevision)` —
   the server-maintained integer revision of the last accepted version
   (see `migrations/20261228140000_sync_revisions.sql`), stored verbatim.
   Transient failures back off exponentially (2s → 10min cap,
   `nextRetryAt`); unauthorized keeps the row queued without burning
   attempts; permanent errors mark the row `failed` with the reason.
   Deletion state travels only via explicit operations: a queued delete
   pushes its tombstone timestamp, an explicit restore pushes
   `deleted_at = null`, and an ordinary update omits `deleted_at`
   entirely — so a stale edit can never clear a remote tombstone.
5. **Pull.** Per-table compound keyset cursors
   `(updated_at, id) > (cursor)` via the PostgREST composition
   `updated_at.gt.V, and(updated_at.eq.V, id.gt.UUID)`; pages of 200,
   cursors persisted in SwiftData (`SyncCursorRecord`) so relaunches
   resume exactly. Soft-deletes come down as tombstones and are applied
   locally (rows are hidden, not destroyed).

### Conflict strategy

Conflict handling is **preserve-both**, not silent last-write-wins: a
detected concurrent whole-row edit never lets one side overwrite the
other without an explicit decision.

* **Version source.** Every sync table carries a trigger-maintained
  `revision` (1 on insert, `old + 1` on every update, never client-
  forgeable). Guarded updates replay the revision the client last saw;
  any mismatch against the freshly refetched remote row is a *detected*
  conflict. Conflict detection uses server tokens only — the client
  clock no longer participates in any win/lose comparison.
  `updated_at` remains the pull keyset cursor.
* **Push conflicts.** A rejected update never re-sends blind. The engine
  fetches the current remote row and applies a documented policy:
  remote row absent → re-insert; remote tombstoned and this is not an
  explicit restore → **the delete wins** (the tombstone is adopted
  locally, the stale edit is dropped, `lastSyncError =
  remote_delete_wins` — a stale pending update can never resurrect a
  deleted row); remote tombstoned + queued explicit restore → retry
  guarded on the fresh revision with `deleted_at = null` (restoring is
  the *only* operation that clears a tombstone); remote already carries
  exactly this payload (lost response of an accepted write) → adopt the
  remote tokens; both rows live with different content → **preserve the
  conflict**: the record keeps its local content ("mine"),
  `conflictTheirsJSON` stores the canonical remote version ("theirs"),
  the remote's tokens are adopted as the base, and the row moves to
  `syncState = .conflicted` with `lastSyncError =
  revision_conflict_preserved`. Conflicted rows leave the push queue —
  there is no automatic retry and **no code path overwrites the latest
  remote version after a conflict**. There is no unguarded update path
  anywhere in the engine.
* **Pull policy.** Remote tombstone → the delete wins, even over an
  unsynced local edit or a preserved conflict (whose mirror survives so
  both versions stay visible); a queued explicit restore is the only
  exception. Local delete still queued → remote content never overwrites
  it (deletes beat edits in the MVP). Row already `.conflicted` → the
  mirror and base tokens refresh to the newest cloud version; the
  preserved local content waits untouched. Local unsynced edit + remote
  version different from the recorded base → both sides changed
  independently: preserve the conflict exactly as on push (no
  clock-comparison silently drops either side). Synced rows adopt newer
  remote versions and record both new tokens. Children whose parent
  journal is absent locally are skipped (no stub rows).
* **Explicit resolution.** `.conflicted` is terminal until the user
  decides: `SyncingJournalRepository.resolveConflict(id:table:keeping:)`
  with `ConflictSide.remote` adopts the mirrored cloud content into the
  row (no cloud write — the remote is already canonical) or
  `ConflictSide.local` re-queues this device's version as a guarded
  push against the adopted revision (if the cloud moved on meanwhile
  the guard fails and the conflict is simply re-preserved — the newer
  remote is still never overwritten). A fresh local edit on a conflicted
  row also re-queues it; an accepted push ends the conflict. The future
  M3+ resolution UI presents the row's content against
  `conflictRemoteValues` / `conflictDetectedAt`; the UI itself is out of
  scope here.
* **Restore semantics.** Tombstones are soft locally too: deleted rows
  stay on disk, hidden from queries, until their tombstone is confirmed.
  `deleteJournal/Note/Snapshot` and `restoreJournal/Note/Snapshot` are
  explicit repository operations; `markLocalEdit` never touches deletion
  state, and journals never cascade deletes to their children.
* **MVP scope.** Single-user multi-device only. No per-field merging
  (whole-row conflicts only), no attachment/blob sync, no cross-device
  realtime push (pull-on-trigger only). Conflicts surface through
  `syncState == .conflicted`, `conflictRemoteValues` and
  `lastSyncError` for the later resolution UI (M3+).

### Status

All behavior above is covered by unit tests against a scripted fake
gateway (`TacticLogTests/SyncingJournalRepositoryTests.swift`). Against a
real hosted Supabase project the flow is **live-pending** (no hosted
project yet, same caveat as the Edge Function).
