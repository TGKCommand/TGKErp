# PIC Legacy Data Migration: Inventory, Mapping and Release Plan

Status: **inventory and mapping design complete; importer build and sandbox reconciliation NOT yet done** (reason in section 5). Production was read with `select` only (structure, counts, aggregates; no cost, price or vendor column read). Nothing in production or sandbox was changed.

## 1. What existing data is available

All four sources are single rows in production `workspace` (columns `id`, `data` jsonb, `updated_at`). Note: `EXPORT_SPEC.md` and `local_import.sh` assume columns `key`/`value`; the real names are `id`/`data`, so the spec's export query fails as written and must be corrected before Jon uses it.

| Source (`workspace.id`) | Shape | Records | Last updated |
|---|---|---|---|
| `tgk_llv_v1` Lowering Link Dashboard | array of vehicle rows | **133** | 2026-08-03 |
| `tgk_skus_v1` SKU database | array | **13** | 2026-06-18 |
| `tgk_mapper_v2` CrossRef / Link Group Mapper | `{groups, inbox, nextId}` | **14 groups, 59 member items**; inbox empty | 2026-05-04 |
| `tgk_mm_v1` Motor Mount Dashboard | `{oe, fit}` | **83 OE part rows, 391 fitment rows** | 2026-07-09 |
| Total | | **634 top-level records** (+59 mapper members) | |

No existing PIC data in sandbox or production holds any of this yet (sandbox `pi_import_batches` is empty).

### Lowering links (133)
- **No `id` field on any record**: original identity must be the array position (`llv:<n>`), kept verbatim.
- 28 makes, 109 distinct models, 120 distinct chassis strings, all year ranges valid (none reversed or zero). No exact or vehicle-key duplicates.
- Sensor part number present on only **36 of 133** records (27 distinct; 7 numbers shared by several records). **35 of those contain several numbers in one string** (separators like comma, slash, "or"), so they must be split before use.
- Position is blank on **102** (77%); otherwise "Front & Rear" 24, "Rear Only" 5, "Front Only" 1, "All Corners" 1. **No left/right anywhere** in this source.
- Dimensions: front length on 26 records, rear on 25; a dimension source is stated on only 26.
- Self-rated confidence (not evidence): Medium 51, High 45, Low 37. Notes are filled on all 133. Product and listing URLs: none.
- TGK link: 25 records name one of 10 SKUs (TGK-LL-01..10), all present in the SKU list; 16 name a cross SKU (3 distinct). No headlight (ADJ) SKU referenced.
- Business-opportunity fields (status, priority, market size, difficulty) exist; no prices.

### SKU list (13)
- 13 unique ids, no notes, 3 are "billet" variants (B01-B03) of TGK-LL-01/02/03; those 3 are not referenced by any lowering-link row.
- **None of the 13 ids exist in the ERP `parts` table.** ERP has 10 ride-height parts (TGK-LL-0004..0007, RHD, LHD, INS-C7, INS-SQ5, INS-TESLA, BOX), a different numbering scheme, and 0 headlight (TGK-LL-ADJ) rows. Legacy SKU to ERP product cannot be matched automatically.

### Mapper (14 groups, 59 members)
- Members are TGK product names ("... EVOLUTION LOWERING LINKS") with numeric ids; all 59 names distinct, none in more than one group. Group names are length descriptions ("2 medium 2 short"). No part numbers, vehicles, notes or images.
- Vehicle applicability exists only inside product names.

### Motor mounts (83 OE rows, 391 fitments)
- 83 rows but only **67 distinct normalized OE numbers**: 16 numbers appear on several rows, **all 16 with differing content** (conflicts, not copies).
- Sides: Driver 39, Passenger 39, Both 2, Transmission 1, Unknown 2. Status: Research 80, Ready for Launch 3. 82 rows carry supersession-type fields; 4 have a set id; 3 have a TGK reference.
- Fitments: Audi 352, Porsche 27, VW 7, Lamborghini 3, Bentley 2; 56 models; all years valid; **0 orphan OE references**; 3 duplicate fitment rows.
- Provenance on fitments: source blank on 99; parts.audiusa.com 27; oempartsonline/amazon/ebay/"aftermarket listing" and 17 "platform inference". AI confidence: High 265, Medium 101, Low 20, blank 5; reason text on 356. **All of this is claim-level information, not page-verified evidence.**

## 2. How much can migrate

| Layer | Content | Expected result |
|---|---|---|
| A. Raw preservation | every record verbatim with original id and source key | **634 of 634** (and 59 mapper members inside their groups) |
| B. Normalized, unverified | vehicles, part numbers, vehicle-part links, link groups, product references | most records; blockers listed in section 4 |
| C. Exceptions | records that cannot be mapped cleanly | stored in layer A with outcome `exception` and a reason; never dropped |

## 3. Exact mapping into PIC (all normalized rows status `unverified`; nothing becomes evidence)

| Legacy | Destination | Rule |
|---|---|---|
| Every record | `pi_import_batches` (one per source) + `pi_legacy_records` | payload verbatim; `legacy_id` = original id, or `llv:<index>` / `mm_oe:<index>` / `mm_fit:<index>` where none exists; identical content in a later run = `duplicate`, same id different content = `conflict` (existing staging functions) |
| LLV make/model/chassis/years/suspension/region | `pi_vehicles` | upsert on make+model+chassis+years; no engine invented |
| LLV sensor numbers | `pi_part_numbers` (kind OEM, normalized) | split multi-number strings only on explicit separators; unsplittable cells become exceptions |
| LLV vehicle to sensor | `pi_vehicle_parts` | status `unverified`, applicability `ambiguous`, **component `unknown`** (legacy "sensor type" text is not a classification); position only when stated |
| LLV lengths and dimension source | `pi_component_specs` | kept as unverified, source text stored as provenance |
| LLV TGK SKU / cross SKU | `pi_products` + `pi_product_oem_refs` / `pi_crossrefs` | links only to products that exist; ERP linkage is manual (section 4) |
| Motor mount OE rows | `pi_part_numbers`, plus supersession only as a note unless evidence exists | the 16 conflicting numbers go to exceptions, none overwritten |
| Motor mount fitments | `pi_vehicles` + `pi_vehicle_parts` | unverified; legacy source and AI confidence stored as text provenance, **never as evidence rows** |
| Mapper groups | `pi_crossrefs` between product references, relation "same physical link group", unverified | one group stays one group; members are names, so ERP linkage is manual |
| Legacy SKU list | `pi_products` (unverified) | all 13, with billet-of relation kept |

Preserved: original ids, source key and updated_at, raw payloads, every note, all dimensions, self-rated confidence and source text (as labelled claims), group membership, SKU links. The TGK-LL (ride-height) versus TGK-LL-ADJ (headlight) separation is kept; no ADJ SKU exists in the data. No row is verified, no evidence is created, and the existing research gates (confidence 55, 3 verified prices from 3 sites) cannot be reached by legacy data alone.

## 4. Needs manual review (exception report, counts from the inventory)
1. LLV: 35 multi-number sensor cells; 97 records with no sensor number (kept as vehicle research rows only).
2. LLV: 102 records with no position (kept blank, never guessed).
3. Motor mount: 16 conflicting OE numbers; 3 duplicate fitments.
4. Mapper: 59 product names with no part numbers; vehicle fitment only in names.
5. SKUs: 13 of 13 not matched to the ERP; 3 billet variants unreferenced by research.
6. Self-rated confidence and "platform inference" fitments: imported as unverified claims; need research to promote.

## 5. Sandbox migration results: NOT run yet
The four rows exist only in production. Moving them to the sandbox needs either Jon's local export plus the existing `local_import.sh` (it prompts for the sandbox service key in his own shell, so nothing is pasted in chat), or a transfer of about 240 KB of JSON through chat tooling, which I judged too heavy and error-prone. I have therefore **not** built the importer's normalization stage or produced the before and after reconciliation. The design above is ready to build once the data path is chosen.

## 6. Production release sequence (nothing executed; each step needs Jon's approval)
1. Core migrations 000, 100, 400, 500, 600, 700, 800, 900 in the SQL editor (see `PIC_GOLIVE_CHECKLIST.md`). Not `db push`.
2. Legacy import: a read-only-on-source SQL script run in the production SQL editor that reads the four `workspace` rows and writes only `pi_*` tables (data never leaves the database). Idempotent, with a reconciliation select at the end. Run only after the sandbox reconciliation passes and Jon approves.
3. Secrets (`ANTHROPIC_API_KEY`, Vault `pi_tick_secret`).
4. `pi-research` function deploy; 5. scheduler.
6. TGK frontend merge (card and sidebar entry already on the branch; deferred to this step per Jon).
7. Admin and staff permission test (needs a temporary non-admin user); 8. Command Center smoke test.

## 7. Remaining genuine blockers
1. Sandbox reconciliation requires the data path decision above.
2. Importer normalization stage and reconciliation report still to be built and tested.
3. Export spec and `local_import.sh` use wrong column names (`key`/`value` vs `id`/`data`).
4. ERP product linkage for legacy SKUs and mapper members needs Jon's manual mapping (no automatic match exists).
5. Backend merge: resolve the unrelated ERP `index.html` v23.232 change and accept that a merge auto-deploys `pi-research` (from `PIC_GOLIVE_CHECKLIST.md`).
6. Production secrets, extensions and scheduler (Jon).
