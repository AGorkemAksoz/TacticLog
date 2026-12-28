-- Row Level Security.
--
-- Anonymous and email users are both the `authenticated` role with a real
-- auth.uid(), so one uniform policy set covers guest and permanent accounts.
-- The service role (Edge Function admin tasks) bypasses RLS by design; the
-- football proxy does not touch the database at all. The `anon` role gets
-- no grants on user data: every client write happens behind a session.

alter table public.match_journals      enable row level security;
alter table public.match_notes         enable row level security;
alter table public.tactical_snapshots  enable row level security;
alter table public.half_time_reviews   enable row level security;
alter table public.post_match_reviews  enable row level security;
alter table public.user_profiles       enable row level security;

-- ---------------------------------------------------------------------------
-- match_journals
-- ---------------------------------------------------------------------------
create policy journals_select_own on public.match_journals
    for select to authenticated
    using ((select auth.uid()) = user_id);

create policy journals_insert_own on public.match_journals
    for insert to authenticated
    with check ((select auth.uid()) = user_id);

create policy journals_update_own on public.match_journals
    for update to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

create policy journals_delete_own on public.match_journals
    for delete to authenticated
    using ((select auth.uid()) = user_id);

-- ---------------------------------------------------------------------------
-- match_notes
-- ---------------------------------------------------------------------------
create policy notes_select_own on public.match_notes
    for select to authenticated
    using ((select auth.uid()) = user_id);

create policy notes_insert_own on public.match_notes
    for insert to authenticated
    with check ((select auth.uid()) = user_id);

create policy notes_update_own on public.match_notes
    for update to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

create policy notes_delete_own on public.match_notes
    for delete to authenticated
    using ((select auth.uid()) = user_id);

-- ---------------------------------------------------------------------------
-- tactical_snapshots
-- ---------------------------------------------------------------------------
create policy snapshots_select_own on public.tactical_snapshots
    for select to authenticated
    using ((select auth.uid()) = user_id);

create policy snapshots_insert_own on public.tactical_snapshots
    for insert to authenticated
    with check ((select auth.uid()) = user_id);

create policy snapshots_update_own on public.tactical_snapshots
    for update to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

create policy snapshots_delete_own on public.tactical_snapshots
    for delete to authenticated
    using ((select auth.uid()) = user_id);

-- ---------------------------------------------------------------------------
-- half_time_reviews
-- ---------------------------------------------------------------------------
create policy half_time_reviews_select_own on public.half_time_reviews
    for select to authenticated
    using ((select auth.uid()) = user_id);

create policy half_time_reviews_insert_own on public.half_time_reviews
    for insert to authenticated
    with check ((select auth.uid()) = user_id);

create policy half_time_reviews_update_own on public.half_time_reviews
    for update to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

create policy half_time_reviews_delete_own on public.half_time_reviews
    for delete to authenticated
    using ((select auth.uid()) = user_id);

-- ---------------------------------------------------------------------------
-- post_match_reviews
-- ---------------------------------------------------------------------------
create policy post_match_reviews_select_own on public.post_match_reviews
    for select to authenticated
    using ((select auth.uid()) = user_id);

create policy post_match_reviews_insert_own on public.post_match_reviews
    for insert to authenticated
    with check ((select auth.uid()) = user_id);

create policy post_match_reviews_update_own on public.post_match_reviews
    for update to authenticated
    using ((select auth.uid()) = user_id)
    with check ((select auth.uid()) = user_id);

create policy post_match_reviews_delete_own on public.post_match_reviews
    for delete to authenticated
    using ((select auth.uid()) = user_id);

-- ---------------------------------------------------------------------------
-- user_profiles (primary key doubles as the auth uid)
-- ---------------------------------------------------------------------------
create policy profiles_select_own on public.user_profiles
    for select to authenticated
    using ((select auth.uid()) = id);

create policy profiles_insert_own on public.user_profiles
    for insert to authenticated
    with check ((select auth.uid()) = id);

create policy profiles_update_own on public.user_profiles
    for update to authenticated
    using ((select auth.uid()) = id)
    with check ((select auth.uid()) = id);

create policy profiles_delete_own on public.user_profiles
    for delete to authenticated
    using ((select auth.uid()) = id);

-- ---------------------------------------------------------------------------
-- Grants. Hosted Supabase already grants these through default privileges;
-- stating them explicitly keeps least-privilege intent reviewable and makes
-- the schema portable to local test engines. No grants to anon on user data.
-- ---------------------------------------------------------------------------
grant usage on schema public to authenticated;

grant select, insert, update, delete
    on public.match_journals, public.match_notes, public.tactical_snapshots,
       public.half_time_reviews, public.post_match_reviews, public.user_profiles
    to authenticated;

grant select on public.sync_journals, public.sync_notes, public.sync_snapshots
    to authenticated;
