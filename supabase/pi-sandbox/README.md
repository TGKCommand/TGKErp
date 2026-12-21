# Parts Intelligence - sandbox setup (reproducible)

Purpose: prove live research in a **separate Supabase project** so production is never touched. Nothing here needs production credentials,
and no secret is ever pasted into chat: each secret is set by you in the dashboard or your own shell.

## 0. What the sandbox needs

| Need | Detail |
|---|---|
| Project | A new, empty Supabase project (free tier is enough). Call it e.g. `tgk-pi-sandbox`. |
| Tables | Created by the migrations: 26 `pi_*` tables from stage 1, 7 more from stage 2, plus 4 views and 13 seeded categories. Plus a minimal `profiles` table (prereqs.sql). **No ERP tables are needed or copied.** |
| Migrations (in this order) | `supabase/pi-sandbox/prereqs.sql`, then `migrations/20261221000000_pi_stage1_schema.sql`, `20261221000100_pi_stage2_engine.sql`, `20261221000200_pi_legacy_staging.sql`, and `20261221000300_pi_sandbox_runner.sql`. All idempotent. SQL editor or `supabase db push` against the sandbox ref only. |
| Extensions | `pg_cron`, `pg_net`, and Vault (`supabase_vault`). Dashboard > Database > Extensions. |
| Edge function | `pi-research` only (`supabase functions deploy pi-research --no-verify-jwt --project-ref <SANDBOX_REF>`). `anthropic-proxy` and the other functions are not needed. |
| Function secrets (names only) | `PI_TICK_SECRET` (long random string you invent), `ANTHROPIC_API_KEY` (the separate limited key; or any name plus `PI_ANTHROPIC_SECRET_NAME=<that name>`). Optional: `PI_MODEL`, `PI_RATE_PER_MIN`, `PI_ANTHROPIC_URL`. `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` are provided automatically **by the sandbox project itself** (they are the sandbox's, not production's). |
| Permissions | Two sandbox users (one `admin`, one ordinary staff row in `profiles`). Only the admin can approve verifications. The service role is used only by the function and the import script. |
| Scheduler | `schedule.sql.template` (pg_cron + pg_net, secret in Vault), filled in by you. Check with `scheduler_checks.sql`. |

## 1. Steps
1. Create the sandbox project. Note its ref (not production's `piamamighqiielfztgic`).
2. SQL editor: run `prereqs.sql`, then all four migrations in timestamp order, including `20261221000300_pi_sandbox_runner.sql`. Do not run `supabase/tests/pi/00_supabase_stub.sql` - it is for local test databases only and must never be run in Supabase.
3. Sign up two users; insert their `profiles` rows (see prereqs.sql).
4. Set the function secrets, deploy `pi-research` to the sandbox ref.
5. Enable extensions, fill in and run `schedule.sql.template` (sandbox URL and the same `PI_TICK_SECRET`).
6. The supported automation route is the private `TGKPiSandbox` GitHub Actions runner. Its Environment secrets must be gated by your approval. Never paste any key into chat. If the GitHub connector cannot create the private repository, run `bootstrap_sandbox.sh` from your authenticated local checkout.

## 2. Anthropic key (separate, limited)
1. console.anthropic.com > create a **new workspace** called `tgk-pi-sandbox`, set its monthly spend limit low (e.g. $10), and create an API key inside it. Use no existing key.
2. Put it only in the function secret above and, for the check below, in your own shell.
3. Verify (about 3 small requests, at most 2 web searches):
   `ANTHROPIC_API_KEY=... node --experimental-strip-types supabase/pi-sandbox/verify_anthropic.ts`
   It reports: authentication, model availability, rejection of a bad key, web-search compatibility, pause/resume, rate-limit headers and token usage. Paste back the JSON; it contains no key. Until it shows `"works": true` for web search, live functionality is **not** claimed.
4. Usage tracking: the Anthropic console (Usage) is the source of truth for spend; the function caps itself at `PI_RATE_PER_MIN` calls and `max_uses` 5 searches per request.

## 3. Importing the legacy records (after you export them - see EXPORT_SPEC.md)
`SANDBOX_URL=... SANDBOX_SERVICE_KEY=... node --experimental-strip-types supabase/pi-sandbox/run_sandbox.ts import tgk_llv_v1=llv.json tgk_skus_v1=skus.json tgk_mapper_v2=mapper.json tgk_mm_v1=mm.json`
Refuses production, keeps raw records with original ids, reports duplicates and conflicts, maps only the lowering-link dashboard into the knowledge base (unverified, headlight records excluded). Run it in your own shell, or send me the files and I will run it once I can reach the sandbox.

## 4. Scheduler validation run-book (sandbox)
Using `scheduler_checks.sql` after each step:
1. **Pickup + browser closure:** as the staff user run `select pi_start_research('{"title":"sched test","research_type":"vehicle","category_slug":"air-suspension-lowering-links","depth":"quick","input":{"make":"Audi","model":"A4"}}')`, close everything, wait 2 minutes, confirm steps advance.
2. **Authentication:** call the function URL without the header (expect 401) and with a wrong secret (401).
3. **Multiple jobs:** start 3 jobs; all complete, none runs twice (check 6 returns no rows).
4. **Interrupted:** start a job, then `update pi_job_steps set lease_expires_at = now() - interval '1 second' where status = 'running'` while it runs (or disable the function secret mid-job); confirm another tick recovers it.
5. **Retry:** temporarily set `PI_ANTHROPIC_URL` to an unreachable URL; confirm retries at 30 s / 60 s, then a clear failure; restore it.
6. **Cancel:** `select pi_cancel_job('<job>')` as the owner; confirm nothing further runs.
7. **Duplicate execution:** call the function twice at once from two shells; confirm each step completed once.

## 5. Production readiness (do not start until live validation is accepted)
1. Live key verified; Tests A, B and C reviewed and accepted by you.
2. Back up production (the nightly backups do not include `workspace`, so export it first).
3. Review the three migrations once more; apply them to production in the SQL editor (they only create `pi_*` objects and read `profiles`).
4. Set production secrets (`PI_TICK_SECRET`, Anthropic key or secret-name pointer), deploy `pi-research`, enable extensions, create the schedule.
5. Merge the branch (this also deploys `pi-research` through the existing workflow).
6. Run one small real job; watch `pi_job_log`; keep the dashboard unbuilt until then.
