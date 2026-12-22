-- PIC: a copy of TGK's Shopify products, loaded from a Shopify export file, and person-confirmed matches to competitor listings.
-- NOT APPLIED to any hosted database. Adds new tables only. PIC never writes to Shopify and holds no Shopify key.
create table if not exists pi_shop_snapshots (
  id uuid primary key default gen_random_uuid(),
  filename text not null,
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  row_count int not null,
  loaded_by uuid, loaded_at timestamptz not null default clock_timestamp()
);
create table if not exists pi_shop_variants (
  id uuid primary key default gen_random_uuid(),
  snapshot_id uuid not null references pi_shop_snapshots(id) on delete cascade,
  handle text not null, product_title text not null, variant_title text,
  sku text, price numeric(10, 2) check (price is null or price >= 0), status text
);
create index if not exists pi_shop_variants_ix on pi_shop_variants (snapshot_id, upper(sku));
create table if not exists pi_shop_matches (            -- append-only: the newest row for a listing is the answer
  id uuid primary key default gen_random_uuid(),
  competitor_product_id uuid not null,                       -- no link enforced: decisions outlive the listing
  verdict text not null check (verdict in ('we_sell', 'we_do_not_sell', 'undecided')),
  sku text,
  decided_by uuid not null, decided_at timestamptz not null default clock_timestamp(),
  check ((verdict = 'we_sell') = (sku is not null))
);
create index if not exists pi_shop_matches_ix on pi_shop_matches (competitor_product_id, decided_at desc);

create or replace function pi_shop_matches_permanent() returns trigger language plpgsql as $$
begin raise exception 'PI_HISTORY_KEPT: match decisions cannot be edited or deleted'; end $$;
create or replace trigger pi_shop_matches_keep before update or delete on pi_shop_matches for each row execute function pi_shop_matches_permanent();
create or replace trigger pi_shop_matches_trunc before truncate on pi_shop_matches for each statement execute function pi_shop_matches_permanent();

create or replace function pi_load_shop_snapshot(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare sid uuid; n int := coalesce(jsonb_array_length(p->'rows'), 0);
begin
  if auth.uid() is null or not pi_is_admin() then raise exception 'PI_REVIEWER: only a signed-in administrator can load products'; end if;
  if n = 0 or n > 20000 then raise exception 'PI_SHOP: the file has no products, or too many'; end if;
  insert into pi_shop_snapshots (filename, currency, row_count, loaded_by)
    values (left(coalesce(nullif(btrim(p->>'filename'), ''), 'export.csv'), 200), upper(coalesce(p->>'currency', 'USD')), n, auth.uid()) returning id into sid;
  insert into pi_shop_variants (snapshot_id, handle, product_title, variant_title, sku, price, status)
    select sid, left(r->>'handle', 300), left(r->>'title', 300), nullif(left(r->>'variant', 300), ''), nullif(btrim(left(r->>'sku', 100)), ''), nullif(r->>'price', '')::numeric, nullif(r->>'status', '')
      from jsonb_array_elements(p->'rows') r;
  return jsonb_build_object('id', sid, 'rows', n);
end $$;

create or replace function pi_set_shop_match(p jsonb) returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare c pi_competitor_products; v text := p->>'verdict'; s text := nullif(btrim(p->>'sku'), ''); rid uuid;
begin
  if auth.uid() is null or not pi_is_admin() then raise exception 'PI_REVIEWER: only a signed-in administrator can match products'; end if;
  select * into c from pi_competitor_products where id = (p->>'competitor_id')::uuid;
  if c.id is null then raise exception 'PI_SHOP: that listing does not exist'; end if;
  if v = 'we_sell' then
    select sku into s from pi_shop_variants where snapshot_id = (select id from pi_shop_snapshots order by loaded_at desc limit 1) and upper(sku) = upper(s) limit 1;
    if s is null then raise exception 'PI_SHOP: that SKU is not in the latest product file'; end if;
    -- ride-height links and headlight adjustment links are different products
    if c.component in ('link_rod', 'sensor_with_link') and s ~* '^TGK-LL-ADJ' then raise exception 'PI_SHOP: a headlight adjustment link cannot be matched to a ride-height listing'; end if;
  else s := null;
  end if;
  insert into pi_shop_matches (competitor_product_id, verdict, sku, decided_by) values (c.id, v, s, auth.uid()) returning id into rid;
  return jsonb_build_object('id', rid, 'verdict', v, 'sku', s);
end $$;

do $$ declare t text; begin
  foreach t in array array['pi_shop_snapshots', 'pi_shop_variants', 'pi_shop_matches'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on %I from public, anon, authenticated, service_role', t);
    execute format('grant select on %I to authenticated', t);
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('create policy %I on %I for select to authenticated using (pi_is_staff())', t || '_read', t);
  end loop;
end $$;
revoke all on function pi_load_shop_snapshot(jsonb), pi_set_shop_match(jsonb) from public, anon, authenticated, service_role;
grant execute on function pi_load_shop_snapshot(jsonb), pi_set_shop_match(jsonb) to authenticated;
