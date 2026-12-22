#!/usr/bin/env bash
# Runs the pi_* migration against a throwaway database and executes the Stage 1 tests.
# Usage: PGHOST=/tmp PGPORT=54329 PGUSER=pgtest supabase/tests/pi/run_tests.sh
# NEVER point this at the live project: it creates and drops a database called pi_test.
set -euo pipefail
cd "$(dirname "$0")"
MIG="../../migrations/20261221000000_pi_stage1_schema.sql"
MIG2="../../migrations/20261221000100_pi_stage2_engine.sql"
MIG3="../../migrations/20261221000200_pi_legacy_staging.sql"
MIG4="../../migrations/20261221000300_pi_sandbox_runner.sql"
MIG5="../../migrations/20261221000400_pi_tick_vault.sql"
MIG6="../../migrations/20261221000500_pi_service_role_helper_grants.sql"
MIG7="../../migrations/20261221000600_pi_component_trusted_inputs.sql"
MIG8="../../migrations/20261221000700_pi_applicability_scoped_opportunity.sql"
MIG9="../../migrations/20261221000800_pi_staff_requires_role.sql"
MIG10="../../migrations/20261221000900_pi_preserve_classification.sql"
MIG11="../../migrations/20261222001000_pi_rod_measurements.sql"
MIG12="../../migrations/20261222002000_pi_currency_and_classification.sql"
MIG13="../../migrations/20261222003000_pi_correction_lock_and_dispute.sql"
MIG14="../../migrations/20261222004000_pi_competitor_fit_lock.sql"
MIG15="../../migrations/20261222005000_pi_competitor_protection.sql"
MIG16="../../migrations/20261222006000_pi_competitor_history.sql"
MIG17="../../migrations/20261222007000_pi_shop_catalog.sql"
psql -qX -d postgres -c "drop database if exists pi_test" -c "create database pi_test"
P="psql -qX -v ON_ERROR_STOP=1 -d pi_test"
$P -f 00_supabase_stub.sql
echo "--- migration, first run";  PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG"
echo "--- migration, second run (must be harmless)"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG"
echo "--- stage 2 migration, twice"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG2"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG2"; for i in 1 2; do PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG3"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG4"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG5"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG6"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG7"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG8"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG9"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG10"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG11"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG12"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG13"; PGOPTIONS="-c client_min_messages=warning" $P -f "$MIG14"; PGOPTIONS="-c client_min_messages=warning" $P -1 -f "$MIG15"; PGOPTIONS="-c client_min_messages=warning" $P -1 -f "$MIG16"; PGOPTIONS="-c client_min_messages=warning" $P -1 -f "$MIG17"; done
echo "--- static check: migration only touches pi_ objects"
if grep -n -i -E '^\s*(alter table|drop table|truncate|delete from|update|insert into|create table( if not exists)?)\s+("?public"?\.)?"?(parts|assemblies|sales|purchases|po_lines|bom_lines|boms|dealers|profiles|fit_[a-z_]+|workspace|inv_corrections|audit_log|tickets|team_members)\b' "$MIG"; then
  echo "FAIL: migration writes to a non-pi table"; exit 1; fi
echo "ok"
echo "--- legacy importer (separate from the eight core migrations)"; PGOPTIONS="-c client_min_messages=warning" $P -f ../../pi-release/legacy_import.sql
echo "--- tests"; for f in 10_schema_tests.sql 20_queue_tests.sql 30_ingest_tests.sql 40_staff_role_tests.sql 50_preserve_tests.sql 60_legacy_import_tests.sql 70_measurement_tests.sql 95_protection_tests.sql 96_history_tests.sql; do $P -f $f 2>&1 | grep -E 'PASS|FAIL|ERROR|ALL [A-Z]+ TESTS' | sed 's/^psql:[^ ]* //'; done
echo "--- commit-time behaviour (real transactions)"
fail=0
expect_fail() { if $P -c "$2" >/dev/null 2>&1; then echo "FAIL: $1 (committed)"; fail=1; else echo "PASS  $1"; fi; }
expect_ok()   { if $P -c "$2" >/dev/null 2>&1; then echo "PASS  $1"; else echo "FAIL: $1 (rejected)"; fail=1; fi; }
expect_fail "commit rejected: cross-reference with no evidence" \
 "begin; insert into pi_crossrefs (left_part_id,right_part_id,relation,confidence) values ('60000000-0000-0000-0000-000000000004','60000000-0000-0000-0000-000000000005','potential_interchange',50); commit;"
expect_fail "commit rejected: verified application with no evidence" \
 "begin; insert into pi_applications (product_id,vehicle_id,position,status) values ('20000000-0000-0000-0000-000000000002','30000000-0000-0000-0000-000000000001','rear','verified_manufacturer'); commit;"
expect_fail "commit rejected: verified_manufacturer application supported only by a retailer listing" \
 "begin; insert into pi_evidence (id,source_id,evidence_type,claim,confidence) values ('50000000-0000-0000-0000-0000000000f1','40000000-0000-0000-0000-000000000001','retailer','retailer listing',70); insert into pi_applications (id,product_id,vehicle_id,position,status) values ('71000000-0000-0000-0000-0000000000ab','20000000-0000-0000-0000-000000000002','30000000-0000-0000-0000-000000000001','front','verified_manufacturer'); insert into pi_application_evidence values ('71000000-0000-0000-0000-0000000000ab','50000000-0000-0000-0000-0000000000f1','supports'); commit;"
expect_ok "commit accepted: application and its evidence in one transaction" \
 "begin; insert into pi_applications (id,product_id,vehicle_id,position,status) values ('71000000-0000-0000-0000-0000000000aa','20000000-0000-0000-0000-000000000002','30000000-0000-0000-0000-000000000001','rear','verified_manufacturer'); insert into pi_application_evidence values ('71000000-0000-0000-0000-0000000000aa','50000000-0000-0000-0000-000000000001','supports'); commit;"
echo "--- research engine (TypeScript, mocked Anthropic, real Postgres)"
psql -qX -d postgres -c "drop database if exists pi_test_engine" -c "create database pi_test_engine"
PE="psql -qX -v ON_ERROR_STOP=1 -d pi_test_engine"
$PE -f 00_supabase_stub.sql; for m in "$MIG" "$MIG2" "$MIG3" "$MIG4" "$MIG5" "$MIG6" "$MIG7" "$MIG8" "$MIG9" "$MIG10" "$MIG11" "$MIG12" "$MIG13" "$MIG14" "$MIG15"; do [ "$m" = "$MIG15" ] && { bash check_grants.sh pi_test_engine || fail=1; }; one=""; [ "$m" = "$MIG15" ] && one=-1; PGOPTIONS="-c client_min_messages=warning" $PE $one -f "$m"; done
for m in "$MIG16" "$MIG17"; do PGOPTIONS="-c client_min_messages=warning" $PE -1 -f "$m"; done
if PI_TEST_DB=pi_test_engine node --experimental-strip-types --disable-warning=ExperimentalWarning --test --test-concurrency=1 engine/*.test.ts 2>&1 | tee /tmp/pi_engine_tests.log | grep -E "^(✔|✖|# (pass|fail))|not ok" ; then :; fi
grep -q "^# fail 0" /tmp/pi_engine_tests.log || { echo "FAIL: engine tests"; fail=1; }
[ "$fail" = 0 ] && echo "ALL TESTS PASSED" || { echo "SOME TESTS FAILED"; exit 1; }
