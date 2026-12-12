-- Feed import behaviour. Runs entirely as the test superuser inside one transaction.
begin;
select plan(32);

insert into public.partners (id, slug, name, field_map) values
  ('11111111-0000-0000-0000-000000000009', 'imp-partner', 'Import partner',
   '{"partner_product_id":"sku","title":"name","price":"price","currency":"cur","gtin":"ean","url":"link"}');
insert into public.partner_feeds (id, partner_id, expected_cadence) values
  ('22222222-0000-0000-0000-000000000009', '11111111-0000-0000-0000-000000000009', interval '1 day');

-- Helpers -----------------------------------------------------------------
-- Build n feed rows A1..An (or a given list) with a fixed price.
create function pg_temp.mk(ids text[]) returns jsonb language sql as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'sku', id, 'name', 'Item ' || id, 'price', '10.00', 'cur', 'USD', 'ean', null, 'link', 'https://x.test/' || id)), '[]'::jsonb)
  from unnest(ids) as id
$$;
create function pg_temp.ids(variadic names text[]) returns text[] language sql as $$ select names $$;
create function pg_temp.all_ids(skip text[] default '{}') returns text[] language sql as $$
  select array_agg('A' || i order by i) from generate_series(1, 10) i where 'A' || i <> all (skip)
$$;
create function pg_temp.run_feed(rows jsonb) returns uuid language plpgsql as $$
declare v_run uuid;
begin
  v_run := private.start_feed_run('22222222-0000-0000-0000-000000000009');
  insert into public.feed_rows_staging (run_id, row_no, payload)
    select v_run, ord, e from jsonb_array_elements(rows) with ordinality as t(e, ord);
  perform private.process_feed_run(v_run);
  return v_run;
end $$;

create temp table runs (name text primary key, id uuid);

-- Run 1: ten clean rows ------------------------------------------------------
insert into runs select 'r1', pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids()));
select is((select status from public.feed_runs where id = (select id from runs where name = 'r1')), 'succeeded', 'first run succeeds');
select is((select rows_inserted from public.feed_runs where id = (select id from runs where name = 'r1')), 10, 'first run inserts ten rows');
select isnt((select last_success_at from public.partner_feeds where id = '22222222-0000-0000-0000-000000000009'), null, 'last_success_at is set');

create temp table snap as
  select partner_product_id, updated_at, content_hash from public.products where partner_id = '11111111-0000-0000-0000-000000000009';

-- Run 2: replay of the same file as a new run is a no-op -------------------------
insert into runs select 'r2', pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids()));
select is((select rows_inserted + rows_updated from public.feed_runs where id = (select id from runs where name = 'r2')), 0, 'replay inserts and updates nothing');
select is((select rows_unchanged from public.feed_runs where id = (select id from runs where name = 'r2')), 10, 'replay reports ten unchanged rows');
select is((select count(*)::int from public.products where partner_id = '11111111-0000-0000-0000-000000000009'), 10, 'replay leaves the same product count');
select is_empty(
  $$select 1 from public.products p join snap s using (partner_product_id)
    where p.partner_id = '11111111-0000-0000-0000-000000000009'
      and (p.updated_at <> s.updated_at or p.content_hash <> s.content_hash)$$,
  'replay leaves updated_at and content_hash untouched');

-- Re-processing the very same run id does nothing ---------------------------------
select lives_ok(format('select private.process_feed_run(%L)', (select id from runs where name = 'r1')), 'reprocessing a finished run does not error');
select is((select rows_inserted from public.feed_runs where id = (select id from runs where name = 'r1')), 10, 'reprocessing a finished run leaves its counters alone');

-- Run 3: in-file duplicate, last one wins --------------------------------------------
insert into runs select 'r3',
  pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids()) || jsonb_build_array(
    jsonb_build_object('sku', 'A1', 'name', 'Item A1', 'price', '6.00', 'cur', 'USD', 'ean', null, 'link', 'https://x.test/A1')));
select is((select rows_duplicate from public.feed_runs where id = (select id from runs where name = 'r3')), 1, 'duplicate count is recorded on the run');
select is((select rows_valid from public.feed_runs where id = (select id from runs where name = 'r3')), 10, 'duplicates collapse to ten valid rows');
select is((select price from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'A1'), 6.00::numeric, 'the last duplicate wins');
select is((select rows_updated from public.feed_runs where id = (select id from runs where name = 'r3')), 1, 'only the changed product is updated');

-- Run 4: malformed rows are quarantined and do not block valid rows -------------------------
insert into runs select 'r4',
  pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids() || array['NEW1']) || jsonb_build_array(
    jsonb_build_object('sku', 'BAD1', 'name', 'Negative', 'price', '-5', 'cur', 'USD'),
    jsonb_build_object('sku', 'BAD2', 'name', 'Bad currency', 'price', '5', 'cur', 'US'),
    jsonb_build_object('name', 'No id', 'price', '5', 'cur', 'USD')));
select is((select status from public.feed_runs where id = (select id from runs where name = 'r4')), 'succeeded', 'bad rows do not fail the run');
select is((select count(*)::int from public.feed_quarantine where run_id = (select id from runs where name = 'r4')), 3, 'three rows are quarantined');
select is((select reason from public.feed_quarantine where run_id = (select id from runs where name = 'r4') and partner_product_id = 'BAD1'),
  'price is not a non-negative number', 'the quarantine reason says why');
select is((select count(*)::int from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'NEW1'), 1, 'valid rows next to bad rows are imported');
select is((select count(*)::int from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id like 'BAD%'), 0, 'bad rows are not published');

-- Run 5: a 40 percent smaller feed is held ------------------------------------------------------
select lives_ok('create temp table before_hold as select last_success_at from public.partner_feeds where id = ''22222222-0000-0000-0000-000000000009''', 'snapshot last_success_at');
insert into runs select 'r5', pg_temp.run_feed(pg_temp.mk(pg_temp.ids('A1', 'A2', 'A3', 'A4', 'A5', 'A6')));
select is((select status from public.feed_runs where id = (select id from runs where name = 'r5')), 'held', 'a 40 percent smaller feed is held');
select is((select count(*)::int from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and status = 'active' and missing_runs = 0), 11, 'a held run publishes and withdraws nothing');
select is((select last_success_at from public.partner_feeds where id = '22222222-0000-0000-0000-000000000009'), (select last_success_at from before_hold), 'a held run does not advance last_success_at');

-- Runs 6 to 8: A10 goes missing three times in a row, A9 is only malformed ---------------------------
insert into runs select 'r6', pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids(array['A9', 'A10']) || array['NEW1']) || jsonb_build_array(jsonb_build_object('sku', 'A9', 'name', 'Item A9', 'price', '-1', 'cur', 'USD')));
select is((select missing_runs from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'A10'), 1, 'one miss counts once');
select is((select missing_runs from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'A9'), 0, 'a quarantined row is not counted as missing');
insert into runs select 'r7', pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids(array['A10']) || array['NEW1']));
select is((select status from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'A10'), 'active', 'still active after two misses');
insert into runs select 'r8', pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids(array['A10']) || array['NEW1']));
select is((select status from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'A10'), 'withdrawn', 'withdrawn after three misses');
insert into runs select 'r9', pg_temp.run_feed(pg_temp.mk(pg_temp.all_ids() || array['NEW1']));
select is((select status || ':' || missing_runs from public.products where partner_id = '11111111-0000-0000-0000-000000000009' and partner_product_id = 'A10'), 'active:0', 'a reappearing product is active again with the counter reset');

-- Stale feeds ----------------------------------------------------------------------------------------
insert into public.partner_feeds (id, partner_id, name, expected_cadence, last_success_at) values
  ('22222222-0000-0000-0000-00000000000a', '11111111-0000-0000-0000-000000000009', 'fresh', interval '1 day', clock_timestamp());
select is((select count(*)::int from private.stale_feeds() where feed_id = '22222222-0000-0000-0000-000000000009'), 0, 'a feed that just succeeded is not stale');
update public.partner_feeds set last_success_at = clock_timestamp() - interval '3 days' where id = '22222222-0000-0000-0000-000000000009';
select is((select count(*)::int from private.stale_feeds() where feed_id = '22222222-0000-0000-0000-000000000009'), 1, 'a feed past its cadence is listed');
select is((select count(*)::int from private.stale_feeds() where feed_id = '22222222-0000-0000-0000-00000000000a'), 0, 'a fresh feed is not listed');

-- Access to the import path ----------------------------------------------------------------------------
select is(has_function_privilege('anon', 'public.process_feed_run(uuid, boolean)', 'execute')
  or has_function_privilege('authenticated', 'public.process_feed_run(uuid, boolean)', 'execute'), false,
  'clients cannot call the import wrapper');
select ok(has_function_privilege('service_role', 'public.process_feed_run(uuid, boolean)', 'execute'), 'service_role can call the import wrapper');

select * from finish();
rollback;
