# Legacy data export / import (corrected, Phase 10)

## Preferred method: SQL Editor (no password, key or token)

1. Production Dashboard > SQL Editor > New query. Paste `export_legacy_sql_editor.sql` (one read-only SELECT) and Run.
2. Copy the single result cell `export` (or use "Download CSV"; both formats are accepted).
3. Save it as `workspace_export.json` (or `.csv`) in a folder outside the repo, e.g. `~/tgk_exports`.
4. Run `import_legacy_sandbox.sh <file>`; `parse_export.mjs` validates that exactly the four rows, full JSON and updated_at are present.
`export_legacy.sh` (psql, needs the database password) remains as an alternative and is no longer required.


Production table `workspace` has columns **`id`, `data` (jsonb), `updated_at`** (not `key`/`value`). The four legacy rows are
`tgk_llv_v1`, `tgk_skus_v1`, `tgk_mapper_v2`, `tgk_mm_v1`. Nothing else is read, and no ERP table is needed.

## Safe process
1. **Export** exactly those four rows from production, read-only, to a local file outside the repo (`export_legacy.sh`).
2. **Transfer** = that local file only. It is never committed, pasted into chat or uploaded.
3. **Import into the SANDBOX** (`import_legacy_sandbox.sh`): copies the four rows into a sandbox-only `workspace` table, runs the idempotent importer, prints a counts-only reconciliation.
4. Credentials: the production connection string and the sandbox service key are typed into hidden prompts. They are never printed, stored or sent to chat.
5. Production source rows are never modified: the export session is `read only`, and the importer only SELECTs from `workspace`.
6. Production import (later, after approval) runs entirely inside the production database from the SQL editor: no data leaves it.

## Export (Codespaces, from the TGKErp repo root, branch feature/parts-intelligence-center)
```bash
sudo apt-get update && sudo apt-get install -y postgresql-client      # only if psql is missing
bash supabase/pi-sandbox/export_legacy.sh ~/tgk_exports
```
Paste the PRODUCTION connection string at the hidden prompt (Dashboard > Connect > URI). Result: `~/tgk_exports/workspace_export.json` (mode 600) and a one-line-per-row count check.

Fallback without psql (SQL editor, select only): run
`select jsonb_agg(jsonb_build_object('id',id,'data',data,'updated_at',updated_at) order by id) from workspace where id in ('tgk_llv_v1','tgk_skus_v1','tgk_mapper_v2','tgk_mm_v1');`
and save the single result cell as `workspace_export.json` outside the repo.

## Sandbox preparation (once, in the SANDBOX SQL editor, never production)
Run, in this order: `supabase/pi-sandbox/legacy_workspace_sandbox.sql` (refuses to run if the ERP `parts` table exists) then `supabase/pi-release/legacy_import.sql`.

## Import into the sandbox
```bash
bash supabase/pi-sandbox/import_legacy_sandbox.sh ~/tgk_exports/workspace_export.json
```
Accepts only the sandbox ref (`jorrsiirfvvdovabdubh`), refuses production, prompts (hidden) for the sandbox service_role key. Prints and saves `legacy_import_summary.json` (counts only, safe to share) beside the export; the detailed `legacy_import_detail.local.json` stays local. Re-running is harmless: identical source content is skipped.

## What leaves your computer
Only the counts-only summary. Original ids and payloads stay in the sandbox database and in your local detail file.
