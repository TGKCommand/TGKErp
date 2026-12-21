# Parts Intelligence Center - how the research queue runs

Nothing in Postgres or Supabase runs a queue by itself. Research jobs sit in `pi_jobs` / `pi_job_steps` until something calls the
`pi-research` edge function. That function drains the queue for up to ~110 seconds per call, then returns; the next call carries on.

## Options that were compared

| Option | Verdict |
|---|---|
| **pg_cron + pg_net** calling the function every minute | **Primary.** Built into Supabase, free, runs with the browser closed, no new service. Needs two extensions switched on and one secret (below). |
| **Browser "kick"** (the Parts Intelligence page calls the function right after a project starts) | **Used as a speed-up only.** Makes a job start within a second instead of within a minute. Never relied on: closing the browser changes nothing. |
| **GitHub Actions cron** (`.github/workflows/pi-research-tick.yml`) | **Fallback.** 5-minute minimum, runs only from the default branch, uses two repository secrets. Harmless alongside pg_cron because each step is handed to exactly one worker. |
| Supabase "scheduled functions" | Same mechanism as pg_cron + pg_net, with a dashboard UI. Equivalent; use whichever the team prefers. |
| Long-running worker / queue service (e.g. pgmq, Redis, a VM) | Rejected: new infrastructure and cost for no benefit at this volume. |

## Setup (administrator, once, after the code is merged and deployed)

1. Deploy the function (`supabase functions deploy pi-research --no-verify-jwt`, or merge to `main`, which the existing deploy workflow does).
2. Set function secrets (Dashboard -> Edge Functions -> pi-research -> Secrets):
   - `PI_TICK_SECRET` - any long random string (the scheduler sends it in `x-pi-tick-secret`).
   - The Anthropic key. The function reads `ANTHROPIC_API_KEY`; if the existing `anthropic-proxy` uses a different secret name, set `PI_ANTHROPIC_SECRET_NAME` to that name instead of copying the key. Employees never enter keys.
   - Optional: `PI_MODEL` (default `claude-sonnet-4-6`), `PI_RATE_PER_MIN` (default 20 Anthropic calls per minute across all workers).
3. Dashboard -> Database -> Extensions: enable `pg_cron` and `pg_net` (and `vault` if it is not already on).
4. Fill in and run `schedule.sql.template` in the SQL editor.
5. Optional fallback: add repository secrets `SUPABASE_PROJECT_REF` (already present for deploys) and `PI_TICK_SECRET`.

## What keeps it safe

- A step is claimed by one worker at a time (row lock + 150 s lease). A worker that dies simply stops renewing; the step is picked up again after the lease expires.
- A result reported by a worker that lost its lease is ignored (attempt-number check), so a slow worker can never overwrite a newer one.
- Completed steps are never run again; steps that fail are retried after 30 s, 60 s, 120 s ... (max 1 h), up to 3 attempts. Rate-limit waits and web-search pauses do not use attempts.
- Jobs have an overall timeout (15 min / 60 min / 3 h by depth), a cancel button, a 5-active-jobs-per-person limit and an Anthropic calls-per-minute cap.
- Every failure is written to `pi_job_log` (readable by staff, never containing the API key).
