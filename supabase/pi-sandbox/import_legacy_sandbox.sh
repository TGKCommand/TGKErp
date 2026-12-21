#!/usr/bin/env bash
# Load the exported file into the SANDBOX only, run the idempotent importer, and print a counts-only reconciliation.
#   bash supabase/pi-sandbox/import_legacy_sandbox.sh ~/tgk_exports/workspace_export.json
# Prompts (hidden) for the sandbox service_role key. It is never printed or written. Production is refused by ref.
set -euo pipefail
FILE="${1:?path to workspace_export.json}"; SANDBOX_REF_OK="jorrsiirfvvdovabdubh"; PROD_REF="piamamighqiielfztgic"
[ -f "$FILE" ] || { echo "no such file: $FILE"; exit 2; }
case "$(cd "$(dirname "$FILE")" && pwd)" in "$(pwd)"*) echo "refusing: keep the export outside the repo folder"; exit 2;; esac
read -rp "Sandbox project ref [$SANDBOX_REF_OK]: " REF; REF="${REF:-$SANDBOX_REF_OK}"
[ "$REF" != "$PROD_REF" ] || { echo "REFUSED: that is the production project"; exit 3; }
[ "$REF" = "$SANDBOX_REF_OK" ] || { echo "REFUSED: only the sandbox ref $SANDBOX_REF_OK is allowed"; exit 3; }
read -rsp "Sandbox service_role key (input hidden): " KEY; echo; export KEY REF FILE
OUTDIR="$(dirname "$FILE")"; export OUTDIR
node --input-type=module -e '
import fs from "node:fs";
const {KEY,REF,FILE,OUTDIR}=process.env, base=`https://${REF}.supabase.co`;
const H={apikey:KEY,Authorization:`Bearer ${KEY}`,"Content-Type":"application/json"};
const rows=JSON.parse(fs.readFileSync(FILE,"utf8"));
const want=["tgk_llv_v1","tgk_mapper_v2","tgk_mm_v1","tgk_skus_v1"];
if(JSON.stringify(rows.map(r=>r.id).sort())!==JSON.stringify(want)) throw new Error("file must contain exactly the four legacy rows");
const call=async(path,opt)=>{const r=await fetch(base+path,opt);const t=await r.text();if(!r.ok)throw new Error(`${path}: HTTP ${r.status} ${t.slice(0,300)}`);return t?JSON.parse(t):null};
// 1. copy the four rows into the sandbox workspace copy (idempotent upsert; production is never contacted)
await call("/rest/v1/workspace?on_conflict=id",{method:"POST",headers:{...H,Prefer:"resolution=merge-duplicates,return=minimal"},body:JSON.stringify(rows)});
// 2. import (idempotent) and 3. reconcile (read-only)
const imp=await call("/rest/v1/rpc/pi_legacy_import_workspace",{method:"POST",headers:H,body:"{}"});
const rec=await call("/rest/v1/rpc/pi_legacy_reconcile",{method:"POST",headers:H,body:"{}"});
fs.writeFileSync(`${OUTDIR}/legacy_import_detail.local.json`,JSON.stringify({imp,rec},null,1),{mode:0o600});
// counts-only summary: no ids, no text from the data. Safe to paste back.
const keys=["tgk_skus_v1","tgk_llv_v1","tgk_mapper_v2","tgk_mm_v1"]; let total=0;
const sum={sources:{}};
for(const k of keys){const v=rec[k];total+=v.raw_records_preserved;sum.sources[k]={source_records:v.source_records,mapper_members:v.mapper_members,raw_preserved:v.raw_records_preserved,accounted_for:v.accounted_for,payload_mismatches:v.raw_payload_mismatches,outcomes:v.outcomes};}
sum.total_raw_preserved=total; sum.normalized={...rec.state}; delete sum.normalized.workspace_md5;
sum.exception_groups=(rec.exceptions_by_reason||[]).length; sum.import_status=Object.fromEntries(keys.map(k=>[k,imp[k].status]));
fs.writeFileSync(`${OUTDIR}/legacy_import_summary.json`,JSON.stringify(sum,null,1));
console.log(JSON.stringify(sum,null,1));'
unset KEY
echo "--- summary saved next to the export file. The *.local.json detail file stays on your computer."
