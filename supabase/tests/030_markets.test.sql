-- Several markets per partner: late feeds, the same product in two countries, number formats, holds.
-- Runs entirely as the test superuser inside one transaction.
begin;
select plan(27);

insert into public.partners (id, slug, name, field_map) values
  ('11111111-0000-0000-0000-0000000000c1', 'mk-partner', 'Market partner',
   '{"partner_product_id":"sku","title":"name","price":"price","currency":"cur","gtin":"ean","url":"link"}'),
  ('11111111-0000-0000-0000-0000000000c2', 'fmt-partner', 'Format partner',
   '{"partner_product_id":"sku","title":"name","price":"price","currency":"cur","gtin":"ean","url":"link"}');

insert into public.partner_feeds (id, partner_id, name, market) values
  ('22222222-0000-0000-0000-0000000000f1', '11111111-0000-0000-0000-0000000000c1', 'fr', 'FR'),
  ('22222222-0000-0000-0000-0000000000b1', '11111111-0000-0000-0000-0000000000c1', 'be', 'BE'),
  ('22222222-0000-0000-0000-0000000000c1', '11111111-0000-0000-0000-0000000000c1', 'ch', 'CH');
insert into public.partner_feeds (id, partner_id, name, market, price_decimal) values
  ('22222222-0000-0000-0000-0000000000d1', '11111111-0000-0000-0000-0000000000c2', 'comma', 'FR', ','),
  ('22222222-0000-0000-0000-0000000000d2', '11111111-0000-0000-0000-0000000000c2', 'dot', 'BE', '.'),
  ('22222222-0000-0000-0000-0000000000d3', '11111111-0000-0000-0000-0000000000c2', 'new', 'CH', '.');

-- Helpers -----------------------------------------------------------------
-- n rows with ids <prefix>1..<prefix>n, all at one price.
create function pg_temp.mk(prefix text, n int, price text, cur text) returns jsonb language sql as $$
  select coalesce(jsonb_agg(jsonb_build_object('sku', prefix || i, 'name', 'Item ' || prefix || i, 'price', price, 'cur', cur) order by i), '[]'::jsonb)
  from generate_series(1, n) i
$$;
create function pg_temp.one(id text, price text, cur text) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object('sku', id, 'name', 'Item ' || id, 'price', price, 'cur', cur))
$$;
create function pg_temp.run_feed(p_feed uuid, rows jsonb) returns uuid language plpgsql as $$
declare v_run uuid;
begin
  v_run := private.start_feed_run(p_feed);
  insert into public.feed_rows_staging (run_id, row_no, payload)
    select v_run, ord, e from jsonb_array_elements(rows) with ordinality as t(e, ord);
  perform private.process_feed_run(v_run);
  return v_run;
end $$;
create temp table runs (name text primary key, id uuid);
create function pg_temp.status_of(p_name text) returns text language sql as $$
  select status from public.feed_runs where id = (select id from runs where name = p_name)
$$;

-- 1. A late feed in one country ------------------------------------------------------------
do $$ begin
  for d in 1..3 loop
    perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000f1', pg_temp.mk('FR', 5, '10.00', 'EUR'));
    perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000b1', pg_temp.mk('BE', 5, '10.00', 'EUR'));
    perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000c1', pg_temp.mk('CH', 5, '12.00', 'CHF'));
  end loop;
end $$;
select is((select count(*)::int from public.products p join public.partner_feeds f on f.id = p.feed_id
  where f.partner_id = '11111111-0000-0000-0000-0000000000c1' and p.status = 'active' and p.missing_runs = 0), 15,
  'three normal days leave all 15 listings active with no misses');

-- Day 4: France is late, Belgium and Switzerland run as usual.
do $$ begin
  perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000b1', pg_temp.mk('BE', 5, '10.00', 'EUR'));
  perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000c1', pg_temp.mk('CH', 5, '12.00', 'CHF'));
end $$;
select is((select count(*)::int from public.products where feed_id = '22222222-0000-0000-0000-0000000000f1' and status = 'active'), 5,
  'a French feed that is one day late withdraws no French products');
select is((select max(missing_runs) from public.products where feed_id = '22222222-0000-0000-0000-0000000000f1'), 0,
  'runs of other feeds do not count as misses for French products');

-- Days 5 to 7: France still silent.
do $$ begin
  for d in 1..3 loop
    perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000b1', pg_temp.mk('BE', 5, '10.00', 'EUR'));
    perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000c1', pg_temp.mk('CH', 5, '12.00', 'CHF'));
  end loop;
end $$;
select is((select count(*)::int from public.products where feed_id = '22222222-0000-0000-0000-0000000000f1' and status = 'active'), 5,
  'a silent feed never withdraws its own products');
update public.partner_feeds set last_success_at = clock_timestamp() - interval '4 days' where id = '22222222-0000-0000-0000-0000000000f1';
select is((select market from private.stale_feeds() where feed_id = '22222222-0000-0000-0000-0000000000f1'), 'FR',
  'the silent feed is reported as stale, with its market');

-- 2. The same partner product in two countries ---------------------------------------------------
insert into runs select 'fr-same', pg_temp.run_feed('22222222-0000-0000-0000-0000000000f1', pg_temp.mk('FR', 5, '10.00', 'EUR') || pg_temp.one('SAME', '10.00', 'EUR'));
insert into runs select 'ch-same', pg_temp.run_feed('22222222-0000-0000-0000-0000000000c1', pg_temp.mk('CH', 5, '12.00', 'CHF') || pg_temp.one('SAME', '12.00', 'CHF'));
select is((select count(*)::int from public.products p join public.partner_feeds f on f.id = p.feed_id
  where f.partner_id = '11111111-0000-0000-0000-0000000000c1' and p.partner_product_id = 'SAME'), 2,
  'the same partner product in two markets is two listings');
select is((select price || ' ' || currency from public.products where feed_id = '22222222-0000-0000-0000-0000000000f1' and partner_product_id = 'SAME'), '10.00 EUR',
  'the French listing keeps its euro price');
select is((select price || ' ' || currency from public.products where feed_id = '22222222-0000-0000-0000-0000000000c1' and partner_product_id = 'SAME'), '12.00 CHF',
  'the Swiss listing has its franc price');
select is((select market from public.products where feed_id = '22222222-0000-0000-0000-0000000000c1' and partner_product_id = 'SAME'), 'CH',
  'a listing carries the market of its feed');
insert into runs select 'fr-replay', pg_temp.run_feed('22222222-0000-0000-0000-0000000000f1', pg_temp.mk('FR', 5, '10.00', 'EUR') || pg_temp.one('SAME', '10.00', 'EUR'));
select is((select rows_inserted + rows_updated from public.feed_runs where id = (select id from runs where name = 'fr-replay')), 0,
  'a French replay after a Swiss run changes nothing');

-- SAME leaves the French feed for three runs. The Swiss listing must not care.
do $$ begin
  for d in 1..3 loop
    perform pg_temp.run_feed('22222222-0000-0000-0000-0000000000f1', pg_temp.mk('FR', 5, '10.00', 'EUR'));
  end loop;
end $$;
select is((select status from public.products where feed_id = '22222222-0000-0000-0000-0000000000f1' and partner_product_id = 'SAME'), 'withdrawn',
  'a product missing from three French runs is withdrawn in France');
select is((select status || ':' || missing_runs from public.products where feed_id = '22222222-0000-0000-0000-0000000000c1' and partner_product_id = 'SAME'), 'active:0',
  'and stays active in Switzerland');

-- 3. Number formats ------------------------------------------------------------------------------
insert into runs select 'comma-ok', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d1', pg_temp.mk('K', 5, '12,99', 'EUR') || pg_temp.one('K6', '1.299', 'EUR'));
select is(pg_temp.status_of('comma-ok'), 'succeeded', 'a decimal-comma feed imports when the feed is set to commas');
select is((select price from public.products where feed_id = '22222222-0000-0000-0000-0000000000d1' and partner_product_id = 'K1'), 12.99::numeric,
  '12,99 is read as 12.99');
select is((select reason from public.feed_quarantine where run_id = (select id from runs where name = 'comma-ok') and partner_product_id = 'K6'),
  'price is not a non-negative number', 'a dot in a decimal-comma feed is rejected, not guessed');

-- First ever file for a decimal-point feed, but every price has a comma.
insert into runs select 'dot-allbad', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d2', pg_temp.mk('D', 5, '12,99', 'EUR'));
select is(pg_temp.status_of('dot-allbad'), 'held', 'a first file with no valid rows is held, not marked succeeded');
select is((select last_success_at from public.partner_feeds where id = '22222222-0000-0000-0000-0000000000d2'), null,
  'a held first run does not make the feed look healthy');
select is((select count(*)::int from public.feed_quarantine where run_id = (select id from runs where name = 'dot-allbad')), 5,
  'the rejected rows and their reasons are kept');

insert into runs select 'dot-mostbad', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d2', pg_temp.mk('D', 2, '12.99', 'EUR') || pg_temp.mk('X', 3, '12,99', 'EUR'));
select is(pg_temp.status_of('dot-mostbad'), 'held', 'a file with more than half its rows rejected is held');
select is((select count(*)::int from public.products where feed_id = '22222222-0000-0000-0000-0000000000d2'), 0,
  'a held run publishes nothing');

insert into runs select 'dot-ok', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d2', pg_temp.mk('D', 3, '12.99', 'EUR') || pg_temp.mk('X', 2, '12,99', 'EUR'));
select is(pg_temp.status_of('dot-ok'), 'succeeded', 'a file with a minority of bad rows still imports');
select is((select count(*)::int from public.products where feed_id = '22222222-0000-0000-0000-0000000000d2' and status = 'active'), 3,
  'its valid rows are published');

-- 4. Forcing a held run, and an empty file ----------------------------------------------------------
insert into runs select 'dot-drop', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d2', pg_temp.mk('D', 1, '12.99', 'EUR'));
select is(pg_temp.status_of('dot-drop'), 'held', 'a much smaller file is held');
select private.process_feed_run((select id from runs where name = 'dot-drop'), true);
select is(pg_temp.status_of('dot-drop'), 'succeeded', 'a held run goes through once a person forces it');

insert into runs select 'dot-empty', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d2', '[]'::jsonb);
select is(pg_temp.status_of('dot-empty'), 'held', 'an empty file is held');
select is((select max(missing_runs) from public.products where feed_id = '22222222-0000-0000-0000-0000000000d2'), 1,
  'an empty file counts no product as missing');

-- A feed with no history at all: nothing to compare against, and the file is empty.
insert into runs select 'new-empty', pg_temp.run_feed('22222222-0000-0000-0000-0000000000d3', '[]'::jsonb);
select is(pg_temp.status_of('new-empty'), 'held', 'an empty first file is held too');

select * from finish();
rollback;
