# TacticLog Supabase Backend

Migrations and database tests for the TacticLog Postgres schema.

## Layout

```
supabase/
├── config.toml                       CLI project config (not linked to a hosted project yet)
├── migrations/
│   ├── 20261228120000_initial_schema.sql      tables, constraints, composite-FK ownership, sync indexes
│   ├── 20261228120100_triggers_and_counters.sql  updated_at triggers, journal counters, sync views
│   └── 20261228120200_row_level_security.sql  per-user RLS policies + grants
└── tests/
    ├── package.json                  PGlite harness (no Docker needed)
    ├── run_rls_tests.mjs             applies migrations + suite on real PostgreSQL (WASM)
    └── database/
        ├── bootstrap_local_auth.sql  local emulation of auth.users / auth.uid() / roles
        └── rls_isolation.sql         30-assertion integration suite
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
bootstrap + all migrations, and runs `rls_isolation.sql`, which impersonates
two users through `request.jwt.claims` + `set role authenticated` and asserts:

- full own-row CRUD for an anonymous user;
- cross-user isolation on select/update/delete and RLS `WITH CHECK` rejects;
- composite-FK protection (child cannot attach to another user's journal);
- uniqueness rules (one journal per fixture, one review per journal);
- CHECK constraints (added_time range, allowed tags, payload shape, content);
- trigger-maintained counters and soft-delete tombstones;
- server-clock overwrite of `updated_at`;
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

`tests/database/*` are never pushed; `bootstrap_local_auth.sql` is for plain
Postgres engines only. The Edge Function proxy (API-Football) is the next
milestone step and does not touch the database.
