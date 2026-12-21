-- Found by the first live run on a real Supabase project: the engine (service_role) calls these helpers from inside triggers and lookups,
-- but they were granted to `authenticated` only. Plain Postgres hides this (functions are executable by PUBLIC by default); Supabase does not.
-- pi_is_admin() still returns false for the engine (it has no auth.uid()), so the "only an admin may verify" rule is unchanged.
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function pi_is_admin() to service_role;
    grant execute on function pi_stale_evidence(int) to service_role;
  end if;
end $$;
