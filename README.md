# supabase-feeds-rls

A small learning project. It shows how Supabase row level security (RLS) behaves, and how a partner product feed can be imported into Postgres in a way that is safe to replay. It was built in December 2026 with AI coding agents, at the direction of the repo owner, who is learning Supabase. Local only.

The imagined app shows products imported from partner feeds and lets signed-in users save products.

## Run it

You need Docker and Node 22.

```sh
npm install
npx supabase start          # first run pulls several images
npx supabase db reset       # applies migrations and supabase/seed.sql
npx supabase test db        # pgTAP tests: RLS, RLS guard, import behaviour
```

Import the sample feeds. The script reads the API URL and service role key from the environment, so nothing secret is stored in the repo:

```sh
set -a; eval "$(npx supabase status -o env)"; set +a
npx tsx scripts/import-feed.ts fixtures/acme-day1.json --partner acme
npx tsx scripts/import-feed.ts fixtures/acme-day1.json --partner acme   # replay: nothing changes
npx tsx scripts/import-feed.ts fixtures/acme-day2.json --partner acme   # one price change, one new, one missing
npx tsx scripts/import-feed.ts fixtures/bolt-day1.csv --partner bolt
npx tsx scripts/import-feed.ts --stale                                  # feeds past their expected cadence
npx supabase stop
```

Note that the local stack binds to all interfaces and uses well-known default keys. Do not expose it.

## Layout

- `supabase/migrations/` schema, RLS and grants, import functions.
- `supabase/seed.sql` two demo partners (one JSON feed, one CSV feed).
- `supabase/tests/` pgTAP tests.
- `scripts/import-feed.ts` loads a file into staging and calls the import function.
- `fixtures/` sample feeds, including deliberately bad rows and a duplicate.

## Design decisions

- RLS is on for every table in `public`. A test reads `pg_class.relrowsecurity` and fails if any table has it off.
- Grants and policies work together. Client roles start with no privileges and get back only what is needed, so a forgotten policy fails closed.
- `products` is readable by `anon` and `authenticated` only when `status = 'active'`. Clients have no write access at all.
- `saved_products` has separate select, insert and delete policies for `authenticated`, each using `(select auth.uid())`. Insert has a `WITH CHECK`. `anon` has no access. There is no update policy because nothing needs one.
- Partner, feed, run, staging and quarantine tables have no client grants and no policies. Only the service role reaches them.
- Import logic is in the `private` schema, which the API does not expose. Small wrappers in `public` let the service role call it over RPC. Execute is revoked from `anon` and `authenticated`. The functions are SECURITY INVOKER with `set search_path = ''`, so they need no elevated rights beyond the service role itself.
- Each partner has a `field_map` (canonical field name to the key used in its file). Validation checks required fields, price as a non-negative number, a three-letter uppercase currency and an optional GTIN of 8 to 14 digits. Failing rows go to `feed_quarantine` with a reason.
- Duplicates of one `partner_product_id` in a file: the last valid row wins, and the count is stored on the run.
- Upsert uses `ON CONFLICT (partner_id, partner_product_id) DO UPDATE ... WHERE content_hash IS DISTINCT FROM excluded.content_hash`. A replay writes no rows and leaves `updated_at` alone. Timestamps use `clock_timestamp()` so the tests can tell a write from a no-op inside one transaction.
- Drop guard: if a run's unique valid row count is more than 30% below the previous successful run, the run is `held` and nothing is published. `--force` (the `p_force` argument) pushes a held run through after a human has looked.
- Removals: in a full feed, an active product absent from a successful run gets `missing_runs + 1`, and is withdrawn at 3. Seeing it again resets the counter and reactivates it. A product whose row was quarantined counts as present.
- `private.stale_feeds()` lists feeds whose `last_success_at` (or creation time, if never) plus the expected cadence is in the past.

## What this does not cover

- Local only. Nothing is deployed and no hosted Supabase project is used.
- No Edge Functions, Storage, Realtime or sign-in flow. Tests make users by inserting into `auth.users`.
- No production data and no load testing. The import runs in one transaction per feed, which is fine for the sample sizes and untested at millions of rows.
- pg_cron is available in the local image but is not scheduled here. The stale-feed check is a function you call (`--stale` in the script). Alerting is not built.
- Partial (delta) feeds are modelled with an `is_full` flag but not tested.
- No handling for products that change partner id, GTIN matching across partners, currency conversion or image data.
- Held runs need a manual decision. There is no notification or UI.
- The CI workflow in `.github/workflows/test.yml` has not been run.
