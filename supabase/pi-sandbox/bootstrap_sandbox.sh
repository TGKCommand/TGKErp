#!/usr/bin/env bash
# ONE command that creates and configures the whole sandbox, run on YOUR computer. Nothing is typed into chat.
#   Needs: supabase CLI (logged in: `supabase login`), gh CLI (logged in: `gh auth login`), psql, node 22, curl, jq, a checkout of the TGKErp feature branch.
#   Run from the repo root:  bash supabase/pi-sandbox/bootstrap_sandbox.sh --org-id <supabase-org-id> [--region us-east-1] [--dry-run]
# It prompts (hidden) only for the restricted Anthropic key. Secrets go straight into Supabase function secrets and GitHub Environment secrets; they are never echoed or written to a file.
# Writes only to the NEW sandbox project and the NEW private repo TGKPiSandbox. It refuses the production ref. UNTESTED against live services: read --dry-run output first.
set -euo pipefail
PROD='piamam''ighqiielfztgic'
ORG=""; REGION="us-east-1"; DRY=0; OWNER="$(gh api user --jq .login)"; REPO_NAME="TGKPiSandbox"
while [ $# -gt 0 ]; do case "$1" in --org-id) ORG="$2"; shift 2;; --region) REGION="$2"; shift 2;; --dry-run) DRY=1; shift;; *) echo "unknown arg $1"; exit 2;; esac; done
[ -n "$ORG" ] || { echo "need --org-id (Supabase dashboard > Organization settings)"; exit 2; }
run() { if [ $DRY = 1 ]; then echo "[dry-run] $*" | sed -E 's/(password|secret|key)[^ ]*/\1=***/Ig'; else "$@"; fi; }
for c in supabase gh psql node jq curl openssl; do command -v $c >/dev/null || { echo "missing tool: $c"; exit 2; }; done
[ -f supabase/migrations/20261221000300_pi_sandbox_runner.sql ] || { echo "run from the TGKErp repo root on the feature branch"; exit 2; }

DBPW="$(openssl rand -hex 24)"; TICK="$(openssl rand -hex 32)"
echo "1/8 create sandbox project"
if [ $DRY = 1 ]; then REF="dryrunreference00000"; else
  supabase projects create tgk-pi-sandbox --org-id "$ORG" --db-password "$DBPW" --region "$REGION" >/dev/null
  REF="$(supabase projects list -o json | jq -r '[.[]|select(.name=="tgk-pi-sandbox")][0].id')"; fi
[ "$REF" != "$PROD" ] && [ -n "$REF" ] || { echo "refusing: bad project ref"; exit 3; }
URL="https://$REF.supabase.co"
SERVICE_KEY="$([ $DRY = 1 ] && echo dry || supabase projects api-keys --project-ref "$REF" -o json | jq -r '.[]|select(.name=="service_role").api_key')"
SANDBOX_URL="$URL" SANDBOX_REF="$REF" SANDBOX_SERVICE_KEY="$SERVICE_KEY" node --experimental-strip-types supabase/pi-sandbox/guard.ts 2>/dev/null || [ $DRY = 1 ] || { echo "guard failed"; exit 3; }

echo "2/8 wait for database, then extensions + prereqs + migrations (sandbox only)"
DBURL="postgresql://postgres:$DBPW@db.$REF.supabase.co:5432/postgres"
[ $DRY = 1 ] || for i in $(seq 1 40); do psql "$DBURL" -qAtc "select 1" >/dev/null 2>&1 && break; sleep 10; done
for f in supabase/pi-sandbox/prereqs.sql supabase/migrations/20261221000000_pi_stage1_schema.sql supabase/migrations/20261221000100_pi_stage2_engine.sql supabase/migrations/20261221000200_pi_legacy_staging.sql supabase/migrations/20261221000300_pi_sandbox_runner.sql; do
  run psql "$DBURL" -v ON_ERROR_STOP=1 -q -c "create extension if not exists pg_cron; create extension if not exists pg_net; create extension if not exists supabase_vault;" -f "$f"; done

echo "3/8 two test users + profiles"
mk() { curl -fsS -X POST "$URL/auth/v1/admin/users" -H "apikey: $SERVICE_KEY" -H "Authorization: Bearer $SERVICE_KEY" -H 'content-type: application/json' -d "{\"email\":\"$1\",\"password\":\"$(openssl rand -hex 16)\",\"email_confirm\":true}" | jq -r .id; }
if [ $DRY = 1 ]; then ADMIN=00000000-0000-0000-0000-000000000001; STAFF=00000000-0000-0000-0000-000000000002; else ADMIN="$(mk pi-admin@sandbox.invalid)"; STAFF="$(mk pi-staff@sandbox.invalid)"; fi
run psql "$DBURL" -v ON_ERROR_STOP=1 -q -c "insert into public.profiles (id,email,role) values ('$ADMIN','pi-admin@sandbox.invalid','admin'),('$STAFF','pi-staff@sandbox.invalid','warehouse') on conflict (id) do nothing"

echo "4/8 restricted Anthropic key (hidden prompt; create it first in a separate low-limit Anthropic workspace)"
if [ $DRY = 1 ]; then AKEY=dry; else read -rsp "Paste the restricted Anthropic key (input hidden): " AKEY; echo; fi

echo "5/8 function secrets + deploy pi-research to the sandbox ref only"
run supabase secrets set --project-ref "$REF" PI_TICK_SECRET="$TICK" ANTHROPIC_API_KEY="$AKEY" >/dev/null
run supabase functions deploy pi-research --project-ref "$REF" --no-verify-jwt

echo "6/8 scheduler (Vault + pg_cron)"
SQL="$(sed -e "s#<<THE SAME VALUE AS THE PI_TICK_SECRET FUNCTION SECRET>>#$TICK#" -e "s#<<PROJECT REF>>#$REF#" supabase/pi-scheduler/schedule.sql.template)"
[ $DRY = 1 ] || printf '%s' "$SQL" | psql "$DBURL" -v ON_ERROR_STOP=1 -q
run psql "$DBURL" -qAt -f supabase/pi-sandbox/scheduler_checks.sql

echo "7/8 private runner repo with a gated Environment"
run gh repo create "$OWNER/$REPO_NAME" --private --description "Private PI sandbox runner. No business data." --add-readme
TMP="$(mktemp -d)"; run gh repo clone "$OWNER/$REPO_NAME" "$TMP/r"
if [ $DRY = 0 ]; then mkdir -p "$TMP/r/.github/workflows" "$TMP/r/requests" "$TMP/r/results"; cp supabase/pi-sandbox/workflow/pi-sandbox-run.yml "$TMP/r/.github/workflows/"; touch "$TMP/r/requests/.gitkeep" "$TMP/r/results/.gitkeep"
  printf 'exports/\n*.local.json\n*.env\n' > "$TMP/r/.gitignore"; (cd "$TMP/r" && git add -A && git commit -qm "sandbox runner workflow" && git push -q); fi
UID_NUM="$(gh api user --jq .id)"
run gh api -X PUT "repos/$OWNER/$REPO_NAME/environments/pi-sandbox" -F "reviewers[][type]=User" -F "reviewers[][id]=$UID_NUM" >/dev/null
run gh variable set SANDBOX_REF --repo "$OWNER/$REPO_NAME" --env pi-sandbox --body "$REF"
for kv in "SANDBOX_URL=$URL" "SANDBOX_SERVICE_KEY=$SERVICE_KEY" "SANDBOX_OWNER_ID=$ADMIN" "ANTHROPIC_API_KEY=$AKEY"; do run gh secret set "${kv%%=*}" --repo "$OWNER/$REPO_NAME" --env pi-sandbox --body "${kv#*=}"; done
run gh api -X PUT "repos/$OWNER/$REPO_NAME/actions/permissions/workflow" -f default_workflow_permissions=read -F can_approve_pull_request_reviews=false >/dev/null

echo "8/8 done. Sandbox ref: $REF   Runner repo: $OWNER/$REPO_NAME"
echo "Next: tell Claude 'sandbox ready' (no keys). Claude will trigger the verify action; you approve it once in the Environment prompt."
