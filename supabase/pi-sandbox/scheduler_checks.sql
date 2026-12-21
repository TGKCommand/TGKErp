-- SANDBOX: read-only checks for the scheduler. Run in the sandbox SQL editor.
-- 1. Are the extensions available / enabled?
select name, default_version, installed_version from pg_available_extensions where name in ('pg_cron', 'pg_net', 'supabase_vault') order by name;
-- 2. Is the job scheduled, and did recent runs succeed?
select jobid, jobname, schedule, active from cron.job where jobname = 'pi-research-tick';
select status, return_message, start_time, end_time from cron.job_run_details order by start_time desc limit 10;
-- 3. Did pg_net's HTTP calls reach the function? (status 200 = accepted; 401 = wrong secret)
select id, status_code, error_msg, created from net._http_response order by created desc limit 10;
-- 4. Queue state: what is queued / running / failed, and why
select j.id as job, j.status, j.cancel_requested, st.seq, st.kind, st.status as step_status, st.attempts, st.max_attempts, st.outcome, st.run_after, st.lease_expires_at, left(st.error, 120) as error
  from pi_jobs j join pi_job_steps st on st.job_id = j.id order by j.created_at desc, st.seq limit 50;
-- 5. Job log (errors never contain the API key)
select created_at, level, message from pi_job_log order by created_at desc limit 30;
-- 6. Is anything running twice? (must return no rows)
select step_id, count(*) from (select (detail->>'step_id') as step_id from pi_job_log where message like 'step completed%') x where step_id is not null group by 1 having count(*) > 1;
