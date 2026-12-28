-- Server-side row revisions for optimistic concurrency.
--
-- `updated_at` stays the pull keyset cursor, but it is a poor compare-
-- against token: two writes in the same microsecond and cross-timezone
-- text round-tripping make it fragile. A monotonic integer `revision`,
-- maintained by the same trigger family that owns `updated_at`, gives the
-- sync client an exact version token: guarded updates carry the revision
-- they last saw, and any mismatch is a detected concurrent edit — never a
-- silent overwrite.
--
-- Clients may send `revision` on insert/update; it is always overwritten
-- server-side (DEFAULT 1 on insert, old.revision + 1 on update), so a
-- client can never forge or roll back a revision.

alter table public.match_journals
    add column if not exists revision bigint not null default 1;
alter table public.match_notes
    add column if not exists revision bigint not null default 1;
alter table public.tactical_snapshots
    add column if not exists revision bigint not null default 1;
alter table public.half_time_reviews
    add column if not exists revision bigint not null default 1;
alter table public.post_match_reviews
    add column if not exists revision bigint not null default 1;

-- Separate trigger function for the five sync tables: bumps the revision
-- alongside the server-authoritative timestamp. `user_profiles` keeps the
-- original `set_updated_at` (it does not participate in sync).
create or replace function public.set_updated_at_and_revision()
returns trigger
language plpgsql
as $$
begin
    new.updated_at := now();
    new.revision := old.revision + 1;
    return new;
end;
$$;

drop trigger match_journals_set_updated_at on public.match_journals;
create trigger match_journals_set_updated_at
    before update on public.match_journals
    for each row execute function public.set_updated_at_and_revision();

drop trigger match_notes_set_updated_at on public.match_notes;
create trigger match_notes_set_updated_at
    before update on public.match_notes
    for each row execute function public.set_updated_at_and_revision();

drop trigger tactical_snapshots_set_updated_at on public.tactical_snapshots;
create trigger tactical_snapshots_set_updated_at
    before update on public.tactical_snapshots
    for each row execute function public.set_updated_at_and_revision();

drop trigger half_time_reviews_set_updated_at on public.half_time_reviews;
create trigger half_time_reviews_set_updated_at
    before update on public.half_time_reviews
    for each row execute function public.set_updated_at_and_revision();

drop trigger post_match_reviews_set_updated_at on public.post_match_reviews;
create trigger post_match_reviews_set_updated_at
    before update on public.post_match_reviews
    for each row execute function public.set_updated_at_and_revision();

-- Pull views expose the revision so the pull contract stays reviewable in
-- one place. Dropped and recreated: `create or replace view` cannot insert
-- new columns. Grants are re-applied because recreate drops old grants.
drop view if exists public.sync_journals;
create view public.sync_journals as
    select id, user_id, fixture_id, analysis_status, current_phase,
           match_snapshot, note_count, snapshot_count, device_origin,
           revision, created_at, updated_at, deleted_at
    from public.match_journals;

drop view if exists public.sync_notes;
create view public.sync_notes as
    select id, journal_id, user_id, minute, added_time, category, tags,
           team_side, player_ref, content,
           revision, created_at, updated_at, deleted_at
    from public.match_notes;

drop view if exists public.sync_snapshots;
create view public.sync_snapshots as
    select id, journal_id, user_id, team_side, minute, added_time, game_phase,
           formation, payload, description,
           revision, created_at, updated_at, deleted_at
    from public.tactical_snapshots;

grant select on public.sync_journals, public.sync_notes, public.sync_snapshots
    to authenticated;
