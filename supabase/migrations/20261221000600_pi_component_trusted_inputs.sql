-- Phase 6 fixes from the live validation runs. Additive and idempotent; touches only pi_* objects.
--  1. each OEM part found for a vehicle is classified (link rod / sensor with link / sensor only / unknown) and points at the evidence behind it
--  2. trusted domains: manufacturer / OEM-catalog domains AND retailer domains are kept apart (a retailer is never "manufacturer")
--  3. pi_opportunity_inputs exposes what the opportunity gate needs: component, evidence confidence, competitor name/url/price verification

alter table pi_vehicle_parts add column if not exists component text;
alter table pi_vehicle_parts add column if not exists evidence_id uuid references pi_evidence(id) on delete restrict;
do $$ begin
  alter table pi_vehicle_parts add constraint pi_vehicle_parts_component_check
    check (component is null or component in ('link_rod', 'sensor_with_link', 'sensor_only', 'unknown'));
exception when duplicate_object then null; end $$;

-- trusted domains may now also be retailers
alter table pi_trusted_domains drop constraint if exists pi_trusted_domains_source_type_check;
alter table pi_trusted_domains add constraint pi_trusted_domains_source_type_check
  check (source_type in ('oem_catalog', 'oem_doc', 'manufacturer', 'spec_database', 'retailer'));

insert into pi_trusted_domains (domain, source_type, note) values
  ('audi.com',          'manufacturer', 'Audi AG - manufacturer site'),
  ('parts.audiusa.com', 'oem_catalog',  'Audi of America OEM parts catalog (a part-number listing, not a measurement)'),
  ('volkswagen.com',    'manufacturer', 'Volkswagen AG - manufacturer site'),
  ('ecstuning.com',     'retailer',     'ECS Tuning - RETAILER. Evidence from here is retailer evidence, never manufacturer verification.'),
  ('fcpeuro.com',       'retailer',     'FCP Euro - RETAILER. Evidence from here is retailer evidence, never manufacturer verification.')
on conflict (domain) do nothing;

-- ingest: a vehicle part now carries its component class and the evidence it rests on.
-- A later finding keeps the stronger evidence; two different classifications for one row fall back to 'unknown'.
create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_pos text := coalesce(nullif(p->>'position', ''), 'unspecified');
        v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_comp text := nullif(p->>'component', '');
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, evidence_id, component)
    values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, v_pos, v_ev, v_comp)
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then
    select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid and position = v_pos;
    update pi_vehicle_parts vp set
      evidence_id = case when v_ev is not null and (vp.evidence_id is null or (select confidence from pi_evidence where id = v_ev) > (select confidence from pi_evidence where id = vp.evidence_id)) then v_ev else vp.evidence_id end,
      component = case when v_comp is null then vp.component when vp.component is null then v_comp when vp.component = v_comp then vp.component else 'unknown' end
     where vp.id = v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function pi_opportunity_inputs(p jsonb) returns jsonb language plpgsql stable as $$
declare v_susp text := nullif(p->>'suspension_system', ''); v_out jsonb;
begin
  select jsonb_build_object(
    'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'make', v.make, 'model', v.model, 'chassis_code', v.chassis_code, 'year_from', v.year_from, 'year_to', v.year_to)), '[]'::jsonb)
                   from pi_vehicles v where v_susp is null or pi_norm_txt(v.suspension_system) = pi_norm_txt(v_susp)),
    'our_parts', (select coalesce(jsonb_agg(distinct jsonb_build_object('part_number_id', r.part_number_id, 'product_id', r.product_id, 'tgk_sku', pr.tgk_sku)), '[]'::jsonb)
                    from pi_product_oem_refs r join pi_products pr on pr.id = r.product_id where pr.kind = 'tgk'),
    'vehicle_parts', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', vp.vehicle_id, 'part_number_id', vp.part_number_id, 'status', vp.status, 'component', vp.component,
                        'evidence_confidence', e.confidence, 'evidence_type', e.evidence_type)), '[]'::jsonb)
                        from pi_vehicle_parts vp left join pi_evidence e on e.id = vp.evidence_id),
    'crossrefs', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'left', c.left_part_id, 'right', c.right_part_id, 'relation', c.relation, 'status', c.status, 'confidence', c.confidence,
                    'strong', exists (select 1 from pi_crossref_evidence ce join pi_evidence e on e.id = ce.evidence_id where ce.crossref_id = c.id and ce.stance = 'supports'
                                        and e.evidence_type in ('manufacturer', 'oem_doc', 'measurement', 'installation')))), '[]'::jsonb) from pi_crossrefs c),
    'competitors', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', ca.vehicle_id, 'competitor_id', cp.id, 'price', cp.price, 'price_observed_at', cp.price_observed_at,
                        'name', cp.name, 'url', cp.url, 'manufacturer', m.name,
                        'price_verified', cp.price is not null and exists (select 1 from pi_evidence e where e.source_id = cp.source_id and e.evidence_type not in ('ai_summary', 'platform_inference', 'manual_note')))), '[]'::jsonb)
                      from pi_competitor_applications ca join pi_competitor_products cp on cp.id = ca.competitor_product_id left join pi_manufacturers m on m.id = cp.manufacturer_id),
    'coverage', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', rc.vehicle_id, 'topic', rc.topic, 'outcome', rc.outcome, 'researched_at', rc.researched_at)), '[]'::jsonb) from pi_research_coverage rc)
  ) into v_out;
  return v_out;
end $$;

-- same privileges as the other engine functions (the replacement keeps existing grants; this is idempotent)
revoke all on function pi_ingest_vehicle_part(jsonb) from public, anon, authenticated;
revoke all on function pi_opportunity_inputs(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_ingest_vehicle_part(jsonb) to service_role;
    grant execute on function pi_opportunity_inputs(jsonb) to service_role;
  end if;
end $$;

-- A retailer listing (or any non-manufacturer source) can never back a manufacturer / OEM-document verification.
-- Previously any "non-inferred" evidence satisfied verified_manufacturer; now the evidence TYPE must match the claim.
create or replace function pi_check_application_evidence() returns trigger language plpgsql as $$
begin
  if new.status in ('verified_manufacturer', 'verified_oem_doc', 'verified_measurement', 'verified_installation', 'strong_evidence') then
    if not exists (select 1 from pi_application_evidence ae join pi_evidence e on e.id = ae.evidence_id
                   where ae.application_id = new.id and ae.stance = 'supports' and e.evidence_type not in ('platform_inference', 'ai_summary')
                     and case new.status
                           when 'verified_manufacturer' then e.evidence_type in ('manufacturer', 'oem_doc')
                           when 'verified_oem_doc'      then e.evidence_type in ('oem_doc', 'manufacturer')
                           when 'verified_measurement'  then e.evidence_type = 'measurement'
                           when 'verified_installation' then e.evidence_type = 'installation'
                           else true end) then
      raise exception 'application % is marked % but has no supporting evidence of a matching type (a retailer listing is not manufacturer verification)', new.id, new.status using errcode = '23514';
    end if;
  end if;
  return null;
end $$;
