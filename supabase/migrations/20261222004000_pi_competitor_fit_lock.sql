-- Holds a manually corrected fit level: research cannot raise it. Price and everything else still update.
-- Needs 20261222003000 (pi_append_only, pi_competitor_blocked). Replaces no existing function.

create table if not exists pi_competitor_fit_locks (
  id uuid primary key default gen_random_uuid(),
  competitor_product_id uuid not null references pi_competitor_products(id) on delete restrict,
  correction_evidence_id uuid not null references pi_evidence(id) on delete restrict,
  max_applicability text not null check (max_applicability in ('family_only', 'ambiguous')),
  created_at timestamptz not null default now(),
  unique (competitor_product_id, correction_evidence_id)
);
create table if not exists pi_competitor_fit_releases (
  id uuid primary key default gen_random_uuid(),
  lock_id uuid not null unique references pi_competitor_fit_locks(id) on delete restrict,
  note text not null check (length(trim(note)) >= 10),
  reviewer_id uuid not null,
  created_at timestamptz not null default now()
);
alter table pi_competitor_blocked alter column dispute_id drop not null;
alter table pi_competitor_blocked add column if not exists fit_lock_id uuid references pi_competitor_fit_locks(id) on delete restrict;

do $$ declare t text; begin
  foreach t in array array['pi_competitor_fit_locks', 'pi_competitor_fit_releases'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from public, anon, authenticated, service_role', t);
    execute format('grant select on %I to authenticated, service_role', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_staff())', t || '_read', t);
    execute format('drop trigger if exists %I on %I', t || '_append', t);
    execute format('create trigger %I before update or delete on %I for each row execute function pi_append_only()', t || '_append', t);
    execute format('drop trigger if exists %I on %I', t || '_no_truncate', t);
    execute format('create trigger %I before truncate on %I for each statement execute function pi_append_only()', t || '_no_truncate', t);
  end loop;
end $$;

create or replace function pi_guard_fit_lock() returns trigger language plpgsql as $$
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
end $$;
drop trigger if exists pi_competitor_products_fitlock on pi_competitor_products;
create trigger pi_competitor_products_fitlock before update or delete on pi_competitor_products for each row execute function pi_guard_fit_lock();

create or replace function pi_release_fit_lock(p jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  if auth.uid() is null or not pi_is_admin() then raise exception 'only a signed-in administrator can release a fit level'; end if;
  insert into pi_competitor_fit_releases (lock_id, note, reviewer_id) values ((p->>'lock_id')::uuid, p->>'note', auth.uid()) returning id into rid;
  return jsonb_build_object('release_id', rid);
end $$;
revoke all on function pi_release_fit_lock(jsonb) from public, anon, service_role;
grant execute on function pi_release_fit_lock(jsonb) to authenticated;
