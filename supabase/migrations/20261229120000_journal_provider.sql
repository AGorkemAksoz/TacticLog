-- ---------------------------------------------------------------------------
-- Journal provider tagging for the Highlightly fallback.
--
-- Fixture ids are only unique inside one provider's id space (API-Football
-- ~7 digits, Highlightly ~10), so a journal row must record which upstream
-- minted its fixture_id. Uniqueness moves from (user, fixture) to
-- (user, provider, fixture). Existing rows are all API-Football.
-- ---------------------------------------------------------------------------
alter table public.match_journals
    add column provider text not null default 'api-football'
        check (provider in ('api-football', 'highlightly'));

comment on column public.match_journals.provider is
    'Upstream that minted fixture_id; ids are only unique per provider.';

-- Swap the uniqueness constraint (index-backed constraint rename keeps the
-- index, but the column list changes, so drop + recreate).
alter table public.match_journals
    drop constraint match_journals_user_id_fixture_id_key;

alter table public.match_journals
    add constraint match_journals_user_id_provider_fixture_id_key
        unique (user_id, provider, fixture_id);

-- Pull view must expose the new column; views cannot gain columns via
-- create or replace when the shape changes, so drop and recreate. Grants
-- are re-applied because recreate drops old grants.
drop view if exists public.sync_journals;
create view public.sync_journals as
    select id, user_id, fixture_id, provider, analysis_status, current_phase,
           match_snapshot, note_count, snapshot_count, device_origin,
           revision, created_at, updated_at, deleted_at
    from public.match_journals;

grant select on public.sync_journals to authenticated;
