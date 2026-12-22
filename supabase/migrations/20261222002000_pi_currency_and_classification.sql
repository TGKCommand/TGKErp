-- PIC: (1) a missing currency stays unknown (no USD default) and a price without a currency is not stored;
-- (2) a competitor row that was never classified can be classified later from a fetched page. A row that is 'unknown'
--     because two positive classes disagreed is marked and stays 'unknown'. Vehicle parts are unchanged.
-- Applied to the sandbox 2026-12-22. Not applied to production. Existing rows are not rewritten.
alter table pi_competitor_products alter column currency drop default;
alter table pi_competitor_products add column if not exists component_conflict boolean not null default false;
create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_keep boolean := false; v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean;
        v_cur text := upper(nullif(p->>'currency', '')); v_price numeric := case when nullif(p->>'currency', '') is null then null else (p->>'price')::numeric end; v_changed boolean := false; v uuid;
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
      values (v_mfr, p->>'name', nullif(p->>'part_number', ''), nullif(p->>'url', ''), v_price, v_cur, case when v_price is not null then now() end,
              nullif(p->>'claimed_fitment', ''), coalesce(p->'dimensions', '{}'::jsonb), nullif(p->>'materials', ''), nullif(p->>'construction', ''), nullif(p->>'adjustability', ''),
              nullif(p->>'included_hardware', ''), nullif(p->>'availability', ''), nullif(p->>'warranty', ''), nullif(p->>'source_id', '')::uuid, nullif(p->>'our_product_id', '')::uuid,
              v_comp, v_app, v_ev, v_basis)
      returning * into c;
    v_changed := v_price is not null;
  else
    v_changed := v_price is not null and c.price is distinct from v_price;
    v_keep := v_comp = 'unknown' and c.component is not null and c.component <> 'unknown';   -- a new 'unknown' observation never replaces a stronger classification or its evidence
    update pi_competitor_products set
      currency = case when v_price is not null then v_cur else currency end,
      price = coalesce(v_price, price), price_observed_at = case when v_price is not null then now() else price_observed_at end,
      claimed_fitment = coalesce(nullif(p->>'claimed_fitment', ''), claimed_fitment), materials = coalesce(nullif(p->>'materials', ''), materials),
      construction = coalesce(nullif(p->>'construction', ''), construction), adjustability = coalesce(nullif(p->>'adjustability', ''), adjustability),
      included_hardware = coalesce(nullif(p->>'included_hardware', ''), included_hardware), availability = coalesce(nullif(p->>'availability', ''), availability),
      warranty = coalesce(nullif(p->>'warranty', ''), warranty), dimensions = dimensions || coalesce(p->'dimensions', '{}'::jsonb),
      source_id = coalesce(nullif(p->>'source_id', '')::uuid, source_id),
      component_conflict = component_conflict or coalesce(component <> 'unknown' and v_comp <> 'unknown' and component <> v_comp, false),
      component = case when v_comp is null then component when component is null then v_comp when component = v_comp then component when v_comp = 'unknown' then component
                       when component = 'unknown' then case when not component_conflict and v_basis = 'full_page' then v_comp else component end
                       else 'unknown' end,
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
