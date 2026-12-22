-- PIC: research never silently replaces saved competitor information. Requires 005000. NOT APPLIED to any hosted database.
--  * every sighting of a listing is kept (append-only)
--  * an empty field is filled; a different value waits as a proposed change for an administrator to accept or keep
--  * a saved page reading is never rewritten: a different reading is a new row
-- Adds tables, triggers and functions. It changes no saved values; it copies each existing listing into history once.
do $$ begin if to_regprocedure('pi_is_protected(uuid)') is null then raise exception 'PI_MIGRATE: apply 005000 first'; end if; end $$;

create table if not exists pi_competitor_observations (
  id uuid primary key default gen_random_uuid(),
  competitor_product_id uuid not null,                       -- no link enforced: history outlives the listing
  origin text not null check (origin in ('research', 'baseline')),
  seen_at timestamptz not null default clock_timestamp(),
  source_id uuid, evidence_id uuid, project_id uuid,          -- plain ids: history outlives what it points at
  payload jsonb not null
);
create index if not exists pi_competitor_observations_ix on pi_competitor_observations (competitor_product_id, seen_at desc);

create table if not exists pi_competitor_changes (
  id uuid primary key default gen_random_uuid(),
  competitor_product_id uuid not null,
  field text not null,
  current_value jsonb, proposed_value jsonb not null,
  source_id uuid, evidence_id uuid, basis text,
  seen_at timestamptz not null default clock_timestamp(),
  status text not null default 'pending' check (status in ('pending', 'accepted', 'kept')),
  decided_by uuid, decided_at timestamptz, note text
);
create index if not exists pi_competitor_changes_ix on pi_competitor_changes (status, competitor_product_id);

create or replace function pi_history_is_permanent() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and tg_table_name = 'pi_competitor_changes' then
    if old.status = 'pending' and (to_jsonb(new) - '{status,decided_by,decided_at,note}'::text[]) = (to_jsonb(old) - '{status,decided_by,decided_at,note}'::text[]) then return new; end if;
  end if;
  raise exception 'PI_HISTORY_KEPT: competitor history cannot be edited or deleted';
end $$;
create or replace trigger pi_competitor_observations_keep before update or delete on pi_competitor_observations for each row execute function pi_history_is_permanent();
create or replace trigger pi_competitor_observations_trunc before truncate on pi_competitor_observations for each statement execute function pi_history_is_permanent();
create or replace trigger pi_competitor_changes_keep before update or delete on pi_competitor_changes for each row execute function pi_history_is_permanent();
create or replace trigger pi_competitor_changes_trunc before truncate on pi_competitor_changes for each statement execute function pi_history_is_permanent();

-- The rule, enforced on the table itself so an older research service cannot get round it.
-- Runs for application roles only (research and signed-in users). Reviewed database maintenance is not affected.
create or replace function pi_hold_changes() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare s jsonb := nullif(current_setting('pi.sighting', true), '')::jsonb;
        o jsonb := to_jsonb(old); n jsonb := to_jsonb(new); k text; held jsonb := '[]'; h jsonb; newly_priced boolean;
begin
  -- (a price with no currency, or a code that is not real, is left for the table's own rule to refuse)
  if old.price is not null and (new.price, new.currency) is distinct from (old.price, old.currency) and (new.currency is null or pi_valid_currency(new.currency))
     and not (new.price is not null and new.currency is null) then
    held := held || jsonb_build_array(jsonb_build_object('field', 'price', 'current', jsonb_build_object('price', old.price, 'currency', old.currency),
                                                         'proposed', jsonb_build_object('price', new.price, 'currency', new.currency)));
    new.price := old.price; new.currency := old.currency; new.price_observed_at := old.price_observed_at;
  end if;
  newly_priced := old.price is null and new.price is not null;
  foreach k in array array['claimed_fitment', 'materials', 'construction', 'adjustability', 'included_hardware', 'availability', 'warranty'] loop
    if nullif(btrim(o->>k), '') is not null and n->k is distinct from o->k then
      if pi_norm_txt(n->>k) is distinct from pi_norm_txt(o->>k) then
        held := held || jsonb_build_array(jsonb_build_object('field', k, 'current', o->k, 'proposed', n->k));
      end if;
      new := jsonb_populate_record(new, jsonb_build_object(k, o->k));
    end if;
  end loop;
  for k in select jsonb_object_keys(old.dimensions) loop
    if new.dimensions->k is distinct from old.dimensions->k then
      held := held || jsonb_build_array(jsonb_build_object('field', 'dimensions.' || k, 'current', old.dimensions->k, 'proposed', new.dimensions->k));
    end if;
  end loop;
  new.dimensions := coalesce(new.dimensions, '{}') || old.dimensions;
  -- type and fit level are PIC's own judgement and keep following the existing evidence rules (fit only goes up, a clash
  -- of types becomes unknown, locks still apply). The page reading behind the record moves only when nothing disagrees.
  if jsonb_array_length(held) > 0 then
    if new.component is distinct from old.component and new.component <> 'unknown' then
      held := held || jsonb_build_array(jsonb_build_object('field', 'component', 'current', o->'component', 'proposed', n->'component'));
      new.component := old.component;
    end if;
    if new.applicability is distinct from old.applicability then
      held := held || jsonb_build_array(jsonb_build_object('field', 'applicability', 'current', o->'applicability', 'proposed', n->'applicability'));
      new.applicability := old.applicability;
    end if;
    new.evidence_id := old.evidence_id; new.basis := old.basis; new.source_id := coalesce(old.source_id, new.source_id);
  else
    if old.source_id is not null and not newly_priced then new.source_id := old.source_id; end if;
    if old.evidence_id is not null and new.evidence_id is distinct from old.evidence_id
       and not (newly_priced or ((new.component is distinct from old.component or new.applicability is distinct from old.applicability
                                  or (new.basis = 'full_page' and old.basis is distinct from 'full_page'))
                                 and (old.price is null or s->>'price' is not null or old.basis is distinct from 'full_page'))) then
      new.evidence_id := old.evidence_id; new.basis := old.basis;
    end if;
  end if;
  for h in select * from jsonb_array_elements(held) loop
    if h->'proposed' is not null and h->'proposed' <> 'null'::jsonb and not exists (select 1 from pi_competitor_changes c
         where c.competitor_product_id = old.id and c.field = h->>'field' and c.proposed_value = h->'proposed' and c.status in ('pending', 'kept')) then
      insert into pi_competitor_changes (competitor_product_id, field, current_value, proposed_value, source_id, evidence_id, basis)
        values (old.id, h->>'field', h->'current', h->'proposed', nullif(s->>'source_id', '')::uuid, nullif(s->>'evidence_id', '')::uuid, nullif(s->>'basis', ''));
    end if;
  end loop;
  return new;
end $$;
-- named to run after pi_competitor_products_guard; the role test has to be in WHEN so it sees the writer, not this function's owner
create or replace trigger pi_competitor_products_hold before update on pi_competitor_products
  for each row when (current_user in ('anon', 'authenticated', 'service_role')) execute function pi_hold_changes();

create or replace function pi_record_sighting(c uuid, p jsonb) returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_cur text := upper(nullif(btrim(p->>'currency'), ''));
begin
  -- the ingest step logs a price that matches the record; a price that is waiting for a person is still an observed price
  if p->>'price' is not null and pi_valid_currency(v_cur) and not exists (select 1 from pi_competitor_products x where x.id = c and x.price = (p->>'price')::numeric(10,2) and x.currency = v_cur) then
    insert into pi_competitor_price_history (competitor_product_id, price, currency, source_id) values (c, (p->>'price')::numeric, v_cur, nullif(p->>'source_id', '')::uuid);
  end if;
  insert into pi_competitor_observations (competitor_product_id, origin, source_id, evidence_id, project_id, payload)
    values (c, 'research', nullif(p->>'source_id', '')::uuid, nullif(p->>'evidence_id', '')::uuid, nullif(p->>'project_id', '')::uuid, p);
end $$;

-- keep the 005000 ingest as it is and put the history step around it
do $$ begin
  if position('pi_ingest_competitor_core' in pg_get_functiondef('pi_ingest_competitor(jsonb)'::regprocedure)) = 0 then
    drop function if exists pi_ingest_competitor_core(jsonb);
    alter function pi_ingest_competitor(jsonb) rename to pi_ingest_competitor_core;
  end if;
end $$;
create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare r jsonb;
begin
  perform set_config('pi.sighting', p::text, true);
  r := pi_ingest_competitor_core(p);
  perform set_config('pi.sighting', '', true);
  -- a listing held as a possible duplicate of a protected record is not a sighting of that record
  if not coalesce((r->>'held')::boolean, false) then perform pi_record_sighting((r->>'id')::uuid, p); end if;
  return r;
end $$;

-- same as 005000 except for competitor listing readings: one is reused only when it says the same thing, and it is never rewritten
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
       and (not v_has or (coalesce(extracted->>'basis', '') = 'full_page') = v_ver)
       and (not v_has or v_plain not ilike 'competitor listing:%'          -- a competitor reading is never rewritten
            or (x.extracted - '{retrieved_at,page_http_status,fetch_reason}'::text[] = (p->'extracted') - '{retrieved_at,page_http_status,fetch_reason}'::text[]
                and (p->>'quote' is null or x.quote = left(p->>'quote', 400))))
       and not pi_evidence_is_protected(x.id)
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
           extracted = case when not v_has or v_plain ilike 'competitor listing:%' then extracted else p->'extracted' end where id = e.id returning * into e;
    perform pi_item(v_proj, 'evidence', e.id, 'refreshed');
    return jsonb_build_object('id', e.id, 'reused', true, 'previous_retrieved_at', v_prev);
  end if;
  insert into pi_evidence (source_id, project_id, evidence_type, claim, extracted, quote, confidence)
    values (v_src, v_proj, (p->>'evidence_type')::pi_evidence_type, v_claim, coalesce(p->'extracted', '{}'::jsonb), left(p->>'quote', 400), (p->>'confidence')::smallint)
    returning * into e;
  perform pi_item(v_proj, 'evidence', e.id, 'created');
  return jsonb_build_object('id', e.id, 'reused', false);
end $$;

-- an administrator decides what a proposed value does
create or replace function pi_decide_change(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare ch pi_competitor_changes; c pi_competitor_products; d text := p->>'decision'; k text;
begin
  if auth.uid() is null or not pi_is_admin() then raise exception 'PI_REVIEWER: only a signed-in administrator can decide'; end if;
  if d is null or d not in ('accept', 'keep') then raise exception 'PI_DECISION: choose accept or keep'; end if;
  select * into ch from pi_competitor_changes where id = (p->>'change_id')::uuid for update;
  if ch.id is null or ch.status <> 'pending' then raise exception 'PI_DECISION: this change is not waiting'; end if;
  if d = 'accept' then
    select * into c from pi_competitor_products where id = ch.competitor_product_id for update;
    if pi_is_protected(c.id) then raise exception 'PI_PROTECTED: this record is locked; it can only be kept as it is'; end if;
    if ch.field = 'price' then
      update pi_competitor_products set price = (ch.proposed_value->>'price')::numeric, currency = ch.proposed_value->>'currency', price_observed_at = ch.seen_at,
             source_id = coalesce(ch.source_id, source_id), evidence_id = ch.evidence_id, basis = ch.basis where id = c.id;
    elsif ch.field like 'dimensions.%' then
      k := substr(ch.field, 12);
      update pi_competitor_products set dimensions = dimensions || jsonb_build_object(k, ch.proposed_value) where id = c.id;
    elsif ch.field = 'component' then
      update pi_competitor_products set component = ch.proposed_value #>> '{}', evidence_id = coalesce(ch.evidence_id, evidence_id), basis = coalesce(ch.basis, basis) where id = c.id;
      if (select component from pi_competitor_products where id = c.id) is distinct from ch.proposed_value #>> '{}' then
        raise exception 'PI_IDENTITY: that type needs a verified product identity'; end if;
    elsif ch.field in ('applicability', 'claimed_fitment', 'materials', 'construction', 'adjustability', 'included_hardware', 'availability', 'warranty') then
      execute format('update pi_competitor_products set %I = $1 where id = $2', ch.field) using ch.proposed_value #>> '{}', c.id;
    else raise exception 'PI_DECISION: unknown field %', ch.field;
    end if;
  end if;
  update pi_competitor_changes set status = case d when 'accept' then 'accepted' else 'kept' end, decided_by = auth.uid(), decided_at = now(), note = nullif(btrim(p->>'note'), '') where id = ch.id;
  return jsonb_build_object('id', ch.id, 'status', case d when 'accept' then 'accepted' else 'kept' end);
end $$;

-- access: staff read; nobody writes these tables directly
do $$ declare t text; begin
  foreach t in array array['pi_competitor_observations', 'pi_competitor_changes'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from public, anon, authenticated, service_role', t);
    execute format('grant select on %I to authenticated, service_role', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_staff())', t || '_read', t);
  end loop;
end $$;
revoke all on function pi_hold_changes() from public, anon, authenticated, service_role;
revoke all on function pi_record_sighting(uuid, jsonb), pi_ingest_competitor(jsonb), pi_ingest_competitor_core(jsonb), pi_ingest_evidence(jsonb), pi_decide_change(jsonb) from public, anon, authenticated, service_role;
grant execute on function pi_record_sighting(uuid, jsonb), pi_ingest_competitor(jsonb), pi_ingest_competitor_core(jsonb), pi_ingest_evidence(jsonb) to service_role;
grant execute on function pi_decide_change(jsonb) to authenticated;

-- what is saved today becomes the first history entry (adds rows only)
insert into pi_competitor_observations (competitor_product_id, origin, seen_at, source_id, evidence_id, payload)
  select c.id, 'baseline', c.updated_at, c.source_id, c.evidence_id, to_jsonb(c) from pi_competitor_products c
   where not exists (select 1 from pi_competitor_observations o where o.competitor_product_id = c.id and o.origin = 'baseline');
