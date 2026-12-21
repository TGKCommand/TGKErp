# PIC GO-LIVE CHECKLIST (Phase 9B)

Production `piamamighqiielfztgic` has NOT been touched. Nothing merged, deployed or migrated. Every step marked **[APPROVAL]** waits for your explicit go.

## 1. Completed

- Phase 9A retained (commit `874239d`). Migration 900 reviewed (header comment corrected) and **applied to the sandbox only**.
- Sandbox, live: an attempted downgrade of the existing A8 `4H0941285G` row (`sensor_with_link`) to `unknown` was refused; its class and evidence pointer are unchanged.
- Production migration order tested on a fresh throwaway Postgres with exactly the 8 listed migrations (no 200, no 300): all apply cleanly, 32 `pi_*` tables, and the schema, queue, ingest, staff-role and preservation SQL suites pass on that database. No sandbox-only references in any of the 8.
- Rollback script written and tested on the throwaway database: `supabase/pi-release/rollback_production.sql` (leaves 0 `pi_*` objects; other tables untouched).
- Frontend `a520158` reviewed: production ref only (`piamamighqiielfztgic`), 0 sandbox references, no second login, PIC opens by absolute URL with `noAuth:false` exactly like Group Ops and Fitment, and the Command Center sends the token as `AUTH_TOKEN` from `TGK_CC` (code-read; not run live). Safety guard passes.
- **Trial merge of the TGK branch into current `main` (not pushed):** conflict-free, keeps `main`'s newer Project Workflow deep-link code (`99cb6c3`) and adds PIC; safety guard passes and the 80 browser checks pass (0 failed) on the merged tree, including 390px mobile. Group Ops and Fitment code is untouched by the diff.
- Authorization (tested in SQL): anon has no access; a profile with no role is not staff; staff read-only; owners manage their own jobs; only admin/super_user start research or approve; history append-only.

## 2. Remaining genuine blockers (before production)

| # | Blocker | Who |
|---|---|---|
| 1 | Sandbox function deploy of the Phase 9A code (this environment has no CLI or token; the MCP bundler rejected my hand upload; sandbox is still on v5). Then the fresh A8 D4 run and official-source check. This validates the TypeScript half of 9A; the SQL half is already validated live. | Jon runs the CLI line in section 4a, then tells me |
| 2 | Production secrets (section 5) do not exist yet | Jon |
| 3 | No non-admin user in production, so staff read-only cannot be tested with a real account | Jon: create one temporary test user, delete after |
| 4 | Backend merge hazard: merging TGKErp to `main` **auto-deploys** `pi-research` (and re-deploys `shopify-orders`, `shipstation-ship`, `invite-user`) to the production project via `.github/workflows/deploy-supabase-functions.yml`. The branch also carries an unrelated ERP change in `index.html` (v23.232, Hold Desk "not found" retry) that is not on `main`. Decide before merging the backend (section 7). | Jon decision |

Not blockers: official Audi sources blocked or empty (documented limitation, existing evidence gates still hold), missing verified competitor prices, incomplete research results.

## 3. Exact production SQL migration order (SQL editor of `piamamighqiielfztgic`; NOT `supabase db push`)

Run each file's full contents, in this order, one at a time, stopping on any error. All are additive, idempotent and touch only `pi_*` objects:

1. `20261221000000_pi_stage1_schema.sql`
2. `20261221000100_pi_stage2_engine.sql`
3. `20261221000400_pi_tick_vault.sql`
4. `20261221000500_pi_service_role_helper_grants.sql`
5. `20261221000600_pi_component_trusted_inputs.sql`
6. `20261221000700_pi_applicability_scoped_opportunity.sql`
7. `20261221000800_pi_staff_requires_role.sql`
8. `20261221000900_pi_preserve_classification.sql`

Do NOT run `..000200_pi_legacy_staging.sql` or `..000300_pi_sandbox_runner.sql`. Verification query afterwards: `select count(*) from pg_tables where schemaname='public' and tablename like 'pi\_%';` expects 32.

## 4. Backend deployment

a) Sandbox (now): `cd TGKErp && git pull && supabase functions deploy pi-research --project-ref jorrsiirfvvdovabdubh --no-verify-jwt`

b) Production, **[APPROVAL]**, only after sections 3 and 5 are done: `cd TGKErp && git checkout feature/parts-intelligence-center && git pull && supabase functions deploy pi-research --project-ref piamamighqiielfztgic --no-verify-jwt`
(`--no-verify-jwt` is required: the scheduler has no user session; the function checks its caller itself.)

How the function serves both callers: a request with header `x-pi-tick-secret` that matches the Vault secret is the scheduler. Otherwise it needs a signed-in user's `Authorization: Bearer` token whose user exists in `profiles` (403 otherwise). It only drains the queue; all write authority is enforced in Postgres by role and RLS.

## 5. Secrets (values never go in chat, files, commits or reports)

| Secret | Where | How |
|---|---|---|
| `ANTHROPIC_API_KEY` | Production Dashboard, Edge Functions, Secrets (or set `PI_ANTHROPIC_SECRET_NAME` to the name the existing `anthropic-proxy` already uses) | Jon |
| `pi_tick_secret` (at least 32 characters, random) | Production Vault, SQL editor: `select vault.create_secret('<value you generate>', 'pi_tick_secret');` | Jon. Generate locally, e.g. `openssl rand -hex 32` |

No function secret `PI_TICK_SECRET` is needed; the Vault value is checked in Postgres by `pi_tick_valid`.

## 6. Scheduler (production, **[APPROVAL]**, after the function is deployed and secrets exist)

Dashboard, Database, Extensions: enable `pg_cron`, `pg_net`, `supabase_vault` if not already on. Then in the SQL editor:

```sql
select cron.schedule('pi-research-tick', '* * * * *', $job$
  select net.http_post(
    url := 'https://piamamighqiielfztgic.supabase.co/functions/v1/pi-research',
    headers := jsonb_build_object('content-type','application/json',
      'x-pi-tick-secret', (select decrypted_secret from vault.decrypted_secrets where name='pi_tick_secret' order by created_at desc limit 1)),
    body := '{}'::jsonb, timeout_milliseconds := 120000);
$job$);
```
Check: `select * from cron.job_run_details order by start_time desc limit 5;` (identical to the sandbox job, which is running). The GitHub Actions fallback stays manual-only and refuses the production ref; leave it.

## 7. Frontend and backend merge steps (**[APPROVAL]** each)

Order: database (3), secrets (5), function (4b), scheduler (6), THEN the frontend. The page is harmless without the backend but would show empty or denied tables.

1. TGK (frontend): open a pull request `feature/parts-intelligence-center` into `main` in `TGKCommand/TGK` and merge it (trial merge is clean; includes `TGK_PartsIntel.html`, `index.html` v7.44, guard and tests). GitHub Pages publishes it; the tool opens from the Command Center sidebar and dashboard card "Parts Intelligence".
2. TGKErp (backend code): merge only after production is live and you have decided about the stray ERP change. Either accept it knowingly, or first restore the file on the branch: `git checkout origin/main -- index.html && git commit -m "Keep ERP index.html as on main"`. The merge then re-runs the deploy workflow (harmless re-deploy of the same pi-research and the three existing functions at their `main` versions).
3. Smoke test as admin: open PIC, confirm 7 sections load, start an Audi A8 D4 research job, watch it finish (`pi_jobs`, `cron.job_run_details`, function logs). As the temporary non-admin user: can read, cannot start or approve. Delete the temporary user.

## 8. Rollback

- Frontend: `git revert -m 1 <merge commit>` in TGK and push (PIC disappears from the sidebar, nothing else changes).
- Scheduler and worker: `select cron.unschedule('pi-research-tick');` then `supabase functions delete pi-research --project-ref piamamighqiielfztgic`.
- Database: run `supabase/pi-release/rollback_production.sql` (drops only `pi_*` objects and the Vault secret; research data in `pi_*` is lost; no existing table is altered).
- Secrets: delete `ANTHROPIC_API_KEY` if you added it only for PIC.

## 9. What needs your approval

Everything that changes production: the 8 migrations (3), both secrets (5), the production function deploy (4b), enabling extensions and the cron job (6), each merge (7), and the decision about the stray ERP `index.html` change (blocker 4). Also needed from you now, not production: the sandbox deploy command in 4a.

## 8. Legacy data import into production (**[APPROVAL]**, after section 3, before or after the frontend; independent of the scheduler)

Prerequisite: the sandbox run of `import_legacy_sandbox.sh` was reconciled and Jon has approved (see `PIC_LEGACY_RECONCILIATION_REPORT.md`).

In the PRODUCTION SQL editor, run the full contents of `supabase/pi-release/legacy_import.sql` (creates only `pi_legacy_*` functions; reads `workspace` with SELECT only), then:
```sql
select pi_legacy_import_workspace();
select pi_legacy_reconcile();
```
Expected (matches the replica proof): raw records 634 accounted for (SKUs 13, link dashboard 133, mapper 14 groups + 59 members, motor mounts 83 OE + 391 fit), `raw_payload_mismatches` 0, evidence/specs unchanged, every non-unverified count 0. A second run reports "already imported (identical content)". Rollback: `rollback_production.sql` removes the imported `pi_*` data with the rest of PIC; `workspace` is never written.
Files: `production_core_8.sql` (+ `.sha256` manifest) is the 8 core migrations in one paste; `scheduler_production.sql` is section 6.
