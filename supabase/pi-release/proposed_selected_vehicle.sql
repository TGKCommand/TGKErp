-- PROPOSED, NOT APPLIED. Needs approval.
-- A research job started from a selected vehicle attaches to that record when make, model, chassis and years still match it.
-- Without vehicle_id, or if the form was edited to a different vehicle, the existing exact match runs unchanged.
-- Existing duplicate rows are not merged or deleted.
create or replace function public.pi_ingest_vehicle(p jsonb) returns jsonb language plpgsql as $function$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; v_id uuid := nullif(p->>'vehicle_id', '')::uuid; r pi_vehicles; existed boolean := false;
begin
  if v_id is not null then
    select * into r from pi_vehicles where id = v_id and pi_norm_txt(make) = pi_norm_txt(p->>'make') and pi_norm_txt(model) = pi_norm_txt(p->>'model')
       and pi_norm_txt(chassis_code) = pi_norm_txt(p->>'chassis_code') and coalesce(year_from, 0) = coalesce((p->>'year_from')::int, 0)
       and coalesce(year_to, 0) = coalesce((p->>'year_to')::int, 0);
    existed := found;
  end if;
  if not existed then
    select * into r from pi_vehicles where pi_norm_txt(make) = pi_norm_txt(p->>'make') and pi_norm_txt(model) = pi_norm_txt(p->>'model')
       and pi_norm_txt(chassis_code) = pi_norm_txt(p->>'chassis_code') and coalesce(year_from, 0) = coalesce((p->>'year_from')::int, 0)
       and coalesce(year_to, 0) = coalesce((p->>'year_to')::int, 0) and pi_norm_txt(engine) = pi_norm_txt(p->>'engine')
       and pi_norm_txt(region) = pi_norm_txt(p->>'region') and pi_norm_txt(suspension_system) = pi_norm_txt(p->>'suspension_system');
    existed := found;
  end if;
  if not existed then
    insert into pi_vehicles (make, model, generation, chassis_code, year_from, year_to, engine, region, suspension_system)
      values (btrim(p->>'make'), btrim(p->>'model'), nullif(p->>'generation', ''), nullif(p->>'chassis_code', ''), (p->>'year_from')::int, (p->>'year_to')::int,
              nullif(p->>'engine', ''), nullif(p->>'region', ''), nullif(p->>'suspension_system', ''))
      returning * into r;
  end if;
  perform pi_item(v_proj, 'vehicle', r.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', r.id, 'existing', existed);
end $function$;
