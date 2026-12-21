# Export specification (read-only, minimum data)

Run in the **production** Supabase SQL editor. **Only `select` statements. Nothing is changed.** Export only what is listed; the exports stay on your computer (a folder outside any git repo) and are imported to the sandbox with `local_import.sh`. They are never committed or pasted into chat.

## A. The four legacy research rows (these keys only)
```sql
select key, value from workspace where key in ('tgk_llv_v1','tgk_skus_v1','tgk_mapper_v2','tgk_mm_v1') order by key;
```
Save each `value` as `tgk_llv_v1.json`, `tgk_skus_v1.json`, `tgk_mapper_v2.json`, `tgk_mm_v1.json`. No other `workspace` rows are read. `local_import.sh` lists any field names that look commercial (cost, price, vendor, customer...) before it imports.

## B. ERP ride-height link SKUs (only the columns needed)
Step 1, metadata only, no row data:
```sql
select column_name from information_schema.columns where table_schema='public' and table_name='parts' order by ordinal_position;
```
Step 2, export **only** columns for: SKU, name/description, notes, vehicle application, OEM number replaced, measured dimensions. Do **not** include cost, price, vendor/supplier, stock, customer, order or margin columns. Template (replace the column list with the real names from step 1):
```sql
select sku, name, description  /* + application / oem_number / length columns if they exist */
from parts where sku ilike 'TGK-LL-%' and sku not ilike 'TGK-LL-ADJ%' order by sku;
```
Save as `erp_rideheight_links.json` (a JSON array: in the SQL editor use `select coalesce(jsonb_agg(t),'[]') from ( <the select above> ) t`).
Step 3, headlight links, **separately** (kept out of ride-height research; same column rule), `sku ilike 'TGK-LL-ADJ%'`, saved as `erp_headlight_links.json`.

## C. Applications (fitment), only if stored in the ERP
Only rows whose SKU matches `TGK-LL-%`, and only columns for vehicle (make, model, chassis, years) and SKU. No pricing or customer columns. If applications live only in the legacy dashboards or Shopify, say so; nothing is guessed.

## D. What leaves your computer
Only the counts-only summary printed by `local_import.sh` (record, inserted, duplicate, conflict, review counts). Original ids and payloads stay in the sandbox database and in your local `*.local.json` detail file.
