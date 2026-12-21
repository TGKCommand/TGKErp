# Parts Intelligence Center - production go-live readiness report

Prepared 2026-12-21. Production was inspected **read-only** (catalog and metadata SELECTs only). Nothing was merged, deployed, migrated or changed. No sandbox data was copied.

Commits: TGK UI `9a0fcb7`, TGKErp backend `50fe3e0`.

## Verdict
**Not releasable yet.** The code is ready for review, but (a) Phase 8 has never run live, because the sandbox `pi-research` is still v4 (`659e108`), and (b) the frontend is hard-wired to the sandbox and needs a production variant. Neither is large. The database side is clean and low risk.

---
## 1. Sandbox validation status
| Item | Status |
|---|---|
| Migration 700 applied in sandbox | Yes, verified |
| `pi-research` function with Phase 8 code | **Not deployed** (still v4, sha `18dccb9c...`) |
| Page retrieval, exact quote check, applicability, scoped opportunity, component-from-passage, competitor restrictions | Passed automated and mocked tests only. **Not proven live.** |
| Fresh A8 D4 and Q7 4M jobs | **Not run**, because the new code is not deployed. I will not claim live results from mocked tests. |
| Scoring gates (55 confidence, 3 independent verified prices) | Unchanged; verified by tests; live scoring untested |

**Deploy Phase 8 to the sandbox (Jon):**
```
cd TGKErp && git checkout feature/parts-intelligence-center && git pull
supabase functions deploy pi-research --project-ref jorrsiirfvvdovabdubh --no-verify-jwt
```
Then tell me and I will run fresh A8 D4 and Q7 4M jobs and check: pages actually fetched (`basis=full_page`), quotes found on the page, applicability per vehicle, Q7 results not leaking into A8, sensor-only rejected, TGK/Nemesis excluded, and opportunities not scored unless every gate passes. The sandbox has no outbound allowlist problem for the Edge runtime, but some retailers may return 403; those are recorded as inaccessible and never bypassed.

---
## 2. Production audit results (project `piamamighqiielfztgic`, ACTIVE_HEALTHY, Postgres 17)
| Area | Finding |
|---|---|
| Schema | 142 public tables. **0 `pi_*` tables, 0 `pi_*` functions, 0 `pi_*` enums.** No name conflicts. |
| Extensions | plpgsql, pgcrypto, uuid-ossp, pg_cron, pg_net, supabase_vault, pg_stat_statements. Everything the PIC needs is present. |
| Migration history | `list_migrations` is **empty**. Production is changed by hand or SQL editor, not by CLI migrations. See the warning in section 5. |
| Users | 6 auth users, 6 profiles, all `@tgkmotorsport.com`. Roles: 5 `admin`, 1 `super_user`. **There is no staff or non-admin user**, so staff read-only access cannot be tested with a real production account. |
| Profiles RLS | **Enabled** (the sandbox problem does not exist here). Policies: admin full access; all signed-in users can read all profiles; self-update with a `WITH CHECK` that blocks changing your own role; self-insert. |
| Role guard | `BEFORE UPDATE` trigger `profiles_guard_access` blocks non-admins changing role, app_access or nav_permissions. Role is also guarded by the policy. |
| Signup | Trigger `on_auth_user_created_profile` creates a profile with **NULL role** and nothing else. |
| Edge Functions | 44 existing, none named `pi-research`. An `anthropic-proxy` function exists (JWT required) but PIC calls Anthropic directly; I recommend not reusing it. |
| Cron | 14 existing jobs (ShipStation, ops, social). No `pi-` job. Vault holds one secret, `ops_service_key`; **no `pi_tick_secret`**. |
| What the PIC reads from existing data | Only `profiles` (via `pi_is_staff` / `pi_is_admin`). It does not read or write parts, sales, fitment, Shopify or ERP tables. |
| Command Center tool loading | `index.html` v7.43 already has the Parts Intelligence nav, card and `openPartsIntel()`, but it opens a relative URL with `noAuth:true` (sandbox sign-in). Group Ops opens by absolute URL with `noAuth:false`, receives `AUTH_TOKEN`, and uses the production URL. |

### Existing production security issues (not caused by the PIC; I changed nothing)
Supabase advisors report: **54 public tables with RLS disabled** (40 of them already have policies that do nothing because RLS is off, e.g. `assemblies`, `bom_items`, `audit_log`, `backups`, `dealers`, `parts`, `tickets`, `vendors`); `anon` has INSERT/UPDATE/DELETE grants on 108 tables, so on those 54 tables the anon key can read and write; 2 security-definer views; 52 security-definer functions executable by anon or signed-in users; leaked-password protection off. This is the larger risk to the business and is separate from the PIC. The PIC does not depend on or worsen it, but the PIC tables must not inherit those grants (see 3).

### Profiles RLS issue, conclusion
The sandbox `profiles` table had RLS off. **Production already has it on, with a role-change guard.** No change to production profiles policy is needed for the PIC. One residual point: `pi_is_staff()` means "has any profile row", so a newly self-registered user (NULL role) would get **read** access to PIC data if signups are open. Confirm in Supabase Auth settings that public signups are disabled (invite-only, via `invite-user`), or tighten `pi_is_staff()` to non-null roles in the PIC migration (additive, only affects PIC).

---
## 3. Exact production changes required
**A. Database (additive only), apply in this order, as explicit files, NOT `db push`:**
1. `20261221000000_pi_stage1_schema.sql` (tables, RLS, `pi_is_staff/admin`)
2. `20261221000100_pi_stage2_engine.sql`
3. `20261221000400_pi_tick_vault.sql`
4. `20261221000500_pi_service_role_helper_grants.sql`
5. `20261221000600_pi_component_trusted_inputs.sql`
6. `20261221000700_pi_applicability_scoped_opportunity.sql`

**Do NOT apply to production:** `...200_pi_legacy_staging.sql` (legacy import, forbidden) and `...300_pi_sandbox_runner.sql` (sandbox runner only). `20261012000000_erp_v2377.sql` is an ERP migration unrelated to the PIC.

Optional hardening migration (new, not yet written): make `pi_is_staff()` require a non-null role.

**B. Grants:** the PIC migrations revoke from anon and public and grant to authenticated/service_role. After applying, verify `anon` has no privilege on any `pi_*` table or function (checklist item).

**C. Edge Function:** deploy `pi-research` to production (new function). It uses `--no-verify-jwt`, with its own scheduler-secret check.

**D. Secrets:**
- `ANTHROPIC_API_KEY` (function secret). **Jon creates this himself in the Supabase dashboard or CLI. Never paste it into chat.** Prefer a separate key with a spend limit for PIC.
- `SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` are injected by Supabase automatically.
- `pi_tick_secret` in Vault (32+ characters), created by Jon in the SQL editor. Never typed into chat.
- Optional: `PI_MODEL`.

**E. Scheduler:** one pg_cron job calling the function (template: `supabase/pi-scheduler/schedule.sql.template`), added last, after the function works.

**F. Frontend (TGK repo), new commit on the branch:**
- `TGK_PartsIntel.html`: replace `SANDBOX_REF`/`SB_URL`/`SB_KEY` with production `piamamighqiielfztgic` and the production publishable key (fetch it with the key tool when ready; publishable is safe in the file).
- Remove the sandbox sign-in; accept `AUTH_TOKEN` from the Command Center the way Group Ops does (validate `source==='TGK_CC'`, accept only a token whose `ref` is the production ref).
- Remove the orange SANDBOX bar and the "(sandbox)" card text; header says nothing about sandbox.
- `index.html`: absolute URL `https://command.tgkmotorsport.com/TGK_PartsIntel.html`, `noAuth:false`, version bump, card subtitle without "(sandbox)". Keep the existing nav entries. **Do not overwrite `index.html` with the copy uploaded to the TGKErp repo.**
- Update `tools/pic/check_pic_safety.sh` so the guard flips: fail if `jorrsiirfvvdovabdubh` appears in the production build, and fail if any key other than the publishable one appears.
- Re-run the 45 browser checks against a production fixture.
- Role display: admins (admin/super_user) can start research and verify; non-admin signed-in users read only. No production account exists to test the non-admin role, so test with a temporary invited user created by Jon, then remove it.

---
## 4. Security issues and blockers
| # | Item | Severity | Blocks release? |
|---|---|---|---|
| 1 | Phase 8 backend never run live | High | **Yes** (validate in sandbox first) |
| 2 | Frontend hard-wired to sandbox, uses its own sign-in | High | **Yes** (needs production variant) |
| 3 | Anthropic key and `pi_tick_secret` do not exist in production | Medium | Yes, but only Jon can add them |
| 4 | No non-admin user to test staff read-only | Medium | Yes for acceptance; create a temporary test user |
| 5 | `pi_is_staff()` is true for any profile; signups may be open | Medium | Confirm signup is disabled, or harden the function |
| 6 | Production has no migration history | Medium | Not a blocker, but do not use `supabase db push` (would try to replay the ERP migration) |
| 7 | 54 production tables with RLS off, anon write grants on 108 tables | **High, pre-existing, unrelated to the PIC** | No, but it should be fixed separately and soon |
| 8 | Hostname-only SSRF check in the page fetcher (no DNS resolution available in the runtime) | Low | No |
| 9 | Population input not enterable at job start | Low | No; opportunities will say "missing" |

## 5. Deployment commands, in order (Jon runs these; nothing was run by me)
Prerequisite: items 1 and 2 of section 4 are done and reviewed.
```
# 0. Backup first (Dashboard > Database > Backups: take a manual backup, or:)
supabase db dump --project-ref piamamighqiielfztgic -f pre_pic_backup.sql

# 1. Migrations: run each file in the SQL editor of production, in this order, checking for errors between each.
#    (Do NOT run "supabase db push": production has no migration history and it would replay unrelated migrations.)
#    20261221000000, 20261221000100, 20261221000400, 20261221000500, 20261221000600, 20261221000700

# 2. Secrets (Jon, in his own terminal)
supabase secrets set ANTHROPIC_API_KEY=<your key> --project-ref piamamighqiielfztgic
#    In the SQL editor: select vault.create_secret('<32+ random chars>', 'pi_tick_secret');

# 3. Function
git pull
supabase functions deploy pi-research --project-ref piamamighqiielfztgic --no-verify-jwt

# 4. Smoke test as admin in the UI (checklist below), THEN add the pg_cron job from schedule.sql.template

# 5. Frontend: merge the production UI PR into TGK main, GitHub Pages deploys.
```

## 6. Rollback plan
- **Frontend:** revert the TGK merge commit (the previous Command Center works unchanged; the PIC card simply disappears or fails to load).
- **Scheduler:** `select cron.unschedule('<pi job name>');`
- **Function:** `supabase functions delete pi-research --project-ref piamamighqiielfztgic`
- **Secrets:** `supabase secrets unset ANTHROPIC_API_KEY`; delete the vault secret `pi_tick_secret`.
- **Database:** all changes are additive and touch only `pi_*` objects. Rollback is `drop table/function/type ... pi_*` (a drop script will be prepared and reviewed before use). Nothing in existing tables is altered, so no data restore is needed unless something outside the PIC was changed; the pre-release backup covers that.

---
## 7. Release acceptance checklist
**Access**
- [ ] Admin (jon): can open Parts Intelligence from the Command Center and starts a research job.
- [ ] Super user: same as admin.
- [ ] Temporary non-admin user: can read, cannot start jobs or verify (write attempts affect 0 rows or are denied).
- [ ] Signed-out / anon request to any `pi_*` table or RPC: denied.
- [ ] A token from the sandbox project is refused by the tool.
- [ ] `anon` has no grants on any `pi_*` object (catalog query).
- [ ] Production profiles policies identical before and after (catalog diff).

**Function**
- [ ] Vehicle search by make, model, generation, year; selecting a vehicle filters every tab.
- [ ] Parts database: detail shows classification, designation, status, confidence; unknown and unverified never shown as confirmed.
- [ ] Evidence drill-down: source URL, page title, quote, basis, retrieved time.
- [ ] Research job creation, progress monitoring, completion; one A8 D4 and one Q7 4M job; no leakage between them.
- [ ] Cross-reference: four states, no interchangeability claim without evidence.
- [ ] Competitor intelligence: link rods separate from sensor assemblies; TGK and Nemesis excluded.
- [ ] Opportunity: no score unless confidence >= 55 and 3 independent verified prices; missing requirements listed.

**Platform**
- [ ] Desktop and mobile (390 px) layout in the actual production Command Center frame.
- [ ] Looks like Group Ops and Fitment; no sandbox banner or text anywhere.
- [ ] Network log shows only the production Supabase host; no `jorrsiirfvvdovabdubh` string in the shipped files.
- [ ] No secret in the repo, logs or browser (key scan).
- [ ] Existing tools (ERP, Group Ops, Fitment, Support, cron jobs) unaffected after migration.

---
## What can go now vs what must be fixed first
**Can be done immediately (no production risk):** Jon deploys Phase 8 to the sandbox; I run the fresh A8/Q7 validation; I build the production frontend variant on the branch (no deploy); I write the optional `pi_is_staff` hardening and the rollback drop script; Jon confirms Auth signup settings and prepares a temporary test user.

**Must be fixed first:** Phase 8 live validation (blocker 1), production frontend variant (blocker 2), secrets (3), non-admin test user (4). Production migration and function deploy only after these.

**Separate, urgent, outside the PIC:** the 54 production tables with RLS off and anon write grants.
