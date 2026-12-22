#!/usr/bin/env bash
# Rehearses 005000 and its rollback on a throwaway database holding the real sandbox rows. Never point at a hosted database.
set -uo pipefail
cd "$(dirname "$0")"
M=../../../migrations; MIG15=$M/20261222005000_pi_competitor_protection.sql; RB=../../../pi-release/rollback_005000.sql
export PGOPTIONS="-c client_min_messages=warning"
P="psql -qXAt -v ON_ERROR_STOP=1 -d pi_rehearsal"
fail=0
ok() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (expected '$3', got '$2')"; fail=1; fi; }
fresh() {
  psql -qX -d postgres -c "drop database if exists pi_rehearsal" -c "create database pi_rehearsal"
  $P -f ../00_supabase_stub.sql
  for f in $(ls $M/202612[0-9]*_pi_*.sql | grep -v 005000 | sort); do $P -f "$f" || exit 1; done
  $P -f "${PI_REHEARSAL_ROWS:?path to an export of the sandbox rows; kept out of git}" || exit 1
}
data() { $P -c "select md5(concat(
 (select string_agg((to_jsonb(p)-'component_conflict')::text,'|' order by id) from pi_competitor_products p),
 (select string_agg(x::text,'|' order by id) from pi_evidence x),
 (select string_agg(x::text,'|' order by id) from pi_competitor_price_history x),
 (select string_agg(to_jsonb(x)::text,'|' order by id) from pi_competitor_disputes x),
 (select string_agg(to_jsonb(x)::text,'|' order by id) from pi_competitor_fit_locks x)))"; }
cat_() { $P -f catalog.sql; }

fresh
cat_ > /tmp/pi_cat_pre.json
D0=$(data); C0=$(md5sum < /tmp/pi_cat_pre.json)

echo "--- preflight and mid-way failure leave nothing behind"
$P -c "set session_replication_role=replica; insert into pi_projects (id,title,research_type) values ('99999999-0000-0000-0000-000000000001','x','vehicle'); insert into pi_jobs (project_id,status) values ('99999999-0000-0000-0000-000000000001','queued')"
out=$($P -1 -f $MIG15 2>&1); ok "a queued job stops the migration" "$(grep -o 'PI_MIGRATE: research jobs are queued or running' <<<"$out" | head -1)" "PI_MIGRATE: research jobs are queued or running"
ok "  and changed nothing" "$(cat_ | md5sum)" "$C0"
$P -c "delete from pi_projects where id='99999999-0000-0000-0000-000000000001'"
{ cat $MIG15; echo "do \$\$ begin raise exception 'injected failure'; end \$\$;"; } > /tmp/pi_broken.sql
$P -1 -f /tmp/pi_broken.sql >/dev/null 2>&1; ok "a failure at the last statement rolls everything back" "$(cat_ | md5sum)" "$C0"
ok "  and the data is untouched" "$(data)" "$D0"

echo "--- real migration, one transaction"
$P -1 -f $MIG15 || exit 1
ok "no record, evidence, history, dispute or lock changed" "$(data)" "$D0"
ok "exactly the two existing protected records are registered" "$($P -c "select string_agg(distinct competitor_product_id::text, ',' order by competitor_product_id::text) from pi_competitor_identities")" "27f1822c-4b9a-4196-ba84-1c0289f17a97,8cd5452a-2ed5-42ad-af6d-6cf081773b9a"
ok "edgymods evidence and note kept" "$($P -c "select string_agg(evidence_id::text, ',' order by evidence_id::text) from pi_competitor_protected_evidence where competitor_product_id='8cd5452a-2ed5-42ad-af6d-6cf081773b9a'")" "915f803b-86fb-4087-a8ea-9e722aa29b41,fb684d16-b678-466a-921c-4939689fbf96"
ok "Creations evidence and note kept" "$($P -c "select string_agg(evidence_id::text, ',' order by evidence_id::text) from pi_competitor_protected_evidence where competitor_product_id='27f1822c-4b9a-4196-ba84-1c0289f17a97'")" "0b2a3c3d-6f32-4e81-9a5f-0a72c105c5b8,48bc5375-d996-48c7-860f-ecf677357298"
echo "--- how the matcher treats the other 44 real listings:"
$P -c "select '    would be held: ' || c.name || ' -> ' || m.reason || ' (' || m.confidence || ') ' || c.url from pi_competitor_products c left join pi_manufacturers f on f.id=c.manufacturer_id, lateral pi_protected_match(c.url,c.name,c.part_number,f.name,c.id) m where m.competitor_id is not null and not pi_is_protected(c.id)"
echo "    total held: $($P -c "select count(*) from pi_competitor_products c left join pi_manufacturers f on f.id=c.manufacturer_id, lateral pi_protected_match(c.url,c.name,c.part_number,f.name,c.id) m where m.competitor_id is not null and not pi_is_protected(c.id)")"
$P -1 -f $MIG15 && ok "running it a second time is harmless" "$(data)" "$D0"

echo "--- refused attempts survive in the server log although the transaction rolls back"
if [ -n "${PI_SERVER_LOG:-}" ]; then
  n0=$(grep -c "PI_REFUSED PI_PROTECTED" "$PI_SERVER_LOG")
  $P -c "begin; delete from pi_competitor_products where id='27f1822c-4b9a-4196-ba84-1c0289f17a97'; commit" >/dev/null 2>&1
  ok "log line written for a rolled-back delete" "$(( $(grep -c "PI_REFUSED PI_PROTECTED" "$PI_SERVER_LOG") - n0 ))" "1"
else echo "SKIP  set PI_SERVER_LOG to check the server log"; fi

echo "--- rollback"
$P -1 -f $RB || { echo "FAIL  rollback did not run"; exit 1; }
cat_ > /tmp/pi_cat_rb.json
ok "data unchanged by rollback" "$(data)" "$D0"
python3 -I - <<'PY' || fail=1
import json
a=json.load(open('/tmp/pi_cat_pre.json')); b=json.load(open('/tmp/pi_cat_rb.json')); bad=0
for sect in ('triggers','functions','policies','constraints'):
    changed=[k for k in a[sect] if a[sect][k]!=b[sect].get(k)]
    print(('PASS ' if not changed else 'FAIL '),'every earlier', sect[:-1] if sect!='policies' else 'policy', 'is back as it was', changed[:6]); bad+=bool(changed)
extra=[k for k in b['triggers'] if k not in a['triggers'] and not k.split('.')[1].endswith(('_append','_no_truncate'))]
print(('PASS ' if not extra else 'FAIL '),'no new guard trigger remains', extra); bad+=bool(extra)
raise SystemExit(bad)
PY
ok "registries are kept after rollback" "$($P -c "select count(distinct competitor_product_id) from pi_competitor_protected_evidence")" "2"
out=$($P -c "set role authenticated; delete from pi_competitor_applications where competitor_product_id='27f1822c-4b9a-4196-ba84-1c0289f17a97'" 2>&1); ok "old fit lock still protects after rollback" "$($P -c "select count(*) from pi_competitor_applications")" "1"
$P -1 -f $MIG15 && ok "can be applied again after rollback" "$(data)" "$D0"
[ $fail = 0 ] && echo "REHEARSAL PASSED" || { echo "REHEARSAL FAILED"; exit 1; }
