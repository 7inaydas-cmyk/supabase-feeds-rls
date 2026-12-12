-- Row level security and grants.
-- Two layers: grants decide which operations a role may even try, policies decide which rows it sees.

alter table public.partners enable row level security;
alter table public.partner_feeds enable row level security;
alter table public.feed_runs enable row level security;
alter table public.feed_rows_staging enable row level security;
alter table public.feed_quarantine enable row level security;
alter table public.products enable row level security;
alter table public.saved_products enable row level security;

-- Start from nothing for client roles, then grant back only what the app needs.
revoke all on public.partners, public.partner_feeds, public.feed_runs,
  public.feed_rows_staging, public.feed_quarantine, public.products, public.saved_products
  from anon, authenticated;

-- Partner/feed/staging/quarantine tables: no grants and no policies for clients.
-- Only roles that bypass RLS (service_role, postgres) can touch them.

-- Products: read only, and only active ones.
grant select on public.products to anon, authenticated;

create policy products_select_active_anon on public.products
  for select to anon
  using (status = 'active');

create policy products_select_active_authenticated on public.products
  for select to authenticated
  using (status = 'active');

-- Saved products: a signed-in user manages only their own rows. anon gets nothing.
grant select, insert, delete on public.saved_products to authenticated;

create policy saved_products_select_own on public.saved_products
  for select to authenticated
  using (user_id = (select auth.uid()));

create policy saved_products_insert_own on public.saved_products
  for insert to authenticated
  with check (user_id = (select auth.uid()));

create policy saved_products_delete_own on public.saved_products
  for delete to authenticated
  using (user_id = (select auth.uid()));

-- The private schema holds the import logic and is not exposed through the API.
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;
alter default privileges in schema private revoke execute on functions from public, anon, authenticated;
