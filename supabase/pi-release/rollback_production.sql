-- PIC rollback. Removes ONLY objects named pi_* in schema public, the scheduler job and the Vault tick secret. Review before running; run in the SQL editor of the production project ONLY when rolling back.
-- Nothing here touches profiles, orders, parts, dealers, fitments or any other existing table. Data in pi_* tables (research results) is lost.
-- Order: 1) stop the worker  2) drop objects  3) (separately, CLI) supabase functions delete pi-research --project-ref <prod>
do $$ begin
  if to_regclass('cron.job') is not null then perform cron.unschedule(jobid) from cron.job where jobname = 'pi-research-tick'; end if;
end $$;
do $$ declare r record; begin
  -- tables (cascade removes their policies, triggers, indexes and foreign keys to other pi_ tables)
  for r in select tablename from pg_tables where schemaname = 'public' and tablename like 'pi\_%' loop execute format('drop table if exists public.%I cascade', r.tablename); end loop;
  -- functions
  for r in select p.oid::regprocedure as f from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'pi\_%' loop execute format('drop function if exists %s cascade', r.f); end loop;
  -- enum / composite types
  for r in select t.typname from pg_type t join pg_namespace n on n.oid = t.typnamespace where n.nspname = 'public' and t.typname like 'pi\_%' and t.typtype in ('e','c') loop execute format('drop type if exists public.%I cascade', r.typname); end loop;
end $$;
do $$ begin
  if to_regclass('vault.secrets') is not null then delete from vault.secrets where name = 'pi_tick_secret'; end if;
end $$;
-- verify: both counts must be 0
select (select count(*) from pg_tables where schemaname = 'public' and tablename like 'pi\_%') as pi_tables_left,
       (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'pi\_%') as pi_functions_left;
