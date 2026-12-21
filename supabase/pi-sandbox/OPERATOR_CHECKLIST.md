# Parts Intelligence Center: Sandbox Operator Checklist (revised, security-reviewed)

I automated everything I can. What is left needs **your** accounts, so it is four short actions. Nothing here touches production (`piamamighqiielfztgic`); no key ever goes into chat.

## What I could and could not do
| Item | Result |
|---|---|
| Review/extend branch `feature/parts-intelligence-center` | Done and pushed (41 of 41 local tests pass) |
| Create private repo `TGKPiSandbox` | **Blocked**: the GitHub connection returned 403 "Resource not accessible by integration" (no repo-creation permission). `bootstrap_sandbox.sh` creates it with your own login in one step |
| Create the Supabase sandbox, migrations, users, function, scheduler | **Blocked**: no Supabase connector, and this workspace cannot reach Supabase hosts. Scripted in `bootstrap_sandbox.sh` (untested against live services; has `--dry-run`) |
| Anthropic workspace/key | **Needs you**: account and spend authorisation. Create a separate low-limit workspace and key; the script asks for it with a hidden prompt |
| Read the four workspace rows and ERP SKUs | **Blocked**: I cannot reach production, and I should not. Read-only export queries are in `EXPORT_SPEC.md` |

## Your four actions
1. **Anthropic (2 min).** console.anthropic.com > Workspaces > create `tgk-pi-sandbox`, set a monthly spend limit (suggest $20), create one API key inside it. Keep it on screen for step 2.
2. **Run one command on your computer** (needs `supabase`, `gh`, `psql`, `node 22`, `jq` and a checkout of the TGKErp feature branch; run `supabase login` and `gh auth login` first). Get your Supabase org id from the dashboard (Organization settings):
   `bash supabase/pi-sandbox/bootstrap_sandbox.sh --org-id <ORG_ID>` (add `--dry-run` first to preview).
   It creates the sandbox, enables `pg_cron`/`pg_net`/Vault, runs the five SQL files, makes two test users, sets function secrets, deploys `pi-research` to the sandbox only, schedules the worker, creates the private repo `TGKPiSandbox` with the gated `pi-sandbox` Environment (you are the required reviewer), and stores the secrets there. It asks for the Anthropic key once (hidden).
3. **Export the data (read-only, in the production SQL editor)** exactly as `EXPORT_SPEC.md` says, into a folder outside any repo (for example `~/tgk_exports`), then run:
   `bash supabase/pi-sandbox/export_legacy.sh ~/tgk_exports` then `bash supabase/pi-sandbox/import_legacy_sandbox.sh ~/tgk_exports/workspace_export.json` (see EXPORT_SPEC.md)
   The raw files stay on your computer. Paste back only the counts-only summary it prints.
4. **Tell me "sandbox ready"** (no keys). I then trigger the `verify` action and you click *Approve* on the Environment prompt in GitHub. I continue to the import review and Tests A, B, C; each run needs one approval click.

## What I do after step 4
- **CLAUDE** run the real Anthropic verifier and report authentication, model, web search, pause/resume, rate limits, token usage, real errors.
- **CLAUDE** review the import summary (duplicates, conflicts, missing part numbers, `senspn`, front/rear lengths, headlight vs ride-height).
- **CLAUDE** run Tests A, B and C with real TGK products and vehicles (request files hold only SKU, vehicle and OEM number), check every source URL and quote, log false positives and failures, rank opportunities only from complete evidence, and write the final Phase 6 report.

---

## Security audit of the GitHub workflow (`workflow/pi-sandbox-run.yml`)
| Requirement | How it is met |
|---|---|
| Manual execution only | Only `workflow_dispatch`; no push, pull_request or schedule trigger |
| No untrusted PR execution | No PR trigger; repo is private; default workflow permissions set to read-only and PR approval by workflows off |
| Minimal permissions | Top level `permissions: {}`; `research` job `contents: read`; only the `publish` job has `contents: write` and it has no secrets |
| No secret/env logging | Nothing prints env; errors pass through a scrubber; guard prints only the ref |
| No credentials in artifacts | Output is sanitized, scrubbed, and scanned for key-shaped text before upload and again before commit |
| Restricted retention | Artifact `retention-days: 1` |
| Sandbox URL validated before database access | `guard.ts` runs first: exact `https://<ref>.supabase.co`, must equal the allow-listed `SANDBOX_REF`, service key's own project claim must match |
| Service key only in the sandbox workflow | Stored as an Environment secret on `pi-sandbox` (requires your approval per run); not in browser code, not committed; `check_repo_safety.sh` scans for key-shaped text |
| Hard production block | Guard refuses the production ref in the URL, the ref variable and the key; the runner also refuses any database lacking the sandbox marker `pi_is_sandbox()` (created only by `prereqs.sql`); `check_repo_safety.sh` fails if any workflow names the production ref. The fallback scheduler workflow in TGKErp is now manual-only and refuses it too |
| Code that runs with secrets | A commit SHA you approve, verified to be on the feature branch; no floating branch |
| Actions pinning | Only GitHub's own `actions/checkout`, `upload-artifact`, `download-artifact` at `@v4`. I could not resolve commit SHAs from here; pin them if you want stricter supply-chain control |
| Existing production workflow | `deploy-supabase-functions.yml` (production deploy on push to main) is unchanged; it only triggers on merge to main, which I will not do |

Not proven live: the GitHub workflow run, the bootstrap script, the Anthropic calls, Supabase RLS on the real project. Nothing is claimed live until a real request succeeds.
