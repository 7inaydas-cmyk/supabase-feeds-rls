-- Tables for the partner-feed demo. RLS and grants come in the next migration.

create schema if not exists private;

-- New tables in public start with no client access. Without this, the local stack gives anon and
-- authenticated full rights on every new table, and only RLS stands between a client and the rows.
alter default privileges in schema public revoke all on tables from anon, authenticated;

create table public.partners (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique,
  name text not null,
  -- maps our canonical field names to the key names used in this partner's feed
  field_map jsonb not null,
  created_at timestamptz not null default now()
);

create table public.partner_feeds (
  id uuid primary key default gen_random_uuid(),
  partner_id uuid not null references public.partners (id) on delete cascade,
  name text not null default 'main',
  -- the country this feed sells in (ISO 3166 two-letter code). One feed, one market.
  market text not null check (market ~ '^[A-Z]{2}$'),
  -- how this feed writes prices: 12.99 or 12,99. Never guessed per row.
  price_decimal text not null default '.' check (price_decimal in ('.', ',')),
  expected_cadence interval not null default interval '1 day',
  -- a full feed lists every product; only full feeds can trigger removals
  is_full boolean not null default true,
  last_success_at timestamptz,
  created_at timestamptz not null default now(),
  unique (partner_id, name),
  -- lets products carry the market of their feed, checked by a foreign key
  unique (id, market)
);

create table public.feed_runs (
  id uuid primary key default gen_random_uuid(),
  feed_id uuid not null references public.partner_feeds (id) on delete cascade,
  status text not null default 'pending'
    check (status in ('pending', 'succeeded', 'held', 'failed')),
  started_at timestamptz not null default clock_timestamp(),
  finished_at timestamptz,
  rows_total int,
  rows_quarantined int,
  rows_duplicate int,
  rows_valid int,
  rows_inserted int,
  rows_updated int,
  rows_unchanged int,
  products_withdrawn int,
  note text
);
create index feed_runs_feed_id_idx on public.feed_runs (feed_id, finished_at desc);

create table public.feed_rows_staging (
  id bigint generated always as identity primary key,
  run_id uuid not null references public.feed_runs (id) on delete cascade,
  row_no int not null,
  payload jsonb not null,
  -- filled in by the import function
  partner_product_id text,
  title text,
  price numeric(12, 2),
  currency text,
  gtin text,
  url text,
  reject_reason text,
  superseded boolean not null default false,
  unique (run_id, row_no)
);

create table public.feed_quarantine (
  id bigint generated always as identity primary key,
  run_id uuid not null references public.feed_runs (id) on delete cascade,
  row_no int not null,
  partner_product_id text,
  payload jsonb not null,
  reason text not null
);
create index feed_quarantine_run_id_idx on public.feed_quarantine (run_id);

-- One row is one partner product in one market: a listing. The same item sold in France and in
-- Switzerland is two rows, each with its own price, currency and availability.
create table public.products (
  id uuid primary key default gen_random_uuid(),
  feed_id uuid not null,
  market text not null,
  partner_product_id text not null,
  gtin text,
  title text not null,
  price numeric(12, 2) not null check (price >= 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  url text,
  content_hash text not null,
  status text not null default 'active' check (status in ('active', 'withdrawn')),
  -- consecutive successful runs of this listing's own feed that did not contain it
  missing_runs int not null default 0,
  withdrawn_at timestamptz,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique (feed_id, partner_product_id),
  foreign key (feed_id, market) references public.partner_feeds (id, market) on update cascade on delete cascade
);
create index products_market_status_idx on public.products (market, status);
create index products_gtin_idx on public.products (gtin) where gtin is not null;

create table public.saved_products (
  user_id uuid not null references auth.users (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);
create index saved_products_product_id_idx on public.saved_products (product_id);
