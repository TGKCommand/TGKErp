# Parts Intelligence Center - Phase 8 report

Branch `feature/parts-intelligence-center` (not merged, not deployed). Sandbox `jorrsiirfvvdovabdubh` only.

## 1. Commits
| Repo | Commit | Notes |
|---|---|---|
| TGKErp (backend) | `50fe3e0` | on top of your web upload `7539231` |
| TGK (UI) | `9a0fcb7` | previous UI commit `0ba688e` |

## 2. Files
**TGKErp:** new `supabase/functions/pi-research/pagefetch.ts`, `applicability.ts`, migration `20261221000700_pi_applicability_scoped_opportunity.sql`, `tests/pi/engine/phase8.test.ts`. Modified `anthropic.ts`, `types.ts`, `index.ts`, `steps.ts`, `opportunity.ts`, tests (`component_gate`, `engine`, `helpers`), `run_tests.sh`.

**TGK:** `TGK_PartsIntel.html` (v0.3.0), new `tools/pic/test_pic_phase8.py`. Removed the stale `tools/pic/test_partsintel.py`. `index.html` untouched.

## 3. Database changes (migration 700, additive and idempotent)
- `pi_vehicle_parts.applicability` (default `ambiguous`).
- `pi_competitor_products`: nullable `component`, `applicability`, `evidence_id`, `basis`.
- `pi_appl_rank()`; replaced `pi_ingest_vehicle_part`, `pi_ingest_competitor`, `pi_opportunity_inputs` (now scoped by `vehicle_id`; competitors count only if `link_rod`; verified price needs a fetched page).
- **Applied to the sandbox.** No rows deleted. All 14 existing vehicle parts read `ambiguous`, all 9 competitor rows have NULL component, so nothing is shown as confirmed.
- Not touched: production, the 55 threshold, the 3-site rule.

## 4. Screenshots
Attached. REAL = actual sandbox rows. MOCK = rows shaped like post-deploy backend output (not in the database).
- p8_01 vehicle detail Q7 (REAL), p8_03 cross-reference (REAL), p8_04 opportunity "not scored" with missing list (REAL)
- p8_05 evidence drill-down (MOCK), p8_06 cross-reference states and comparison (MOCK), p8_07 competitor drawer (MOCK), p8_08 opportunity pipeline (MOCK), p8_m_vehicles mobile 390px

## 5. Tests
**Automated, mocked (not live):**
- Postgres SQL suites: pass.
- Engine tests: 100/100 pass (21 new: page fetch/SSRF/robots, 403 never bypassed, exact-quote on page, applicability incl. Cayenne/Q7/Q8, project isolation A8 vs Q7, competitor restriction, TGK/Nemesis exclusion).
- `deno check`, Deno tests, `check_repo_safety.sh`, `check_pic_safety.sh`: pass.
- Browser (Playwright) `test_pic_phase8.py`: **45/45 pass**, twice. Covers vehicle selection and filtering, search by make/model/year, part drawers, evidence drill-down, cross-reference four states, competitor filters, applicability, opportunity restrictions, staff vs admin view, 403 state, XSS escaping, mobile, only the sandbox host contacted.

**Failed during development, fixed:** engine gate fixtures, a short-piece quote bypass in `passageOnPage`, comma-list model detection, 6 UI test mismatches. None outstanding.

## 6. Live sandbox operations
- Migration 700 applied and verified (above).
- `pi_opportunity_inputs({vehicle_id})`: A8 D4 gives 1 vehicle / 3 parts / 0 competitors; Q7 4M gives 1 vehicle / 11 parts / 0 competitors. Scoping works live.
- Earlier role-switch tests (rolled back): anon denied; staff read-only and cannot verify; admin recognised.
- **Not done live:** the new `pi-research` code has not run, because deploying is yours. A8/Q7 re-run with page retrieval is unproven until you run:
  `git pull && supabase functions deploy pi-research --project-ref jorrsiirfvvdovabdubh --no-verify-jwt`

## 7. Limitations
- No live browser sign-in from this workspace (network blocks supabase.co; no password), so the UI was tested against the real sandbox row data replayed locally, not live requests. Not seen inside the real Command Center frame.
- Current sandbox data is unverified/unknown only, so the UI honestly shows "not established", "not scored" until the deployed engine produces confirmed rows.
- Population is not enterable at job start, so opportunities report it missing.
- SSRF check is hostname-based (no DNS resolution in the edge runtime).
- `profiles` table has RLS off (fix before production).
- Existing evidence reuse keeps the higher stored confidence (pre-existing behaviour).
