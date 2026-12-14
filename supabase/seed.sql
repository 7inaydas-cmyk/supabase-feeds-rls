-- Demo partners and feeds. field_map says which key in the partner's file holds each canonical field.
-- Each feed belongs to one market and declares how it writes prices.
insert into public.partners (slug, name, field_map) values
  ('acme', 'Acme Outdoor (JSON feeds)',
   '{"partner_product_id":"sku","title":"name","price":"price","currency":"currency","gtin":"ean","url":"link"}'),
  ('bolt', 'Bolt Electronics (CSV feed)',
   '{"partner_product_id":"id","title":"title","price":"price","currency":"currency","gtin":"gtin","url":"url"}')
on conflict (slug) do nothing;

insert into public.partner_feeds (partner_id, name, market, price_decimal, expected_cadence)
select p.id, f.name, f.market, f.price_decimal, interval '1 day'
from (values
  ('acme', 'fr', 'FR', '.'),
  ('acme', 'ch', 'CH', '.'),
  ('bolt', 'fr', 'FR', ',')
) as f (slug, name, market, price_decimal)
join public.partners p on p.slug = f.slug
on conflict (partner_id, name) do nothing;
