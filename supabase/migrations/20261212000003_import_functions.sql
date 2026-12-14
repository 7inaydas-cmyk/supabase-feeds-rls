-- Feed import. The logic lives in the private schema (not exposed by the API).
-- Thin wrappers in public let the service role call it over RPC; clients cannot.
-- Functions are SECURITY INVOKER: they run as the caller, and only roles that bypass RLS can use them.

create function private.start_feed_run(p_feed_id uuid)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_run uuid;
begin
  insert into public.feed_runs (feed_id) values (p_feed_id) returning id into v_run;
  return v_run;
end $$;

create function private.process_feed_run(p_run_id uuid, p_force boolean default false)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_run public.feed_runs;
  v_feed public.partner_feeds;
  v_map jsonb;
  v_price_re text;
  v_hold text;
  v_total int;
  v_quarantined int;
  v_duplicates int;
  v_valid int;
  v_prev_valid int;
  v_inserted int := 0;
  v_updated int := 0;
  v_withdrawn int := 0;
begin
  select * into v_run from public.feed_runs where id = p_run_id for update;
  if not found then
    raise exception 'feed run % does not exist', p_run_id;
  end if;

  -- Serialise runs of one feed.
  select * into v_feed from public.partner_feeds where id = v_run.feed_id for update;

  -- Idempotent: a finished run is never processed twice. A held run can be forced through.
  if v_run.status = 'succeeded' or v_run.status = 'failed' or (v_run.status = 'held' and not p_force) then
    return to_jsonb(v_run);
  end if;

  select field_map into v_map from public.partners where id = v_feed.partner_id;

  -- Prices are read in the feed's declared format only. A row in the other format is rejected.
  v_price_re := case v_feed.price_decimal
    when ',' then '^[0-9]{1,10}(,[0-9]+)?$'
    else '^[0-9]{1,10}(\.[0-9]+)?$'
  end;

  -- A forced re-run starts from a clean slate for this run.
  delete from public.feed_quarantine where run_id = p_run_id;
  update public.feed_rows_staging set reject_reason = null, superseded = false where run_id = p_run_id;

  -- 1. Extract and validate against this partner's expected shape.
  update public.feed_rows_staging s
  set partner_product_id = x.pid,
      title = x.title,
      currency = x.currency,
      gtin = x.gtin,
      url = x.url,
      price = case when x.price_raw ~ v_price_re then replace(x.price_raw, ',', '.')::numeric end,
      reject_reason = case
        when x.pid is null then 'missing partner_product_id'
        when x.title is null then 'missing title'
        when x.price_raw is null then 'missing price'
        when x.price_raw !~ v_price_re then 'price is not a non-negative number'
        when x.currency is null then 'missing currency'
        when x.currency !~ '^[A-Z]{3}$' then 'currency is not a 3-letter uppercase code'
        when x.gtin is not null and x.gtin !~ '^[0-9]{8,14}$' then 'gtin must be 8 to 14 digits'
      end
  from (
    select st.id,
      nullif(btrim(st.payload ->> (v_map ->> 'partner_product_id')), '') as pid,
      nullif(btrim(st.payload ->> (v_map ->> 'title')), '') as title,
      nullif(btrim(st.payload ->> (v_map ->> 'price')), '') as price_raw,
      nullif(btrim(st.payload ->> (v_map ->> 'currency')), '') as currency,
      nullif(btrim(st.payload ->> (v_map ->> 'gtin')), '') as gtin,
      nullif(btrim(st.payload ->> (v_map ->> 'url')), '') as url
    from public.feed_rows_staging st
    where st.run_id = p_run_id
  ) x
  where s.id = x.id;

  insert into public.feed_quarantine (run_id, row_no, partner_product_id, payload, reason)
  select run_id, row_no, partner_product_id, payload, reject_reason
  from public.feed_rows_staging
  where run_id = p_run_id and reject_reason is not null;

  -- 2. Duplicates inside the file: the last valid row for an id wins.
  update public.feed_rows_staging s
  set superseded = true
  where s.run_id = p_run_id
    and s.reject_reason is null
    and exists (
      select 1 from public.feed_rows_staging t
      where t.run_id = s.run_id
        and t.reject_reason is null
        and t.partner_product_id = s.partner_product_id
        and t.row_no > s.row_no
    );

  select count(*),
         count(*) filter (where reject_reason is not null),
         count(*) filter (where superseded)
    into v_total, v_quarantined, v_duplicates
  from public.feed_rows_staging where run_id = p_run_id;
  v_valid := v_total - v_quarantined - v_duplicates;

  -- 3. Hold checks. A held run publishes nothing, withdraws nothing and does not count as a success,
  --    so the feed shows up as stale until a person looks. p_force is that person saying "go ahead".
  select rows_valid into v_prev_valid
  from public.feed_runs
  where feed_id = v_run.feed_id and status = 'succeeded' and id <> p_run_id
  order by finished_at desc
  limit 1;

  v_hold := case
    when p_force then null
    when v_valid = 0 then
      format('no valid rows (%s read, %s quarantined)', v_total, v_quarantined)
    when v_quarantined * 2 > v_total then
      format('more than half the rows were quarantined (%s of %s)', v_quarantined, v_total)
    when v_prev_valid is not null and v_valid < v_prev_valid * 0.7 then
      format('valid rows %s fell more than 30%% below previous run (%s)', v_valid, v_prev_valid)
  end;

  if v_hold is not null then
    update public.feed_runs
    set status = 'held', finished_at = clock_timestamp(),
        rows_total = v_total, rows_quarantined = v_quarantined,
        rows_duplicate = v_duplicates, rows_valid = v_valid,
        note = v_hold
    where id = p_run_id
    returning * into v_run;
    return to_jsonb(v_run);
  end if;

  -- 4. Upsert. Unchanged rows are skipped by the WHERE clause, so a replay writes nothing.
  with up as (
    insert into public.products as p
      (feed_id, market, partner_product_id, gtin, title, price, currency, url, content_hash)
    select v_feed.id, v_feed.market, s.partner_product_id, s.gtin, s.title, s.price, s.currency, s.url,
           md5(concat_ws('|', s.title, s.price::text, s.currency, coalesce(s.gtin, ''), coalesce(s.url, '')))
    from public.feed_rows_staging s
    where s.run_id = p_run_id and s.reject_reason is null and not s.superseded
    on conflict (feed_id, partner_product_id) do update
      set gtin = excluded.gtin,
          title = excluded.title,
          price = excluded.price,
          currency = excluded.currency,
          url = excluded.url,
          content_hash = excluded.content_hash,
          updated_at = clock_timestamp()
      where p.content_hash is distinct from excluded.content_hash
    returning (xmax = 0) as was_inserted
  )
  select count(*) filter (where was_inserted), count(*) filter (where not was_inserted)
    into v_inserted, v_updated
  from up;

  -- 5. Listings of this feed seen in this run: reset the miss counter, bring withdrawn ones back.
  update public.products p
  set missing_runs = 0,
      status = 'active',
      withdrawn_at = null,
      updated_at = case when p.status = 'withdrawn' then clock_timestamp() else p.updated_at end
  where p.feed_id = v_feed.id
    and (p.missing_runs <> 0 or p.status <> 'active')
    and exists (
      select 1 from public.feed_rows_staging s
      where s.run_id = p_run_id and s.reject_reason is null and not s.superseded
        and s.partner_product_id = p.partner_product_id
    );

  -- 6. Removals, full feeds only, and only among this feed's own listings: another country's run
  --    says nothing about this one. A product whose row was quarantined is present, not missing.
  if v_feed.is_full then
    with gone as (
      update public.products p
      set missing_runs = p.missing_runs + 1,
          status = case when p.missing_runs + 1 >= 3 then 'withdrawn' else p.status end,
          withdrawn_at = case when p.missing_runs + 1 >= 3 then clock_timestamp() else p.withdrawn_at end,
          updated_at = case when p.missing_runs + 1 >= 3 then clock_timestamp() else p.updated_at end
      where p.feed_id = v_feed.id
        and p.status = 'active'
        and not exists (
          select 1 from public.feed_rows_staging s
          where s.run_id = p_run_id and s.partner_product_id = p.partner_product_id
        )
      returning p.status
    )
    select count(*) filter (where status = 'withdrawn') into v_withdrawn from gone;
  end if;

  update public.partner_feeds set last_success_at = clock_timestamp() where id = v_feed.id;

  update public.feed_runs
  set status = 'succeeded', finished_at = clock_timestamp(),
      rows_total = v_total, rows_quarantined = v_quarantined,
      rows_duplicate = v_duplicates, rows_valid = v_valid,
      rows_inserted = v_inserted, rows_updated = v_updated,
      rows_unchanged = v_valid - v_inserted - v_updated,
      products_withdrawn = v_withdrawn,
      note = case when p_force then 'forced past the hold checks' end
  where id = p_run_id
  returning * into v_run;

  return to_jsonb(v_run);
end $$;

-- Feeds whose last success is older than their expected cadence.
create function private.stale_feeds()
returns table (
  feed_id uuid,
  partner_slug text,
  feed_name text,
  market text,
  last_success_at timestamptz,
  expected_cadence interval,
  overdue_by interval
)
language sql
stable
set search_path = ''
as $$
  select f.id, p.slug, f.name, f.market, f.last_success_at, f.expected_cadence,
         now() - (coalesce(f.last_success_at, f.created_at) + f.expected_cadence)
  from public.partner_feeds f
  join public.partners p on p.id = f.partner_id
  where coalesce(f.last_success_at, f.created_at) + f.expected_cadence < now()
  order by 7 desc
$$;

-- Wrappers so the service role can call these over RPC (only public is exposed).
create function public.start_feed_run(p_partner_slug text, p_feed_name text default 'main')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_feed uuid;
begin
  select f.id into v_feed
  from public.partner_feeds f join public.partners p on p.id = f.partner_id
  where p.slug = p_partner_slug and f.name = p_feed_name;
  if v_feed is null then
    raise exception 'no feed % / % configured', p_partner_slug, p_feed_name;
  end if;
  return private.start_feed_run(v_feed);
end $$;

create function public.process_feed_run(p_run_id uuid, p_force boolean default false)
returns jsonb
language sql
set search_path = ''
as $$ select private.process_feed_run(p_run_id, p_force) $$;

create function public.stale_feeds()
returns setof jsonb
language sql
stable
set search_path = ''
as $$ select to_jsonb(s) from private.stale_feeds() s $$;

-- Execute rights: service_role only.
revoke execute on all functions in schema private from public, anon, authenticated;
grant execute on all functions in schema private to service_role;
revoke execute on function public.start_feed_run(text, text), public.process_feed_run(uuid, boolean), public.stale_feeds()
  from public, anon, authenticated;
grant execute on function public.start_feed_run(text, text), public.process_feed_run(uuid, boolean), public.stale_feeds()
  to service_role;
