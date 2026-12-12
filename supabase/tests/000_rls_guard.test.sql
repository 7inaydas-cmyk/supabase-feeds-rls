-- Fails the build if any table in public has row level security switched off.
begin;
select plan(2);

select is_empty(
  $$
  select c.relname
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public'
    and c.relkind in ('r', 'p')
    and not c.relrowsecurity
  $$,
  'every table in public has RLS enabled'
);

-- Sanity check so the guard cannot pass just because public is empty.
select cmp_ok(
  (select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind in ('r', 'p')),
  '>=', 7,
  'guard sees the expected tables'
);

select * from finish();
rollback;
