-- PIC production core: the 8 migrations in order, concatenated. NOT executed by anyone yet. Run in the PRODUCTION SQL editor only after Jon's approval.

-- ===== 20261221000000_pi_stage1_schema.sql =====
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

-- ===== 20261221000100_pi_stage2_engine.sql =====
-- =====================================================================================================
-- TGK Parts Intelligence Center - Stage 2/3 engine layer: job queue, rate limits, logging, knowledge-base ingest.
-- Run AFTER 20261221000000_pi_stage1_schema.sql. NOT APPLIED to live Supabase. Safe to run again.
--
-- A queue table does not run itself. Something must call the pi-research edge function on a clock:
--   1. the browser "kick" when a project starts (immediate), and
--   2. pg_cron + pg_net every minute (see supabase/pi-scheduler/README.md), or the GitHub Actions fallback.
-- The functions below make that safe: a step is claimed with FOR UPDATE SKIP LOCKED and a lease, results are fenced
-- by the attempt number, and crashed workers are recovered when their lease runs out.
--
-- Engine functions take one jsonb argument `p`, run as service_role (SECURITY INVOKER) and are NOT executable by
-- anon or authenticated. Because service_role has no signed-in user, the approval guard in stage 1 refuses it every
-- verified status: the engine can propose but never approve.
-- =====================================================================================================

-- ---------------------------------------------------------------------------------------- columns
alter table pi_job_steps add column if not exists run_after timestamptz not null default now();
alter table pi_job_steps add column if not exists locked_by text;
alter table pi_job_steps add column if not exists locked_at timestamptz;
alter table pi_job_steps add column if not exists lease_expires_at timestamptz;
alter table pi_job_steps add column if not exists max_attempts int not null default 3 check (max_attempts between 1 and 10);
alter table pi_job_steps add column if not exists optional boolean not null default false;
alter table pi_job_steps add column if not exists outcome text
  check (outcome in ('completed', 'no_results', 'source_unavailable', 'search_failed', 'conflicting', 'unverified'));
alter table pi_jobs add column if not exists cancel_requested boolean not null default false;
alter table pi_jobs add column if not exists timeout_at timestamptz not null default now() + interval '2 hours';
alter table pi_part_numbers add column if not exists supersession_evidence_id uuid references pi_evidence(id) on delete set null;
create index if not exists pi_job_steps_queue_idx on pi_job_steps (job_id, seq) where status in ('queued', 'running');
create unique index if not exists pi_evidence_dedupe_uq on pi_evidence (source_id, pi_norm_txt(claim)) where source_id is not null;

-- ---------------------------------------------------------------------------------------- new tables
create table if not exists pi_job_log (
  id bigint generated always as identity primary key,
  job_id uuid references pi_jobs(id) on delete cascade,
  step_id uuid references pi_job_steps(id) on delete set null,
  level text not null check (level in ('debug', 'info', 'warn', 'error')),
  message text not null,
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists pi_job_log_job_idx on pi_job_log (job_id, id);

create table if not exists pi_rate_limits (bucket text primary key, window_start timestamptz not null default now(), n int not null default 0);

create table if not exists pi_trusted_domains (          -- only an admin can promote a domain to manufacturer / OEM-document status
  domain text primary key check (domain = lower(domain)),
  source_type text not null check (source_type in ('oem_catalog', 'oem_doc', 'manufacturer', 'spec_database')),
  note text,
  created_at timestamptz not null default now()
);

create table if not exists pi_product_oem_refs (          -- the OEM component our product replaces or modifies
  product_id uuid not null references pi_products(id) on delete restrict,
  part_number_id uuid not null references pi_part_numbers(id) on delete restrict,
  note text,
  primary key (product_id, part_number_id)
);

create table if not exists pi_research_coverage (         -- what has actually been searched, so "none found" is never confused with "never looked"
  vehicle_id uuid not null references pi_vehicles(id) on delete cascade,
  topic text not null check (topic in ('oem_links', 'air_option', 'competitors')),
  outcome text not null check (outcome in ('completed', 'no_results', 'source_unavailable', 'search_failed', 'conflicting', 'unverified')),
  project_id uuid references pi_projects(id) on delete set null,
  researched_at timestamptz not null default now(),
  primary key (vehicle_id, topic)
);

create table if not exists pi_competitor_price_history (
  id bigint generated always as identity primary key,
  competitor_product_id uuid not null references pi_competitor_products(id) on delete cascade,
  price numeric(10, 2) not null check (price >= 0),
  currency text,
  source_id uuid references pi_sources(id) on delete set null,
  observed_at timestamptz not null default now()
);

create table if not exists pi_competitor_links (          -- "these two look like the same design" - never "identical" without evidence
  a_id uuid not null references pi_competitor_products(id) on delete cascade,
  b_id uuid not null references pi_competitor_products(id) on delete cascade,
  relation text not null default 'appears_similar' check (relation in ('appears_similar', 'confirmed_same_design')),
  basis text not null,
  evidence_id uuid references pi_evidence(id) on delete restrict,
  created_at timestamptz not null default now(),
  primary key (a_id, b_id),
  check (a_id < b_id),
  check (relation <> 'confirmed_same_design' or evidence_id is not null)
);

-- ---------------------------------------------------------------------------------------- RLS for the new tables
do $$ declare t text; begin
  foreach t in array array['pi_trusted_domains', 'pi_product_oem_refs', 'pi_research_coverage', 'pi_competitor_price_history', 'pi_competitor_links'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from anon, public', t);
    execute format('grant select, insert, update, delete on %I to authenticated', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_staff())', t || '_read', t);
    execute format('drop policy if exists %I on %I', t || '_write', t);
    execute format('create policy %I on %I for all to authenticated using (pi_is_admin()) with check (pi_is_admin())', t || '_write', t);
  end loop;
end $$;

alter table pi_job_log enable row level security;
revoke all on pi_job_log from anon, public;
grant select on pi_job_log to authenticated;
drop policy if exists pi_job_log_read on pi_job_log;
create policy pi_job_log_read on pi_job_log for select to authenticated using (pi_is_staff());

alter table pi_rate_limits enable row level security;       -- no policies: only service_role (bypasses RLS) can touch it
revoke all on pi_rate_limits from anon, authenticated, public;

-- service_role (the edge function) needs table access; on Supabase it normally has it already, this makes it explicit.
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute (select 'grant select, insert, update, delete on ' || string_agg(quote_ident(tablename), ', ') || ' to service_role'
               from pg_tables where schemaname = 'public' and tablename like 'pi\_%');
    execute 'grant usage, select on all sequences in schema public to service_role';
    execute (select coalesce('grant select on ' || string_agg(quote_ident(viewname), ', ') || ' to service_role', 'select 1')
               from pg_views where schemaname = 'public' and viewname like 'pi\_%');
  end if;
end $$;

-- ---------------------------------------------------------------------------------------- queue helpers
create or replace function pi_log(p_job uuid, p_step uuid, p_level text, p_msg text, p_detail jsonb default '{}'::jsonb)
returns void language sql as
$$ insert into pi_job_log (job_id, step_id, level, message, detail) values (p_job, p_step, p_level, left(p_msg, 2000), coalesce(p_detail, '{}'::jsonb)) $$;

-- fixed-window rate limit. Returns false (and does not count the call) when the bucket is full.
create or replace function pi_rate_take(p jsonb) returns boolean language plpgsql as $$
declare v_bucket text := p->>'bucket'; v_limit int := (p->>'limit')::int; v_win int := coalesce((p->>'window_seconds')::int, 60); c int;
begin
  insert into pi_rate_limits as r (bucket, window_start, n) values (v_bucket, now(), 1)
  on conflict (bucket) do update set
    n = case when r.window_start < now() - make_interval(secs => v_win) then 1 else r.n + 1 end,
    window_start = case when r.window_start < now() - make_interval(secs => v_win) then now() else r.window_start end
  returning n into c;
  if c > v_limit then update pi_rate_limits set n = n - 1 where bucket = v_bucket; return false; end if;
  return true;
end $$;

-- decide the job's (and project's) state after any step change
create or replace function pi_job_settle(p_job uuid) returns void language plpgsql as $$
declare j pi_jobs; v_failed int; v_open int; v_running int; v_done int; v_skipped_err int; v_status text;
begin
  select * into j from pi_jobs where id = p_job for update;
  if not found or j.status in ('completed', 'failed', 'cancelled') then return; end if;
  select count(*) filter (where status = 'failed'),
         count(*) filter (where status in ('queued', 'running')),
         count(*) filter (where status = 'running' and lease_expires_at > now()),
         count(*) filter (where status = 'completed'),
         count(*) filter (where status = 'skipped' and error is not null and error <> 'cancelled')
    into v_failed, v_open, v_running, v_done, v_skipped_err
    from pi_job_steps where job_id = p_job;
  if v_failed > 0 then
    update pi_job_steps set status = 'skipped', error = coalesce(error, 'skipped: an earlier step failed')
     where job_id = p_job and status in ('queued', 'running');
    update pi_jobs set status = 'failed', finished_at = now(), error = coalesce(error, 'a required step failed') where id = p_job;
    update pi_projects set status = case when v_done > 0 then 'partial' else 'failed' end, completed_at = now(),
           failure_note = 'a required research step failed; see the job log' where id = j.project_id;
  elsif j.cancel_requested and v_running = 0 then
    update pi_job_steps set status = 'skipped', error = 'cancelled' where job_id = p_job and status in ('queued', 'running');
    update pi_jobs set status = 'cancelled', finished_at = now() where id = p_job;
    update pi_projects set status = 'cancelled', completed_at = now() where id = j.project_id;
  elsif v_open = 0 then
    update pi_jobs set status = 'completed', finished_at = now() where id = p_job;
    update pi_projects set status = case when v_skipped_err > 0 then 'partial' else 'completed' end, completed_at = now() where id = j.project_id;
  end if;
end $$;

-- timeouts, crashed workers and cancellations. Called at the start of every claim.
create or replace function pi_reap(p jsonb default '{}'::jsonb) returns jsonb language plpgsql as $$
declare r record; n_timeout int := 0; n_exhausted int := 0; n_cancel int := 0;
begin
  for r in select id, project_id from pi_jobs where status in ('queued', 'running') and timeout_at <= now() for update skip locked loop
    perform pi_log(r.id, null, 'error', 'job timed out');
    update pi_job_steps set status = 'skipped', error = 'job timed out' where job_id = r.id and status in ('queued', 'running');
    update pi_jobs set status = 'failed', error = 'job timed out', finished_at = now() where id = r.id;
    update pi_projects set status = case when exists (select 1 from pi_job_steps where job_id = r.id and status = 'completed') then 'partial' else 'failed' end,
           completed_at = now(), failure_note = 'timed out' where id = r.project_id;
    n_timeout := n_timeout + 1;
  end loop;
  for r in select s.id, s.job_id, s.optional from pi_job_steps s
            where s.status = 'running' and s.lease_expires_at < now() and s.attempts >= s.max_attempts for update skip locked loop
    perform pi_log(r.job_id, r.id, 'error', 'worker lease expired and attempts are exhausted');
    update pi_job_steps set status = case when r.optional then 'skipped' else 'failed' end, error = 'worker lease expired; attempts exhausted',
           finished_at = now(), lease_expires_at = null where id = r.id;
    perform pi_job_settle(r.job_id);
    n_exhausted := n_exhausted + 1;
  end loop;
  for r in select id from pi_jobs where status in ('queued', 'running') and cancel_requested loop
    perform pi_job_settle(r.id); n_cancel := n_cancel + 1;
  end loop;
  return jsonb_build_object('timed_out_jobs', n_timeout, 'exhausted_steps', n_exhausted, 'cancel_checked', n_cancel);
end $$;

-- Claim the next runnable step: the lowest-numbered unfinished step of a live job, queued and due, or running with an
-- expired lease (a crashed worker). Only one worker can win a step; completed steps are never claimed again.
create or replace function pi_claim_step(p jsonb) returns jsonb language plpgsql as $$
declare v_worker text := coalesce(p->>'worker', 'worker'); v_lease int := coalesce((p->>'lease_seconds')::int, 150);
        s pi_job_steps; j pi_jobs; pr pi_projects;
begin
  perform pi_reap();
  select st.* into s from pi_job_steps st join pi_jobs jb on jb.id = st.job_id
   where jb.status in ('queued', 'running') and not jb.cancel_requested and jb.timeout_at > now()
     and ((st.status = 'queued' and st.run_after <= now()) or (st.status = 'running' and st.lease_expires_at < now()))
     and st.attempts < st.max_attempts
     and st.seq = (select min(x.seq) from pi_job_steps x where x.job_id = st.job_id and x.status not in ('completed', 'skipped'))
   order by jb.created_at, st.seq
   limit 1 for update of st skip locked;
  if not found then return null; end if;
  update pi_job_steps set status = 'running', attempts = attempts + 1, locked_by = v_worker, locked_at = now(),
         lease_expires_at = now() + make_interval(secs => v_lease), started_at = coalesce(started_at, now()), error = null
   where id = s.id returning * into s;
  update pi_jobs set status = 'running' where id = s.job_id and status = 'queued' returning * into j;
  if j.id is null then select * into j from pi_jobs where id = s.job_id; end if;
  select * into pr from pi_projects where id = j.project_id;
  update pi_projects set status = 'running' where id = pr.id and status = 'queued';
  return jsonb_build_object('step', to_jsonb(s), 'job', jsonb_build_object('id', j.id, 'project_id', j.project_id, 'owner_id', j.owner_id),
                            'project', jsonb_build_object('id', pr.id, 'title', pr.title, 'research_type', pr.research_type,
                                       'category_id', pr.category_id, 'category_slug', (select slug from pi_categories where id = pr.category_id), 'input', pr.input, 'depth', pr.depth));
end $$;

-- stale-result fence: only the worker that holds the CURRENT attempt may report on a step
create or replace function pi_step_is_current(p_step uuid, p_attempt int, p_worker text) returns boolean language sql stable as
$$ select exists (select 1 from pi_job_steps where id = p_step and status = 'running' and attempts = p_attempt and locked_by = p_worker) $$;

create or replace function pi_complete_step(p jsonb) returns jsonb language plpgsql as $$
declare s pi_job_steps; j pi_jobs; e jsonb; n int; v_max int := 60;
begin
  select * into s from pi_job_steps where id = (p->>'step_id')::uuid for update;
  if not found or not pi_step_is_current(s.id, (p->>'attempt')::int, p->>'worker') then
    if found then perform pi_log(s.job_id, s.id, 'warn', 'ignored a stale completion (another worker owns this step or it already finished)', p - 'output'); end if;
    return jsonb_build_object('ok', false, 'reason', 'stale');
  end if;
  update pi_job_steps set status = 'completed', output = coalesce(p->'output', '{}'::jsonb), outcome = nullif(p->>'outcome', ''),
         finished_at = now(), lease_expires_at = null, error = null where id = s.id;
  select * into j from pi_jobs where id = s.job_id;
  if not j.cancel_requested and jsonb_typeof(p->'enqueue') = 'array' then
    select count(*) into n from pi_job_steps where job_id = s.job_id;
    for e in select * from jsonb_array_elements(p->'enqueue') loop
      if n >= v_max then perform pi_log(s.job_id, s.id, 'error', 'step limit reached; extra steps were not queued', jsonb_build_object('limit', v_max)); exit; end if;
      insert into pi_job_steps (job_id, seq, kind, input, optional, max_attempts)
        values (s.job_id, (select coalesce(max(seq), -1) + 1 from pi_job_steps where job_id = s.job_id), e->>'kind',
                coalesce(e->'input', '{}'::jsonb), coalesce((e->>'optional')::boolean, false), coalesce((e->>'max_attempts')::int, 3));
      n := n + 1;
    end loop;
  end if;
  perform pi_log(s.job_id, s.id, 'info', 'step completed: ' || s.kind, jsonb_build_object('outcome', p->>'outcome'));
  perform pi_job_settle(s.job_id);
  return jsonb_build_object('ok', true);
end $$;

create or replace function pi_fail_step(p jsonb) returns jsonb language plpgsql as $$
declare s pi_job_steps; v_retry boolean := coalesce((p->>'retryable')::boolean, false); v_delay int;
begin
  select * into s from pi_job_steps where id = (p->>'step_id')::uuid for update;
  if not found or not pi_step_is_current(s.id, (p->>'attempt')::int, p->>'worker') then
    return jsonb_build_object('ok', false, 'reason', 'stale');
  end if;
  perform pi_log(s.job_id, s.id, 'error', 'step failed: ' || coalesce(p->>'error', 'unknown error'),
                 jsonb_build_object('attempt', s.attempts, 'retryable', v_retry, 'kind', s.kind, 'outcome', p->>'outcome'));
  if v_retry and s.attempts < s.max_attempts then
    v_delay := greatest(least(3600, 30 * (2 ^ (s.attempts - 1))::int), coalesce((p->>'retry_after_seconds')::int, 0));   -- 30s, 60s, 120s ... capped at 1h
    update pi_job_steps set status = 'queued', run_after = now() + make_interval(secs => v_delay), locked_by = null, lease_expires_at = null,
           error = left(p->>'error', 1000), outcome = nullif(p->>'outcome', '') where id = s.id;
    return jsonb_build_object('ok', true, 'retry_in_seconds', v_delay);
  end if;
  update pi_job_steps set status = case when s.optional then 'skipped' else 'failed' end, error = left(coalesce(p->>'error', 'failed'), 1000),
         outcome = nullif(p->>'outcome', ''), finished_at = now(), lease_expires_at = null where id = s.id;
  perform pi_job_settle(s.job_id);
  return jsonb_build_object('ok', true, 'gave_up', true);
end $$;

-- put a step back WITHOUT using up an attempt: rate-limit waits and web-search pause/resume
create or replace function pi_defer_step(p jsonb) returns jsonb language plpgsql as $$
declare s pi_job_steps; v_defers int;
begin
  select * into s from pi_job_steps where id = (p->>'step_id')::uuid for update;
  if not found or not pi_step_is_current(s.id, (p->>'attempt')::int, p->>'worker') then return jsonb_build_object('ok', false, 'reason', 'stale'); end if;
  v_defers := coalesce((s.input->>'defers')::int, 0) + 1;
  if v_defers > 25 then
    return pi_fail_step(p || jsonb_build_object('error', 'deferred too many times: ' || coalesce(p->>'reason', ''), 'retryable', false));
  end if;
  update pi_job_steps set status = 'queued', attempts = attempts - 1, locked_by = null, lease_expires_at = null,
         run_after = now() + make_interval(secs => coalesce((p->>'delay_seconds')::int, 20)),
         input = s.input || jsonb_build_object('defers', v_defers) || case when p ? 'state' then jsonb_build_object('resume', p->'state') else '{}'::jsonb end
   where id = s.id;
  perform pi_log(s.job_id, s.id, 'info', 'step deferred: ' || coalesce(p->>'reason', ''), jsonb_build_object('defers', v_defers));
  return jsonb_build_object('ok', true);
end $$;

create or replace function pi_log_event(p jsonb) returns void language sql as
$$ select pi_log(nullif(p->>'job_id', '')::uuid, nullif(p->>'step_id', '')::uuid, coalesce(p->>'level', 'info'), p->>'message', coalesce(p->'detail', '{}'::jsonb)) $$;

-- ---------------------------------------------------------------------------------------- user-facing job functions (RLS applies)
create or replace function pi_start_research(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid; v_job uuid; v_depth text := coalesce(p->>'depth', 'quick'); v_cat uuid; v_active int;
begin
  select count(*) into v_active from pi_jobs where owner_id = auth.uid() and status in ('queued', 'running');
  if v_active >= 5 then raise exception 'you already have % active research jobs; wait for one to finish or cancel one', v_active using errcode = '54000'; end if;
  if p->>'category_slug' is not null then select id into v_cat from pi_categories where slug = p->>'category_slug'; end if;
  insert into pi_projects (title, research_type, category_id, input, depth, parent_project_id)
    values (coalesce(nullif(p->>'title', ''), 'Research'), p->>'research_type', v_cat, coalesce(p->'input', '{}'::jsonb), v_depth, nullif(p->>'parent_project_id', '')::uuid)
    returning id into v_proj;
  insert into pi_jobs (project_id, timeout_at)
    values (v_proj, now() + case v_depth when 'quick' then interval '15 minutes' when 'full' then interval '60 minutes' else interval '3 hours' end)
    returning id into v_job;
  insert into pi_job_steps (job_id, seq, kind) values (v_job, 0, 'plan');
  return jsonb_build_object('project_id', v_proj, 'job_id', v_job);
end $$;

create or replace function pi_cancel_job(p_job uuid) returns jsonb language plpgsql as $$
declare j pi_jobs; v_running int;
begin
  update pi_jobs set cancel_requested = true where id = p_job and status in ('queued', 'running') returning * into j;
  if not found then raise exception 'job not found, already finished, or not yours' using errcode = '42501'; end if;
  update pi_job_steps set status = 'skipped', error = 'cancelled' where job_id = p_job and status = 'queued';
  select count(*) into v_running from pi_job_steps where job_id = p_job and status = 'running' and lease_expires_at > now();
  if v_running = 0 then
    update pi_jobs set status = 'cancelled', finished_at = now() where id = p_job;
    update pi_projects set status = 'cancelled', completed_at = now() where id = j.project_id;
    return jsonb_build_object('cancelled', true);
  end if;
  return jsonb_build_object('cancelled', false, 'note', 'the running step will finish, then the job stops');
end $$;

create or replace view pi_job_progress with (security_invoker = true) as
  select j.id as job_id, j.project_id, j.status, j.cancel_requested, j.timeout_at, j.error,
         count(s.*) as total_steps,
         count(s.*) filter (where s.status = 'completed') as completed_steps,
         count(s.*) filter (where s.status = 'failed') as failed_steps,
         count(s.*) filter (where s.status = 'skipped') as skipped_steps,
         count(s.*) filter (where s.status = 'queued') as queued_steps,
         count(s.*) filter (where s.status = 'running') as running_steps,
         case when count(s.*) = 0 then 0 else round(100.0 * count(s.*) filter (where s.status in ('completed', 'skipped', 'failed')) / count(s.*)) end as percent,
         (select s2.kind from pi_job_steps s2 where s2.job_id = j.id and s2.status in ('queued', 'running') order by s2.seq limit 1) as current_step
    from pi_jobs j left join pi_job_steps s on s.job_id = j.id group by j.id;

-- ---------------------------------------------------------------------------------------- knowledge base: canonical ingest (reuse, never duplicate)
create or replace function pi_item(p_project uuid, p_type text, p_id uuid, p_role text) returns void language sql as
$$ insert into pi_project_items (project_id, target_type, target_id, role) select p_project, p_type, p_id, p_role where p_project is not null on conflict do nothing $$;

create or replace function pi_ingest_manufacturer(p_name text, p_kind text) returns uuid language plpgsql as $$
declare v uuid; k text := coalesce(nullif(p_kind, ''), 'unknown');
begin
  if nullif(btrim(p_name), '') is null then return null; end if;
  select id into v from pi_manufacturers where name_norm = pi_norm_txt(p_name) and kind = k;
  if v is null then
    insert into pi_manufacturers (name, kind) values (btrim(p_name), k) on conflict (name_norm, kind) do nothing;
    select id into v from pi_manufacturers where name_norm = pi_norm_txt(p_name) and kind = k;
  end if;
  return v;
end $$;

create or replace function pi_ingest_source(p jsonb) returns jsonb language plpgsql as $$
declare r pi_sources; v_norm text := pi_norm_url(p->>'url'); existed boolean; v_prev timestamptz;
begin
  if v_norm is null then raise exception 'source url is required'; end if;
  select * into r from pi_sources where url_norm = v_norm for update;
  existed := found;
  if existed then
    v_prev := r.last_retrieved_at;
    update pi_sources set last_retrieved_at = now(), retrieval_count = retrieval_count + 1, title = coalesce(nullif(p->>'title', ''), title),
           http_status = coalesce((p->>'http_status')::int, http_status),
           fetch_error = case when p ? 'fetch_error' then nullif(p->>'fetch_error', '') else fetch_error end,
           content_hash = coalesce(p->>'content_hash', content_hash)
     where id = r.id returning * into r;
  else
    insert into pi_sources (url, title, domain, source_type, http_status, fetch_error, content_hash, freshness_days)
      values (p->>'url', nullif(p->>'title', ''), lower(substring(coalesce(p->>'url', '') from '^(?:https?://)?(?:www\.)?([^/?#]+)')),
              coalesce(nullif(p->>'source_type', ''), 'other'), (p->>'http_status')::int, nullif(p->>'fetch_error', ''), p->>'content_hash',
              coalesce((p->>'freshness_days')::int, 90))
      returning * into r;
  end if;
  return jsonb_build_object('id', r.id, 'existing', existed, 'domain', r.domain, 'first_retrieved_at', r.first_retrieved_at,
                            'previous_retrieved_at', v_prev, 'freshness_days', r.freshness_days);
end $$;

create or replace function pi_ingest_evidence(p jsonb) returns jsonb language plpgsql as $$
declare v_src uuid := nullif(p->>'source_id', '')::uuid; v_proj uuid := nullif(p->>'project_id', '')::uuid; e pi_evidence; v_prev timestamptz; v_fresh int;
begin
  if v_src is not null then select * into e from pi_evidence where source_id = v_src and pi_norm_txt(claim) = pi_norm_txt(p->>'claim') for update;
  elsif p->>'evidence_type' = 'manual_note' then      -- notes without a web source (e.g. imported legacy records): same note = same evidence, so re-imports do not multiply rows
    select * into e from pi_evidence where source_id is null and evidence_type = 'manual_note' and pi_norm_txt(claim) = pi_norm_txt(p->>'claim') for update;
  end if;
  if e.id is not null then
    v_prev := e.retrieved_at;
    update pi_evidence set retrieved_at = now(), confidence = least(100, greatest(confidence, (p->>'confidence')::smallint)),
           extracted = case when p->'extracted' is null or p->'extracted' = '{}'::jsonb then extracted else p->'extracted' end where id = e.id returning * into e;
    perform pi_item(v_proj, 'evidence', e.id, 'refreshed');
    return jsonb_build_object('id', e.id, 'reused', true, 'previous_retrieved_at', v_prev);
  end if;
  insert into pi_evidence (source_id, project_id, evidence_type, claim, extracted, quote, confidence)
    values (v_src, v_proj, (p->>'evidence_type')::pi_evidence_type, p->>'claim', coalesce(p->'extracted', '{}'::jsonb), left(p->>'quote', 400), (p->>'confidence')::smallint)
    returning * into e;
  perform pi_item(v_proj, 'evidence', e.id, 'created');
  return jsonb_build_object('id', e.id, 'reused', false);
end $$;

create or replace function pi_ingest_part(p jsonb) returns jsonb language plpgsql as $$
declare v_kind text := p->>'kind'; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', p->>'manufacturer_kind'); v_proj uuid := nullif(p->>'project_id', '')::uuid;
        r pi_part_numbers; existed boolean; v_new uuid; v_conflict boolean := false;
begin
  select * into r from pi_part_numbers where kind = v_kind and number_norm = pi_norm_pn(p->>'number')
     and coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(v_mfr, '00000000-0000-0000-0000-000000000000'::uuid);
  existed := found;
  if not existed then
    insert into pi_part_numbers (number, kind, manufacturer_id, product_id, description, lifecycle)
      values (btrim(p->>'number'), v_kind, v_mfr, nullif(p->>'product_id', '')::uuid, nullif(p->>'description', ''), coalesce(nullif(p->>'lifecycle', ''), 'unknown'))
      returning * into r;
  elsif nullif(p->>'description', '') is not null and r.description is null then
    update pi_part_numbers set description = p->>'description' where id = r.id returning * into r;
  end if;
  if nullif(p->>'superseded_by_number', '') is not null then       -- supersession: this number was replaced by another
    v_new := (pi_ingest_part(jsonb_build_object('number', p->>'superseded_by_number', 'kind', v_kind, 'manufacturer', p->>'manufacturer',
                'manufacturer_kind', p->>'manufacturer_kind', 'project_id', p->>'project_id', 'lifecycle', 'current')))->>'id';
    if r.superseded_by is not null and r.superseded_by <> v_new then
      v_conflict := true;                                         -- never overwrite a different recorded supersession; flag it
      perform pi_item(v_proj, 'part_number', r.id, 'conflict');
    elsif r.superseded_by is null and v_new <> r.id then
      update pi_part_numbers set superseded_by = v_new, lifecycle = 'superseded', supersession_evidence_id = nullif(p->>'supersession_evidence_id', '')::uuid
       where id = r.id returning * into r;
    end if;
  end if;
  perform pi_item(v_proj, 'part_number', r.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', r.id, 'existing', existed, 'supersession_conflict', v_conflict);
end $$;

create or replace function pi_ingest_vehicle(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; r pi_vehicles; existed boolean;
begin
  select * into r from pi_vehicles where pi_norm_txt(make) = pi_norm_txt(p->>'make') and pi_norm_txt(model) = pi_norm_txt(p->>'model')
     and pi_norm_txt(chassis_code) = pi_norm_txt(p->>'chassis_code') and coalesce(year_from, 0) = coalesce((p->>'year_from')::int, 0)
     and coalesce(year_to, 0) = coalesce((p->>'year_to')::int, 0) and pi_norm_txt(engine) = pi_norm_txt(p->>'engine')
     and pi_norm_txt(region) = pi_norm_txt(p->>'region') and pi_norm_txt(suspension_system) = pi_norm_txt(p->>'suspension_system');
  existed := found;
  if not existed then
    insert into pi_vehicles (make, model, generation, chassis_code, year_from, year_to, engine, region, suspension_system)
      values (btrim(p->>'make'), btrim(p->>'model'), nullif(p->>'generation', ''), nullif(p->>'chassis_code', ''), (p->>'year_from')::int, (p->>'year_to')::int,
              nullif(p->>'engine', ''), nullif(p->>'region', ''), nullif(p->>'suspension_system', ''))
      returning * into r;
  end if;
  perform pi_item(v_proj, 'vehicle', r.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', r.id, 'existing', existed);
end $$;

create or replace function pi_ingest_product(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; v_cat uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', p->>'manufacturer_kind'); r pi_products; existed boolean;
begin
  select id into v_cat from pi_categories where slug = p->>'category_slug';
  if v_cat is null then raise exception 'unknown category %', p->>'category_slug'; end if;
  if nullif(p->>'tgk_sku', '') is not null then select * into r from pi_products where upper(tgk_sku) = upper(p->>'tgk_sku');
  else select * into r from pi_products where category_id = v_cat and pi_norm_txt(name) = pi_norm_txt(p->>'name')
         and coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(v_mfr, '00000000-0000-0000-0000-000000000000'::uuid); end if;
  existed := found;
  if not existed then
    insert into pi_products (category_id, name, manufacturer_id, kind, subtype, tgk_sku, legacy_ref)
      values (v_cat, p->>'name', v_mfr, coalesce(p->>'kind', 'other'), nullif(p->>'subtype', ''), nullif(p->>'tgk_sku', ''), nullif(p->>'legacy_ref', '')) returning * into r;
  end if;
  perform pi_item(v_proj, 'product', r.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', r.id, 'existing', existed);
end $$;

create or replace function pi_ingest_spec(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; v_part uuid := (p->>'part_number_id')::uuid; v_id uuid; c record;
begin
  insert into pi_component_specs (part_number_id, spec_key, value_text, value_num, unit, evidence_id)
    values (v_part, p->>'spec_key', nullif(p->>'value_text', ''), (p->>'value_num')::numeric, nullif(p->>'unit', ''), (p->>'evidence_id')::uuid)
    on conflict (part_number_id, spec_key, evidence_id) do nothing returning id into v_id;
  select * into c from pi_spec_conflicts where part_number_id = v_part and spec_key = p->>'spec_key';
  if found then perform pi_item(v_proj, 'part_number', v_part, 'conflict'); end if;
  return jsonb_build_object('id', v_id, 'inserted', v_id is not null, 'conflict', c.part_number_id is not null, 'values_seen', c.values_seen);
end $$;

create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_proj uuid := nullif(p->>'project_id', '')::uuid;
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position) values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, coalesce(nullif(p->>'position', ''), 'unspecified'))
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid
                          and position = coalesce(nullif(p->>'position', ''), 'unspecified'); end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function pi_ingest_crossref(p jsonb) returns jsonb language plpgsql as $$
declare v_a uuid := (p->>'left_part_id')::uuid; v_b uuid := (p->>'right_part_id')::uuid; v_l uuid; v_r uuid; c pi_crossrefs; v_rel pi_relation := (p->>'relation')::pi_relation;
        e jsonb; v_conflict boolean := false; v_proj uuid := nullif(p->>'project_id', '')::uuid;
begin
  if v_a = v_b then raise exception 'cannot cross-reference a part with itself'; end if;
  v_l := least(v_a, v_b); v_r := greatest(v_a, v_b);
  select * into c from pi_crossrefs where left_part_id = v_l and right_part_id = v_r for update;
  if not found then
    insert into pi_crossrefs (left_part_id, right_part_id, relation, confidence, notes) values (v_l, v_r, v_rel, (p->>'confidence')::smallint, p->>'notes') returning * into c;
  elsif c.status not in ('unverified') and c.relation <> v_rel then
    v_conflict := true;                                            -- an administrator already ruled on this pair: do not overwrite, flag it
    perform pi_item(v_proj, 'crossref', c.id, 'conflict');
  else
    update pi_crossrefs set relation = v_rel, confidence = (p->>'confidence')::smallint, notes = coalesce(p->>'notes', notes) where id = c.id returning * into c;
  end if;
  if not v_conflict then
    for e in select * from jsonb_array_elements(coalesce(p->'evidence', '[]'::jsonb)) loop
      insert into pi_crossref_evidence (crossref_id, evidence_id, stance) values (c.id, (e->>'evidence_id')::uuid, coalesce(e->>'stance', 'supports')) on conflict do nothing;
    end loop;
  end if;
  perform pi_item(v_proj, 'crossref', c.id, 'created');
  return jsonb_build_object('id', c.id, 'relation', c.relation, 'status', c.status, 'conflict', v_conflict);
end $$;

create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean;
        v_price numeric := (p->>'price')::numeric; v_changed boolean := false; v uuid;
begin
  if nullif(p->>'url', '') is not null then select * into c from pi_competitor_products where url_norm = pi_norm_url(p->>'url'); end if;
  if c.id is null and pi_norm_pn(p->>'part_number') is not null then
    select * into c from pi_competitor_products where part_number_norm = pi_norm_pn(p->>'part_number')
       and coalesce(manufacturer_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(v_mfr, '00000000-0000-0000-0000-000000000000'::uuid);
  end if;
  existed := c.id is not null;
  if not existed then
    insert into pi_competitor_products (manufacturer_id, name, part_number, url, price, currency, price_observed_at, claimed_fitment, dimensions, materials, construction,
                                        adjustability, included_hardware, availability, warranty, source_id, our_product_id)
      values (v_mfr, p->>'name', nullif(p->>'part_number', ''), nullif(p->>'url', ''), v_price, coalesce(p->>'currency', 'USD'), case when v_price is not null then now() end,
              nullif(p->>'claimed_fitment', ''), coalesce(p->'dimensions', '{}'::jsonb), nullif(p->>'materials', ''), nullif(p->>'construction', ''), nullif(p->>'adjustability', ''),
              nullif(p->>'included_hardware', ''), nullif(p->>'availability', ''), nullif(p->>'warranty', ''), nullif(p->>'source_id', '')::uuid, nullif(p->>'our_product_id', '')::uuid)
      returning * into c;
    v_changed := v_price is not null;
  else
    v_changed := v_price is not null and c.price is distinct from v_price;
    update pi_competitor_products set
      price = coalesce(v_price, price), price_observed_at = case when v_price is not null then now() else price_observed_at end,
      claimed_fitment = coalesce(nullif(p->>'claimed_fitment', ''), claimed_fitment), materials = coalesce(nullif(p->>'materials', ''), materials),
      construction = coalesce(nullif(p->>'construction', ''), construction), adjustability = coalesce(nullif(p->>'adjustability', ''), adjustability),
      included_hardware = coalesce(nullif(p->>'included_hardware', ''), included_hardware), availability = coalesce(nullif(p->>'availability', ''), availability),
      warranty = coalesce(nullif(p->>'warranty', ''), warranty), dimensions = dimensions || coalesce(p->'dimensions', '{}'::jsonb),
      source_id = coalesce(nullif(p->>'source_id', '')::uuid, source_id)
     where id = c.id returning * into c;
  end if;
  if v_price is not null then
    insert into pi_competitor_price_history (competitor_product_id, price, currency, source_id) values (c.id, v_price, c.currency, nullif(p->>'source_id', '')::uuid);
  end if;
  for v in select (x)::uuid from jsonb_array_elements_text(coalesce(p->'vehicle_ids', '[]'::jsonb)) x loop
    insert into pi_competitor_applications (competitor_product_id, vehicle_id) values (c.id, v) on conflict do nothing;
  end loop;
  perform pi_item(v_proj, 'competitor_product', c.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', c.id, 'existing', existed, 'price_changed', v_changed);
end $$;

create or replace function pi_ingest_competitor_link(p jsonb) returns jsonb language plpgsql as $$
declare v_a uuid := (p->>'a_id')::uuid; v_b uuid := (p->>'b_id')::uuid;
begin
  insert into pi_competitor_links (a_id, b_id, relation, basis, evidence_id)
    values (least(v_a, v_b), greatest(v_a, v_b), coalesce(p->>'relation', 'appears_similar'), p->>'basis', nullif(p->>'evidence_id', '')::uuid)
    on conflict (a_id, b_id) do nothing;
  return jsonb_build_object('ok', true);
end $$;

create or replace function pi_record_coverage(p jsonb) returns void language sql as
$$ insert into pi_research_coverage (vehicle_id, topic, outcome, project_id) values ((p->>'vehicle_id')::uuid, p->>'topic', p->>'outcome', nullif(p->>'project_id', '')::uuid)
   on conflict (vehicle_id, topic) do update set outcome = excluded.outcome, project_id = excluded.project_id, researched_at = now() $$;

create or replace function pi_trusted_domain(p jsonb) returns text language sql stable as
$$ select source_type from pi_trusted_domains where domain = lower(p->>'domain') $$;

-- ---------------------------------------------------------------------------------------- reuse: what do we already know, from where, and how old is it
create or replace function pi_reuse_lookup(p jsonb) returns jsonb language plpgsql stable as $$
declare v_norms text[] := coalesce((select array_agg(pi_norm_pn(x)) from jsonb_array_elements_text(coalesce(p->'part_numbers', '[]'::jsonb)) x where pi_norm_pn(x) is not null), '{}');
        v_ids uuid[] := coalesce((select array_agg(x::uuid) from jsonb_array_elements_text(coalesce(p->'part_number_ids', '[]'::jsonb)) x), '{}');
        v_out jsonb;
begin
  select coalesce(jsonb_agg(jsonb_build_object(
      'part_number_id', pn.id, 'number', pn.number, 'kind', pn.kind, 'lifecycle', pn.lifecycle, 'superseded_by', pn.superseded_by, 'supersession_evidence_id', pn.supersession_evidence_id,
      'specs', (select coalesce(jsonb_agg(jsonb_build_object('spec_key', cs.spec_key, 'value_num', cs.value_num, 'value_text', cs.value_text, 'unit', cs.unit,
                   'evidence_id', e.id, 'confidence', e.confidence, 'evidence_type', e.evidence_type, 'source_url', s.url, 'source_title', s.title,
                   'retrieved_at', e.retrieved_at, 'age_days', extract(day from now() - e.retrieved_at),
                   'is_stale', e.retrieved_at < now() - make_interval(days => coalesce(s.freshness_days, 90)))), '[]'::jsonb)
                  from pi_component_specs cs join pi_evidence e on e.id = cs.evidence_id left join pi_sources s on s.id = e.source_id where cs.part_number_id = pn.id),
      'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', v.id, 'make', v.make, 'model', v.model, 'chassis_code', v.chassis_code, 'status', vp.status)), '[]'::jsonb)
                    from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where vp.part_number_id = pn.id),
      'conflicts', (select coalesce(jsonb_agg(c.spec_key), '[]'::jsonb) from pi_spec_conflicts c where c.part_number_id = pn.id)
    )), '[]'::jsonb) into v_out
    from pi_part_numbers pn where pn.number_norm = any (v_norms) or pn.id = any (v_ids);
  return v_out;
end $$;

-- ---------------------------------------------------------------------------------------- refresh outdated findings
create or replace function pi_request_refresh(p jsonb default '{}'::jsonb) returns jsonb language plpgsql as $$
declare v_ids uuid[]; r jsonb; v_n int := least(coalesce((p->>'max_sources')::int, 10), 25);
begin
  select array_agg(distinct f.source_id) into v_ids from (select source_id from pi_stale_evidence(500) where source_id is not null limit v_n) f;
  if v_ids is null then return jsonb_build_object('nothing_stale', true); end if;
  r := pi_start_research(jsonb_build_object('title', 'Refresh outdated findings', 'research_type', 'refresh', 'depth', 'quick',
                         'input', jsonb_build_object('source_ids', to_jsonb(v_ids))));
  return r || jsonb_build_object('sources', cardinality(v_ids));
end $$;

-- part numbers whose stored specs came from the given sources: what a refresh job needs to look up again
create or replace function pi_refresh_targets(p jsonb) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(distinct jsonb_build_object('number', pn.number, 'kind', pn.kind)), '[]'::jsonb)
    from pi_component_specs cs join pi_evidence e on e.id = cs.evidence_id join pi_part_numbers pn on pn.id = cs.part_number_id
   where e.source_id in (select (x)::uuid from jsonb_array_elements_text(coalesce(p->'source_ids', '[]'::jsonb)) x)
$$;

-- ---------------------------------------------------------------------------------------- admin approval (atomic status + append-only record)
create or replace function pi_set_verification(p jsonb) returns jsonb language plpgsql as $$
declare v_type text := p->>'target_type'; v_id uuid := (p->>'target_id')::uuid; v_new pi_verification := (p->>'new_status')::pi_verification; v_old pi_verification; n int;
begin
  if v_type = 'application' then select status into v_old from pi_applications where id = v_id;
  elsif v_type = 'crossref' then select status into v_old from pi_crossrefs where id = v_id;
  elsif v_type = 'vehicle_part' then select status into v_old from pi_vehicle_parts where id = v_id;
  elsif v_type = 'opportunity' then select status into v_old from pi_opportunities where id = v_id;
  else raise exception 'unknown target type %', v_type; end if;
  if v_old is null then raise exception 'target not found or not visible'; end if;
  if v_type = 'application' then update pi_applications set status = v_new where id = v_id;
  elsif v_type = 'crossref' then update pi_crossrefs set status = v_new where id = v_id;
  elsif v_type = 'vehicle_part' then update pi_vehicle_parts set status = v_new where id = v_id;
  else update pi_opportunities set status = v_new where id = v_id; end if;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'not permitted' using errcode = '42501'; end if;
  insert into pi_verification_records (target_type, target_id, old_status, new_status, note) values (v_type, v_id, v_old, v_new, p->>'note');
  return jsonb_build_object('ok', true, 'old', v_old, 'new', v_new);
end $$;

-- ---------------------------------------------------------------------------------------- opportunity inputs (read-only gather; scoring is done in the engine)
create or replace function pi_opportunity_inputs(p jsonb) returns jsonb language plpgsql stable as $$
declare v_susp text := nullif(p->>'suspension_system', ''); v_out jsonb;
begin
  select jsonb_build_object(
    'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'make', v.make, 'model', v.model, 'chassis_code', v.chassis_code, 'year_from', v.year_from, 'year_to', v.year_to)), '[]'::jsonb)
                   from pi_vehicles v where v_susp is null or pi_norm_txt(v.suspension_system) = pi_norm_txt(v_susp)),
    'our_parts', (select coalesce(jsonb_agg(distinct jsonb_build_object('part_number_id', r.part_number_id, 'product_id', r.product_id, 'tgk_sku', pr.tgk_sku)), '[]'::jsonb)
                    from pi_product_oem_refs r join pi_products pr on pr.id = r.product_id where pr.kind = 'tgk'),
    'vehicle_parts', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', vp.vehicle_id, 'part_number_id', vp.part_number_id, 'status', vp.status)), '[]'::jsonb) from pi_vehicle_parts vp),
    'crossrefs', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'left', c.left_part_id, 'right', c.right_part_id, 'relation', c.relation, 'status', c.status, 'confidence', c.confidence,
                    'strong', exists (select 1 from pi_crossref_evidence ce join pi_evidence e on e.id = ce.evidence_id where ce.crossref_id = c.id and ce.stance = 'supports'
                                        and e.evidence_type in ('manufacturer', 'oem_doc', 'measurement', 'installation')))), '[]'::jsonb) from pi_crossrefs c),
    'competitors', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', ca.vehicle_id, 'competitor_id', cp.id, 'price', cp.price, 'price_observed_at', cp.price_observed_at)), '[]'::jsonb)
                      from pi_competitor_applications ca join pi_competitor_products cp on cp.id = ca.competitor_product_id),
    'coverage', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', rc.vehicle_id, 'topic', rc.topic, 'outcome', rc.outcome, 'researched_at', rc.researched_at)), '[]'::jsonb) from pi_research_coverage rc)
  ) into v_out;
  return v_out;
end $$;

create or replace function pi_ingest_opportunity(p jsonb) returns jsonb language plpgsql as $$
declare o pi_opportunities; v uuid; v_cat uuid;
begin
  select id into v_cat from pi_categories where slug = p->>'category_slug';
  insert into pi_opportunities (project_id, category_id, title, recommendation, score, score_breakdown, confidence, summary)
    values (nullif(p->>'project_id', '')::uuid, v_cat, p->>'title', p->>'recommendation', (p->>'score')::numeric, coalesce(p->'score_breakdown', '{}'::jsonb), (p->>'confidence')::smallint, p->>'summary')
    returning * into o;                                           -- status defaults to 'unverified'
  for v in select (x)::uuid from jsonb_array_elements_text(coalesce(p->'vehicle_ids', '[]'::jsonb)) x loop
    insert into pi_opportunity_vehicles (opportunity_id, vehicle_id) values (o.id, v) on conflict do nothing;
  end loop;
  perform pi_item(nullif(p->>'project_id', '')::uuid, 'opportunity', o.id, 'created');
  return jsonb_build_object('id', o.id);
end $$;

-- ---------------------------------------------------------------------------------------- privileges
-- engine functions: service_role only
do $$ declare f text; begin
  foreach f in array array[
    'pi_log(uuid,uuid,text,text,jsonb)', 'pi_rate_take(jsonb)', 'pi_job_settle(uuid)', 'pi_reap(jsonb)', 'pi_claim_step(jsonb)', 'pi_step_is_current(uuid,int,text)',
    'pi_complete_step(jsonb)', 'pi_fail_step(jsonb)', 'pi_defer_step(jsonb)', 'pi_log_event(jsonb)', 'pi_item(uuid,text,uuid,text)', 'pi_ingest_manufacturer(text,text)',
    'pi_ingest_source(jsonb)', 'pi_ingest_evidence(jsonb)', 'pi_ingest_part(jsonb)', 'pi_ingest_vehicle(jsonb)', 'pi_ingest_product(jsonb)', 'pi_ingest_spec(jsonb)',
    'pi_ingest_vehicle_part(jsonb)', 'pi_ingest_crossref(jsonb)', 'pi_ingest_competitor(jsonb)', 'pi_ingest_competitor_link(jsonb)', 'pi_record_coverage(jsonb)',
    'pi_trusted_domain(jsonb)', 'pi_reuse_lookup(jsonb)', 'pi_refresh_targets(jsonb)', 'pi_opportunity_inputs(jsonb)', 'pi_ingest_opportunity(jsonb)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant execute on function %s to service_role', f); end if;
  end loop;
end $$;
-- user functions: signed-in users only (RLS decides what they can touch)
do $$ declare f text; begin
  foreach f in array array['pi_start_research(jsonb)', 'pi_cancel_job(uuid)', 'pi_request_refresh(jsonb)', 'pi_set_verification(jsonb)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('grant execute on function %s to service_role', f); end if;
  end loop;
end $$;
revoke all on pi_job_progress from anon, public;
grant select on pi_job_progress to authenticated;

-- ===== 20261221000400_pi_tick_vault.sql =====
-- Parts Intelligence: let the scheduler authenticate with a secret that lives ONLY in Supabase Vault.
-- pg_cron reads Vault to send the header; the edge function asks the database whether the header matches. The value never has to be typed into
-- a chat, a dashboard field or a function secret. Creates one function only. Idempotent.
create or replace function pi_tick_valid(p jsonb) returns boolean language plpgsql stable security definer set search_path = public, vault as $$
declare s text;
begin
  select decrypted_secret into s from vault.decrypted_secrets where name = 'pi_tick_secret' order by created_at desc limit 1;
  return s is not null and length(s) >= 32 and coalesce(p->>'secret', '') = s;
end $$;
revoke all on function pi_tick_valid(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then grant execute on function pi_tick_valid(jsonb) to service_role; end if;
end $$;

-- ===== 20261221000500_pi_service_role_helper_grants.sql =====
-- Found by the first live run on a real Supabase project: the engine (service_role) calls these helpers from inside triggers and lookups,
-- but they were granted to `authenticated` only. Plain Postgres hides this (functions are executable by PUBLIC by default); Supabase does not.
-- pi_is_admin() still returns false for the engine (it has no auth.uid()), so the "only an admin may verify" rule is unchanged.
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_is_admin() to service_role;
    grant execute on function pi_stale_evidence(int) to service_role;
  end if;
end $$;

-- ===== 20261221000600_pi_component_trusted_inputs.sql =====
-- Phase 6 fixes from the live validation runs. Additive and idempotent; touches only pi_* objects.
--  1. each OEM part found for a vehicle is classified (link rod / sensor with link / sensor only / unknown) and points at the evidence behind it
--  2. trusted domains: manufacturer / OEM-catalog domains AND retailer domains are kept apart (a retailer is never "manufacturer")
--  3. pi_opportunity_inputs exposes what the opportunity gate needs: component, evidence confidence, competitor name/url/price verification

alter table pi_vehicle_parts add column if not exists component text;
alter table pi_vehicle_parts add column if not exists evidence_id uuid references pi_evidence(id) on delete restrict;
do $$ begin
  alter table pi_vehicle_parts add constraint pi_vehicle_parts_component_check
    check (component is null or component in ('link_rod', 'sensor_with_link', 'sensor_only', 'unknown'));
exception when duplicate_object then null; end $$;

-- trusted domains may now also be retailers
alter table pi_trusted_domains drop constraint if exists pi_trusted_domains_source_type_check;
alter table pi_trusted_domains add constraint pi_trusted_domains_source_type_check
  check (source_type in ('oem_catalog', 'oem_doc', 'manufacturer', 'spec_database', 'retailer'));

insert into pi_trusted_domains (domain, source_type, note) values
  ('audi.com',          'manufacturer', 'Audi AG - manufacturer site'),
  ('parts.audiusa.com', 'oem_catalog',  'Audi of America OEM parts catalog (a part-number listing, not a measurement)'),
  ('volkswagen.com',    'manufacturer', 'Volkswagen AG - manufacturer site'),
  ('ecstuning.com',     'retailer',     'ECS Tuning - RETAILER. Evidence from here is retailer evidence, never manufacturer verification.'),
  ('fcpeuro.com',       'retailer',     'FCP Euro - RETAILER. Evidence from here is retailer evidence, never manufacturer verification.')
on conflict (domain) do nothing;

-- ingest: a vehicle part now carries its component class and the evidence it rests on.
-- A later finding keeps the stronger evidence; two different classifications for one row fall back to 'unknown'.
create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_pos text := coalesce(nullif(p->>'position', ''), 'unspecified');
        v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_comp text := nullif(p->>'component', '');
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, evidence_id, component)
    values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, v_pos, v_ev, v_comp)
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then
    select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid and position = v_pos;
    update pi_vehicle_parts vp set
      evidence_id = case when v_ev is not null and (vp.evidence_id is null or (select confidence from pi_evidence where id = v_ev) > (select confidence from pi_evidence where id = vp.evidence_id)) then v_ev else vp.evidence_id end,
      component = case when v_comp is null then vp.component when vp.component is null then v_comp when vp.component = v_comp then vp.component else 'unknown' end
     where vp.id = v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function pi_opportunity_inputs(p jsonb) returns jsonb language plpgsql stable as $$
declare v_susp text := nullif(p->>'suspension_system', ''); v_out jsonb;
begin
  select jsonb_build_object(
    'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'make', v.make, 'model', v.model, 'chassis_code', v.chassis_code, 'year_from', v.year_from, 'year_to', v.year_to)), '[]'::jsonb)
                   from pi_vehicles v where v_susp is null or pi_norm_txt(v.suspension_system) = pi_norm_txt(v_susp)),
    'our_parts', (select coalesce(jsonb_agg(distinct jsonb_build_object('part_number_id', r.part_number_id, 'product_id', r.product_id, 'tgk_sku', pr.tgk_sku)), '[]'::jsonb)
                    from pi_product_oem_refs r join pi_products pr on pr.id = r.product_id where pr.kind = 'tgk'),
    'vehicle_parts', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', vp.vehicle_id, 'part_number_id', vp.part_number_id, 'status', vp.status, 'component', vp.component,
                        'evidence_confidence', e.confidence, 'evidence_type', e.evidence_type)), '[]'::jsonb)
                        from pi_vehicle_parts vp left join pi_evidence e on e.id = vp.evidence_id),
    'crossrefs', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'left', c.left_part_id, 'right', c.right_part_id, 'relation', c.relation, 'status', c.status, 'confidence', c.confidence,
                    'strong', exists (select 1 from pi_crossref_evidence ce join pi_evidence e on e.id = ce.evidence_id where ce.crossref_id = c.id and ce.stance = 'supports'
                                        and e.evidence_type in ('manufacturer', 'oem_doc', 'measurement', 'installation')))), '[]'::jsonb) from pi_crossrefs c),
    'competitors', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', ca.vehicle_id, 'competitor_id', cp.id, 'price', cp.price, 'price_observed_at', cp.price_observed_at,
                        'name', cp.name, 'url', cp.url, 'manufacturer', m.name,
                        'price_verified', cp.price is not null and exists (select 1 from pi_evidence e where e.source_id = cp.source_id and e.evidence_type not in ('ai_summary', 'platform_inference', 'manual_note')))), '[]'::jsonb)
                      from pi_competitor_applications ca join pi_competitor_products cp on cp.id = ca.competitor_product_id left join pi_manufacturers m on m.id = cp.manufacturer_id),
    'coverage', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', rc.vehicle_id, 'topic', rc.topic, 'outcome', rc.outcome, 'researched_at', rc.researched_at)), '[]'::jsonb) from pi_research_coverage rc)
  ) into v_out;
  return v_out;
end $$;

-- same privileges as the other engine functions (the replacement keeps existing grants; this is idempotent)
revoke all on function pi_ingest_vehicle_part(jsonb) from public, anon, authenticated;
revoke all on function pi_opportunity_inputs(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_ingest_vehicle_part(jsonb) to service_role;
    grant execute on function pi_opportunity_inputs(jsonb) to service_role;
  end if;
end $$;

-- A retailer listing (or any non-manufacturer source) can never back a manufacturer / OEM-document verification.
-- Previously any "non-inferred" evidence satisfied verified_manufacturer; now the evidence TYPE must match the claim.
create or replace function pi_check_application_evidence() returns trigger language plpgsql as $$
begin
  if new.status in ('verified_manufacturer', 'verified_oem_doc', 'verified_measurement', 'verified_installation', 'strong_evidence') then
    if not exists (select 1 from pi_application_evidence ae join pi_evidence e on e.id = ae.evidence_id
                   where ae.application_id = new.id and ae.stance = 'supports' and e.evidence_type not in ('platform_inference', 'ai_summary')
                     and case new.status
                           when 'verified_manufacturer' then e.evidence_type in ('manufacturer', 'oem_doc')
                           when 'verified_oem_doc'      then e.evidence_type in ('oem_doc', 'manufacturer')
                           when 'verified_measurement'  then e.evidence_type = 'measurement'
                           when 'verified_installation' then e.evidence_type = 'installation'
                           else true end) then
      raise exception 'application % is marked % but has no supporting evidence of a matching type (a retailer listing is not manufacturer verification)', new.id, new.status using errcode = '23514';
    end if;
  end if;
  return null;
end $$;

-- ===== 20261221000700_pi_applicability_scoped_opportunity.sql =====
-- Phase 8 backend corrections. Additive and idempotent; touches only pi_* objects; no data is deleted or rewritten.
--  1. pi_vehicle_parts.applicability: does the source page say the part fits THIS vehicle (confirmed / family_only / ambiguous). Existing rows become 'ambiguous' (never verified for fitment).
--  2. pi_competitor_products gets the component class, fitment level, the evidence row and the evidence basis behind the listing (all nullable: older rows stay as they are, and read as unclassified).
--  3. ingest functions carry the new fields; a later finding can only strengthen applicability, and two different component classes fall back to 'unknown'.
--  4. pi_opportunity_inputs can be scoped to one target vehicle (vehicle_id): that vehicle's parts, cross-references, competitor applications and coverage only. Competitors count only when classed link_rod.

alter table pi_vehicle_parts add column if not exists applicability text not null default 'ambiguous';
do $$ begin
  alter table pi_vehicle_parts add constraint pi_vehicle_parts_applicability_check check (applicability in ('confirmed', 'family_only', 'ambiguous'));
exception when duplicate_object then null; end $$;

alter table pi_competitor_products add column if not exists component text;
alter table pi_competitor_products add column if not exists applicability text;
alter table pi_competitor_products add column if not exists evidence_id uuid references pi_evidence(id) on delete set null;
alter table pi_competitor_products add column if not exists basis text;
do $$ begin
  alter table pi_competitor_products add constraint pi_competitor_component_check check (component is null or component in ('link_rod', 'sensor_with_link', 'sensor_only', 'unknown'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table pi_competitor_products add constraint pi_competitor_applicability_check check (applicability is null or applicability in ('confirmed', 'family_only', 'ambiguous'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table pi_competitor_products add constraint pi_competitor_basis_check check (basis is null or basis in ('full_page', 'page_mismatch', 'search_snippet', 'url_only', 'inaccessible'));
exception when duplicate_object then null; end $$;

create or replace function pi_appl_rank(t text) returns int language sql immutable as
$$ select case t when 'confirmed' then 3 when 'family_only' then 2 when 'ambiguous' then 1 else 0 end $$;

create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_pos text := coalesce(nullif(p->>'position', ''), 'unspecified');
        v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_comp text := nullif(p->>'component', '');
        v_app text := coalesce(nullif(p->>'applicability', ''), 'ambiguous');
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, evidence_id, component, applicability)
    values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, v_pos, v_ev, v_comp, v_app)
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then
    select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid and position = v_pos;
    update pi_vehicle_parts vp set
      evidence_id = case when v_ev is not null and (vp.evidence_id is null or (select confidence from pi_evidence where id = v_ev) > (select confidence from pi_evidence where id = vp.evidence_id)) then v_ev else vp.evidence_id end,
      component = case when v_comp is null then vp.component when vp.component is null then v_comp when vp.component = v_comp then vp.component else 'unknown' end,
      applicability = case when pi_appl_rank(v_app) > pi_appl_rank(vp.applicability) then v_app else vp.applicability end
     where vp.id = v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean;
        v_price numeric := (p->>'price')::numeric; v_changed boolean := false; v uuid;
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
      values (v_mfr, p->>'name', nullif(p->>'part_number', ''), nullif(p->>'url', ''), v_price, coalesce(p->>'currency', 'USD'), case when v_price is not null then now() end,
              nullif(p->>'claimed_fitment', ''), coalesce(p->'dimensions', '{}'::jsonb), nullif(p->>'materials', ''), nullif(p->>'construction', ''), nullif(p->>'adjustability', ''),
              nullif(p->>'included_hardware', ''), nullif(p->>'availability', ''), nullif(p->>'warranty', ''), nullif(p->>'source_id', '')::uuid, nullif(p->>'our_product_id', '')::uuid,
              v_comp, v_app, v_ev, v_basis)
      returning * into c;
    v_changed := v_price is not null;
  else
    v_changed := v_price is not null and c.price is distinct from v_price;
    update pi_competitor_products set
      price = coalesce(v_price, price), price_observed_at = case when v_price is not null then now() else price_observed_at end,
      claimed_fitment = coalesce(nullif(p->>'claimed_fitment', ''), claimed_fitment), materials = coalesce(nullif(p->>'materials', ''), materials),
      construction = coalesce(nullif(p->>'construction', ''), construction), adjustability = coalesce(nullif(p->>'adjustability', ''), adjustability),
      included_hardware = coalesce(nullif(p->>'included_hardware', ''), included_hardware), availability = coalesce(nullif(p->>'availability', ''), availability),
      warranty = coalesce(nullif(p->>'warranty', ''), warranty), dimensions = dimensions || coalesce(p->'dimensions', '{}'::jsonb),
      source_id = coalesce(nullif(p->>'source_id', '')::uuid, source_id),
      component = case when v_comp is null then component when component is null then v_comp when component = v_comp then component else 'unknown' end,
      applicability = case when v_app is null then applicability when applicability is null or pi_appl_rank(v_app) > pi_appl_rank(applicability) then v_app else applicability end,
      evidence_id = coalesce(v_ev, evidence_id), basis = coalesce(v_basis, basis)
     where id = c.id returning * into c;
  end if;
  if v_price is not null then
    insert into pi_competitor_price_history (competitor_product_id, price, currency, source_id) values (c.id, v_price, c.currency, nullif(p->>'source_id', '')::uuid);
  end if;
  for v in select (x)::uuid from jsonb_array_elements_text(coalesce(p->'vehicle_ids', '[]'::jsonb)) x loop
    insert into pi_competitor_applications (competitor_product_id, vehicle_id) values (c.id, v) on conflict do nothing;
  end loop;
  perform pi_item(v_proj, 'competitor_product', c.id, case when existed then 'reused' else 'created' end);
  return jsonb_build_object('id', c.id, 'existing', existed, 'price_changed', v_changed);
end $$;

create or replace function pi_opportunity_inputs(p jsonb) returns jsonb language plpgsql stable as $$
declare v_susp text := nullif(p->>'suspension_system', ''); v_veh uuid := nullif(p->>'vehicle_id', '')::uuid; v_out jsonb;
begin
  select jsonb_build_object(
    'vehicles', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'make', v.make, 'model', v.model, 'chassis_code', v.chassis_code, 'year_from', v.year_from, 'year_to', v.year_to)), '[]'::jsonb)
                   from pi_vehicles v where (v_veh is null or v.id = v_veh) and (v_susp is null or pi_norm_txt(v.suspension_system) = pi_norm_txt(v_susp))),
    'our_parts', (select coalesce(jsonb_agg(distinct jsonb_build_object('part_number_id', r.part_number_id, 'product_id', r.product_id, 'tgk_sku', pr.tgk_sku)), '[]'::jsonb)
                    from pi_product_oem_refs r join pi_products pr on pr.id = r.product_id where pr.kind = 'tgk'),
    'vehicle_parts', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', vp.vehicle_id, 'part_number_id', vp.part_number_id, 'status', vp.status, 'component', vp.component, 'applicability', vp.applicability,
                        'evidence_confidence', e.confidence, 'evidence_type', e.evidence_type)), '[]'::jsonb)
                        from pi_vehicle_parts vp left join pi_evidence e on e.id = vp.evidence_id where v_veh is null or vp.vehicle_id = v_veh),
    'crossrefs', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'left', c.left_part_id, 'right', c.right_part_id, 'relation', c.relation, 'status', c.status, 'confidence', c.confidence,
                    'strong', exists (select 1 from pi_crossref_evidence ce join pi_evidence e on e.id = ce.evidence_id where ce.crossref_id = c.id and ce.stance = 'supports'
                                        and e.evidence_type in ('manufacturer', 'oem_doc', 'measurement', 'installation')))), '[]'::jsonb)
                    from pi_crossrefs c where v_veh is null or exists (select 1 from pi_vehicle_parts vp where vp.vehicle_id = v_veh and vp.part_number_id in (c.left_part_id, c.right_part_id))),
    'competitors', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', ca.vehicle_id, 'competitor_id', cp.id, 'price', cp.price, 'price_observed_at', cp.price_observed_at,
                        'name', cp.name, 'url', cp.url, 'manufacturer', m.name,
                        'price_verified', cp.price is not null and cp.basis = 'full_page' and exists (select 1 from pi_evidence e where e.source_id = cp.source_id and e.evidence_type not in ('ai_summary', 'platform_inference', 'manual_note')))), '[]'::jsonb)
                      from pi_competitor_applications ca join pi_competitor_products cp on cp.id = ca.competitor_product_id left join pi_manufacturers m on m.id = cp.manufacturer_id
                     where cp.component = 'link_rod' and (v_veh is null or ca.vehicle_id = v_veh)),
    'coverage', (select coalesce(jsonb_agg(jsonb_build_object('vehicle_id', rc.vehicle_id, 'topic', rc.topic, 'outcome', rc.outcome, 'researched_at', rc.researched_at)), '[]'::jsonb)
                   from pi_research_coverage rc where v_veh is null or rc.vehicle_id = v_veh)
  ) into v_out;
  return v_out;
end $$;

revoke all on function pi_ingest_vehicle_part(jsonb) from public, anon, authenticated;
revoke all on function pi_ingest_competitor(jsonb) from public, anon, authenticated;
revoke all on function pi_opportunity_inputs(jsonb) from public, anon, authenticated;
revoke all on function pi_appl_rank(text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_ingest_vehicle_part(jsonb) to service_role;
    grant execute on function pi_ingest_competitor(jsonb) to service_role;
    grant execute on function pi_opportunity_inputs(jsonb) to service_role;
    grant execute on function pi_appl_rank(text) to service_role;
  end if;
end $$;

-- ===== 20261221000800_pi_staff_requires_role.sql =====
-- Parts Intelligence: staff access now requires a profile with a role.
-- Before: pi_is_staff() was true for ANY profile row. A newly registered user gets a profile with a NULL role (trigger on auth.users),
-- so such a user could read Parts Intelligence data. After: the profile must exist AND its role must be non-null and non-blank.
-- admin / super_user are still administrators (pi_is_admin is unchanged and implies staff). Staff stay read-only: no policy is touched here.
-- Replaces one function only (create or replace keeps its existing grants). Does not touch profiles, its policies, or any non-pi object. Idempotent.
create or replace function pi_is_staff() returns boolean
  language sql stable security definer set search_path = public as
$$ select auth.uid() is not null
      and exists (select 1 from profiles p
                  where p.id = auth.uid() and p.role is not null and btrim(p.role) <> '') $$;

-- ===== 20261221000900_pi_preserve_classification.sql =====
-- Parts Intelligence Phase 9A: evidence and classification preservation. Replaces THREE functions (pi_ingest_vehicle_part, pi_ingest_competitor, pi_ingest_evidence; no table, column or index changes), so it is additive and idempotent.
-- Why a migration: the merge rule lives inside these SQL functions; the engine cannot make the decision atomically from outside them.
-- Rules after this migration, when a later run reports on a row that already exists:
--   * a new 'unknown' classification never replaces an existing classification (the stronger one stays; its evidence pointer stays; the new observation remains as its own evidence row);
--   * 'unknown' is never promoted by a merge (promotion needs a deliberate step);
--   * two different positive classes still collapse to 'unknown' (a conflict);
--   * competitor rows keep their fetched-page evidence and basis when a later run only has weaker evidence.
-- Nothing is deleted. Evidence of a different verification class is stored as its own row instead of overwriting (see pi_ingest_evidence below).
create or replace function pi_ingest_vehicle_part(p jsonb) returns jsonb language plpgsql as $$
declare v_id uuid; v_old text; v_keep boolean := false; v_withheld boolean := false; v_pos text := coalesce(nullif(p->>'position', ''), 'unspecified');
        v_ev uuid := nullif(p->>'evidence_id', '')::uuid; v_comp text := nullif(p->>'component', '');
        v_app text := coalesce(nullif(p->>'applicability', ''), 'ambiguous');
begin
  insert into pi_vehicle_parts (vehicle_id, part_number_id, position, evidence_id, component, applicability)
    values ((p->>'vehicle_id')::uuid, (p->>'part_number_id')::uuid, v_pos, v_ev, v_comp, v_app)
    on conflict (vehicle_id, part_number_id, position) do nothing returning id into v_id;
  if v_id is null then
    select id into v_id from pi_vehicle_parts where vehicle_id = (p->>'vehicle_id')::uuid and part_number_id = (p->>'part_number_id')::uuid and position = v_pos;
    select component into v_old from pi_vehicle_parts where id = v_id;
    v_keep := v_comp = 'unknown' and v_old is not null and v_old <> 'unknown';       -- a new 'unknown' observation never replaces a stronger classification
    v_withheld := v_old = 'unknown' and v_comp is not null and v_comp <> 'unknown';   -- and nothing is promoted out of 'unknown' by a merge
    update pi_vehicle_parts vp set
      evidence_id = case when v_keep then vp.evidence_id when v_ev is not null and (vp.evidence_id is null or (select confidence from pi_evidence where id = v_ev) > (select confidence from pi_evidence where id = vp.evidence_id)) then v_ev else vp.evidence_id end,
      component = case when v_comp is null then vp.component when vp.component is null then v_comp when vp.component = v_comp then vp.component when v_comp = 'unknown' then vp.component when vp.component = 'unknown' then vp.component else 'unknown' end,
      applicability = case when pi_appl_rank(v_app) > pi_appl_rank(vp.applicability) then v_app else vp.applicability end
     where vp.id = v_id;
  end if;
  return jsonb_build_object('id', v_id, 'preserved_classification', v_keep, 'promotion_withheld', v_withheld, 'kept_component', case when v_keep or v_withheld then v_old end);
end $$;

create or replace function pi_ingest_competitor(p jsonb) returns jsonb language plpgsql as $$
declare v_keep boolean := false; v_proj uuid := nullif(p->>'project_id', '')::uuid; v_mfr uuid := pi_ingest_manufacturer(p->>'manufacturer', 'aftermarket'); c pi_competitor_products; existed boolean;
        v_price numeric := (p->>'price')::numeric; v_changed boolean := false; v uuid;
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
      values (v_mfr, p->>'name', nullif(p->>'part_number', ''), nullif(p->>'url', ''), v_price, coalesce(p->>'currency', 'USD'), case when v_price is not null then now() end,
              nullif(p->>'claimed_fitment', ''), coalesce(p->'dimensions', '{}'::jsonb), nullif(p->>'materials', ''), nullif(p->>'construction', ''), nullif(p->>'adjustability', ''),
              nullif(p->>'included_hardware', ''), nullif(p->>'availability', ''), nullif(p->>'warranty', ''), nullif(p->>'source_id', '')::uuid, nullif(p->>'our_product_id', '')::uuid,
              v_comp, v_app, v_ev, v_basis)
      returning * into c;
    v_changed := v_price is not null;
  else
    v_changed := v_price is not null and c.price is distinct from v_price;
    v_keep := v_comp = 'unknown' and c.component is not null and c.component <> 'unknown';   -- a new 'unknown' observation never replaces a stronger classification or its evidence
    update pi_competitor_products set
      price = coalesce(v_price, price), price_observed_at = case when v_price is not null then now() else price_observed_at end,
      claimed_fitment = coalesce(nullif(p->>'claimed_fitment', ''), claimed_fitment), materials = coalesce(nullif(p->>'materials', ''), materials),
      construction = coalesce(nullif(p->>'construction', ''), construction), adjustability = coalesce(nullif(p->>'adjustability', ''), adjustability),
      included_hardware = coalesce(nullif(p->>'included_hardware', ''), included_hardware), availability = coalesce(nullif(p->>'availability', ''), availability),
      warranty = coalesce(nullif(p->>'warranty', ''), warranty), dimensions = dimensions || coalesce(p->'dimensions', '{}'::jsonb),
      source_id = coalesce(nullif(p->>'source_id', '')::uuid, source_id),
      component = case when v_comp is null then component when component is null then v_comp when component = v_comp then component when v_comp = 'unknown' then component when component = 'unknown' then component else 'unknown' end,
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

-- Evidence history is append-only in spirit: an observation is never rewritten by one of a different verification class.
-- Same source + same claim used to reuse one row and replace its `extracted` (basis, passage, component), so a later snippet-only run erased an earlier fetched-page record.
-- Now a refresh only touches a row of the SAME class (verified full_page vs everything else); a differing class is stored as its own row (claim suffixed ' [verified page]' / ' [unverified observation]'). Empty `extracted` keeps the old reuse behaviour (nothing is overwritten).
create or replace function pi_ingest_evidence(p jsonb) returns jsonb language plpgsql as $$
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
end $$;

revoke all on function pi_ingest_vehicle_part(jsonb) from public, anon, authenticated;
revoke all on function pi_ingest_competitor(jsonb), pi_ingest_evidence(jsonb) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_ingest_vehicle_part(jsonb), pi_ingest_competitor(jsonb), pi_ingest_evidence(jsonb) to service_role;
  end if;
end $$;
