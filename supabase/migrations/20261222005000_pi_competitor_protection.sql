-- One protection layer for corrected competitor records. Needs 20261222002000, 003000 and 004000.
-- PROTECTED = a record with a dispute or a fit lock (now or in the past). DISPUTED = an unreviewed dispute. FIT HELD = an unreleased fit lock.
-- Limit: the table owner or a superuser can still disable triggers. A holder of the service-role key can act as the research engine.
-- No existing row in any competitor, evidence, price-history or correction table is rewritten.
-- STATUS: NOT APPROVED, NOT APPLIED to any hosted database.
-- Safe replacement order: create -> register existing records -> add new triggers -> check -> only then drop the old ones.
-- TRUST BOUNDARY: a holder of the service-role key (or whoever can deploy the research function) can write page fetches and
-- evidence that look genuine. The database proves internal consistency, not that a page on the internet said it.

-- Run research_stop.sql first. Fails after 5s if a lock is held elsewhere; nothing is changed then.
do $$ begin   -- inside DO so that the Supabase CLI, which sends a file as one batch without BEGIN, accepts it
  perform set_config('lock_timeout', '5s', true);
  lock table pi_jobs, pi_job_steps, pi_projects in access exclusive mode;
end $$;
do $$ begin   -- preflight: fail before anything changes
  if not exists (select 1 from pg_locks where pid = pg_backend_pid() and relation = 'public.pi_jobs'::regclass and mode = 'AccessExclusiveLock' and granted) then
    raise exception 'PI_MIGRATE: this script is not running as one transaction, so nothing may be changed'; end if;
  if to_regclass('public.pi_competitor_disputes') is null or to_regclass('public.pi_competitor_fit_locks') is null or to_regprocedure('public.pi_append_only()') is null then
    raise exception 'PI_MIGRATE: migrations 20261222003000 and 004000 must be applied first'; end if;
  if exists (select 1 from pi_jobs where status in ('queued', 'running')) then raise exception 'PI_MIGRATE: research jobs are queued or running'; end if;
end $$;

-- what this database looks like BEFORE the change, so partial_rollback_005000.sql restores this database and not a guess
create table if not exists pi_migration_005000_prestate (id int generated always as identity primary key, kind text not null, obj text not null, ddl text not null);
alter table pi_migration_005000_prestate enable row level security;
revoke all on pi_migration_005000_prestate from public, anon, authenticated, service_role;
do $$ begin
  if exists (select 1 from pi_migration_005000_prestate) then return; end if;
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'table', c.relname, '' from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relname like 'pi\_%' and c.relname <> 'pi_migration_005000_prestate';
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'function', p.oid::regprocedure::text, pg_get_functiondef(p.oid) from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'pi\_%';
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'function_grant', p.oid::regprocedure::text, case when a.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(a.grantee)) end
      from pg_proc p, lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
     where p.pronamespace = 'public'::regnamespace and p.proname like 'pi\_%' and a.grantee <> p.proowner;
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'trigger', c.relname || '.' || t.tgname, pg_get_triggerdef(t.oid) from pg_trigger t join pg_class c on c.oid = t.tgrelid
     where c.relnamespace = 'public'::regnamespace and c.relname like 'pi\_%' and not t.tgisinternal and t.tgname not like 'zz\_ops\_%';
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'policy', tablename || '.' || policyname, format('create policy %I on %I as %s for %s to %s', policyname, tablename, permissive, cmd, array_to_string(roles, ', '))
           || coalesce(' using (' || qual || ')', '') || coalesce(' with check (' || with_check || ')', '')
      from pg_policies where schemaname = 'public' and tablename like 'pi\_%';
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'check', c.relname || '.' || o.conname, pg_get_constraintdef(o.oid) from pg_constraint o join pg_class c on c.oid = o.conrelid
     where c.relnamespace = 'public'::regnamespace and c.relname like 'pi\_%' and o.contype = 'c';
  insert into pi_migration_005000_prestate (kind, obj, ddl)
    select 'truncate_grant', c.relname, case when a.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(a.grantee)) end
      from pg_class c, lateral aclexplode(c.relacl) a where c.relnamespace = 'public'::regnamespace and c.relkind = 'r' and c.relname like 'pi\_%'
       and a.privilege_type = 'TRUNCATE' and a.grantee <> c.relowner;
end $$;

------------------------------------------------------------------ small helpers
create or replace function pi_is_app() returns boolean language sql stable as
  $$ select current_user in ('anon', 'authenticated') $$;

create or replace function pi_valid_currency(t text) returns boolean language sql immutable as $$
  select t is not null and t = any (string_to_array(
   'AED AFN ALL AMD ANG AOA ARS AUD AWG AZN BAM BBD BDT BGN BHD BIF BMD BND BOB BRL BSD BTN BWP BYN BZD CAD CDF CHF CLP CNY COP CRC CUP CVE CZK DJF DKK DOP DZD EGP ERN ETB EUR FJD FKP GBP GEL GHS GIP GMD GNF GTQ GYD HKD HNL HTG HUF IDR ILS INR IQD IRR ISK JMD JOD JPY KES KGS KHR KMF KPW KRW KWD KYD KZT LAK LBP LKR LRD LSL LYD MAD MDL MGA MKD MMK MNT MOP MRU MUR MVR MWK MXN MYR MZN NAD NGN NIO NOK NPR NZD OMR PAB PEN PGK PHP PKR PLN PYG QAR RON RSD RUB RWF SAR SBD SCR SDG SEK SGD SHP SLE SOS SRD SSP STN SVC SYP SZL THB TJS TMT TND TOP TRY TTD TWD TZS UAH UGX USD UYU UZS VED VES VND VUV WST XAF XCD XOF XPF YER ZAR ZMW ZWG', ' ')) $$;

-- a written reason: at least three words of letters and 15 visible characters
create or replace function pi_meaningful(t text) returns boolean language sql immutable as $$
  select length(regexp_replace(coalesce(t, ''), '\s', '', 'g')) >= 15
     and (select count(distinct lower(m[1])) from regexp_matches(coalesce(t, ''), '([[:alpha:]]{2,})', 'g') m) >= 3 $$;

create or replace function pi_site(u text) returns text language sql immutable as $$
  with h as (select split_part(split_part(coalesce(pi_norm_url(u), ''), '/', 1), '?', 1) x), p as (select string_to_array(x, '.') a from h)
  select nullif(case when array_length(a, 1) >= 3 and a[array_length(a, 1) - 1] in ('co', 'com', 'net', 'org') then array_to_string(a[array_length(a, 1) - 2:], '.')
                     else array_to_string(a[greatest(array_length(a, 1) - 1, 1):], '.') end, '') from p $$;
create or replace function pi_listing_url(u text) returns text language sql immutable as $$
  select nullif(regexp_replace(regexp_replace(regexp_replace(coalesce(pi_norm_url(u), ''), '([?&])(variant|color|colour|size|currency|lang|srsltid)=[^&]*', '\1', 'g'), '\?&+', '?'), '[?&/]+$', ''), '') $$;
create or replace function pi_maker_key(t text) returns text language sql immutable as $$
  select nullif(string_agg(regexp_replace(w, 's$', ''), '' order by o), '') from regexp_split_to_table(lower(coalesce(t, '')), '[^a-z0-9]+') with ordinality x(w, o)
   where w <> '' and w not in ('inc', 'llc', 'ltd', 'gmbh') $$;
-- the words of a product name that tell it apart from other suspension links
create or replace function pi_name_tokens(name text, maker text) returns text[] language sql immutable as $$
  select coalesce(array_agg(distinct w order by w), '{}') from (
    select case when length(x) > 3 then regexp_replace(x, 's$', '') else x end w from regexp_split_to_table(lower(coalesce(name, '')), '[^a-z0-9]+') x) s
   where w <> '' and w not in ('air', 'suspension', 'lowering', 'lower', 'lift', 'link', 'linkage', 'kit', 'adjustable', 'ride', 'height', 'level', 'sensor', 'rod', 'arm', 'for', 'with', 'w', 'the', 'audi', 'porsche', 'bmw', 'vw', 'volkswagen', 'mercedes', 'and', 'a', 'of', 'to', 'up', 'set', 'quattro', 'fully')
     and w <> all (select regexp_replace(m, 's$', '') from regexp_split_to_table(lower(coalesce(maker, '')), '[^a-z0-9]+') m) $$;

create or replace function pi_is_link_product(t text) returns boolean language sql immutable as $$
  select lower(coalesce(t, '')) ~ '\m(links?|linkages?|(lowering|lift|drop) kits?|coupling rods?|(level|leveling|levelling|sensor) (rods?|arms?))\M' $$;
create or replace function pi_flat(t text) returns text language sql immutable as $$
  select ' ' || btrim(regexp_replace(lower(coalesce(t, '')), '[^a-z0-9]+', ' ', 'g')) || ' ' $$;
create or replace function pi_evidence_hash(src uuid, etype text, claim text, quote text, extracted jsonb) returns text language sql immutable as $$
  select md5(jsonb_build_array(src, etype, claim, quote, extracted)::text) $$;

------------------------------------------------------------------ registries (append-only; app roles cannot write them)
create table if not exists pi_competitor_identities (
  id bigint generated always as identity primary key,
  competitor_product_id uuid not null references pi_competitor_products(id) on delete restrict,
  kind text not null check (kind in ('url', 'part_number', 'maker', 'site', 'name')),
  value text not null, created_at timestamptz not null default now(),
  unique (competitor_product_id, kind, value));
create table if not exists pi_competitor_protected_evidence (
  competitor_product_id uuid not null references pi_competitor_products(id) on delete restrict,
  evidence_id uuid not null references pi_evidence(id) on delete restrict,
  created_at timestamptz not null default now(), primary key (competitor_product_id, evidence_id));
create table if not exists pi_page_fetches (                   -- one row per page the research function says it read
  id uuid primary key default gen_random_uuid(), job_id uuid not null, step_id uuid not null, project_id uuid not null,
  url text not null, http_status int not null, page_text text not null, retrieved_at timestamptz not null default now());
create table if not exists pi_engine_evidence (                -- written only when the research function inserts evidence
  evidence_id uuid primary key references pi_evidence(id) on delete cascade, fetch_id uuid references pi_page_fetches(id) on delete restrict,
  content_hash text not null, created_at timestamptz not null default now());
create table if not exists pi_competitor_holds (
  id uuid primary key default gen_random_uuid(),
  matched_competitor_id uuid not null references pi_competitor_products(id) on delete restrict,
  match_reason text not null, confidence text not null check (confidence in ('certain', 'probable', 'possible')),
  url_key text not null, name_key text not null, original_url text, identity jsonb, evidence_id uuid references pi_evidence(id) on delete restrict,
  job_id uuid, payload jsonb not null, created_at timestamptz not null default now(),
  unique (matched_competitor_id, url_key, name_key));
create table if not exists pi_competitor_hold_sightings (      -- every time a held listing is seen again
  id bigint generated always as identity primary key, hold_id uuid not null references pi_competitor_holds(id) on delete restrict,
  job_id uuid, evidence_id uuid references pi_evidence(id) on delete restrict, original_url text, identity jsonb, payload jsonb not null,
  seen_at timestamptz not null default now());
create table if not exists pi_competitor_hold_decisions (
  id uuid primary key default gen_random_uuid(),
  hold_id uuid not null unique references pi_competitor_holds(id) on delete restrict,
  decision text not null check (decision in ('distinct', 'same')),
  note text not null check (pi_meaningful(note)), reviewer_id uuid not null, created_at timestamptz not null default now());
create table if not exists pi_competitor_reviewers (           -- who may approve. Only the database owner can add a name: it cannot be self-assigned.
  user_id uuid primary key, added_at timestamptz not null default now());
create table if not exists pi_competitor_audit (
  id bigint generated always as identity primary key, table_name text not null, action text not null, user_id uuid,
  old_row jsonb, new_row jsonb, created_at timestamptz not null default now());

alter table pi_competitor_reviews add column if not exists evidence_snapshot jsonb;
alter table pi_competitor_fit_releases add column if not exists evidence_id uuid references pi_evidence(id) on delete restrict;
alter table pi_competitor_fit_releases add column if not exists evidence_snapshot jsonb;
alter table pi_competitor_reviews drop constraint if exists pi_competitor_reviews_note_check;
alter table pi_competitor_reviews add constraint pi_competitor_reviews_note_check check (pi_meaningful(note));
alter table pi_competitor_fit_releases drop constraint if exists pi_competitor_fit_releases_note_check;
alter table pi_competitor_fit_releases add constraint pi_competitor_fit_releases_note_check check (pi_meaningful(note));

alter table pi_competitor_products drop constraint if exists pi_competitor_currency_ck;
alter table pi_competitor_products add constraint pi_competitor_currency_ck check (currency is null or pi_valid_currency(currency));
alter table pi_competitor_products drop constraint if exists pi_competitor_price_currency_ck;
alter table pi_competitor_products add constraint pi_competitor_price_currency_ck check (price is null or currency is not null);
alter table pi_competitor_price_history drop constraint if exists pi_history_currency_ck;
alter table pi_competitor_price_history add constraint pi_history_currency_ck check (currency is not null and pi_valid_currency(currency));

do $$ declare t text; begin
  foreach t in array array['pi_competitor_identities', 'pi_competitor_protected_evidence', 'pi_engine_evidence', 'pi_competitor_holds', 'pi_competitor_hold_decisions', 'pi_competitor_reviewers', 'pi_competitor_audit', 'pi_page_fetches', 'pi_competitor_hold_sightings'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from public, anon, authenticated, service_role', t);
    execute format('grant select on %I to authenticated, service_role', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_admin())', t || '_read', t);
  end loop;
  foreach t in array array['pi_competitor_identities', 'pi_competitor_protected_evidence', 'pi_competitor_holds', 'pi_competitor_hold_decisions', 'pi_competitor_audit', 'pi_page_fetches', 'pi_competitor_hold_sightings'] loop
    execute format('create or replace trigger %I before update or delete on %I for each row execute function pi_append_only()', t || '_append', t);
    execute format('create or replace trigger %I before truncate on %I for each statement execute function pi_append_only()', t || '_no_truncate', t);
  end loop;
  -- no application role needs TRUNCATE on any research table
  for t in select tablename from pg_tables where schemaname = 'public' and tablename like 'pi\_%' loop
    execute format('revoke truncate on %I from anon, authenticated, service_role', t);
  end loop;
end $$;
grant insert on pi_competitor_holds, pi_competitor_hold_sightings to service_role;

-- approvals, releases and blocked attempts are restricted too. Staff keep only "this dispute was resolved, as this type".
do $$ declare t text; begin
  foreach t in array array['pi_competitor_reviews', 'pi_competitor_fit_releases', 'pi_competitor_blocked'] loop
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_admin())', t || '_read', t);
  end loop;
end $$;
create or replace view pi_competitor_dispute_status as select dispute_id, component from pi_competitor_reviews where pi_is_staff();
revoke all on pi_competitor_dispute_status from public, anon, authenticated, service_role;
grant select on pi_competitor_dispute_status to authenticated, service_role;

create or replace view pi_competitor_hold_queue with (security_invoker = true) as
  select h.id, h.matched_competitor_id, h.match_reason, h.confidence, h.original_url, h.identity, h.evidence_id, h.job_id, h.payload, h.created_at,
         coalesce(d.decision, 'pending') as review_status, d.note as review_note, d.reviewer_id, d.created_at as reviewed_at,
         (select count(*) from pi_competitor_hold_sightings s where s.hold_id = h.id) as sightings
    from pi_competitor_holds h left join pi_competitor_hold_decisions d on d.hold_id = h.id;
revoke all on pi_competitor_hold_queue from public, anon, authenticated, service_role;
grant select on pi_competitor_hold_queue to authenticated, service_role;

------------------------------------------------------------------ state and matching
create or replace function pi_is_protected(c uuid) returns boolean language sql stable as $$
  select exists (select 1 from pi_competitor_disputes where competitor_product_id = c) or exists (select 1 from pi_competitor_fit_locks where competitor_product_id = c) $$;
create or replace function pi_fit_cap(c uuid) returns text language sql stable as $$
  select l.max_applicability from pi_competitor_fit_locks l where l.competitor_product_id = c and not exists (select 1 from pi_competitor_fit_releases r where r.lock_id = l.id) order by l.created_at limit 1 $$;

-- Which protected record might this listing be? Never merges: a match only holds the listing for review.
-- Sharing a website or a maker is never enough on its own.
create or replace function pi_protected_match(p_url text, p_name text, p_pn text, p_maker text, p_self uuid default null, out competitor_id uuid, out reason text, out confidence text)
language plpgsql stable as $$
declare r record; toks text[]; mine text[]; shared int; same_site boolean; same_maker boolean; pn text := pi_norm_pn(p_pn);
begin
  select i.competitor_product_id into competitor_id from pi_competitor_identities i
   where i.kind = 'url' and i.value = pi_listing_url(p_url) and i.competitor_product_id is distinct from p_self limit 1;
  if competitor_id is not null then reason := 'known address'; confidence := 'certain'; return; end if;
  for r in select distinct i.competitor_product_id c from pi_competitor_identities i where i.competitor_product_id is distinct from p_self order by 1 loop
    same_site := exists (select 1 from pi_competitor_identities where competitor_product_id = r.c and kind = 'site' and value = pi_site(p_url));
    same_maker := exists (select 1 from pi_competitor_identities where competitor_product_id = r.c and kind = 'maker' and value = pi_maker_key(p_maker));
    if pn ~ '[0-9]' and exists (select 1 from pi_competitor_identities where competitor_product_id = r.c and kind = 'part_number' and value = pn) then
      if same_site or same_maker then competitor_id := r.c; reason := 'known part number, same ' || case when same_maker then 'maker' else 'site' end; confidence := 'certain'; return; end if;
      if pi_is_link_product(p_name) then competitor_id := r.c; reason := 'known part number'; confidence := 'probable'; return; end if;
    end if;
    if not (same_site or same_maker) or not pi_is_link_product(p_name) then continue; end if;
    select coalesce(array_agg(value), '{}') into toks from pi_competitor_identities where competitor_product_id = r.c and kind = 'name';
    mine := pi_name_tokens(p_name, p_maker);
    select count(*) into shared from unnest(toks) t where t = any (mine);
    if cardinality(toks) = 0 or cardinality(mine) = 0 or (shared > 0 and shared * 2 >= cardinality(toks)) then
      competitor_id := r.c; reason := case when same_site then 'same site, similar link product' else 'same maker, similar link product' end; confidence := 'possible'; return;
    end if;
  end loop;
end $$;

create or replace function pi_register_protected(c uuid) returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare p pi_competitor_products; maker text;
begin
  select * into p from pi_competitor_products where id = c;
  select name into maker from pi_manufacturers where id = p.manufacturer_id;
  insert into pi_competitor_protected_evidence (competitor_product_id, evidence_id)
    select c, e.id from pi_evidence e
     where e.id = p.evidence_id
        or e.id in (select historical_evidence_id from pi_competitor_disputes where competitor_product_id = c)
        or e.id in (select correction_evidence_id from pi_competitor_disputes where competitor_product_id = c
                    union all select correction_evidence_id from pi_competitor_fit_locks where competitor_product_id = c)
        or e.id::text in (select n.extracted->'previous'->>'evidence_id' from pi_evidence n where n.extracted->>'correction_of' = c::text)
    on conflict do nothing;
  insert into pi_competitor_identities (competitor_product_id, kind, value)
    select c, k, v from (
      select 'url' k, pi_listing_url(u) v from (
        select p.url u union all select s.url from pi_sources s where s.id = p.source_id
        union all select s.url from pi_competitor_protected_evidence x join pi_evidence e on e.id = x.evidence_id join pi_sources s on s.id = e.source_id where x.competitor_product_id = c
        union all select s.url from pi_competitor_price_history h join pi_sources s on s.id = h.source_id where h.competitor_product_id = c) a
      union all select 'site', pi_site(p.url)
      union all select 'part_number', pi_norm_pn(p.part_number)
      union all select 'maker', pi_maker_key(maker)
      union all select 'name', unnest(pi_name_tokens(p.name, maker))) q
     where v is not null and v <> ''
    on conflict do nothing;
end $$;

create or replace function pi_track_protected() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_table_name = 'pi_competitor_products' then
    if pi_is_protected(new.id) then perform pi_register_protected(new.id); end if;
  else perform pi_register_protected(new.competitor_product_id); end if;
  return null;
end $$;

------------------------------------------------------------------ competitor records
create or replace function pi_guard_competitor() returns trigger language plpgsql as $$
declare disputed boolean; cap text; k text; tried jsonb := '{}'; n jsonb; o jsonb; m record; ok boolean; maker text;
  frozen text[] := '{}'; asked text;
begin
  if tg_op = 'DELETE' then
    if pi_is_protected(old.id) then raise log 'PI_REFUSED PI_PROTECTED role=% user=%', current_user, auth.uid(); raise exception 'PI_PROTECTED: a protected competitor record cannot be deleted'; end if;
    return old;
  end if;
  asked := new.component;
  -- a positive type needs a verified identity on a fetched page (or an approved review)
  if new.component in ('link_rod', 'sensor_with_link', 'sensor_only')
     and (tg_op = 'INSERT' or new.component is distinct from old.component) then
    ok := exists (select 1 from pi_evidence e where e.id = new.evidence_id and e.extracted->>'basis' = 'full_page' and e.extracted->'fields'->'identity'->>'status' = 'verified');
    if not ok and tg_op = 'UPDATE' then
      ok := exists (select 1 from pi_competitor_reviews r join pi_competitor_disputes d on d.id = r.dispute_id where d.competitor_product_id = new.id and r.component = new.component);
    end if;
    if not ok then
      if pi_is_app() then raise log 'PI_REFUSED PI_IDENTITY role=% user=%', current_user, auth.uid(); raise exception 'PI_IDENTITY: a type needs a verified product identity'; end if;
      new.component := case when tg_op = 'INSERT' then 'unknown' else old.component end;
    end if;
  end if;
  -- identity of another protected product
  if tg_op = 'INSERT' or (new.url, new.name, new.part_number, new.manufacturer_id) is distinct from (old.url, old.name, old.part_number, old.manufacturer_id) then
    if tg_op = 'INSERT' or not pi_is_protected(old.id) then
      select name into maker from pi_manufacturers where id = new.manufacturer_id;
      select * into m from pi_protected_match(new.url, new.name, new.part_number, maker, new.id);
      if m.competitor_id is not null and not exists (select 1 from pi_competitor_holds h join pi_competitor_hold_decisions d on d.hold_id = h.id
            where d.decision = 'distinct' and h.matched_competitor_id = m.competitor_id and h.url_key is not distinct from pi_listing_url(new.url) and h.name_key = pi_norm_txt(new.name)) then
        raise log 'PI_REFUSED PI_HELD role=% user=%', current_user, auth.uid(); raise exception 'PI_HELD: this listing may be a protected product (%) and needs review', m.reason;
      end if;
    end if;
  end if;
  if tg_op = 'INSERT' or not pi_is_protected(old.id) then return new; end if;

  n := to_jsonb(new); o := to_jsonb(old);
  if (n - '{updated_at,url_norm,part_number_norm}'::text[]) = (o - '{updated_at,url_norm,part_number_norm}'::text[]) and asked is not distinct from old.component then return new; end if;
  if pi_is_app() then raise log 'PI_REFUSED PI_PROTECTED role=% user=%', current_user, auth.uid(); raise exception 'PI_PROTECTED: a protected record changes only through research or an approved review'; end if;
  disputed := pi_open_dispute(old.id) is not null; cap := pi_fit_cap(old.id);
  frozen := array['name', 'manufacturer_id', 'url', 'part_number', 'our_product_id', 'evidence_id', 'source_id'];
  if not exists (select 1 from pi_competitor_reviews r join pi_competitor_disputes d on d.id = r.dispute_id where d.competitor_product_id = old.id and r.component = new.component) then
    frozen := frozen || array['component'];
  end if;
  -- while a dispute is open nothing about the record changes, including columns added later
  if disputed then select array_agg(x) into frozen from jsonb_object_keys(o) x where x not in ('updated_at', 'url_norm', 'part_number_norm'); end if;
  if cap is not null then
    frozen := frozen || array['claimed_fitment'];
    if pi_appl_rank(new.applicability) > pi_appl_rank(cap) then frozen := frozen || array['applicability']; end if;
  end if;
  -- a price that was withdrawn as belonging to another product never returns from the page it came from
  if new.price is not null and exists (select 1 from pi_competitor_disputes d join pi_evidence x on x.id = d.correction_evidence_id
        where d.competitor_product_id = old.id and d.reason = 'price_other_product' and (x.extracted->'previous'->>'price')::numeric = new.price) then
    frozen := frozen || array['price', 'currency', 'price_observed_at'];
  end if;
  foreach k in array frozen loop
    if n->k is distinct from o->k then tried := tried || jsonb_build_object(k, n->k); n := jsonb_set(n, array[k], coalesce(o->k, 'null')); end if;
  end loop;
  if asked is distinct from old.component and new.component is not distinct from old.component then tried := tried || jsonb_build_object('component', asked); end if;
  if tried = '{}'::jsonb then return new; end if;
  insert into pi_competitor_blocked (dispute_id, fit_lock_id, kind, attempted)
    values ((select id from pi_competitor_disputes where competitor_product_id = old.id order by created_at limit 1),
            (select id from pi_competitor_fit_locks where competitor_product_id = old.id order by created_at limit 1), 'record_update', tried);
  -- generated columns are recomputed by the database after this trigger
  new := jsonb_populate_record(new, n - '{url_norm,part_number_norm}'::text[]);
  return new;
end $$;

------------------------------------------------------------------ vehicle links and price history
create or replace function pi_guard_competitor_child() returns trigger language plpgsql as $$
declare a uuid; b uuid; held boolean; prot boolean;
begin
  a := case when tg_op = 'INSERT' then null else old.competitor_product_id end;
  b := case when tg_op = 'DELETE' then null else new.competitor_product_id end;
  if tg_table_name = 'pi_competitor_applications' then
    held := coalesce(pi_open_dispute(a) is not null or pi_fit_cap(a) is not null, false) or coalesce(pi_open_dispute(b) is not null or pi_fit_cap(b) is not null, false);
  else
    prot := coalesce(pi_is_protected(a), false) or coalesce(pi_is_protected(b), false);
    -- research may add a price to a fit-held record; nobody may add one to a disputed record, or touch existing history of a protected one
    held := case when tg_op = 'INSERT' then coalesce(pi_open_dispute(b) is not null, false) or (prot and pi_is_app()) else prot end;
  end if;
  if not held then if tg_op = 'DELETE' then return old; end if; return new; end if;
  if pi_is_app() or tg_op = 'DELETE' then
    raise log 'PI_REFUSED % role=% user=%', tg_table_name, current_user, auth.uid();
    raise exception '%', case when tg_table_name = 'pi_competitor_applications' then 'PI_LINKS: vehicle links of a protected record cannot be changed'
                              else 'PI_HISTORY: price history of a protected record cannot be changed' end;
  end if;
  insert into pi_competitor_blocked (dispute_id, fit_lock_id, kind, attempted)
    values ((select id from pi_competitor_disputes where competitor_product_id = coalesce(b, a) order by created_at limit 1),
            (select id from pi_competitor_fit_locks where competitor_product_id = coalesce(b, a) order by created_at limit 1), tg_table_name, to_jsonb(new));
  return null;
end $$;

------------------------------------------------------------------ evidence and sources
create or replace function pi_evidence_is_protected(e uuid) returns boolean language sql stable as $$
  select exists (select 1 from pi_competitor_protected_evidence where evidence_id = e)
      or exists (select 1 from pi_competitor_disputes where historical_evidence_id = e) $$;

create or replace function pi_protect_evidence() returns trigger language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    if new.extracted ? 'correction_of' and current_user in ('anon', 'authenticated', 'service_role') then raise log 'PI_REFUSED PI_NOTE role=% user=%', current_user, auth.uid(); raise exception 'PI_NOTE: correction notes can only be added by a reviewed database change'; end if;
    return new;
  end if;
  -- deleting a project or a user only clears the link to it
  if tg_op = 'UPDATE' and (to_jsonb(new) - '{project_id,created_by}'::text[]) = (to_jsonb(old) - '{project_id,created_by}'::text[])
     and (new.project_id is null or new.project_id = old.project_id) and (new.created_by is null or new.created_by = old.created_by) then
    return new;
  end if;
  if old.extracted ? 'correction_of' then raise log 'PI_REFUSED PI_NOTE role=% user=%', current_user, auth.uid(); raise exception 'PI_NOTE: correction notes are append-only'; end if;
  if tg_op = 'UPDATE' and new.extracted ? 'correction_of' and current_user in ('anon', 'authenticated', 'service_role') then raise log 'PI_REFUSED PI_NOTE role=% user=%', current_user, auth.uid(); raise exception 'PI_NOTE: evidence cannot be turned into a correction note'; end if;
  if pi_evidence_is_protected(old.id) then raise log 'PI_REFUSED PI_EVIDENCE role=% user=%', current_user, auth.uid(); raise exception 'PI_EVIDENCE: evidence of a protected record is kept as captured'; end if;
  if pi_is_app() and exists (select 1 from pi_engine_evidence where evidence_id = old.id) then raise log 'PI_REFUSED PI_EVIDENCE role=% user=%', current_user, auth.uid(); raise exception 'PI_EVIDENCE: research evidence cannot be edited or deleted by hand'; end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;

create or replace function pi_mark_engine_evidence() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare f uuid;
begin
  select p.id into f from pi_page_fetches p join pi_sources s on s.id = new.source_id
   where p.id::text = new.extracted->>'fetch_id' and p.project_id = new.project_id and pi_norm_url(p.url) = pi_norm_url(s.url);
  insert into pi_engine_evidence (evidence_id, fetch_id, content_hash)
    values (new.id, f, pi_evidence_hash(new.source_id, new.evidence_type::text, new.claim, new.quote, new.extracted)) on conflict do nothing;
  return null;
end $$;
-- the role test has to run as the inserting role, so it sits in the trigger's WHEN clause
create or replace trigger pi_evidence_engine after insert on pi_evidence for each row when (current_user = 'service_role') execute function pi_mark_engine_evidence();

create or replace function pi_protect_source_url() returns trigger language plpgsql as $$
begin
  if (new.url, new.domain) is distinct from (old.url, old.domain) and (
        exists (select 1 from pi_evidence e where e.source_id = old.id
          and (pi_evidence_is_protected(e.id) or (pi_is_app() and exists (select 1 from pi_engine_evidence g where g.evidence_id = e.id))))
        or exists (select 1 from pi_competitor_products c where c.source_id = old.id and pi_is_protected(c.id))
        or exists (select 1 from pi_competitor_price_history h where h.source_id = old.id and pi_is_protected(h.competitor_product_id))) then
    raise log 'PI_REFUSED PI_SOURCE role=% user=%', current_user, auth.uid(); raise exception 'PI_SOURCE: the address behind kept evidence cannot be changed';
  end if;
  return new;
end $$;

-- only the research function, inside a running job step, can record a page it read; the time is the database's
create or replace function pi_record_fetch(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare j record; rid uuid;
begin
  select s.id step_id, b.id job_id, b.project_id into j from pi_job_steps s join pi_jobs b on b.id = s.job_id
   where s.id = (p->>'step_id')::uuid and s.status = 'running' and b.status = 'running';
  if j.step_id is null then raise exception 'PI_FETCH: no running research step'; end if;
  if coalesce((p->>'http_status')::int, 0) <> 200 or length(coalesce(p->>'page_text', '')) = 0 then raise exception 'PI_FETCH: no page was read'; end if;
  insert into pi_page_fetches (job_id, step_id, project_id, url, http_status, page_text)
    values (j.job_id, j.step_id, j.project_id, p->>'url', 200, left(p->>'page_text', 200000)) returning id into rid;
  return jsonb_build_object('id', rid);
end $$;

-- deleting something a protected row points at would silently detach it
create or replace function pi_keep_referenced() returns trigger language plpgsql as $$
declare used boolean;
begin
  if tg_table_name = 'pi_sources' then
    used := exists (select 1 from pi_competitor_price_history h where h.source_id = old.id and pi_is_protected(h.competitor_product_id))
         or exists (select 1 from pi_competitor_products c where c.source_id = old.id and pi_is_protected(c.id));
  elsif tg_table_name = 'pi_manufacturers' then used := exists (select 1 from pi_competitor_products c where c.manufacturer_id = old.id and pi_is_protected(c.id));
  else used := exists (select 1 from pi_competitor_products c where c.our_product_id = old.id and pi_is_protected(c.id));
  end if;
  if used then raise log 'PI_REFUSED PI_RELATION role=% user=%', current_user, auth.uid(); raise exception 'PI_RELATION: a protected record refers to this'; end if;
  return old;
end $$;

-- a new observation never refreshes kept evidence: it becomes its own row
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

------------------------------------------------------------------ ingest: validated currency, verified type, held duplicates
create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_keep boolean := false; v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean; m record; h uuid; v_key text; v_job uuid; v_ident jsonb;
        v_cur text := upper(nullif(btrim(p->>'currency'), '')); v_price numeric; v_changed boolean := false; v uuid;
        v_comp text := nullif(p->>'component', ''); v_app text := nullif(p->>'applicability', ''); v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_basis text := nullif(p->>'basis', '');
begin
  if not pi_valid_currency(v_cur) then v_cur := null; end if;
  v_price := case when v_cur is null then null else (p->>'price')::numeric end;
  if v_comp in ('link_rod', 'sensor_with_link', 'sensor_only') and not exists (select 1 from pi_evidence e where e.id = v_ev and e.extracted->>'basis' = 'full_page'
        and e.extracted->'fields'->'identity'->>'status' = 'verified') then v_comp := 'unknown'; end if;
  if nullif(p->>'url', '') is not null then select * into c from pi_competitor_products where url_norm = pi_norm_url(p->>'url'); end if;
  if c.id is null and pi_norm_pn(p->>'part_number') is not null then
    select * into c from pi_competitor_products where part_number_norm = pi_norm_pn(p->>'part_number')
       and coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(v_mfr, '00000000-0000-0000-0000-000000000000'::uuid);
  end if;
  existed := c.id is not null;
  if not existed then
    select * into m from pi_protected_match(p->>'url', p->>'name', p->>'part_number', p->>'manufacturer');
    v_key := coalesce(pi_listing_url(p->>'url'), '');
    if m.competitor_id is not null and not exists (select 1 from pi_competitor_holds x join pi_competitor_hold_decisions d on d.hold_id = x.id
          where d.decision = 'distinct' and x.matched_competitor_id = m.competitor_id and x.url_key = v_key and x.name_key = pi_norm_txt(p->>'name')) then
      v_job := coalesce(nullif(p->>'job_id', '')::uuid, (select b.id from pi_jobs b where b.project_id = v_proj and b.status = 'running' limit 1));
      select e.extracted->'fields'->'identity' into v_ident from pi_evidence e where e.id = v_ev;
      select x.id into h from pi_competitor_holds x where x.matched_competitor_id = m.competitor_id and x.url_key = v_key and x.name_key = pi_norm_txt(p->>'name');
      if h is null then
        insert into pi_competitor_holds (matched_competitor_id, match_reason, confidence, url_key, name_key, original_url, identity, evidence_id, job_id, payload)
          values (m.competitor_id, m.reason, m.confidence, v_key, pi_norm_txt(p->>'name'), p->>'url', v_ident, v_ev, v_job, p) returning id into h;
      end if;
      insert into pi_competitor_hold_sightings (hold_id, job_id, evidence_id, original_url, identity, payload) values (h, v_job, v_ev, p->>'url', v_ident, p);
      -- 'id' is the protected record so older engine versions keep working; nothing was written to it
      return jsonb_build_object('id', m.competitor_id, 'held', true, 'hold_id', h, 'confidence', m.confidence, 'existing', true, 'price_changed', false, 'preserved_classification', false);
    end if;
    insert into pi_competitor_products (manufacturer_id, name, part_number, url, price, currency, price_observed_at, claimed_fitment, dimensions, materials, construction,
                                        adjustability, included_hardware, availability, warranty, source_id, our_product_id, component, applicability, evidence_id, basis)
      values (v_mfr, p->>'name', nullif(p->>'part_number', ''), nullif(p->>'url', ''), v_price, case when v_price is not null then v_cur end, case when v_price is not null then now() end,
              nullif(p->>'claimed_fitment', ''), coalesce(p->'dimensions', '{}'::jsonb), nullif(p->>'materials', ''), nullif(p->>'construction', ''), nullif(p->>'adjustability', ''),
              nullif(p->>'included_hardware', ''), nullif(p->>'availability', ''), nullif(p->>'warranty', ''), nullif(p->>'source_id', '')::uuid, nullif(p->>'our_product_id', '')::uuid,
              v_comp, v_app, v_ev, v_basis)
      returning * into c;
    v_changed := v_price is not null;
  else
    v_changed := v_price is not null and c.price is distinct from v_price;
    v_keep := v_comp = 'unknown' and c.component is not null and c.component <> 'unknown';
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
  if v_price is not null and c.price = v_price then
    insert into pi_competitor_price_history (competitor_product_id, price, currency, source_id) values (c.id, v_price, v_cur, nullif(p->>'source_id', '')::uuid);
  end if;
  for v in select (x)::uuid from jsonb_array_elements_text(coalesce(p->'vehicle_ids', '[]'::jsonb)) x loop
    insert into pi_competitor_applications (competitor_product_id, vehicle_id) values (c.id, v) on conflict do nothing;
  end loop;
  perform pi_item(v_proj, 'competitor_product', c.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', c.id, 'existing', existed, 'price_changed', v_changed, 'preserved_classification', v_keep);
end $$;

------------------------------------------------------------------ approvals
create or replace function pi_require_reviewer() returns uuid language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null or not pi_is_admin() or not exists (select 1 from pi_competitor_reviewers where user_id = auth.uid()) then
    raise exception 'PI_REVIEWER: only a signed-in, listed administrator can approve';
  end if;
  return auth.uid();
end $$;

-- Evidence that may lift a protection: collected by research after it, read from a page, identity verified, about this product, from a different site, not a marketplace.
create or replace function pi_release_evidence(p_competitor uuid, p_evidence uuid, p_after timestamptz) returns jsonb language plpgsql stable security definer set search_path = public, pg_temp as $$
declare e pi_evidence; g pi_engine_evidence; f pi_page_fetches; u text; site text; body text; missing text;
begin
  select * into e from pi_evidence where id = p_evidence;
  select * into g from pi_engine_evidence where evidence_id = e.id;
  if e.id is null or g.evidence_id is null then raise exception 'PI_PROOF: the evidence was not collected by research'; end if;
  if g.content_hash <> pi_evidence_hash(e.source_id, e.evidence_type::text, e.claim, e.quote, e.extracted) then raise exception 'PI_PROOF: the evidence was altered after capture'; end if;
  select * into f from pi_page_fetches where id = g.fetch_id;
  if f.id is null then raise exception 'PI_PROOF: there is no page-fetch record for this evidence'; end if;
  if f.retrieved_at <= p_after then raise exception 'PI_PROOF: the page was fetched before the protection'; end if;
  if pi_flat(e.quote) = '  ' or position(pi_flat(e.quote) in pi_flat(f.page_text)) = 0 then raise exception 'PI_PROOF: the quotation is not in the fetched page'; end if;
  if e.evidence_type in ('manual_note', 'ai_summary', 'platform_inference') or coalesce(e.extracted->>'basis', '') <> 'full_page' then raise exception 'PI_PROOF: the evidence was not read from a full page'; end if;
  if e.created_at <= p_after then raise exception 'PI_PROOF: the evidence is older than the protection'; end if;
  if coalesce(e.extracted->'fields'->'identity'->>'status', '') <> 'verified' then raise exception 'PI_PROOF: the product identity in the evidence is not verified'; end if;
  select url into u from pi_sources where id = e.source_id;
  site := pi_site(u);
  if site is null or exists (select 1 from pi_competitor_identities where competitor_product_id = p_competitor and kind = 'site' and value = site)
     or exists (select 1 from pi_competitor_identities where competitor_product_id = p_competitor and kind = 'url' and pi_site(value) = site) then
    raise exception 'PI_PROOF: the evidence is not from an independent site';
  end if;
  if site ~ '^(amazon|ebay|aliexpress|alibaba|walmart|temu|etsy)\.' then raise exception 'PI_PROOF: a marketplace listing cannot support an approval'; end if;
  body := ' ' || lower(coalesce(e.quote, '') || ' ' || coalesce(e.extracted->>'passage', '')) || ' ';
  select string_agg(value, ' ') into missing from pi_competitor_identities where competitor_product_id = p_competitor and kind = 'name' and body !~ ('[^a-z0-9]' || value || 's?[^a-z0-9]');
  if missing is not null then raise exception 'PI_PROOF: the evidence does not name this product (missing %)', missing; end if;
  return to_jsonb(e) || jsonb_build_object('source_url', u);
end $$;

create or replace function pi_resolve_competitor_dispute(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid; d pi_competitor_disputes; snap jsonb; rid uuid;
begin
  who := pi_require_reviewer();
  select * into d from pi_competitor_disputes where id = (p->>'dispute_id')::uuid;
  if d.id is null then raise exception 'PI_PROOF: no such dispute'; end if;
  if not pi_meaningful(p->>'note') then raise exception 'PI_REASON: write what was checked, in at least three words'; end if;
  snap := pi_release_evidence(d.competitor_product_id, (p->>'evidence_id')::uuid, d.created_at);
  if snap->'extracted'->>'component' is distinct from p->>'component' then raise exception 'PI_PROOF: the evidence does not establish this type'; end if;
  insert into pi_competitor_reviews (dispute_id, evidence_id, component, note, reviewer_id, evidence_snapshot)
    values (d.id, (p->>'evidence_id')::uuid, p->>'component', p->>'note', who, snap) returning id into rid;
  insert into pi_competitor_protected_evidence (competitor_product_id, evidence_id) values (d.competitor_product_id, (p->>'evidence_id')::uuid) on conflict do nothing;
  update pi_competitor_products set component = p->>'component' where id = d.competitor_product_id;
  return jsonb_build_object('ok', true, 'review_id', rid);
exception when raise_exception or check_violation or unique_violation or not_null_violation or foreign_key_violation or invalid_text_representation then
  -- returned, not raised, so that this log row is committed
  insert into pi_competitor_audit (table_name, action, user_id, new_row) values ('pi_resolve_competitor_dispute', 'refused', auth.uid(), jsonb_build_object('request', p, 'error', sqlerrm));
  return jsonb_build_object('ok', false, 'error', sqlerrm);
end $$;

create or replace function pi_release_fit_lock(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid; l pi_competitor_fit_locks; snap jsonb; rid uuid;
begin
  who := pi_require_reviewer();
  select * into l from pi_competitor_fit_locks where id = (p->>'lock_id')::uuid;
  if l.id is null then raise exception 'PI_PROOF: no such lock'; end if;
  if not pi_meaningful(p->>'note') then raise exception 'PI_REASON: write what was checked, in at least three words'; end if;
  snap := pi_release_evidence(l.competitor_product_id, (p->>'evidence_id')::uuid, l.created_at);
  if not (coalesce(snap->'extracted'->'fields'->'fitment'->>'status', '') = 'verified' and coalesce(snap->'extracted'->'fields'->'fitment'->>'level', '') = 'confirmed') then
    raise exception 'PI_PROOF: the evidence does not confirm the fitment';
  end if;
  insert into pi_competitor_fit_releases (lock_id, note, reviewer_id, evidence_id, evidence_snapshot) values (l.id, p->>'note', who, (p->>'evidence_id')::uuid, snap) returning id into rid;
  insert into pi_competitor_protected_evidence (competitor_product_id, evidence_id) values (l.competitor_product_id, (p->>'evidence_id')::uuid) on conflict do nothing;
  return jsonb_build_object('ok', true, 'release_id', rid);
exception when raise_exception or check_violation or unique_violation or not_null_violation or foreign_key_violation or invalid_text_representation then
  -- returned, not raised, so that this log row is committed
  insert into pi_competitor_audit (table_name, action, user_id, new_row) values ('pi_release_fit_lock', 'refused', auth.uid(), jsonb_build_object('request', p, 'error', sqlerrm));
  return jsonb_build_object('ok', false, 'error', sqlerrm);
end $$;

create or replace function pi_review_competitor_hold(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare who uuid; h pi_competitor_holds; did uuid;
begin
  who := pi_require_reviewer();
  select * into h from pi_competitor_holds where id = (p->>'hold_id')::uuid;
  if h.id is null then raise exception 'PI_PROOF: no such held listing'; end if;
  if not pi_meaningful(p->>'note') then raise exception 'PI_REASON: write what was checked, in at least three words'; end if;
  if p->>'decision' = 'distinct' and h.confidence = 'certain' then
    raise exception 'PI_PROOF: this listing is certainly the protected product';
  end if;
  insert into pi_competitor_hold_decisions (hold_id, decision, note, reviewer_id) values (h.id, p->>'decision', p->>'note', who) returning id into did;
  return jsonb_build_object('ok', true, 'decision_id', did);
exception when raise_exception or check_violation or unique_violation or not_null_violation or foreign_key_violation or invalid_text_representation then
  -- returned, not raised, so that this log row is committed
  insert into pi_competitor_audit (table_name, action, user_id, new_row) values ('pi_review_competitor_hold', 'refused', auth.uid(), jsonb_build_object('request', p, 'error', sqlerrm));
  return jsonb_build_object('ok', false, 'error', sqlerrm);
end $$;

------------------------------------------------------------------ audit of every change made by a signed-in person
create or replace function pi_audit_competitor() returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is not null then
    insert into pi_competitor_audit (table_name, action, user_id, old_row, new_row) values (tg_table_name, tg_op, auth.uid(),
      case when tg_op = 'INSERT' then null else to_jsonb(old) end, case when tg_op = 'DELETE' then null else to_jsonb(new) end);
  end if;
  return null;
end $$;

------------------------------------------------------------------ fixed search paths
alter function pi_is_staff() set search_path = public, pg_temp;
alter function pi_is_admin() set search_path = public, pg_temp;
alter function pi_tick_valid(jsonb) set search_path = public, vault, pg_temp;

------------------------------------------------------------------ grants
do $$ declare f text; begin
  foreach f in array array['pi_is_app()', 'pi_valid_currency(text)', 'pi_meaningful(text)', 'pi_site(text)', 'pi_listing_url(text)', 'pi_maker_key(text)', 'pi_name_tokens(text,text)',
     'pi_is_protected(uuid)', 'pi_fit_cap(uuid)', 'pi_open_dispute(uuid)', 'pi_appl_rank(text)', 'pi_evidence_is_protected(uuid)', 'pi_protected_match(text,text,text,text,uuid)', 'pi_is_link_product(text)', 'pi_flat(text)', 'pi_evidence_hash(uuid,text,text,text,jsonb)',
     'pi_norm_url(text)', 'pi_norm_pn(text)', 'pi_norm_txt(text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
  foreach f in array array['pi_register_protected(uuid)', 'pi_require_reviewer()', 'pi_release_evidence(uuid,uuid,timestamptz)'] loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', f);
  end loop;
  foreach f in array array['pi_resolve_competitor_dispute(jsonb)', 'pi_release_fit_lock(jsonb)', 'pi_review_competitor_hold(jsonb)'] loop
    execute format('revoke all on function %s from public, anon, service_role', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  foreach f in array array['pi_ingest_competitor(jsonb)', 'pi_ingest_evidence(jsonb)', 'pi_record_fetch(jsonb)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

create or replace function pi_guard_competitor_link() returns trigger language plpgsql as $$
declare ids uuid[] := '{}'; p uuid; o jsonb; n jsonb;
begin
  if tg_op <> 'INSERT' then ids := ids || array[old.a_id, old.b_id]; o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then ids := ids || array[new.a_id, new.b_id]; n := to_jsonb(new); end if;
  select x into p from unnest(ids) x where pi_is_protected(x) limit 1;
  if p is null then if tg_op = 'DELETE' then return old; end if; return new; end if;
  if current_user = 'service_role' then   -- research: ignore the change and record the attempt
    insert into pi_competitor_blocked (dispute_id, fit_lock_id, kind, attempted)
      values ((select id from pi_competitor_disputes where competitor_product_id = p order by created_at limit 1),
              (select id from pi_competitor_fit_locks where competitor_product_id = p order by created_at limit 1),
              tg_table_name, jsonb_build_object('operation', tg_op, 'old', o, 'new', n));
    return null;
  end if;
  raise log 'PI_REFUSED PI_LINKS role=% user=%', current_user, auth.uid();
  raise exception 'PI_LINKS: comparison links of a protected record cannot be changed';
end $$;

------------------------------------------------------------------ 1. register what is already protected
do $$ declare c uuid; begin
  for c in select competitor_product_id from pi_competitor_disputes union select competitor_product_id from pi_competitor_fit_locks loop
    perform pi_register_protected(c);
  end loop;
end $$;

------------------------------------------------------------------ 2. add the new triggers beside the old ones
create or replace trigger pi_competitor_products_guard before insert or update or delete on pi_competitor_products for each row execute function pi_guard_competitor();
create or replace trigger pi_competitor_applications_guard before insert or update or delete on pi_competitor_applications for each row execute function pi_guard_competitor_child();
create or replace trigger pi_price_history_guard before insert or update or delete on pi_competitor_price_history for each row execute function pi_guard_competitor_child();
create or replace trigger pi_competitor_links_guard before insert or update or delete on pi_competitor_links for each row execute function pi_guard_competitor_link();
create or replace trigger pi_evidence_protect before insert or update or delete on pi_evidence for each row execute function pi_protect_evidence();
create or replace trigger pi_evidence_no_truncate before truncate on pi_evidence for each statement execute function pi_protect_evidence_truncate();
create or replace trigger pi_sources_protect_url before update on pi_sources for each row execute function pi_protect_source_url();
create or replace trigger pi_competitor_links_audit after insert or update or delete on pi_competitor_links for each row execute function pi_audit_competitor();
create or replace trigger pi_evidence_audit after update or delete on pi_evidence for each row execute function pi_audit_competitor();
create or replace trigger pi_sources_audit after update or delete on pi_sources for each row execute function pi_audit_competitor();
create or replace trigger pi_sources_keep before delete on pi_sources for each row execute function pi_keep_referenced();
create or replace trigger pi_manufacturers_keep before delete on pi_manufacturers for each row execute function pi_keep_referenced();
create or replace trigger pi_products_keep before delete on pi_products for each row execute function pi_keep_referenced();
create or replace trigger pi_disputes_register after insert on pi_competitor_disputes for each row execute function pi_track_protected();
create or replace trigger pi_fit_locks_register after insert on pi_competitor_fit_locks for each row execute function pi_track_protected();
create or replace trigger pi_competitor_products_register after update on pi_competitor_products for each row execute function pi_track_protected();
do $$ declare t text; begin
  foreach t in array array['pi_competitor_products', 'pi_competitor_applications', 'pi_competitor_price_history'] loop
    execute format('create or replace trigger %I after insert or update or delete on %I for each row execute function pi_audit_competitor()', t || '_audit', t);
  end loop;
end $$;

------------------------------------------------------------------ 3. check before removing anything
do $$ begin
  if exists (select 1 from (select competitor_product_id c, historical_evidence_id e from pi_competitor_disputes union all select competitor_product_id, null from pi_competitor_fit_locks) x
              where not exists (select 1 from pi_competitor_identities i where i.competitor_product_id = x.c and i.kind = 'url')
                 or not exists (select 1 from pi_competitor_protected_evidence p where p.competitor_product_id = x.c)
                 or exists (select 1 from (select competitor_product_id c2, correction_evidence_id n from pi_competitor_disputes union all select competitor_product_id, correction_evidence_id from pi_competitor_fit_locks) y
                             where y.c2 = x.c and not exists (select 1 from pi_competitor_protected_evidence p where p.competitor_product_id = y.c2 and p.evidence_id = y.n))
                 or (x.e is not null and not exists (select 1 from pi_competitor_protected_evidence p where p.competitor_product_id = x.c and p.evidence_id = x.e))) then
    raise exception 'PI_MIGRATE: an existing protected record was not fully registered';
  end if;
end $$;

do $$ declare x text; begin
  foreach x in array array['pi_evidence.pi_evidence_protect', 'pi_evidence.pi_evidence_no_truncate', 'pi_evidence.pi_evidence_engine', 'pi_sources.pi_sources_protect_url',
      'pi_competitor_links.pi_competitor_links_guard', 'pi_competitor_products.pi_competitor_products_guard'] loop
    if not exists (select 1 from pg_trigger t join pg_class c on c.oid = t.tgrelid where c.relname || '.' || t.tgname = x and t.tgenabled <> 'D') then
      raise exception 'PI_MIGRATE: trigger % is missing or disabled', x; end if;
  end loop;
end $$;

------------------------------------------------------------------ 4. only now remove the narrower old triggers
drop trigger if exists pi_competitor_products_dispute on pi_competitor_products;
drop trigger if exists pi_competitor_products_fitlock on pi_competitor_products;
drop trigger if exists pi_competitor_applications_dispute on pi_competitor_applications;
drop trigger if exists pi_price_history_dispute on pi_competitor_price_history;
drop trigger if exists pi_price_history_keep on pi_competitor_price_history;
drop function if exists pi_guard_disputed_product();
drop function if exists pi_guard_fit_lock();
drop function if exists pi_guard_disputed_child();
drop function if exists pi_keep_disputed_history();
