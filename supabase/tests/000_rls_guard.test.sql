-- Guards. They fail the build when something new in public is open to clients by accident.
begin;
select plan(5);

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

-- The complete list of what client roles may do to tables and views in public.
-- A new grant, wanted or not, has to be added here by hand.
select is(
  (
    select string_agg(g, ', ' order by g)
    from (
      select (r || ' ' || p || ' ' || c.relname::text) collate "C" as g
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
      cross join unnest(array['anon', 'authenticated']) as r
      cross join unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) as p
      where n.nspname = 'public'
        and c.relkind in ('r', 'p', 'v', 'm')
        and has_table_privilege(r, c.oid, p)
    ) t
  ) collate "C",
  'anon SELECT products, authenticated DELETE saved_products, authenticated INSERT saved_products, '
    'authenticated SELECT products, authenticated SELECT saved_products',
  'client roles hold exactly the expected table privileges'
);

-- Functions in public are reachable over RPC. None of ours may be callable by a client role.
select is_empty(
  $$
  select p.oid::regprocedure::text
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public'
    and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
    and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))
  $$,
  'no function in public can be called by anon or authenticated'
);

-- A table created from now on gives clients nothing until someone grants it.
create table public.guard_probe (id int);
select is(
  has_table_privilege('anon', 'public.guard_probe', 'SELECT') or has_table_privilege('authenticated', 'public.guard_probe', 'SELECT'),
  false,
  'a new table in public starts with no client access'
);

select * from finish();
rollback;
