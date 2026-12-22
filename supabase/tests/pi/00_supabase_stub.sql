-- Minimal stand-in for the parts of Supabase the pi_* migration relies on. TEST DATABASES ONLY - never run on live.
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
create schema if not exists auth;
create table if not exists auth.users (id uuid primary key, email text);
create or replace function auth.uid() returns uuid language sql stable as
  $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
grant usage on schema auth to anon, authenticated, service_role;
grant usage on schema public to anon, authenticated, service_role;
-- the existing ERP table the migration reads (shape taken from the nightly backup header: id, email, full_name, role)
create table if not exists profiles (id uuid primary key references auth.users(id), email text, full_name text, role text, created_at timestamptz default now());
grant select on profiles to authenticated;
grant truncate, references, trigger on profiles to anon, authenticated, service_role;
-- Vault stand-in (name, decrypted_secret, created_at) so pi_tick_valid can be tested.
create schema if not exists vault;
create table if not exists vault.secrets (id uuid primary key default gen_random_uuid(), name text, secret text, created_at timestamptz default now());
create or replace view vault.decrypted_secrets as select id, name, secret as decrypted_secret, created_at from vault.secrets;

-- Supabase does not leave new functions executable by PUBLIC; mirror that so missing grants show up in tests.
alter default privileges in schema public revoke execute on functions from public;
-- New tables get only these by default in the sandbox (checked 2026-12-22); everything else needs an explicit grant.
alter default privileges in schema public grant truncate, references, trigger on tables to anon, authenticated, service_role;
