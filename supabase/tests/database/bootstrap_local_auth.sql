-- Local-only bootstrap that emulates the Supabase-managed auth objects so
-- the schema and its RLS policies can be exercised on any PostgreSQL
-- (PGlite in CI-less local runs). A hosted Supabase project already provides
-- auth.users, auth.uid() and the anon/authenticated/service_role roles, so
-- this file is NOT part of supabase/migrations and is not applied remotely.

create schema if not exists auth;

create table if not exists auth.users (
    id           uuid primary key default gen_random_uuid(),
    email        text unique,
    is_anonymous boolean not null default false,
    created_at   timestamptz not null default now()
);

-- Supabase's auth.uid() reads the request.jwt.claims GUC the API gateway
-- sets per request. The same mechanism lets the test suite switch identity.
create or replace function auth.uid()
returns uuid
language sql
stable
as $$
    select ((nullif(current_setting('request.jwt.claims', true), ''))::jsonb ->> 'sub')::uuid;
$$;

do $$
begin
    if not exists (select 1 from pg_roles where rolname = 'authenticated') then
        create role authenticated nologin;
    end if;
    if not exists (select 1 from pg_roles where rolname = 'anon') then
        create role anon nologin;
    end if;
    if not exists (select 1 from pg_roles where rolname = 'service_role') then
        create role service_role nologin bypassrls;
    end if;
end
$$;
