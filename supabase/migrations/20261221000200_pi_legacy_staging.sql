-- Parts Intelligence: staging functions for the legacy workspace records (tgk_llv_v1, tgk_skus_v1, tgk_mapper_v2, tgk_mm_v1).
-- Uses the stage 1 tables pi_import_batches / pi_legacy_records. Raw records are kept exactly as exported with their original
-- identifiers, as UNVERIFIED historical reference data. The workspace rows themselves are never read or written here.
-- Creates only functions. Idempotent.
create or replace function pi_legacy_begin(p jsonb) returns uuid language plpgsql as $$
declare v_tool text := case p->>'source_key' when 'tgk_llv_v1' then 'lowering_link' when 'tgk_mapper_v2' then 'crossref_mapper' when 'tgk_mm_v1' then 'motor_mount'
                                             when 'tgk_skus_v1' then 'sku_map' end; v uuid;
begin
  if v_tool is null then raise exception 'unknown workspace key %', p->>'source_key'; end if;
  insert into pi_import_batches (tool, counts) values (v_tool, jsonb_build_object('source_key', p->>'source_key', 'label', p->>'label')) returning id into v;
  return v;
end $$;

-- stage one record. Same content already staged (any earlier batch) = duplicate; same original id with different content = conflict;
-- a repeated id inside one export keeps both records (the second is stored as "<id>#2").
create or replace function pi_legacy_stage(p jsonb) returns jsonb language plpgsql as $$
declare v_batch uuid := (p->>'batch_id')::uuid; v_tool text; v_id text := p->>'legacy_id'; v_key text; v_prev pi_legacy_records; v_n int; v_out text; v_note text; v_row uuid;
begin
  select tool into v_tool from pi_import_batches where id = v_batch;
  if v_tool is null then raise exception 'unknown import batch'; end if;
  select count(*) into v_n from pi_legacy_records where batch_id = v_batch and tool = v_tool and (legacy_id = v_id or legacy_id like v_id || '#%');
  v_key := case when v_n = 0 then v_id else v_id || '#' || (v_n + 1) end;
  select * into v_prev from pi_legacy_records where tool = v_tool and payload = p->'payload' and batch_id <> v_batch order by created_at limit 1;
  if v_prev.id is not null then v_out := 'duplicate'; v_note := 'identical to record ' || v_prev.id;
  else
    select * into v_prev from pi_legacy_records where tool = v_tool and (legacy_id = v_id or legacy_id like v_id || '#%') and payload <> p->'payload' order by created_at limit 1;
    if v_prev.id is not null then v_out := 'conflict'; v_note := 'same original id as record ' || v_prev.id || ' but different content';
    else v_out := 'imported'; end if;
  end if;
  if v_n > 0 then v_note := coalesce(v_note || '; ', '') || 'repeated original id in the same export'; end if;
  insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome, note) values (v_batch, v_tool, v_key, p->'payload', v_out, v_note) returning id into v_row;
  return jsonb_build_object('status', v_out, 'id', v_row, 'legacy_id', v_key, 'original_id', v_id);
end $$;

create or replace function pi_legacy_finish(p jsonb) returns void language sql as
$$ update pi_import_batches set counts = counts || coalesce(p->'counts', '{}'::jsonb) where id = (p->>'batch_id')::uuid $$;

do $$ declare f text; begin
  foreach f in array array['pi_legacy_begin(jsonb)', 'pi_legacy_stage(jsonb)', 'pi_legacy_finish(jsonb)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant execute on function %s to service_role', f); end if;
  end loop;
end $$;
