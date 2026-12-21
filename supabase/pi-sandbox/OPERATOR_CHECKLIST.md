# Parts Intelligence Center: Sandbox Operator Checklist

**One list, in order.** Each step is tagged **JON** (you do it) or **CLAUDE** (I do it). Nothing here touches production (`piamamighqiielfztgic`). Never paste a key into chat. Every secret goes into the Supabase or GitHub settings screen named below.

## What I found about access
- Connected to me: **GitHub** only (plus Meetings). There is **no Supabase connector** I can use, and this workspace's network blocks Supabase hosts. So I cannot reach a sandbox directly.
- **Safest route (recommended):** a small **private** GitHub repo runs the work. Your keys live in that repo's *Secrets*. I push a request file, GitHub runs it against the sandbox, results are saved back to that private repo and I read them through GitHub.
- **Why private:** `TGKCommand/TGKErp` is **public**. Research results and your legacy exports must never be committed there. Everything below that carries data uses the new private repo.
- Manual fallback: run the same commands on your own computer (each step shows both).

---

## Part A. Sandbox database (JON)
1. **JON** Supabase dashboard > *New project*. Name `tgk-pi-sandbox`. Choose a region, save the DB password in your password manager. **Check the project ref is not `piamamighqiielfztgic`.**
2. **JON** *Database > Extensions*: enable `pg_cron`, `pg_net`, `supabase_vault`.
3. **JON** *SQL Editor*, run these files **in order**, each pasted whole from the `feature/parts-intelligence-center` branch of TGKErp:
   1. `supabase/pi-sandbox/prereqs.sql` (sandbox-only `profiles` table)
   2. `supabase/migrations/20261221000000_pi_stage1_schema.sql`
   3. `supabase/migrations/20261221000100_pi_stage2_engine.sql`
   4. `supabase/migrations/20261221000200_pi_legacy_staging.sql`
   5. `supabase/migrations/20261221000300_pi_sandbox_runner.sql`
   Each should end with "Success". Tell me if any step errors (paste the error text only).
4. **JON** *Authentication > Users > Add user*: create two users, an **admin** and a **staff** user (email + password, auto-confirm). Copy the admin user's UUID.
5. **JON** SQL Editor, replace the UUIDs and run:
   ```sql
   insert into profiles (id, role) values ('<ADMIN-UUID>', 'admin'), ('<STAFF-UUID>', 'user');
   ```
6. **JON** *Project Settings > API*: note the **Project URL** and the **service_role** key (only for step 12, never for chat).

## Part B. Function and scheduler (JON, optional until Part D works)
7. **JON** *Edge Functions > Secrets* (sandbox project): add `PI_TICK_SECRET` (any long random string) and `ANTHROPIC_API_KEY` (the restricted key from step 9). Optional: `PI_MODEL`, `PI_RATE_PER_MIN`.
8. **JON** Deploy `pi-research` to the **sandbox ref only**:
   `supabase functions deploy pi-research --project-ref <SANDBOX-REF> --no-verify-jwt` (run from a TGKErp checkout of the feature branch).
   Then store the tick secret in Vault and schedule it by filling the placeholders in `supabase/pi-scheduler/schedule.sql.template` (SQL Editor). Run `supabase/pi-sandbox/scheduler_checks.sql` and send me the output.
   *The GitHub route in Part C does not need this step to produce results. It proves the scheduler path separately.*

## Part C. Anthropic key and GitHub runner (JON then CLAUDE)
9. **JON** console.anthropic.com > *Workspaces > Create* `tgk-pi-sandbox`, set a **low monthly spend limit** (suggest $20), create an API key inside that workspace only.
10. **JON** GitHub > *New repository* > **Private**, name `TGKPiSandbox`. Add me to it the same way the other repos are authorised (tell me when it exists).
11. **JON** In that repo add the file `.github/workflows/pi-sandbox-run.yml` (copy of `supabase/pi-sandbox/workflow/pi-sandbox-run.yml`).
12. **JON** In `TGKPiSandbox` > *Settings > Secrets and variables > Actions*, create 4 secrets: `SANDBOX_URL` (e.g. `https://abcd1234.supabase.co`), `SANDBOX_SERVICE_KEY`, `SANDBOX_OWNER_ID` (the admin UUID), `ANTHROPIC_API_KEY`.
13. **CLAUDE** Trigger the workflow with action `verify` (or ask you to click *Run workflow*), read `results/verify_*.json`, and report: authentication, model availability, web search, pause/resume, rate-limit headers, token usage, real API errors. If you prefer your own machine instead:
    `ANTHROPIC_API_KEY=... node --experimental-strip-types supabase/pi-sandbox/verify_anthropic.ts` then paste the JSON (it holds no key).

## Part D. Existing TGK data (JON exports, CLAUDE imports)
14. **JON** Run the read-only queries in `supabase/pi-sandbox/EXPORT_SPEC.md` in the **production** SQL Editor (read-only `select`s only): the four `workspace` rows (`tgk_llv_v1`, `tgk_skus_v1`, `tgk_mapper_v2`, `tgk_mm_v1`), the ERP `TGK-LL-%` SKUs (excluding `TGK-LL-ADJ%`), headlight links separately, and any fitment rows.
15. **JON** Save each result's `value` as `exports/<key>.json` in **TGKPiSandbox** (private repo only).
16. **CLAUDE** Import into the sandbox, preserving original IDs. Report: record counts, duplicates, conflicts, missing part numbers, wrongly mapped fields, records needing manual review, with special attention to `senspn` (sensor number, not a link number), front vs rear lengths, and ride-height vs headlight.

## Part E. First real research (CLAUDE)
17. **CLAUDE** Run Tests A, B and C with real TGK products and vehicles from your data, one request file each. Every finding is checked against its source URL and quote. False positives, gaps and failures are logged. No opportunity ranking from incomplete data.
18. **CLAUDE** Final Phase 6 report: what you did, what I did, what works, what live research returned, what failed, what to fix, and whether the engine is ready for the dashboard.

---

### What I still need from you to start (smallest set)
1. Sandbox project created, steps 1 to 5 done.
2. Private repo `TGKPiSandbox` with the workflow and 4 secrets (steps 9 to 12).
3. The exports in `exports/` (steps 14 and 15).

Until step 13 returns a real API response, nothing is claimed as live.
