-- Stage 3/4 tests: knowledge base ingest, reuse, freshness, conflicts, cross-reference rules.
-- Helpers t.as_service / t.eq are defined in 20_queue_tests.sql (same database).
do $$ declare s1 jsonb; s2 jsonb; s1b jsonb; e1 jsonb; e1b jsonb; e2 jsonb; p1 jsonb; p1b jsonb; p2 jsonb; p3 jsonb; v1 jsonb; v1b jsonb; sp jsonb; x jsonb; pr jsonb; pr2 jsonb; reuse jsonb; proj uuid; begin
  perform t.as_super();
  insert into pi_projects (title, research_type, owner_id) values ('ingest test', 'vehicle', '00000000-0000-0000-0000-0000000000b1') returning id into proj;
  perform t.as_service();
  -- sources: same page twice (with tracking junk) is one source, retrieval counted
  s1 := pi_ingest_source('{"url":"https://www.Example.com/page?utm_source=x","title":"Example"}');
  s1b := pi_ingest_source('{"url":"https://example.com/page","title":"Example"}');
  perform t.eq(s1->>'id', s1b->>'id', 'the same page is one source even with tracking parameters');
  perform t.eq(s1b->>'existing', 'true', 'second ingest says the source already existed');
  perform t.eq((select retrieval_count::text from pi_sources where id = (s1->>'id')::uuid), '2', 'retrieval count is incremented');
  perform t.eq(s1b->>'domain', 'example.com', 'domain extracted without www');
  s2 := pi_ingest_source('{"url":"https://other.org/doc","title":"Other","http_status":404,"fetch_error":"not found"}');
  perform t.eq((select http_status::text from pi_sources where id = (s2->>'id')::uuid), '404', 'a source that could not be fetched keeps its failure');
  perform t.fails($q$select pi_ingest_source('{"url":""}')$q$, 'a source needs a url', 'P0001');
  -- evidence: re-finding the same claim is reused (timestamp refreshed), not duplicated
  e1 := pi_ingest_evidence(jsonb_build_object('source_id', s1->>'id', 'project_id', proj, 'evidence_type', 'ai_summary', 'claim', 'Link length is 155 mm', 'quote', 'length 155 mm', 'confidence', 40));
  e1b := pi_ingest_evidence(jsonb_build_object('source_id', s1->>'id', 'project_id', proj, 'evidence_type', 'ai_summary', 'claim', '  link LENGTH is 155 mm ', 'quote', 'length 155 mm', 'confidence', 55));
  perform t.eq(e1->>'id', e1b->>'id', 'the same claim from the same source is reused, not duplicated');
  perform t.eq(e1b->>'reused', 'true', 'and reported as reused');
  perform t.eq((select confidence::text from pi_evidence where id = (e1->>'id')::uuid), '55', 'confidence only moves up on re-confirmation');
  perform t.ok(format('select 1 where (%L::timestamptz) is not null', e1b->>'previous_retrieved_at'), 'the previous retrieval time is returned so the UI can show the age');
  perform t.fails($q$select pi_ingest_evidence('{"evidence_type":"ai_summary","claim":"no source","confidence":30}')$q$, 'web-derived evidence without a source is refused', '23514');
  -- parts: normalised numbers match, manufacturer scoped, supersession
  p1  := pi_ingest_part('{"number":"4M0 907 503 A","kind":"oem","manufacturer":"Audi","manufacturer_kind":"oem"}');
  p1b := pi_ingest_part('{"number":"4M0907503A","kind":"oem","manufacturer":"audi","manufacturer_kind":"oem"}');
  perform t.eq(p1->>'id', p1b->>'id', 'part numbers match regardless of spacing and case');
  perform t.eq(p1b->>'existing', 'true', 'reused part is reported');
  p2 := pi_ingest_part('{"number":"4M0907503A","kind":"oem","manufacturer":"Volkswagen","manufacturer_kind":"oem"}');
  perform t.ok(format('select 1 where %L <> %L', p1->>'id', p2->>'id'), 'the same digits from a different manufacturer are a different part');
  p3 := pi_ingest_part('{"number":"4M0907503B","kind":"oem","manufacturer":"Audi","manufacturer_kind":"oem"}');
  x := pi_ingest_part(jsonb_build_object('number', '4M0907503A', 'kind', 'oem', 'manufacturer', 'Audi', 'manufacturer_kind', 'oem', 'superseded_by_number', '4M0907503B'));
  perform t.eq(x->>'supersession_conflict', 'false', 'first supersession is recorded');
  perform t.eq((select superseded_by::text from pi_part_numbers where id = (p1->>'id')::uuid), p3->>'id', 'old number points at the new one');
  x := pi_ingest_part(jsonb_build_object('number', '4M0907503A', 'kind', 'oem', 'manufacturer', 'Audi', 'manufacturer_kind', 'oem', 'superseded_by_number', '4M0907503C', 'project_id', proj));
  perform t.eq(x->>'supersession_conflict', 'true', 'a different supersession is flagged as a conflict');
  perform t.eq((select superseded_by::text from pi_part_numbers where id = (p1->>'id')::uuid), p3->>'id', 'and the recorded supersession is NOT overwritten');
  perform t.eq((select count(*)::text from pi_project_items where project_id = proj and role = 'conflict'), '1', 'the conflict is listed on the project');
  -- vehicles
  v1  := pi_ingest_vehicle('{"make":"Audi","model":"A4","chassis_code":"B9","year_from":2017,"year_to":2023,"suspension_system":"air"}');
  v1b := pi_ingest_vehicle('{"make":"AUDI","model":"a4","chassis_code":"b9","year_from":2017,"year_to":2023,"suspension_system":"Air"}');
  perform t.eq(v1->>'id', v1b->>'id', 'vehicles match regardless of case');
  x := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', v1->>'id', 'part_number_id', p1->>'id', 'position', 'front'));
  perform t.eq(x->>'id', pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', v1->>'id', 'part_number_id', p1->>'id', 'position', 'front'))->>'id', 'vehicle/part link is idempotent');
  perform t.eq((select status::text from pi_vehicle_parts where id = (x->>'id')::uuid), 'unverified', 'the engine can only create unverified fitment');
  -- specs, conflicts
  e2 := pi_ingest_evidence(jsonb_build_object('source_id', s2->>'id', 'evidence_type', 'ai_summary', 'claim', 'Link length is 160 mm', 'quote', 'length 160 mm', 'confidence', 40));
  sp := pi_ingest_spec(jsonb_build_object('part_number_id', p1->>'id', 'spec_key', 'length_mm', 'value_num', 155, 'unit', 'mm', 'evidence_id', e1->>'id'));
  perform t.eq(sp->>'conflict', 'false', 'one value is not a conflict');
  sp := pi_ingest_spec(jsonb_build_object('part_number_id', p1->>'id', 'spec_key', 'length_mm', 'value_num', 160, 'unit', 'mm', 'evidence_id', e2->>'id', 'project_id', proj));
  perform t.eq(sp->>'conflict', 'true', 'two sources with different values is a conflict');
  perform t.eq((select count(*)::text from pi_component_specs where part_number_id = (p1->>'id')::uuid and spec_key = 'length_mm'), '2', 'BOTH values are kept, neither overwrites the other');
  sp := pi_ingest_spec(jsonb_build_object('part_number_id', p1->>'id', 'spec_key', 'length_mm', 'value_num', 160, 'unit', 'mm', 'evidence_id', e2->>'id'));
  perform t.eq(sp->>'inserted', 'false', 're-ingesting the same spec/evidence is a no-op');
  -- reuse lookup shows source + age + conflicts, and flags stale
  reuse := pi_reuse_lookup('{"part_numbers":["4m0 907 503a"]}');
  perform t.eq(jsonb_array_length(reuse)::text, '2', 'reuse finds the stored part by normalised number (one row per manufacturer using it)');
  reuse := (select jsonb_agg(r) from jsonb_array_elements(reuse) r where r->>'part_number_id' = p1->>'id');
  perform t.eq(jsonb_array_length(reuse->0->'specs')::text, '2', 'reuse returns every stored spec value');
  perform t.eq((select count(*)::text from jsonb_array_elements(reuse->0->'specs') sx where sx->>'source_url' ilike '%example.com/page%'), '1', 'reuse names the original source (as first seen)');
  perform t.eq(reuse->0->'conflicts'->>0, 'length_mm', 'reuse reports the open conflict');
  perform t.eq((select count(*)::text from jsonb_array_elements(reuse->0->'specs') sx where (sx->>'is_stale')::boolean), '0', 'fresh evidence is not stale');
  perform t.as_super(); update pi_evidence set retrieved_at = now() - interval '400 days' where id = (e1->>'id')::uuid; perform t.as_service();
  reuse := (select jsonb_agg(r) from jsonb_array_elements(pi_reuse_lookup('{"part_numbers":["4M0907503A"]}')) r where r->>'part_number_id' = p1->>'id');
  perform t.eq((select count(*)::text from jsonb_array_elements(reuse->0->'specs') s where (s->>'is_stale')::boolean), '1', 'old evidence is flagged stale (400 days > 90 day freshness)');
  -- crossrefs: ordering, idempotence, admin ruling not overwritten, insufficient_evidence
  x := pi_ingest_crossref(jsonb_build_object('left_part_id', p3->>'id', 'right_part_id', p1->>'id', 'relation', 'potential_interchange', 'confidence', 50, 'evidence', jsonb_build_array(jsonb_build_object('evidence_id', e1->>'id'))));
  perform t.eq(x->>'status', 'unverified', 'engine crossrefs are unverified');
  perform t.eq(pi_ingest_crossref(jsonb_build_object('left_part_id', p1->>'id', 'right_part_id', p3->>'id', 'relation', 'potential_interchange', 'confidence', 60))->>'id', x->>'id', 'the pair is stored once whichever way round it is given');
  x := pi_ingest_crossref(jsonb_build_object('left_part_id', p1->>'id', 'right_part_id', p3->>'id', 'relation', 'insufficient_evidence', 'confidence', 10, 'notes', 'nothing comparable'));
  perform t.eq(x->>'relation', 'insufficient_evidence', 'insufficient_evidence is a stored class');
  perform t.fails(format('select pi_ingest_crossref(%L::jsonb)', jsonb_build_object('left_part_id', p1->>'id', 'right_part_id', p1->>'id', 'relation', 'direct_interchange', 'confidence', 10)), 'a part cannot be crossed with itself', 'P0001');
  -- admin ruling is respected
  perform t.as_super();
  with ev as (insert into pi_evidence (evidence_type, claim, confidence) values ('measurement', 'calipers: lengths differ by 12 mm', 95) returning id)
    insert into pi_crossref_evidence (crossref_id, evidence_id, stance) select (x->>'id')::uuid, id, 'supports' from ev;
  update pi_crossrefs set relation = 'not_compatible', status = 'verified_measurement' where id = (x->>'id')::uuid;
  perform t.as_service();
  x := pi_ingest_crossref(jsonb_build_object('left_part_id', p1->>'id', 'right_part_id', p3->>'id', 'relation', 'direct_interchange', 'confidence', 90, 'project_id', proj));
  perform t.eq(x->>'conflict', 'true', 'research that disagrees with an administrator ruling is flagged');
  perform t.eq((select relation::text from pi_crossrefs where id = (x->>'id')::uuid), 'not_compatible', 'and the ruling is never overwritten');
  -- products, competitor, price history, coverage
  pr := pi_ingest_product('{"category_slug":"air-suspension-lowering-links","name":"TGK Link","tgk_sku":"TGK-LL-0001","kind":"tgk","subtype":"ride_height_link"}');
  pr2 := pi_ingest_product('{"category_slug":"air-suspension-lowering-links","name":"TGK Link","tgk_sku":"tgk-ll-0001","kind":"tgk","subtype":"ride_height_link"}');
  perform t.eq(pr->>'id', pr2->>'id', 'a TGK SKU is matched case-insensitively');
  perform t.fails($q$select pi_ingest_product('{"category_slug":"nope","name":"x"}')$q$, 'unknown category is refused', 'P0001');
  x := pi_ingest_competitor('{"name":"Rival Link","manufacturer":"RivalCo","url":"https://rival.com/p/1","price":49.99,"currency":"USD"}');
  perform t.eq(x->>'price_changed', 'true', 'first price is recorded');
  x := pi_ingest_competitor('{"name":"Rival Link","manufacturer":"RivalCo","url":"https://www.rival.com/p/1?ref=a","price":49.99,"currency":"USD"}');
  perform t.eq(x->>'existing', 'true', 'same competitor page is reused');
  perform t.eq(x->>'price_changed', 'false', 'unchanged price is not a change');
  x := pi_ingest_competitor('{"name":"Rival Link","manufacturer":"RivalCo","url":"https://rival.com/p/1","price":54.99,"currency":"USD"}');
  perform t.eq(x->>'price_changed', 'true', 'a changed price is detected');
  perform t.eq((select count(*)::text from pi_competitor_price_history where competitor_product_id = (x->>'id')::uuid), '3', 'every observed price is kept as history');
  x := pi_ingest_competitor('{"name":"Rival Link no price","manufacturer":"RivalCo","url":"https://rival.com/p/2"}');
  perform t.eq((select price is null from pi_competitor_products where id = (x->>'id')::uuid)::text, 'true', 'a missing price stays missing (not zero)');
  perform pi_record_coverage(jsonb_build_object('vehicle_id', v1->>'id', 'topic', 'competitors', 'outcome', 'no_results', 'project_id', proj));
  perform pi_record_coverage(jsonb_build_object('vehicle_id', v1->>'id', 'topic', 'competitors', 'outcome', 'completed', 'project_id', proj));
  perform t.eq((select outcome from pi_research_coverage where vehicle_id = (v1->>'id')::uuid and topic = 'competitors'), 'completed', 'coverage keeps the latest outcome per vehicle/topic');
  perform t.eq(pi_trusted_domain('{"domain":"example.com"}'), null, 'unknown domains are not trusted');
  -- opportunity inputs are read-only gather; opportunities are unverified
  x := pi_ingest_opportunity(jsonb_build_object('category_slug', 'air-suspension-lowering-links', 'title', 'opp', 'recommendation', 'research_more', 'score', 12, 'confidence', 20, 'project_id', proj));
  perform t.eq((select status::text from pi_opportunities where id = (x->>'id')::uuid), 'unverified', 'engine opportunities are unverified');
  perform t.eq(jsonb_typeof(pi_opportunity_inputs('{}')->'vehicles'), 'array', 'opportunity inputs return arrays');
  -- Phase 6: trusted sources, component class, evidence behind a vehicle part, gate inputs
  perform t.eq(pi_trusted_domain('{"domain":"audi.com"}'), 'manufacturer', 'audi.com is a manufacturer domain');
  perform t.eq(pi_trusted_domain('{"domain":"volkswagen.com"}'), 'manufacturer', 'volkswagen.com is a manufacturer domain');
  perform t.eq(pi_trusted_domain('{"domain":"parts.audiusa.com"}'), 'oem_catalog', 'parts.audiusa.com is an OEM catalog');
  perform t.eq(pi_trusted_domain('{"domain":"ecstuning.com"}'), 'retailer', 'ECS Tuning is a retailer, not a manufacturer');
  perform t.eq(pi_trusted_domain('{"domain":"fcpeuro.com"}'), 'retailer', 'FCP Euro is a retailer, not a manufacturer');
  perform t.eq((select count(*)::text from pi_trusted_domains where source_type in ('manufacturer','oem_doc','oem_catalog') and domain in ('ecstuning.com','fcpeuro.com')), '0', 'no retailer is ever listed as manufacturer / OEM');
  declare pc jsonb; vp1 jsonb; vp2 jsonb; srcx jsonb; ev_lo jsonb; ev_hi jsonb; vx jsonb;
  begin
    vx := pi_ingest_vehicle(jsonb_build_object('make', 'Audi', 'model', 'Phase6 SQL', 'project_id', proj));
    pc := pi_ingest_part(jsonb_build_object('number', 'P6-COMP-1', 'kind', 'oem', 'manufacturer', 'Audi', 'manufacturer_kind', 'oem', 'project_id', proj));
    srcx := pi_ingest_source('{"url":"https://phase6.example/p","source_type":"retailer"}');
    ev_lo := pi_ingest_evidence(jsonb_build_object('source_id', srcx->>'id', 'project_id', proj, 'evidence_type', 'ai_summary', 'claim', 'p6 low', 'quote', 'P6-COMP-1 listed', 'confidence', 40));
    ev_hi := pi_ingest_evidence(jsonb_build_object('source_id', srcx->>'id', 'project_id', proj, 'evidence_type', 'retailer', 'claim', 'p6 high', 'quote', 'P6-COMP-1 listed here', 'confidence', 70));
    vp1 := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'evidence_id', ev_lo->>'id', 'component', 'sensor_with_link'));
    perform t.eq((select component from pi_vehicle_parts where id = (vp1->>'id')::uuid), 'sensor_with_link', 'a vehicle part stores its component class');
    vp2 := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'evidence_id', ev_hi->>'id', 'component', 'sensor_with_link'));
    perform t.eq(vp2->>'id', vp1->>'id', 'the same vehicle part is reused');
    perform t.eq((select evidence_id::text from pi_vehicle_parts where id = (vp1->>'id')::uuid), ev_hi->>'id', 'a later, stronger finding replaces the evidence behind the part');
    vp2 := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'evidence_id', ev_lo->>'id', 'component', 'sensor_with_link'));
    perform t.eq((select evidence_id::text from pi_vehicle_parts where id = (vp1->>'id')::uuid), ev_hi->>'id', 'a weaker finding never replaces stronger evidence');
    vp2 := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'component', 'link_rod'));
    perform t.eq((select component from pi_vehicle_parts where id = (vp1->>'id')::uuid), 'unknown', 'two different classifications of one part fall back to unknown');
    perform t.fails($q$insert into pi_vehicle_parts (vehicle_id, part_number_id, position, component) select vehicle_id, part_number_id, 'front', 'bogus' from pi_vehicle_parts limit 1$q$, 'component must be one of the four classes', '23514');
    perform t.eq((select (e->>'component') || ':' || (e->>'evidence_confidence') from jsonb_array_elements(pi_opportunity_inputs('{}')->'vehicle_parts') e where e->>'vehicle_id' = vx->>'id' limit 1), 'unknown:70', 'gate inputs carry component and the evidence confidence');
    perform t.eq(jsonb_typeof(pi_opportunity_inputs('{}')->'competitors'), 'array', 'gate inputs still return competitors');
    x := pi_ingest_competitor('{"name":"Gate Rival","manufacturer":"RivalCo","url":"https://rival.com/p/gate","price":120,"currency":"USD"}');
    perform t.eq((select (e->>'price_verified') || ':' || coalesce(e->>'name', '-') from jsonb_array_elements(pi_opportunity_inputs('{}')->'competitors') e where e->>'competitor_id' = x->>'id' limit 1), null, 'a competitor with no application is not an input row');
  end;
  -- permissions
  perform t.as_user('00000000-0000-0000-0000-0000000000b1');
  perform t.fails($q$select pi_ingest_part('{"number":"X","kind":"oem"}')$q$, 'staff cannot call ingest functions directly', '42501');
  perform t.fails($q$select pi_reuse_lookup('{}')$q$, 'staff cannot call the reuse function directly (they read via RLS views)', '42501');
  perform t.as_anon();
  perform t.fails($q$select pi_ingest_source('{"url":"https://x.com"}')$q$, 'anonymous cannot ingest', '42501');
  perform t.as_super();
end $$;
select 'ALL INGEST TESTS PASSED' as result;
