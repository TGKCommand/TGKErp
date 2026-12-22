-- Switches off 006000 / 007000 and returns to 005000 behaviour. Deletes nothing: history, proposals, product copy and match
-- decisions stay in their tables. NOTE: after this, research can replace saved competitor values again. Keep research paused.
-- Apply in one transaction (psql -1).
drop trigger if exists pi_competitor_products_hold on pi_competitor_products;
drop function if exists pi_ingest_competitor(jsonb);
alter function pi_ingest_competitor_core(jsonb) rename to pi_ingest_competitor;
create or replace function pi_ingest_evidence(p jsonb) returns jsonb language plpgsql as $$
declare v_src uuid := nullif(p->>'source_id', '')::uuid; v_proj uuid := nullif(p->>'project_id', '')::uuid; e pi_evidence; v_prev timestamptz;
        v_has boolean := p->'extracted' is not null and p->'extracted' <> '{}'::jsonb; v_ver boolean := coalesce(p->'extracted'->>'basis', '') = 'full_page';
        v_plain text := p->>'claim'; v_claim text; v_sfx text; i int := 1;
begin
  v_sfx := case when v_ver then ' [verified page]' else ' [unverified observation]' end;
  v_claim := v_plain;
  if v_src is not null then
    select * into e from pi_evidence x where source_id = v_src and pi_norm_txt(claim) like pi_norm_txt(v_plain) || '%'
       and (pi_norm_txt(claim) in (pi_norm_txt(v_plain), pi_norm_txt(v_plain || v_sfx)) or pi_norm_txt(claim) like pi_norm_txt(v_plain) || ' [observation %')
       and (not v_has or (coalesce(extracted->>'basis', '') = 'full_page') = v_ver) and not pi_evidence_is_protected(x.id)
       and not coalesce(p->'extracted' ? 'fetch_id', false) and not exists (select 1 from pi_engine_evidence g where g.evidence_id = x.id and g.fetch_id is not null)
     order by (claim = v_plain) desc, created_at limit 1 for update;
    if e.id is null then
      if v_has and exists (select 1 from pi_evidence where source_id = v_src and pi_norm_txt(claim) = pi_norm_txt(v_plain)) then v_claim := v_plain || v_sfx; end if;
      while exists (select 1 from pi_evidence where source_id = v_src and pi_norm_txt(claim) = pi_norm_txt(v_claim)) loop
        i := i + 1; v_claim := v_plain || ' [observation ' || i || ']';
      end loop;
    end if;
  elsif p->>'evidence_type' = 'manual_note' then
    select * into e from pi_evidence x where source_id is null and evidence_type = 'manual_note' and pi_norm_txt(claim) = pi_norm_txt(v_plain) and not x.extracted ? 'correction_of' order by created_at limit 1 for update;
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
revoke all on function pi_decide_change(jsonb), pi_load_shop_snapshot(jsonb), pi_set_shop_match(jsonb) from authenticated;
