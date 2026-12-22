#!/usr/bin/env bash
# Rehearses 005000 and its rollback on a throwaway database holding the real sandbox rows. Never point at a hosted database.
set -uo pipefail
cd "$(dirname "$0")"
M=../../../migrations; MIG15=$M/20261222005000_pi_competitor_protection.sql; RB=../../../pi-release/partial_rollback_005000.sql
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
PRE_TABLES=$($P -c "select string_agg(quote_literal(relname), ',') from pg_class where relnamespace='public'::regnamespace and relkind in ('r','v') and relname like 'pi\_%'")
# everything about the objects that existed before: definition, permissions, row security
fp() { $P <<SQL
select 'table ' || relname || ' rls=' || relrowsecurity || ' acl=' || coalesce((select string_agg(x::text, ',' order by x::text) from unnest(coalesce(relacl, acldefault('r', relowner))) x), '')
  from pg_class where relnamespace='public'::regnamespace and relname in ($PRE_TABLES) order by 1;
select 'function ' || p.oid::regprocedure || ' ' || md5(pg_get_functiondef(p.oid)) || ' acl=' || (select string_agg(x::text, ',' order by x::text) from unnest(coalesce(proacl, acldefault('f', proowner))) x)
  from pg_proc p where p.oid::regprocedure::text in ($PRE_FUNCS) order by 1;
select 'trigger ' || c.relname || ' ' || t.tgenabled::text || ' ' || pg_get_triggerdef(t.oid) from pg_trigger t join pg_class c on c.oid=t.tgrelid where c.relname in ($PRE_TABLES) and not t.tgisinternal order by 1;
select 'policy ' || concat_ws(' ', tablename, policyname, permissive, cmd, roles::text, qual, with_check) from pg_policies where tablename in ($PRE_TABLES) order by 1;
select 'constraint ' || c.relname || ' ' || o.conname || ' ' || pg_get_constraintdef(o.oid) from pg_constraint o join pg_class c on c.oid=o.conrelid
  where c.relname in ($PRE_TABLES) and o.conname <> 'pi_competitor_fit_releases_evidence_id_fkey' order by 1;
SQL
}
PRE_FUNCS=$($P -c "select string_agg(quote_literal(p.oid::regprocedure::text), ',') from pg_proc p where pronamespace='public'::regnamespace and proname like 'pi\_%'")
fp > /tmp/pi_fp_pre.txt || { echo "FAIL  fingerprint query failed"; exit 1; }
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
  n0=$(grep -c "PI_REFUSED PI_EVIDENCE role=service_role" "$PI_SERVER_LOG")
  e0=$(data); $P -c "set role service_role; update pi_evidence set quote='x' where id='915f803b-86fb-4087-a8ea-9e722aa29b41'" >/dev/null 2>&1
  ok "research evidence change is refused and logged" "$(( $(grep -c "PI_REFUSED PI_EVIDENCE role=service_role" "$PI_SERVER_LOG") - n0 ))" "1"
  ok "  and the evidence is unchanged" "$(data)" "$e0"
else echo "SKIP  set PI_SERVER_LOG to check the server log"; fi

echo "--- rollback"
$P -1 -f $RB || { echo "FAIL  rollback did not run"; exit 1; }
fp > /tmp/pi_fp_rb.txt || { echo "FAIL  fingerprint query failed"; exit 1; }
ok "data unchanged by rollback" "$(data)" "$D0"
d=$(diff /tmp/pi_fp_pre.txt /tmp/pi_fp_rb.txt | head -20); ok "earlier functions, search paths, permissions, triggers, policies, constraints and grants are exactly as before" "$d" ""
echo "    left behind: $($P -c "select string_agg(c.relname, ' ' order by c.relname) from pg_class c where c.relnamespace='public'::regnamespace and c.relkind in ('r','v') and c.relname like 'pi\_%' and c.relname not in ($PRE_TABLES)")"
ok "registries are kept after rollback" "$($P -c "select count(distinct competitor_product_id) from pi_competitor_protected_evidence")" "2"
out=$($P -c "set role authenticated; delete from pi_competitor_applications where competitor_product_id='27f1822c-4b9a-4196-ba84-1c0289f17a97'" 2>&1); ok "old fit lock still protects after rollback" "$($P -c "select count(*) from pi_competitor_applications")" "1"
$P -1 -f $MIG15 && ok "can be applied again after rollback" "$(data)" "$D0"
[ $fail = 0 ] && echo "REHEARSAL PASSED" || { echo "REHEARSAL FAILED"; exit 1; }
