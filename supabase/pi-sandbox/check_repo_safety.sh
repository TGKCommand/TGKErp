#!/usr/bin/env bash
# Fails if (1) any workflow file names the production project ref, or (2) any tracked file contains a key-shaped secret.
# Run by you or by CI on the private repo and TGKErp; takes the directory to scan (default: current).
set -u; cd "${1:-.}"; bad=0
PROD='piamamighqiielfztgic'
if grep -rIl "$PROD" .github/workflows 2>/dev/null | grep -q .; then echo "FAIL: a workflow names the production project ref:"; grep -rIl "$PROD" .github/workflows; bad=1; fi
hits=$(git ls-files 2>/dev/null | grep -vE '\.(html|png|jpg|glb|woff2?)$|check_repo_safety\.sh$|sanitize\.ts$|safety\.test\.ts$' | xargs -r grep -InE 'sk-ant-[A-Za-z0-9_-]{20,}|sb_secret_[A-Za-z0-9_-]{20,}|service_role[^a-z].{0,40}eyJ[A-Za-z0-9_-]{20,}' 2>/dev/null)
if [ -n "$hits" ]; then echo "FAIL: key-shaped text found (file:line only shown)"; echo "$hits" | cut -d: -f1,2; bad=1; fi
[ $bad = 0 ] && echo "repo safety check passed"; exit $bad
