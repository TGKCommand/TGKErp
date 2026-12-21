-- PRODUCTION scheduler for PIC. Run ONLY after: core migrations, secrets (ANTHROPIC_API_KEY + Vault pi_tick_secret), function deployed. Needs Jon's approval.
select cron.schedule('pi-research-tick', '* * * * *', $job$
  select net.http_post(
    url := 'https://piamamighqiielfztgic.supabase.co/functions/v1/pi-research',
    headers := jsonb_build_object('content-type','application/json',
      'x-pi-tick-secret', (select decrypted_secret from vault.decrypted_secrets where name='pi_tick_secret' order by created_at desc limit 1)),
    body := '{}'::jsonb, timeout_milliseconds := 120000);
$job$);
-- check:    select * from cron.job_run_details order by start_time desc limit 5;
-- stop:     select cron.unschedule('pi-research-tick');
