import { test, before, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { tick } from '../../../functions/pi-research/engine.ts';
import { classify } from '../../../functions/pi-research/anthropic.ts';
import { ok, httpErr, scripted, findingsText, cfg, db, sql, asUser, seed, start, ageAll, isCompetitor, KEY, STAFF, STAFF2 } from './helpers.ts';

before(seed);
// every test starts with an empty queue so a failing test can never leak work into the next one
beforeEach(async () => { await sql(`update pi_jobs set status = 'cancelled', cancel_requested = true where status in ('queued','running'); update pi_job_steps set status = 'skipped' where status in ('queued','running'); update pi_projects set status = 'cancelled' where status in ('queued','running')`); });

const URL1 = 'https://parts.example/4h0616571a';
const QUOTE = 'Audi 4H0 616 571 A height sensor link, length 155 mm, ball socket end';
const finding = (o: Record<string, unknown> = {}) => ({ part_number: '4H0 616 571 A', part_kind: 'oem', manufacturer: 'Audi', position: 'front', link_function: 'ride_height_sensor', component: 'link_rod',
  specs: { length_mm: 155, end_fitting: 'ball socket' }, source_kind: 'retailer', source_url: URL1, quote: QUOTE, ...o });
// a result page whose cited text contains each finding's quote (so the quotes count as verified)
const good = (findings: any[], extra: Record<string, unknown> = {}) => ok({ results: [{ url: URL1, title: 'Parts shop' }], citations: findings.map((f) => ({ url: f.source_url ?? URL1, cited_text: f.quote })), text: findingsText(findings), ...extra });
const one = (c: ReturnType<typeof cfg>) => tick(db, c, 1);          // a 1 ms budget runs exactly one step

/** run the worker until the queue is idle (aging backoffs between rounds) */
async function drain(c: ReturnType<typeof cfg>, max = 40) {
  const all = [];
  for (let i = 0; i < max; i++) {
    await ageAll(); const s = await tick(db, c, 20_000); all.push(s);
    if (s.idle && Number(await sql(`select count(*) from pi_job_steps st join pi_jobs j on j.id = st.job_id where j.status in ('queued','running') and not j.cancel_requested and st.status = 'queued'`)) === 0) break;
  }
  return all;
}
const job = async (id: string) => JSON.parse(await sql(`select to_jsonb(j) from pi_jobs j where id = '${id}'`));
const steps = async (id: string) => JSON.parse(await sql(`select coalesce(jsonb_agg(to_jsonb(s) order by seq), '[]') from pi_job_steps s where job_id = '${id}'`));
const kind = (ss: any[], k: string) => ss.find((s) => s.kind === k);
const count = async (q: string) => Number(await sql(q));

test('full pipeline with mocked sources: plan -> OEM search -> competitors -> cross-reference -> opportunity -> report', async () => {
  const { fetchFn, calls } = scripted((r) => (isCompetitor(r) ? ok({ results: [{ url: 'https://rival.example/x', title: 'Rival' }], text: findingsText([]) }) : good([finding()])));
  const j = await start({ make: 'Audi', model: 'A4 pipeline', chassis_code: 'B9', year_from: 2017, year_to: 2023, suspension_system: 'air' });
  await drain(cfg(fetchFn));
  const ss = await steps(j.job_id);
  assert.deepEqual(ss.map((s: any) => s.kind), ['plan', 'oem_search', 'competitor_search', 'crossref', 'opportunity', 'report']);
  assert.ok(ss.every((s: any) => s.status === 'completed'), JSON.stringify(ss.map((s: any) => [s.kind, s.status, s.error])));
  assert.equal((await job(j.job_id)).status, 'completed');
  assert.equal(calls.length, 2, 'exactly one OEM search and one competitor search call');
  assert.equal(calls[0].body.tools[0].type, 'web_search_20250305');
  // knowledge base
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm = '4H0616571A'`), 1);
  assert.equal(await count(`select count(*) from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '4H0616571A' and cs.spec_key = 'length_mm' and cs.value_num = 155`), 1);
  assert.equal(await sql(`select e.evidence_type || ':' || e.confidence from pi_evidence e join pi_sources s on s.id = e.source_id where s.url = '${URL1}' limit 1`), 'retailer:70', 'untrusted retailer evidence is capped at 70');
  assert.equal(await sql(`select outcome from pi_research_coverage rc join pi_vehicles v on v.id = rc.vehicle_id where v.model = 'A4 pipeline' and topic = 'oem_links'`), 'completed');
  assert.equal(await sql(`select outcome from pi_research_coverage rc join pi_vehicles v on v.id = rc.vehicle_id where v.model = 'A4 pipeline' and topic = 'competitors'`), 'no_results', 'a competitor search that found nothing is recorded as no_results, not as never searched');
  assert.equal(kind(ss, 'oem_search').outcome, 'completed');
  assert.equal(kind(ss, 'opportunity').outcome, 'unverified', 'opportunity stays unverified while price/complexity/population inputs are missing');
  assert.equal(await sql(`select status from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A4 pipeline'`), 'unverified', 'research output is never verified');
});

test('nothing is accepted without grounding: invented URL, number missing from quote, wrong link function, unverified quote', async () => {
  const findings = [
    finding({ part_number: 'GHOST 111 222', source_url: 'https://never-searched.example/p', quote: 'GHOST 111 222 length 100 mm' }),                  // URL not in results
    finding({ part_number: '4H0 616 571 B', quote: 'Audi 4H0 616 571 B link, length 155 mm', specs: { length_mm: 999 } }),                          // quote not in citation -> url_only; 999 never accepted
    finding({ part_number: '8K0 941 273 A', link_function: 'headlight_leveling', quote: 'headlight leveling sensor link 8K0 941 273 A length 90 mm' }),   // wrong function
    finding({ part_number: '4H0 616 571 C', specs: { length_mm: 777 }, quote: 'Audi 4H0 616 571 C height sensor link, ball socket end' }),         // verified quote, but 777 is not in it
    finding({ part_number: 'NOTINQUOTE 99', quote: 'Audi 4H0 616 571 A height sensor link, length 155 mm, ball socket end' }),                      // part number not in quote
  ];
  const { fetchFn } = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : ok({ results: [{ url: URL1, title: 'Parts shop' }], citations: [{ url: URL1, cited_text: QUOTE }, { url: URL1, cited_text: 'Audi 4H0 616 571 C height sensor link, ball socket end' }], text: findingsText(findings) })));
  const j = await start({ make: 'Audi', model: 'A4 grounding' });
  await drain(cfg(fetchFn));
  const out = kind(await steps(j.job_id), 'oem_search').output;
  assert.equal(out.accepted, 2, JSON.stringify(out));            // 571 B (url_only) and 571 C (verified, spec dropped)
  assert.ok(out.rejected.some((r: string) => r.includes('did not appear in the search results')));
  assert.ok(out.rejected.some((r: string) => r.includes('wrong function')));
  assert.ok(out.rejected.some((r: string) => r.includes('not present in the quote')));
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm in ('GHOST111222', '8K0941273A', 'NOTINQUOTE99')`), 0, 'rejected findings leave no rows');
  assert.equal(await count(`select count(*) from pi_component_specs where value_num in (999, 777)`), 0, 'numbers that are not in the quote are never stored');
  assert.equal(await sql(`select e.evidence_type || ':' || e.confidence from pi_evidence e where e.claim like '4H0616571B%' or e.claim like '4H0 616 571 B%' limit 1`), 'ai_summary:30', 'a finding whose quote is not in the cited text is an AI summary; with no verified passage its class is unknown, so the cap is 30');
  assert.ok(out.dropped_specs >= 2, 'numbers not in the quote were dropped (999 from the unverified quote, 777 from the verified one)');
  assert.equal(out.outcome, 'unverified');
});

test('search outcome classes are distinguished', () => {
  const base = { searches: 1, resultCount: 3, errors: [] as string[], accepted: 2, rejected: 0, conflicts: 0, unverified: 0 };
  assert.equal(classify(base), 'completed');
  assert.equal(classify({ ...base, searches: 0 }), 'search_failed', 'the model never searched');
  assert.equal(classify({ ...base, resultCount: 0, errors: ['invalid_input'], accepted: 0 }), 'search_failed');
  assert.equal(classify({ ...base, resultCount: 0, errors: ['unavailable'], accepted: 0 }), 'source_unavailable');
  assert.equal(classify({ ...base, resultCount: 0, accepted: 0 }), 'no_results');
  assert.equal(classify({ ...base, accepted: 0, rejected: 0 }), 'no_results', 'results but no findings');
  assert.equal(classify({ ...base, conflicts: 1 }), 'conflicting');
  assert.equal(classify({ ...base, unverified: 1 }), 'unverified');
  assert.equal(classify({ ...base, accepted: 0, rejected: 2 }), 'unverified');
  assert.equal(classify({ ...base, resultCount: 0, errors: ['unavailable', 'invalid_input'], accepted: 0 }), 'search_failed', 'precedence: failed beats unavailable');
});

test('no results: recorded as no_results, never as success and never as invented data', async () => {
  const { fetchFn } = scripted(() => ok({ results: [], text: findingsText([]) }));
  const j = await start({ make: 'Audi', model: 'A4 noresults' });
  await drain(cfg(fetchFn));
  const s = kind(await steps(j.job_id), 'oem_search');
  assert.equal(s.outcome, 'no_results');
  assert.equal(await sql(`select outcome from pi_research_coverage rc join pi_vehicles v on v.id = rc.vehicle_id where v.model = 'A4 noresults' and topic = 'oem_links'`), 'no_results');
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A4 noresults'`), 0);
});

test('source unavailable: retried with backoff, job fails after the last attempt, coverage says source_unavailable', async () => {
  let n = 0;
  const { fetchFn } = scripted(() => { n++; return ok({ results: [], error: 'unavailable' }); });
  const j = await start({ make: 'Audi', model: 'A4 unavailable' });
  await drain(cfg(fetchFn));
  const s = kind(await steps(j.job_id), 'oem_search');
  assert.equal(s.status, 'failed'); assert.equal(s.attempts, 3); assert.equal(s.outcome, 'source_unavailable'); assert.equal(n, 3);
  assert.equal((await job(j.job_id)).status, 'failed');
  assert.equal(await sql(`select outcome from pi_research_coverage rc join pi_vehicles v on v.id = rc.vehicle_id where v.model = 'A4 unavailable' and topic = 'oem_links'`), 'source_unavailable');
});

test('search failed: the model never used the search tool', async () => {
  const { fetchFn } = scripted(() => ok({ searches: 0, results: [], text: findingsText([finding()]) }));
  const j = await start({ make: 'Audi', model: 'A4 neversearched' });
  await drain(cfg(fetchFn));
  const s = kind(await steps(j.job_id), 'oem_search');
  assert.equal(s.status, 'failed'); assert.equal(s.outcome, 'search_failed');
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm = '4H0616571A' and id in (select part_number_id from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A4 neversearched')`), 0, 'findings from an unsearched answer are not trusted');
});

test('pause_turn: a long search is paused, saved on the step, resumed later, and costs one attempt', async () => {
  let n = 0;
  const { fetchFn, calls } = scripted((r) => {
    if (isCompetitor(r)) return ok({ text: findingsText([]) });
    n++;
    return n === 1 ? ok({ results: [{ url: URL1, title: 'Parts shop' }], text: 'thinking...', stop: 'pause_turn' }) : good([finding({ part_number: '4H0 616 571 D', quote: QUOTE.replace('571 A', '571 D') })]);
  });
  const j = await start({ make: 'Audi', model: 'A4 pause' });
  const c = cfg(fetchFn, { maxSearchRounds: 1 });                     // force a pause after the first round
  await drain(c);
  const s = kind(await steps(j.job_id), 'oem_search');
  assert.equal(s.status, 'completed'); assert.equal(s.attempts, 1, 'pause/resume does not use up an attempt');
  assert.equal(s.input.defers, 1);
  const resumed = calls.find((x) => x.body.messages.length > 1);
  assert.ok(resumed, 'the second request continues the same conversation'); assert.equal(resumed!.body.messages[1].role, 'assistant');
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm = '4H0616571D'`), 1);
});

test('HTTP errors: 429 waits without using an attempt, 529 retries with backoff, 401 stops immediately; the key never reaches the log', async () => {
  let n = 0;
  const f429 = scripted(() => { n++; return n === 1 ? httpErr(429, '{}', { 'retry-after': '45' }) : ok({ results: [], text: findingsText([]) }); });
  const j1 = await start({ make: 'Audi', model: 'A4 http429' });
  await drain(cfg(f429.fetchFn));
  const s1 = kind(await steps(j1.job_id), 'oem_search');
  assert.equal(s1.status, 'completed'); assert.equal(s1.attempts, 1);

  let m = 0;
  const f529 = scripted(() => { m++; return m < 3 ? httpErr(529) : ok({ results: [], text: findingsText([]) }); });
  const j2 = await start({ make: 'Audi', model: 'A4 http529' });
  await drain(cfg(f529.fetchFn));
  const s2 = kind(await steps(j2.job_id), 'oem_search');
  assert.equal(s2.status, 'completed'); assert.equal(s2.attempts, 3, '529 twice then success on attempt 3');

  const f401 = scripted(() => httpErr(401, `{"error":"invalid x-api-key ${KEY}"}`));
  const j3 = await start({ make: 'Audi', model: 'A4 http401' });
  await drain(cfg(f401.fetchFn));
  const s3 = kind(await steps(j3.job_id), 'oem_search');
  assert.equal(s3.status, 'failed'); assert.equal(s3.attempts, 1, 'a rejected key is not retried');
  assert.equal(await count(`select count(*) from pi_job_log where message like '%${KEY}%' or detail::text like '%${KEY}%'`), 0, 'the API key is never written to the log');
  assert.ok(await count(`select count(*) from pi_job_log where job_id = '${j3.job_id}' and level = 'error'`) >= 1);
});

test('missing server key: fails clearly without calling anything', async () => {
  const f = scripted(() => ok());
  const j = await start({ make: 'Audi', model: 'A4 nokey' });
  await drain(cfg(f.fetchFn, { apiKey: null }));
  assert.equal(f.calls.length, 0);
  const s = kind(await steps(j.job_id), 'oem_search');
  assert.equal(s.status, 'failed'); assert.match(s.error, /not configured/);
});

test('timeout: a hung request is aborted and retried', async () => {
  let n = 0;
  const hang = (async (_u: any, init: any) => { n++; if (n === 1) await new Promise((_, rej) => init.signal.addEventListener('abort', () => rej(Object.assign(new Error('aborted'), { name: 'AbortError' })))); return ok({ results: [], text: findingsText([]) }); }) as unknown as typeof fetch;
  const j = await start({ make: 'Audi', model: 'A4 timeout' });
  const t0 = Date.now(); await drain(cfg(hang, { stepTimeoutMs: 300 }));
  const s = kind(await steps(j.job_id), 'oem_search');
  assert.equal(s.status, 'completed'); assert.equal(s.attempts, 2); assert.ok(Date.now() - t0 < 10_000);
  assert.ok(await count(`select count(*) from pi_job_log where job_id = '${j.job_id}' and message like '%timed out%'`) >= 1);
});

test('rate limit: the step waits instead of failing', async () => {
  const f = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : good([finding({ part_number: '4H0 616 571 E', quote: QUOTE.replace('571 A', '571 E') })])));
  await sql(`delete from pi_rate_limits`);
  const j = await start({ make: 'Audi', model: 'A4 ratelimit' });
  const c = cfg(f.fetchFn, { rateLimitPerMinute: 1 });
  await ageAll(); const s = await tick(db, c, 20_000);                 // plan, then OEM search takes the only token, then the competitor search must wait
  assert.equal(s.failed, 0); assert.equal(s.deferred, 1, JSON.stringify(s));
  const ss = await steps(j.job_id);
  assert.equal(kind(ss, 'oem_search').status, 'completed');
  assert.equal(kind(ss, 'competitor_search').status, 'queued'); assert.equal(kind(ss, 'competitor_search').attempts, 0, 'waiting for the rate limit uses no attempt');
  await sql(`delete from pi_rate_limits`); await drain(c);
  assert.equal((await job(j.job_id)).status, 'completed');
});

test('duplicate execution: two workers draining at once complete every step exactly once', async () => {
  const f = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : good([finding({ part_number: '4H0 616 571 F', quote: QUOTE.replace('571 A', '571 F') })])));
  const j = await start({ make: 'Audi', model: 'A4 duplicate' });
  const a = cfg(f.fetchFn), b = cfg(f.fetchFn);
  for (let i = 0; i < 12; i++) { await ageAll(); const [x, y] = await Promise.all([tick(db, a, 20_000), tick(db, b, 20_000)]); if (x.idle && y.idle) break; }
  const ss = await steps(j.job_id);
  assert.ok(ss.every((s: any) => s.status === 'completed' && s.attempts === 1), JSON.stringify(ss.map((s: any) => [s.kind, s.status, s.attempts])));
  assert.equal(f.calls.length, 2, 'each search ran once');
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm = '4H0616571F'`), 1);
});

test('crash after writing but before reporting: the lease expires, another worker redoes the step, no duplicates', async () => {
  const f = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : good([finding({ part_number: '4H0 616 571 G', quote: QUOTE.replace('571 A', '571 G') })])));
  const j = await start({ make: 'Audi', model: 'A4 crash' });
  let dead = false;
  const flaky = { rpc: async (name: string, p: unknown) => { if (dead) throw new Error('process is gone'); if (name === 'pi_complete_step' && (p as any).output?.accepted !== undefined) { dead = true; throw new Error('worker killed'); } return db.rpc(name, p); } };
  const c = cfg(f.fetchFn, { leaseSeconds: 60 });
  await ageAll(); await tick(flaky, c, 20_000).catch(() => {});          // plan completes; OEM search writes its data, then the worker dies before reporting
  const crashed = dead;
  assert.ok(crashed);
  assert.equal(kind(await steps(j.job_id), 'oem_search').status, 'running', 'the dead worker still holds the step');
  assert.equal(await tick(db, c, 20_000).then((s) => s.claimed), 0, 'nobody else may take it while the lease is valid');
  await sql(`update pi_job_steps set lease_expires_at = now() - interval '1 second' where job_id = '${j.job_id}' and status = 'running'`);
  await drain(c);
  assert.equal((await job(j.job_id)).status, 'completed');
  assert.equal(kind(await steps(j.job_id), 'oem_search').attempts, 2);
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm = '4H0616571G'`), 1);
  assert.equal(await count(`select count(*) from pi_evidence e where e.claim like '4H0 616 571 G%' or e.claim like '4H0616571G%'`), 1, 'the repeated step re-used the evidence row');
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A4 crash'`), 1);
});

test('cancellation: nothing runs after a cancel', async () => {
  const f = scripted(() => good([finding({ part_number: '4H0 616 571 H', quote: QUOTE.replace('571 A', '571 H') })]));
  const j = await start({ make: 'Audi', model: 'A4 cancel' });
  const c = cfg(f.fetchFn);
  await ageAll(); await one(c);                                          // plan done
  await asUser(STAFF, `select pi_cancel_job('${j.job_id}')`);
  await drain(c);
  assert.equal(f.calls.length, 0, 'no searches after cancellation');
  assert.equal((await job(j.job_id)).status, 'cancelled');
  await assert.rejects(asUser(STAFF2, `select pi_cancel_job('${j.job_id}')`), /not permitted|42501|row-level/i, 'another employee cannot cancel it');
});

test('job timeout stops a runaway job but keeps finished work', async () => {
  const f = scripted(() => good([finding({ part_number: '4H0 616 571 J', quote: QUOTE.replace('571 A', '571 J') })]));
  const j = await start({ make: 'Audi', model: 'A4 jobtimeout' });
  const c = cfg(f.fetchFn);
  await ageAll(); await one(c);
  await sql(`update pi_jobs set timeout_at = now() - interval '1 minute' where id = '${j.job_id}'`);
  await drain(c);
  assert.equal((await job(j.job_id)).status, 'failed'); assert.equal((await job(j.job_id)).error, 'job timed out');
  assert.equal(f.calls.length, 0);
});

test('conflicting sources: both values are kept and the outcome says conflicting', async () => {
  const urlB = 'https://other.example/link';
  const qB = 'Audi 4H0 616 571 K height sensor link, length 160 mm, ball socket end';
  const qA = 'Audi 4H0 616 571 K height sensor link, length 155 mm, ball socket end';
  let n = 0;
  const f = scripted((r) => { if (isCompetitor(r)) return ok({ text: findingsText([]) }); n++;
    return n === 1 ? ok({ results: [{ url: URL1, title: 'A' }], citations: [{ url: URL1, cited_text: qA }], text: findingsText([finding({ part_number: '4H0 616 571 K', quote: qA })]) })
                   : ok({ results: [{ url: urlB, title: 'B' }], citations: [{ url: urlB, cited_text: qB }], text: findingsText([finding({ part_number: '4H0 616 571 K', specs: { length_mm: 160 }, source_url: urlB, quote: qB })]) }); });
  const j1 = await start({ make: 'Audi', model: 'A4 conflict one' }); await drain(cfg(f.fetchFn));
  const j2 = await start({ make: 'Audi', model: 'A4 conflict two' }); await drain(cfg(f.fetchFn));
  assert.equal(kind(await steps(j2.job_id), 'oem_search').outcome, 'conflicting');
  assert.equal(await count(`select count(*) from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '4H0616571K' and cs.spec_key = 'length_mm'`), 2, 'both values kept');
  assert.equal(await count(`select count(*) from pi_spec_conflicts c join pi_part_numbers p on p.id = c.part_number_id where p.number_norm = '4H0616571K'`), 1);
});

test('re-running research reuses stored knowledge instead of duplicating it', async () => {
  const f = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : good([finding({ part_number: '4H0 616 571 L', quote: QUOTE.replace('571 A', '571 L') })])));
  const a = await start({ make: 'Audi', model: 'A4 reuse' }); await drain(cfg(f.fetchFn));
  const before = await count(`select count(*) from pi_evidence`);
  const b = await start({ make: 'Audi', model: 'A4 reuse', known_part_numbers: ['4H0 616 571 L'] }); await drain(cfg(f.fetchFn));
  assert.equal(await count(`select count(*) from pi_evidence`), before, 'same claim from the same source: no new evidence row');
  assert.equal(await count(`select count(*) from pi_vehicles where model = 'A4 reuse'`), 1);
  assert.equal(kind(await steps(b.job_id), 'plan').output.reused_parts, 1, 'the plan step found the stored part');
  assert.equal(await count(`select retrieval_count from pi_sources where url = '${URL1}'`) >= 2, true, 'source retrieval count increased');
  void a;
});

test('cross-reference against our own OEM part: strong evidence on one side lets matching dimensions be direct; still unverified', async () => {
  // our product replaces OEM part OUR-OEM-0001 (measured by us); research finds a part with the same length and end fitting
  await sql(`
    insert into pi_products (category_id, name, kind, tgk_sku, subtype) select id, 'TGK test link', 'tgk', 'TGK-LL-9001', 'ride_height_link' from pi_categories where slug = 'air-suspension-lowering-links' on conflict do nothing;
    insert into pi_part_numbers (number, kind) values ('OUR-OEM-0001', 'oem') on conflict do nothing;
    insert into pi_product_oem_refs select p.id, n.id from pi_products p, pi_part_numbers n where p.tgk_sku = 'TGK-LL-9001' and n.number = 'OUR-OEM-0001' on conflict do nothing;
    with e as (insert into pi_evidence (evidence_type, claim, confidence) values ('measurement', 'OUR-OEM-0001 measured 155 mm', 95) returning id),
         e2 as (insert into pi_evidence (evidence_type, claim, confidence) values ('measurement', 'OUR-OEM-0001 end fitting ball socket', 95) returning id)
    insert into pi_component_specs (part_number_id, spec_key, value_num, value_text, unit, evidence_id)
      select n.id, 'length_mm', 155, null, 'mm', e.id from pi_part_numbers n, e where n.number = 'OUR-OEM-0001'
      union all select n.id, 'end_fitting', null, 'ball socket', null, e2.id from pi_part_numbers n, e2 where n.number = 'OUR-OEM-0001';`);
  const f = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : good([finding({ part_number: '4H0 616 571 M', quote: QUOTE.replace('571 A', '571 M') })])));
  const j = await start({ make: 'Audi', model: 'A4 xref' }); await drain(cfg(f.fetchFn));
  const out = kind(await steps(j.job_id), 'crossref').output;
  assert.equal(out.direct_interchange, 1, JSON.stringify(out));
  assert.equal(await sql(`select c.relation || ':' || c.status from pi_crossrefs c join pi_part_numbers a on a.id in (c.left_part_id, c.right_part_id) where a.number_norm = '4H0616571M'`), 'direct_interchange:unverified', 'the engine proposes; an administrator verifies');
});

// ------------------------------------------------------------------------------------------------ Phase 6 fixes, end to end on real Postgres with a scripted Anthropic
const P6 = {
  link: 'https://parts.example/4h0616571a',
  xenonUrl: 'https://shop.example/xenon-autoleveling-kits/4h0941309c',
  titleUrl: 'https://shop.example/p/4h0941286g',
  pageTitleUrl: 'https://shop.example/p/8k0941273',
  sensorOnly: 'https://used.example/4m0907503',
  assembly: 'https://aerosus.example/4h0941310c',
  unknown: 'https://shop.example/8w0941285a',
};
test('Phase 6: OEM findings - headlight pages rejected by URL, result title and page title; sensor-only rejected; sensor-with-link kept apart; unknown stays unverified', async () => {
  const q = { link: QUOTE, xenon: '4H0941309C Audi A8 Suspension Height Sensor - Rear Left', title: 'Audi 4H0941286G suspension height sensor link rod', page: 'Audi 8K0941273 height sensor link rod rear',
              sensor: 'Rear air suspension level height sensor 4M0907503 taken from Audi A4', assembly: 'Package includes: Level sensor with linkages 4H0941310C Audi A8 rear right', unknown: 'Ride height part 8W0941285A Audi A4 rear, length 99 mm' };
  const findings = [
    finding(),
    finding({ part_number: '4H0941309C', component: 'sensor_with_link', source_url: P6.xenonUrl, quote: q.xenon, specs: {} }),
    finding({ part_number: '4H0941286G', component: 'link_rod', source_url: P6.titleUrl, quote: q.title, specs: {} }),
    finding({ part_number: '8K0941273', component: 'link_rod', source_url: P6.pageTitleUrl, quote: q.page, specs: {} }),
    finding({ part_number: '4M0907503', component: 'sensor_only', source_url: P6.sensorOnly, quote: q.sensor, specs: {} }),
    finding({ part_number: '4H0941310C', component: 'link_rod', source_url: P6.assembly, quote: q.assembly, specs: {}, position: 'rear right' }),   // model says link; the text says sensor assembly
    finding({ part_number: '8W0941285A', component: undefined, source_url: P6.unknown, quote: q.unknown, specs: { length_mm: 99 }, position: 'rear' }),      // no component given
  ];
  const results = [{ url: URL1, title: 'Parts shop' }, { url: P6.xenonUrl, title: 'Level sensor 4H0941309C' }, { url: P6.titleUrl, title: 'Headlight Level Sensor 4H0941286G' }, { url: P6.pageTitleUrl, title: 'Sensor 8K0941273' },
                   { url: P6.sensorOnly, title: 'Used part' }, { url: P6.assembly, title: 'Audi A8 level sensor' }, { url: P6.unknown, title: 'Audi A4 ride height' }];
  const citations = findings.map((f) => ({ url: f.source_url, cited_text: f.quote, title: f.source_url === P6.pageTitleUrl ? 'Leuchtweitenregulierung Sensor hinten' : '' }));
  const { fetchFn } = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : ok({ results, citations, text: findingsText(findings) })));
  const j = await start({ make: 'Audi', model: 'A4 phase6 oem' });
  await drain(cfg(fetchFn));
  const out = kind(await steps(j.job_id), 'oem_search').output;
  assert.equal(out.accepted, 3, JSON.stringify(out));                     // link rod, sensor-with-link (reclassified), unknown
  const rej = out.rejected.join(' | ');
  assert.match(rej, /headlight \/ lighting leveling page \(URL\)/); assert.match(rej, /\(search result title\)/); assert.match(rej, /\(page title\)/);
  assert.match(rej, /sensor only - not a lowering-link application/);
  assert.equal(out.sensor_with_link, 1); assert.equal(out.unknown_component, 1);
  const comps = await sql(`select string_agg(pn.number_norm || ':' || coalesce(vp.component, 'null') || ':' || vp.position, ',' order by pn.number_norm) from pi_vehicle_parts vp join pi_part_numbers pn on pn.id = vp.part_number_id join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A4 phase6 oem'`);
  assert.equal(comps, '4H0616571A:link_rod:front,4H0941310C:sensor_with_link:rear_right,8W0941285A:unknown:rear', 'sensor assembly kept separate from links; unknown recorded as unknown');
  assert.equal(await count(`select count(*) from pi_part_numbers where number_norm in ('4H0941309C','4H0941286G','8K0941273','4M0907503')`), 0, 'rejected parts leave no rows');
  assert.ok(Number(await sql(`select e.confidence from pi_evidence e where e.claim like '8W0941285A%'`)) <= 30, 'unknown component evidence is capped at 30');
  assert.equal(await count(`select count(*) from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '8W0941285A'`), 0, 'no dimensions are stored for a part of unknown kind');
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_evidence e on e.id = vp.evidence_id join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A4 phase6 oem'`), 3, 'each vehicle part points at the evidence behind it');
  assert.equal(out.outcome, 'unverified', 'an unknown classification keeps the step unverified');
  const xr = kind(await steps(j.job_id), 'crossref');
  assert.ok(xr, 'cross-reference step ran');
});

test('Phase 6: competitors - TGK Motorsport and Nemesis Autosport excluded; sensors and unclassified items are not lowering links; the opportunity step refuses to score thin data', async () => {
  const cf = (o: Record<string, unknown>) => ({ name: 'x', manufacturer: 'Acme', part_number: null, price: null, currency: 'USD', fits_vehicle: true, component: 'link_rod', link_function: 'ride_height_sensor', ...o });
  const rivals = [
    cf({ name: 'Racingline Lowering Links VWR436000', manufacturer: 'Racingline', part_number: 'VWR436000', price: 199, source_url: 'https://racing.example/links', quote: 'VWR436000 Air Suspension Lowering Links, adjustable rods, $199.00 USD', identity_quote: 'VWR436000 Air Suspension Lowering Links', price_quote: '$199.00 USD' }),
    cf({ name: 'TGK Motorsport Lowering Links - Audi D4', manufacturer: 'TGK Motorsport', price: 249, source_url: 'https://www.nemesisautosport.com/products/tgk-motorsport-d4-lowering-links', quote: 'TGK Motorsport lowering links, direct replacement links $249.00' }),
    cf({ name: 'Nemesis Link Kit', price: 150, source_url: 'https://nemesisautosport.com/products/other-link', quote: 'Nemesis lowering link kit for Audi, price $150.00' }),
    cf({ name: 'Level sensor with linkages', price: 99, source_url: 'https://sensors.example/s1', quote: 'Level sensor with linkages 4H0941310C price $99.00' }),
    cf({ name: 'Mystery ride height part', component: undefined, price: 80, source_url: 'https://sensors.example/s2', quote: 'Mystery ride height part 123, price $80.00' }),
  ];
  const rres = rivals.map((r) => ({ url: r.source_url as string, title: 'Rival' }));
  const rcit = rivals.map((r) => ({ url: r.source_url as string, cited_text: r.quote as string }));
  const { fetchFn } = scripted((r) => (isCompetitor(r) ? ok({ results: rres, citations: rcit, text: findingsText(rivals) }) : good([finding()])));
  const j = await start({ make: 'Audi', model: 'A4 phase6 comp', suspension_system: 'air' });
  await drain(cfg(fetchFn));
  const ss = await steps(j.job_id); const cs = kind(ss, 'competitor_search').output; const op = kind(ss, 'opportunity');
  assert.equal(cs.competitors, 3, JSON.stringify(cs)); assert.equal(cs.excluded_tgk, 2);   // 1 genuine link + 2 restricted records (sensor assembly, unproven class)
  assert.deepEqual(cs.components, { link_rod: 1, sensor_with_link: 1, unknown: 1 });
  const rej = cs.rejected.join(' | ');
  assert.match(rej, /TGK-owned product or storefront/); 
  assert.equal(await sql(`select string_agg(cp.name || ':' || coalesce(cp.price::text, 'none') || ':' || cp.component, ',' order by cp.name) from pi_competitor_products cp where cp.source_id in (select id from pi_sources where url like '%racing.example%' or url like '%sensors.example%')`),
    'Level sensor with linkages:none:sensor_with_link,Mystery ride height part:none:unknown,Racingline Lowering Links VWR436000:199.00:link_rod', 'sensor assemblies and unproven products are stored with their class and NO price; the real link keeps its verified price');
  assert.equal(await count(`select count(*) from pi_competitor_applications ca join pi_vehicles v on v.id = ca.vehicle_id where v.model = 'A4 phase6 comp'`), 0, 'the page never names the target vehicle, so no fitment link is recorded');
  assert.equal(await count(`select count(*) from pi_competitor_products where name ilike '%tgk%' or url ilike '%nemesis%'`), 0, 'no TGK / Nemesis row exists');
  // the gate: one verified price, no reference price / complexity / population -> no opportunity, no score, and the reasons are listed
  assert.equal(op.status, 'completed'); assert.equal(op.outcome, 'unverified');
  assert.equal(op.output.stored_opportunities, 0); assert.equal(op.output.scores_generated, 0);
  assert.equal(await count(`select count(*) from pi_opportunities where project_id = '${j.project_id}'`), 0, 'no opportunity row was written');
  assert.equal(op.output.groups, 0, 'no part has fitment confirmed for the target vehicle, so there is nothing to group or score');
  assert.ok(!/"score"/.test(JSON.stringify(op.output)), 'the step output carries no score');
});

test('Phase 6: trusted sources - audi.com / volkswagen.com / parts.audiusa.com / ecstuning.com / fcpeuro.com; a retailer is never manufacturer evidence', async () => {
  assert.equal(await sql(`select string_agg(domain || '=' || source_type, ',' order by domain) from pi_trusted_domains where domain in ('audi.com','parts.audiusa.com','volkswagen.com','ecstuning.com','fcpeuro.com')`),
    'audi.com=manufacturer,ecstuning.com=retailer,fcpeuro.com=retailer,parts.audiusa.com=oem_catalog,volkswagen.com=manufacturer');
  const U = { audi: 'https://www.audi.com/en/parts/4h0941310c', cat: 'https://parts.audiusa.com/p/4h0941285g', ecs: 'https://www.ecstuning.com/b-ecs-parts/air-suspension-lowering/', fcp: 'https://www.fcpeuro.com/products/lowering-link-audi-a8', other: 'https://blog.example/lowering-link-4h0941286g' };
  const mk = (pn: string, url: string, kindClaim: string) => finding({ part_number: pn, source_url: url, source_kind: kindClaim, specs: {}, quote: `Audi ${pn} adjustable lowering link rod rear`, position: 'rear' });
  const findings = [mk('4H0941310C', U.audi, 'retailer'), mk('4H0941285G', U.cat, 'retailer'), mk('4H0941285H', U.ecs, 'manufacturer'), mk('4H0941286G', U.fcp, 'manufacturer'), mk('4H0941286H', U.other, 'manufacturer')];
  const { fetchFn } = scripted((r) => (isCompetitor(r) ? ok({ text: findingsText([]) }) : ok({ results: findings.map((f) => ({ url: f.source_url, title: 'Audi lowering link' })), citations: findings.map((f) => ({ url: f.source_url, cited_text: f.quote })), text: findingsText(findings) })));
  const j = await start({ make: 'Audi', model: 'A8 phase6 trust' });
  await drain(cfg(fetchFn));
  assert.equal(kind(await steps(j.job_id), 'oem_search').output.accepted, 5);
  const t = await sql(`select string_agg(split_part(split_part(e.claim, ':', 1), ' ', 1) || '=' || e.evidence_type || ':' || e.confidence, ',' order by e.claim) from pi_evidence e where e.project_id = '${j.project_id}'`);
  assert.equal(t, '4H0941285G=oem_doc:85,4H0941285H=retailer:70,4H0941286G=retailer:70,4H0941286H=ai_summary:55,4H0941310C=manufacturer:85',
    'manufacturer / OEM-catalog domains give manufacturer / OEM evidence; ECS and FCP Euro stay retailer even when the model says manufacturer; an unlisted blog claiming manufacturer can only be an AI summary (never manufacturer or OEM evidence)');
});
