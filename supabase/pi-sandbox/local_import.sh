#!/usr/bin/env bash
# Import your exported legacy data into the SANDBOX from YOUR computer. The raw files never go to GitHub or chat.
#   1. Save the exports in a folder OUTSIDE any git repo (e.g. ~/tgk_exports): tgk_llv_v1.json tgk_skus_v1.json tgk_mapper_v2.json tgk_mm_v1.json
#   2. From the TGKErp repo root (feature branch):  bash supabase/pi-sandbox/local_import.sh ~/tgk_exports
# Prompts (hidden) for the sandbox service key and reads the URL/ref you give. Prints a counts-only summary you may paste to Claude.
set -euo pipefail
DIR="${1:?folder with the export files}"; case "$(cd "$DIR" && pwd)" in "$(pwd)"*) echo "refusing: keep exports outside the repo folder"; exit 2;; esac
read -rp "Sandbox project ref: " SANDBOX_REF; export SANDBOX_REF SANDBOX_URL="https://$SANDBOX_REF.supabase.co"
read -rsp "Sandbox service_role key (input hidden): " SANDBOX_SERVICE_KEY; echo; export SANDBOX_SERVICE_KEY
ARGS=""; for k in tgk_llv_v1 tgk_skus_v1 tgk_mapper_v2 tgk_mm_v1; do [ -f "$DIR/$k.json" ] && ARGS="$ARGS $k=$DIR/$k.json"; done
[ -n "$ARGS" ] || { echo "no export files found in $DIR"; exit 2; }
node -e 'const fs=require("fs");const re=/cost|price|margin|vendor|supplier|customer|email|phone|address|password|token/i;for(const a of process.argv.slice(1)){const f=a.split("=")[1];const hit={};(function w(v){if(v&&typeof v=="object")for(const[k,x]of Object.entries(v)){if(re.test(k))hit[k]=(hit[k]||0)+1;w(x)}})(JSON.parse(fs.readFileSync(f,"utf8")));const n=Object.keys(hit);if(n.length)console.log("NOTE:",a.split("=")[0],"has sensitive-looking field names (they stay in the sandbox DB only):",n.join(", "))}' $ARGS
node --experimental-strip-types supabase/pi-sandbox/run_sandbox.ts import "$DIR/import_detail.local.json" $ARGS
echo "--- counts-only summary (safe to share) ---"; cat "$DIR/import_detail.local.summary.json"
