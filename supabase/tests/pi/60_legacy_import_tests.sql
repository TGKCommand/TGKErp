-- Phase 10: legacy importer (supabase/pi-release/legacy_import.sql). Uses a tiny labelled TEST fixture ("LEGACYTEST"), never real data.
-- Needs 10_/20_ tests to have run first (t.* helpers) and legacy_import.sql to be installed (run_tests.sh does both).
do $$
declare r jsonb; rr jsonb; before jsonb; after jsonb; sk jsonb; llv jsonb; mp jsonb; mm jsonb; vid uuid; pid uuid; sid uuid; eid uuid; lp uuid; md5a text; md5b text; n0 bigint;
begin
  perform t.as_super();
  create table if not exists workspace (id text primary key, data jsonb, updated_at timestamptz);
  delete from workspace;
  insert into workspace values
   ('tgk_skus_v1', '[{"id":"TGK-LL-T1","label":"LEGACYTEST ride link","thread":"M8","lenMin":100,"lenMax":120},{"id":"TGK-LL-ADJ-T1","label":"LEGACYTEST headlight adjustment link"},{"id":"BAD-1","label":"not a link sku"}]', '2026-01-01T00:00:00Z'),
   ('tgk_llv_v1', '[
      {"make":"LEGACYTEST A","model":"M1","chassis":"X1","ys":2010,"ye":2015,"senspn":"1234567890A, 1234567890B (front left)","pos":"Front & Rear","tgksku":"TGK-LL-T1","crossSku":"","suspsys":"air","region":"Global","senstype":"Height sensor","adjrange":""},
      {"make":"LEGACYTEST A","model":"M2","chassis":"X2","ys":2011,"ye":2012,"senspn":"","pos":"","tgksku":"","crossSku":"","senstype":"","adjrange":""},
      {"make":"LEGACYTEST A","model":"M3","chassis":"X3","ys":2011,"ye":2012,"senspn":"ZZ99999","pos":"","senstype":"Headlight leveling sensor","adjrange":""},
      {"make":"LEGACYTEST A","model":"M4","chassis":"X4","ys":2011,"ye":2012,"senspn":"1234567890C, see notes","pos":"Rear Only","senstype":"Height sensor","adjrange":""},
      {"make":"LEGACYTEST A","model":"M5","chassis":"X5","ys":2016,"ye":2012,"senspn":"1234567890D","pos":"","senstype":"","adjrange":""},
      {"make":"LEGACYTEST A","model":"M6","chassis":"X6","ys":2011,"ye":2012,"senspn":"1234567890E","pos":"","tgksku":"TGK-LL-NOPE","senstype":"","adjrange":""},
      {"make":"","model":"M7","chassis":"X7","ys":2011,"ye":2012,"senspn":"1234567890F","pos":"","senstype":"","adjrange":""}]', '2026-01-02T00:00:00Z'),
   ('tgk_mapper_v2', '{"inbox":[],"nextId":9,"groups":[{"id":"1","name":"LEGACYTEST group","items":[{"id":"10","name":"LEGACYTEST LOWERING LINKS A"},{"id":"11","name":"LEGACYTEST HEADLIGHT LEVELING LINKS"}]}]}', '2026-01-03T00:00:00Z'),
   ('tgk_mm_v1', '{"oe":[{"oe":"MM-1000A","desc":"mount one","side":"Driver (Left)","alt":"MM-1000B, MM-1000C"},{"oe":"MM-2000A","desc":"first description","side":"Driver (Left)"},{"oe":"MM-2000A","desc":"conflicting description","side":"Passenger (Right)"}],
      "fit":[{"oe":"MM-1000A","make":"LEGACYTEST B","model":"M9","ys":"2000","ye":"2005","eng":"2.0L","variant":"V1","aiConf":"High","source":"platform inference"},
             {"oe":"MM-1000A","make":"LEGACYTEST B","model":"M9","ys":"2000","ye":"2005","eng":"2.0L","variant":"V1","aiConf":"High","source":"platform inference"},
             {"oe":"NOPE-1","make":"LEGACYTEST B","model":"M10","ys":"2000","ye":"2005","eng":"2.0L","variant":"V1","aiConf":"Low","source":""}]}', '2026-01-04T00:00:00Z');
  -- existing STRONGER PIC data on the same vehicle and part as legacy record idx:0: a verified, classified link with evidence
  insert into pi_vehicles (make, model, chassis_code, year_from, year_to, region, suspension_system) values ('LEGACYTEST A', 'M1', 'X1', 2010, 2015, 'Global', 'air') returning id into vid;
  insert into pi_part_numbers (number, kind, description) values ('1234567890A', 'oem', 'researched part') returning id into pid;
  insert into pi_sources (url, domain, source_type) values ('https://legacytest.example/oem', 'legacytest.example', 'manufacturer') returning id into sid;
  insert into pi_evidence (source_id, evidence_type, claim, quote, confidence) values (sid, 'oem_doc', 'researched verified claim', 'exact quote', 80) returning id into eid;
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, status, component, applicability, evidence_id) values (vid, pid, 'rear', 'verified_oem_doc', 'sensor_with_link', 'confirmed', eid) returning id into lp;
  md5a := (select md5(vp::text) from pi_vehicle_parts vp where id = lp);
  before := pi_legacy_state_counts();

  r := pi_legacy_import_workspace();
  after := pi_legacy_state_counts();
  sk := r->'tgk_skus_v1'; llv := r->'tgk_llv_v1'; mp := r->'tgk_mapper_v2'; mm := r->'tgk_mm_v1';

  -- every top-level record is stored, with the original payload
  perform t.eq((sk->>'records'), '3', 'SKU records counted');
  perform t.eq((llv->>'records'), '7', 'lowering-link records counted');
  perform t.eq((mm->>'records'), '6', 'motor-mount records counted (3 OE + 3 fit)');
  rr := pi_legacy_reconcile();
  perform t.eq(rr->'tgk_skus_v1'->>'accounted_for', 'true', 'SKU source fully accounted for');
  perform t.eq(rr->'tgk_llv_v1'->>'accounted_for', 'true', 'LLV source fully accounted for');
  perform t.eq(rr->'tgk_mapper_v2'->>'accounted_for', 'true', 'mapper source fully accounted for');
  perform t.eq(rr->'tgk_mm_v1'->>'accounted_for', 'true', 'motor-mount source fully accounted for');
  perform t.eq(rr->'tgk_mapper_v2'->>'mapper_members', '2', 'mapper members are counted');
  perform t.eq((rr->'tgk_skus_v1'->>'raw_payload_mismatches') || (rr->'tgk_llv_v1'->>'raw_payload_mismatches') || (rr->'tgk_mapper_v2'->>'raw_payload_mismatches') || (rr->'tgk_mm_v1'->>'raw_payload_mismatches'), '0000', 'raw payloads equal the source JSON');

  -- SKUs: ride-height vs headlight stay apart; non-link SKU is an exception
  perform t.eq((select subtype from pi_products where tgk_sku = 'TGK-LL-T1'), 'ride_height_link', 'TGK-LL SKU is a ride-height link');
  perform t.eq((select subtype from pi_products where tgk_sku = 'TGK-LL-ADJ-T1'), 'headlight_adjustment_link', 'TGK-LL-ADJ SKU stays a headlight adjustment link');
  perform t.eq((select c.slug from pi_products p join pi_categories c on c.id = p.category_id where p.tgk_sku = 'TGK-LL-ADJ-T1'), 'headlight-adjustment-links', 'headlight SKU is in the headlight category');
  perform t.eq((select outcome from pi_legacy_records where tool = 'sku_map' and legacy_id = 'BAD-1'), 'needs_review', 'non-link SKU kept as an exception, not dropped');

  -- lowering links
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:0'), 'imported', 'a complete record imports');
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:1'), 'needs_review', 'record without a part number is an exception');
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:2'), 'needs_review', 'headlight record is excluded from ride-height data');
  perform t.eq((select count(*)::text from pi_vehicles where make = 'LEGACYTEST A' and model = 'M3'), '0', 'no vehicle is created for the headlight record');
  perform t.eq((select count(*)::text from pi_part_numbers where number_norm = 'ZZ99999'), '0', 'no part number is created for the headlight record');
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:3'), 'needs_review', 'unparseable sensor entry is flagged');
  perform t.eq((select count(*)::text from pi_part_numbers where number_norm = '1234567890C'), '1', 'the valid number in that cell is still imported');
  perform t.eq((select count(*)::text from pi_part_numbers where number_norm = pi_norm_pn('see notes')), '0', 'prose is never turned into a part number');
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:4'), 'needs_review', 'reversed years are an exception');
  perform t.eq((select count(*)::text from pi_vehicles where make = 'LEGACYTEST A' and model = 'M5'), '0', 'no vehicle with an invalid year range');
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:5'), 'needs_review', 'unknown SKU reference is an exception');
  perform t.eq((select outcome from pi_legacy_records where tool = 'lowering_link' and legacy_id = 'idx:6'), 'needs_review', 'blank make is an exception');
  perform t.eq((select count(*)::text from pi_applications a join pi_products p on p.id = a.product_id where p.tgk_sku = 'TGK-LL-T1' and a.status = 'unverified'), '1', 'SKU application is created unverified');
  perform t.eq((select count(*)::text from pi_vehicle_parts where vehicle_id = vid and part_number_id = (select id from pi_part_numbers where number_norm = '1234567890B')), '2', 'front and rear links created for the second number (Front & Rear)');

  -- existing stronger data is untouched
  perform t.eq((select md5(vp::text) from pi_vehicle_parts vp where id = lp), md5a, 'the existing verified classified link is byte-identical');
  perform t.eq((select count(*)::text from pi_vehicle_parts where vehicle_id = vid and part_number_id = pid), '1', 'no second link is added beside the existing researched link');
  perform t.eq((select description from pi_part_numbers where id = pid), 'researched part', 'existing part number description is not overwritten');
  perform t.eq((select count(*)::text from pi_vehicles where make = 'LEGACYTEST A' and model = 'M1'), '1', 'the existing vehicle is reused, not duplicated');

  -- mapper
  perform t.eq((select outcome from pi_legacy_records where tool = 'crossref_mapper' and legacy_id = 'group:1'), 'needs_review', 'a group with a headlight member is flagged');
  perform t.eq((select count(*)::text from pi_products where legacy_ref like 'tgk_mapper_v2:%'), '1', 'only the ride-height member becomes a product');

  -- motor mounts
  perform t.eq((select outcome from pi_legacy_records where tool = 'motor_mount' and legacy_id = 'idx:oe.0'), 'imported', 'plain OE row imports');
  perform t.eq((select string_agg(outcome, ',' order by legacy_id) from pi_legacy_records where tool = 'motor_mount' and legacy_id in ('idx:oe.1', 'idx:oe.2')), 'conflict,conflict', 'conflicting OE rows both kept as conflicts');
  perform t.eq((select count(*)::text from pi_part_numbers where number_norm = 'MM2000A'), '1', 'one part number for the conflicting number');
  perform t.eq((select coalesce(description, '(null)') from pi_part_numbers where number_norm = 'MM2000A'), '(null)', 'disputed description is not asserted');
  perform t.eq((select count(*)::text from pi_crossrefs where status = 'unverified' and relation = 'insufficient_evidence' and notes like 'legacy alternate-number%'), '2', 'alternate numbers become unverified insufficient-evidence cross-references');
  perform t.eq((select outcome from pi_legacy_records where tool = 'motor_mount' and legacy_id = 'idx:fit.1'), 'duplicate', 'duplicate fitment is recorded, not silently dropped');
  perform t.eq((select outcome from pi_legacy_records where tool = 'motor_mount' and legacy_id = 'idx:fit.2'), 'needs_review', 'fitment with an unknown OE number is an exception');
  perform t.eq((select count(*)::text from pi_legacy_records where tool = 'motor_mount' and note like '%aiConf=High%'), '2', 'legacy AI confidence is kept as text provenance on the record');

  -- NOTHING became verified or evidence; legacy source untouched
  perform t.eq(after->>'evidence', before->>'evidence', 'no evidence rows are created from legacy claims');
  perform t.eq(after->>'sources', before->>'sources', 'no source rows are created');
  perform t.eq(after->>'component_specs', before->>'component_specs', 'no component specs (they would need evidence)');
  perform t.eq(after->>'non_unverified_vehicle_parts', before->>'non_unverified_vehicle_parts', 'no vehicle part became verified');
  perform t.eq(after->>'non_unverified_applications', before->>'non_unverified_applications', 'no application became verified');
  perform t.eq(after->>'non_unverified_crossrefs', before->>'non_unverified_crossrefs', 'no cross-reference became verified');
  perform t.eq(after->>'workspace_md5', before->>'workspace_md5', 'legacy workspace rows are unchanged');
  perform t.eq((select count(*)::text from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.make like 'LEGACYTEST%' and vp.id <> lp and vp.component <> 'unknown'), '0', 'every imported link has component unknown');

  -- idempotent: a rerun changes nothing
  n0 := (select count(*) from pi_legacy_records);
  r := pi_legacy_import_workspace();
  perform t.eq((r->'tgk_llv_v1'->>'status'), 'already imported (identical content)', 'rerun is skipped (identical content)');
  perform t.eq(pi_legacy_state_counts()::text, after::text, 'rerun leaves every table unchanged');

  -- changed source: a new batch is staged but normalised rows are get-or-create (no duplicates)
  update workspace set data = data || '[{"make":"LEGACYTEST A","model":"M1","chassis":"X1","ys":2010,"ye":2015,"senspn":"1234567890A, 1234567890B","pos":"Front & Rear","tgksku":"TGK-LL-T1","suspsys":"air","region":"Global"}]'::jsonb where id = 'tgk_llv_v1';
  r := pi_legacy_import_workspace();
  perform t.eq((r->'tgk_llv_v1'->>'status'), 'imported', 'changed source row is imported as a new batch');
  perform t.eq((select count(*)::text from pi_vehicles where make = 'LEGACYTEST A' and model = 'M1'), '1', 'changed source does not duplicate the vehicle');
  perform t.eq((select count(*)::text from pi_vehicle_parts where vehicle_id = vid and part_number_id = (select id from pi_part_numbers where number_norm = '1234567890B')), '2', 'changed source does not duplicate links');
  perform t.eq(rr->'tgk_llv_v1'->>'raw_records_preserved', '7', 'the first batch stays intact');
  perform t.eq(pi_legacy_state_counts()->>'evidence', before->>'evidence', 'still no evidence created');

  raise notice 'PASS  Phase 10 legacy importer tests';
end $$;
