#!/usr/bin/env bash
# READ-ONLY export of exactly four rows of production `workspace` to a local file. Run in Codespaces (or any shell with psql).
#   bash supabase/pi-sandbox/export_legacy.sh ~/tgk_exports
# Prompts (hidden) for the PRODUCTION database connection string (Dashboard > Connect > Direct/Session pooler URI). It is held only in this
# shell, never written to a file, never printed. The session is READ ONLY and selects only the four named rows. Nothing is changed.
set -euo pipefail
DIR="${1:?output folder, outside the repo (e.g. ~/tgk_exports)}"; mkdir -p "$DIR"
case "$(cd "$DIR" && pwd)" in "$(pwd)"*) echo "refusing: choose a folder OUTSIDE the repo"; exit 2;; esac
command -v psql >/dev/null || { echo "psql not found. Install it:  sudo apt-get update && sudo apt-get install -y postgresql-client"; exit 2; }
read -rsp "Production database connection string (input hidden): " PROD_URL; echo
OUT="$DIR/workspace_export.json"
PGOPTIONS="-c default_transaction_read_only=on" psql "$PROD_URL" -X -At -v ON_ERROR_STOP=1 \
  -c "select coalesce(jsonb_agg(jsonb_build_object('id', id, 'data', data, 'updated_at', updated_at) order by id), '[]'::jsonb) from workspace where id in ('tgk_llv_v1','tgk_skus_v1','tgk_mapper_v2','tgk_mm_v1')" > "$OUT"
unset PROD_URL; chmod 600 "$OUT"
node -e '
const rows=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const want=["tgk_llv_v1","tgk_mapper_v2","tgk_mm_v1","tgk_skus_v1"];
const ids=rows.map(r=>r.id).sort(); if(JSON.stringify(ids)!==JSON.stringify(want)){console.error("FAIL: expected exactly the four rows, got:",ids.join(","));process.exit(1)}
const n=r=>Array.isArray(r.data)?r.data.length:Object.entries(r.data).filter(([,v])=>Array.isArray(v)).map(([k,v])=>k+":"+v.length).join(" ");
for(const r of rows) console.log(r.id.padEnd(14),String(n(r)).padEnd(14),"updated",r.updated_at);
console.log("expected: tgk_llv_v1 133 | tgk_skus_v1 13 | tgk_mapper_v2 groups:14 | tgk_mm_v1 oe:83 fit:391 (counts may differ if the source changed since 2026-12-21)");' "$OUT"
echo "saved $OUT (mode 600). It stays on your computer: never commit it, never paste it."
