-- Demo partners and feeds. field_map says which key in the partner's file holds each canonical field.
insert into public.partners (slug, name, field_map) values
  ('acme', 'Acme Outdoor (JSON feed)',
   '{"partner_product_id":"sku","title":"name","price":"price","currency":"currency","gtin":"ean","url":"link"}'),
  ('bolt', 'Bolt Electronics (CSV feed)',
   '{"partner_product_id":"id","title":"title","price":"price","currency":"currency","gtin":"gtin","url":"url"}')
on conflict (slug) do nothing;

insert into public.partner_feeds (partner_id, name, expected_cadence)
select id, 'main', interval '1 day' from public.partners
on conflict (partner_id, name) do nothing;
