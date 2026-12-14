-- Row level security behaviour, tested by impersonating anon and authenticated.
begin;
select plan(28);
-- Counts are scoped to this file's own partner so the tests also pass on a database that already holds imported demo data.

-- Fixtures, created as the test superuser.
insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-00000000000a', 'a@example.test'),
  ('bbbbbbbb-0000-0000-0000-00000000000b', 'b@example.test');

insert into public.partners (id, slug, name, field_map) values
  ('11111111-0000-0000-0000-000000000001', 'rls-partner', 'RLS partner', '{}'::jsonb);
insert into public.partner_feeds (id, partner_id, market) values
  ('22222222-0000-0000-0000-000000000001', '11111111-0000-0000-0000-000000000001', 'FR');
insert into public.feed_runs (id, feed_id) values
  ('33333333-0000-0000-0000-000000000001', '22222222-0000-0000-0000-000000000001');
insert into public.feed_rows_staging (run_id, row_no, payload) values
  ('33333333-0000-0000-0000-000000000001', 1, '{"secret":"staged"}');
insert into public.feed_quarantine (run_id, row_no, payload, reason) values
  ('33333333-0000-0000-0000-000000000001', 1, '{"secret":"bad row"}', 'test');

insert into public.products (id, feed_id, market, partner_product_id, title, price, currency, content_hash, status) values
  ('44444444-0000-0000-0000-000000000001', '22222222-0000-0000-0000-000000000001', 'FR', 'p1', 'Active one', 1, 'USD', 'h1', 'active'),
  ('44444444-0000-0000-0000-000000000002', '22222222-0000-0000-0000-000000000001', 'FR', 'p2', 'Withdrawn', 1, 'USD', 'h2', 'withdrawn'),
  ('44444444-0000-0000-0000-000000000003', '22222222-0000-0000-0000-000000000001', 'FR', 'p3', 'Active two', 1, 'USD', 'h3', 'active');

insert into public.saved_products (user_id, product_id) values
  ('aaaaaaaa-0000-0000-0000-00000000000a', '44444444-0000-0000-0000-000000000001'),
  ('bbbbbbbb-0000-0000-0000-00000000000b', '44444444-0000-0000-0000-000000000001');

-- anon ------------------------------------------------------------------
set local role anon;

select is((select count(*)::int from public.products where feed_id = '22222222-0000-0000-0000-000000000001'), 2, 'anon sees the two active products');
select is((select count(*)::int from public.products where status = 'withdrawn'), 0, 'anon sees no withdrawn products');
select throws_ok($$select * from public.saved_products$$, '42501', null, 'anon cannot read saved_products');
select throws_ok(format('select 1 from public.%I', t), '42501', null, format('anon cannot read %s', t))
  from unnest(array['partners', 'partner_feeds', 'feed_runs', 'feed_rows_staging', 'feed_quarantine']) as t;
select throws_ok($$insert into public.products (feed_id, market, partner_product_id, title, price, currency, content_hash)
  values ('22222222-0000-0000-0000-000000000001', 'FR', 'x', 'x', 1, 'USD', 'x')$$, '42501', null, 'anon cannot insert products');
select throws_ok($$update public.products set title = 'hacked'$$, '42501', null, 'anon cannot update products');
select throws_ok($$delete from public.products$$, '42501', null, 'anon cannot delete products');

reset role;

-- authenticated user A ---------------------------------------------------
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-0000-0000-0000-00000000000a","role":"authenticated"}';

select is((select count(*)::int from public.saved_products), 1, 'A sees exactly one saved row');
select is((select count(*)::int from public.saved_products where user_id = 'bbbbbbbb-0000-0000-0000-00000000000b'), 0, 'A cannot read B''s saved rows');
select throws_ok($$insert into public.saved_products (user_id, product_id)
  values ('bbbbbbbb-0000-0000-0000-00000000000b', '44444444-0000-0000-0000-000000000003')$$,
  '42501', null, 'A cannot insert a saved row for B');
select lives_ok($$insert into public.saved_products (user_id, product_id)
  values ('aaaaaaaa-0000-0000-0000-00000000000a', '44444444-0000-0000-0000-000000000003')$$,
  'A can save a product for A');
select is((select count(*)::int from public.saved_products), 2, 'A now sees two saved rows');
select lives_ok($$delete from public.saved_products where user_id = 'bbbbbbbb-0000-0000-0000-00000000000b'$$,
  'A deleting B''s row is accepted but matches nothing');
select is((select count(*)::int from public.products where feed_id = '22222222-0000-0000-0000-000000000001'), 2, 'authenticated sees only active products');
select throws_ok($$insert into public.products (feed_id, market, partner_product_id, title, price, currency, content_hash)
  values ('22222222-0000-0000-0000-000000000001', 'FR', 'x', 'x', 1, 'USD', 'x')$$, '42501', null, 'authenticated cannot insert products');
select throws_ok($$update public.products set title = 'hacked'$$, '42501', null, 'authenticated cannot update products');
select throws_ok($$delete from public.products$$, '42501', null, 'authenticated cannot delete products');
select throws_ok(format('select 1 from public.%I', t), '42501', null, format('authenticated cannot read %s', t))
  from unnest(array['partners', 'partner_feeds', 'feed_runs', 'feed_rows_staging', 'feed_quarantine']) as t;

reset role;

-- authenticated user B ---------------------------------------------------
set local role authenticated;
set local request.jwt.claims = '{"sub":"bbbbbbbb-0000-0000-0000-00000000000b","role":"authenticated"}';

select is((select count(*)::int from public.saved_products), 1, 'B sees exactly one saved row');
reset role;

select is((select count(*)::int from public.saved_products where user_id = 'bbbbbbbb-0000-0000-0000-00000000000b'), 1,
  'B''s row survived A''s delete attempt');

select * from finish();
rollback;
