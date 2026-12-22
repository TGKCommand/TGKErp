-- Append-only correction notes and manual disputes. Runs after 10_-70_ (t.* helpers).
\set ON_ERROR_STOP 1
create or replace function t.denied(q text, label text) returns void language plpgsql as $$
declare n bigint;
begin
  begin execute q; get diagnostics n = row_count;
  exception when others then raise notice 'PASS  % (%)', label, sqlerrm; return; end;
  if n = 0 then raise notice 'PASS  % (no row affected)', label; else raise exception 'FAIL: % changed % row(s)', label, n; end if;
end $$;
grant execute on function t.denied(text, text) to anon, authenticated, service_role;

do $$
declare admin_id text := '00000000-0000-0000-0000-0000000000a1'; src jsonb; src2 jsonb; ev jsonb; a uuid; b uuid; note uuid; dis uuid; good uuid; same uuid; vx jsonb;
        before_b jsonb; r jsonb; snapshot jsonb; hist jsonb; url text := 'https://dispute.example/product/cayenne-lift/'; role_name text;
begin
  perform t.as_super();
  insert into auth.users (id, email) values (admin_id::uuid, 'dispute-admin@example.test') on conflict do nothing;
  insert into profiles (id, role) values (admin_id::uuid, 'admin') on conflict (id) do update set role = 'admin';
  perform t.as_service();
  src := pi_ingest_source(jsonb_build_object('url', url, 'source_type', 'retailer'));
  ev := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'evidence_type', 'retailer', 'claim', 'competitor listing: TEST disputed', 'quote', 'TEST links $209.99', 'confidence', 70, 'extracted', '{"basis":"full_page"}'::jsonb));
  r := pi_ingest_competitor(jsonb_build_object('name', 'TEST disputed', 'url', url, 'price', 209.99, 'currency', 'USD', 'component', 'link_rod', 'applicability', 'ambiguous', 'basis', 'full_page', 'source_id', src->>'id', 'evidence_id', ev->>'id'));
  a := (r->>'id')::uuid;
  r := pi_ingest_competitor(jsonb_build_object('name', 'TEST unrelated', 'url', 'https://other.example/u', 'price', 69.98, 'currency', 'GBP', 'component', 'link_rod', 'applicability', 'family_only', 'basis', 'full_page'));
  b := (r->>'id')::uuid;
  perform t.as_super();
  select to_jsonb(p) into snapshot from pi_competitor_products p where id = a;
  note := (pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'evidence_type', 'manual_note', 'confidence', 0, 'claim', 'CORRECTION TEST ' || a,
            'extracted', jsonb_build_object('correction_of', a, 'previous', snapshot)))->>'id')::uuid;
  update pi_competitor_products set price = null, currency = null, price_observed_at = null, component = 'unknown' where id = a;
  insert into pi_competitor_disputes (competitor_product_id, correction_evidence_id, historical_evidence_id, original_source_id, reason)
    values (a, note, (ev->>'id')::uuid, (src->>'id')::uuid, 'price_other_product') returning id into dis;
  select to_jsonb(p) into before_b from pi_competitor_products p where id = b;
  select jsonb_agg(to_jsonb(e) order by id) into hist from pi_evidence e where id in (note, (ev->>'id')::uuid);

  -- correction notes: insert, update, delete, truncate by every application role
  foreach role_name in array array['anon', 'authenticated', 'service_role'] loop
    perform set_config('request.jwt.claim.sub', case when role_name = 'authenticated' then admin_id else '' end, true);
    execute format('set local role %I', role_name);
    perform t.denied(format('insert into pi_evidence (source_id, evidence_type, claim, extracted, confidence) values (%L, ''manual_note'', ''forged %s'', ''{"correction_of":"x"}'', 0)', src->>'id', role_name), role_name || ' cannot insert a correction note');
    perform t.denied(format('update pi_evidence set claim = ''rewritten'' where id = %L', note), role_name || ' cannot edit a correction note');
    perform t.denied(format('update pi_evidence set extracted = ''{}'' where id = %L', note), role_name || ' cannot strip the stored snapshot');
    perform t.denied(format('delete from pi_evidence where id = %L', note), role_name || ' cannot delete a correction note');
    perform t.denied('truncate pi_evidence cascade', role_name || ' cannot truncate evidence');
    perform t.denied(format('delete from pi_evidence where id = %L', ev->>'id'), role_name || ' cannot delete the historical evidence');
    perform t.denied(format('delete from pi_competitor_disputes where id = %L', dis), role_name || ' cannot delete the dispute');
    perform t.denied(format('update pi_competitor_disputes set reason = ''other'' where id = %L', dis), role_name || ' cannot edit the dispute');
    perform t.denied(format('insert into pi_competitor_reviews (dispute_id, evidence_id, component, note, reviewer_id) values (%L, %L, ''link_rod'', ''forged review note'', %L)', dis, ev->>'id', admin_id), role_name || ' cannot insert a review directly');
    perform t.denied(format('delete from pi_competitor_products where id = %L', a), role_name || ' cannot delete the disputed record');
    perform t.denied(format('delete from pi_competitor_price_history where competitor_product_id = %L', a), role_name || ' cannot delete its price history');
    reset role;
  end loop;
  -- the sandbox grants TRUNCATE to these roles, so grant it here and check the triggers, not just the permission
  grant truncate on all tables in schema public to authenticated, service_role;
  foreach role_name in array array['authenticated', 'service_role'] loop
    execute format('set local role %I', role_name);
    perform t.denied('truncate pi_evidence cascade', role_name || ' truncate of evidence is stopped by the trigger');
    perform t.denied('truncate pi_competitor_price_history', role_name || ' truncate of price history is stopped by the trigger');
    perform t.denied('truncate pi_competitor_products cascade', role_name || ' truncate of competitor records is stopped by the trigger');
    reset role;
  end loop;
  revoke truncate on all tables in schema public from authenticated, service_role;
  perform set_config('request.jwt.claim.sub', admin_id, true); set local role authenticated;
  perform t.denied(format('update pi_evidence set quote = ''changed'' where id = %L', ev->>'id'), 'admin cannot rewrite the original quotation');
  perform t.denied(format('update pi_sources set url = ''https://elsewhere.example/'' where id = %L', src->>'id'), 'admin cannot change the original source URL');
  perform t.denied(format('update pi_competitor_products set component = ''link_rod'' where id = %L', a), 'admin cannot reclassify by editing the record');
  perform t.denied(format('update pi_competitor_products set price = 209.99, price_observed_at = now() where id = %L', a), 'admin cannot put the price back by editing');
  reset role;

  -- automated research: the same page again, and again as a re-run
  vx := null; perform t.as_service();
  vx := pi_ingest_vehicle('{"make":"Porsche","model":"Dispute Cayenne"}');
  for i in 1..2 loop
    r := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'evidence_type', 'retailer', 'claim', 'competitor listing: TEST disputed', 'quote', 'again', 'confidence', 95, 'extracted', '{"basis":"full_page","fields":{"price":{"status":"verified"}}}'::jsonb));
    perform pi_ingest_competitor(jsonb_build_object('name', 'TEST disputed', 'url', url, 'price', 209.99, 'currency', 'USD', 'component', 'link_rod', 'applicability', 'confirmed', 'basis', 'full_page', 'claimed_fitment', 'Fits 2003', 'source_id', src->>'id', 'evidence_id', r->>'id', 'vehicle_ids', jsonb_build_array(vx->>'id')));
  end loop;
  perform t.as_super();
  perform t.eq((select component from pi_competitor_products where id = a), 'unknown', 'research cannot promote it to link_rod');
  perform t.eq((select coalesce(price::text, 'none') || ' ' || coalesce(currency, 'none') || ' ' || coalesce(claimed_fitment, 'none') || ' ' || applicability from pi_competitor_products where id = a), 'none none none ambiguous', 'research cannot restore price, fitment or fit level');
  perform t.eq((select count(*)::text from pi_competitor_price_history where competitor_product_id = a), '1', 'no new price history; the old entry remains');
  perform t.eq((select count(*)::text from pi_competitor_applications where competitor_product_id = a), '0', 'research cannot link it to a vehicle');
  perform t.eq((select (count(*) > 0)::text from pi_competitor_blocked where dispute_id = dis), 'true', 'blocked attempts are logged');
  perform t.eq((select jsonb_agg(to_jsonb(e) order by id)::text from pi_evidence e where id in (note, (ev->>'id')::uuid)), hist::text, 'note and historical evidence are byte-for-byte unchanged');
  perform t.eq((select to_jsonb(p)::text from pi_competitor_products p where id = b), before_b::text, 'unrelated record untouched');
  perform t.eq((select extracted->'previous'->>'price' from pi_evidence where id = note), '209.99', 'original snapshot preserved');
  -- an unrelated record still updates normally
  perform t.as_service();
  perform pi_ingest_competitor(jsonb_build_object('name', 'TEST unrelated', 'url', 'https://other.example/u', 'price', 70, 'currency', 'GBP', 'component', 'link_rod', 'basis', 'full_page'));
  perform t.as_super();
  perform t.eq((select price::numeric(10,2)::text from pi_competitor_products where id = b), '70.00', 'the restriction does not apply to other records');

  -- review: needs an administrator, newer full-page evidence and a different site
  src2 := pi_ingest_source('{"url":"https://independent.example/p","source_type":"retailer"}');
  insert into pi_evidence (source_id, evidence_type, claim, extracted, confidence, created_at) values ((src2->>'id')::uuid, 'retailer', 'independent', '{"basis":"full_page"}', 70, now() + interval '1 minute') returning id into good;
  insert into pi_evidence (source_id, evidence_type, claim, extracted, confidence, created_at) values ((src->>'id')::uuid, 'retailer', 'same site newer', '{"basis":"full_page"}', 70, now() + interval '1 minute') returning id into same;
  set local role service_role;
  perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', dis, 'evidence_id', good, 'component', 'link_rod', 'note', 'automated review attempt')), 'the research function cannot review');
  reset role;
  perform set_config('request.jwt.claim.sub', admin_id, true); set local role authenticated;
  perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', dis, 'evidence_id', ev->>'id', 'component', 'link_rod', 'note', 'reusing the old evidence')), 'old evidence is refused');
  perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', dis, 'evidence_id', same, 'component', 'link_rod', 'note', 'same site, newer read')), 'the same site is refused');
  perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', dis, 'evidence_id', good, 'component', 'link_rod', 'note', '')), 'a review without a reason is refused');
  perform pi_resolve_competitor_dispute(jsonb_build_object('dispute_id', dis, 'evidence_id', good, 'component', 'link_rod', 'note', 'independent page confirms a lowering link'));
  reset role;
  perform t.eq((select component from pi_competitor_products where id = a), 'link_rod', 'an explicit review with independent evidence reclassifies');
  perform t.eq((select coalesce(price::text, 'none') from pi_competitor_products where id = a), 'none', 'the review does not restore the withdrawn price');
  perform t.denied(format('update pi_evidence set claim = ''x'' where id = %L', note), 'the note stays locked after review, even for the table owner');
  perform t.denied(format('delete from pi_evidence where id = %L', ev->>'id'), 'historical evidence stays after review');
  raise notice 'ALL DISPUTE TESTS PASSED';
end $$;
