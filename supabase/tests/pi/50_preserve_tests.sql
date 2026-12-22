-- Phase 9A (migration 900): a later 'unknown' observation never downgrades a stronger classification, evidence history stays, nothing is auto-promoted.
-- Needs 10_/20_/30_ tests to have run first (t.* helpers).
do $$ declare proj uuid; vx jsonb; pc jsonb; src jsonb; ev1 jsonb; ev2 jsonb; vp jsonb; r jsonb; c1 jsonb; c2 jsonb; vid uuid; cid uuid; n0 int; begin
  perform t.as_super();
  insert into pi_projects (title, research_type, owner_id) values ('preserve test', 'vehicle', '00000000-0000-0000-0000-0000000000b1') returning id into proj;
  perform t.as_service();
  vx := pi_ingest_vehicle(jsonb_build_object('make', 'Audi', 'model', 'Preserve A8', 'project_id', proj));
  pc := pi_ingest_part(jsonb_build_object('number', 'P9A-KEEP-1', 'kind', 'oem', 'manufacturer', 'Audi', 'manufacturer_kind', 'oem', 'project_id', proj));
  src := pi_ingest_source('{"url":"https://p9a.example/p","source_type":"retailer"}');
  ev1 := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'project_id', proj, 'evidence_type', 'retailer', 'claim', 'classified earlier', 'quote', 'P9A-KEEP-1 sensor with link', 'confidence', 70, 'extracted', '{"basis":"full_page","fields":{"identity":{"status":"verified"}}}'::jsonb));
  ev2 := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'project_id', proj, 'evidence_type', 'ai_summary', 'claim', 'later snippet-only run', 'quote', 'P9A-KEEP-1 listed', 'confidence', 30));
  vp := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'evidence_id', ev1->>'id', 'component', 'sensor_with_link'));
  -- 1. classification preservation
  r := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'evidence_id', ev2->>'id', 'component', 'unknown'));
  perform t.eq(r->>'id', vp->>'id', 'the same vehicle part row is reused');
  perform t.eq((select component from pi_vehicle_parts where id = (vp->>'id')::uuid), 'sensor_with_link', 'a later unknown does NOT overwrite sensor_with_link');
  perform t.eq(r->>'preserved_classification', 'true', 'the ingest result says the classification was preserved');
  -- 2. evidence history preservation
  perform t.eq((select evidence_id::text from pi_vehicle_parts where id = (vp->>'id')::uuid), ev1->>'id', 'the evidence behind the kept classification is unchanged');
  perform t.eq((select count(*)::text from pi_evidence where id in ((ev1->>'id')::uuid, (ev2->>'id')::uuid)), '2', 'both evidence rows still exist (the unverified observation is recorded separately)');
  perform t.eq((select quote from pi_evidence where id = (ev1->>'id')::uuid), 'P9A-KEEP-1 sensor with link', 'the original evidence quote is not rewritten');
  -- unknown without evidence also keeps it
  r := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'component', 'unknown'));
  perform t.eq((select component from pi_vehicle_parts where id = (vp->>'id')::uuid), 'sensor_with_link', 'an unknown with no evidence at all also keeps the classification');
  -- same class again is unchanged; a missing class keeps it
  r := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear'));
  perform t.eq((select component from pi_vehicle_parts where id = (vp->>'id')::uuid), 'sensor_with_link', 'no component supplied keeps the classification');
  -- 3. no false promotion: an unknown row stays unknown when a classified observation arrives
  vx := pi_ingest_vehicle(jsonb_build_object('make', 'Audi', 'model', 'Preserve Q7', 'project_id', proj));
  vp := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'component', 'unknown'));
  r := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'evidence_id', ev1->>'id', 'component', 'link_rod'));
  perform t.eq((select component from pi_vehicle_parts where id = (vp->>'id')::uuid), 'unknown', 'an unknown part is never promoted automatically by a later observation');
  perform t.eq(r->>'promotion_withheld', 'true', 'the ingest result says promotion was withheld');
  -- a real conflict between two positive classes still falls back to unknown (nothing is silently picked)
  vx := pi_ingest_vehicle(jsonb_build_object('make', 'Audi', 'model', 'Preserve Conflict', 'project_id', proj));
  vp := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'component', 'link_rod'));
  r := pi_ingest_vehicle_part(jsonb_build_object('vehicle_id', vx->>'id', 'part_number_id', pc->>'id', 'position', 'rear', 'component', 'sensor_with_link'));
  perform t.eq((select component from pi_vehicle_parts where id = (vp->>'id')::uuid), 'unknown', 'two different positive classes still collapse to unknown');
  -- competitors: same rule, and the evidence pointer / basis of the classified row stay
  c1 := pi_ingest_competitor(jsonb_build_object('name', 'P9A Rival', 'manufacturer', 'RivalCo', 'url', 'https://rival.example/p9a', 'component', 'link_rod', 'evidence_id', ev1->>'id', 'basis', 'full_page', 'project_id', proj, 'source_id', src->>'id'));
  c2 := pi_ingest_competitor(jsonb_build_object('name', 'P9A Rival', 'manufacturer', 'RivalCo', 'url', 'https://rival.example/p9a', 'component', 'unknown', 'evidence_id', ev2->>'id', 'basis', 'search_snippet', 'project_id', proj, 'source_id', src->>'id'));
  perform t.eq(c2->>'id', c1->>'id', 'the same competitor row is reused');
  select id into cid from pi_competitor_products where id = (c1->>'id')::uuid;
  perform t.eq((select component from pi_competitor_products where id = cid), 'link_rod', 'a later unknown does not downgrade a competitor link_rod');
  perform t.eq((select evidence_id::text from pi_competitor_products where id = cid), ev1->>'id', 'the competitor keeps its original evidence');
  perform t.eq((select basis from pi_competitor_products where id = cid), 'full_page', 'the competitor keeps its full_page basis');
  perform t.eq(c2->>'preserved_classification', 'true', 'the competitor ingest reports the preservation');
  -- no false price verification: a snippet-only competitor price is never verified
  c1 := pi_ingest_competitor(jsonb_build_object('name', 'P9A Snippet', 'manufacturer', 'RivalCo', 'url', 'https://rival2.example/p9a', 'price', 99, 'currency', 'USD', 'component', 'unknown', 'basis', 'search_snippet', 'project_id', proj, 'source_id', src->>'id'));
  perform t.eq((select coalesce(bool_or((e->>'price_verified')::boolean), false)::text from jsonb_array_elements(pi_opportunity_inputs('{}')->'competitors') e where e->>'competitor_id' = c1->>'id'), 'false', 'a snippet-only price is never a verified price');
  -- evidence history: a later, weaker observation of the same source + claim is its own row; the verified record is never rewritten
  declare ea jsonb; eb jsonb; ec jsonb; begin
    ea := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'project_id', proj, 'evidence_type', 'retailer', 'claim', 'p9a history claim', 'quote', 'exact words', 'confidence', 70, 'extracted', '{"basis":"full_page","component":"sensor_with_link"}'::jsonb));
    eb := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'project_id', proj, 'evidence_type', 'ai_summary', 'claim', 'p9a history claim', 'quote', 'exact words', 'confidence', 30, 'extracted', '{"basis":"search_snippet","component":"unknown"}'::jsonb));
    perform t.eq(eb->>'reused', 'false', 'a weaker observation of the same claim is stored as a new evidence row');
    perform t.eq((select extracted->>'basis' || ':' || (extracted->>'component') from pi_evidence where id = (ea->>'id')::uuid), 'full_page:sensor_with_link', 'the verified evidence row is not rewritten');
    perform t.eq((select confidence::text from pi_evidence where id = (ea->>'id')::uuid), '70', 'the verified evidence keeps its confidence');
    ec := pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'project_id', proj, 'evidence_type', 'ai_summary', 'claim', 'p9a history claim', 'confidence', 30, 'extracted', '{"basis":"search_snippet","component":"unknown"}'::jsonb));
    perform t.eq(ec->>'id', eb->>'id', 'a repeat of the same weak observation refreshes its own row (no row per run)');
    perform t.eq((select count(*)::text from pi_evidence where source_id = (src->>'id')::uuid and claim like 'p9a history claim%'), '2', 'exactly two rows: one verified, one unverified');
  end;
  raise notice 'PASS  Phase 9A preservation tests';
end $$;
