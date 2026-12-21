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
