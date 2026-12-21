# Export specification - real data only

Nothing synthetic is substituted. All queries are **read-only** and are run by you in the PRODUCTION SQL editor (or by anyone who already has that access). Do not send keys; send the result files.

## A. Legacy workspace rows (exact contents, one file per key)
```sql
select key, value, updated_at from workspace where key in ('tgk_llv_v1','tgk_skus_v1','tgk_mapper_v2','tgk_mm_v1') order by key;
```
Save each row's `value` as its own file: `llv.json` (tgk_llv_v1), `skus.json` (tgk_skus_v1), `mapper.json` (tgk_mapper_v2), `mm.json` (tgk_mm_v1). If `value` is stored as text containing JSON, save that text unchanged. Also tell me each row's `updated_at` and whether anyone edited the dashboards in the last day (so we know the export is current).
What I will do with them: stage every record unchanged with its original id; report duplicates (identical content) and conflicts (same id, different content); map lowering-link records into the knowledge base as **unverified** reference notes; leave headlight adjustment records out. Other three keys are staged only; they are not converted into fitment or verified data.

## B. ERP ride-height link SKUs
Step 1 - find the real column names (my guess from the nightly backup header may be wrong):
```sql
select table_name, column_name from information_schema.columns where table_schema = 'public' and table_name in ('parts','assemblies','bom_lines') order by table_name, ordinal_position;
```
Step 2 - export every ride-height link SKU (adjust column names to step 1):
```sql
select * from parts where sku ilike 'TGK-LL-%' and sku not ilike 'TGK-LL-ADJ%' order by sku;
```
Step 3 - the headlight links, **separately** so they stay out of ride-height research:
```sql
select * from parts where sku ilike 'TGK-LL-ADJ%' order by sku;
```
Step 4 - where the application (vehicle) of each SKU is stored: if the ERP has fitment tables (`fit_*`) or a notes/description field holding vehicle and year, export those rows for the same SKUs (read-only `select *`). If applications exist only in the legacy dashboards or on Shopify, say so; I will not guess them.
Needed per SKU: SKU, name/description, vehicle application, the OEM part number it replaces (if recorded), measured dimensions (if recorded). Missing fields stay missing.

## C. How the import reports results
Counts of records, inserted, duplicates, conflicts (with original ids), and for the lowering-link dashboard: records excluded as headlight, skipped for having no part number, and flagged for review. Original identifiers are preserved on every staged record and on the evidence created from it.
