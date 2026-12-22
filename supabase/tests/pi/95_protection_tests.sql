-- Competitor protection: every identified bypass. A refusal passes only with its exact message; "0 rows" never passes by itself.
\set ON_ERROR_STOP 1
create table t.ctx (k text primary key, v text);
grant all on t.ctx to anon, authenticated, service_role;
create or replace function t.put(k text, v text) returns void language sql as $$ insert into t.ctx values (k, v) on conflict (k) do update set v = excluded.v $$;
create or replace function t.id(k text) returns uuid language sql as $$ select v::uuid from t.ctx where ctx.k = id.k $$;
create or replace function t.refused(q text, expect text, label text) returns void language plpgsql as $$
declare n bigint; msg text;
begin
  begin execute q; get diagnostics n = row_count; msg := format('NOT REFUSED, %s row(s)', n);
  exception when others then msg := sqlerrm; end;
  if msg !~ expect then raise exception 'TEST FAILED: % (expected %, got: %)', label, expect, msg; end if;
  raise notice 'PASS  % [%]', label, expect;
end $$;
-- for paths where row security hides the row, or research is ignored on purpose: nothing may change, and the row must exist
create or replace function t.unchanged(q text, probe text, label text) returns void language plpgsql as $$
declare before text; after text; r text := current_setting('role'); sub text := current_setting('request.jwt.claim.sub', true); n bigint;
begin
  reset role; execute probe into before;
  if before is null then raise exception 'TEST FAILED: % (nothing to protect: probe is empty)', label; end if;
  if r <> 'none' then execute format('set local role %I', r); end if;
  execute q; get diagnostics n = row_count;
  reset role; execute probe into after;
  if r <> 'none' then execute format('set local role %I', r); end if;
  if before is distinct from after then raise exception 'TEST FAILED: % (row changed)', label; end if;
  raise notice 'PASS  % [unchanged]', label;
end $$;
create or replace function t.be(role_name text, sub text) returns void language plpgsql as $$
begin reset role; perform set_config('request.jwt.claim.sub', coalesce(sub, ''), true); if role_name <> 'owner' then execute format('set local role %I', role_name); end if; end $$;
-- a running research step, as the queue would leave it while a page is being read
create or replace function t.step() returns void language plpgsql as $$
declare pr uuid; j uuid; s uuid;
begin
  insert into pi_projects (title, research_type) values ('protection test', 'vehicle') returning id into pr;
  insert into pi_jobs (project_id, status) values (pr, 'running') returning id into j;
  insert into pi_job_steps (job_id, seq, kind, status) values (j, 1, 'competitor_search', 'running') returning id into s;
  perform t.put('proj', pr::text); perform t.put('job', j::text); perform t.put('step', s::text);
end $$;
-- denied approvals are returned, not raised, so their log row is committed
create or replace function t.denied(q text, expect text, label text) returns void language plpgsql as $$
declare r jsonb; n bigint; m bigint; role_ text := current_setting('role');
begin
  reset role; select count(*) into n from pi_competitor_audit where action = 'refused';
  if role_ <> 'none' then execute format('set local role %I', role_); end if;
  execute q into r;
  reset role; select count(*) into m from pi_competitor_audit where action = 'refused';
  if role_ <> 'none' then execute format('set local role %I', role_); end if;
  if coalesce((r->>'ok')::boolean, true) or coalesce(r->>'error', '') !~ expect then raise exception 'TEST FAILED: % (expected %, got: %)', label, expect, r; end if;
  if m <> n + 1 then raise exception 'TEST FAILED: % (refusal not logged: % -> %)', label, n, m; end if;
  raise notice 'PASS  % [% ; logged]', label, expect;
end $$;
-- research evidence, written by the research role
create or replace function t.evidence(url text, body text, opts jsonb default '{}') returns jsonb language plpgsql as $$
declare s jsonb; e jsonb; f jsonb;
begin
  s := pi_ingest_source(jsonb_build_object('url', url, 'source_type', 'retailer'));
  if coalesce(opts->>'fetch', 'yes') = 'yes' then
    f := pi_record_fetch(jsonb_build_object('step_id', t.id('step'), 'url', url, 'http_status', 200, 'page_text', coalesce(opts->>'page', body)));
  end if;
  e := pi_ingest_evidence(jsonb_build_object('source_id', s->>'id', 'project_id', t.id('proj'), 'evidence_type', coalesce(opts->>'type', 'retailer'), 'claim', 'competitor listing: ' || body, 'quote', left(body, 400), 'confidence', 70,
         'extracted', jsonb_strip_nulls(jsonb_build_object('fetch_id', f->>'id')) || jsonb_build_object('basis', coalesce(opts->>'basis', 'full_page'), 'component', coalesce(opts->>'component', 'link_rod'), 'passage', body,
           'fields', jsonb_build_object('identity', jsonb_build_object('status', coalesce(opts->>'identity', 'verified')), 'fitment', coalesce(opts->'fitment', '{}'::jsonb)))));
  return jsonb_build_object('source_id', s->>'id', 'evidence_id', e->>'id');
end $$;
grant execute on all functions in schema t to anon, authenticated, service_role;

\set admin '00000000-0000-0000-0000-0000000000a1'
do $$
declare admin text := '00000000-0000-0000-0000-0000000000a1'; listed text := '00000000-0000-0000-0000-0000000000a2'; staff text := '00000000-0000-0000-0000-0000000000a3'; nobody text := '00000000-0000-0000-0000-0000000000a4';
  e jsonb; a uuid; b uuid; u uuid; veh uuid; note uuid;
begin
  perform t.be('owner', null);
  insert into auth.users (id, email) select x::uuid, x || '@example.test' from unnest(array[admin, listed, staff, nobody]) x on conflict do nothing;
  insert into profiles (id, role) values (admin::uuid, 'admin'), (listed::uuid, 'admin'), (staff::uuid, 'staff') on conflict (id) do update set role = excluded.role;
  insert into pi_competitor_reviewers (user_id) values (listed::uuid) on conflict do nothing;

  perform t.step();
  perform t.be('service_role', null);
  veh := (pi_ingest_vehicle('{"make":"Porsche","model":"Protect Cayenne"}')->>'id')::uuid;
  perform t.put('veh', veh::text);
  e := t.evidence('https://zorb.example/product/cayenne-lift/', 'Zorblax Cayenne Lowering Links $209.99');
  a := (pi_ingest_competitor(jsonb_build_object('name', 'Zorblax Cayenne Lowering Links', 'manufacturer', 'Zorblax', 'url', 'https://zorb.example/product/cayenne-lift/', 'price', 209.99, 'currency', 'USD',
        'component', 'link_rod', 'applicability', 'ambiguous', 'basis', 'full_page', 'source_id', e->>'source_id', 'evidence_id', e->>'evidence_id'))->>'id')::uuid;
  perform t.put('a', a::text); perform t.put('a_ev', e->>'evidence_id'); perform t.put('a_src', e->>'source_id');
  e := t.evidence('https://quen.example/parts/quennel-a8.html', 'Quennel A8 D4 Lowering Links 69.98');
  b := (pi_ingest_competitor(jsonb_build_object('name', 'Quennel A8 D4 Lowering Links', 'manufacturer', 'Quennel Motorsport', 'part_number', 'QN-0151', 'url', 'https://quen.example/suspension/a8-links', 'price', 69.98, 'currency', 'GBP',
        'component', 'link_rod', 'applicability', 'family_only', 'basis', 'full_page', 'source_id', e->>'source_id', 'evidence_id', e->>'evidence_id', 'vehicle_ids', jsonb_build_array(veh)))->>'id')::uuid;
  perform t.put('b', b::text); perform t.put('b_ev', e->>'evidence_id');
  e := t.evidence('https://plain.example/u', 'Unrelated Touareg Links');
  u := (pi_ingest_competitor(jsonb_build_object('name', 'Unrelated Touareg Links', 'url', 'https://plain.example/u', 'price', 50, 'currency', 'EUR', 'component', 'link_rod', 'basis', 'full_page',
        'source_id', e->>'source_id', 'evidence_id', e->>'evidence_id', 'vehicle_ids', jsonb_build_array(veh)))->>'id')::uuid;
  perform t.put('u', u::text); perform t.put('u_ev', e->>'evidence_id');

  -- register the corrections the way the sandbox did
  perform t.be('owner', null);
  note := (pi_ingest_evidence(jsonb_build_object('source_id', t.id('a_src'), 'evidence_type', 'manual_note', 'confidence', 0, 'claim', 'CORRECTION ' || a,
            'extracted', jsonb_build_object('correction_of', a, 'previous', (select to_jsonb(p) from pi_competitor_products p where id = a))))->>'id')::uuid;
  update pi_competitor_products set price = null, currency = null, price_observed_at = null, component = 'unknown' where id = a;
  insert into pi_competitor_disputes (competitor_product_id, correction_evidence_id, historical_evidence_id, original_source_id, reason) values (a, note, t.id('a_ev'), t.id('a_src'), 'price_other_product');
  perform t.put('dis', (select id::text from pi_competitor_disputes where competitor_product_id = a)); perform t.put('note', note::text);
  note := (pi_ingest_evidence(jsonb_build_object('evidence_type', 'manual_note', 'confidence', 0, 'claim', 'CORRECTION ' || b, 'extracted', jsonb_build_object('correction_of', b)))->>'id')::uuid;
  insert into pi_competitor_fit_locks (competitor_product_id, correction_evidence_id, max_applicability) values (b, note, 'family_only');
  perform t.put('lock', (select id::text from pi_competitor_fit_locks where competitor_product_id = b));
  perform t.eq((select count(*)::text from pi_competitor_identities where competitor_product_id = b and kind = 'url'), '2', 'both addresses of the held record are registered');
  perform t.eq((select string_agg(value, ',' order by value) from pi_competitor_identities where competitor_product_id = a and kind = 'name'), 'cayenne', 'the distinctive name words are registered');
end $$;

-- ===== roles, approval functions, self-assignment, alternate RPCs =====
do $$
declare admin text := '00000000-0000-0000-0000-0000000000a1'; listed text := '00000000-0000-0000-0000-0000000000a2'; staff text := '00000000-0000-0000-0000-0000000000a3'; nobody text := '00000000-0000-0000-0000-0000000000a4';
  f text; who record; calls text[];
begin
  calls := array[format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', t.id('dis'), 'evidence_id', t.id('a_ev'), 'component', 'link_rod', 'note', 'checked the page by hand')),
                 format('select pi_release_fit_lock(%L)', jsonb_build_object('lock_id', t.id('lock'), 'evidence_id', t.id('b_ev'), 'note', 'checked the page by hand')),
                 format('select pi_review_competitor_hold(%L)', jsonb_build_object('hold_id', t.id('a'), 'decision', 'distinct', 'note', 'checked the page by hand'))];
  foreach f in array calls loop
    perform t.be('anon', null);          perform t.refused(f, 'permission denied for function', 'anonymous: ' || left(f, 40));
    perform t.be('service_role', null);  perform t.refused(f, 'permission denied for function', 'research role: ' || left(f, 40));
    perform t.be('authenticated', null); perform t.denied(f, 'PI_REVIEWER', 'session with no user: ' || left(f, 40));
    perform t.be('authenticated', nobody); perform t.denied(f, 'PI_REVIEWER', 'signed-in non-admin: ' || left(f, 40));
    perform t.be('authenticated', staff);  perform t.denied(f, 'PI_REVIEWER', 'staff: ' || left(f, 40));
    perform t.be('authenticated', admin);  perform t.denied(f, 'PI_REVIEWER', 'admin who is not a listed approver: ' || left(f, 40));
  end loop;
  perform t.be('authenticated', admin);
  perform t.refused(format('insert into pi_competitor_reviewers (user_id) values (%L)', admin), 'permission denied for table pi_competitor_reviewers', 'an admin cannot list themselves as approver');
  perform t.refused(format('update profiles set role = ''admin'' where id = %L', staff), 'permission denied for table profiles', 'no self-assigned admin role through the app');
  perform t.be('service_role', null);
  perform t.refused(format('insert into pi_competitor_reviewers (user_id) values (%L)', admin), 'permission denied for table pi_competitor_reviewers', 'research cannot add an approver');
  foreach f in array array['select pi_ingest_competitor(''{"name":"x"}'')', 'select pi_ingest_evidence(''{"claim":"x","evidence_type":"retailer","confidence":1}'')',
      format('select pi_register_protected(%L)', t.id('u')), format('select pi_release_evidence(%L, %L, now())', t.id('a'), t.id('a_ev')), 'select pi_require_reviewer()'] loop
    perform t.be('anon', null);            perform t.refused(f, 'permission denied for function', 'anonymous RPC: ' || left(f, 34));
    perform t.be('authenticated', listed); perform t.refused(f, 'permission denied for function', 'signed-in RPC: ' || left(f, 34));
    if f !~ 'pi_ingest' then perform t.be('service_role', null); perform t.refused(f, 'permission denied for function', 'research RPC: ' || left(f, 34)); end if;
  end loop;
  perform t.be('anon', null);
  perform t.refused(format('update pi_competitor_products set price = 1 where id = %L', t.id('a')), 'permission denied for table', 'anonymous cannot update a record');
  perform t.refused(format('delete from pi_competitor_price_history where competitor_product_id = %L', t.id('a')), 'permission denied for table', 'anonymous cannot delete history');
end $$;

-- ===== direct database changes to protected records, links, history and evidence =====
do $$
declare listed text := '00000000-0000-0000-0000-0000000000a2'; staff text := '00000000-0000-0000-0000-0000000000a3';
  a uuid := t.id('a'); b uuid := t.id('b'); u uuid := t.id('u'); veh uuid := t.id('veh'); veh2 uuid; k text; rec text; hist text; link text; ev text; blocked bigint;
begin
  perform t.be('service_role', null); veh2 := (pi_ingest_vehicle('{"make":"Audi","model":"Protect A8"}')->>'id')::uuid;
  rec := format('select to_jsonb(p)::text from pi_competitor_products p where id = %L', b);
  perform t.be('authenticated', listed);
  foreach k in array array['name = ''Renamed''', 'url = ''https://moved.example/x''', 'part_number = ''OTHER-1''', 'manufacturer_id = null', 'our_product_id = gen_random_uuid()', 'price = 1', 'currency = ''USD''', 'applicability = ''confirmed''', 'claimed_fitment = ''All''', 'evidence_id = null', 'basis = ''url_only'''] loop
    perform t.refused(format('update pi_competitor_products set %s where id = %L', k, a), 'PI_PROTECTED', 'admin, disputed record: ' || k);
    perform t.refused(format('update pi_competitor_products set %s where id = %L', k, b), 'PI_PROTECTED', 'admin, fit-held record: ' || k);
  end loop;
  perform t.refused(format('delete from pi_competitor_products where id = %L', a), 'PI_PROTECTED', 'admin cannot delete a disputed record');
  perform t.refused(format('delete from pi_competitor_products where id = %L', b), 'PI_PROTECTED', 'admin cannot delete a held record');
  perform t.refused(format('update pi_competitor_products set url = ''https://quen.example/suspension/a8-links?variant=9'' where id = %L', u), 'PI_HELD', 'another record cannot take a protected identity');
  perform t.refused('insert into pi_competitor_products (name, url) values (''Zorblax Cayenne Links'', ''https://zorb.example/p/2'')', 'PI_HELD', 'admin cannot insert a duplicate directly');
  perform t.be('authenticated', staff);
  perform t.unchanged(format('update pi_competitor_products set price = 1 where id = %L', b), rec, 'staff cannot change a record');

  -- vehicle links
  link := format('select jsonb_agg(to_jsonb(l) order by vehicle_id, competitor_product_id)::text from pi_competitor_applications l where competitor_product_id in (%L, %L, %L)', a, b, u);
  perform t.be('authenticated', listed);
  perform t.refused(format('insert into pi_competitor_applications values (%L, %L)', a, veh), 'PI_LINKS', 'admin cannot link a disputed record');
  perform t.refused(format('insert into pi_competitor_applications values (%L, %L)', b, veh2), 'PI_LINKS', 'admin cannot link a fit-held record');
  perform t.refused(format('delete from pi_competitor_applications where competitor_product_id = %L', b), 'PI_LINKS', 'admin cannot remove its link');
  perform t.refused(format('update pi_competitor_applications set competitor_product_id = %L where competitor_product_id = %L', a, u), 'PI_LINKS', 'a link cannot be moved onto a protected record');
  perform t.refused(format('update pi_competitor_applications set competitor_product_id = %L, vehicle_id = %L where competitor_product_id = %L', u, veh2, b), 'PI_LINKS', 'a link cannot be moved off a held record');
  perform t.be('service_role', null);
  perform t.unchanged(format('insert into pi_competitor_applications values (%L, %L)', b, veh2), link, 'research direct link insert is ignored');
  perform t.unchanged(format('select pi_ingest_competitor(%L)', jsonb_build_object('name', 'Quennel A8 D4 Lowering Links', 'url', 'https://quen.example/suspension/a8-links', 'applicability', 'confirmed', 'basis', 'full_page', 'vehicle_ids', jsonb_build_array(veh2))), link, 'research ingest cannot add a vehicle to a held record');
  perform t.unchanged(format('select pi_ingest_competitor(%L)', jsonb_build_object('name', 'Zorblax Cayenne Lowering Links', 'url', 'https://zorb.example/product/cayenne-lift/', 'component', 'link_rod', 'price', 209.99, 'currency', 'USD', 'applicability', 'confirmed', 'basis', 'full_page', 'evidence_id', t.id('a_ev'), 'vehicle_ids', jsonb_build_array(veh))),
    format('select concat_ws(''|'', component, price, currency, applicability, claimed_fitment, (select count(*) from pi_competitor_applications x where x.competitor_product_id = p.id), (select count(*) from pi_competitor_price_history h where h.competitor_product_id = p.id)) from pi_competitor_products p where id = %L', a), 'research cannot restore anything on the disputed record');

  -- price history
  hist := format('select jsonb_agg(to_jsonb(h) order by id)::text from pi_competitor_price_history h where competitor_product_id in (%L, %L, %L)', a, b, u);
  perform t.be('authenticated', listed);
  perform t.refused(format('insert into pi_competitor_price_history (competitor_product_id, price, currency) values (%L, 1, ''USD'')', a), 'PI_HISTORY', 'admin cannot add history to a disputed record');
  perform t.refused(format('insert into pi_competitor_price_history (competitor_product_id, price, currency) values (%L, 1, ''USD'')', b), 'PI_HISTORY', 'admin cannot add history to a held record');
  perform t.refused(format('update pi_competitor_price_history set price = 1 where competitor_product_id = %L', b), 'PI_HISTORY', 'admin cannot rewrite history');
  perform t.refused(format('delete from pi_competitor_price_history where competitor_product_id = %L', a), 'PI_HISTORY', 'admin cannot delete history');
  perform t.refused(format('update pi_competitor_price_history set competitor_product_id = %L where competitor_product_id = %L', a, u), 'PI_HISTORY', 'history cannot be moved onto a protected record');
  perform t.refused(format('update pi_competitor_price_history set competitor_product_id = %L where competitor_product_id = %L', u, b), 'PI_HISTORY', 'history cannot be moved off a protected record');
  perform t.be('service_role', null);
  perform t.unchanged(format('insert into pi_competitor_price_history (competitor_product_id, price, currency) values (%L, 1, ''USD'')', a), hist, 'research cannot add history to a disputed record');
  perform t.unchanged(format('update pi_competitor_price_history set price = 1 where competitor_product_id = %L', b), hist, 'research cannot rewrite history');
  perform t.refused(format('delete from pi_competitor_price_history where competitor_product_id = %L', b), 'PI_HISTORY', 'research cannot delete history');

  -- evidence, notes, sources
  ev := format('select jsonb_agg(to_jsonb(e) order by id)::text from pi_evidence e where id in (%L, %L, %L)', t.id('a_ev'), t.id('b_ev'), t.id('note'));
  perform t.be('authenticated', listed);
  perform t.refused(format('update pi_evidence set quote = ''x'' where id = %L', t.id('a_ev')), 'PI_EVIDENCE', 'admin cannot rewrite original evidence');
  perform t.refused(format('update pi_evidence set extracted = ''{}'' where id = %L', t.id('b_ev')), 'PI_EVIDENCE', 'admin cannot rewrite held-record evidence');
  perform t.refused(format('delete from pi_evidence where id = %L', t.id('b_ev')), 'PI_EVIDENCE', 'admin cannot delete it');
  perform t.refused(format('update pi_evidence set claim = ''x'' where id = %L', t.id('note')), 'PI_NOTE', 'admin cannot edit a correction note');
  perform t.refused(format('delete from pi_evidence where id = %L', t.id('note')), 'PI_NOTE', 'admin cannot delete a correction note');
  perform t.refused('insert into pi_evidence (evidence_type, claim, extracted, confidence) values (''manual_note'', ''forged'', ''{"correction_of":"x"}'', 0)', 'PI_NOTE', 'admin cannot forge a correction note');
  perform t.refused(format('update pi_evidence set claim = ''x'' where id = %L', t.id('u_ev')), 'PI_EVIDENCE', 'research evidence of any record cannot be hand-edited');
  perform t.refused(format('update pi_sources set url = ''https://elsewhere.example/'' where id = %L', t.id('a_src')), 'PI_SOURCE', 'admin cannot change a kept source address');
  perform t.be('service_role', null);
  perform t.refused(format('update pi_evidence set quote = ''x'' where id = %L', t.id('b_ev')), 'PI_EVIDENCE', 'research cannot overwrite kept evidence directly');
  perform t.unchanged(format('select t.evidence(%L, %L, %L)', 'https://quen.example/parts/quennel-a8.html', 'Quennel A8 D4 Lowering Links 69.98', '{"identity":"rejected"}'), ev, 'a re-run does not overwrite kept evidence');
  perform t.be('owner', null);
  perform t.eq((select count(*)::text from pi_evidence where claim like 'competitor listing: Quennel A8 D4 Lowering Links 69.98%'), '2', 'the new observation is a separate row');
  perform t.eq((select (count(*) > 0)::text from pi_competitor_blocked), 'true', 'blocked research attempts are logged');

  -- truncate: not granted; and stopped by triggers even if it were
  perform t.be('service_role', null);
  perform t.refused('truncate pi_competitor_price_history', 'permission denied', 'truncate is not granted');
  perform t.be('owner', null); grant truncate on all tables in schema public to service_role; perform t.be('service_role', null);
  perform t.refused('truncate pi_evidence cascade', 'PI_|append-only|cannot', 'truncate of evidence is stopped by trigger');
  perform t.refused('truncate pi_competitor_price_history', 'PI_|append-only|cannot', 'truncate of price history is stopped by trigger');
  perform t.refused('truncate pi_competitor_products cascade', 'PI_|append-only|cannot', 'truncate of records is stopped by trigger');
  perform t.be('owner', null); revoke truncate on all tables in schema public from service_role;
end $$;

-- ===== duplicates, classification, currency =====
do $$
declare listed text := '00000000-0000-0000-0000-0000000000a2'; n text; r jsonb; x record; e jsonb; id_ uuid; k text; t_ text;
begin
  perform t.be('owner', null); select count(*)::text into n from pi_competitor_products;
  perform t.be('service_role', null);
  for x in select * from (values
      ('other address, same site, no part number', 'Zorblax Cayenne Links', 'Zorblax', null, 'https://zorb.example/shop/cayenne-new'),
      ('tracking variant of the known address', 'Anything', null, null, 'https://www.zorb.example/product/cayenne-lift/?variant=22&utm_source=a'),
      ('maker spelled differently on another site', 'Zorblax Lowering Kit for Cayenne', 'ZORBLAX Inc.', null, 'https://reseller.example/z'),
      ('second known source address', 'Something else', null, null, 'https://quen.example/parts/quennel-a8.html'),
      ('known part number, other site and spelling', 'Lowering kit', 'QuennelMotorsports', 'qn0151', 'https://reseller.example/q'),
      ('same maker, part number missing', 'A8 D4 adjustable links', 'Quennel Motorsports', null, 'https://reseller.example/q2')) v(label, name, maker, pn, url) loop
    r := pi_ingest_competitor(jsonb_build_object('name', x.name, 'job_id', t.id('job'), 'manufacturer', x.maker, 'part_number', x.pn, 'url', x.url, 'price', 10, 'currency', 'USD', 'basis', 'full_page'));
    perform t.eq(r->>'held', 'true', 'held for review: ' || x.label);
  end loop;
  r := pi_ingest_competitor('{"name":"Zorblax Cayenne Links","manufacturer":"Zorblax","url":"https://zorb.example/shop/cayenne-new","basis":"full_page"}');
  perform t.be('owner', null);
  perform t.eq((select count(*)::text from pi_competitor_products), n, 'nothing was saved or merged');
  perform t.eq((select count(*)::text from pi_competitor_holds), '6', 'a repeat does not add a second hold');
  perform t.eq((select string_agg(review_status || ':' || sightings, ',') from pi_competitor_hold_queue where original_url like '%cayenne-new'), 'pending:2', 'every sighting of a held listing is kept, pending review');
  perform t.eq((select bool_and(job_id is not null and original_url is not null and confidence in ('certain', 'probable', 'possible'))::text from pi_competitor_holds), 'true', 'holds keep the original address, confidence and research job');
  perform t.be('service_role', null);
  foreach n in array array['Zorblax Cayenne Strut Brace', 'Zorblax Macan Lowering Links', 'Zorblax Cayenne Floor Mats', 'Zorblax Golf Coilovers'] loop
    r := pi_ingest_competitor(jsonb_build_object('name', n, 'manufacturer', 'Zorblax', 'url', 'https://zorb.example/x/' || md5(n), 'basis', 'full_page'));
    perform t.eq(coalesce(r->>'held', 'false'), 'false', 'same maker and website, different product, not held: ' || n);
  end loop;
  perform t.be('owner', null);
  select count(*)::text into n from pi_competitor_products;
  perform t.put('h_sim', (select id::text from pi_competitor_holds where url_key like '%cayenne-new'));
  perform t.put('h_url', (select id::text from pi_competitor_holds where match_reason = 'known address' limit 1));
  perform t.be('service_role', null);
  r := pi_ingest_competitor('{"name":"Zorblax Golf Exhaust","manufacturer":"Zorblax","url":"https://zorb.example/golf","basis":"full_page"}');
  perform t.eq(coalesce(r->>'held', 'false'), 'false', 'an unrelated product of the same maker is not held');
  perform t.be('authenticated', listed);
  perform t.denied(format('select pi_review_competitor_hold(%L)', jsonb_build_object('hold_id', t.id('h_url'), 'decision', 'distinct', 'note', 'looks like another product')), 'PI_PROOF', 'a known address cannot be declared distinct');
  perform t.denied(format('select pi_review_competitor_hold(%L)', jsonb_build_object('hold_id', t.id('h_sim'), 'decision', 'distinct', 'note', E' \n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n ')), 'PI_REASON', 'a newline-only reason is refused');
  perform pi_review_competitor_hold(jsonb_build_object('hold_id', t.id('h_sim'), 'decision', 'distinct', 'note', 'different kit with sensors included'));
  perform t.be('service_role', null);
  r := pi_ingest_competitor('{"name":"Zorblax Cayenne Links","manufacturer":"Zorblax","url":"https://zorb.example/shop/cayenne-new","basis":"full_page"}');
  perform t.eq(coalesce(r->>'held', 'false'), 'false', 'after review it is saved as its own record');

  -- classification needs a verified identity
  e := t.evidence('https://cls.example/1', 'Class Test Macan Links', '{"identity":"rejected"}');
  foreach t_ in array array['link_rod', 'sensor_with_link', 'sensor_only'] loop
    perform t.be('service_role', null);
    r := pi_ingest_competitor(jsonb_build_object('name', 'Class Test ' || t_, 'url', 'https://cls.example/' || t_, 'component', t_, 'basis', 'full_page', 'evidence_id', e->>'evidence_id'));
    perform pi_ingest_competitor(jsonb_build_object('name', 'Class Test ' || t_, 'url', 'https://cls.example/' || t_, 'component', t_, 'basis', 'full_page', 'evidence_id', e->>'evidence_id'));
    perform t.be('owner', null);
    perform t.eq((select component from pi_competitor_products where id = (r->>'id')::uuid), 'unknown', 'rejected identity stays unknown: ' || t_);
    perform t.be('authenticated', listed);
    perform t.refused(format('update pi_competitor_products set component = %L where id = %L', t_, r->>'id'), 'PI_IDENTITY', 'admin cannot set ' || t_ || ' by hand');
    perform t.be('service_role', null);
    perform t.unchanged(format('update pi_competitor_products set component = %L where id = %L', t_, r->>'id'), format('select component from pi_competitor_products where id = %L', r->>'id'), 'research cannot force ' || t_);
  end loop;
  perform t.be('service_role', null);
  e := t.evidence('https://cls.example/link_rod', 'Class Test link_rod');
  r := pi_ingest_competitor(jsonb_build_object('name', 'Class Test link_rod', 'url', 'https://cls.example/link_rod', 'component', 'link_rod', 'basis', 'full_page', 'evidence_id', e->>'evidence_id'));
  perform t.be('owner', null);
  perform t.eq((select component from pi_competitor_products where id = (r->>'id')::uuid), 'link_rod', 'a verified identity on a full page classifies');

  -- currency
  foreach k in array array['', '   ', 'XXXX', 'ABC', 'US', '$'] loop
    perform t.be('service_role', null);
    r := pi_ingest_competitor(jsonb_build_object('name', 'Cur ' || md5(k), 'url', 'https://cur.example/' || md5(k), 'price', 10, 'currency', k, 'basis', 'full_page'));
    perform t.be('owner', null);
    perform t.eq((select coalesce(price::text, 'none') || '/' || coalesce(currency, 'none') from pi_competitor_products where id = (r->>'id')::uuid), 'none/none', 'no price for currency "' || k || '"');
  end loop;
  perform t.be('service_role', null);
  r := pi_ingest_competitor('{"name":"Cur none","url":"https://cur.example/none","price":10,"basis":"full_page"}');
  r := pi_ingest_competitor('{"name":"Cur ok","url":"https://cur.example/ok","price":10,"currency":"gbp","basis":"full_page"}');
  perform t.be('owner', null);
  perform t.eq((select string_agg(coalesce(price::text, 'none') || coalesce(currency, ''), ',' order by name) from pi_competitor_products where name in ('Cur none', 'Cur ok')), 'none,10.00GBP', 'missing currency saves no price; a valid one is upper-cased');
  perform t.put('cur_ok', r->>'id');
  perform t.be('authenticated', listed);
  perform t.refused(format('update pi_competitor_products set currency = ''ABC'' where id = %L', t.id('cur_ok')), 'pi_competitor_currency_ck', 'database refuses an unknown code');
  perform t.refused(format('update pi_competitor_products set currency = null where id = %L', t.id('cur_ok')), 'pi_competitor_price_currency_ck', 'database refuses a price without a currency');
  perform t.refused(format('insert into pi_competitor_price_history (competitor_product_id, price, currency) values (%L, 1, ''usd'')', t.id('cur_ok')), 'pi_history_currency_ck', 'history refuses an invalid code');
end $$;

-- ===== release: a new transaction, so new evidence is newer than the protection =====
do $$
declare admin text := '00000000-0000-0000-0000-0000000000a1'; listed text := '00000000-0000-0000-0000-0000000000a2'; a uuid := t.id('a'); b uuid := t.id('b'); body text := 'Zorblax Cayenne Lowering Links, an adjustable rod';
  x record; e jsonb; bad uuid; good uuid; fit_bad uuid; fit_good uuid; r jsonb;
begin
  perform t.be('service_role', null);
  good := (t.evidence('https://independent.example/zorblax', body)->>'evidence_id')::uuid;
  create temp table proofs (label text, ev uuid, expect text) on commit drop;
  grant all on proofs to authenticated, service_role;
  insert into proofs values
    ('old evidence', t.id('a_ev'), 'PI_PROOF: (the evidence is older|the page was fetched before)'),
    ('same site', (t.evidence('https://zorb.example/other-page', body)->>'evidence_id')::uuid, 'PI_PROOF: the evidence is not from an independent site'),
    ('marketplace', (t.evidence('https://www.ebay.co.uk/itm/1', body)->>'evidence_id')::uuid, 'PI_PROOF: a marketplace'),
    ('not a full page', (t.evidence('https://snip.example/z', body, '{"basis":"search_snippet"}')->>'evidence_id')::uuid, 'PI_PROOF: the evidence was not read from a full page'),
    ('machine summary', (t.evidence('https://sum.example/z', body, '{"type":"ai_summary"}')->>'evidence_id')::uuid, 'PI_PROOF: the evidence was not read from a full page'),
    ('identity rejected', (t.evidence('https://rej.example/z', body, '{"identity":"rejected"}')->>'evidence_id')::uuid, 'PI_PROOF: the product identity'),
    ('unrelated product', (t.evidence('https://unrel.example/z', 'Some other Macan strut brace')->>'evidence_id')::uuid, 'PI_PROOF: the evidence does not name this product'),
    ('different type', (t.evidence('https://type.example/z', body, '{"component":"sensor_only"}')->>'evidence_id')::uuid, 'PI_PROOF: the evidence does not establish this type');
  perform t.be('authenticated', listed);
  insert into pi_evidence (evidence_type, claim, confidence, extracted) values ('manual_note', 'my own note ' || body, 100, '{"basis":"full_page","component":"link_rod","fields":{"identity":{"status":"verified"}}}') returning id into bad;
  insert into proofs values ('admin manual note', bad, 'PI_PROOF: the evidence was not collected by research');
  insert into pi_evidence (source_id, evidence_type, claim, confidence, extracted) values ((select source_id from pi_evidence where id = good), 'retailer', 'typed by hand ' || body, 100, '{"basis":"full_page","component":"link_rod","fields":{"identity":{"status":"verified"}}}') returning id into bad;
  insert into proofs values ('admin-inserted page record', bad, 'PI_PROOF: the evidence was not collected by research');
  for x in select * from proofs loop
    perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', t.id('dis'), 'evidence_id', x.ev, 'component', 'link_rod', 'note', 'checked the page by hand')), x.expect, 'release refused: ' || x.label);
  end loop;
  perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', t.id('dis'), 'evidence_id', good, 'component', 'link_rod', 'note', E'\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n')), 'PI_REASON', 'newline-only reason');
  perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', t.id('dis'), 'evidence_id', good, 'component', 'link_rod', 'note', 'aaaaaaaaaaaaaaaaaaaaaaaa')), 'PI_REASON', 'filler reason');
  perform pi_resolve_competitor_dispute(jsonb_build_object('dispute_id', t.id('dis'), 'evidence_id', good, 'component', 'link_rod', 'note', 'independent shop page shows the rod'));
  perform t.be('owner', null);
  perform t.eq((select concat_ws('|', component, coalesce(price::text, 'none')) from pi_competitor_products where id = a), 'link_rod|none', 'authorised release sets the type and leaves the withdrawn price out');
  perform t.eq((select concat_ws('|', reviewer_id, note, evidence_id, (evidence_snapshot->>'source_url'), (created_at is not null)::text) from pi_competitor_reviews), concat_ws('|', listed, 'independent shop page shows the rod', good, 'https://independent.example/zorblax', 'true'), 'who, why, when and what evidence are recorded');
  perform t.eq((select (count(*) > 0)::text from pi_competitor_audit where user_id = listed::uuid and table_name = 'pi_competitor_products' and new_row->>'component' = 'link_rod'), 'true', 'the change is in the audit log');
  perform t.be('authenticated', listed);
  perform t.refused('delete from pi_competitor_audit', 'permission denied', 'the audit log cannot be deleted');
  perform t.refused(format('update pi_competitor_reviews set note = ''x'' where dispute_id = %L', t.id('dis')), 'permission denied', 'the review cannot be edited');
  perform t.refused(format('delete from pi_evidence where id = %L', good), 'PI_EVIDENCE', 'supporting evidence is now kept');
  perform t.be('service_role', null);
  perform t.unchanged(format('select pi_ingest_competitor(%L)', jsonb_build_object('name', 'Zorblax Cayenne Lowering Links', 'url', 'https://zorb.example/product/cayenne-lift/', 'price', 209.99, 'currency', 'USD', 'basis', 'full_page')),
    format('select coalesce(price::text, ''none'') from pi_competitor_products where id = %L', a), 'even after release the withdrawn price does not return');

  -- fit release
  fit_bad := (t.evidence('https://fit1.example/q', 'Quennel A8 D4 links')->>'evidence_id')::uuid;
  fit_good := (t.evidence('https://fit2.example/q', 'Quennel A8 D4 links fits 2011 to 2018', '{"fitment":{"status":"verified","level":"confirmed"}}')->>'evidence_id')::uuid;
  perform t.be('authenticated', listed);
  perform t.denied(format('select pi_release_fit_lock(%L)', jsonb_build_object('lock_id', t.id('lock'), 'evidence_id', fit_bad, 'note', 'checked the model years')), 'PI_PROOF: the evidence does not confirm the fitment', 'release without confirmed fitment');
  perform pi_release_fit_lock(jsonb_build_object('lock_id', t.id('lock'), 'evidence_id', fit_good, 'note', 'shop page lists these model years'));
  perform t.be('service_role', null);
  perform pi_ingest_competitor(jsonb_build_object('name', 'Quennel A8 D4 Lowering Links', 'url', 'https://quen.example/suspension/a8-links', 'applicability', 'confirmed', 'basis', 'full_page'));
  perform t.be('owner', null);
  perform t.eq((select applicability from pi_competitor_products where id = b), 'confirmed', 'after an authorised release research can raise the fit');
  perform t.eq((select (evidence_id = fit_good and evidence_snapshot is not null and reviewer_id = listed::uuid)::text from pi_competitor_fit_releases), 'true', 'the release records approver and evidence');
  raise notice 'ALL PROTECTION TESTS PASSED';
end $$;

-- ===== provenance: page-fetch record, alteration, fabrication; relationships =====
do $$
declare listed text := '00000000-0000-0000-0000-0000000000a2'; b uuid := t.id('b'); e jsonb; c uuid; note uuid; dis uuid; ev uuid; body text := 'Provtest Cayenne Lowering Links adjustable rod'; base jsonb;
begin
  perform t.step();
  perform t.be('service_role', null);
  e := t.evidence('https://prov.example/own', body);
  c := (pi_ingest_competitor(jsonb_build_object('name', 'Provtest Cayenne Lowering Links', 'url', 'https://prov.example/own', 'component', 'link_rod', 'basis', 'full_page', 'source_id', e->>'source_id', 'evidence_id', e->>'evidence_id'))->>'id')::uuid;
  perform t.put('c', c::text);
  perform t.be('owner', null);
  note := (pi_ingest_evidence(jsonb_build_object('evidence_type', 'manual_note', 'confidence', 0, 'claim', 'CORRECTION ' || c, 'extracted', jsonb_build_object('correction_of', c)))->>'id')::uuid;
  insert into pi_competitor_disputes (competitor_product_id, correction_evidence_id, historical_evidence_id, original_source_id, reason) values (c, note, (e->>'evidence_id')::uuid, (e->>'source_id')::uuid, 'price_other_product') returning id into dis;
  perform t.put('dis2', dis::text);
  -- an old fetch, dated before the dispute
  perform t.be('service_role', null);
  e := t.evidence('https://old.example/p', body);
  perform t.be('owner', null);
  alter table pi_page_fetches disable trigger user;
  update pi_page_fetches set retrieved_at = now() - interval '1 day' where url = 'https://old.example/p';
  alter table pi_page_fetches enable trigger user;
  perform t.put('p_old', e->>'evidence_id');
end $$;
do $$
declare listed text := '00000000-0000-0000-0000-0000000000a2'; c uuid := t.id('c'); body text := 'Provtest Cayenne Lowering Links adjustable rod'; x record; ev uuid;
begin
  perform t.step();
  create temp table prov (label text, ev uuid, expect text) on commit drop; grant all on prov to authenticated, service_role;
  perform t.be('service_role', null);
  insert into prov values
    ('no page-fetch record', (t.evidence('https://nofetch.example/p', body, '{"fetch":"no"}')->>'evidence_id')::uuid, 'PI_PROOF: there is no page-fetch record'),
    ('quotation not in the fetched page', (t.evidence('https://quote.example/p', body, '{"page":"a page about floor mats"}')->>'evidence_id')::uuid, 'PI_PROOF: the quotation is not in the fetched page'),
    ('page fetched before the dispute', t.id('p_old'), 'PI_PROOF: the (page was fetched before|evidence is older)');
  ev := (t.evidence('https://alter.example/p', body)->>'evidence_id')::uuid;
  perform t.be('owner', null);
  update pi_evidence set quote = 'Provtest Cayenne Lowering Links' where id = ev;
  insert into prov values ('altered after capture (by the database owner)', ev, 'PI_PROOF: the evidence was altered');
  perform t.be('authenticated', listed);
  for x in select * from prov loop
    perform t.denied(format('select pi_resolve_competitor_dispute(%L)', jsonb_build_object('dispute_id', t.id('dis2'), 'evidence_id', x.ev, 'component', 'link_rod', 'note', 'checked the page by hand')), x.expect, 'release refused: ' || x.label);
  end loop;
  -- fabrication paths
  perform t.refused('select pi_record_fetch(''{}'')', 'permission denied for function', 'an admin cannot record a page fetch');
  perform t.refused('insert into pi_page_fetches (job_id, step_id, project_id, url, http_status, page_text) values (gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), ''x'', 200, ''x'')', 'permission denied for table', 'an admin cannot insert a page fetch');
  perform t.be('service_role', null);
  perform t.refused('insert into pi_page_fetches (job_id, step_id, project_id, url, http_status, page_text) values (gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), ''x'', 200, ''x'')', 'permission denied for table', 'the research key cannot insert a page fetch directly');
  perform t.refused('insert into pi_engine_evidence (evidence_id, content_hash) values (gen_random_uuid(), ''x'')', 'permission denied for table', 'the research key cannot mark evidence directly');
  perform t.refused(format('select pi_record_fetch(%L)', jsonb_build_object('step_id', gen_random_uuid(), 'url', 'https://x.example', 'http_status', 200, 'page_text', 'x')), 'PI_FETCH: no running', 'no fetch record outside a running step');
  perform t.refused(format('select pi_record_fetch(%L)', jsonb_build_object('step_id', t.id('step'), 'url', 'https://x.example', 'http_status', 403, 'page_text', 'blocked')), 'PI_FETCH: no page', 'a blocked page is not a fetch');

  -- relationships
  perform t.unchanged(format('select pi_ingest_competitor(%L)', jsonb_build_object('name', 'Quennel A8 D4 Lowering Links', 'url', 'https://quen.example/suspension/a8-links', 'basis', 'full_page', 'evidence_id', t.id('u_ev'))),
    format('select evidence_id::text || source_id::text from pi_competitor_products where id = %L', t.id('b')), 'research cannot replace the original evidence of a held record');
  perform t.be('authenticated', listed);
  perform t.refused(format('update pi_competitor_products set evidence_id = %L where id = %L', t.id('u_ev'), t.id('b')), 'PI_PROTECTED', 'admin cannot reassign the evidence of a held record');
  perform t.refused(format('update pi_competitor_products set source_id = null where id = %L', t.id('b')), 'PI_PROTECTED', 'admin cannot detach its source');
  perform t.refused(format('delete from pi_sources where id = %L', t.id('a_src')), 'PI_RELATION|violates foreign key', 'a kept source cannot be deleted');
  perform t.refused(format('delete from pi_manufacturers where id = (select manufacturer_id from pi_competitor_products where id = %L)', t.id('b')), 'PI_RELATION', 'the maker of a protected record cannot be deleted');
  perform t.be('owner', null);
  perform t.refused(format('delete from pi_sources where id = %L', t.id('a_src')), 'PI_RELATION|violates foreign key', 'not even the database owner deletes a kept source');
  perform t.eq((select count(*)::text from pi_evidence where extracted->>'correction_of' = t.id('a')::text), '1', 'the correction note is still attached');

  -- trust boundary, stated honestly: a key holder with a running step CAN make evidence that passes
  perform t.be('service_role', null);
  ev := (t.evidence('https://made-up.example/p', body)->>'evidence_id')::uuid;
  perform t.be('authenticated', listed);
  perform t.eq(pi_resolve_competitor_dispute(jsonb_build_object('dispute_id', t.id('dis2'), 'evidence_id', ev, 'component', 'link_rod', 'note', 'documents the known limit'))->>'ok', 'true', 'KNOWN LIMIT: fabrication with the research key is not detectable in the database');
  perform t.be('owner', null);
  raise notice 'ALL PROVENANCE TESTS PASSED';
end $$;

-- ===== corrections from the second review =====
-- the permissive staff rule the sandbox really has: any profile counts as staff
create or replace function pi_is_staff() returns boolean language sql stable security definer set search_path = public, pg_temp as
$$ select exists (select 1 from profiles p where p.id = auth.uid()) $$;
do $$
declare listed text := '00000000-0000-0000-0000-0000000000a2'; staff text := '00000000-0000-0000-0000-0000000000a3'; plain text := '00000000-0000-0000-0000-0000000000a5';
  a uuid := t.id('a'); b uuid := t.id('b'); u uuid := t.id('u'); u2 uuid; k text; tb text; n bigint; m bigint; before text; rec text; src uuid; ev uuid; e jsonb;
begin
  perform t.be('owner', null);
  insert into auth.users (id, email) values (plain::uuid, 'plain@example.test') on conflict do nothing;
  insert into profiles (id, role) values (plain::uuid, null) on conflict (id) do update set role = null;

  insert into pi_competitor_hold_decisions (hold_id, decision, note, reviewer_id) select h.id, 'same', 'seeded for the read test', listed::uuid from pi_competitor_holds h
    where not exists (select 1 from pi_competitor_hold_decisions d where d.hold_id = h.id) limit 1;
  -- restricted reading
  foreach tb in array array['pi_competitor_holds', 'pi_competitor_hold_sightings', 'pi_competitor_identities', 'pi_competitor_protected_evidence', 'pi_engine_evidence', 'pi_page_fetches',
      'pi_competitor_audit', 'pi_competitor_reviewers', 'pi_competitor_reviews', 'pi_competitor_fit_releases', 'pi_competitor_hold_decisions', 'pi_competitor_blocked', 'pi_competitor_hold_queue'] loop
    perform t.be('owner', null); execute format('select count(*) from %I', tb) into n;
    if n = 0 then raise exception 'TEST FAILED: % is empty, the read test would prove nothing', tb; end if;
    perform t.be('authenticated', plain); execute format('select count(*) from %I', tb) into m; perform t.eq(m::text, '0', 'ordinary signed-in user reads nothing from ' || tb);
    perform t.be('authenticated', staff); execute format('select count(*) from %I', tb) into m; perform t.eq(m::text, '0', 'staff read nothing from ' || tb);
    perform t.be('authenticated', listed); execute format('select count(*) from %I', tb) into m; perform t.eq(m::text, n::text, 'administrator reads ' || tb);
    perform t.be('anon', null); perform t.refused(format('select count(*) from %I', tb), 'permission denied', 'anonymous cannot read ' || tb);
  end loop;
  perform t.be('authenticated', staff); select count(*) into m from pi_competitor_dispute_status;
  perform t.be('owner', null); select count(*) into n from pi_competitor_reviews;
  perform t.eq(m::text, n::text, 'staff still learn which disputes are resolved');

  -- the evidence and source guards, direct and research paths
  select evidence_id into ev from pi_competitor_products where id = b; select source_id into src from pi_competitor_products where id = b;
  foreach k in array array['owner', 'authenticated', 'service_role'] loop
    perform t.be(k, case when k = 'authenticated' then listed end);
    perform t.refused(format('update pi_evidence set quote = ''x'' where id = %L', ev), 'PI_EVIDENCE', k || ': protected evidence update');
    perform t.refused(format('update pi_evidence set source_id = null where id = %L', ev), 'PI_EVIDENCE', k || ': protected evidence detach');
    perform t.refused(format('delete from pi_evidence where id = %L', ev), case when k = 'service_role' then 'PI_EVIDENCE|permission denied for table pi_evidence' else 'PI_EVIDENCE' end, k || ': protected evidence delete');
    perform t.refused(format('update pi_evidence set claim = ''x'' where id = %L', t.id('note')), 'PI_NOTE', k || ': correction note update');
    perform t.refused(format('update pi_sources set url = ''https://swap.example/x'' where id = %L', src), 'PI_SOURCE', k || ': source address change');
    perform t.refused(format('update pi_sources set domain = ''swap.example'' where id = %L', src), 'PI_SOURCE|generated', k || ': source domain change');
  end loop;

  -- comparison links
  perform t.be('service_role', null);
  e := t.evidence('https://plain.example/u2', 'Unrelated Macan strut'); u2 := (pi_ingest_competitor(jsonb_build_object('name', 'Unrelated Macan strut', 'url', 'https://plain.example/u2', 'basis', 'full_page'))->>'id')::uuid;
  perform t.be('owner', null);
  insert into pi_competitor_links (a_id, b_id, relation, basis) values (least(u, u2), greatest(u, u2), 'appears_similar', 'test') on conflict do nothing;
  alter table pi_competitor_links disable trigger pi_competitor_links_guard;
  insert into pi_competitor_links (a_id, b_id, relation, basis) values (least(b, u), greatest(b, u), 'appears_similar', 'test') on conflict do nothing;
  alter table pi_competitor_links enable trigger pi_competitor_links_guard;
  before := (select jsonb_agg(to_jsonb(l) order by a_id, b_id)::text from pi_competitor_links l);
  foreach k in array array['owner', 'authenticated'] loop
    perform t.be(k, case when k = 'authenticated' then listed end);
    perform t.refused(format('insert into pi_competitor_links (a_id, b_id, relation, basis) values (%L, %L, ''appears_similar'', ''test'')', least(a, u), greatest(a, u)), 'PI_LINKS', k || ': link insert onto a protected record');
    perform t.refused(format('update pi_competitor_links set basis = ''x'' where %L in (a_id, b_id)', b), 'PI_LINKS', k || ': link update');
    perform t.refused(format('delete from pi_competitor_links where %L in (a_id, b_id)', b), 'PI_LINKS', k || ': link delete');
    perform t.refused(format('update pi_competitor_links set a_id = %L, b_id = %L where a_id = %L and b_id = %L', least(a, u), greatest(a, u), least(u, u2), greatest(u, u2)), 'PI_LINKS', k || ': link moved onto a protected record');
    perform t.refused(format('update pi_competitor_links set a_id = %L, b_id = %L where %L in (a_id, b_id)', least(u, u2), greatest(u, u2), b), 'PI_LINKS', k || ': link moved away from a protected record');
  end loop;
  perform t.be('owner', null); select count(*) into n from pi_competitor_blocked where kind = 'pi_competitor_links';
  perform t.be('service_role', null);
  perform pi_ingest_competitor_link(jsonb_build_object('a_id', a, 'b_id', u, 'relation', 'appears_similar', 'basis', 'test'));
  update pi_competitor_links set basis = 'x' where b in (a_id, b_id);
  delete from pi_competitor_links where b in (a_id, b_id);
  perform t.be('owner', null); select count(*) into m from pi_competitor_blocked where kind = 'pi_competitor_links';
  perform t.eq((m - n)::text, '3', 'research link insert, update and delete are each logged');
  perform t.eq((select jsonb_agg(to_jsonb(l) order by a_id, b_id)::text from pi_competitor_links l), before, 'no comparison link changed');

  -- audit of signed-in changes to links, sources and evidence
  perform t.be('authenticated', listed);
  delete from pi_competitor_links where a_id = least(u, u2) and b_id = greatest(u, u2);
  insert into pi_competitor_links (a_id, b_id, relation, basis) values (least(u, u2), greatest(u, u2), 'appears_similar', 'test');
  update pi_sources set title = 'retitled' where url = 'https://plain.example/u2';
  perform t.be('owner', null);
  perform t.eq((select string_agg(table_name || ':' || action, ' ' order by table_name, action) from (select distinct table_name, action from pi_competitor_audit where table_name in ('pi_competitor_links', 'pi_sources')) q),
    'pi_competitor_links:DELETE pi_competitor_links:INSERT pi_sources:UPDATE', 'link and source changes by a signed-in user are audited');
end $$;

-- ===== an open dispute freezes every column against research =====
do $$
declare a uuid; e jsonb; note uuid; before jsonb; after jsonb; n bigint; col text; val text; cols text := '';
begin
  perform t.step();
  perform t.be('service_role', null);
  e := t.evidence('https://froz.example/p', 'Frozen Test Cayenne Lowering Links');
  a := (pi_ingest_competitor(jsonb_build_object('name', 'Frozen Test Cayenne Lowering Links', 'url', 'https://froz.example/p', 'basis', 'full_page', 'source_id', e->>'source_id', 'evidence_id', e->>'evidence_id'))->>'id')::uuid;
  perform t.be('owner', null);
  note := (pi_ingest_evidence(jsonb_build_object('evidence_type', 'manual_note', 'confidence', 0, 'claim', 'CORRECTION ' || a, 'extracted', jsonb_build_object('correction_of', a)))->>'id')::uuid;
  insert into pi_competitor_disputes (competitor_product_id, correction_evidence_id, historical_evidence_id, original_source_id, reason) values (a, note, (e->>'evidence_id')::uuid, (e->>'source_id')::uuid, 'other');
  select to_jsonb(p) - 'updated_at' into before from pi_competitor_products p where id = a;
  select count(*) into n from pi_competitor_blocked;
  perform t.be('service_role', null);
  for col, val in select * from (values ('materials', '''steel'''), ('construction', '''welded'''), ('included_hardware', '''bolts'''), ('availability', '''in stock'''), ('warranty', '''2 years'''),
      ('adjustability', '''yes'''), ('dimensions', '''{"length_mm": 10}'''), ('name', '''Other'''), ('component', '''sensor_only'''), ('created_at', 'now() - interval ''1 day''')) v loop
    execute format('update pi_competitor_products set %I = %s where id = %L', col, val, a);
  end loop;
  perform t.be('owner', null);
  select to_jsonb(p) - 'updated_at' into after from pi_competitor_products p where id = a;
  perform t.eq(after::text, before::text, 'no column of a disputed record changes');
  perform t.eq(((select count(*) from pi_competitor_blocked) - n)::text, '10', 'each of the ten attempts is logged');
  perform t.be('service_role', null);
  update pi_competitor_products set price = 5, currency = 'USD', price_observed_at = now() where id = t.id('u');
  raise notice 'ALL CORRECTION TESTS PASSED';
end $$;
