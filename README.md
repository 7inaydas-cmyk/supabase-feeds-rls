# supabase-feeds-rls

A small Supabase backend for a shopping app. The app shows products from partner feeds in several countries and lets signed-in users save them. The project covers two things: row level security (RLS) tested as the roles a client really uses, and a feed import that is safe to replay and safe when a feed is late, shrinks or arrives in the wrong format. It was built in December 2026 by AI coding agents at the direction of the repo owner. Local only.

## Run it

You need Docker and Node 22.

```sh
npm install
npx supabase start          # first run pulls several images
npx supabase db reset       # applies migrations and supabase/seed.sql
npx supabase test db        # pgTAP tests: guards, RLS, import behaviour, markets
```

Import the sample feeds. The script reads the API URL and the secret key from the environment, so nothing secret is stored in the repo:

```sh
set -a; eval "$(npx supabase status -o env)"; set +a
npx tsx scripts/import-feed.ts fixtures/acme-fr-day1.json --partner acme --feed fr
npx tsx scripts/import-feed.ts fixtures/acme-fr-day1.json --partner acme --feed fr   # replay: nothing changes
npx tsx scripts/import-feed.ts fixtures/acme-ch-day1.json --partner acme --feed ch   # same products, Swiss prices
npx tsx scripts/import-feed.ts fixtures/acme-fr-day2.json --partner acme --feed fr   # one price change, one new, one missing
npx tsx scripts/import-feed.ts fixtures/bolt-fr-day1.csv --partner bolt --feed fr    # semicolons and decimal commas
npx tsx scripts/import-feed.ts --stale                                               # feeds past their expected cadence
npx supabase stop
```

Note that the local stack binds to all interfaces and uses well-known default keys. Do not expose it.

## Layout

- `supabase/migrations/` schema, RLS and grants, import functions.
- `supabase/seed.sql` two demo partners and three feeds (France and Switzerland).
- `supabase/tests/` pgTAP tests.
- `scripts/import-feed.ts` loads a file into staging and calls the import function.
- `fixtures/` sample feeds, including deliberately bad rows and a duplicate.

## Design decisions

### Access

- RLS is on for every table in `public`. A guard test fails if any table has it off.
- Grants and policies work together. New tables in `public` start with no client privileges (the schema migration changes the default), and each role gets back only what the app needs. A forgotten policy or a forgotten grant fails closed.
- A second guard test holds the complete list of table privileges for `anon` and `authenticated`. Any new grant has to be added to that list by hand.
- A third guard test fails if any function in `public` can be called by a client role. New functions are callable by everyone by default, so each one is revoked explicitly.
- `products` is readable by `anon` and `authenticated` only when `status = 'active'`. Clients have no write access at all.
- `saved_products` has separate select, insert and delete policies for `authenticated`, each using `(select auth.uid())`. Insert has a `WITH CHECK`. `anon` has no access. There is no update policy because nothing needs one.
- Partner, feed, run, staging and quarantine tables have no client grants and no policies. Only the secret key (the service role) reaches them.
- Import logic is in the `private` schema, which the API does not expose. Small wrappers in `public` let the server call it over RPC. The functions are SECURITY INVOKER with `set search_path = ''`.

### Import

- A feed belongs to one market (a country code) and declares how it writes prices, `12.99` or `12,99`. A row in the other format is quarantined. The format is never guessed per row.
- A row in `products` is one partner product in one market. The same item sold in France and in Switzerland is two rows, each with its own price, currency and availability.
- Each partner has a `field_map` (canonical field name to the key used in its file). Validation checks required fields, the price, a three-letter uppercase currency and an optional GTIN of 8 to 14 digits. Failing rows go to `feed_quarantine` with a reason, and the rest carry on.
- Duplicates of one `partner_product_id` in a file: the last valid row wins, and the count is stored on the run.
- Upsert uses `ON CONFLICT (feed_id, partner_product_id) DO UPDATE ... WHERE content_hash IS DISTINCT FROM excluded.content_hash`. A replay writes no rows and leaves `updated_at` alone.
- A run is held, and publishes nothing, in three cases: it has no valid rows, more than half its rows were quarantined, or its valid row count is more than 30% below the last successful run of the same feed. A held run does not count as a success, so the feed turns up in the stale list until someone looks. `--force` pushes a held run through after a person has looked.
- Removals: in a full feed, an active listing absent from a successful run of its own feed gets `missing_runs + 1`, and is withdrawn at 3. Runs of other feeds do not count. Seeing it again resets the counter and reactivates it. A product whose row was quarantined counts as present.
- `private.stale_feeds()` lists feeds whose last success (or creation time, if never) plus the expected cadence is in the past.

## What the first version got wrong

The first version passed all 62 of its tests and still had the faults below. They showed up when one partner was given a feed per country. Each has tests in `supabase/tests/030_markets.test.sql`, and each of those tests fails again if the fault is put back.

- Misses were counted per partner. With feeds for France, Belgium and Switzerland, one late French feed withdrew every French product, because the Belgian and Swiss runs each counted as a miss.
- There was one row per partner product. A product sold in two countries had its euro price overwritten by the Swiss one, and every run undid the other.
- A first file in which every price used a decimal comma was rejected row by row, and the run was still marked as succeeded with no products. The feed then looked healthy.
- `--force` did not get a held run past the size check.

## What this does not cover

- Local only. Nothing is deployed and no hosted Supabase project is used.
- No Edge Functions, Storage, Realtime or sign-in flow. Tests make users by inserting into `auth.users`.
- No production data and no load testing. The import runs in one transaction per feed, which is fine for the sample sizes and untested at millions of rows.
- When a feed stays silent, its listings stay as they were. Hiding old prices after a set age is not built.
- pg_cron is available in the local image but is not scheduled here. The stale-feed check is a function you call (`--stale` in the script). Alerting is not built.
- The thresholds (half the rows, 30% and three misses) are constants in the import function, not settings per feed.
- Prices with thousands separators, such as `1.299,00`, are quarantined and not parsed.
- Partial (delta) feeds are modelled with an `is_full` flag but not tested.
- No matching of one product across partners by GTIN, no currency conversion and no image data.
- Held runs need a manual decision. There is no notification or UI.
- The CI workflow in `.github/workflows/test.yml` has not been run.
