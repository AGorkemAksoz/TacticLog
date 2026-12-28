-- Server-authoritative timestamps and database-maintained journal counters.

-- ---------------------------------------------------------------------------
-- updated_at trigger.
-- Always overwrites NEW.updated_at with the server clock, so the sync cursor
-- is driven exclusively by database time (last-write-wins resolves on the
-- server clock, never on device clocks). Clients send updated_at only as a
-- local-cache hint; the value is ignored on writes.
-- ---------------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
    new.updated_at := now();
    return new;
end;
$$;

create trigger match_journals_set_updated_at
    before update on public.match_journals
    for each row execute function public.set_updated_at();

create trigger match_notes_set_updated_at
    before update on public.match_notes
    for each row execute function public.set_updated_at();

create trigger tactical_snapshots_set_updated_at
    before update on public.tactical_snapshots
    for each row execute function public.set_updated_at();

create trigger half_time_reviews_set_updated_at
    before update on public.half_time_reviews
    for each row execute function public.set_updated_at();

create trigger post_match_reviews_set_updated_at
    before update on public.post_match_reviews
    for each row execute function public.set_updated_at();

create trigger user_profiles_set_updated_at
    before update on public.user_profiles
    for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- Journal counters.
-- note_count / snapshot_count are recomputed from live rows (deleted_at is
-- null) whenever a child changes, so they can never drift from reality and
-- clients never write them. Recomputing one journal per triggering row is
-- cheap: a journal holds tens of children.
-- ---------------------------------------------------------------------------
create or replace function public.refresh_journal_counters()
returns trigger
language plpgsql
as $$
declare
    target_journal uuid := coalesce(new.journal_id, old.journal_id);
begin
    update public.match_journals j
    set note_count = (
            select count(*) from public.match_notes n
            where n.journal_id = target_journal and n.deleted_at is null
        ),
        snapshot_count = (
            select count(*) from public.tactical_snapshots s
            where s.journal_id = target_journal and s.deleted_at is null
        )
    where j.id = target_journal;
    return coalesce(new, old);
end;
$$;

create trigger match_notes_refresh_counters
    after insert or delete or update of journal_id, deleted_at
    on public.match_notes
    for each row execute function public.refresh_journal_counters();

create trigger tactical_snapshots_refresh_counters
    after insert or delete or update of journal_id, deleted_at
    on public.tactical_snapshots
    for each row execute function public.refresh_journal_counters();

-- ---------------------------------------------------------------------------
-- Convenience view for the incremental pull used by the sync layer:
--   select * from public.sync_notes where user_id = auth.uid()
--     and (updated_at, id) > (cursor_ts, cursor_id)
--   order by updated_at, id;
-- The view also makes the pull contract reviewable in one place.
-- ---------------------------------------------------------------------------
create or replace view public.sync_journals as
    select id, user_id, fixture_id, analysis_status, current_phase,
           match_snapshot, note_count, snapshot_count, device_origin,
           created_at, updated_at, deleted_at
    from public.match_journals;

create or replace view public.sync_notes as
    select id, journal_id, user_id, minute, added_time, category, tags,
           team_side, player_ref, content,
           created_at, updated_at, deleted_at
    from public.match_notes;

create or replace view public.sync_snapshots as
    select id, journal_id, user_id, team_side, minute, added_time, game_phase,
           formation, payload, description,
           created_at, updated_at, deleted_at
    from public.tactical_snapshots;
