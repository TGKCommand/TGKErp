-- SANDBOX ONLY. Creates an empty copy-target table shaped like production's `workspace` (id, data, updated_at) so the legacy importer
-- can be tested without touching production. Refuses to run where the ERP `parts` table exists (i.e. production).
do $$ begin
  if to_regclass('public.parts') is not null then raise exception 'refusing: public.parts exists, this looks like PRODUCTION. Production already has the real workspace table.'; end if;
end $$;
create table if not exists workspace (id text primary key, data jsonb, updated_at timestamptz);
alter table workspace enable row level security;           -- no policies: only the service role (which bypasses RLS) can read or write
revoke all on workspace from anon, authenticated;
grant select, insert, update on workspace to service_role;   -- minimum for the import script and importer functions (service role bypasses RLS but still needs table privileges)
notify pgrst, 'reload schema';
