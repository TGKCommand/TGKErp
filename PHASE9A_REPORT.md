# PIC Phase 9A: Evidence preservation and source retrieval

Branch `feature/parts-intelligence-center` (TGKErp). Sandbox and local only. Nothing deployed, merged or migrated anywhere. Production untouched.

## Fixes

1. **Classification downgrade (root cause fixed).** `pi_ingest_vehicle_part` and `pi_ingest_competitor` set `component = 'unknown'` whenever a new value differed from the stored one. A snippet-only `unknown` therefore overwrote `sensor_with_link` / `link_rod`.
   - An `unknown` never overwrites an existing classified value (vehicle parts and competitors). The classification, its evidence pointer and basis stay.
   - A new `unknown` is never promoted by a merge, and an `unknown` row is never auto-promoted by a later classified observation. The ingest result reports `preserved_classification` / `promotion_withheld`, and the step summaries count them.
   - Two different positive classes still collapse to `unknown` (nothing is silently picked).
2. **Evidence history (second root cause found while testing).** `pi_ingest_evidence` reused the row for the same source and claim and replaced its `extracted` data, so a later snippet-only run rewrote an earlier `full_page` record. A differing verification class is now stored as its own row (claim suffixed ` [unverified observation]` / ` [verified page]`, because the unique index is source+claim). Verified rows are never rewritten or deleted.
3. **Source retrieval.**
   - New step `oem_official`, first in the plan (optional, so a failure never blocks the run). The search tool itself is restricted to `audi.com`, `audiusa.com` (includes `parts.audiusa.com`) and `volkswagen.com`. The general `oem_search` still runs afterwards.
   - Prompts now prefer official Audi/VW sources and manufacturer product pages with specifications, and treat marketplaces as low priority.
   - robots.txt, 403 and authentication are still never bypassed.
   - Every finding now carries a tier: discovered (search result), URL-only, page fetched, quote-verified (`evidence_tiers` in step output; `tier` helpers in `anthropic.ts`). Only `full_page` is quote-verified. Prices and fitment from snippets are still dropped.
4. **Source relevance.** New `relevance.ts`, applied to OEM and competitor findings in the lowering-link category.
   - Rejects pages whose URL or title is about an unrelated product (steering damper, brakes, ...) with no ride-height/link wording.
   - Rejects URLs naming other vehicles when neither URL nor quote names the target model (A8 → S8/RS8, Q7 → SQ7/RSQ7, chassis codes honoured).
   - Rejections appear in `rejected_detail` as `irrelevant source: <reason>`.
   - The go-parts.com steering-damper (RS5/A4/A5) page that supplied Q7 part 4M0941309K is rejected with the reason "the source page is about steering/damper, not ride-height sensors or links".
5. **Cross-reference message.** When parts are stored but none are classified, the step reports exactly `No classified, applicable parts available for cross-reference.` (with `stored_parts`). "No parts were found" is used only when the vehicle has no parts at all. The step also picks up classified parts stored by earlier runs.

## Files changed

Modified: `supabase/functions/pi-research/{anthropic.ts, categories.ts, steps.ts, types.ts}`, `supabase/tests/pi/{run_tests.sh, engine/helpers.ts}`.
New: `supabase/functions/pi-research/relevance.ts`, `supabase/migrations/20261221000900_pi_preserve_classification.sql`, `supabase/tests/pi/50_preserve_tests.sql`, `supabase/tests/pi/engine/phase9a.test.ts`, `PHASE9A_REPORT.md`, `PHASE8_LIVE_VALIDATION.md` (earlier report, previously uncommitted).

**Migration 900 is a schema change in the sense of replacing three SQL functions** (`pi_ingest_vehicle_part`, `pi_ingest_competitor`, `pi_ingest_evidence`). No tables, columns or indexes change. It is additive and idempotent. Justification: the merge rules live inside these functions, so the engine cannot enforce them atomically.

Test-only change: the test config sets `officialSearch: false` so the older tests keep their one-OEM-search assumption. Production defaults to on.

## Tests

Full `run_tests.sh`: schema, queue, ingest, staff-role and new Phase 9A SQL suites pass. Engine suite 110/110 (was 100; 10 new). `deno check`, Deno tests and the repo safety check pass.

New coverage: classification preservation (vehicle parts and competitors), evidence history preservation (original rows, pointer, quote, confidence), no false promotion, no false price verification and no false fitment link from snippets, source relevance (rejected and accepted cases, plus integrated rejection creating no part, evidence or link), exact cross-reference message, official-source restriction reaching the search request, and tier counting.

## Still blocked / not proven

- **The positive research path is NOT proven.** Phase 8 found that the retail sites refuse automated access. This phase adds official sources first, but no live run has been made, so it is not known whether audi.com / parts.audiusa.com pages are fetchable or contain the part data.
- To take effect in the sandbox: apply migration 900 to the sandbox and redeploy `pi-research` (Jon's CLI step). Neither was done. Not applied to production.
- Rule 1 of the relevance check is a vocabulary heuristic. Unusual page slugs can slip through or be rejected wrongly; it is conservative, reports its reason and never promotes anything.
- Promotion of an `unknown` part still needs a deliberate action (for example a verified fetched page on a new run); there is no automatic path.
