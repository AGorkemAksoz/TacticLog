-- TacticLog initial schema.
--
-- Conventions (approved M2 design):
-- * Cloud PostgreSQL is the source of truth; the SwiftData store is a cache.
-- * Client-generated UUID primary keys keep offline writes referentially
--   complete before any server round-trip.
-- * Every user-owned row carries user_id (RLS key) and participates in a
--   composite (journal_id, user_id) -> (id, user_id) foreign key so a child
--   can never be attached to another user's journal, even in a bug.
-- * Soft deletes: deleted_at timestamp; tombstones sync like normal rows.
-- * updated_at is maintained by a database trigger (server-authoritative)
--   and, together with id, forms the incremental sync cursor
--   (updated_at, id) so records sharing one timestamp never go missing.
-- * Enums are text + CHECK constraints: readable dumps, painless additions.
--   Text values mirror the Swift domain raw values exactly.

-- gen_random_uuid() lives in core PostgreSQL since 15, so no extension is
-- strictly required. On hosted Supabase pgcrypto is available; some minimal
-- local engines are missing it, hence the guarded block.
create schema if not exists extensions;
do $$
begin
    execute 'create extension if not exists pgcrypto with schema extensions';
exception when others then
    raise notice 'pgcrypto unavailable (engine provides gen_random_uuid natively): %', sqlerrm;
end
$$;

-- ---------------------------------------------------------------------------
-- match_journals: one analysis journal per user per fixture.
-- ---------------------------------------------------------------------------
create table public.match_journals (
    id                uuid primary key default gen_random_uuid(),
    user_id           uuid not null references auth.users (id) on delete cascade,
    fixture_id        bigint not null,

    analysis_status   text not null default 'in_progress'
                      check (analysis_status in ('in_progress', 'completed')),
    current_phase     text not null default 'pre_match'
                      check (current_phase in ('pre_match', 'first_half',
                                               'half_time_review', 'second_half',
                                               'post_match')),

    -- Denormalized provider fixture snapshot so the journal list renders
    -- without provider data. Shape: MatchSnapshotInfo JSON.
    match_snapshot    jsonb not null check (jsonb_typeof(match_snapshot) = 'object'),

    -- Maintained by triggers (see 0002), never by the client.
    note_count        integer not null default 0 check (note_count >= 0),
    snapshot_count    integer not null default 0 check (snapshot_count >= 0),

    device_origin     text,

    created_at        timestamptz not null default now(),
    updated_at        timestamptz not null default now(),
    deleted_at        timestamptz,

    -- Exactly one journal per user per fixture. Deleted journals keep their
    -- row (tombstone) so the constraint also prevents duplicate re-creation;
    -- starting analysis again re-activates the tombstone instead.
    unique (user_id, fixture_id),

    -- FK target for child ownership integrity.
    unique (id, user_id)
);

comment on column public.match_journals.match_snapshot is
    'User-owned copy of provider fixture info (MatchSnapshotInfo JSON).';
comment on constraint match_journals_id_user_id_key on public.match_journals is
    'Referenced by child tables so a child''s user_id must match its journal owner.';

-- ---------------------------------------------------------------------------
-- match_notes: personal tactical observations.
-- ---------------------------------------------------------------------------
create table public.match_notes (
    id            uuid primary key default gen_random_uuid(),
    journal_id    uuid not null,
    user_id       uuid not null references auth.users (id) on delete cascade,

    minute        smallint check (minute between 0 and 300),
    -- Stoppage minutes so timeline entries can represent 45+2 / 90+5.
    added_time    smallint check (added_time between 0 and 30),

    category      text not null check (category in ('attacking_organization',
                    'defensive_organization', 'pressing', 'transition_play',
                    'player_role', 'formation_change', 'set_pieces', 'general')),
    tags          text[] not null default '{}'
                  check (tags <@ array['high_press', 'low_block', 'build_up',
                                       'width', 'half_space', 'midfield_overload',
                                       'inverted_fullback', 'counter_attack',
                                       'pressing_trap', 'rest_defense']::text[]),
    team_side     text not null default 'both'
                  check (team_side in ('both', 'home', 'away')),
    -- Optional player reference; object shape PlayerRef JSON when present.
    player_ref    jsonb check (player_ref is null or jsonb_typeof(player_ref) = 'object'),
    content       text not null check (length(btrim(content)) between 1 and 4000),

    created_at    timestamptz not null default now(),
    updated_at    timestamptz not null default now(),
    deleted_at    timestamptz,

    constraint notes_belong_to_own_journal
        foreign key (journal_id, user_id)
        references public.match_journals (id, user_id)
        on delete cascade
);

-- ---------------------------------------------------------------------------
-- tactical_snapshots: saved Tactical Board states.
-- ---------------------------------------------------------------------------
create table public.tactical_snapshots (
    id            uuid primary key default gen_random_uuid(),
    journal_id    uuid not null,
    user_id       uuid not null references auth.users (id) on delete cascade,

    team_side     text not null check (team_side in ('home', 'away')),
    minute        smallint check (minute between 0 and 300),
    added_time    smallint check (added_time between 0 and 30),
    game_phase    text not null check (game_phase in ('initial_formation',
                    'in_possession', 'out_of_possession', 'attacking_transition',
                    'defensive_transition', 'set_pieces')),
    formation     text check (formation is null or length(formation) <= 12),
    -- SnapshotPayload JSON (schemaVersion travels inside the payload).
    payload       jsonb not null check (jsonb_typeof(payload) = 'object'),
    description   text check (description is null or length(description) <= 500),

    created_at    timestamptz not null default now(),
    updated_at    timestamptz not null default now(),
    deleted_at    timestamptz,

    constraint snapshots_belong_to_own_journal
        foreign key (journal_id, user_id)
        references public.match_journals (id, user_id)
        on delete cascade
);

-- ---------------------------------------------------------------------------
-- Reviews: one per journal (not per user!), same timestamp/ownership
-- conventions as every other user-owned table.
-- ---------------------------------------------------------------------------
create table public.half_time_reviews (
    id                uuid primary key default gen_random_uuid(),
    journal_id        uuid not null,
    user_id           uuid not null references auth.users (id) on delete cascade,

    home_assessment   jsonb check (home_assessment is null
                                   or jsonb_typeof(home_assessment) = 'object'),
    away_assessment   jsonb check (away_assessment is null
                                   or jsonb_typeof(away_assessment) = 'object'),
    -- JSONB arrays with explicit validation instead of jsonb[] columns.
    problems          jsonb not null default '[]'
                      check (jsonb_typeof(problems) = 'array'),
    expectations      jsonb not null default '[]'
                      check (jsonb_typeof(expectations) = 'array'),

    created_at        timestamptz not null default now(),
    updated_at        timestamptz not null default now(),
    deleted_at        timestamptz,

    -- Exactly one half-time review per journal; a user has one per match.
    unique (journal_id),

    constraint half_time_reviews_belong_to_own_journal
        foreign key (journal_id, user_id)
        references public.match_journals (id, user_id)
        on delete cascade
);

create table public.post_match_reviews (
    id                    uuid primary key default gen_random_uuid(),
    journal_id            uuid not null,
    user_id               uuid not null references auth.users (id) on delete cascade,

    overview              text check (overview is null or length(overview) <= 8000),
    key_snapshot_ids      jsonb not null default '[]'
                          check (jsonb_typeof(key_snapshot_ids) = 'array'),
    player_observations   jsonb not null default '[]'
                          check (jsonb_typeof(player_observations) = 'array'),
    final_assessment      text check (final_assessment is null
                                      or length(final_assessment) <= 8000),
    completed_at          timestamptz,

    created_at            timestamptz not null default now(),
    updated_at            timestamptz not null default now(),
    deleted_at            timestamptz,

    unique (journal_id),

    constraint post_match_reviews_belong_to_own_journal
        foreign key (journal_id, user_id)
        references public.match_journals (id, user_id)
        on delete cascade
);

-- ---------------------------------------------------------------------------
-- user_profiles: app preferences; primary key doubles as the auth uid.
-- ---------------------------------------------------------------------------
create table public.user_profiles (
    id                         uuid primary key references auth.users (id) on delete cascade,
    display_name               text check (display_name is null
                                           or length(btrim(display_name)) between 1 and 60),
    favorite_competition_ids   integer[] not null default '{}',
    favorite_team_ids          integer[] not null default '{}',
    language                   text not null default 'en' check (language in ('en', 'tr')),
    appearance                 text not null default 'always_dark'
                               check (appearance in ('always_dark')),

    created_at                 timestamptz not null default now(),
    updated_at                 timestamptz not null default now(),
    deleted_at                 timestamptz
);

-- ---------------------------------------------------------------------------
-- Sync + access indexes.
-- (user_id, updated_at, id) serves the compound-keyset pull query
--   where user_id = auth.uid() and (updated_at, id) > (cursor_ts, cursor_id)
--   order by updated_at, id
-- which is why id is part of every sync index: rows written inside one
-- transaction share an identical updated_at and would otherwise be skipped.
-- ---------------------------------------------------------------------------
create index match_journals_sync_idx    on public.match_journals    (user_id, updated_at, id);
create index match_notes_sync_idx       on public.match_notes       (user_id, updated_at, id);
create index tactical_snapshots_sync_idx on public.tactical_snapshots (user_id, updated_at, id);
create index half_time_reviews_sync_idx on public.half_time_reviews (user_id, updated_at, id);
create index post_match_reviews_sync_idx on public.post_match_reviews (user_id, updated_at, id);
create index user_profiles_sync_idx     on public.user_profiles     (updated_at, id);

-- Child-side FK lookups (journal deletes cascade over these).
create index match_notes_journal_idx         on public.match_notes         (journal_id);
create index tactical_snapshots_journal_idx  on public.tactical_snapshots  (journal_id);
