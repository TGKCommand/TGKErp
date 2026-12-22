-- Rollback for 20261222005000. Run in ONE transaction (psql -1). NOT approved to run.
-- Restores the earlier functions and triggers. Deletes NO data: new tables, columns, rows and correction notes stay.
-- It reopens the gaps the review found, so keep research jobs stopped afterwards.
do $$ begin if exists (select 1 from pi_jobs where status in ('queued','running')) then raise exception 'PI_ROLLBACK: research jobs are queued or running'; end if; end $$;
set local check_function_bodies = off;
CREATE OR REPLACE FUNCTION public.pi_guard_disputed_child()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
declare d uuid := pi_open_dispute(new.competitor_product_id);
begin
  if d is null then return new; end if;
  if current_user in ('anon', 'authenticated') then raise exception 'this record is manually disputed'; end if;
  insert into pi_competitor_blocked (dispute_id, kind, attempted) values (d, tg_table_name, to_jsonb(new));
  return null;
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_guard_disputed_product()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
declare d uuid := pi_open_dispute(old.id); k text; tried jsonb := '{}'; n jsonb; o jsonb;
  keys constant text[] := array['component','price','currency','price_observed_at','claimed_fitment','applicability','basis','evidence_id','source_id','url'];
begin
  if tg_op = 'DELETE' then
    if exists (select 1 from pi_competitor_disputes x where x.competitor_product_id = old.id) then raise exception 'a disputed competitor record cannot be deleted'; end if;
    return old;
  end if;
  if d is null then return new; end if;
  n := to_jsonb(new); o := to_jsonb(old);
  foreach k in array keys loop
    if n->k is distinct from o->k then tried := tried || jsonb_build_object(k, n->k); end if;
  end loop;
  if tried = '{}'::jsonb then return new; end if;
  if current_user in ('anon', 'authenticated') then raise exception 'this record is manually disputed; reclassification needs new evidence and a review'; end if;
  insert into pi_competitor_blocked (dispute_id, kind, attempted) values (d, 'record_update', tried);
  new.component := old.component; new.price := old.price; new.currency := old.currency; new.price_observed_at := old.price_observed_at;
  new.claimed_fitment := old.claimed_fitment; new.applicability := old.applicability; new.basis := old.basis;
  new.evidence_id := old.evidence_id; new.source_id := old.source_id; new.url := old.url;
  return new;
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_guard_fit_lock()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
declare l pi_competitor_fit_locks;
begin
  if tg_op = 'DELETE' then
    if exists (select 1 from pi_competitor_fit_locks x where x.competitor_product_id = old.id) then raise exception 'a competitor record with a held fit level cannot be deleted'; end if;
    return old;
  end if;
  if new.applicability is not distinct from old.applicability then return new; end if;
  select * into l from pi_competitor_fit_locks x where x.competitor_product_id = old.id
     and not exists (select 1 from pi_competitor_fit_releases r where r.lock_id = x.id) order by x.created_at limit 1;
  if l.id is null then return new; end if;
  if not (new.applicability = 'confirmed' or (l.max_applicability = 'ambiguous' and new.applicability = 'family_only')) then return new; end if;
  if current_user in ('anon', 'authenticated') then raise exception 'the fit level of this record was corrected by hand; release it before raising it'; end if;
  insert into pi_competitor_blocked (fit_lock_id, kind, attempted) values (l.id, 'fit_upgrade', jsonb_build_object('applicability', new.applicability));
  new.applicability := old.applicability;
  return new;
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_keep_disputed_history()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  if exists (select 1 from pi_competitor_disputes d where d.competitor_product_id = old.competitor_product_id) then raise exception 'price history of a disputed record is kept'; end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_ingest_competitor(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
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
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_ingest_evidence(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
AS $function$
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
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_protect_evidence()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
declare app boolean := current_user in ('anon', 'authenticated', 'service_role');
begin
  if tg_op = 'INSERT' then
    if new.extracted ? 'correction_of' and app then raise exception 'correction notes can only be added by a reviewed database change'; end if;
    return new;
  end if;
  -- deleting a project or a user only clears the link to it; the content is untouched
  if tg_op = 'UPDATE' and (to_jsonb(new) - '{project_id,created_by}'::text[]) = (to_jsonb(old) - '{project_id,created_by}'::text[])
     and (new.project_id is null or new.project_id = old.project_id) and (new.created_by is null or new.created_by = old.created_by) then
    return new;
  end if;
  if old.extracted ? 'correction_of' then raise exception 'correction notes are append-only'; end if;
  if tg_op = 'UPDATE' and new.extracted ? 'correction_of' and app then raise exception 'evidence cannot be turned into a correction note'; end if;
  if exists (select 1 from pi_competitor_disputes d where d.historical_evidence_id = old.id) then
    if tg_op = 'UPDATE' and current_user = 'service_role' then return old; end if;   -- a research re-run must not fail, and must not rewrite it
    raise exception 'this evidence belongs to a disputed record and is kept as captured';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_protect_source_url()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  if new.url is distinct from old.url and exists (select 1 from pi_competitor_disputes d where d.original_source_id = old.id) then
    raise exception 'the source URL of disputed evidence cannot be changed';
  end if;
  return new;
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_release_fit_lock(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare rid uuid;
begin
  if auth.uid() is null or not pi_is_admin() then raise exception 'only a signed-in administrator can release a fit level'; end if;
  insert into pi_competitor_fit_releases (lock_id, note, reviewer_id) values ((p->>'lock_id')::uuid, p->>'note', auth.uid()) returning id into rid;
  return jsonb_build_object('release_id', rid);
end $function$
;
CREATE OR REPLACE FUNCTION public.pi_resolve_competitor_dispute(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare d pi_competitor_disputes; e pi_evidence; new_domain text; old_domain text; rid uuid;
begin
  if auth.uid() is null or not pi_is_admin() then raise exception 'only a signed-in administrator can review a dispute'; end if;
  select * into d from pi_competitor_disputes where id = (p->>'dispute_id')::uuid;
  if d.id is null then raise exception 'no such dispute'; end if;
  select * into e from pi_evidence where id = (p->>'evidence_id')::uuid;
  if e.id is null or e.evidence_type in ('manual_note', 'ai_summary', 'platform_inference') or coalesce(e.extracted->>'basis', '') <> 'full_page' then
    raise exception 'review needs evidence read from a full page';
  end if;
  if e.created_at <= d.created_at then raise exception 'review needs evidence collected after the dispute'; end if;
  select lower(domain) into new_domain from pi_sources where id = e.source_id;
  select lower(domain) into old_domain from pi_sources where id = d.original_source_id;
  if new_domain is null or new_domain = old_domain then raise exception 'review needs evidence from an independent site'; end if;
  insert into pi_competitor_reviews (dispute_id, evidence_id, component, note, reviewer_id)
    values (d.id, e.id, p->>'component', p->>'note', auth.uid()) returning id into rid;
  update pi_competitor_products set component = p->>'component' where id = d.competitor_product_id;
  return jsonb_build_object('review_id', rid);
end $function$
;
CREATE OR REPLACE TRIGGER pi_competitor_applications_dispute BEFORE INSERT ON public.pi_competitor_applications FOR EACH ROW EXECUTE FUNCTION pi_guard_disputed_child();
CREATE OR REPLACE TRIGGER pi_price_history_dispute BEFORE INSERT ON public.pi_competitor_price_history FOR EACH ROW EXECUTE FUNCTION pi_guard_disputed_child();
CREATE OR REPLACE TRIGGER pi_price_history_keep BEFORE DELETE OR UPDATE ON public.pi_competitor_price_history FOR EACH ROW EXECUTE FUNCTION pi_keep_disputed_history();
CREATE OR REPLACE TRIGGER pi_competitor_products_dispute BEFORE DELETE OR UPDATE ON public.pi_competitor_products FOR EACH ROW EXECUTE FUNCTION pi_guard_disputed_product();
CREATE OR REPLACE TRIGGER pi_competitor_products_fitlock BEFORE DELETE OR UPDATE ON public.pi_competitor_products FOR EACH ROW EXECUTE FUNCTION pi_guard_fit_lock();
drop trigger if exists pi_competitor_applications_audit on pi_competitor_applications;
drop trigger if exists pi_competitor_applications_guard on pi_competitor_applications;
drop trigger if exists pi_disputes_register on pi_competitor_disputes;
drop trigger if exists pi_fit_locks_register on pi_competitor_fit_locks;
drop trigger if exists pi_competitor_links_guard on pi_competitor_links;
drop trigger if exists pi_competitor_price_history_audit on pi_competitor_price_history;
drop trigger if exists pi_price_history_guard on pi_competitor_price_history;
drop trigger if exists pi_competitor_products_audit on pi_competitor_products;
drop trigger if exists pi_competitor_products_guard on pi_competitor_products;
drop trigger if exists pi_competitor_products_register on pi_competitor_products;
drop trigger if exists pi_evidence_engine on pi_evidence;
drop trigger if exists pi_manufacturers_keep on pi_manufacturers;
drop trigger if exists pi_products_keep on pi_products;
drop trigger if exists pi_sources_keep on pi_sources;
alter table pi_competitor_fit_releases drop constraint if exists pi_competitor_fit_releases_note_check;
alter table pi_competitor_fit_releases add constraint pi_competitor_fit_releases_note_check CHECK ((length(TRIM(BOTH FROM note)) >= 10));
alter table pi_competitor_price_history drop constraint if exists pi_history_currency_ck;
alter table pi_competitor_products drop constraint if exists pi_competitor_currency_ck;
alter table pi_competitor_products drop constraint if exists pi_competitor_price_currency_ck;
alter table pi_competitor_reviews drop constraint if exists pi_competitor_reviews_note_check;
alter table pi_competitor_reviews add constraint pi_competitor_reviews_note_check CHECK ((length(TRIM(BOTH FROM note)) >= 10));
