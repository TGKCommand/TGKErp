# Parts Intelligence Center - Phase 8 live validation (sandbox only)

Sandbox `jorrsiirfvvdovabdubh`. Production was not touched. No legacy data imported. No mocks: every result below was read from the sandbox database after the deployed function ran.

## Verdict
**The jobs completed and every safety gate held, but the live run proved very little about the positive path. Not production-ready.**
Nearly every retailer page was refused (robots.txt or HTTP 403), so no part, price or fit could be verified against a fetched page. The engine did the right thing and stored nothing as confirmed. No score, no verified price, no confirmed fit and no cross-reference upgrade could be produced or tested live.

## 1. Which function ran
- Sandbox `pi-research` is **version 5** (v4 before). I downloaded the deployed source and compared all 12 files with repo commit `50fe3e0`: identical except a trailing blank line in each file. So the deployed code is Phase 8.
- Proof it was the invoked code: the stored step outputs contain fields only Phase 8 writes (`evidence_basis`, `pages_checked`, `applicability`, `rejected_detail`, `url_only_confidence_cap`), and the jobs were run by the existing every-minute `pi-research-tick` cron job.
- `pi_start_research` always creates a new project, so I did not reuse the old project IDs. I started two new full-depth projects with `parent_project_id` set to your IDs, same inputs as Phase 6. The Phase 6 projects and their data are untouched, which is what lets us compare.

## 2. Jobs
| | Audi A8 D4 | Audi Q7 4M |
|---|---|---|
| Parent (Phase 6) project | `f7930e93-e850-4f84-a262-4fe55867cbb5` | `71c80727-b4d7-474d-a07b-f0f638b952b6` |
| New project | `9bc7c08e-37b2-45dd-b5c9-e4fe69f0e476` | `4831c1c4-aaf9-449d-98d2-849ae5b01802` |
| New job | `369cef0b-204d-4dcd-b63c-6723a6abefd3` | `f9252b98-f717-43c3-8a66-b8a497291286` |
| Status | **completed**, 6/6 steps, no errors, 1 attempt each | **completed**, 6/6 steps, no errors, 1 attempt each |
| plan / oem_search / competitor_search / crossref / opportunity / report | completed / unverified / unverified / no_results / unverified / completed | same |

Each job ran in a few minutes; neither had an error, retry or search error.

## 3. Page retrieval and exact-quote verification (the new Phase 8 behaviour)
| Pages the engine tried to fetch | A8 | Q7 |
|---|---|---|
| OEM step | 4: all refused (aerosus.com x2 and go-parts.com: robots.txt / 403; miessler-automotive.com: 403) | 4: all refused (go-parts.com x2, audi.oempartsonline.com: 403; ebay.com: robots.txt) |
| Competitor step | 11: all refused (ebay.com/.ca/.co.uk, ecstuning.com 403, blackmoon, meganracing, suspensionsuperstore: robots.txt); one skipped by the 10-page budget | 9: 8 refused (racingline.com, bmptuning, springrates, suspensionsuperstore, switchsuspension, modeautoconcepts, ebay: robots.txt), **1 fetched** |
| Verified against a fetched page (`full_page`) | **0** | **0** |

- Refusals were recorded as `inaccessible` and **never bypassed** (no retry, no alternate route).
- The one page that was fetched (034motorsport.com, HTTP 200, title "Billet Aluminum Adjustable Lowering Link Kit, Audi B9/B9.5 SQ5, C8 A6/S6/RS6, C8 A7/S7/RS7, 4M Audi Q7/SQ7 ...") did **not** contain the model's quote, so the finding was marked `page_mismatch` and stored with no price and no fitment link. That is the exact-quote gate working as designed. It also shows the model's quotes are stitched from search snippets, which is why retrieval matters.
- Evidence rows for the new projects: A8 13, Q7 12. Rows verified on a page: **0**.

## 4. Parts discovered and component classification
New evidence added 3 part rows (the rest of the numbers matched existing part rows, which keep their stronger or earlier evidence).

| Vehicle | Part number | Position | Component | Applicability | Status / confidence | Basis | Source and exact quote (from the search result, not page-verified) |
|---|---|---|---|---|---|---|---|
| A8 D4 | 1T0907503 | rear | unknown | ambiguous | unverified / 30 | url_only | go-parts.com/garage/suspension-ride-height-sensor-audi-a8-audi-s8-audi-a7-2010-2018 - "Rear (Alternative) \| 1T0907503 \| This is a wider VW/Audi group part number that may also be found on the rear. Always prioritize matching your original number." |
| A8 D4 | 4H0941285H | front_left | unknown | ambiguous | unverified / 30 | url_only | same URL - "OEM Part Numbers: 4H0941285G 4H0941285H 4H0941286G 4H0907503 1T0907503" |
| Q7 4M | 4M0941309K | rear_left | unknown | ambiguous | unverified / 30 | url_only | go-parts.com/garage/steering-damper-audi-rs5-audi-a4-audi-a5-2017-2025 - "4M0-941-309-K is listed for the rear left on a Q7." (the URL is a steering-damper page for RS5/A4/A5, which is suspicious; it is held at 30 and not trusted) |

Totals now: A8 has 5 part rows (1 `sensor_with_link`, 4 `unknown`); Q7 has 12 (all `unknown`). **0 `link_rod`. 0 confirmed fit. 0 verified.**

Rejections with traceable reasons (stored in the step output, not as rows):
- A8: 4H0941285G front-left on aerosus.com - "source_url did not appear in the search results"; 4H0941286G front-right - "headlight / lighting leveling page, not a ride-height link" (TGK-LL vs TGK-LL-ADJ01 distinction held); 4H0907503 - "sensor only, not a lowering-link application".
- Q7: 4M0941310H (go-parts.com) and a Q7 4M lowering-link set (ebay.com/itm/310793070323) - "source_url did not appear in the search results"; one ebay quote - "part number missing or not present in the quote".

## 5. Vehicle applicability
`confirmed` 0, `family_only` 0, `ambiguous` all. Applicability can only be confirmed from a fetched page that names the target model with its chassis code or overlapping years next to the part number; with no fetched page there was nothing to confirm. Results scoped per project: the A8 project's parts are all A8, the Q7 project's are all Q7 (no cross-vehicle leakage).

## 6. Competitor products
A8 11 and Q7 9 competitor rows were written; all stored **restricted**: component `unknown`, applicability `ambiguous`, **no price**, no dimensions, **no fitment link** (0 competitor-vehicle applications). 9 prices that appeared in snippets were dropped (7 A8, 2 Q7) because no fetched page backed them. Verified prices: **0**. TGK/Nemesis exclusions: 0 matched (none appeared).

| Domain | Rows | | Domain | Rows |
|---|---|---|---|---|
| ebay.com / .ca / .co.uk | 8 | | suspensionsuperstore.com | 2 |
| ecstuning.com | 2 | | meganracing.com, racingline.com, bmptuning.com, modeautoconcepts.com, springrates.com, switchsuspension.com, 034motorsport.com | 1 each |

Names and part numbers seen (all unverified), e.g. ECS 012740LA01/LA02, Megan Racing MRC-BM-0401, KKIAIR 198900, RacingLine VWR436001, 034 Motorsport 034-401-Z072, Switch Suspension EDMAUDIQ70716. Full list with URLs and quotes is in the database (`pi_competitor_products`, project evidence).

## 7. Cross-reference
Step result for both jobs: **no_results** ("no parts were found to cross-reference"), because no part is classified or applicable. The 3 cross-references from Phase 6 remain unchanged: all `insufficient_evidence`, unverified. Nothing was upgraded.

## 8. Opportunity scoring
Scores generated: **0**. Stored opportunities: **0**. Both jobs: `groups 0`, `vehiclesWithParts 0`, `withheld_groups 0`.
Why: scoring needs a vehicle with confirmed-applicable link-rod parts, at least 3 verified prices from 3 independent external sites, evidence confidence >= 55, and the supplied reference price, complexity and population. Missing now: confirmed applicability, link_rod classification, all verified prices (0 of 3), reference price, complexity, population. The 55 threshold and the 3-site rule were not touched.

## 9. Comparison with Phase 6
| | Phase 6 | Phase 8 live |
|---|---|---|
| A8 parts | 3 `sensor_with_link` (search-snippet basis) | 1 `sensor_with_link`, 4 `unknown` |
| Q7 parts | 11 `unknown` | 12 `unknown` |
| Page retrieval | none (snippets only) | attempted on 28 pages; 1 fetched, 27 refused or skipped |
| Quote verification | model quote vs snippet | quote must be on the fetched page; 0 verified, 1 mismatch caught |
| Applicability | not tracked | tracked; all ambiguous |
| Competitor rows with a price | 0 | 0 (9 snippet prices dropped by rule) |
| Fit links to vehicles | 0 | 0 |
| Cross-references | 3 insufficient | unchanged |
| Opportunities | 0 | 0, reasons recorded |

Net: Phase 8 is **stricter and more honest**, not more productive. The headline numbers are the same or lower. The Phase 6 results were weaker evidence than they looked, and Phase 8 says so.

## 10. Findings and remaining blockers
1. **The positive path is unproven live.** No retailer page we need allows automated reading, so nothing reached `link_rod`, `confirmed`, verified price, cross-reference or scoring. Options (your decision): use the sources the engine is allowed to read (audi.com, parts.audiusa.com, manufacturer product pages), obtain permission or a data feed from the retailers, or have a person confirm pages. We should not bypass robots.txt or 403 refusals.
2. **Downgrade by re-ingest (design issue).** When a later run classifies a part as `unknown` and the stored row says `sensor_with_link`, the merge turns it into `unknown` (2 A8 rows were downgraded this way: 4H0941309C and 4H0941310C). It is conservative and consistent with the new rule (positive classes need a fetched page), but a run with *less* information overwrites a classified row, which conflicts with "do not silently overwrite". Recommended fix: treat `unknown` from a run with no fetched page as "no information" and keep the earlier value, marked unverified. I have not changed anything; this needs your decision.
3. **Misleading step message.** The cross-reference step says "no parts were found" when parts exist but none is classified. Cosmetic; should say "no classified, applicable parts".
4. **Model quotes assembled from snippets.** The 034 Motorsport quote was not on its page (page_mismatch), and the 4M0941309K source URL does not look Q7-related. Retrieval gating caught both. Keep the gate.
5. **Not tested live:** the UI against the new rows (only fixture-tested), staff vs admin through the database, and the Phase 9 production frontend.
6. **Production readiness: no.** Beyond the above, the production steps in the go-live report are still open (migrations 0-800, secrets, function deploy, non-admin test user).

## What I did to the sandbox
Created 2 projects and 2 jobs through the normal start function, as the admin user. The workers then wrote evidence, parts, competitors, step outputs and coverage rows. No deletes, no schema changes, no changes to the old projects, no production access.
