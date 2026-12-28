-- TacticLog database integration tests: RLS isolation, ownership integrity,
-- counters, triggers, tombstones, sync cursor completeness and child
-- relationship rules.
--
-- Run via supabase/tests/run_rls_tests.mjs (PGlite) or with psql against any
-- database built from supabase/migrations (hosted projects already provide
-- auth.* objects, skip bootstrap_local_auth.sql there).
--
-- Two distinct test users exercise every policy from both sides; one of them
-- additionally starts anonymous and is "linked" to an email mid-suite.

\set ON_ERROR_STOP on

-- ===========================================================================
-- Fixtures (as owner)
-- ===========================================================================
create schema if not exists tests;

-- Assertions are logged here (engine-agnostic: PGlite reads them back after
-- the run, psql users additionally see RAISE NOTICE output).
create table if not exists tests.log (
    seq     serial primary key,
    message text
);
grant usage on schema tests to authenticated;
grant select, insert on table tests.log to authenticated;
grant usage on all sequences in schema tests to authenticated;

create or replace function tests.as_user(uid uuid)
returns void
language plpgsql
as $$
begin
    perform set_config('request.jwt.claims',
        json_build_object('sub', uid::text, 'role', 'authenticated')::text, false);
    execute 'set role authenticated';
end;
$$;

create or replace function tests.as_owner()
returns void
language plpgsql
as $$
begin
    execute 'reset role';
    perform set_config('request.jwt.claims', '', false);
end;
$$;

-- SECURITY INVOKER on purpose: the statement under test must run with the
-- current impersonated role, otherwise RLS would be bypassed by the owner.
create or replace function tests.expect_fail(hint text, sqltext text, code text)
returns void
language plpgsql
as $$
begin
    begin
        execute sqltext;
    exception
        when others then
            if sqlstate = code then
                insert into tests.log (message)
                    values (format('ok (expected %s): %s', code, hint));
                return;
            end if;
            raise exception 'TEST FAILED (%): expected sqlstate %, got %', hint, code, sqlstate;
    end;
    raise exception 'TEST FAILED (%): expected sqlstate %, statement succeeded', hint, code;
end;
$$;

create or replace function tests.check(cond boolean, hint text)
returns void
language plpgsql
security definer
set search_path = tests, pg_temp
as $$
begin
    if cond is null or not cond then
        raise exception 'TEST FAILED: %', hint;
    end if;
    insert into tests.log (message) values (concat('ok: ', hint));
end;
$$;

insert into auth.users (id, email, is_anonymous) values
    ('00000000-0000-4000-8000-00000000000a', null, true),
    ('00000000-0000-4000-8000-00000000000b', null, false);

-- ===========================================================================
-- 1. Own-row CRUD (anonymous user A operates normally)
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    journal uuid;
begin
    perform tests.as_user(a);

    insert into public.match_journals (user_id, fixture_id, match_snapshot)
    values (a, 900001, '{"homeTeamName":"Arsenal"}'::jsonb)
    returning id into journal;

    perform tests.check(journal is not null, 'anonymous user can create a journal');

    insert into public.match_notes (journal_id, user_id, minute, added_time,
                                    category, tags, content)
    values (journal, a, 90, 5, 'pressing', array['high_press','half_space'],
            'Press triggers on CB pass late in the half');
    perform tests.check(true, 'note with minute 90+5 and valid tags accepted');

    insert into public.tactical_snapshots (journal_id, user_id, team_side,
                                           game_phase, payload)
    values (journal, a, 'home', 'in_possession', '{"schemaVersion":1}'::jsonb);
    perform tests.check(true, 'snapshot accepted');

    insert into public.half_time_reviews (journal_id, user_id, problems, expectations)
    values (journal, a, '["wide overloads"]'::jsonb, '["press earlier"]'::jsonb);
    insert into public.post_match_reviews (journal_id, user_id, overview, completed_at)
    values (journal, a, 'deserved win', now());
    perform tests.check(true, 'half-time AND post-match reviews coexist on one journal');

    insert into public.user_profiles (id, display_name, favorite_competition_ids)
    values (a, 'Gorkem', array[39, 203]);
    perform tests.check(true, 'profile row keyed by auth uid accepted');

    -- A second journal: proves user_id is NOT globally unique on reviews.
    declare journal2 uuid;
    begin
        insert into public.match_journals (user_id, fixture_id, match_snapshot)
        values (a, 900002, '{"homeTeamName":"Galatasaray"}'::jsonb)
        returning id into journal2;
        insert into public.half_time_reviews (journal_id, user_id)
        values (journal2, a);
        perform tests.check(true, 'same user has half-time reviews on two journals');
    exception when unique_violation then
        raise exception 'TEST FAILED: user_id must not be globally unique on half_time_reviews';
    end;

    perform tests.as_owner();
end;
$$;

-- ===========================================================================
-- 2. Cross-user isolation
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    b constant uuid := '00000000-0000-4000-8000-00000000000b';
    visible integer;
    a_journal uuid;
    a_note uuid;
begin
    select id into a_journal from public.match_journals where user_id = a
     order by created_at limit 1;
    select id into a_note from public.match_notes where user_id = a limit 1;

    perform tests.as_user(b);

    select count(*) into visible from public.match_journals;
    perform tests.check(visible = 0, 'user B sees none of A''s journals');

    select count(*) into visible from public.match_notes;
    perform tests.check(visible = 0, 'user B sees none of A''s notes');

    execute format(
        'update public.match_journals set current_phase = %L where id = %L',
        'post_match', a_journal);
    get diagnostics visible = row_count;
    perform tests.check(visible = 0, 'user B updates zero rows of A''s journal');

    execute format('delete from public.match_notes where id = %L', a_note);
    get diagnostics visible = row_count;
    perform tests.check(visible = 0, 'user B deletes zero rows of A''s note');

    -- B cannot insert under A's user_id (RLS WITH CHECK).
    perform tests.expect_fail(
        'B cannot insert a journal owned by A',
        format('insert into public.match_journals (user_id, fixture_id, match_snapshot) values (%L, 7, ''{}''::jsonb)', a),
        '42501');

    -- B cannot attach a note to A's journal: composite (journal_id, user_id)
    -- FK cannot see A's parent row through RLS, so ownership is enforced a
    -- second time even if RLS alone regressed.
    perform tests.expect_fail(
        'B cannot insert a note into A''s journal',
        format('insert into public.match_notes (journal_id, user_id, category, content) values (%L, %L, %L, %L)',
               a_journal, b, 'general', 'foreign note'),
        '23503');

    -- B creates its own journal: multi-user data for later assertions.
    insert into public.match_journals (user_id, fixture_id, match_snapshot)
    values (b, 900003, '{"homeTeamName":"Fenerbahçe"}'::jsonb);
    perform tests.check(true, 'user B can create its own journal');

    perform tests.as_owner();
end;
$$;

-- ===========================================================================
-- 3. Constraint rules
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    journal uuid;
begin
    select id into journal from public.match_journals where user_id = a
     order by created_at limit 1;

    perform tests.as_user(a);

    -- One journal per fixture.
    perform tests.expect_fail('duplicate journal for same fixture rejected',
        format('insert into public.match_journals (user_id, fixture_id, match_snapshot) values (%L, 900001, ''{}''::jsonb)', a),
        '23505');

    -- One half-time review per journal.
    perform tests.expect_fail('second half-time review on one journal rejected',
        format('insert into public.half_time_reviews (journal_id, user_id) values (%L, %L)', journal, a),
        '23505');

    -- added_time range.
    perform tests.expect_fail('added_time above 30 rejected',
        format('insert into public.match_notes (journal_id, user_id, minute, added_time, category, content) values (%L, %L, 90, 31, %L, %L)',
               journal, a, 'general', 'x'),
        '23514');

    -- Unknown tag rejected.
    perform tests.expect_fail('unknown observation tag rejected',
        format('insert into public.match_notes (journal_id, user_id, category, tags, content) values (%L, %L, %L, %L, %L)',
               journal, a, 'general', array['not_a_tag'], 'x'),
        '23514');

    -- Snapshot payload must be an object.
    perform tests.expect_fail('non-object snapshot payload rejected',
        format('insert into public.tactical_snapshots (journal_id, user_id, team_side, game_phase, payload) values (%L, %L, %L, %L, %L)',
               journal, a, 'home', 'set_pieces', '[1,2]'::jsonb),
        '23514');

    -- Empty content rejected.
    perform tests.expect_fail('blank note content rejected',
        format('insert into public.match_notes (journal_id, user_id, category, content) values (%L, %L, %L, %L)',
               journal, a, 'general', '   '),
        '23514');

    perform tests.as_owner();
end;
$$;

-- ===========================================================================
-- 4. Server-authoritative updated_at + database-maintained counters
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    journal uuid;
    before_ts timestamptz;
    rec record;
begin
    select id into journal from public.match_journals where user_id = a
     order by created_at limit 1;

    perform tests.as_user(a);

    insert into public.match_notes (journal_id, user_id, category, content)
    values (journal, a, 'general', 'counter probe one'),
           (journal, a, 'general', 'counter probe two');

    select note_count, snapshot_count into rec from public.match_journals where id = journal;
    perform tests.check(rec.note_count = 3 and rec.snapshot_count >= 1,
                        format('counters auto-maintain after inserts (note_count=%s)', rec.note_count));

    -- Soft delete decrements the counter; row remains for sync (tombstone).
    update public.match_notes set deleted_at = now()
    where id = (select id from public.match_notes
                where journal_id = journal and deleted_at is null
                order by created_at limit 1);

    select note_count into rec from public.match_journals where id = journal;
    perform tests.check(rec.note_count = 2,
                        'soft-deleted note decrements note_count but tombstone stays');

    select count(*) as total into rec from public.match_notes
    where journal_id = journal and deleted_at is not null;
    perform tests.check(rec.total >= 1, 'tombstone row still present for incremental sync');

    -- updated_at is the server clock even if the client sends an old value.
    select updated_at into before_ts from public.match_journals where id = journal;
    update public.match_journals
    set current_phase = 'first_half', updated_at = '2000-01-01T00:00:00Z'
    where id = journal;
    perform tests.check(
        (select updated_at from public.match_journals where id = journal) >= before_ts,
        'client-supplied updated_at is overwritten by the server clock');

    perform tests.as_owner();
end;
$$;

-- ===========================================================================
-- 5. Sync cursor completeness: rows written in one transaction share an
--    identical updated_at; the (updated_at, id) keyset must still return all
--    of them on incremental pulls.
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    cursor_ts timestamptz;
    cursor_id uuid;
    pulled integer;
    naive integer;
begin
    perform tests.as_user(a);

    -- Three rows written by one statement share an identical updated_at.
    insert into public.match_notes (journal_id, user_id, category, content)
    select j.id, a, 'general', 'same-timestamp sync ' || s
    from (select id from public.match_journals where user_id = a limit 1) j,
         generate_series(1, 3) s;

    -- Resume from the first row's (updated_at, id) position.
    select updated_at, id into cursor_ts, cursor_id
    from public.match_notes
    where user_id = a and content like 'same-timestamp sync%'
    order by updated_at, id
    limit 1;

    -- A naive updated_at-only cursor would skip every remaining row.
    select count(*) into naive from public.match_notes
    where user_id = a and content like 'same-timestamp sync%'
      and updated_at > cursor_ts;
    perform tests.check(naive = 0,
        'sanity: same-statement rows share one updated_at (naive cursor would skip them)');

    select count(*) into pulled from public.match_notes
    where user_id = a and content like 'same-timestamp sync%'
      and (updated_at, id) > (cursor_ts, cursor_id);
    perform tests.check(pulled = 2,
        'compound (updated_at, id) cursor returns same-timestamp rows instead of skipping them');

    perform tests.as_owner();
end;
$$;

-- ===========================================================================
-- 6. Anonymous-to-email link keeps ownership (same auth uid, flag flips)
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    journals_before integer;
    journals_after integer;
begin
    perform tests.as_owner();
    update auth.users set is_anonymous = false, email = 'a@example.com'
    where id = a;

    perform tests.as_user(a);
    select count(*) into journals_after from public.match_journals;
    perform tests.check(journals_after >= 2,
        'after email link the same uid still owns and sees all its journals');

    perform tests.as_owner();
    select count(*) into journals_before from public.match_journals where user_id = a;
    perform tests.check(journals_before = journals_after,
        'linking creates no data change: ownership is keyed by uid alone');
end;
$$;

-- ===========================================================================
-- 7. Hard delete cascades to children
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    journal uuid;
    children integer;
begin
    select id into journal from public.match_journals where user_id = a
     order by created_at desc limit 1;

    perform tests.as_user(a);
    delete from public.match_journals where id = journal;
    perform tests.as_owner();

    select count(*) into children from public.match_notes where journal_id = journal;
    perform tests.check(children = 0, 'journal delete cascades to notes');
    select count(*) into children from public.half_time_reviews where journal_id = journal;
    perform tests.check(children = 0, 'journal delete cascades to half-time reviews');
end;
$$;

-- ===========================================================================
-- 8. Service/owner path can read everything (bypass check for admin tasks)
-- ===========================================================================
do $$
declare
    total integer;
begin
    perform tests.as_owner();
    select count(*) into total from public.match_journals;
    perform tests.check(total >= 2, 'service role sees all journals');
end;
$$;

select 'ALL DATABASE TESTS PASSED' as result;
