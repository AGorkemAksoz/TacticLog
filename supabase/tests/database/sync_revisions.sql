-- ===========================================================================
-- Server-side row revisions (sync_revisions migration): the optimistic
-- concurrency token the sync engine replays on every guarded update.
-- Revisions are trigger-maintained: 1 on insert, old + 1 on every update,
-- and never forgeable by the client.
-- ===========================================================================

-- Insert starts the revision counter at 1.
do $$
declare
    u constant uuid := '00000000-0000-4000-8000-00000000000a';
    j constant uuid := '00000000-0000-5000-8000-000000000001';
    rev bigint;
begin
    perform tests.as_user(u);
    insert into public.match_journals (id, user_id, fixture_id, match_snapshot)
    values (j, u, 424242, '{"homeTeamName":"Arsenal"}'::jsonb);

    select revision into rev from public.match_journals where id = j;
    perform tests.check(rev = 1, 'journal insert starts at revision 1');
end;
$$;

-- Every update bumps the revision; a client-sent revision is overwritten.
do $$
declare
    u constant uuid := '00000000-0000-4000-8000-00000000000a';
    j constant uuid := '00000000-0000-5000-8000-000000000001';
    rev bigint;
begin
    perform tests.as_user(u);

    update public.match_journals set current_phase = 'first_half' where id = j;
    select revision into rev from public.match_journals where id = j;
    perform tests.check(rev = 2, 'journal update bumps revision to 2');

    -- A client may send `revision`, but can never forge or roll it back:
    -- the trigger rewrites it to old + 1 no matter what was submitted.
    update public.match_journals set revision = 999, current_phase = 'pre_match' where id = j;
    select revision into rev from public.match_journals where id = j;
    perform tests.check(rev = 3, 'client-supplied revision is overwritten server-side');
end;
$$;

-- Tombstone and restore flows keep bumping the revision, so a guarded
-- update against a stale token can never race past a delete or restore.
do $$
declare
    u constant uuid := '00000000-0000-4000-8000-00000000000a';
    j constant uuid := '00000000-0000-5000-8000-000000000001';
    n constant uuid := '00000000-0000-5000-8000-000000000002';
    rev bigint;
    flag boolean;
begin
    perform tests.as_user(u);

    insert into public.match_notes (id, journal_id, user_id, minute, added_time, category, content)
    values (n, j, u, 45, 3, 'pressing', 'Stoppage press');
    select revision into rev from public.match_notes where id = n;
    perform tests.check(rev = 1, 'note insert starts at revision 1');

    update public.match_notes set deleted_at = now() where id = n;
    select revision, deleted_at is not null into rev, flag
      from public.match_notes where id = n;
    perform tests.check(rev = 2, 'soft delete bumps the revision');
    perform tests.check(flag, 'soft delete records the tombstone');

    update public.match_notes set deleted_at = null where id = n;
    select revision, deleted_at is null into rev, flag
      from public.match_notes where id = n;
    perform tests.check(rev = 3, 'restore bumps the revision');
    perform tests.check(flag, 'restore clears the tombstone');

    -- The guarded-update pattern itself: matching the seen revision hits
    -- exactly one row, a stale token matches nothing (conflict detected).
    update public.match_notes set content = 'guarded write' where id = n and revision = 3;
    select revision, content = 'guarded write' into rev, flag
      from public.match_notes where id = n;
    perform tests.check(rev = 4 and flag, 'update guarded by the seen revision lands');

    update public.match_notes set content = 'stale write' where id = n and revision = 2;
    select content = 'guarded write' into flag from public.match_notes where id = n;
    perform tests.check(flag, 'stale revision guard silently rejects the concurrent write');
end;
$$;

-- added_time and formation stay writable (client columns, not trigger-owned).
do $$
declare
    u constant uuid := '00000000-0000-4000-8000-00000000000a';
    j constant uuid := '00000000-0000-5000-8000-000000000001';
    s constant uuid := '00000000-0000-5000-8000-000000000003';
    at_small smallint;
    form text;
begin
    perform tests.as_user(u);
    insert into public.tactical_snapshots
        (id, journal_id, user_id, team_side, minute, added_time, game_phase, formation, payload)
    values (s, j, u, 'home', 90, 5, 'in_possession', '4-3-3',
            '{"schemaVersion":1,"formationLabel":"4-3-3","players":[],"annotations":[]}'::jsonb);

    select added_time, formation into at_small, form
      from public.tactical_snapshots where id = s;
    perform tests.check(at_small = 5, 'snapshot stores added_time');
    perform tests.check(form = '4-3-3', 'snapshot stores the formation column');
end;
$$;

-- Schema contract: the five sync tables carry revision (and the pull views
-- expose it); user_profiles stays on the plain updated_at trigger.
do $$
declare
    c integer;
begin
    select count(*) into c from information_schema.columns
     where table_schema = 'public'
       and table_name in ('match_journals', 'match_notes', 'tactical_snapshots',
                          'half_time_reviews', 'post_match_reviews')
       and column_name = 'revision';
    perform tests.check(c = 5, 'all five sync tables carry a revision column');

    select count(*) into c from information_schema.columns
     where table_schema = 'public' and table_name = 'user_profiles'
       and column_name = 'revision';
    perform tests.check(c = 0, 'user_profiles stays out of revision tracking');

    select count(*) into c from information_schema.columns
     where table_schema = 'public' and table_name = 'sync_notes'
       and column_name = 'revision';
    perform tests.check(c = 1, 'sync pull views expose the revision');
end;
$$;
