-- Stage 1 tests: constraints, evidence rules, RLS, ownership. Any failed expectation raises and stops the run.
drop schema if exists t cascade; create schema t; grant usage on schema t to public;

create function t.as_user(u uuid) returns void language plpgsql as $$ begin
  perform set_config('request.jwt.claim.sub', u::text, true); execute 'set local role authenticated'; end $$;
create function t.as_anon() returns void language plpgsql as $$ begin
  perform set_config('request.jwt.claim.sub', '', true); execute 'set local role anon'; end $$;
create function t.as_super() returns void language plpgsql as $$ begin execute 'reset role'; end $$;
-- expect the statement to fail (optionally with a given SQLSTATE)
create function t.fails(sql text, label text, code text default null) returns void language plpgsql as $$ begin
  begin execute sql; raise exception 'TEST FAILED (no error raised): %', label using errcode = 'TS001';
  exception when sqlstate 'TS001' then raise;
            when others then
              if code is not null and sqlstate <> code then raise exception 'TEST FAILED (wrong error % <> %: %): %', sqlstate, code, sqlerrm, label using errcode = 'TS001'; end if;
  end;
  raise notice 'PASS  %', label; end $$;
create function t.ok(sql text, label text) returns void language plpgsql as $$ begin
  begin execute sql; exception when others then raise exception 'TEST FAILED (%: %): %', sqlstate, sqlerrm, label using errcode = 'TS001'; end;
  raise notice 'PASS  %', label; end $$;
create function t.rows(sql text, want int, label text) returns void language plpgsql as $$ declare n int; begin
  execute sql; get diagnostics n = row_count;
  if n <> want then raise exception 'TEST FAILED (rows % <> %): %', n, want, label using errcode = 'TS001'; end if;
  raise notice 'PASS  %', label; end $$;
create function t.count(sql text, want bigint, label text) returns void language plpgsql as $$ declare n bigint; begin
  execute 'select count(*) from (' || sql || ') q' into n;
  if n <> want then raise exception 'TEST FAILED (count % <> %): %', n, want, label using errcode = 'TS001'; end if;
  raise notice 'PASS  %', label; end $$;
create function t.cat(s text) returns uuid language sql as $$ select id from pi_categories where slug = s $$;
create function t.imm() returns void language plpgsql as $$ begin execute 'set constraints all immediate'; end $$;

-- ===== fixtures (superuser) =====
insert into auth.users values
 ('00000000-0000-0000-0000-0000000000a1', 'admin@t'), ('00000000-0000-0000-0000-0000000000b1', 'a@t'),
 ('00000000-0000-0000-0000-0000000000b2', 'b@t'),     ('00000000-0000-0000-0000-0000000000c1', 'outsider@t');
insert into profiles (id, email, role) values
 ('00000000-0000-0000-0000-0000000000a1', 'admin@t', 'admin'), ('00000000-0000-0000-0000-0000000000b1', 'a@t', 'warehouse'),
 ('00000000-0000-0000-0000-0000000000b2', 'b@t', 'design');
insert into pi_manufacturers (id, name, kind) values ('10000000-0000-0000-0000-000000000001', 'VW Group', 'oem'), ('10000000-0000-0000-0000-000000000002', 'Acme Aftermarket', 'aftermarket');
insert into pi_products (id, category_id, name, kind, tgk_sku, subtype) values
 ('20000000-0000-0000-0000-000000000001', t.cat('air-suspension-lowering-links'), 'Lowering Links C7/D4', 'tgk', 'TGK-LL-01', 'ride_height_link'),
 ('20000000-0000-0000-0000-000000000002', t.cat('headlight-adjustment-links'), 'Headlight Adj Links B9', 'tgk', 'TGK-LL-ADJ01', 'headlight_adjustment_link');
insert into pi_vehicles (id, make, model, chassis_code, year_from, year_to, suspension_system) values
 ('30000000-0000-0000-0000-000000000001', 'Audi', 'A8', 'D4', 2011, 2017, 'air'),
 ('30000000-0000-0000-0000-000000000002', 'Audi', 'A6', 'C7', 2012, 2018, 'air');
insert into pi_sources (id, url, source_type) values
 ('40000000-0000-0000-0000-000000000001', 'https://oem.example/catalog/8K0', 'oem_catalog'),
 ('40000000-0000-0000-0000-000000000002', 'https://shop-a.example/links', 'retailer'),
 ('40000000-0000-0000-0000-000000000003', 'https://shop-b.example/links', 'retailer'),
 ('40000000-0000-0000-0000-000000000004', 'https://ai.example/summary', 'other'),
 ('40000000-0000-0000-0000-000000000005', 'https://platform.example/shared', 'other');
insert into pi_evidence (id, source_id, evidence_type, claim, confidence) values
 ('50000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001', 'oem_doc', 'OEM catalog lists part', 90),
 ('50000000-0000-0000-0000-000000000002', '40000000-0000-0000-0000-000000000002', 'retailer', 'shop A claims fit', 60),
 ('50000000-0000-0000-0000-000000000003', '40000000-0000-0000-0000-000000000003', 'retailer', 'shop B claims fit', 60),
 ('50000000-0000-0000-0000-000000000004', '40000000-0000-0000-0000-000000000004', 'ai_summary', 'model summary', 30),
 ('50000000-0000-0000-0000-000000000005', '40000000-0000-0000-0000-000000000005', 'platform_inference', 'same platform', 20);
insert into pi_part_numbers (id, number, kind, manufacturer_id) values
 ('60000000-0000-0000-0000-000000000001', '4H0 616 571', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000002', '4G0 616 571', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000003', '7L0 616 571', 'oem', '10000000-0000-0000-0000-000000000001');

-- ===== A. product, link-type separation =====
do $$ begin
  perform t.fails($q$insert into pi_products (category_id,name,kind,tgk_sku,subtype) values (t.cat('headlight-adjustment-links'),'x','tgk','TGK-LL-ADJ02','ride_height_link')$q$, 'ADJ link cannot be a ride-height link', '23514');
  perform t.fails($q$insert into pi_products (category_id,name,kind,tgk_sku,subtype) values (t.cat('air-suspension-lowering-links'),'x','tgk','TGK-LL-02','headlight_adjustment_link')$q$, 'TGK-LL ride-height SKU cannot be a headlight link', '23514');
  perform t.fails($q$insert into pi_products (category_id,name,kind,tgk_sku) values (t.cat('air-suspension-lowering-links'),'x','tgk','TGK-LL-05')$q$, 'TGK-LL SKU must declare its subtype', '23514');
  perform t.ok($q$insert into pi_products (category_id,name,kind,tgk_sku,subtype) values (t.cat('air-suspension-lowering-links'),'billet','tgk','TGK-LL-B03','ride_height_link')$q$, 'billet ride-height SKU accepted');
  perform t.fails($q$insert into pi_products (category_id,name,kind,tgk_sku,subtype) values (t.cat('air-suspension-lowering-links'),'dup','tgk','tgk-ll-01','ride_height_link')$q$, 'duplicate TGK SKU (case-insensitive) rejected', '23505');
end $$;

-- ===== B. unique constraints / duplicate detection =====
do $$ begin
  perform t.fails($q$insert into pi_part_numbers (number,kind,manufacturer_id) values ('4H0616571','oem','10000000-0000-0000-0000-000000000001')$q$, 'duplicate OEM number (spacing ignored) rejected', '23505');
  perform t.ok($q$insert into pi_part_numbers (number,kind,manufacturer_id) values ('4H0616571','aftermarket','10000000-0000-0000-0000-000000000002')$q$, 'same digits, different kind/maker allowed');
  perform t.fails($q$insert into pi_sources (url) values ('http://WWW.shop-a.example/links/')$q$, 'duplicate source URL (scheme/www/slash/case) rejected', '23505');
  perform t.fails($q$insert into pi_vehicles (make,model,chassis_code,year_from,year_to,suspension_system) values ('AUDI','a8','d4',2011,2017,'AIR')$q$, 'duplicate vehicle rejected', '23505');
  perform t.ok($q$insert into pi_vehicles (make,model,chassis_code,year_from,year_to,suspension_system) values ('Audi','A8','D4',2011,2017,'coil')$q$, 'same vehicle with different suspension is a different row');
  perform t.fails($q$insert into pi_applications (product_id,vehicle_id) values ('20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000001'),('20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000001')$q$, 'duplicate application rejected', '23505');
  perform t.fails($q$insert into pi_crossrefs (left_part_id,right_part_id,relation,confidence) values ('60000000-0000-0000-0000-000000000002','60000000-0000-0000-0000-000000000001','potential_interchange',50)$q$, 'crossref pair must be ordered', '23514');
  perform t.fails($q$insert into pi_crossrefs (left_part_id,right_part_id,relation,confidence) values ('60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000001','potential_interchange',50)$q$, 'crossref cannot link a part to itself', '23514');
end $$;

-- ===== C. foreign keys and basic validity =====
do $$ begin
  perform t.fails($q$insert into pi_applications (product_id,vehicle_id) values (gen_random_uuid(),'30000000-0000-0000-0000-000000000001')$q$, 'application needs a real product', '23503');
  perform t.ok($q$insert into pi_applications (id,product_id,vehicle_id) values ('70000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000001')$q$, 'application inserted');
  perform t.fails($q$delete from pi_products where id = '20000000-0000-0000-0000-000000000001'$q$, 'cannot delete a product that has applications', '23503');
  perform t.fails($q$insert into pi_component_specs (part_number_id,spec_key,value_num,evidence_id) values ('60000000-0000-0000-0000-000000000001','length_mm',120,gen_random_uuid())$q$, 'spec needs real evidence', '23503');
  perform t.fails($q$insert into pi_evidence (evidence_type,claim,confidence) values ('retailer','no source',50)$q$, 'web evidence must name a source', '23514');
  perform t.ok($q$insert into pi_evidence (evidence_type,claim,confidence) values ('measurement','calipers',95)$q$, 'measurement may have no URL source');
  perform t.fails($q$insert into pi_evidence (source_id,evidence_type,claim,confidence) values ('40000000-0000-0000-0000-000000000001','oem_doc','x',150)$q$, 'confidence limited to 0-100', '23514');
  perform t.fails($q$insert into pi_competitor_products (name,price) values ('x',59.99)$q$, 'price needs an observed-at date', '23514');
end $$;

-- ===== D. evidence requirements (rules fire at COMMIT; 'set constraints all immediate' makes them fire inside the test) =====
insert into pi_part_numbers (id, number, kind, manufacturer_id) values
 ('60000000-0000-0000-0000-000000000004', '4G0 616 572', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000005', '4G0 616 573', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000006', '4G0 616 574', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000007', '4G0 616 575', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000008', '4G0 616 576', 'oem', '10000000-0000-0000-0000-000000000001'),
 ('60000000-0000-0000-0000-000000000009', '4G0 616 577', 'oem', '10000000-0000-0000-0000-000000000001');

do $$ declare im text := '; set constraints all immediate; set constraints all deferred'; begin
  perform t.fails($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000002','potential_interchange',50)$q$ || im, 'cross-reference with no evidence rejected', '23514');
  perform t.fails($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000002','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000003','direct_interchange',90);
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000002','50000000-0000-0000-0000-000000000004','supports')$q$ || im, 'direct interchange on an AI summary alone rejected', '23514');
  perform t.fails($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000003','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000004','direct_interchange',90);
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000003','50000000-0000-0000-0000-000000000005','supports')$q$ || im, 'direct interchange on shared-platform inference alone rejected', '23514');
  perform t.fails($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000004','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000005','direct_interchange',70);
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000004','50000000-0000-0000-0000-000000000002','supports')$q$ || im, 'direct interchange on ONE retailer claim rejected', '23514');
  perform t.ok($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000005','60000000-0000-0000-0000-000000000002','60000000-0000-0000-0000-000000000003','direct_interchange',70);
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000005','50000000-0000-0000-0000-000000000002','supports'),('80000000-0000-0000-0000-000000000005','50000000-0000-0000-0000-000000000003','supports')$q$ || im, 'direct interchange on two independent sources accepted');
  perform t.ok($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000006','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000006','direct_interchange',95);
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000006','50000000-0000-0000-0000-000000000001','supports')$q$ || im, 'direct interchange on OEM documentation accepted');
  perform t.ok($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence) values ('80000000-0000-0000-0000-000000000007','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000007','potential_interchange',40);
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000007','50000000-0000-0000-0000-000000000004','supports')$q$ || im, 'unverified potential lead may rest on inferred evidence');
  perform t.fails($q$insert into pi_crossrefs (id,left_part_id,right_part_id,relation,confidence,status) values ('80000000-0000-0000-0000-000000000008','60000000-0000-0000-0000-000000000001','60000000-0000-0000-0000-000000000008','potential_interchange',40,'strong_evidence');
     insert into pi_crossref_evidence values ('80000000-0000-0000-0000-000000000008','50000000-0000-0000-0000-000000000004','supports')$q$ || im, 'cannot be promoted to strong_evidence on inferred evidence', '23514');
  -- applications
  perform t.fails($q$insert into pi_applications (id,product_id,vehicle_id,position,status) values ('71000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000002','front','verified_oem_doc')$q$ || im, 'verified application without evidence rejected', '23514');
  perform t.ok($q$insert into pi_applications (id,product_id,vehicle_id,position,status) values ('71000000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000002','rear','verified_oem_doc');
     insert into pi_application_evidence values ('71000000-0000-0000-0000-000000000002','50000000-0000-0000-0000-000000000001','supports')$q$ || im, 'verified application with OEM evidence accepted (evidence inserted after the row, same transaction)');
  perform t.fails($q$insert into pi_applications (id,product_id,vehicle_id,position,status) values ('71000000-0000-0000-0000-000000000003','20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000002','all','strong_evidence');
     insert into pi_application_evidence values ('71000000-0000-0000-0000-000000000003','50000000-0000-0000-0000-000000000001','contradicts')$q$ || im, 'contradicting evidence does not support a verified status', '23514');
  perform t.fails($q$insert into pi_applications (id,product_id,vehicle_id,position,status) values ('71000000-0000-0000-0000-000000000004','20000000-0000-0000-0000-000000000002','30000000-0000-0000-0000-000000000001','front','strong_evidence');
     insert into pi_application_evidence values ('71000000-0000-0000-0000-000000000004','50000000-0000-0000-0000-000000000005','supports')$q$ || im, 'platform inference cannot support a verified application', '23514');
  perform t.ok($q$insert into pi_applications (id,product_id,vehicle_id,position) values ('71000000-0000-0000-0000-000000000005','20000000-0000-0000-0000-000000000002','30000000-0000-0000-0000-000000000002','front')$q$ || im, 'unverified application needs no evidence');
  perform t.fails($q$update pi_applications set status = 'verified_manufacturer' where id = '71000000-0000-0000-0000-000000000005'$q$ || im, 'promoting an application to verified without evidence rejected', '23514');
end $$;

-- ===== E. conflicts, freshness, append-only trail =====
do $$ begin
  insert into pi_component_specs (part_number_id, spec_key, value_num, unit, evidence_id) values
   ('60000000-0000-0000-0000-000000000001', 'length_mm', 120, 'mm', '50000000-0000-0000-0000-000000000001'),
   ('60000000-0000-0000-0000-000000000001', 'length_mm', 125, 'mm', '50000000-0000-0000-0000-000000000002'),
   ('60000000-0000-0000-0000-000000000002', 'length_mm', 120, 'mm', '50000000-0000-0000-0000-000000000001'),
   ('60000000-0000-0000-0000-000000000002', 'length_mm', 120, 'mm', '50000000-0000-0000-0000-000000000002');
  perform t.count($q$select 1 from pi_spec_conflicts where part_number_id = '60000000-0000-0000-0000-000000000001'$q$, 1, 'differing dimensions from two sources flagged as a conflict');
  perform t.count($q$select 1 from pi_spec_conflicts where part_number_id = '60000000-0000-0000-0000-000000000002'$q$, 0, 'agreeing dimensions are not a conflict');
  insert into pi_application_evidence values ('70000000-0000-0000-0000-000000000001', '50000000-0000-0000-0000-000000000001', 'supports'),
                                             ('70000000-0000-0000-0000-000000000001', '50000000-0000-0000-0000-000000000002', 'contradicts');
  perform t.count($q$select 1 from pi_evidence_conflicts where target_type = 'application' and target_id = '70000000-0000-0000-0000-000000000001'$q$, 1, 'supporting plus contradicting evidence flagged');
  -- freshness
  insert into pi_sources (id, url, freshness_days) values ('40000000-0000-0000-0000-000000000009', 'https://slow.example/spec', 365);
  insert into pi_evidence (id, source_id, evidence_type, claim, confidence, retrieved_at) values
   ('50000000-0000-0000-0000-0000000000f1', '40000000-0000-0000-0000-000000000002', 'retailer', 'old price', 60, now() - interval '200 days'),
   ('50000000-0000-0000-0000-0000000000f2', '40000000-0000-0000-0000-000000000009', 'spec_database', 'old but slow-changing', 60, now() - interval '200 days');
  perform t.count($q$select 1 from pi_stale_evidence(1000) where evidence_id = '50000000-0000-0000-0000-0000000000f1'$q$, 1, '200-day-old retailer evidence is stale (90-day window)');
  perform t.count($q$select 1 from pi_stale_evidence(1000) where evidence_id = '50000000-0000-0000-0000-0000000000f2'$q$, 0, 'same age is fresh inside a 365-day window');
  -- append-only trail (even a superuser session cannot rewrite it)
  insert into pi_verification_records (id, target_type, target_id, old_status, new_status, reviewer_id) values
   ('90000000-0000-0000-0000-000000000001', 'application', '70000000-0000-0000-0000-000000000001', 'unverified', 'rejected', '00000000-0000-0000-0000-0000000000a1');
  perform t.fails($q$update pi_verification_records set new_status = 'unverified'$q$, 'verification trail cannot be edited');
  perform t.fails($q$delete from pi_verification_records$q$, 'verification trail cannot be deleted');
end $$;

-- ===== F. row level security =====
do $$ declare adm uuid := '00000000-0000-0000-0000-0000000000a1'; a uuid := '00000000-0000-0000-0000-0000000000b1'; b uuid := '00000000-0000-0000-0000-0000000000b2'; o uuid := '00000000-0000-0000-0000-0000000000c1'; begin
  -- anonymous
  perform t.as_anon();
  perform t.fails('select * from pi_products', 'anon cannot read products', '42501');
  perform t.fails($q$insert into pi_products (category_id,name,kind) values (t.cat('exhaust'),'x','other')$q$, 'anon cannot write products', '42501');
  perform t.fails('select * from pi_verification_queue', 'anon cannot read the verification queue', '42501');
  perform t.fails('select pi_is_admin()', 'anon cannot call helper functions', '42501');
  -- signed in but not staff (no profile row)
  perform t.as_user(o);
  perform t.count('select 1 from pi_products', 0, 'signed-in non-staff sees no products');
  perform t.fails($q$insert into pi_products (category_id,name,kind) values (t.cat('exhaust'),'x','other')$q$, 'non-staff cannot write products', '42501');
  perform t.fails($q$insert into pi_projects (title,research_type) values ('x','vehicle')$q$, 'non-staff cannot create a project', '42501');
  -- staff (warehouse role) reads, cannot write knowledge tables
  perform t.as_user(a);
  perform t.count('select 1 from pi_products', 3, 'staff can read products');
  perform t.count('select 1 from pi_evidence', 8, 'staff can read evidence');
  perform t.count('select 1 from pi_verification_queue', 5, 'staff can read the verification queue');
  perform t.fails($q$insert into pi_products (category_id,name,kind) values (t.cat('exhaust'),'x','other')$q$, 'staff cannot write products', '42501');
  perform t.rows($q$update pi_products set name = 'hacked'$q$, 0, 'staff update changes zero product rows');
  perform t.rows($q$delete from pi_applications$q$, 0, 'staff delete removes zero application rows');
  perform t.fails($q$insert into pi_evidence (evidence_type,claim,confidence) values ('manual_note','x',50)$q$, 'staff cannot write evidence', '42501');
  perform t.fails($q$insert into pi_verification_records (target_type,target_id,new_status,reviewer_id) values ('application',gen_random_uuid(),'rejected',auth.uid())$q$, 'staff cannot write verification records', '42501');
  -- admin writes
  perform t.as_user(adm);
  perform t.ok($q$insert into pi_products (category_id,name,kind) values (t.cat('exhaust'),'Test exhaust','other')$q$, 'admin can write products');
  perform t.rows($q$update pi_products set notes = 'admin edit' where name = 'Test exhaust'$q$, 1, 'admin can update products');
  perform t.ok($q$insert into pi_verification_records (target_type,target_id,old_status,new_status) values ('application','70000000-0000-0000-0000-000000000001','unverified','rejected')$q$, 'admin records a review as themselves');
  perform t.fails($q$insert into pi_verification_records (target_type,target_id,new_status,reviewer_id) values ('application',gen_random_uuid(),'rejected','00000000-0000-0000-0000-0000000000b1')$q$, 'admin cannot record a review as someone else', '42501');
  perform t.as_super();
end $$;

-- ===== G. job ownership and isolation =====
do $$ declare adm uuid := '00000000-0000-0000-0000-0000000000a1'; a uuid := '00000000-0000-0000-0000-0000000000b1'; b uuid := '00000000-0000-0000-0000-0000000000b2'; o uuid := '00000000-0000-0000-0000-0000000000c1'; begin
  perform t.as_user(a);
  perform t.ok($q$insert into pi_projects (id,title,research_type) values ('a0000000-0000-0000-0000-000000000001','A research','vehicle')$q$, 'staff A creates a project (owner defaults to A)');
  perform t.fails($q$insert into pi_projects (title,research_type,owner_id) values ('spoof','vehicle','00000000-0000-0000-0000-0000000000b2')$q$, 'staff A cannot create a project owned by B', '42501');
  perform t.ok($q$insert into pi_jobs (id,project_id) values ('b0000000-0000-0000-0000-000000000001','a0000000-0000-0000-0000-000000000001')$q$, 'staff A creates a job on their project');
  perform t.ok($q$insert into pi_job_steps (job_id,seq,kind) values ('b0000000-0000-0000-0000-000000000001',0,'search')$q$, 'staff A adds a step to their job');
  perform t.as_user(b);
  perform t.count('select 1 from pi_projects', 1, 'staff B can read the shared research history');
  perform t.rows($q$update pi_projects set title = 'B edit'$q$, 0, 'staff B cannot change A''s project');
  perform t.rows($q$update pi_jobs set status = 'cancelled'$q$, 0, 'staff B cannot cancel A''s job');
  perform t.rows($q$update pi_job_steps set status = 'skipped'$q$, 0, 'staff B cannot change A''s steps');
  perform t.rows($q$delete from pi_projects$q$, 0, 'staff B cannot delete A''s project');
  perform t.fails($q$insert into pi_jobs (project_id) values ('a0000000-0000-0000-0000-000000000001')$q$, 'staff B cannot queue a job on A''s project', '42501');
  perform t.fails($q$insert into pi_jobs (project_id,owner_id) values ('a0000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-0000000000b1')$q$, 'staff B cannot create a job owned by A', '42501');
  perform t.fails($q$insert into pi_job_steps (job_id,seq,kind) values ('b0000000-0000-0000-0000-000000000001',1,'fetch')$q$, 'staff B cannot add steps to A''s job', '42501');
  perform t.as_user(a);
  perform t.rows($q$update pi_jobs set status = 'running', attempts = 1$q$, 1, 'staff A can update their own job');
  perform t.rows($q$delete from pi_projects$q$, 0, 'delete is admin-only, even for the owner');
  perform t.as_user(adm);
  perform t.rows($q$update pi_jobs set status = 'cancelled'$q$, 1, 'admin can cancel any job');
  perform t.as_user(o);
  perform t.count('select 1 from pi_projects', 0, 'non-staff cannot read projects');
  perform t.as_super();
end $$;

-- ===== H. migration hygiene =====
do $$ begin
  perform t.count($q$select 1 from pi_categories$q$, 13, 'seed inserted exactly 13 categories (re-runs did not duplicate)');
  perform t.count($q$select 1 from pg_tables where schemaname = 'public' and tablename like 'pi\_%' and not rowsecurity$q$, 0, 'every pi_ table has RLS enabled');
  perform t.count($q$select 1 from information_schema.role_table_grants where table_schema = 'public' and table_name like 'pi\_%' and grantee in ('anon','PUBLIC')$q$, 0, 'no pi_ table grants anything to anon/public');
end $$;
select 'ALL SCHEMA TESTS PASSED' as result;
