-- =====================================================================================================
-- TGK Parts Intelligence Center - Stage 1: research database (pi_* tables)
-- NOT APPLIED to live Supabase. Review, then run once in the SQL editor. Safe to run again.
--
-- Rules this file follows
--   * Only creates pi_* objects. It never alters, inserts into, updates or deletes any existing table
--     (fit_*, parts, assemblies, sales, Shopify or ERP data). The only existing table it READS is profiles.
--   * No soft links become hard links: pi_vehicles.fitment_ref is plain text, not a foreign key.
--   * No anonymous access. RLS on every table. Staff read, admin write (projects/jobs: owner or admin).
--   * Evidence is enforced by the database, not by the UI (deferred constraint triggers).
-- =====================================================================================================

-- ---------------------------------------------------------------------------------------- helpers
create or replace function pi_norm_pn(t text) returns text
  language sql immutable parallel safe as $$ select nullif(upper(regexp_replace(coalesce(t,''), '[^A-Za-z0-9]', '', 'g')), '') $$;

create or replace function pi_norm_url(t text) returns text
  language sql immutable parallel safe as $$
  -- drops the scheme, www., #fragment, tracking-only query parameters (utm_*, ref, fbclid, gclid...) and trailing slashes; real query parameters (product ids) are kept
  select nullif(lower(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
           split_part(coalesce(t,''), '#', 1), '^https?://(www\.)?', '', 'i'),
           '([?&])(utm_[a-z_]+|ref|fbclid|gclid|mc_cid|mc_eid)=[^&]*', '\1', 'gi'),
           '\?&+', '?'), '&&+', '&'), '[?&]+$', ''), '/+$', '')), '')
$$;

create or replace function pi_norm_txt(t text) returns text
  language sql immutable parallel safe as $$ select lower(btrim(regexp_replace(coalesce(t,''), '\s+', ' ', 'g'))) $$;

-- staff = anyone with an ERP profile row; admin = profile role admin / super_user.
create or replace function pi_is_staff() returns boolean
  language sql stable security definer set search_path = public as
$$ select exists (select 1 from profiles p where p.id = auth.uid()) $$;

create or replace function pi_is_admin() returns boolean
  language sql stable security definer set search_path = public as
$$ select exists (select 1 from profiles p where p.id = auth.uid() and p.role in ('admin', 'super_user')) $$;

create or replace function pi_touch() returns trigger language plpgsql as
$$ begin new.updated_at := now(); return new; end $$;

-- ---------------------------------------------------------------------------------------- enums
do $$ begin create type pi_verification as enum
  ('verified_manufacturer', 'verified_oem_doc', 'verified_measurement', 'verified_installation',
   'strong_evidence', 'unverified', 'rejected');
exception when duplicate_object then null; end $$;

do $$ begin create type pi_relation as enum ('direct_interchange', 'potential_interchange', 'not_compatible', 'insufficient_evidence');
exception when duplicate_object then null; end $$;

do $$ begin create type pi_evidence_type as enum
  ('manufacturer', 'oem_doc', 'measurement', 'installation', 'retailer', 'forum', 'spec_database',
   'upload', 'manual_note', 'platform_inference', 'ai_summary');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------------------------- reference data
create table if not exists pi_categories (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]+$'),
  name text not null,
  config jsonb not null default '{}'::jsonb,      -- category research framework: required fields, criteria, fitment rules
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists pi_manufacturers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  name_norm text generated always as (pi_norm_txt(name)) stored,
  kind text not null default 'unknown' check (kind in ('oem', 'aftermarket', 'retailer', 'unknown')),
  website text,
  created_at timestamptz not null default now(),
  unique (name_norm, kind)
);

create table if not exists pi_platforms (
  id uuid primary key default gen_random_uuid(),
  make text not null,
  code text not null,
  name text,
  notes text,
  created_at timestamptz not null default now(),
  unique (make, code)
);

create table if not exists pi_vehicles (
  id uuid primary key default gen_random_uuid(),
  make text not null,
  model text not null,
  generation text,
  chassis_code text,
  platform_id uuid references pi_platforms(id) on delete restrict,
  year_from int check (year_from between 1900 and 2100),
  year_to int check (year_to between 1900 and 2100),
  engine text,
  region text,
  suspension_system text,                         -- e.g. 'air', 'coil', 'adaptive'; research facts, not assumptions
  options jsonb not null default '{}'::jsonb,     -- factory options that change the part (air ride, sport suspension ...)
  fitment_ref text,                               -- optional SOFT reference to the production fit_vehicles row. Never a foreign key.
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (year_to is null or year_from is null or year_to >= year_from)
);
create unique index if not exists pi_vehicles_natural_uq on pi_vehicles (
  pi_norm_txt(make), pi_norm_txt(model), pi_norm_txt(chassis_code), coalesce(year_from, 0), coalesce(year_to, 0),
  pi_norm_txt(engine), pi_norm_txt(region), pi_norm_txt(suspension_system));

-- ---------------------------------------------------------------------------------------- research projects and jobs
create table if not exists pi_projects (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid references auth.users(id) on delete set null default auth.uid(),
  title text not null,
  research_type text not null check (research_type in
    ('vehicle', 'platform', 'oem_part', 'aftermarket_part', 'competitor_url', 'manufacturer', 'description',
     'existing_product', 'category', 'refresh')),
  category_id uuid references pi_categories(id) on delete restrict,
  input jsonb not null default '{}'::jsonb,
  depth text not null default 'quick' check (depth in ('quick', 'full', 'deep')),
  status text not null default 'queued' check (status in
    ('queued', 'running', 'completed', 'partial', 'failed', 'cancelled')),
  parent_project_id uuid references pi_projects(id) on delete set null,   -- a refresh points at the project it refreshes
  summary jsonb not null default '{}'::jsonb,
  report jsonb,                                                          -- structured development report (Stage 7)
  failure_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz
);
create index if not exists pi_projects_owner_idx on pi_projects (owner_id, created_at desc);
create index if not exists pi_projects_status_idx on pi_projects (status);

create table if not exists pi_jobs (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references pi_projects(id) on delete cascade,
  owner_id uuid references auth.users(id) on delete set null default auth.uid(),
  status text not null default 'queued' check (status in ('queued', 'running', 'completed', 'failed', 'cancelled')),
  attempts int not null default 0 check (attempts >= 0),
  max_attempts int not null default 3 check (max_attempts between 1 and 10),
  run_after timestamptz not null default now(),
  locked_at timestamptz,
  locked_by text,
  error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  finished_at timestamptz
);
create index if not exists pi_jobs_project_idx on pi_jobs (project_id);
create index if not exists pi_jobs_queue_idx on pi_jobs (run_after) where status = 'queued';

create table if not exists pi_job_steps (
  id uuid primary key default gen_random_uuid(),
  job_id uuid not null references pi_jobs(id) on delete cascade,
  seq int not null check (seq >= 0),
  kind text not null,                              -- search | fetch | extract | compare | score ...
  status text not null default 'queued' check (status in ('queued', 'running', 'completed', 'failed', 'skipped')),
  input jsonb not null default '{}'::jsonb,
  output jsonb,
  error text,
  attempts int not null default 0,
  started_at timestamptz,
  finished_at timestamptz,
  unique (job_id, seq)
);

-- ---------------------------------------------------------------------------------------- sources and evidence
create table if not exists pi_sources (
  id uuid primary key default gen_random_uuid(),
  url text not null,
  url_norm text generated always as (pi_norm_url(url)) stored,
  title text,
  domain text,
  source_type text not null default 'other' check (source_type in
    ('oem_catalog', 'oem_doc', 'manufacturer', 'retailer', 'forum', 'spec_database', 'upload', 'other')),
  first_retrieved_at timestamptz not null default now(),
  last_retrieved_at timestamptz not null default now(),
  retrieval_count int not null default 1,
  http_status int,
  fetch_error text,                                -- recorded limitation when a source could not be read
  content_hash text,
  freshness_days int not null default 90 check (freshness_days > 0),
  unique (url_norm)                                -- duplicate source detection
);

create table if not exists pi_evidence (
  id uuid primary key default gen_random_uuid(),
  source_id uuid references pi_sources(id) on delete restrict,
  project_id uuid references pi_projects(id) on delete set null,
  evidence_type pi_evidence_type not null,
  claim text not null,
  extracted jsonb not null default '{}'::jsonb,
  quote text check (quote is null or length(quote) <= 400),
  confidence smallint not null check (confidence between 0 and 100),
  retrieved_at timestamptz not null default now(),
  created_by uuid references auth.users(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  -- web-derived evidence must name its source; only these types may exist without one
  check (source_id is not null or evidence_type in ('measurement', 'installation', 'upload', 'manual_note'))
);
create index if not exists pi_evidence_source_idx on pi_evidence (source_id);
create index if not exists pi_evidence_project_idx on pi_evidence (project_id);

-- ---------------------------------------------------------------------------------------- products, part numbers
create table if not exists pi_products (
  id uuid primary key default gen_random_uuid(),
  category_id uuid not null references pi_categories(id) on delete restrict,
  name text not null,
  manufacturer_id uuid references pi_manufacturers(id) on delete restrict,
  kind text not null check (kind in ('tgk', 'competitor', 'oem', 'other')),
  subtype text,
  tgk_sku text,
  legacy_ref text,
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- ride-height links and headlight adjustment links are different products: keep them apart in the data
  constraint pi_products_ll_adj_ck check (
    tgk_sku is null
    or (tgk_sku ~* '^TGK-LL-ADJ' and coalesce(subtype, '') = 'headlight_adjustment_link')
    or (tgk_sku ~* '^TGK-LL-' and tgk_sku !~* '^TGK-LL-ADJ' and coalesce(subtype, '') = 'ride_height_link')
    or tgk_sku !~* '^TGK-LL-')
);
create unique index if not exists pi_products_tgk_sku_uq on pi_products (upper(tgk_sku)) where tgk_sku is not null;

create table if not exists pi_part_numbers (
  id uuid primary key default gen_random_uuid(),
  number text not null,
  number_norm text generated always as (pi_norm_pn(number)) stored,
  kind text not null check (kind in ('oem', 'aftermarket', 'tgk')),
  manufacturer_id uuid references pi_manufacturers(id) on delete restrict,
  product_id uuid references pi_products(id) on delete restrict,
  description text,
  lifecycle text not null default 'unknown' check (lifecycle in ('current', 'superseded', 'discontinued', 'unknown')),
  superseded_by uuid references pi_part_numbers(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (number_norm is not null),
  check (superseded_by is null or superseded_by <> id)
);
-- duplicate part number detection: same normalised number, same kind, same maker
create unique index if not exists pi_part_numbers_uq on pi_part_numbers
  (kind, number_norm, coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid));
create index if not exists pi_part_numbers_norm_idx on pi_part_numbers (number_norm);

create table if not exists pi_component_specs (
  id uuid primary key default gen_random_uuid(),
  part_number_id uuid not null references pi_part_numbers(id) on delete cascade,
  spec_key text not null,                          -- length_mm, thread, ball_stud_dia_mm, adjust_range_mm ...
  value_text text,
  value_num numeric,
  unit text,
  evidence_id uuid not null references pi_evidence(id) on delete restrict,   -- no dimension without evidence
  created_at timestamptz not null default now(),
  check (value_text is not null or value_num is not null),
  unique (part_number_id, spec_key, evidence_id)
);

-- ---------------------------------------------------------------------------------------- applications
create table if not exists pi_vehicle_parts (       -- one OEM number can link many vehicles
  id uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references pi_vehicles(id) on delete restrict,
  part_number_id uuid not null references pi_part_numbers(id) on delete restrict,
  position text not null default 'unspecified' check (position in ('front', 'rear', 'front_left', 'front_right', 'rear_left', 'rear_right', 'all', 'unspecified')),
  status pi_verification not null default 'unverified',
  created_at timestamptz not null default now(),
  unique (vehicle_id, part_number_id, position)
);

create table if not exists pi_applications (        -- a product fits a vehicle (a vehicle can have many products)
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references pi_products(id) on delete restrict,
  vehicle_id uuid not null references pi_vehicles(id) on delete restrict,
  position text not null default 'unspecified' check (position in ('front', 'rear', 'all', 'unspecified')),
  status pi_verification not null default 'unverified',
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (product_id, vehicle_id, position)
);

create table if not exists pi_application_evidence (
  application_id uuid not null references pi_applications(id) on delete cascade,
  evidence_id uuid not null references pi_evidence(id) on delete restrict,
  stance text not null default 'supports' check (stance in ('supports', 'contradicts')),
  primary key (application_id, evidence_id)
);

-- ---------------------------------------------------------------------------------------- cross-references
create table if not exists pi_crossrefs (
  id uuid primary key default gen_random_uuid(),
  left_part_id uuid not null references pi_part_numbers(id) on delete restrict,
  right_part_id uuid not null references pi_part_numbers(id) on delete restrict,
  relation pi_relation not null,
  confidence smallint not null check (confidence between 0 and 100),
  status pi_verification not null default 'unverified',
  notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (left_part_id < right_part_id),             -- one row per pair; callers order the pair
  check (relation <> 'insufficient_evidence' or status = 'unverified'),
  unique (left_part_id, right_part_id)
);

create table if not exists pi_crossref_evidence (
  crossref_id uuid not null references pi_crossrefs(id) on delete cascade,
  evidence_id uuid not null references pi_evidence(id) on delete restrict,
  stance text not null default 'supports' check (stance in ('supports', 'contradicts')),
  primary key (crossref_id, evidence_id)
);

-- ---------------------------------------------------------------------------------------- competitors
create table if not exists pi_competitor_products (
  id uuid primary key default gen_random_uuid(),
  manufacturer_id uuid references pi_manufacturers(id) on delete restrict,
  name text not null,
  part_number text,
  part_number_norm text generated always as (pi_norm_pn(part_number)) stored,
  url text,
  url_norm text generated always as (pi_norm_url(url)) stored,
  our_product_id uuid references pi_products(id) on delete set null,
  price numeric(10, 2) check (price is null or price >= 0),   -- null means "not found"; never estimated
  currency text default 'USD',
  price_observed_at timestamptz,
  claimed_fitment text,
  dimensions jsonb not null default '{}'::jsonb,
  materials text, construction text, adjustability text, included_hardware text, availability text, warranty text,
  source_id uuid references pi_sources(id) on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (price is null or price_observed_at is not null)
);
create unique index if not exists pi_competitor_url_uq on pi_competitor_products (url_norm) where url_norm is not null;
create unique index if not exists pi_competitor_pn_uq on pi_competitor_products
  (coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid), part_number_norm) where part_number_norm is not null;

create table if not exists pi_competitor_applications (
  competitor_product_id uuid not null references pi_competitor_products(id) on delete cascade,
  vehicle_id uuid not null references pi_vehicles(id) on delete restrict,
  primary key (competitor_product_id, vehicle_id)
);

-- ---------------------------------------------------------------------------------------- opportunities
create table if not exists pi_opportunities (
  id uuid primary key default gen_random_uuid(),
  project_id uuid references pi_projects(id) on delete set null,
  category_id uuid references pi_categories(id) on delete restrict,
  title text not null,
  recommendation text check (recommendation in
    ('expand_existing', 'modify_existing', 'new_product', 'avoid_saturated', 'research_more')),
  score numeric(5, 2) check (score between 0 and 100),
  score_breakdown jsonb not null default '{}'::jsonb,   -- every input tagged {value, basis: 'sourced'|'estimate'|'missing', evidence_id}
  confidence smallint check (confidence between 0 and 100),
  status pi_verification not null default 'unverified',
  summary text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists pi_opportunity_vehicles (
  opportunity_id uuid not null references pi_opportunities(id) on delete cascade,
  vehicle_id uuid not null references pi_vehicles(id) on delete restrict,
  primary key (opportunity_id, vehicle_id)
);

-- ---------------------------------------------------------------------------------------- history and reuse
create table if not exists pi_project_items (        -- what each project created, reused or refreshed
  project_id uuid not null references pi_projects(id) on delete cascade,
  target_type text not null check (target_type in
    ('product', 'part_number', 'vehicle', 'application', 'crossref', 'competitor_product', 'evidence', 'source', 'opportunity')),
  target_id uuid not null,
  role text not null check (role in ('created', 'reused', 'refreshed', 'conflict')),
  created_at timestamptz not null default now(),
  primary key (project_id, target_type, target_id, role)
);

create table if not exists pi_verification_records (  -- append-only review trail
  id uuid primary key default gen_random_uuid(),
  target_type text not null check (target_type in ('application', 'vehicle_part', 'crossref', 'opportunity')),
  target_id uuid not null,
  old_status pi_verification,
  new_status pi_verification not null,
  reviewer_id uuid references auth.users(id) on delete set null default auth.uid(),
  note text,
  created_at timestamptz not null default now()
);
create index if not exists pi_verification_target_idx on pi_verification_records (target_type, target_id);

create or replace function pi_no_change() returns trigger language plpgsql as
$$ begin raise exception 'pi_verification_records is append-only'; end $$;
drop trigger if exists pi_verification_append_only on pi_verification_records;
create trigger pi_verification_append_only before update or delete on pi_verification_records
  for each row execute function pi_no_change();

-- ---------------------------------------------------------------------------------------- legacy import tracking
create table if not exists pi_import_batches (
  id uuid primary key default gen_random_uuid(),
  tool text not null check (tool in ('lowering_link', 'crossref_mapper', 'motor_mount', 'sku_map')),
  counts jsonb not null default '{}'::jsonb,
  created_by uuid references auth.users(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists pi_legacy_records (       -- originals are kept verbatim; the legacy workspace rows are never touched
  id uuid primary key default gen_random_uuid(),
  batch_id uuid not null references pi_import_batches(id) on delete cascade,
  tool text not null,
  legacy_id text not null,                          -- original identifier (SKU, array index key, group id)
  payload jsonb not null,
  outcome text not null check (outcome in ('imported', 'duplicate', 'conflict', 'needs_review', 'failed')),
  target_type text,
  target_id uuid,
  note text,
  created_at timestamptz not null default now(),
  unique (batch_id, tool, legacy_id)
);

-- ---------------------------------------------------------------------------------------- evidence rules (deferred constraint triggers)
-- A row may be inserted before its evidence in the same transaction; the rule is checked at COMMIT.

create or replace function pi_check_application_evidence() returns trigger language plpgsql as $$
begin
  if new.status in ('verified_manufacturer', 'verified_oem_doc', 'verified_measurement', 'verified_installation', 'strong_evidence') then
    if not exists (select 1 from pi_application_evidence ae join pi_evidence e on e.id = ae.evidence_id
                   where ae.application_id = new.id and ae.stance = 'supports' and e.evidence_type not in ('platform_inference', 'ai_summary')) then
      raise exception 'application % is marked % but has no supporting non-inferred evidence', new.id, new.status using errcode = '23514';
    end if;
  end if;
  return null;
end $$;
drop trigger if exists pi_application_evidence_ck on pi_applications;
create constraint trigger pi_application_evidence_ck after insert or update of status on pi_applications
  deferrable initially deferred for each row execute function pi_check_application_evidence();

create or replace function pi_check_crossref_evidence() returns trigger language plpgsql as $$
declare strong int; srcs int; total int;
begin
  if new.relation = 'insufficient_evidence' then return null; end if;   -- an honest "we do not know yet" needs no proof
  select count(*) into total from pi_crossref_evidence where crossref_id = new.id;
  if total = 0 then
    raise exception 'cross-reference % has no evidence', new.id using errcode = '23514';
  end if;
  if new.relation = 'direct_interchange' or new.status <> 'unverified' and new.status <> 'rejected' then
    select count(*) filter (where e.evidence_type in ('manufacturer', 'oem_doc', 'measurement', 'installation')),
           count(distinct e.source_id) filter (where e.evidence_type not in ('platform_inference', 'ai_summary'))
      into strong, srcs
      from pi_crossref_evidence ce join pi_evidence e on e.id = ce.evidence_id
     where ce.crossref_id = new.id and ce.stance = 'supports';
    if new.relation = 'direct_interchange' and strong = 0 and srcs < 2 then
      raise exception 'direct interchange % needs manufacturer/OEM/measurement/installation evidence or two independent sources', new.id using errcode = '23514';
    end if;
    if new.status <> 'unverified' and new.status <> 'rejected' and strong = 0 and srcs = 0 then
      raise exception 'cross-reference % is marked % without supporting non-inferred evidence', new.id, new.status using errcode = '23514';
    end if;
  end if;
  return null;
end $$;
drop trigger if exists pi_crossref_evidence_ck on pi_crossrefs;
create constraint trigger pi_crossref_evidence_ck after insert or update of relation, status on pi_crossrefs
  deferrable initially deferred for each row execute function pi_check_crossref_evidence();


-- ---------------------------------------------------------------------------------------- approvals are admin-only
-- Only an administrator (admin / super_user) can set a verified status. The research engine runs as service_role,
-- has no signed-in user, and is therefore always refused: it can propose, never approve.
-- postgres / supabase_admin / true superusers are the project owner in the SQL editor (maintenance and test fixtures).
create or replace function pi_guard_approval() returns trigger language plpgsql as $$
begin
  if new.status in ('verified_manufacturer', 'verified_oem_doc', 'verified_measurement', 'verified_installation', 'strong_evidence')
     and (tg_op = 'INSERT' or old.status is distinct from new.status)
     and not pi_is_admin() and current_user not in ('postgres', 'supabase_admin')
     and not exists (select 1 from pg_roles r where r.rolname = current_user and r.rolsuper) then
    raise exception 'only an administrator can approve (%) on %', new.status, tg_table_name using errcode = '42501';
  end if;
  return new;
end $$;
do $$ declare t text; begin
  foreach t in array array['pi_applications', 'pi_crossrefs', 'pi_vehicle_parts', 'pi_opportunities'] loop
    execute format('drop trigger if exists %I on %I', t || '_approval_guard', t);
    execute format('create trigger %I before insert or update of status on %I for each row execute function pi_guard_approval()', t || '_approval_guard', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------- views: freshness and conflicts
create or replace view pi_evidence_freshness with (security_invoker = true) as
  select e.id as evidence_id, e.source_id, e.claim, e.retrieved_at,
         s.freshness_days,
         now() - e.retrieved_at as age,
         (e.retrieved_at < now() - make_interval(days => coalesce(s.freshness_days, 90))) as is_stale
    from pi_evidence e left join pi_sources s on s.id = e.source_id;

-- Same part, same spec, different values from different evidence = conflict to review (never silently merged).
create or replace view pi_spec_conflicts with (security_invoker = true) as
  select part_number_id, spec_key,
         count(distinct coalesce(value_num::text, pi_norm_txt(value_text))) as distinct_values,
         array_agg(distinct coalesce(value_num::text, value_text)) as values_seen,
         array_agg(evidence_id) as evidence_ids
    from pi_component_specs
   group by part_number_id, spec_key
  having count(distinct coalesce(value_num::text, pi_norm_txt(value_text))) > 1;

-- A target with both supporting and contradicting evidence.
create or replace view pi_evidence_conflicts with (security_invoker = true) as
  select 'application'::text as target_type, application_id as target_id, count(*) filter (where stance = 'supports') as supports,
         count(*) filter (where stance = 'contradicts') as contradicts
    from pi_application_evidence group by application_id
  having count(*) filter (where stance = 'supports') > 0 and count(*) filter (where stance = 'contradicts') > 0
  union all
  select 'crossref', crossref_id, count(*) filter (where stance = 'supports'), count(*) filter (where stance = 'contradicts')
    from pi_crossref_evidence group by crossref_id
  having count(*) filter (where stance = 'supports') > 0 and count(*) filter (where stance = 'contradicts') > 0;

-- Verification queue: everything still waiting on a human.
create or replace view pi_verification_queue with (security_invoker = true) as
  select 'application'::text as target_type, id as target_id, created_at from pi_applications where status = 'unverified'
  union all select 'crossref', id, created_at from pi_crossrefs where status = 'unverified'
  union all select 'vehicle_part', id, created_at from pi_vehicle_parts where status = 'unverified'
  union all select 'opportunity', id, created_at from pi_opportunities where status = 'unverified';

-- Research that is out of date and worth refreshing.
create or replace function pi_stale_evidence(p_limit int default 100)
returns table (evidence_id uuid, source_id uuid, claim text, retrieved_at timestamptz)
language sql stable as $$
  select f.evidence_id, f.source_id, f.claim, f.retrieved_at from pi_evidence_freshness f
   where f.is_stale order by f.retrieved_at asc limit greatest(p_limit, 1)
$$;

-- ---------------------------------------------------------------------------------------- updated_at triggers
do $$ declare t text; begin
  foreach t in array array['pi_categories', 'pi_vehicles', 'pi_projects', 'pi_jobs', 'pi_products', 'pi_part_numbers',
                           'pi_applications', 'pi_crossrefs', 'pi_competitor_products', 'pi_opportunities'] loop
    execute format('drop trigger if exists %I on %I', t || '_touch', t);
    execute format('create trigger %I before update on %I for each row execute function pi_touch()', t || '_touch', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------- row level security
-- Knowledge tables: staff read, admin write.
do $$ declare t text; begin
  foreach t in array array[
    'pi_categories', 'pi_manufacturers', 'pi_platforms', 'pi_vehicles', 'pi_sources', 'pi_evidence', 'pi_products',
    'pi_part_numbers', 'pi_component_specs', 'pi_vehicle_parts', 'pi_applications', 'pi_application_evidence',
    'pi_crossrefs', 'pi_crossref_evidence', 'pi_competitor_products', 'pi_competitor_applications',
    'pi_opportunities', 'pi_opportunity_vehicles', 'pi_project_items', 'pi_import_batches', 'pi_legacy_records'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon, public', t);
    execute format('grant select, insert, update, delete on %I to authenticated', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_staff())', t || '_read', t);
    execute format('drop policy if exists %I on %I', t || '_write', t);
    execute format('create policy %I on %I for all to authenticated using (pi_is_admin()) with check (pi_is_admin())', t || '_write', t);
  end loop;
end $$;

-- Verification trail: staff read, admin insert only (append-only is also enforced by trigger).
alter table pi_verification_records enable row level security;
revoke all on pi_verification_records from anon, public;
grant select, insert on pi_verification_records to authenticated;
drop policy if exists pi_verification_records_read on pi_verification_records;
create policy pi_verification_records_read on pi_verification_records for select to authenticated using (pi_is_staff());
drop policy if exists pi_verification_records_insert on pi_verification_records;
create policy pi_verification_records_insert on pi_verification_records for insert to authenticated
  with check (pi_is_admin() and reviewer_id = auth.uid());

-- Projects and jobs: staff read; a staff member creates and changes only their own; admin can change any.
alter table pi_projects enable row level security;
revoke all on pi_projects from anon, public;
grant select, insert, update, delete on pi_projects to authenticated;
drop policy if exists pi_projects_read on pi_projects;
create policy pi_projects_read on pi_projects for select to authenticated using (pi_is_staff());
drop policy if exists pi_projects_insert on pi_projects;
create policy pi_projects_insert on pi_projects for insert to authenticated with check (pi_is_staff() and owner_id = auth.uid());
drop policy if exists pi_projects_update on pi_projects;
create policy pi_projects_update on pi_projects for update to authenticated
  using (pi_is_admin() or (pi_is_staff() and owner_id = auth.uid()))
  with check (pi_is_admin() or (pi_is_staff() and owner_id = auth.uid()));
drop policy if exists pi_projects_delete on pi_projects;
create policy pi_projects_delete on pi_projects for delete to authenticated using (pi_is_admin());

alter table pi_jobs enable row level security;
revoke all on pi_jobs from anon, public;
grant select, insert, update, delete on pi_jobs to authenticated;
drop policy if exists pi_jobs_read on pi_jobs;
create policy pi_jobs_read on pi_jobs for select to authenticated using (pi_is_staff());
drop policy if exists pi_jobs_insert on pi_jobs;
create policy pi_jobs_insert on pi_jobs for insert to authenticated
  with check (pi_is_admin() or (pi_is_staff() and owner_id = auth.uid()
    and exists (select 1 from pi_projects p where p.id = project_id and p.owner_id = auth.uid())));
drop policy if exists pi_jobs_update on pi_jobs;
create policy pi_jobs_update on pi_jobs for update to authenticated
  using (pi_is_admin() or (pi_is_staff() and owner_id = auth.uid()))
  with check (pi_is_admin() or (pi_is_staff() and owner_id = auth.uid()));
drop policy if exists pi_jobs_delete on pi_jobs;
create policy pi_jobs_delete on pi_jobs for delete to authenticated using (pi_is_admin());

alter table pi_job_steps enable row level security;
revoke all on pi_job_steps from anon, public;
grant select, insert, update, delete on pi_job_steps to authenticated;
drop policy if exists pi_job_steps_read on pi_job_steps;
create policy pi_job_steps_read on pi_job_steps for select to authenticated using (pi_is_staff());
drop policy if exists pi_job_steps_write on pi_job_steps;
create policy pi_job_steps_write on pi_job_steps for all to authenticated
  using (pi_is_admin() or exists (select 1 from pi_jobs j where j.id = job_id and j.owner_id = auth.uid()))
  with check (pi_is_admin() or exists (select 1 from pi_jobs j where j.id = job_id and j.owner_id = auth.uid()));

-- helper functions and views are readable by signed-in users only (RLS still applies through security_invoker)
revoke all on pi_evidence_freshness, pi_spec_conflicts, pi_evidence_conflicts, pi_verification_queue from anon, public;
grant select on pi_evidence_freshness, pi_spec_conflicts, pi_evidence_conflicts, pi_verification_queue to authenticated;
revoke all on function pi_stale_evidence(int), pi_is_staff(), pi_is_admin() from anon, public;
grant execute on function pi_stale_evidence(int), pi_is_staff(), pi_is_admin() to authenticated;

-- ---------------------------------------------------------------------------------------- seed: categories only (no research data)
insert into pi_categories (slug, name, config) values
  ('air-suspension-lowering-links', 'Air suspension lowering links (ride-height sensor links)',
   '{"note":"Ride-height sensor links only. Not springs, coilovers or headlight adjustment links."}'::jsonb),
  ('headlight-adjustment-links', 'Headlight level adjustment links', '{"note":"Separate from ride-height links (TGK-LL-ADJ01)."}'::jsonb),
  ('suspension-components', 'Suspension components', '{}'::jsonb),
  ('control-arms-sway-bars', 'Control arms and sway bars', '{}'::jsonb),
  ('exhaust', 'Exhaust systems', '{}'::jsonb),
  ('lighting', 'Lighting', '{}'::jsonb),
  ('body-aero', 'Body components and aero', '{}'::jsonb),
  ('wheels-hardware', 'Wheels and wheel hardware', '{}'::jsonb),
  ('engine-performance', 'Engine and performance components', '{}'::jsonb),
  ('braking', 'Braking systems', '{}'::jsonb),
  ('interior', 'Interior components', '{}'::jsonb),
  ('drivetrain', 'Drivetrain components', '{}'::jsonb),
  ('motor-mounts', 'Motor and transmission mounts', '{}'::jsonb)
on conflict (slug) do nothing;
