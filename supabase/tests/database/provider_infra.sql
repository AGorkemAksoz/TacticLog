-- TacticLog database integration tests: Edge Function backing store.
--
-- Covers migrations/20261228130000_provider_cache_and_rate_limits.sql:
-- RLS lockdown of provider_cache / rate_limit_buckets, execute privileges on
-- the service-role-only functions, atomic fixed-window semantics of
-- rate_limit_consume and the expiry sweep.
--
-- Runs AFTER rls_isolation.sql in the same session (reuses tests.* helpers).

-- ===========================================================================
-- 1. Client roles can see and touch nothing
-- ===========================================================================
do $$
declare
    a constant uuid := '00000000-0000-4000-8000-00000000000a';
    n integer;
begin
    perform tests.as_user(a);

    -- RLS with zero policies: reads return nothing, writes are refused.
    select count(*) into n from public.provider_cache;
    perform tests.check(n = 0, 'authenticated client reads zero provider_cache rows');
    select count(*) into n from public.rate_limit_buckets;
    perform tests.check(n = 0, 'authenticated client reads zero rate_limit_buckets rows');

    perform tests.expect_fail('client insert into provider_cache',
        'insert into public.provider_cache (request_key, value, expires_at)
         values (''k'', ''{}''::jsonb, now())', '42501');
    perform tests.expect_fail('client insert into rate_limit_buckets',
        'insert into public.rate_limit_buckets (bucket, window_start)
         values (''b'', now())', '42501');

    -- The RPC functions are service_role only.
    perform tests.expect_fail('client cannot call rate_limit_consume',
        'select * from rate_limit_consume(''u:test'', 60, 5)', '42501');
    perform tests.expect_fail('client cannot call provider_cache_sweep',
        'select provider_cache_sweep()', '42501');

    perform tests.as_owner();
end;
$$;

-- ===========================================================================
-- 2. rate_limit_consume: fixed-window semantics (owner = service role path)
-- ===========================================================================
do $$
declare
    r record;
    allowed_count integer := 0;
    i integer;
begin
    -- Fresh bucket, window 3600s, max 3 calls.
    for i in 1..4 loop
        select * into r from rate_limit_consume('u:bucket-a', 3600, 3);
        if i <= 3 then
            perform tests.check(r.allowed, format('call %s of 3 within budget is allowed', i));
            perform tests.check(r.remaining = 3 - i, format('remaining decreases on call %s', i));
        else
            perform tests.check(not r.allowed, 'call 4 over budget is denied');
            perform tests.check(r.remaining = 0, 'denied call reports zero remaining');
            perform tests.check(r.retry_after_seconds between 1 and 3600,
                'denied call reports a sane retry window');
        end if;
    end loop;

    -- A different bucket keeps its own budget.
    select * into r from rate_limit_consume('u:bucket-b', 3600, 3);
    perform tests.check(r.allowed, 'separate bucket has independent budget');

    -- Buckets are counted, not oversubscribed: bucket-a holds exactly 4 rows of calls.
    select coalesce(sum(calls), 0) into allowed_count
        from public.rate_limit_buckets where bucket = 'u:bucket-a';
    perform tests.check(allowed_count = 4, 'bucket accumulates exactly the consumed calls');

    -- Argument validation.
    perform tests.expect_fail('zero max_calls rejected',
        'select * from rate_limit_consume(''u:x'', 60, 0)', 'P0001');
    perform tests.expect_fail('zero window rejected',
        'select * from rate_limit_consume(''u:x'', 0, 5)', 'P0001');
end;
$$;

-- ===========================================================================
-- 3. provider_cache + sweep
-- ===========================================================================
do $$
declare
    deleted integer;
    n integer;
begin
    insert into public.provider_cache (request_key, value, expires_at)
    values
        ('fresh-1', '{"response": []}', now() + interval '1 hour'),
        ('stale-old', '{"response": []}', now() - interval '2 hours');

    select count(*) into n from public.provider_cache;
    perform tests.check(n = 2, 'owner can store cache rows');

    select provider_cache_sweep() into deleted;
    perform tests.check(deleted = 1, 'sweep removes only the long-expired row');

    select count(*) into n from public.provider_cache where request_key = 'fresh-1';
    perform tests.check(n = 1, 'sweep keeps fresh rows');

    -- Upsert on conflict (the exact statement the Edge Function uses).
    insert into public.provider_cache (request_key, value, expires_at, updated_at)
    values ('fresh-1', '{"response": [1]}', now() + interval '2 hours', now())
    on conflict (request_key)
    do update set value = excluded.value,
                  expires_at = excluded.expires_at,
                  updated_at = excluded.updated_at;
    select count(*) into n from public.provider_cache;
    perform tests.check(n = 1, 'upsert refreshes in place without duplicating');

    delete from public.provider_cache;
end;
$$;

select 'PROVIDER INFRA TESTS PASSED' as result;
