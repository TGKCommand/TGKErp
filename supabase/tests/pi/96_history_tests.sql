-- Saved competitor information is never silently replaced; Shopify copy and matching. Runs after 95 (uses its t.* helpers).
\set ON_ERROR_STOP 1
do $$
declare admin text := '00000000-0000-0000-0000-0000000000a1'; staff text := '00000000-0000-0000-0000-0000000000a3';
  e jsonb; e2 jsonb; r jsonb; c uuid; row pi_competitor_products; chg uuid; n int;
  base jsonb; first_ev uuid;
begin
  perform t.be('owner', null); perform t.step();
  perform t.be('service_role', null);
  e := t.evidence('https://hist.example/p1', 'Hist Lowering Link 100 USD');
  base := jsonb_build_object('name', 'Hist Lowering Link', 'manufacturer', 'Histmaker', 'url', 'https://hist.example/p1', 'price', 100, 'currency', 'USD', 'claimed_fitment', 'Audi A8 D4',
    'dimensions', '{"length_mm":100}'::jsonb, 'component', 'link_rod', 'applicability', 'family_only', 'basis', 'full_page', 'source_id', e->>'source_id', 'evidence_id', e->>'evidence_id');
  r := pi_ingest_competitor(base); c := (r->>'id')::uuid; first_ev := (e->>'evidence_id')::uuid;
  perform t.be('owner', null);
  perform t.eq((select count(*)::text from pi_competitor_observations where competitor_product_id = c), '1', 'first sighting is kept');
  perform t.eq((select count(*)::text from pi_competitor_changes where competitor_product_id = c), '0', 'a new listing proposes nothing');

  perform t.be('service_role', null);
  e2 := t.evidence('https://hist.example/p1', 'Hist Lowering Link 120 USD');
  r := pi_ingest_competitor(base || jsonb_build_object('price', 120, 'claimed_fitment', 'Audi A8 and A7', 'materials', 'Stainless', 'dimensions', '{"length_mm":110,"thread":"M6"}'::jsonb,
        'applicability', 'confirmed', 'source_id', e2->>'source_id', 'evidence_id', e2->>'evidence_id'));
  perform t.be('owner', null);
  select * into row from pi_competitor_products where id = c;
  perform t.eq(row.price::text || ' ' || row.claimed_fitment, '100.00 Audi A8 D4', 'saved price and seller wording stay');
  perform t.eq(row.materials, 'Stainless', 'an empty field is filled');
  perform t.eq(row.dimensions::text, '{"thread": "M6", "length_mm": 100}', 'new measurement added, saved one kept');
  perform t.eq(row.applicability, 'family_only', 'fit is not raised by itself');
  perform t.eq(row.evidence_id::text, first_ev::text, 'the page reading behind the record stays');
  perform t.eq((select string_agg(field, ',' order by field) from pi_competitor_changes where competitor_product_id = c and status = 'pending'), 'applicability,claimed_fitment,dimensions.length_mm,price', 'each difference waits for a person');
  perform t.eq((select evidence_id::text from pi_competitor_changes where competitor_product_id = c and field = 'price'), e2->>'evidence_id', 'the proposed price carries its own page reading');
  perform t.eq((select count(*)::text from pi_competitor_observations where competitor_product_id = c), '2', 'second sighting is kept');

  -- the same finding again does not queue twice; only spacing or capitals is not a change
  perform t.be('service_role', null);
  perform pi_ingest_competitor(base || jsonb_build_object('price', 120, 'claimed_fitment', 'AUDI  A8  d4', 'source_id', e2->>'source_id', 'evidence_id', e2->>'evidence_id'));
  perform t.be('owner', null);
  select count(*) into n from pi_competitor_changes where competitor_product_id = c;
  perform t.eq(n::text, '4', 'a repeat proposes nothing new');

  -- an older research service that writes the table directly is held too
  perform t.be('service_role', null);
  update pi_competitor_products set price = 5, availability = 'Sold out', warranty = null where id = c;
  update pi_competitor_products set availability = 'In stock' where id = c;
  perform t.be('owner', null);
  select * into row from pi_competitor_products where id = c;
  perform t.eq(row.price::text || ' ' || row.availability, '100.00 Sold out', 'direct writes cannot replace saved values');

  -- history cannot be edited, not even by the database owner; nobody writes it directly
  perform t.refused(format('update pi_competitor_observations set payload = %L where competitor_product_id = %L', '{}', c), 'PI_HISTORY_KEPT', 'history cannot be edited');
  perform t.refused(format('delete from pi_competitor_observations where competitor_product_id = %L', c), 'PI_HISTORY_KEPT', 'history cannot be deleted');
  perform t.refused(format('delete from pi_competitor_changes where competitor_product_id = %L', c), 'PI_HISTORY_KEPT', 'proposals cannot be deleted');
  perform t.be('service_role', null);
  perform t.refused(format('update pi_competitor_changes set status = %L where competitor_product_id = %L', 'accepted', c), 'permission denied', 'research cannot accept its own change');
  perform t.refused('select pi_decide_change(''{}''::jsonb)', 'permission denied', 'research cannot call the decision');

  perform t.be('owner', null);
  select id into chg from pi_competitor_changes where competitor_product_id = c and field = 'price' and (proposed_value->>'price')::numeric = 120;
  perform t.be('authenticated', staff);
  perform t.refused(format('select pi_decide_change(%L)', jsonb_build_object('change_id', chg, 'decision', 'accept')), 'PI_REVIEWER', 'staff cannot decide');
  perform t.eq((select count(*)::text from pi_competitor_observations where competitor_product_id = c), '3', 'staff can read history');
  perform t.be('authenticated', admin);
  perform pi_decide_change(jsonb_build_object('change_id', chg, 'decision', 'accept'));
  perform t.refused(format('select pi_decide_change(%L)', jsonb_build_object('change_id', chg, 'decision', 'keep')), 'PI_DECISION', 'a decision is made once');
  select id into chg from pi_competitor_changes where competitor_product_id = c and field = 'claimed_fitment';
  perform pi_decide_change(jsonb_build_object('change_id', chg, 'decision', 'keep'));
  perform t.be('owner', null);
  select * into row from pi_competitor_products where id = c;
  perform t.eq(row.price::text || ' ' || row.claimed_fitment, '120.00 Audi A8 D4', 'accept applies, keep leaves');
  perform t.eq(row.evidence_id::text, e2->>'evidence_id', 'the accepted price points at the page it came from');
  perform t.eq((select count(distinct price)::text from pi_competitor_price_history where competitor_product_id = c and price in (100, 120)), '2', 'both prices are in price history');
  perform t.be('service_role', null);
  perform pi_ingest_competitor(base || jsonb_build_object('claimed_fitment', 'Audi A8 and A7'));
  perform t.be('owner', null);
  perform t.eq((select count(*)::text from pi_competitor_changes where competitor_product_id = c and field = 'claimed_fitment'), '1', 'a value you chose not to take is not asked again');

  -- a saved page reading is not rewritten
  perform t.be('service_role', null);
  e := pi_ingest_evidence(jsonb_build_object('source_id', (select source_id from pi_competitor_products where id = c), 'evidence_type', 'retailer', 'claim', 'competitor listing: hist reading', 'quote', 'A', 'confidence', 60, 'extracted', '{"v":1}'::jsonb));
  e2 := pi_ingest_evidence(jsonb_build_object('source_id', (select source_id from pi_competitor_products where id = c), 'evidence_type', 'retailer', 'claim', 'competitor listing: hist reading', 'quote', 'B', 'confidence', 90, 'extracted', '{"v":2}'::jsonb));
  perform t.be('owner', null);
  perform t.eq((select extracted::text || quote || confidence from pi_evidence where id = (e->>'id')::uuid), '{"v": 1}A60', 'the first reading is untouched');
  perform t.eq(((e2->>'id') <> (e->>'id'))::text, 'true', 'a different reading is a new row');

  -- a locked record cannot be changed by accepting
  perform t.be('service_role', null);
  perform pi_ingest_competitor(jsonb_build_object('name', 'Quennel A8 D4 Lowering Links', 'url', 'https://quen.example/suspension/a8-links', 'price', 75, 'currency', 'GBP'));
  perform t.be('owner', null);
  select id into chg from pi_competitor_changes where competitor_product_id = t.id('b') and field = 'price' and status = 'pending';
  perform t.eq((chg is not null)::text, 'true', 'a new price on a locked record waits');
  perform t.be('authenticated', admin);
  perform t.refused(format('select pi_decide_change(%L)', jsonb_build_object('change_id', chg, 'decision', 'accept')), 'PI_PROTECTED', 'locked record refuses accept');

  -- Shopify copy and matching
  perform t.be('service_role', null);
  perform t.refused('select pi_load_shop_snapshot(''{}''::jsonb)', 'permission denied', 'research cannot load products');
  perform t.refused('select pi_set_shop_match(''{}''::jsonb)', 'permission denied', 'research cannot match products');
  perform t.be('authenticated', staff);
  perform t.refused('select pi_load_shop_snapshot(''{"rows":[{"handle":"a","title":"A"}]}''::jsonb)', 'PI_REVIEWER', 'staff cannot load products');
  perform t.be('authenticated', admin);
  perform pi_load_shop_snapshot('{"filename":"products.csv","currency":"usd","rows":[{"handle":"ll","title":"Lowering Links","sku":"TGK-LL-A8","price":"89.00","status":"active"},{"handle":"adj","title":"Headlight link","sku":"TGK-LL-ADJ01","price":"19.00"}]}'::jsonb);
  perform t.refused(format('select pi_set_shop_match(%L)', jsonb_build_object('competitor_id', c, 'verdict', 'we_sell', 'sku', 'NOPE')), 'PI_SHOP', 'unknown SKU refused');
  perform t.refused(format('select pi_set_shop_match(%L)', jsonb_build_object('competitor_id', c, 'verdict', 'we_sell', 'sku', 'TGK-LL-ADJ01')), 'headlight', 'headlight link never matches a ride-height listing');
  perform pi_set_shop_match(jsonb_build_object('competitor_id', c, 'verdict', 'we_sell', 'sku', 'tgk-ll-a8'));
  perform pi_set_shop_match(jsonb_build_object('competitor_id', c, 'verdict', 'we_do_not_sell'));
  perform t.eq((select string_agg(verdict || ':' || coalesce(sku, '-'), ' ' order by decided_at) from pi_shop_matches where competitor_product_id = c), 'we_sell:TGK-LL-A8 we_do_not_sell:-', 'each decision is kept');
  perform t.refused(format('delete from pi_shop_matches where competitor_product_id = %L', c), 'permission denied', 'no direct delete');
  perform t.be('owner', null);
  perform t.refused(format('delete from pi_shop_matches where competitor_product_id = %L', c), 'PI_HISTORY_KEPT', 'decisions are permanent');
  perform t.be('anon', null);
  perform t.refused('select * from pi_shop_variants', 'permission denied', 'no anonymous read of products');
  perform t.refused('select * from pi_competitor_observations', 'permission denied', 'no anonymous read of history');
  perform t.be('owner', null);
  raise notice 'ALL HISTORY TESTS PASSED';
end $$;
