# PIC Legacy Import: Reconciliation Report (Phase 10)

**Status: importer built and proven on a production-equivalent replica. Sandbox data run is pending one command from Jon (credentials stay local).**
Nothing in production was touched. `workspace` was only ever read.

## 1. What was proven, and where

| Environment | State |
|---|---|
| Local replica (production-equivalent: the 8 core migrations + `workspace` + the real 4 legacy rows) | Full import run, reconciled, re-run, seeded-data test: all passed |
| Automated test suite (`run_tests.sh`) | ALL PASSED (330 checks), including the new importer tests (`60_legacy_import_tests.sql`, labelled fixture data) |
| Sandbox `jorrsiirfvvdovabdubh` | Importer functions + empty `workspace` table installed; empty-source run is a safe no-op (no batches, no rows). Real data NOT loaded yet |
| Production `piamamighqiielfztgic` | Untouched |

The sandbox is not loaded because it needs Jon's local export and sandbox service key, which must not pass through chat.

## 2. Source vs imported (real data, replica run)

| Source | Source records | Imported | Needs review | Conflict | Duplicate | Raw preserved |
|---|---|---|---|---|---|---|
| `tgk_skus_v1` | 13 | 13 | 0 | 0 | 0 | 13 |
| `tgk_llv_v1` | 133 | 36 | 97 | 0 | 0 | 133 |
| `tgk_mapper_v2` | 14 groups (59 members) | 14 | 0 | 0 | 0 | 14 (59 members inside) |
| `tgk_mm_v1` | 83 OE + 391 fit = 474 | 439 | 0 | 32 | 3 | 474 |
| **Total** | **634** | | | | | **634 (all accounted for)** |

Raw payload mismatches (stored JSON vs source element): **0**. Original IDs/keys kept as `legacy_id` (`idx:<n>`, SKU id, `group:<id>`, `idx:oe.<n>`, `idx:fit.<n>`); each source's md5, updated_at and byte size are kept on its import batch.

## 3. Normalized rows created

489 vehicles, 135 part numbers, 568 vehicle-part links, 72 products (13 SKUs + 59 mapper members), 40 applications, 166 cross-references.

## 4. Exceptions and reasons

- **97 LLV records: "no sensor part number"**. Vehicle row and raw record kept; no link can exist without a number. Not invented.
- **32 MM OE records: conflict**. 16 OE numbers each appear on rows with different content. All raw rows kept, description left blank on the part number.
- **3 MM fit records: duplicate** (same vehicle and OE number twice).
- Headlight records: excluded from ride-height data and flagged (ride-height vs headlight distinction preserved; TGK-LL and TGK-LL-ADJ01 constraint intact).

## 5. Verification that nothing became verified

Evidence 0 -> 0, component specs 0, sources unchanged. Non-unverified links / applications / cross-references: **0**. All imported links are `unverified`, component `unknown`, applicability `ambiguous`; alternate numbers are `insufficient_evidence` at confidence 0. `workspace` md5 identical before and after.

## 6. Idempotency and not overwriting stronger data

Re-run: all four sources report "already imported (identical content)", state identical. A changed source is re-imported without updating existing rows. Seeded test: a verified OEM-doc link with evidence on a matching vehicle/part was byte-identical after import; vehicle and part number reused; no duplicate link.

## 7. Known gaps and deliberate deviations (documented, not blockers)

1. **SKU-to-ERP mapping: 0 of 13 legacy SKUs exist in ERP `parts`** (ERP uses a different TGK-LL numbering). Left as a manual mapping; nothing guessed.
2. **Dimensions and lengths stay in the raw payload and product notes, not `pi_component_specs`**, because specs require an evidence row and legacy claims must not create evidence.
3. **Mapper groups are encoded as products with the group named in notes**, not as `pi_crossrefs` (groups hold product names, not part numbers).
4. LLV `crossSku` meaning is undefined in the source; recorded as an unverified application with that caveat.

## 8. Exact next action for Jon (Codespaces, TGKErp repo root, branch `feature/parts-intelligence-center`, after `git pull`)

```bash
bash supabase/pi-sandbox/export_legacy.sh ~/tgk_exports
bash supabase/pi-sandbox/import_legacy_sandbox.sh ~/tgk_exports/workspace_export.json
```
The first prompts (hidden) for the production connection string and exports only the four rows, read-only. The second refuses production, prompts (hidden) for the sandbox service key, imports, and writes a counts-only `legacy_import_summary.json`. Share that summary: it should match section 2 exactly (634 accounted for, 0 mismatches, 0 non-unverified).

## 9. Release materials (prepared, not executed)

In `supabase/pi-release/`: `production_core_8.sql` + `production_core_8.sha256`, `scheduler_production.sql`, `legacy_import.sql`, `rollback_production.sql`. `PIC_GOLIVE_CHECKLIST.md` covers secrets, function deploy, scheduler, frontend merge, staff permission test, and a new section 8 for the production legacy import. Backend-merge hazards (auto-deploy workflow; stray ERP `index.html` v23.232) remain documented there.
