-- Held fit level. Runs after 80_ (t.* helpers, t.denied).
\set ON_ERROR_STOP 1
do $$
declare admin_id text := '00000000-0000-0000-0000-0000000000a1'; url text := 'https://fitlock.example/a8'; a uuid; note uuid; lck uuid; role_name text; src jsonb;
begin
  perform t.as_service();
  src := pi_ingest_source(jsonb_build_object('url', url, 'source_type', 'retailer'));
  a := (pi_ingest_competitor(jsonb_build_object('name', 'TEST fit lock', 'url', url, 'price', 69.98, 'currency', 'GBP', 'component', 'link_rod', 'applicability', 'family_only', 'basis', 'full_page'))->>'id')::uuid;
  perform t.as_super();
  note := (pi_ingest_evidence(jsonb_build_object('source_id', src->>'id', 'evidence_type', 'manual_note', 'confidence', 0, 'claim', 'CORRECTION fit ' || a, 'extracted', jsonb_build_object('correction_of', a)))->>'id')::uuid;
  insert into pi_competitor_fit_locks (competitor_product_id, correction_evidence_id, max_applicability) values (a, note, 'family_only') returning id into lck;

  perform t.as_service();
  perform pi_ingest_competitor(jsonb_build_object('name', 'TEST fit lock', 'url', url, 'price', 72, 'currency', 'GBP', 'component', 'link_rod', 'applicability', 'confirmed', 'basis', 'full_page'));
  perform t.as_super();
  perform t.eq((select applicability from pi_competitor_products where id = a), 'family_only', 'research cannot raise the held fit level');
  perform t.eq((select price::numeric(10,2)::text || ' ' || currency from pi_competitor_products where id = a), '72.00 GBP', 'price still updates');
  perform t.eq((select count(*)::text from pi_competitor_blocked where fit_lock_id = lck), '1', 'the attempt is logged');

  foreach role_name in array array['authenticated', 'service_role'] loop
    perform set_config('request.jwt.claim.sub', case when role_name = 'authenticated' then admin_id else '' end, true);
    execute format('set local role %I', role_name);
    perform t.denied(format('delete from pi_competitor_fit_locks where id = %L', lck), role_name || ' cannot delete the lock');
    perform t.denied(format('update pi_competitor_fit_locks set max_applicability = ''ambiguous'' where id = %L', lck), role_name || ' cannot edit the lock');
    perform t.denied(format('insert into pi_competitor_fit_releases (lock_id, note, reviewer_id) values (%L, ''forged release note'', %L)', lck, admin_id), role_name || ' cannot insert a release directly');
    perform t.denied(format('delete from pi_competitor_products where id = %L', a), role_name || ' cannot delete the held record');
    reset role;
  end loop;
  perform set_config('request.jwt.claim.sub', admin_id, true); set local role authenticated;
  perform t.denied(format('update pi_competitor_products set applicability = ''confirmed'' where id = %L', a), 'admin cannot raise it by editing');
  reset role; set local role service_role;
  perform t.denied(format('select pi_release_fit_lock(%L)', jsonb_build_object('lock_id', lck, 'note', 'automated release attempt')), 'the research function cannot release');
  reset role;
  perform set_config('request.jwt.claim.sub', admin_id, true); set local role authenticated;
  perform pi_release_fit_lock(jsonb_build_object('lock_id', lck, 'note', 'checked the model years by hand'));
  reset role;
  perform t.as_service();
  perform pi_ingest_competitor(jsonb_build_object('name', 'TEST fit lock', 'url', url, 'applicability', 'confirmed', 'basis', 'full_page'));
  perform t.as_super();
  perform t.eq((select applicability from pi_competitor_products where id = a), 'confirmed', 'after an administrator release it can be raised');
  raise notice 'ALL FIT LOCK TESTS PASSED';
end $$;
