-- Append-only correction notes and manual disputes on competitor records.
-- Stands alone: does not need 20261222002000, and replaces no existing function.
-- Limit: the table owner or a superuser can still disable these triggers. No trigger can prevent that.

create table if not exists pi_competitor_disputes (
  id uuid primary key default gen_random_uuid(),
  competitor_product_id uuid not null references pi_competitor_products(id) on delete restrict,
  correction_evidence_id uuid not null references pi_evidence(id) on delete restrict,
  historical_evidence_id uuid not null references pi_evidence(id) on delete restrict,
  original_source_id uuid references pi_sources(id) on delete restrict,
  reason text not null check (reason in ('price_other_product', 'wrong_classification', 'other')),
  detail text,
  created_at timestamptz not null default now(),
  unique (competitor_product_id, correction_evidence_id)
);
create table if not exists pi_competitor_reviews (
  id uuid primary key default gen_random_uuid(),
  dispute_id uuid not null unique references pi_competitor_disputes(id) on delete restrict,
  evidence_id uuid not null references pi_evidence(id) on delete restrict,
  component text not null check (component in ('link_rod', 'sensor_with_link', 'sensor_only')),
  note text not null check (length(trim(note)) >= 10),
  reviewer_id uuid not null,
  created_at timestamptz not null default now()
);
-- what automated research tried to write onto a disputed record
create table if not exists pi_competitor_blocked (
  id bigint generated always as identity primary key,
  dispute_id uuid not null references pi_competitor_disputes(id) on delete restrict,
  kind text not null,
  attempted jsonb not null,
  db_role text not null default current_user,
  created_at timestamptz not null default now()
);

do $$ declare t text; begin
  foreach t in array array['pi_competitor_disputes', 'pi_competitor_reviews', 'pi_competitor_blocked'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from public, anon, authenticated, service_role', t);
    execute format('grant select on %I to authenticated, service_role', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_staff())', t || '_read', t);
  end loop;
end $$;
grant insert on pi_competitor_blocked to service_role;   -- the guard writes it while running as the research function

create or replace function pi_open_dispute(p_competitor uuid) returns uuid language sql stable as $$
  select d.id from pi_competitor_disputes d
   where d.competitor_product_id = p_competitor and not exists (select 1 from pi_competitor_reviews r where r.dispute_id = d.id)
   order by d.created_at limit 1
$$;

create or replace function pi_append_only() returns trigger language plpgsql as $$
begin raise exception '% is append-only', tg_table_name; end $$;

do $$ declare t text; begin
  foreach t in array array['pi_competitor_disputes', 'pi_competitor_reviews', 'pi_competitor_blocked'] loop
    execute format('drop trigger if exists %I on %I', t || '_append', t);
    execute format('create trigger %I before update or delete on %I for each row execute function pi_append_only()', t || '_append', t);
    execute format('drop trigger if exists %I on %I', t || '_no_truncate', t);
    execute format('create trigger %I before truncate on %I for each statement execute function pi_append_only()', t || '_no_truncate', t);
  end loop;
end $$;

-- Correction notes: nobody edits or deletes them. Historical evidence behind a dispute: kept exactly as captured.
create or replace function pi_protect_evidence() returns trigger language plpgsql as $$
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
end $$;
drop trigger if exists pi_evidence_protect on pi_evidence;
create trigger pi_evidence_protect before insert or update or delete on pi_evidence for each row execute function pi_protect_evidence();

create or replace function pi_protect_evidence_truncate() returns trigger language plpgsql as $$
begin
  if exists (select 1 from pi_evidence where extracted ? 'correction_of') then raise exception 'pi_evidence holds append-only correction notes'; end if;
  return null;
end $$;
drop trigger if exists pi_evidence_no_truncate on pi_evidence;
create trigger pi_evidence_no_truncate before truncate on pi_evidence for each statement execute function pi_protect_evidence_truncate();

-- the source URL behind disputed evidence stays as it was
create or replace function pi_protect_source_url() returns trigger language plpgsql as $$
begin
  if new.url is distinct from old.url and exists (select 1 from pi_competitor_disputes d where d.original_source_id = old.id) then
    raise exception 'the source URL of disputed evidence cannot be changed';
  end if;
  return new;
end $$;
drop trigger if exists pi_sources_protect_url on pi_sources;
create trigger pi_sources_protect_url before update on pi_sources for each row execute function pi_protect_source_url();

-- A disputed record keeps its values. An app user gets an error; automated research is ignored and logged.
create or replace function pi_guard_disputed_product() returns trigger language plpgsql as $$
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
end $$;
drop trigger if exists pi_competitor_products_dispute on pi_competitor_products;
create trigger pi_competitor_products_dispute before update or delete on pi_competitor_products for each row execute function pi_guard_disputed_product();

-- no new price or vehicle link for a disputed record
create or replace function pi_guard_disputed_child() returns trigger language plpgsql as $$
declare d uuid := pi_open_dispute(new.competitor_product_id);
begin
  if d is null then return new; end if;
  if current_user in ('anon', 'authenticated') then raise exception 'this record is manually disputed'; end if;
  insert into pi_competitor_blocked (dispute_id, kind, attempted) values (d, tg_table_name, to_jsonb(new));
  return null;
end $$;
drop trigger if exists pi_price_history_dispute on pi_competitor_price_history;
create trigger pi_price_history_dispute before insert on pi_competitor_price_history for each row execute function pi_guard_disputed_child();
drop trigger if exists pi_competitor_applications_dispute on pi_competitor_applications;
create trigger pi_competitor_applications_dispute before insert on pi_competitor_applications for each row execute function pi_guard_disputed_child();

create or replace function pi_keep_disputed_history() returns trigger language plpgsql as $$
begin
  if exists (select 1 from pi_competitor_disputes d where d.competitor_product_id = old.competitor_product_id) then raise exception 'price history of a disputed record is kept'; end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;
drop trigger if exists pi_price_history_keep on pi_competitor_price_history;
create trigger pi_price_history_keep before update or delete on pi_competitor_price_history for each row execute function pi_keep_disputed_history();

do $$ declare t text; begin
  foreach t in array array['pi_competitor_products', 'pi_competitor_price_history'] loop
    execute format('drop trigger if exists %I on %I', t || '_no_truncate', t);
    execute format('create trigger %I before truncate on %I for each statement execute function pi_append_only()', t || '_no_truncate', t);
  end loop;
end $$;

-- The only way out of a dispute: a signed-in administrator, with newer full-page evidence from a different site.
create or replace function pi_resolve_competitor_dispute(p jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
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
end $$;
revoke all on function pi_resolve_competitor_dispute(jsonb) from public, anon, service_role;
grant execute on function pi_resolve_competitor_dispute(jsonb) to authenticated;
revoke all on function pi_open_dispute(uuid) from public, anon;
grant execute on function pi_open_dispute(uuid) to authenticated, service_role;
