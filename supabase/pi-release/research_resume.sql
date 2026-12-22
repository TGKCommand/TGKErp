-- Removes the research maintenance block. Run only when research may run again: after the migration, that means the new
-- pi-research function is deployed and verified. NOT approved to run. Run as ONE transaction.
do $$ begin perform set_config('lock_timeout', '5s', true); end $$;
drop trigger if exists zz_ops_research_stop on pi_projects;
drop trigger if exists zz_ops_research_stop on pi_jobs;
drop trigger if exists zz_ops_research_stop on pi_job_steps;
drop function if exists ops_research_stop();
