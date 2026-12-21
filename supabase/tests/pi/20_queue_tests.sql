-- Stage 2 tests: the job queue. Run as the owners they will really run as (staff user, admin, service_role).
create or replace function t.as_service() returns void language plpgsql as $$ begin
  perform set_config('request.jwt.claim.sub', '', true); execute 'set local role service_role'; end $$;
create or replace function t.q(sql text) returns text language plpgsql as $$ declare r text; begin execute sql into r; return r; end $$;
create or replace function t.eq(actual text, expected text, label text) returns void language plpgsql as $$ begin
  if actual is distinct from expected then raise exception 'TEST FAILED (got % expected %): %', actual, expected, label using errcode = 'TS001'; end if;
  raise notice 'PASS  %', label; end $$;
create or replace function t.age(step uuid) returns void language plpgsql as $$ begin   -- make a queued/backed-off step due right now (superuser only)
  update pi_job_steps set run_after = now() - interval '1 second' where id = step; end $$;

-- ===== A. starting research (RLS applies) =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; o uuid := '00000000-0000-0000-0000-0000000000c1'; r jsonb; begin
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q test 1","research_type":"vehicle","category_slug":"air-suspension-lowering-links","depth":"quick","input":{"make":"Audi"}}'::jsonb);
  perform t.eq((select count(*)::text from pi_job_steps where job_id = (r->>'job_id')::uuid and kind = 'plan' and seq = 0), '1', 'start creates project, job and a first plan step');
  perform t.eq((select status from pi_projects where id = (r->>'project_id')::uuid), 'queued', 'new project is queued');
  perform t.eq((select owner_id::text from pi_jobs where id = (r->>'job_id')::uuid), a::text, 'job is owned by the starter');
  perform t.eq((select to_char(timeout_at - created_at, 'HH24:MI') from pi_jobs where id = (r->>'job_id')::uuid), '00:15', 'quick depth gets a 15 minute timeout');
  perform t.as_user(o);
  perform t.fails($q$select pi_start_research('{"title":"x","research_type":"vehicle"}'::jsonb)$q$, 'non-staff cannot start research', '42501');
  perform t.as_anon();
  perform t.fails($q$select pi_start_research('{"title":"x","research_type":"vehicle"}'::jsonb)$q$, 'anonymous cannot start research', '42501');
  perform t.as_user(a);
  for i in 1..4 loop perform pi_start_research('{"title":"fill","research_type":"vehicle"}'::jsonb); end loop;   -- 5 active now
  perform t.fails($q$select pi_start_research('{"title":"one too many","research_type":"vehicle"}'::jsonb)$q$, 'a user is limited to 5 active jobs', '54000');
  perform t.as_super();
  -- leave the queue clean for the next sections
  update pi_jobs set status = 'cancelled', cancel_requested = true where status in ('queued', 'running');
  update pi_job_steps set status = 'skipped', error = 'cancelled' where status in ('queued', 'running');
end $$;

-- ===== B. claim / complete / duplicate execution / resume =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; r jsonb; c1 jsonb; c2 jsonb; c3 jsonb; v_job uuid; v_step uuid; ok jsonb; begin
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q test 2","research_type":"vehicle","depth":"full"}'::jsonb);
  v_job := (r->>'job_id')::uuid;
  perform t.as_super();
  perform t.fails($q$select pi_claim_step('{}'::jsonb)$q$ || '', 'placeholder', null) where false;
  perform t.as_service();
  c1 := pi_claim_step('{"worker":"w1","lease_seconds":60}'::jsonb);
  perform t.eq(c1->'step'->>'kind', 'plan', 'claim returns the first step');
  perform t.eq(c1->'step'->>'attempts', '1', 'claim counts the attempt');
  perform t.eq(c1->'project'->>'depth', 'full', 'claim returns the project context');
  c2 := pi_claim_step('{"worker":"w2","lease_seconds":60}'::jsonb);
  perform t.eq(coalesce(c2->'step'->>'id', 'none'), 'none', 'a running step is not handed to a second worker');
  v_step := (c1->'step'->>'id')::uuid;
  ok := pi_complete_step(jsonb_build_object('step_id', v_step, 'attempt', 2, 'worker', 'w1', 'output', '{}'::jsonb));
  perform t.eq(ok->>'reason', 'stale', 'completion with the wrong attempt number is rejected');
  ok := pi_complete_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w2', 'output', '{}'::jsonb));
  perform t.eq(ok->>'reason', 'stale', 'completion by a worker that does not hold the step is rejected');
  ok := pi_complete_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w1', 'outcome', 'completed', 'output', '{"n":1}'::jsonb,
          'enqueue', '[{"kind":"s_a"},{"kind":"s_b","optional":true}]'::jsonb));
  perform t.eq(ok->>'ok', 'true', 'the holder completes the step and queues follow-up steps');
  perform t.eq((select count(*)::text from pi_job_steps where job_id = v_job), '3', 'follow-up steps were appended');
  ok := pi_complete_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w1', 'output', '{}'::jsonb));
  perform t.eq(ok->>'reason', 'stale', 'completing the same step twice is rejected (no double processing)');
  c3 := pi_claim_step('{"worker":"w1","lease_seconds":60}'::jsonb);
  perform t.eq(c3->'step'->>'kind', 's_a', 'the job resumes at the next step; the completed step is never claimed again');
  perform t.eq(c3->'step'->>'seq', '1', 'steps run in order');
  -- ----- crashed worker: lease expires, another worker takes over, the old worker's late result is ignored -----
  perform t.as_super();
  update pi_job_steps set lease_expires_at = now() - interval '1 second' where id = (c3->'step'->>'id')::uuid;
  perform t.as_service();
  c1 := pi_claim_step('{"worker":"w2","lease_seconds":60}'::jsonb);
  perform t.eq(c1->'step'->>'id', c3->'step'->>'id', 'an expired lease is recovered by another worker');
  perform t.eq(c1->'step'->>'attempts', '2', 'the recovery counts as a second attempt');
  ok := pi_complete_step(jsonb_build_object('step_id', (c3->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'output', '{"late":true}'::jsonb));
  perform t.eq(ok->>'reason', 'stale', 'the crashed worker''s late result is ignored');
  ok := pi_complete_step(jsonb_build_object('step_id', (c1->'step'->>'id')::uuid, 'attempt', 2, 'worker', 'w2', 'outcome', 'no_results', 'output', '{}'::jsonb));
  perform t.eq(ok->>'ok', 'true', 'the new holder completes it');
  perform t.eq((select outcome from pi_job_steps where id = (c1->'step'->>'id')::uuid), 'no_results', 'the step outcome is stored');
  -- last step (optional) then the job completes
  c1 := pi_claim_step('{"worker":"w2"}'::jsonb);
  perform t.eq(c1->'step'->>'kind', 's_b', 'third step is claimed');
  ok := pi_complete_step(jsonb_build_object('step_id', (c1->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w2', 'output', '{}'::jsonb));
  perform t.eq((select status from pi_jobs where id = v_job), 'completed', 'job completes when every step is done');
  perform t.eq((select status from pi_projects where id = (r->>'project_id')::uuid), 'completed', 'project completes with it');
  perform t.eq(coalesce(pi_claim_step('{"worker":"w9"}'::jsonb)->'step'->>'id', 'none'), 'none', 'nothing left to claim');
end $$;

-- ===== C. retries, backoff, give-up, optional steps =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; r jsonb; c jsonb; v_job uuid; v_step uuid; f jsonb; begin
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q test 3","research_type":"vehicle"}'::jsonb);
  v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb); v_step := (c->'step'->>'id')::uuid;
  f := pi_fail_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w1', 'error', 'HTTP 529 overloaded', 'retryable', true));
  perform t.eq(f->>'retry_in_seconds', '30', 'first retry backs off 30s');
  perform t.eq((select status from pi_job_steps where id = v_step), 'queued', 'a retryable failure re-queues the step');
  perform t.eq(coalesce(pi_claim_step('{"worker":"w1"}'::jsonb)->'step'->>'id', 'none'), 'none', 'a backed-off step is not claimed before it is due');
  perform t.as_super(); perform t.age(v_step); perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform t.eq(c->'step'->>'attempts', '2', 'the retry is attempt 2 and resumes the same step');
  f := pi_fail_step(jsonb_build_object('step_id', v_step, 'attempt', 2, 'worker', 'w1', 'error', 'HTTP 429', 'retryable', true, 'retry_after_seconds', 300));
  perform t.eq(f->>'retry_in_seconds', '300', 'the server''s retry-after wins when it is longer than the backoff');
  perform t.as_super(); perform t.age(v_step); perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  f := pi_fail_step(jsonb_build_object('step_id', v_step, 'attempt', 3, 'worker', 'w1', 'error', 'HTTP 500', 'retryable', true));
  perform t.eq(f->>'gave_up', 'true', 'after max attempts the step is given up');
  perform t.eq((select status from pi_jobs where id = v_job), 'failed', 'a required step that gives up fails the job');
  perform t.eq((select status from pi_projects where id = (r->>'project_id')::uuid), 'failed', 'and the project');
  perform t.eq((select count(*)::text from pi_job_log where job_id = v_job and level = 'error'), '3', 'every failure was logged with detail');
  -- non-retryable error: gives up immediately
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q test 4","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  f := pi_fail_step(jsonb_build_object('step_id', (c->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'error', 'HTTP 401 key rejected', 'retryable', false));
  perform t.eq(f->>'gave_up', 'true', 'a non-retryable error (bad key) is not retried');
  -- an optional step that fails is skipped; the job still finishes as PARTIAL
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q test 5","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform pi_complete_step(jsonb_build_object('step_id', (c->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'output', '{}'::jsonb, 'enqueue', '[{"kind":"opt","optional":true,"max_attempts":1}]'::jsonb));
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform pi_fail_step(jsonb_build_object('step_id', (c->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'error', 'source unavailable', 'retryable', true));
  perform t.eq((select status from pi_job_steps where id = (c->'step'->>'id')::uuid), 'skipped', 'an optional step that fails is skipped');
  perform t.eq((select status from pi_jobs where id = v_job), 'completed', 'the job still completes');
  perform t.eq((select status from pi_projects where id = (r->>'project_id')::uuid), 'partial', 'the project is marked partial, not complete');
end $$;

-- ===== D. deferral (rate limit, pause/resume) does not use up attempts =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; r jsonb; c jsonb; v_step uuid; d jsonb; begin
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q test 6","research_type":"vehicle"}'::jsonb);
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb); v_step := (c->'step'->>'id')::uuid;
  d := pi_defer_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w1', 'delay_seconds', 20, 'reason', 'rate limited', 'state', '{"messages":["saved"]}'::jsonb));
  perform t.eq((select attempts::text from pi_job_steps where id = v_step), '0', 'a deferral does not consume an attempt');
  perform t.eq((select input->'resume'->'messages'->>0 from pi_job_steps where id = v_step), 'saved', 'resume state is kept on the step for the next run');
  for i in 1..24 loop
    perform t.as_super(); perform t.age(v_step); perform t.as_service();
    c := pi_claim_step('{"worker":"w1"}'::jsonb);
    d := pi_defer_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w1', 'delay_seconds', 1, 'reason', 'again'));
  end loop;
  perform t.as_super(); perform t.age(v_step); perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  d := pi_defer_step(jsonb_build_object('step_id', v_step, 'attempt', 1, 'worker', 'w1', 'delay_seconds', 1, 'reason', 'again'));
  perform t.eq((select status from pi_job_steps where id = v_step), 'failed', 'a step cannot be deferred forever (26th deferral fails it)');
end $$;

-- ===== E. cancellation =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; b uuid := '00000000-0000-0000-0000-0000000000b2'; adm uuid := '00000000-0000-0000-0000-0000000000a1';
              r jsonb; c jsonb; v_job uuid; res jsonb; begin
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q cancel 1","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_user(b);
  perform t.fails(format('select pi_cancel_job(%L)', v_job), 'another staff member cannot cancel my job', '42501');
  perform t.as_user(a);
  res := pi_cancel_job(v_job);
  perform t.eq(res->>'cancelled', 'true', 'owner cancels a job that has not started');
  perform t.eq((select status from pi_projects where id = (r->>'project_id')::uuid), 'cancelled', 'project shows cancelled');
  perform t.as_service();
  perform t.eq(coalesce(pi_claim_step('{"worker":"w"}'::jsonb)->'step'->>'job_id', 'none'), 'none', 'a cancelled job''s steps are never claimed');
  -- cancel while a step is running: the step finishes, nothing new is queued, then the job stops
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q cancel 2","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform t.as_user(a);
  res := pi_cancel_job(v_job);
  perform t.eq(res->>'cancelled', 'false', 'cancel during a running step waits for it to finish');
  perform t.as_service();
  perform pi_complete_step(jsonb_build_object('step_id', (c->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'output', '{}'::jsonb, 'enqueue', '[{"kind":"more"}]'::jsonb));
  perform t.eq((select status from pi_jobs where id = v_job), 'cancelled', 'the job is cancelled once the running step ends');
  perform t.eq((select count(*)::text from pi_job_steps where job_id = v_job and kind = 'more' and status <> 'skipped'), '0', 'no new steps run after cancellation');
  -- admin can cancel any job
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q cancel 3","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_user(adm);
  res := pi_cancel_job(v_job);
  perform t.eq(res->>'cancelled', 'true', 'an administrator can cancel anyone''s job');
end $$;

-- ===== F. timeouts =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; r jsonb; c jsonb; v_job uuid; begin
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q timeout","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform pi_complete_step(jsonb_build_object('step_id', (c->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'output', '{}'::jsonb, 'enqueue', '[{"kind":"slow"}]'::jsonb));
  perform t.as_super();
  update pi_jobs set timeout_at = now() - interval '1 minute' where id = v_job;
  perform t.as_service();
  perform t.eq(coalesce(pi_claim_step('{"worker":"w1"}'::jsonb)->'step'->>'job_id', 'none'), 'none', 'a timed-out job is not claimed');
  perform t.eq((select status from pi_jobs where id = v_job), 'failed', 'the job is failed with a timeout');
  perform t.eq((select error from pi_jobs where id = v_job), 'job timed out', 'the reason is recorded');
  perform t.eq((select status from pi_projects where id = (r->>'project_id')::uuid), 'partial', 'finished work is kept: project is partial');
  -- worker died on its last attempt: reaped without a claim
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q dead worker","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform t.as_super();
  update pi_job_steps set attempts = max_attempts, lease_expires_at = now() - interval '1 minute' where id = (c->'step'->>'id')::uuid;
  perform t.as_service();
  perform pi_reap();
  perform t.eq((select status from pi_jobs where id = v_job), 'failed', 'a step whose worker keeps dying is failed after its last attempt');
end $$;

-- ===== G. rate limits, progress, logging, privileges =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; o uuid := '00000000-0000-0000-0000-0000000000c1'; r jsonb; c jsonb; v_job uuid; begin
  perform t.as_service();
  perform t.eq(pi_rate_take('{"bucket":"t1","limit":3,"window_seconds":60}')::text, 'true', 'rate limit: call 1 allowed');
  perform pi_rate_take('{"bucket":"t1","limit":3,"window_seconds":60}'); perform pi_rate_take('{"bucket":"t1","limit":3,"window_seconds":60}');
  perform t.eq(pi_rate_take('{"bucket":"t1","limit":3,"window_seconds":60}')::text, 'false', 'rate limit: call 4 refused');
  perform t.eq(pi_rate_take('{"bucket":"t1","limit":3,"window_seconds":60}')::text, 'false', 'rate limit: refused calls are not counted');
  perform t.as_super();
  update pi_rate_limits set window_start = now() - interval '2 minutes' where bucket = 't1';
  perform t.as_service();
  perform t.eq(pi_rate_take('{"bucket":"t1","limit":3,"window_seconds":60}')::text, 'true', 'rate limit: window resets');
  -- progress view
  perform t.as_user(a);
  r := pi_start_research('{"title":"Q progress","research_type":"vehicle"}'::jsonb); v_job := (r->>'job_id')::uuid;
  perform t.as_service();
  c := pi_claim_step('{"worker":"w1"}'::jsonb);
  perform pi_complete_step(jsonb_build_object('step_id', (c->'step'->>'id')::uuid, 'attempt', 1, 'worker', 'w1', 'output', '{}'::jsonb, 'enqueue', '[{"kind":"x"},{"kind":"y"},{"kind":"z"}]'::jsonb));
  perform t.as_user(a);
  perform t.eq((select percent::text from pi_job_progress where job_id = v_job), '25', 'progress: 1 of 4 steps done = 25%');
  perform t.eq((select current_step from pi_job_progress where job_id = v_job), 'x', 'progress: shows the current step');
  perform t.eq((select count(*)::text from pi_job_log where job_id = v_job), '1', 'staff can read the job log');
  -- privileges
  perform t.fails($q$select pi_claim_step('{}'::jsonb)$q$, 'signed-in users cannot call engine functions', '42501');
  perform t.fails($q$select pi_complete_step('{}'::jsonb)$q$, 'signed-in users cannot complete steps', '42501');
  perform t.fails($q$insert into pi_job_log (level, message) values ('info','x')$q$, 'signed-in users cannot write the job log', '42501');
  perform t.fails($q$select * from pi_rate_limits$q$, 'signed-in users cannot read rate limit buckets', '42501');
  perform t.as_anon();
  perform t.fails($q$select pi_claim_step('{}'::jsonb)$q$, 'anonymous cannot call engine functions', '42501');
  perform t.fails($q$select * from pi_job_log$q$, 'anonymous cannot read the job log', '42501');
  perform t.as_user(o);
  perform t.count('select 1 from pi_job_log', 0, 'non-staff cannot read the job log');
end $$;

-- ===== H. approvals: the engine proposes, only an administrator approves =====
do $$ declare a uuid := '00000000-0000-0000-0000-0000000000b1'; adm uuid := '00000000-0000-0000-0000-0000000000a1'; x jsonb; begin
  perform t.as_service();
  perform t.fails($q$insert into pi_crossrefs (left_part_id,right_part_id,relation,confidence,status) values ('60000000-0000-0000-0000-000000000003','60000000-0000-0000-0000-000000000008','direct_interchange',90,'verified_oem_doc')$q$,
                  'the engine cannot insert an approved cross-reference', '42501');
  perform t.fails($q$insert into pi_applications (product_id,vehicle_id,position,status) values ('20000000-0000-0000-0000-000000000001','30000000-0000-0000-0000-000000000001','front','strong_evidence')$q$,
                  'the engine cannot insert an approved application', '42501');
  perform t.fails($q$update pi_crossrefs set status = 'verified_oem_doc' where id = '80000000-0000-0000-0000-000000000006'$q$, 'the engine cannot approve an existing cross-reference', '42501');
  perform t.ok($q$insert into pi_applications (product_id,vehicle_id,position) values ('20000000-0000-0000-0000-000000000002','30000000-0000-0000-0000-000000000002','rear')$q$, 'the engine can propose (unverified) applications');
  perform t.as_user(a);
  perform t.fails($q$select pi_set_verification('{"target_type":"crossref","target_id":"80000000-0000-0000-0000-000000000006","new_status":"verified_oem_doc"}'::jsonb)$q$, 'non-admin staff cannot approve', '42501');
  perform t.as_user(adm);
  x := pi_set_verification('{"target_type":"crossref","target_id":"80000000-0000-0000-0000-000000000006","new_status":"verified_oem_doc","note":"checked OEM catalog"}'::jsonb);
  perform t.eq(x->>'new', 'verified_oem_doc', 'an administrator approves a cross-reference that has evidence');
  perform t.eq((select new_status::text from pi_verification_records where target_id = '80000000-0000-0000-0000-000000000006' order by created_at desc limit 1), 'verified_oem_doc', 'the approval is written to the append-only trail');
  perform t.eq((select reviewer_id::text from pi_verification_records where target_id = '80000000-0000-0000-0000-000000000006' order by created_at desc limit 1), adm::text, 'with the approver recorded');
  perform t.as_super();
end $$;
select 'ALL QUEUE TESTS PASSED' as result;
