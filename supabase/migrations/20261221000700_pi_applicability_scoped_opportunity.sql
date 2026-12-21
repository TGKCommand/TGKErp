-- Phase 8 backend corrections. Additive and idempotent; touches only pi_* objects; no data is deleted or rewritten.
--  1. pi_vehicle_parts.applicability: does the source page say the part fits THIS vehicle (confirmed / family_only / ambiguous). Existing rows become 'ambiguous' (never verified for fitment).
--  2. pi_competitor_products gets the component class, fitment level, the evidence row and the evidence basis behind the listing (all nullable: older rows stay as they are, and read as unclassified).
--  3. ingest functions carry the new fields; a later finding can only strengthen applicability, and two different component classes fall back to 'unknown'.
--  4. pi_opportunity_inputs can be scoped to one target vehicle (vehicle_id): that vehicle's parts, cross-references, competitor applications and coverage only. Competitors count only when classed link_rod.

alter table pi_vehicle_parts add column if not exists applicability text not null default 'ambiguous';
do $$ begin
  alter table pi_vehicle_parts add constraint pi_vehicle_parts_applicability_check check (applicability in ('confirmed', 'family_only', 'ambiguous'));
exception when duplicate_object then null; end $$;

alter table pi_competitor_products add column if not exists component text;
alter table pi_competitor_products add column if not exists applicability text;
alter table pi_competitor_products add column if not exists evidence_id uuid references pi_evidence(id) on delete set null;
alter table pi_competitor_products add column if not exists basis text;
do $$ begin
  alter table pi_competitor_products add constraint pi_competitor_component_check check (component is null or component in ('link_rod', 'sensor_with_link', 'sensor_only', 'unknown'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table pi_competitor_products add constraint pi_competitor_applicability_check check (applicability is null or applicability in ('confirmed', 'family_only', 'ambiguous'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table pi_competitor_products add constraint pi_competitor_basis_check check (basis is null or basis in ('full_page', 'page_mismatch', 'search_snippet', 'url_only', 'inaccessible'));
exception when duplicate_object then null; end $$;

create or replace function pi_appl_rank(t text) returns int language sql immutable as
$$ select case t when 'confirmed' then 3 when 'family_only' then 2 when 'ambiguous' then 1 else 0 end $$;

create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_pos text := coalesce(nullif(p->>'position', ''), 'unspecified');
        v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_comp text := nullif(p->>'component', '');
        v_app text := coalesce(nullif(p->>'applicability', ''), 'ambiguous');
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, evidence_id, component, applicability)
    values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, v_pos, v_ev, v_comp, v_app)
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then
    select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid and position = v_pos;
    update pi_vehicle_parts vp set
      evidence_id = case when v_ev is not null and (vp.evidence_id is null or (select confidence from pi_evidence where id = v_ev) > (select confidence from pi_evidence where id = vp.evidence_id)) then v_ev else vp.evidence_id end,
      component = case when v_comp is null then vp.component when vp.component is null then v_comp when vp.component = v_comp then vp.component else 'unknown' end,
      applicability = case when pi_appl_rank(v_app) > pi_appl_rank(vp.applicability) then v_app else vp.applicability end
     where vp.id = v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean;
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
    update pi_competitor_products set
      price = coalesce(v_price, price), price_observed_at = case when v_price is not null then now() else price_observed_at end,
      claimed_fitment = coalesce(nullif(p->>'claimed_fitment', ''), claimed_fitment), materials = coalesce(nullif(p->>'materials', ''), materials),
      construction = coalesce(nullif(p->>'construction', ''), construction), adjustability = coalesce(nullif(p->>'adjustability', ''), adjustability),
      included_hardware = coalesce(nullif(p->>'included_hardware', ''), included_hardware), availability = coalesce(nullif(p->>'availability', ''), availability),
      warranty = coalesce(nullif(p->>'warranty', ''), warranty), dimensions = dimensions || coalesce(p->'dimensions', '{}'::jsonb),
      source_id = coalesce(nullif(p->>'source_id', '')::uuid, source_id),
      component = case when v_comp is null then component when component is null then v_comp when component = v_comp then component else 'unknown' end,
      applicability = case when v_app is null then applicability when applicability is null or pi_appl_rank(v_app) > pi_appl_rank(applicability) then v_app else applicability end,
      evidence_id = coalesce(v_ev, evidence_id), basis = coalesce(v_basis, basis)
     where id = c.id returning * into c;
  end if;
  if v_price is not null then
    insert into pi_competitor_price_history (competitor_product_id, price, currency, source_id) values (c.id, v_price, c.currency, nullif(p->>'source_id', '')::uuid);
  end if;
  for v in select (x)::uuid from jsonb_array_elements_text(coalesce(p->'vehicle_ids', '[]'::jsonb)) x loop
    insert into pi_competitor_applications (competitor_product_id, vehicle_id) values (c.id, v) on conflict do nothing;
  end loop;
  perform pi_item(v_proj, 'competitor_product', c.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', c.id, 'existing', existed, 'price_changed', v_changed);
end $$;

create or replace function pi_opportunity_inputs(p jsonb) returns jsonb language plpgsql stable as $$
declare v_susp text := nullif(p->>'suspension_system', ''); v_veh uuid := nullif(p->>'vehicle_id', '')::uuid; v_out jsonb;
begin
  select jsonb_build_object(
    'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'make', v.make, 'model', v.model, 'chassis_code', v.chassis_code, 'year_from', v.year_from, 'year_to', v.year_to)), '[]'::jsonb)
                   from pi_vehicles v where (v_veh is null or v.id = v_veh) and (v_susp is null or pi_norm_txt(v.suspension_system) = pi_norm_txt(v_susp))),
    'our_parts', (select coalesce(jsonb_agg(distinct jsonb_build_object('part_number_id', r.part_number_id, 'product_id', r.product_id, 'tgk_sku', pr.tgk_sku)), '[]'::jsonb)
                    from pi_product_oem_refs r join pi_products pr on pr.id = r.product_id where pr.kind = 'tgk'),
    'vehicle_parts', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', vp.vehicle_id, 'part_number_id', vp.part_number_id, 'status', vp.status, 'component', vp.component, 'applicability', vp.applicability,
                        'evidence_confidence', e.confidence, 'evidence_type', e.evidence_type)), '[]'::jsonb)
                        from pi_vehicle_parts vp left join pi_evidence e on e.id = vp.evidence_id where v_veh is null or vp.vehicle_id = v_veh),
    'crossrefs', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'left', c.left_part_id, 'right', c.right_part_id, 'relation', c.relation, 'status', c.status, 'confidence', c.confidence,
                    'strong', exists (select 1 from pi_crossref_evidence ce join pi_evidence e on e.id = ce.evidence_id where ce.crossref_id = c.id and ce.stance = 'supports'
                                        and e.evidence_type in ('manufacturer', 'oem_doc', 'measurement', 'installation')))), '[]'::jsonb)
                    from pi_crossrefs c where v_veh is null or exists (select 1 from pi_vehicle_parts vp where vp.vehicle_id = v_veh and vp.part_number_id in (c.left_part_id, c.right_part_id))),
    'competitors', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', ca.vehicle_id, 'competitor_id', cp.id, 'price', cp.price, 'price_observed_at', cp.price_observed_at,
                        'name', cp.name, 'url', cp.url, 'manufacturer', m.name,
                        'price_verified', cp.price is not null and cp.basis = 'full_page' and exists (select 1 from pi_evidence e where e.source_id = cp.source_id and e.evidence_type not in ('ai_summary', 'platform_inference', 'manual_note')))), '[]'::jsonb)
                      from pi_competitor_applications ca join pi_competitor_products cp on cp.id = ca.competitor_product_id left join pi_manufacturers m on m.id = cp.manufacturer_id
                     where cp.component = 'link_rod' and (v_veh is null or ca.vehicle_id = v_veh)),
    'coverage', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', rc.vehicle_id, 'topic', rc.topic, 'outcome', rc.outcome, 'researched_at', rc.researched_at)), '[]'::jsonb)
                   from pi_research_coverage rc where v_veh is null or rc.vehicle_id = v_veh)
  ) into v_out;
  return v_out;
end $$;

revoke all on function pi_ingest_vehicle_part(jsonb) from public, anon, authenticated;
revoke all on function pi_ingest_competitor(jsonb) from public, anon, authenticated;
revoke all on function pi_opportunity_inputs(jsonb) from public, anon, authenticated;
revoke all on function pi_appl_rank(text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_ingest_vehicle_part(jsonb) to service_role;
    grant execute on function pi_ingest_competitor(jsonb) to service_role;
    grant execute on function pi_opportunity_inputs(jsonb) to service_role;
    grant execute on function pi_appl_rank(text) to service_role;
  end if;
end $$;
