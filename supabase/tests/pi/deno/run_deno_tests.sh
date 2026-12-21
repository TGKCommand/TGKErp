#!/usr/bin/env bash
# Runs the real pi-research edge function under real Deno against a local mock of Supabase. Needs `deno` on PATH (or DENO=/path).
set -uo pipefail
cd "$(dirname "$0")"; DENO=${DENO:-deno}; FN=../../../functions/pi-research/index.ts; fail=0
$DENO run -A mock_supabase.ts >/tmp/mock.log 2>&1 & M=$!
SUPABASE_URL=http://127.0.0.1:8791 SUPABASE_SERVICE_ROLE_KEY=service-key PI_TICK_SECRET=tick-secret-123 ANTHROPIC_API_KEY=sk-ant-fake DENO_SERVE_ADDRESS=tcp:127.0.0.1:8792 \
  $DENO run -A $FN >/tmp/fn.log 2>&1 & F=$!
trap 'kill $M $F 2>/dev/null' EXIT; sleep 6
code() { curl -s -o /tmp/resp.json -w '%{http_code}' -X POST "$@" http://127.0.0.1:8792/; }
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL: $1 (got $2, expected $3)"; fail=1; fi; }
check "GET is refused"                                    "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8792/)" 405
check "no credentials -> 401"                             "$(code)" 401
check "wrong tick secret -> 401"                          "$(code -H 'x-pi-tick-secret: nope')" 401
check "empty tick secret never matches"                   "$(code -H 'x-pi-tick-secret: ')" 401
check "invalid user token -> 401"                         "$(code -H 'authorization: Bearer bad')" 401
curl -s -X POST -d '[]' http://127.0.0.1:8791/__queue >/dev/null
check "correct tick secret on an empty queue -> 200"      "$(code -H 'x-pi-tick-secret: tick-secret-123')" 200
check "empty queue reports idle"                          "$(python3 -c "import json;print(json.load(open('/tmp/resp.json'))['idle'])")" True
# a queued 'report' step is claimed, run and reported complete through the real supabase-js client
curl -s -X POST -d '[{"step":{"id":"s1","job_id":"j1","seq":5,"kind":"report","input":{},"attempts":1,"max_attempts":3},"job":{"id":"j1","project_id":"p1","owner_id":"u"},"project":{"id":"p1","title":"t","research_type":"vehicle","category_id":null,"category_slug":null,"input":{},"depth":"full"}}]' http://127.0.0.1:8791/__queue >/dev/null
check "scheduler call runs a claimed step"                "$(code -H 'x-pi-tick-secret: tick-secret-123')" 200
check "the step was reported complete"                    "$(curl -s http://127.0.0.1:8791/__calls | python3 -c "import json,sys;print(any(c['path']=='pi_complete_step' and c['body']['p']['step_id']=='s1' for c in json.load(sys.stdin)))")" True
check "a user without a staff profile is refused (403)"   "$(code -H 'authorization: Bearer good-nonstaff')" 403
# a step with no Anthropic key configured must fail cleanly and never echo the key
kill $F; sleep 1
SUPABASE_URL=http://127.0.0.1:8791 SUPABASE_SERVICE_ROLE_KEY=service-key PI_TICK_SECRET=tick-secret-123 DENO_SERVE_ADDRESS=tcp:127.0.0.1:8792 $DENO run -A $FN >/tmp/fn.log 2>&1 & F=$!; sleep 5
curl -s -X POST -d '[{"step":{"id":"s2","job_id":"j2","seq":1,"kind":"oem_search","input":{"vehicle_id":"v","vehicle":{"make":"A","model":"B"},"numbers":[]},"attempts":1,"max_attempts":3},"job":{"id":"j2","project_id":"p2","owner_id":"u"},"project":{"id":"p2","title":"t","research_type":"vehicle","category_id":null,"category_slug":"air-suspension-lowering-links","input":{},"depth":"full"}}]' http://127.0.0.1:8791/__queue >/dev/null
code -H 'x-pi-tick-secret: tick-secret-123' >/dev/null
check "no key configured -> step failed without retry"    "$(curl -s http://127.0.0.1:8791/__calls | python3 -c "import json,sys;c=[x for x in json.load(sys.stdin) if x['path']=='pi_fail_step'];print(len(c)==1 and c[0]['body']['p']['retryable'] is False)")" True
[ "$fail" = 0 ] && echo "ALL DENO TESTS PASSED" || { echo "SOME DENO TESTS FAILED"; cat /tmp/fn.log | tail -20; exit 1; }
