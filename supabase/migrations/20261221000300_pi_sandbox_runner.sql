-- Parts Intelligence: functions used by the sandbox validation runner (service role only). Creates only functions. Idempotent.
-- pi_start_research_for: start a project on behalf of a named sandbox user (the runner has no browser session).
-- pi_project_report: everything one project found, with sources and quotes, as one json document for manual review.
create or replace function pi_start_research_for(p jsonb) returns jsonb language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', p->>'owner_id', true);       -- auth.uid() inside pi_start_research now resolves to that user
  if not pi_is_staff() then raise exception 'owner is not a staff user' using errcode = '42501'; end if;
  return pi_start_research(p - 'owner_id');
end $$;

create or replace function pi_project_report(p jsonb) returns jsonb language plpgsql stable as $$
declare v uuid := (p->>'project_id')::uuid;
begin
  return jsonb_build_object(
    'project', (select jsonb_build_object('id', id, 'title', title, 'type', research_type, 'status', status, 'input', input) from pi_projects where id = v),
    'steps', (select coalesce(jsonb_agg(jsonb_build_object('seq', s.seq, 'kind', s.kind, 'status', s.status, 'outcome', s.outcome, 'attempts', s.attempts, 'error', s.error, 'output', s.output) order by s.seq), '[]')
                from pi_job_steps s join pi_jobs j on j.id = s.job_id where j.project_id = v),
    'evidence', (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'type', e.evidence_type, 'claim', e.claim, 'quote', e.quote, 'confidence', e.confidence, 'retrieved_at', e.retrieved_at,
                  'source_url', so.url, 'source_title', so.title, 'source_domain', so.domain, 'source_type', so.source_type)), '[]') from pi_evidence e left join pi_sources so on so.id = e.source_id where e.project_id = v),
    'parts', (select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'number', n.number, 'kind', n.kind, 'role', i.role, 'lifecycle', n.lifecycle, 'superseded_by', n.superseded_by)), '[]')
                from pi_project_items i join pi_part_numbers n on n.id = i.target_id where i.project_id = v and i.target_type = 'part_number'),
    'specs', (select coalesce(jsonb_agg(jsonb_build_object('part', n.number, 'key', cs.spec_key, 'value_num', cs.value_num, 'value_text', cs.value_text, 'unit', cs.unit, 'evidence_id', cs.evidence_id)), '[]')
                from pi_project_items i join pi_part_numbers n on n.id = i.target_id join pi_component_specs cs on cs.part_number_id = n.id where i.project_id = v and i.target_type = 'part_number'),
    'vehicle_parts', (select coalesce(jsonb_agg(jsonb_build_object('vehicle', ve.make || ' ' || ve.model || coalesce(' ' || ve.chassis_code, ''), 'part', n.number, 'position', vp.position, 'status', vp.status)), '[]')
                from pi_project_items i join pi_vehicles ve on ve.id = i.target_id join pi_vehicle_parts vp on vp.vehicle_id = ve.id join pi_part_numbers n on n.id = vp.part_number_id where i.project_id = v and i.target_type = 'vehicle'),
    'crossrefs', (select coalesce(jsonb_agg(jsonb_build_object('left', a.number, 'right', b.number, 'relation', c.relation, 'confidence', c.confidence, 'status', c.status, 'notes', c.notes)), '[]')
                from pi_project_items i join pi_crossrefs c on c.id = i.target_id join pi_part_numbers a on a.id = c.left_part_id join pi_part_numbers b on b.id = c.right_part_id where i.project_id = v and i.target_type = 'crossref'),
    'competitors', (select coalesce(jsonb_agg(jsonb_build_object('name', cp.name, 'part_number', cp.part_number, 'url', cp.url, 'price', cp.price, 'price_observed_at', cp.price_observed_at, 'claimed_fitment', cp.claimed_fitment, 'dimensions', cp.dimensions)), '[]')
                from pi_project_items i join pi_competitor_products cp on cp.id = i.target_id where i.project_id = v and i.target_type = 'competitor_product'),
    'coverage', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', vehicle_id, 'topic', topic, 'outcome', outcome)), '[]') from pi_research_coverage where project_id = v),
    'opportunities', (select coalesce(jsonb_agg(jsonb_build_object('title', o.title, 'recommendation', o.recommendation, 'score', o.score, 'confidence', o.confidence, 'breakdown', o.score_breakdown, 'summary', o.summary)), '[]') from pi_opportunities o where o.project_id = v),
    'log', (select coalesce(jsonb_agg(jsonb_build_object('at', l.created_at, 'level', l.level, 'message', l.message) order by l.created_at), '[]') from pi_job_log l join pi_jobs j on j.id = l.job_id where j.project_id = v));
end $$;

do $$ declare f text; begin
  foreach f in array array['pi_start_research_for(jsonb)', 'pi_project_report(jsonb)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant execute on function %s to service_role', f); end if;
  end loop;
end $$;

-- the runner checks staff membership through the existing security-definer helper
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then grant execute on function pi_is_staff() to service_role; end if;
end $$;
