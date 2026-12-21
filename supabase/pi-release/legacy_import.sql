-- PIC legacy data importer (Phase 10). NOT one of the eight core migrations: run it separately, after them.
-- Reads the four legacy rows of the table `workspace` (columns id, data, updated_at) with SELECT only and writes ONLY pi_* tables.
-- The legacy rows are never updated or deleted. Everything imported is 'unverified'; no evidence, no specs, no verified status is created.
--   tgk_llv_v1     lowering-link dashboard  -> pi_vehicles, pi_part_numbers, pi_vehicle_parts, pi_applications
--   tgk_skus_v1    SKU list                 -> pi_products
--   tgk_mapper_v2  link groups              -> pi_products (one per member name; group kept in legacy_ref/notes)
--   tgk_mm_v1      motor mounts             -> pi_part_numbers, pi_vehicles, pi_vehicle_parts, pi_crossrefs (alt numbers, no evidence)
-- Every top-level record is stored verbatim in pi_legacy_records (original id, complete JSON, source timestamp in the batch counts).
-- Outcomes: imported | duplicate | conflict | needs_review (= exception, with the reason in `note`). Nothing is dropped.
-- Idempotent: a source row whose content hash was already imported completely is skipped; all normalised writes are get-or-create and
-- never update an existing row (so existing, stronger PIC data is never overwritten).
-- Whole import runs inside the single call (one transaction): it either completes or leaves nothing behind.
-- Usage:   select pi_legacy_import_workspace();      then      select pi_legacy_reconcile();
-- Not run by Supabase db push, not part of supabase/migrations.

-- ---------------------------------------------------------------------------------------------------------- helpers
create or replace function pi_legacy_inc(c jsonb, k text, n int default 1) returns jsonb language sql immutable as
$$ select jsonb_set(coalesce(c, '{}'::jsonb), array[k], to_jsonb(coalesce((c->>k)::int, 0) + n)) $$;

-- split a free-text part-number cell on , ; newline or " or "; a trailing "(note)" is kept as annotation, never used as data
create or replace function pi_legacy_pn_tokens(t text) returns table(token text, annotation text, ok boolean) language sql stable as $$
  with parts as (select btrim(x) as raw from regexp_split_to_table(coalesce(t, ''), '\s*[,;\n]\s*|\s+or\s+') x where btrim(x) <> ''),
       p2 as (select btrim(regexp_replace(raw, '\s*\([^)]*\)\s*$', '')) as tok, substring(raw from '\(([^)]*)\)\s*$') as ann from parts)
  select tok, ann, (tok ~ '^[A-Za-z0-9][A-Za-z0-9.\-]{3,24}$' and pi_norm_pn(tok) ~ '[0-9]') from p2
$$;

-- legacy "pos" text -> link positions. Only what the source states; blank = unspecified.
create or replace function pi_legacy_positions(p text) returns text[] language sql immutable as $$
  select case lower(btrim(coalesce(p, '')))
    when 'front only' then array['front'] when 'rear only' then array['rear'] when 'front & rear' then array['front', 'rear']
    when 'all corners' then array['all'] else array['unspecified'] end $$;
create or replace function pi_legacy_app_position(p text) returns text language sql immutable as $$
  select case lower(btrim(coalesce(p, ''))) when 'front only' then 'front' when 'rear only' then 'rear'
    when 'front & rear' then 'all' when 'all corners' then 'all' else 'unspecified' end $$;

create or replace function pi_legacy_is_headlight(senstype text, adjrange text, pos text, sku text default null) returns boolean language sql immutable as $$
  select (coalesce(senstype, '') || ' ' || coalesce(adjrange, '') || ' ' || coalesce(pos, '')) ~* 'headlight|head light|levell?ing|lwr|aim'
         or coalesce(sku, '') ~* '^TGK-LL-ADJ' $$;

create or replace function pi_legacy_get_vehicle(p_make text, p_model text, p_chassis text, p_from int, p_to int, p_engine text, p_region text,
                                                 p_susp text, p_options jsonb, out o_id uuid, out o_created boolean) language plpgsql as $$
begin
  select v.id into o_id from pi_vehicles v
   where pi_norm_txt(v.make) = pi_norm_txt(p_make) and pi_norm_txt(v.model) = pi_norm_txt(p_model)
     and pi_norm_txt(v.chassis_code) is not distinct from pi_norm_txt(p_chassis)
     and coalesce(v.year_from, 0) = coalesce(p_from, 0) and coalesce(v.year_to, 0) = coalesce(p_to, 0)
     and pi_norm_txt(v.engine) is not distinct from pi_norm_txt(p_engine) and pi_norm_txt(v.region) is not distinct from pi_norm_txt(p_region)
     and pi_norm_txt(v.suspension_system) is not distinct from pi_norm_txt(p_susp) limit 1;
  if o_id is not null then o_created := false; return; end if;
  insert into pi_vehicles (make, model, chassis_code, year_from, year_to, engine, region, suspension_system, options)
    values (p_make, p_model, p_chassis, p_from, p_to, p_engine, p_region, p_susp, coalesce(p_options, '{}'::jsonb)) returning id into o_id;
  o_created := true;
end $$;

-- an existing OEM number (any maker) is reused untouched; otherwise one is created with no maker (nothing invented)
create or replace function pi_legacy_get_pn(p_number text, p_desc text, out o_id uuid, out o_created boolean) language plpgsql as $$
begin
  select pn.id into o_id from pi_part_numbers pn where pn.kind = 'oem' and pn.number_norm = pi_norm_pn(p_number)
   order by (pn.manufacturer_id is null), pn.created_at limit 1;
  if o_id is not null then o_created := false; return; end if;
  insert into pi_part_numbers (number, kind, description) values (btrim(p_number), 'oem', nullif(btrim(coalesce(p_desc, '')), '')) returning id into o_id;
  o_created := true;
end $$;

-- ---------------------------------------------------------------------------------------------------------- state counts (before/after proof)
create or replace function pi_legacy_state_counts() returns jsonb language plpgsql stable as $f$
declare v_md5 text;
begin
  if to_regclass('public.workspace') is not null then
    execute $q$select md5(string_agg(id || ':' || data::text || ':' || updated_at::text, '|' order by id)) from workspace
               where id in ('tgk_llv_v1', 'tgk_skus_v1', 'tgk_mapper_v2', 'tgk_mm_v1')$q$ into v_md5;
  end if;
  return jsonb_build_object(
    'vehicles', (select count(*) from pi_vehicles), 'part_numbers', (select count(*) from pi_part_numbers),
    'vehicle_parts', (select count(*) from pi_vehicle_parts), 'products', (select count(*) from pi_products),
    'applications', (select count(*) from pi_applications), 'crossrefs', (select count(*) from pi_crossrefs),
    'evidence', (select count(*) from pi_evidence), 'sources', (select count(*) from pi_sources), 'component_specs', (select count(*) from pi_component_specs),
    'legacy_records', (select count(*) from pi_legacy_records), 'batches', (select count(*) from pi_import_batches),
    'non_unverified_vehicle_parts', (select count(*) from pi_vehicle_parts where status <> 'unverified'),
    'non_unverified_applications', (select count(*) from pi_applications where status <> 'unverified'),
    'non_unverified_crossrefs', (select count(*) from pi_crossrefs where status <> 'unverified'),
    'workspace_md5', v_md5);
end $f$;

-- ---------------------------------------------------------------------------------------------------------- the importer
create or replace function pi_legacy_import_workspace() returns jsonb language plpgsql as $f$
declare
  v_keys text[] := array['tgk_skus_v1', 'tgk_llv_v1', 'tgk_mapper_v2', 'tgk_mm_v1'];   -- SKU list first: link rows reference SKU products
  v_key text; v_tool text; v_data jsonb; v_upd timestamptz; v_md5 text; v_batch uuid; v_prev uuid;
  report jsonb := '{}'::jsonb; c jsonb;
  rec record; x jsonb; idx int; lid text;
  outcome text; note text; ttype text; tid uuid;
  v_make text; v_model text; v_chassis text; v_from int; v_to int; v_susp text; v_region text;
  veh record; pn record; v_cat_ride uuid; v_cat_head uuid; v_cat uuid; v_pid uuid; v_pos text; v_poss text[]; v_app_pos text;
  tok record; n_tok int; n_bad int; bad text; v_sku text; v_ref text; v_name text; v_n int; v_desc text; v_ok boolean;
  grp jsonb; mem jsonb; first_target uuid; excluded int; v_oe text;
begin
  if to_regclass('public.workspace') is null then raise exception 'table workspace not found: nothing to import'; end if;
  select id into v_cat_ride from pi_categories where slug = 'air-suspension-lowering-links';
  select id into v_cat_head from pi_categories where slug = 'headlight-adjustment-links';
  if v_cat_ride is null or v_cat_head is null then raise exception 'PIC categories missing: run the core migrations first'; end if;

  foreach v_key in array v_keys loop
    c := '{}'::jsonb;
    select data, updated_at into v_data, v_upd from workspace where id = v_key;
    if v_data is null then report := report || jsonb_build_object(v_key, jsonb_build_object('status', 'source row not found')); continue; end if;
    v_md5 := md5(v_data::text);
    v_tool := case v_key when 'tgk_llv_v1' then 'lowering_link' when 'tgk_skus_v1' then 'sku_map' when 'tgk_mapper_v2' then 'crossref_mapper' else 'motor_mount' end;
    select id into v_prev from pi_import_batches where tool = v_tool and counts->>'source_key' = v_key and counts->>'source_md5' = v_md5 and counts->>'complete' = 'true' limit 1;
    if v_prev is not null then report := report || jsonb_build_object(v_key, jsonb_build_object('status', 'already imported (identical content)', 'batch_id', v_prev)); continue; end if;
    insert into pi_import_batches (tool, counts) values (v_tool, jsonb_build_object('source_key', v_key, 'source_md5', v_md5, 'source_updated_at', v_upd,
      'source_bytes', length(v_data::text), 'complete', 'false')) returning id into v_batch;

    -- ======================================================================================= lowering-link dashboard
    if v_key = 'tgk_llv_v1' then
      for rec in select (ord - 1)::int as i, e from jsonb_array_elements(v_data) with ordinality t(e, ord) loop
        x := rec.e; idx := rec.i; lid := 'idx:' || idx; outcome := 'imported'; note := ''; ttype := null; tid := null; c := pi_legacy_inc(c, 'records');
        v_make := nullif(btrim(x->>'make'), ''); v_model := nullif(btrim(x->>'model'), ''); v_chassis := nullif(btrim(x->>'chassis'), '');
        v_from := case when jsonb_typeof(x->'ys') = 'number' then (x->>'ys')::int end; v_to := case when jsonb_typeof(x->'ye') = 'number' then (x->>'ye')::int end;
        v_susp := nullif(btrim(x->>'suspsys'), ''); v_region := nullif(btrim(x->>'region'), '');
        if v_make is null or v_model is null then
          outcome := 'needs_review'; note := 'missing make or model in source; kept raw only';
        elsif pi_legacy_is_headlight(x->>'senstype', x->>'adjrange', x->>'pos', x->>'senspn') then
          outcome := 'needs_review'; note := 'headlight adjustment link: not a ride-height record, not normalised into ride-height data'; c := pi_legacy_inc(c, 'headlight_excluded');
        elsif v_from is null or v_to is null or v_from < 1900 or v_to > 2100 or v_to < v_from then
          outcome := 'needs_review'; note := 'invalid or missing year range in source; kept raw only';
        else
          select * into veh from pi_legacy_get_vehicle(v_make, v_model, v_chassis, v_from, v_to, null, v_region, v_susp, jsonb_build_object('legacy_source', v_key));
          ttype := 'vehicle'; tid := veh.o_id; c := pi_legacy_inc(c, case when veh.o_created then 'vehicles_created' else 'vehicles_reused' end);
          v_poss := pi_legacy_positions(x->>'pos'); n_tok := 0; n_bad := 0; bad := '';
          for tok in select * from pi_legacy_pn_tokens(x->>'senspn') loop
            n_tok := n_tok + 1;
            if not tok.ok then n_bad := n_bad + 1; bad := bad || case when bad = '' then '' else ', ' end || left(tok.token, 40); continue; end if;
            select * into pn from pi_legacy_get_pn(tok.token, null); c := pi_legacy_inc(c, case when pn.o_created then 'part_numbers_created' else 'part_numbers_reused' end);
            if exists (select 1 from pi_vehicle_parts vp where vp.vehicle_id = veh.o_id and vp.part_number_id = pn.o_id) then
              c := pi_legacy_inc(c, 'links_existing_retained');
            else
              foreach v_pos in array v_poss loop
                insert into pi_vehicle_parts (vehicle_id, part_number_id, position, status, component, applicability)
                  values (veh.o_id, pn.o_id, v_pos, 'unverified', 'unknown', 'ambiguous') on conflict do nothing;
                get diagnostics v_n = row_count; c := pi_legacy_inc(c, 'links_created', v_n);
              end loop;
            end if;
          end loop;
          if n_tok = 0 then outcome := 'needs_review'; note := 'no sensor part number in source';
          elsif n_bad > 0 then outcome := 'needs_review'; note := 'sensor cell has unparseable entries kept raw only: ' || bad; end if;
          -- TGK SKU / cross SKU -> unverified application of the existing SKU product (never creates a product)
          foreach v_sku in array array[nullif(btrim(x->>'tgksku'), ''), nullif(btrim(x->>'crossSku'), '')] loop
            continue when v_sku is null;
            select id into v_pid from pi_products where upper(tgk_sku) = upper(v_sku);
            if v_pid is null then outcome := 'needs_review'; note := note || case when note = '' then '' else '; ' end || 'SKU ' || v_sku || ' not found in imported SKU list';
            else
              insert into pi_applications (product_id, vehicle_id, position, status, notes)
                values (v_pid, veh.o_id, pi_legacy_app_position(x->>'pos'), 'unverified',
                        'legacy ' || case when v_sku = nullif(btrim(x->>'tgksku'), '') then 'tgksku' else 'crossSku (meaning not defined in source)' end || ' claim, unverified')
                on conflict do nothing;
              get diagnostics v_n = row_count; c := pi_legacy_inc(c, 'applications_created', v_n);
            end if;
          end loop;
        end if;
        insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, target_type, target_id, note) values (v_batch, v_tool, lid, x, outcome, ttype, tid, nullif(note, ''));
        c := pi_legacy_inc(c, 'outcome_' || outcome);
      end loop;

    -- ======================================================================================= SKU list
    elsif v_key = 'tgk_skus_v1' then
      for rec in select (ord - 1)::int as i, e from jsonb_array_elements(v_data) with ordinality t(e, ord) loop
        x := rec.e; lid := coalesce(nullif(btrim(x->>'id'), ''), 'idx:' || rec.i); outcome := 'imported'; note := ''; ttype := null; tid := null; c := pi_legacy_inc(c, 'records');
        v_sku := nullif(btrim(x->>'id'), '');
        if v_sku is null or nullif(btrim(coalesce(x->>'label', '')), '') is null then outcome := 'needs_review'; note := 'missing id or label in source; kept raw only';
        elsif v_sku !~* '^TGK-LL-' then outcome := 'needs_review'; note := 'SKU is not a TGK-LL link SKU; kept raw only';
        else
          v_cat := case when v_sku ~* '^TGK-LL-ADJ' then v_cat_head else v_cat_ride end;
          select id into v_pid from pi_products where upper(tgk_sku) = upper(v_sku);
          if v_pid is not null then outcome := 'duplicate'; note := 'SKU already exists in PIC; existing product kept unchanged'; c := pi_legacy_inc(c, 'products_reused');
          else
            insert into pi_products (category_id, name, kind, subtype, tgk_sku, legacy_ref, notes) values (v_cat, left(x->>'label', 300), 'tgk',
              case when v_sku ~* '^TGK-LL-ADJ' then 'headlight_adjustment_link' else 'ride_height_link' end, v_sku, 'tgk_skus_v1:' || v_sku,
              'Legacy SKU (unverified): ' || concat_ws('; ', nullif('thread ' || coalesce(x->>'thread', ''), 'thread '),
                 case when x->>'lenMin' is not null then 'length ' || (x->>'lenMin') || '-' || coalesce(x->>'lenMax', '?') || ' mm' end,
                 nullif('billet version of ' || coalesce(x->>'billetOf', ''), 'billet version of '), nullif(x->>'lenLabel', ''), nullif(x->>'notes', ''))) returning id into v_pid;
            c := pi_legacy_inc(c, 'products_created');
          end if;
          ttype := 'product'; tid := v_pid;
        end if;
        insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, target_type, target_id, note) values (v_batch, v_tool, lid, x, outcome, ttype, tid, nullif(note, ''));
        c := pi_legacy_inc(c, 'outcome_' || outcome);
      end loop;

    -- ======================================================================================= link groups
    elsif v_key = 'tgk_mapper_v2' then
      for rec in select (ord - 1)::int as i, e from jsonb_array_elements(coalesce(v_data->'groups', '[]'::jsonb)) with ordinality t(e, ord) loop
        grp := rec.e; lid := 'group:' || coalesce(nullif(btrim(grp->>'id'), ''), rec.i::text); outcome := 'imported'; note := ''; ttype := null; tid := null; first_target := null; excluded := 0;
        c := pi_legacy_inc(c, 'records');
        if jsonb_array_length(coalesce(grp->'items', '[]'::jsonb)) = 0 then outcome := 'needs_review'; note := 'group has no members'; end if;
        for mem in select e2 from jsonb_array_elements(coalesce(grp->'items', '[]'::jsonb)) e2 loop
          c := pi_legacy_inc(c, 'members_seen'); v_name := nullif(btrim(mem->>'name'), ''); v_ref := 'tgk_mapper_v2:g' || coalesce(grp->>'id', '?') || ':m' || coalesce(mem->>'id', '?');
          if v_name is null or pi_legacy_is_headlight(v_name, null, null) then excluded := excluded + 1; c := pi_legacy_inc(c, 'members_excluded'); continue; end if;
          select id into v_pid from pi_products where legacy_ref = v_ref;
          if v_pid is null then
            insert into pi_products (category_id, name, kind, subtype, legacy_ref, notes) values (v_cat_ride, left(v_name, 300), 'tgk', 'ride_height_link', v_ref,
              'Legacy link group ' || coalesce(grp->>'id', '?') || ' "' || coalesce(grp->>'name', '') || '" (' || jsonb_array_length(grp->'items') ||
              ' members, same physical link, unverified). Vehicle applicability exists only in the product name.') returning id into v_pid;
            c := pi_legacy_inc(c, 'products_created');
          else c := pi_legacy_inc(c, 'products_reused'); end if;
          first_target := coalesce(first_target, v_pid);
        end loop;
        if excluded > 0 then outcome := 'needs_review'; note := excluded || ' member(s) excluded (blank name or headlight product); kept in the raw group record'; end if;
        if first_target is not null then ttype := 'product'; tid := first_target; end if;
        insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, target_type, target_id, note) values (v_batch, v_tool, lid, grp, outcome, ttype, tid, nullif(note, ''));
        c := pi_legacy_inc(c, 'outcome_' || outcome);
      end loop;
      for rec in select (ord - 1)::int as i, e from jsonb_array_elements(coalesce(v_data->'inbox', '[]'::jsonb)) with ordinality t(e, ord) loop
        insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, note) values (v_batch, v_tool, 'inbox:' || rec.i, rec.e, 'needs_review', 'mapper inbox item (unassigned); kept raw only');
        c := pi_legacy_inc(c, 'records'); c := pi_legacy_inc(c, 'outcome_needs_review');
      end loop;

    -- ======================================================================================= motor mounts
    else
      -- pass 1: OE part numbers
      for rec in
        select (ord - 1)::int as i, e, pi_norm_pn(e->>'oe') as n,
               count(*) over (partition by pi_norm_pn(e->>'oe')) as same_n,
               (select count(distinct coalesce(e2->>'desc', '') || '|' || coalesce(e2->>'side', '')) from jsonb_array_elements(v_data->'oe') e2 where pi_norm_pn(e2->>'oe') = pi_norm_pn(e->>'oe')) as variants,
               (select string_agg((o2 - 1)::text, ',' order by o2) from jsonb_array_elements(v_data->'oe') with ordinality t2(e3, o2) where pi_norm_pn(e3->>'oe') = pi_norm_pn(e->>'oe') and o2 <> ord) as others
          from jsonb_array_elements(coalesce(v_data->'oe', '[]'::jsonb)) with ordinality t(e, ord) loop
        x := rec.e; lid := 'idx:oe.' || rec.i; outcome := 'imported'; note := ''; ttype := null; tid := null; c := pi_legacy_inc(c, 'records'); c := pi_legacy_inc(c, 'oe_records');
        v_oe := nullif(btrim(x->>'oe'), '');
        if v_oe is null or rec.n is null or rec.n !~ '[0-9]' then outcome := 'needs_review'; note := 'missing or unparseable OE number; kept raw only';
        else
          v_desc := case when rec.variants = 1 then nullif(btrim(coalesce(x->>'desc', '')), '') else null end;
          select * into pn from pi_legacy_get_pn(v_oe, v_desc); c := pi_legacy_inc(c, case when pn.o_created then 'part_numbers_created' else 'part_numbers_reused' end);
          ttype := 'part_number'; tid := pn.o_id;
          if rec.same_n > 1 then
            if rec.variants > 1 then outcome := 'conflict'; note := 'same OE number appears on ' || rec.same_n || ' legacy records with different content (other records idx:oe.' || rec.others || '); description left blank, all raw records kept';
            else outcome := 'duplicate'; note := 'same OE number and same content as legacy records idx:oe.' || rec.others; end if;
          end if;
          -- alternate numbers: unverified "insufficient evidence" cross-references, no evidence, no confidence beyond 0
          n_bad := 0; bad := '';
          for tok in select * from pi_legacy_pn_tokens(x->>'alt') loop
            if not tok.ok then n_bad := n_bad + 1; bad := bad || case when bad = '' then '' else ', ' end || left(tok.token, 40); continue; end if;
            select * into pn from pi_legacy_get_pn(tok.token, null); c := pi_legacy_inc(c, case when pn.o_created then 'part_numbers_created' else 'part_numbers_reused' end);
            if pn.o_id <> tid then
              insert into pi_crossrefs (left_part_id, right_part_id, relation, confidence, status, notes)
                values (least(pn.o_id, tid), greatest(pn.o_id, tid), 'insufficient_evidence', 0, 'unverified', 'legacy alternate-number claim (tgk_mm_v1 alt); relation unverified') on conflict do nothing;
              get diagnostics v_n = row_count; c := pi_legacy_inc(c, 'crossrefs_created', v_n);
            end if;
          end loop;
          if n_bad > 0 and outcome = 'imported' then outcome := 'needs_review'; note := 'alternate-number cell has unparseable entries kept raw only: ' || bad; end if;
        end if;
        insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, target_type, target_id, note) values (v_batch, v_tool, lid, x, outcome, ttype, tid, nullif(note, ''));
        c := pi_legacy_inc(c, 'outcome_' || outcome);
      end loop;
      -- pass 2: fitments
      for rec in select (ord - 1)::int as i, e from jsonb_array_elements(coalesce(v_data->'fit', '[]'::jsonb)) with ordinality t(e, ord) loop
        x := rec.e; lid := 'idx:fit.' || rec.i; outcome := 'imported'; note := ''; ttype := null; tid := null; c := pi_legacy_inc(c, 'records'); c := pi_legacy_inc(c, 'fit_records');
        v_make := nullif(btrim(x->>'make'), ''); v_model := nullif(btrim(x->>'model'), ''); v_chassis := nullif(btrim(x->>'variant'), '');
        v_from := case when (x->>'ys') ~ '^[0-9]{4}$' then (x->>'ys')::int end; v_to := case when (x->>'ye') ~ '^[0-9]{4}$' then (x->>'ye')::int end;
        select pnx.id into v_pid from pi_part_numbers pnx where pnx.kind = 'oem' and pnx.number_norm = pi_norm_pn(x->>'oe') order by (pnx.manufacturer_id is null), pnx.created_at limit 1;
        if v_make is null or v_model is null then outcome := 'needs_review'; note := 'missing make or model; kept raw only';
        elsif v_from is null or v_to is null or v_to < v_from then outcome := 'needs_review'; note := 'invalid or missing year range; kept raw only';
        elsif v_pid is null then outcome := 'needs_review'; note := 'OE number not present in the OE list; kept raw only';
        else
          select * into veh from pi_legacy_get_vehicle(v_make, v_model, v_chassis, v_from, v_to, nullif(btrim(x->>'eng'), ''), null, null,
                                                     jsonb_strip_nulls(jsonb_build_object('legacy_source', v_key, 'legacy_eng_code', nullif(x->>'eng_code', ''))));
          c := pi_legacy_inc(c, case when veh.o_created then 'vehicles_created' else 'vehicles_reused' end);
          ttype := 'vehicle'; tid := veh.o_id;
          if exists (select 1 from pi_vehicle_parts vp where vp.vehicle_id = veh.o_id and vp.part_number_id = v_pid) then
            if exists (select 1 from pi_legacy_records lr where lr.batch_id = v_batch and lr.target_type = 'vehicle' and lr.target_id = veh.o_id and lr.legacy_id like 'idx:fit.%' and pi_norm_pn(lr.payload->>'oe') = pi_norm_pn(x->>'oe')) then
              outcome := 'duplicate'; note := 'same vehicle and OE number already imported from this source';
            else note := 'link already existed in PIC; existing link retained unchanged'; c := pi_legacy_inc(c, 'links_existing_retained'); end if;
          else
            insert into pi_vehicle_parts (vehicle_id, part_number_id, position, status, component, applicability) values (veh.o_id, v_pid, 'unspecified', 'unverified', 'unknown', 'ambiguous') on conflict do nothing;
            get diagnostics v_n = row_count; c := pi_legacy_inc(c, 'links_created', v_n);
          end if;
          note := concat_ws('; ', nullif(note, ''), 'legacy claim (unverified): aiConf=' || coalesce(nullif(x->>'aiConf', ''), 'blank') || ', source=' || coalesce(nullif(left(x->>'source', 120), ''), 'blank'));
        end if;
        insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, target_type, target_id, note) values (v_batch, v_tool, lid, x, outcome, ttype, tid, nullif(note, ''));
        c := pi_legacy_inc(c, 'outcome_' || outcome);
      end loop;
    end if;

    update pi_import_batches set counts = counts || c || jsonb_build_object('complete', 'true') where id = v_batch;
    report := report || jsonb_build_object(v_key, c || jsonb_build_object('status', 'imported', 'batch_id', v_batch));
  end loop;
  return report;
end $f$;

-- ---------------------------------------------------------------------------------------------------------- reconciliation (read-only)
create or replace function pi_legacy_reconcile() returns jsonb language plpgsql stable as $f$
declare
  v_keys text[] := array['tgk_llv_v1', 'tgk_skus_v1', 'tgk_mapper_v2', 'tgk_mm_v1']; v_key text; v_tool text; v_data jsonb; v_expected int; v_members int;
  v_batch uuid; v_staged int; v_mismatch int; r jsonb := '{}'::jsonb; out jsonb;
begin
  foreach v_key in array v_keys loop
    select data into v_data from workspace where id = v_key;
    v_tool := case v_key when 'tgk_llv_v1' then 'lowering_link' when 'tgk_skus_v1' then 'sku_map' when 'tgk_mapper_v2' then 'crossref_mapper' else 'motor_mount' end;
    v_expected := case v_key when 'tgk_mapper_v2' then jsonb_array_length(coalesce(v_data->'groups', '[]')) + jsonb_array_length(coalesce(v_data->'inbox', '[]'))
                             when 'tgk_mm_v1' then jsonb_array_length(coalesce(v_data->'oe', '[]')) + jsonb_array_length(coalesce(v_data->'fit', '[]'))
                             else jsonb_array_length(coalesce(v_data, '[]')) end;
    v_members := case when v_key = 'tgk_mapper_v2' then (select coalesce(sum(jsonb_array_length(coalesce(g->'items', '[]'))), 0) from jsonb_array_elements(coalesce(v_data->'groups', '[]')) g) end;
    select id into v_batch from pi_import_batches where tool = v_tool and counts->>'source_key' = v_key and counts->>'source_md5' = md5(v_data::text) and counts->>'complete' = 'true' order by created_at desc limit 1;
    select count(*) into v_staged from pi_legacy_records where batch_id = v_batch;
    -- raw payload must equal the source element for the same original id
    select count(*) into v_mismatch from pi_legacy_records lr where lr.batch_id = v_batch and not (
      case v_key
        when 'tgk_llv_v1' then lr.payload = v_data->(substring(lr.legacy_id from 5))::int
        when 'tgk_skus_v1' then exists (select 1 from jsonb_array_elements(v_data) e where e = lr.payload)
        when 'tgk_mapper_v2' then exists (select 1 from jsonb_array_elements(coalesce(v_data->'groups', '[]') || coalesce(v_data->'inbox', '[]')) e where e = lr.payload)
        else lr.payload = case when lr.legacy_id like 'idx:oe.%' then v_data->'oe'->(substring(lr.legacy_id from 8))::int else v_data->'fit'->(substring(lr.legacy_id from 9))::int end end);
    out := jsonb_build_object('source_records', v_expected, 'mapper_members', v_members, 'batch_id', v_batch, 'raw_records_preserved', v_staged,
             'accounted_for', v_staged = v_expected and v_batch is not null, 'raw_payload_mismatches', v_mismatch,
             'outcomes', coalesce((select jsonb_object_agg(o, n) from (select outcome o, count(*) n from pi_legacy_records where batch_id = v_batch group by 1) q), '{}'::jsonb),
             'batch_counts', (select counts from pi_import_batches where id = v_batch));
    r := r || jsonb_build_object(v_key, out);
  end loop;
  return r || jsonb_build_object('exceptions_by_reason', coalesce((select jsonb_agg(jsonb_build_object('tool', tool, 'outcome', outcome, 'reason', left(note, 70), 'n', n) order by tool, outcome, n desc)
      from (select tool, outcome, regexp_replace(note, '[0-9]+', '#', 'g') note, count(*) n from pi_legacy_records where outcome <> 'imported' group by 1, 2, 3) z), '[]'::jsonb),
    'state', pi_legacy_state_counts());
end $f$;

-- only the database owner (SQL editor) and service_role may run the importer
do $$ declare f text; begin
  foreach f in array array['pi_legacy_import_workspace()', 'pi_legacy_reconcile()', 'pi_legacy_state_counts()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant execute on function %s to service_role', f); end if;
  end loop;
end $$;
notify pgrst, 'reload schema';
