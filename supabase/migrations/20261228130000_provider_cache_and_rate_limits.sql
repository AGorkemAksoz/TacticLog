-- Shared backing store for the football Edge Function:
-- cross-instance cache + atomic rate limiting.
--
-- Both objects are service-role only: RLS is enabled with zero policies so
-- client keys can never read provider responses or reset counters. The
-- Edge Function uses the service role key, which bypasses RLS.

create table public.provider_cache (
    request_key  text primary key,
    -- Envelope: {response, paging, expiresAtMs}; expires_at duplicates the
    -- logical expiry in database time for physical sweeps.
    value        jsonb not null,
    expires_at   timestamptz not null,
    updated_at   timestamptz not null default now()
);

alter table public.provider_cache enable row level security;

-- Hosted Supabase grants table privileges to anon/authenticated/service_role
-- through schema default privileges, so the zero-policy RLS (not the
-- absence of grants) is what hides provider data from clients. The grants
-- are stated explicitly here to keep local engines behaviour-identical.
grant select, insert, update, delete on table public.provider_cache
    to anon, authenticated, service_role;

create index provider_cache_expires_idx on public.provider_cache (expires_at);

comment on table public.provider_cache is
    'Football proxy cache keyed by normalized provider request; shared across Edge Function instances and users.';

-- Opportunistic sweep so expired rows do not accumulate (called from the
-- Edge Function on writes; cheap with the expiry index).
create or replace function public.provider_cache_sweep()
returns integer
language sql
security definer
set search_path = public, pg_temp
as $$
    with deleted as (
        delete from public.provider_cache
        where expires_at < now() - interval '1 hour'
        returning 1
    )
    select count(*) from deleted;
$$;

revoke all on function public.provider_cache_sweep() from public;
grant execute on function public.provider_cache_sweep() to service_role;

-- Fixed-window rate limit, atomic per (bucket, window). One statement does
-- insert-or-increment and the decision, so concurrent Edge Function
-- instances cannot oversubscribe the window.
create table public.rate_limit_buckets (
    bucket        text not null,
    window_start  timestamptz not null,
    calls         integer not null default 1 check (calls >= 0),
    primary key (bucket, window_start)
);

alter table public.rate_limit_buckets enable row level security;

grant select, insert, update, delete on table public.rate_limit_buckets
    to anon, authenticated, service_role;

create index rate_limit_buckets_window_idx on public.rate_limit_buckets (window_start);

create or replace function public.rate_limit_consume(
    p_bucket         text,
    p_window_seconds integer,
    p_max_calls      integer
)
returns table (allowed boolean, remaining integer, retry_after_seconds integer)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    v_now          timestamptz := now();
    v_window_start timestamptz;
    v_calls        integer;
begin
    if p_window_seconds < 1 or p_max_calls < 1 then
        raise exception 'rate_limit_consume: window_seconds and max_calls must be positive';
    end if;

    v_window_start := to_timestamp(
        floor(extract(epoch from v_now) / p_window_seconds) * p_window_seconds
    );

    insert into public.rate_limit_buckets (bucket, window_start, calls)
    values (p_bucket, v_window_start, 1)
    on conflict (bucket, window_start)
    do update set calls = public.rate_limit_buckets.calls + 1
    returning public.rate_limit_buckets.calls into v_calls;

    -- Sweep old windows opportunistically.
    delete from public.rate_limit_buckets
    where window_start < v_now - make_interval(secs => p_window_seconds * 4);

    return query
    select
        v_calls <= p_max_calls,
        greatest(p_max_calls - v_calls, 0),
        -- On denial, tell the caller how long until this window closes.
        case when v_calls <= p_max_calls
             then 0
             else (extract(epoch from (v_window_start + make_interval(secs => p_window_seconds)))
                   - extract(epoch from v_now))::integer
        end;
end;
$$;

revoke all on function public.rate_limit_consume(text, integer, integer) from public;
grant execute on function public.rate_limit_consume(text, integer, integer) to service_role;
