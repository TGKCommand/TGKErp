-- Research maintenance block. Run BEFORE 20261222005000 or its partial rollback; keep it until research may run again.
-- NOT approved to run on a hosted database. It adds one function and three triggers.
-- Run as ONE transaction (psql -1 -v ON_ERROR_STOP=1, or the Supabase CLI). Never add BEGIN/COMMIT to this file.
-- While installed, every write to research projects, jobs and steps is REFUSED (not queued), so nothing can start,
-- be claimed or move forward. Reading still works. It refuses to install while a job is queued or running.
do $$ begin   -- inside DO so that the Supabase CLI, which sends a file as one batch without BEGIN, accepts it
  perform set_config('lock_timeout', '5s', true);
  lock table pi_jobs, pi_job_steps, pi_projects in access exclusive mode;
end $$;
do $$ begin
  if not exists (select 1 from pg_locks where pid = pg_backend_pid() and relation = 'public.pi_jobs'::regclass and mode = 'AccessExclusiveLock' and granted) then
    raise exception 'PI_STOP: this script is not running as one transaction, so nothing may be changed'; end if;
  if exists (select 1 from pi_jobs where status in ('queued', 'running')) then
    raise exception 'PI_STOP: research jobs are queued or running. Cancel them or let them finish, then run this again'; end if;
end $$;
create or replace function ops_research_stop() returns trigger language plpgsql as $$
begin raise exception 'Research is paused for maintenance. Nothing was started or changed.' using errcode = '55000'; end $$;
drop trigger if exists zz_ops_research_stop on pi_projects;
drop trigger if exists zz_ops_research_stop on pi_jobs;
drop trigger if exists zz_ops_research_stop on pi_job_steps;
create trigger zz_ops_research_stop before insert or update or delete on pi_projects for each statement execute function ops_research_stop();
create trigger zz_ops_research_stop before insert or update or delete on pi_jobs for each statement execute function ops_research_stop();
create trigger zz_ops_research_stop before insert or update or delete on pi_job_steps for each statement execute function ops_research_stop();
