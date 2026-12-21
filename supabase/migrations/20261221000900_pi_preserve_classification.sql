-- Parts Intelligence Phase 9A: evidence and classification preservation. Replaces THREE functions (pi_ingest_vehicle_part, pi_ingest_competitor, pi_ingest_evidence; no table, column or index changes), so it is additive and idempotent.
-- Why a migration: the merge rule lives inside these SQL functions; the engine cannot make the decision atomically from outside them.
-- Rules after this migration, when a later run reports on a row that already exists:
--   * a new 'unknown' classification never replaces an existing classification (the stronger one stays; its evidence pointer stays; the new observation remains as its own evidence row);
--   * 'unknown' is never promoted by a merge (promotion needs a deliberate step);
--   * two different positive classes still collapse to 'unknown' (a conflict);
--   * competitor rows keep their fetched-page evidence and basis when a later run only has weaker evidence.
-- Nothing is deleted. Evidence of a different verification class is stored as its own row instead of overwriting (see pi_ingest_evidence below).
create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_old text; v_keep boolean := false; v_withheld boolean := false; v_pos text := coalesce(nullif(p->>'position', ''), 'unspecified');
        v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_comp text := nullif(p->>'component', '');
        v_app text := coalesce(nullif(p->>'applicability', ''), 'ambiguous');
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, evidence_id, component, applicability)
    values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, v_pos, v_ev, v_comp, v_app)
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then
    select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid and position = v_pos;
    select component into v_old from pi_vehicle_parts where id = v_id;
    v_keep := v_comp = 'unknown' and v_old is not null and v_old <> 'unknown';       -- a new 'unknown' observation never replaces a stronger classification
    v_withheld := v_old = 'unknown' and v_comp is not null and v_comp <> 'unknown';   -- and nothing is promoted out of 'unknown' by a merge
    update pi_vehicle_parts vp set
      evidence_id = case when v_keep then vp.evidence_id when v_ev is not null and (vp.evidence_id is null or (select confidence from pi_evidence where id = v_ev) > (select confidence from pi_evidence where id = vp.evidence_id)) then v_ev else vp.evidence_id end,
      component = case when v_comp is null then vp.component when vp.component is null then v_comp when vp.component = v_comp then vp.component when v_comp = 'unknown' then vp.component when vp.component = 'unknown' then vp.component else 'unknown' end,
      applicability = case when pi_appl_rank(v_app) > pi_appl_rank(vp.applicability) then v_app else vp.applicability end
     where vp.id = v_id;
  end if;
  return jsonb_build_object('id', v_id, 'preserved_classification', v_keep, 'promotion_withheld', v_withheld, 'kept_component', case when v_keep or v_withheld then v_old end);
end $$;

create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_keep boolean := false; v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean;
        v_price numeric := (p->>'price')::numeric; v_changed boolean := false; v uuid;
        v_comp text := nullif(p->>'component', ''); v_app text := nullif(p->>'applicability', ''); v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_basis text := nullif(p->>'basis', '');
begin
  if nullif(p->>'url', '') is not null then select * into c from pi_competitor_products where url_norm = pi_norm_url(p->>'url'); end if;
  if c.id is null and pi_norm_pn(p->>'part_number') is not null then
    select * into c from pi_competitor_products where part_number_norm = pi_norm_pn(p->>'part_number')
       and coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(v_mfr, '00000000-0000-0000-0000-000000000000'::uuid);
  end if;
  existed := c.id is not null;
  if not existed then
    insert into pi_competitor_products (manufacturer_id, name, part_number, url, price, currency, price_observed_at, claimed_fitment, dimensions, materials, construction,
                                        adjustability, included_hardware, availability, warranty, source_id, our_product_id, component, applicability, evidence_id, basis)
      values (v_mfr, p->>'name', nullif(p->>'part_number', ''), nullif(p->>'url', ''), v_price, coalesce(p->>'currency', 'USD'), case when v_price is not null then now() end,
              nullif(p->>'claimed_fitment', ''), coalesce(p->'dimensions', '{}'::jsonb), nullif(p->>'materials', ''), nullif(p->>'construction', ''), nullif(p->>'adjustability', ''),
              nullif(p->>'included_hardware', ''), nullif(p->>'availability', ''), nullif(p->>'warranty', ''), nullif(p->>'source_id', '')::uuid, nullif(p->>'our_product_id', '')::uuid,
              v_comp, v_app, v_ev, v_basis)
      returning * into c;
    v_changed := v_price is not null;
  else
    v_changed := v_price is not null and c.price is distinct from v_price;
    v_keep := v_comp = 'unknown' and c.component is not null and c.component <> 'unknown';   -- a new 'unknown' observation never replaces a stronger classification or its evidence
    update pi_competitor_products set
      price = coalesce(v_price, price), price_observed_at = case when v_price is not null then now() else price_observed_at end,
      claimed_fitment = coalesce(nullif(p->>'claimed_fitment', ''), claimed_fitment), materials = coalesce(nullif(p->>'materials', ''), materials),
      construction = coalesce(nullif(p->>'construction', ''), construction), adjustability = coalesce(nullif(p->>'adjustability', ''), adjustability),
      included_hardware = coalesce(nullif(p->>'included_hardware', ''), included_hardware), availability = coalesce(nullif(p->>'availability', ''), availability),
      warranty = coalesce(nullif(p->>'warranty', ''), warranty), dimensions = dimensions || coalesce(p->'dimensions', '{}'::jsonb),
      source_id = coalesce(nullif(p->>'source_id', '')::uuid, source_id),
      component = case when v_comp is null then component when component is null then v_comp when component = v_comp then component when v_comp = 'unknown' then component when component = 'unknown' then component else 'unknown' end,
      applicability = case when v_app is null then applicability when applicability is null or pi_appl_rank(v_app) > pi_appl_rank(applicability) then v_app else applicability end,
      evidence_id = case when v_ev is null or v_keep or (basis = 'full_page' and coalesce(v_basis, '') <> 'full_page') then evidence_id else v_ev end,
      basis = case when v_basis is null or v_keep or (basis = 'full_page' and v_basis <> 'full_page') then basis else v_basis end
     where id = c.id returning * into c;
  end if;
  if v_price is not null then
    insert into pi_competitor_price_history (competitor_product_id, price, currency, source_id) values (c.id, v_price, c.currency, nullif(p->>'source_id', '')::uuid);
  end if;
  for v in select (x)::uuid from jsonb_array_elements_text(coalesce(p->'vehicle_ids', '[]'::jsonb)) x loop
    insert into pi_competitor_applications (competitor_product_id, vehicle_id) values (c.id, v) on conflict do nothing;
  end loop;
  perform pi_item(v_proj, 'competitor_product', c.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', c.id, 'existing', existed, 'price_changed', v_changed, 'preserved_classification', v_keep);
end $$;

-- Evidence history is append-only in spirit: an observation is never rewritten by one of a different verification class.
-- Same source + same claim used to reuse one row and replace its `extracted` (basis, passage, component), so a later snippet-only run erased an earlier fetched-page record.
-- Now a refresh only touches a row of the SAME class (verified full_page vs everything else); a differing class is stored as its own row (claim suffixed ' [verified page]' / ' [unverified observation]'). Empty `extracted` keeps the old reuse behaviour (nothing is overwritten).
create or replace function pi_ingest_evidence(p jsonb) returns jsonb language plpgsql as $$
declare v_src uuid := nullif(p->>'source_id', '')::uuid; v_proj uuid := nullif(p->>'project_id', '')::uuid; e pi_evidence; v_prev timestamptz;
        v_has boolean := p->'extracted' is not null and p->'extracted' <> '{}'::jsonb; v_ver boolean := coalesce(p->'extracted'->>'basis', '') = 'full_page';
        v_plain text := p->>'claim'; v_claim text; v_sfx text;
begin
  v_sfx := case when v_ver then ' [verified page]' else ' [unverified observation]' end;     -- the unique index is (source, claim); a different class gets its own claim text, so it is its own row
  v_claim := v_plain;
  if v_src is not null then
    select * into e from pi_evidence where source_id = v_src and pi_norm_txt(claim) in (pi_norm_txt(v_plain), pi_norm_txt(v_plain || v_sfx))
       and (not v_has or (coalesce(extracted->>'basis', '') = 'full_page') = v_ver)
     order by (claim = v_plain) desc, created_at limit 1 for update;
    if e.id is null and v_has and exists (select 1 from pi_evidence where source_id = v_src and pi_norm_txt(claim) = pi_norm_txt(v_plain)) then v_claim := v_plain || v_sfx; end if;
  elsif p->>'evidence_type' = 'manual_note' then      -- notes without a web source (e.g. imported legacy records): same note = same evidence, so re-imports do not multiply rows
    select * into e from pi_evidence where source_id is null and evidence_type = 'manual_note' and pi_norm_txt(claim) = pi_norm_txt(v_plain) order by created_at limit 1 for update;
  end if;
  if e.id is not null then
    v_prev := e.retrieved_at;
    update pi_evidence set retrieved_at = now(), confidence = least(100, greatest(confidence, (p->>'confidence')::smallint)),
           extracted = case when not v_has then extracted else p->'extracted' end where id = e.id returning * into e;
    perform pi_item(v_proj, 'evidence', e.id, 'refreshed');
    return jsonb_build_object('id', e.id, 'reused', true, 'previous_retrieved_at', v_prev);
  end if;
  insert into pi_evidence (source_id, project_id, evidence_type, claim, extracted, quote, confidence)
    values (v_src, v_proj, (p->>'evidence_type')::pi_evidence_type, v_claim, coalesce(p->'extracted', '{}'::jsonb), left(p->>'quote', 400), (p->>'confidence')::smallint)
    returning * into e;
  perform pi_item(v_proj, 'evidence', e.id, 'created');
  return jsonb_build_object('id', e.id, 'reused', false);
end $$;

revoke all on function pi_ingest_vehicle_part(jsonb) from public, anon, authenticated;
revoke all on function pi_ingest_competitor(jsonb), pi_ingest_evidence(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_ingest_vehicle_part(jsonb), pi_ingest_competitor(jsonb), pi_ingest_evidence(jsonb) to service_role;
  end if;
end $$;
