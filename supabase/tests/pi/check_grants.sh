#!/usr/bin/env bash
# The test database must grant what the sandbox grants. $1 = a database with the migrations up to 004000 applied.
set -euo pipefail
cd "$(dirname "$0")"
psql -qXAt -v ON_ERROR_STOP=1 -d "$1" -c "select json_build_object(
 'tables', (select json_object_agg(c.relname||':'||r, concat(has_table_privilege(r,c.oid,'SELECT')::int,has_table_privilege(r,c.oid,'INSERT')::int,has_table_privilege(r,c.oid,'UPDATE')::int,has_table_privilege(r,c.oid,'DELETE')::int,has_table_privilege(r,c.oid,'TRUNCATE')::int)) from pg_class c join pg_namespace n on n.oid=c.relnamespace, unnest(array['anon','authenticated','service_role']) r where n.nspname='public' and c.relkind in ('r','v') and (c.relname like 'pi\_%' or c.relname='profiles')),
 'fns', (select json_object_agg(p.oid::regprocedure::text, concat(has_function_privilege('anon',p.oid,'execute')::int,has_function_privilege('authenticated',p.oid,'execute')::int,has_function_privilege('service_role',p.oid,'execute')::int)) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 'pi\_%'))" > /tmp/pi_test_perms.json
python3 -I - <<'PY'
import json,sys
a=json.load(open('sandbox_perms.json')); b=json.load(open('/tmp/pi_test_perms.json')); bad=[]; skipped=[]
for k in ('tables','fns'):
    for n in sorted(set(a[k])|set(b[k])):
        if n not in a[k] or n not in b[k]: skipped.append(n+(' only in sandbox' if n in a[k] else ' only in tests'))
        elif a[k][n]!=b[k][n]: bad.append(f'{n}: sandbox {a[k][n]} test {b[k][n]}')
print('not comparable:', skipped)
print('\n'.join(bad) if bad else f"PASS  grants match the sandbox snapshot ({len(a['tables'])} table/role pairs, {len(a['fns'])} functions)")
sys.exit(1 if bad else 0)
PY
