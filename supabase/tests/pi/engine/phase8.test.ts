// Phase 8 backend: real source-page verification, vehicle applicability, passage-based classification, project-scoped opportunities, competitor evidence.
// Pure logic first (no database), then the engine against a real throwaway Postgres with a scripted search tool and a stand-in page fetcher. Nothing here touches the internet.
import { test, before, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { tick } from '../../../functions/pi-research/engine.ts';
import { basisFor, passageOnPage, passageAround, classifyFromPassage, checkFindings, emptyState } from '../../../functions/pi-research/anthropic.ts';
import { urlProblem, robotsAllows, htmlToText, makePageFetch, USER_AGENT } from '../../../functions/pi-research/pagefetch.ts';
import { assessApplicability } from '../../../functions/pi-research/applicability.ts';
import { evaluate, prepareInputs } from '../../../functions/pi-research/opportunity.ts';
import { ok, scripted, findingsText, cfg, db, sql, seed, start, ageAll, isCompetitor, pages, page, refused } from './helpers.ts';

// ------------------------------------------------------------------------------------------------ pure: page fetching rules
test('pagefetch: only public https pages may be fetched (no internal hosts, IP literals, credentials, odd ports)', () => {
  for (const u of ['http://shop.example/p', 'https://localhost/x', 'https://127.0.0.1/x', 'https://10.0.0.5/a', 'https://192.168.1.1/a', 'https://169.254.169.254/latest', 'https://172.16.0.1/', 'https://[::1]/x',
                   'https://user:pw@shop.example/p', 'https://shop.example:8443/p', 'https://intranet/x', 'https://printer.local/x', 'https://8.8.8.8/x', 'ftp://shop.example/x', 'not a url'])
    assert.ok(urlProblem(u), u);
  for (const u of ['https://www.ecstuning.com/p/1', 'https://parts.audiusa.com/x?y=1']) assert.equal(urlProblem(u), null, u);
});
test('pagefetch: robots.txt - disallowed paths are not fetched, an unrelated group does not apply', () => {
  assert.equal(robotsAllows('User-agent: *\nDisallow: /private\n', '/private/x'), false);
  assert.equal(robotsAllows('User-agent: *\nDisallow: /private\n', '/products/x'), true);
  assert.equal(robotsAllows('User-agent: SomeBot\nDisallow: /\n', '/products/x'), true);
  assert.equal(robotsAllows('User-agent: *\nDisallow: /\nAllow: /products\n', '/products/x'), true);
  assert.equal(robotsAllows('', '/x'), true);
});
test('pagefetch: html becomes text - scripts removed, title kept, entities decoded', () => {
  const r = htmlToText('<html><head><title>Lowering &amp; Links</title><script>var secret=1</script></head><body><h1>4M0 616 571 B</h1><p>Audi&nbsp;Q7 4M</p><style>.x{}</style></body></html>');
  assert.equal(r.title, 'Lowering & Links'); assert.match(r.text, /4M0 616 571 B/); assert.match(r.text, /Audi Q7 4M/); assert.ok(!/secret|\.x\{/.test(r.text));
});
function fakeNet(routes: Record<string, () => Response>) {
  const log: { url: string; ua: string | null }[] = [];
  const f = (async (url: string, init: any) => { log.push({ url, ua: init?.headers?.['user-agent'] ?? null }); const r = routes[url]; return r ? r() : new Response('', { status: 404 }); }) as unknown as typeof fetch;
  return { f, log };
}
const html = (body: string, extra: Record<string, string> = {}) => () => new Response('<html><title>T</title><body>' + body + '</body></html>', { status: 200, headers: { 'content-type': 'text/html', ...extra } });
const LONG = ' filler text to make the page long enough to count as readable '.repeat(2);
test('pagefetch: a normal page is retrieved with an honest user agent; 403 is "inaccessible" and is never retried or worked around', async () => {
  const net = fakeNet({ 'https://a.example/robots.txt': () => new Response('', { status: 404 }), 'https://a.example/p': html('Audi Q7 4M link' + LONG), 'https://b.example/robots.txt': () => new Response('', { status: 404 }), 'https://b.example/p': () => new Response('no', { status: 403 }) });
  const pf = makePageFetch(net.f);
  const ok1 = await pf('https://a.example/p'); assert.equal(ok1.status, 'full_page'); assert.match(ok1.text, /Audi Q7 4M link/); assert.equal(ok1.title, 'T'); assert.ok(ok1.retrieved_at);
  assert.ok(net.log.every((l) => l.ua === USER_AGENT) && /TGK/.test(USER_AGENT), 'honest user agent on every request');
  const bad = await pf('https://b.example/p'); assert.equal(bad.status, 'inaccessible'); assert.equal(bad.http_status, 403); assert.match(bad.reason!, /refused automated access/);
  assert.equal(net.log.filter((l) => l.url === 'https://b.example/p').length, 1, 'requested once, not retried');
});
test('pagefetch: redirects are re-validated (private target refused, more than 3 hops refused); non-text and robots-blocked pages are inaccessible', async () => {
  const redir = (to: string) => () => new Response('', { status: 302, headers: { location: to } });
  const rb = () => new Response('', { status: 404 });
  const net = fakeNet({ 'https://a.example/robots.txt': rb, 'https://a.example/r1': redir('https://169.254.169.254/latest/meta-data'), 'https://a.example/c1': redir('/c2'), 'https://a.example/c2': redir('/c3'), 'https://a.example/c3': redir('/c4'), 'https://a.example/c4': redir('/c5'),
    'https://a.example/pdf': () => new Response('%PDF', { status: 200, headers: { 'content-type': 'application/pdf' } }),
    'https://c.example/robots.txt': () => new Response('User-agent: *\nDisallow: /secret', { status: 200 }), 'https://c.example/secret/x': html('hidden' + LONG) });
  const pf = makePageFetch(net.f);
  assert.match((await pf('https://a.example/r1')).reason!, /private or reserved IP/);
  assert.match((await pf('https://a.example/c1')).reason!, /too many redirects/);
  assert.match((await pf('https://a.example/pdf')).reason!, /not a text page/);
  assert.match((await pf('https://c.example/secret/x')).reason!, /robots/);
  assert.ok(!net.log.some((l) => l.url.includes('169.254')), 'the private address was never requested');
});

// ------------------------------------------------------------------------------------------------ pure: evidence basis and exact quotes
const PAGE = 'Rear height sensor link rod 4M0 616 571 B for Audi Q7 4M 2016-2019. Price $199.00. Ships in 2 days.';
test('evidence basis: exact quote found on the page is full_page; the same quote with a changed number is page_mismatch', () => {
  assert.equal(basisFor({ quote: 'height sensor link rod 4M0 616 571 B for Audi Q7 4M' }, page(PAGE)), 'full_page');
  assert.equal(basisFor({ quote: 'height sensor link rod 4M0 616 571 C for Audi Q7 4M', snippetCited: true }, page(PAGE)), 'page_mismatch', 'a snippet that disagrees with the real page is not evidence');
  assert.equal(passageOnPage('height sensor link rod 4M0 616 571 B ... Price $199.00. Ships in 2 days', PAGE), true);
  assert.equal(passageOnPage('height sensor link rod 4M0 616 571 B ... Price $99.00', PAGE), false, 'every piece of a joined quote must be on the page');
  assert.match(passageAround('link rod 4M0 616 571 B for Audi', PAGE)!, /4M0 616 571 B/);
});
test('evidence basis: URL-only, search snippet and inaccessible pages are kept apart and none of them is verified', () => {
  assert.equal(basisFor({ quote: 'q' }, null), 'url_only');
  assert.equal(basisFor({ quote: 'q', snippetCited: true }, null), 'search_snippet');
  assert.equal(basisFor({ quote: 'q', snippetCited: true }, refused('https://x.example/p')), 'search_snippet', 'a snippet is better than nothing but still not the page');
  assert.equal(basisFor({ quote: 'q' }, refused('https://x.example/p')), 'inaccessible');
});
test('evidence basis: a URL that merely appeared in search results is accepted by checkFindings as URL-only, never verified', () => {
  const st = emptyState(); st.results = [{ url: 'https://x.example/p', title: 'x' }];
  const r = checkFindings([{ source_url: 'https://x.example/p', quote: 'some quote that is long enough' }], st);
  assert.equal(r.accepted[0].basis, 'url_only'); assert.equal(r.accepted[0].mode, 'url_only');
});

// ------------------------------------------------------------------------------------------------ pure: component from the passage only
test('component: decided by the quoted passage; a bare part-number list is unknown; positive classes need a verified page', () => {
  assert.equal(classifyFromPassage('link_rod', '4M0907503A 4M0907503B 4M0907503C', 'full_page').component, 'unknown', 'bare part numbers say nothing about the component');
  assert.equal(classifyFromPassage('link_rod', 'Rear height sensor link rod 4M0616571B', 'full_page').component, 'link_rod');
  assert.equal(classifyFromPassage('link_rod', 'Rear height sensor link rod 4M0616571B', 'search_snippet').component, 'unknown');
  assert.equal(classifyFromPassage('link_rod', 'Rear height sensor link rod 4M0616571B', 'inaccessible').component, 'unknown');
  assert.equal(classifyFromPassage('link_rod', 'Level sensor with linkages 4H0941310C', 'full_page').component, 'sensor_with_link', 'a sensor assembly is not a lowering link, whatever the model says');
  assert.equal(classifyFromPassage('sensor_with_link', 'Height sensor 4H0941310C', 'full_page').component, 'unknown');
  assert.equal(classifyFromPassage('link_rod', 'Rear air suspension level height sensor 4M0907503', 'full_page').component, 'sensor_only');
});

// ------------------------------------------------------------------------------------------------ pure: applicability to the target vehicle
const Q7 = { make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019 };
const A8 = { make: 'Audi', model: 'A8', chassis_code: 'D4', year_from: 2010, year_to: 2017 };
test('applicability: the target model with its chassis code next to the part number is confirmed, with the exact passage kept', () => {
  const r = assessApplicability(PAGE, '4M0 616 571 B', Q7, { fullPage: true });
  assert.equal(r.level, 'confirmed'); assert.match(r.passage!, /Audi Q7 4M/);
});
test('applicability: a shared Cayenne / Q7 / Q8 page does not establish Q7 fitment', () => {
  for (const t of ['Height sensor link rod 4M0616571B fits Porsche Cayenne / Audi Q7 / Audi Q8 (2018+)', 'Link rod 4M0616571B - Cayenne, Q7, Q8 2016-2019', 'Link rod 4M0616571B for Cayenne & Q7 & Q8 4M'])
    assert.notEqual(assessApplicability(t, '4M0616571B', Q7, { fullPage: true }).level, 'confirmed', t);
  assert.equal(assessApplicability('Height sensor link rod 4M0616571B fits Porsche Cayenne / Audi Q7 / Audi Q8', '4M0616571B', Q7, { fullPage: true }).level, 'family_only');
});
test('applicability: ambiguous or unsupported pages never confirm - platform only, wrong generation, other model, part number absent, page not retrieved', () => {
  assert.equal(assessApplicability('Link rod 4M0616571B for MLB evo platform vehicles', '4M0616571B', Q7, { fullPage: true }).level, 'family_only');
  assert.equal(assessApplicability('Link rod 4M0616571B for Audi Q7 4L 2007-2015', '4M0616571B', Q7, { fullPage: true }).level, 'ambiguous', 'a different generation is not this vehicle');
  assert.equal(assessApplicability('Link rod 4M0616571B for Audi A8 D4 2010-2017', '4M0616571B', Q7, { fullPage: true }).level, 'ambiguous', 'a different model');
  assert.equal(assessApplicability('Audi Q7 4M 2016-2019 is a great car. Link rod 4M0616571B', '9Z9999999', Q7, { fullPage: true }).level, 'ambiguous', 'part number not on the page');
  assert.equal(assessApplicability(PAGE, '4M0 616 571 B', Q7, { fullPage: false }).level, 'ambiguous', 'a page that was not retrieved cannot confirm anything');
  assert.equal(assessApplicability(PAGE, null, Q7, { fullPage: true }).level, 'ambiguous', 'no part number, no anchor');
});
test('applicability: nothing is inferred - the model alone (no chassis, no years) is only a family mention', () => {
  assert.equal(assessApplicability('Link rod 4M0616571B fits Audi Q7', '4M0616571B', { make: 'Audi', model: 'Q7' }, { fullPage: true }).level, 'family_only');
  assert.equal(assessApplicability('Link rod 4M0616571B fits Audi Q7', '4M0616571B', Q7, { fullPage: true }).level, 'family_only');
  assert.equal(assessApplicability('Link rod 4H0941310C Audi A8 D4 2010-2017 rear', '4H0941310C', A8, { fullPage: true }).level, 'confirmed');
});

// ------------------------------------------------------------------------------------------------ pure: the gate still holds
const mk = (o: any = {}): any => ({ vehicles: [{ id: 'v1', make: 'Audi', model: 'Q7', chassis_code: '4M' }], our_parts: [], crossrefs: [], coverage: [{ vehicle_id: 'v1', topic: 'competitors', outcome: 'completed' }],
  vehicle_parts: [{ vehicle_id: 'v1', part_number_id: 'p1', status: 'unverified', component: 'link_rod', applicability: o.appl ?? 'confirmed', evidence_confidence: 70 }],
  competitors: ['a.example', 'b.example', 'c.example'].slice(0, o.sites ?? 3).map((d, i) => ({ vehicle_id: 'v1', competitor_id: 'c' + i, price: 100 + i, name: 'N' + i, url: `https://${d}/p`, manufacturer: 'M' + i, price_verified: true })) });
test('gate: only parts whose fitment is CONFIRMED feed an opportunity; three verified prices from three sites and the user inputs are still required', () => {
  const user = { referencePrice: 90, complexity: 40, population: { v1: 500 } };
  assert.equal(evaluate(mk(), user).eligible.length, 1, 'confirmed + 3 sites + inputs = scored');
  for (const a of ['family_only', 'ambiguous', undefined]) { const r = evaluate(mk({ appl: a ?? 'ambiguous' }), user); assert.equal(r.eligible.length, 0, String(a)); assert.equal(r.groupCount, 0); }
  assert.equal(evaluate(mk({ sites: 2 }), user).eligible.length, 0, 'two sites are not enough');
  assert.equal(prepareInputs(mk()).competitors.length, 3);
});

// ------------------------------------------------------------------------------------------------ integrated: engine + Postgres
before(seed);
beforeEach(async () => { await sql(`update pi_jobs set status = 'cancelled', cancel_requested = true where status in ('queued','running'); update pi_job_steps set status = 'skipped' where status in ('queued','running')`); });
async function drain(c: ReturnType<typeof cfg>, max = 40) {
  for (let i = 0; i < max; i++) {
    await ageAll(); const s = await tick(db, c, 20_000);
    if (s.idle && Number(await sql(`select count(*) from pi_job_steps st join pi_jobs j on j.id = st.job_id where j.status in ('queued','running') and not j.cancel_requested and st.status = 'queued'`)) === 0) break;
  }
}
const steps = async (id: string) => JSON.parse(await sql(`select coalesce(jsonb_agg(to_jsonb(s) order by seq), '[]') from pi_job_steps s where job_id = '${id}'`));
const kind = (ss: any[], k: string) => ss.find((s) => s.kind === k);
const count = async (q: string) => Number(await sql(q));
const U = { q7: 'https://oem.example/q7/4m0616571b', a8: 'https://oem.example/a8/4h0941310c', rival: 'https://rival.example/q7-links', sensor: 'https://sensors.example/q7', nem: 'https://nemesisautosport.com/q7' };
const Q7_PAGE = 'Genuine rear height sensor link rod 4M0 616 571 B for Audi Q7 4M 2016-2019. Also listed for Porsche Cayenne / Audi Q7 / Audi Q8 shared parts. In stock.' + LONG;
const A8_PAGE = 'Rear level sensor link rod 4H0 941 310 C for Audi A8 D4 2010-2017 air suspension.' + LONG;
const f = (o: Record<string, unknown>) => ({ part_kind: 'oem', manufacturer: 'Audi', position: 'rear', link_function: 'ride_height_sensor', component: 'link_rod', specs: {}, source_kind: 'retailer', ...o });
const Q7F = f({ part_number: '4M0 616 571 B', source_url: U.q7, quote: 'rear height sensor link rod 4M0 616 571 B for Audi Q7 4M 2016-2019' });
const A8F = f({ part_number: '4H0 941 310 C', source_url: U.a8, quote: 'Rear level sensor link rod 4H0 941 310 C for Audi A8 D4 2010-2017' });
const RIVAL = { name: 'Racingline Q7 links', manufacturer: 'Racingline', part_number: 'RLQ74M01', price: 199, currency: 'USD', component: 'link_rod', link_function: 'ride_height_sensor', source_url: U.rival, quote: 'Racingline RLQ74M01 lowering link rods for Audi Q7 4M', fitment_quote: 'for Audi Q7 4M 2016-2019', price_quote: '$199.00 USD' };
const RIVAL_PAGE = 'Racingline RLQ74M01 lowering link rods for Audi Q7 4M 2016-2019 adjustable, $199.00 USD add to cart' + LONG;
const SENSOR = { name: 'Q7 level sensor with linkages', manufacturer: 'Acme', part_number: '4M0907503', price: 99, component: 'link_rod', link_function: 'ride_height_sensor', source_url: U.sensor, quote: 'Level sensor with linkages 4M0907503 for Audi Q7 4M price $99.00' };
const SENSOR_PAGE = 'Level sensor with linkages 4M0907503 for Audi Q7 4M price $99.00' + LONG;
const NEM = { name: 'Nemesis Q7 links', price: 150, component: 'link_rod', link_function: 'ride_height_sensor', source_url: U.nem, quote: 'Nemesis lowering link rods 4M0616999 Audi Q7 4M $150.00' };

function world(oem: any[], rivals: any[]) {
  const all = [...oem, ...rivals];
  return scripted((r) => (isCompetitor(r)
    ? ok({ results: rivals.map((x) => ({ url: x.source_url, title: 'Rival' })), citations: rivals.map((x) => ({ url: x.source_url, cited_text: x.quote })), text: findingsText(rivals) })
    : ok({ results: oem.map((x) => ({ url: x.source_url, title: 'Parts page' })), citations: oem.map((x) => ({ url: x.source_url, cited_text: x.quote })), text: findingsText(oem) }))).fetchFn;
}
const noCit = (fn: typeof fetch) => fn;

test('integrated: a verified page stores basis, title, retrieval time, exact passage and CONFIRMED fitment; a page that cannot be read stays unverified', async () => {
  const fetchFn = world([Q7F], []);
  const pf = pages({ 'oem.example/q7/4m0616571b': page(Q7_PAGE, 'Audi 4M0 616 571 B - Link rod', U.q7) });
  const j = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air' });
  await drain(cfg(fetchFn, { pageFetch: pf }));
  const ex = JSON.parse(await sql(`select e.extracted from pi_evidence e where e.project_id = '${j.project_id}' and e.claim like '4M0 616 571 B%' limit 1`));
  assert.equal(ex.basis, 'full_page'); assert.equal(ex.page_title, 'Audi 4M0 616 571 B - Link rod'); assert.ok(ex.retrieved_at); assert.match(ex.passage, /4M0 616 571 B/);
  assert.equal(ex.applicability, 'confirmed'); assert.match(ex.applicability_passage, /Audi Q7 4M/); assert.equal(ex.component, 'link_rod');
  assert.equal(await sql(`select vp.component || ':' || vp.applicability from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'Q7' and v.chassis_code = '4M'`), 'link_rod:confirmed');
  const oem = kind(await steps(j.job_id), 'oem_search').output;
  assert.deepEqual(oem.evidence_basis, { full_page: 1 }); assert.equal(oem.pages_checked[0].status, 'full_page'); assert.deepEqual(oem.applicability, { confirmed: 1, family_only: 0, ambiguous: 0 });
  // same finding, but the site refuses the bot: it is retained, unverified, class unknown, fitment unsupported
  await sql(`delete from pi_vehicle_parts`);   // fresh slate for this vehicle
  const j2 = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air', note: 'second run' });
  await drain(cfg(fetchFn, { pageFetch: pages({}) }));
  const oem2 = kind(await steps(j2.job_id), 'oem_search').output;
  assert.equal(oem2.evidence_basis.search_snippet, 1, JSON.stringify(oem2)); assert.equal(oem2.pages_checked[0].status, 'inaccessible'); assert.match(oem2.pages_checked[0].reason, /refused automated access/);
  assert.equal(await sql(`select vp.component || ':' || vp.applicability from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'Q7' and v.chassis_code = '4M'`), 'unknown:ambiguous');
  assert.ok(Number(await sql(`select max(e.confidence) from pi_evidence e where e.project_id = '${j2.project_id}'`)) <= 30, 'unverified, unknown-class evidence stays at or below 30');
});

test('integrated: a snippet that is not on the real page is retained as unverified (page_mismatch), never as verified', async () => {
  const fetchFn = world([Q7F], []);
  const j = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air', note: 'mismatch' });
  await drain(cfg(fetchFn, { pageFetch: pages({ 'oem.example/q7/4m0616571b': 'A completely different page about floor mats and seat covers.' + LONG }) }));
  const oem = kind(await steps(j.job_id), 'oem_search').output;
  assert.equal(oem.evidence_basis.page_mismatch, 1, JSON.stringify(oem.evidence_basis));
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'Q7' and vp.applicability = 'confirmed' and vp.component = 'link_rod'`), 0);
});

test('integrated: project isolation - the Q7 opportunity step never reports A8 groups, and the A8 step never reports Q7 (two projects, one database)', async () => {
  await sql(`delete from pi_vehicle_parts`);
  const pf = pages({ 'oem.example/q7/4m0616571b': Q7_PAGE, 'oem.example/a8/4h0941310c': A8_PAGE });
  const jq = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air', note: 'iso' });
  await drain(cfg(world([Q7F], []), { pageFetch: pf }));
  const ja = await start({ make: 'Audi', model: 'A8', chassis_code: 'D4', year_from: 2010, year_to: 2017, suspension_system: 'air', note: 'iso' });
  await drain(cfg(world([A8F], []), { pageFetch: pf }));
  const oq = kind(await steps(jq.job_id), 'opportunity').output, oa = kind(await steps(ja.job_id), 'opportunity').output;
  assert.ok(!/A8/.test(JSON.stringify(oq)), 'Q7 opportunity output mentions no A8 vehicle: ' + JSON.stringify(oq));
  assert.ok(!/Q7/.test(JSON.stringify(oa)), 'A8 opportunity output mentions no Q7 vehicle');
  assert.equal(oq.vehiclesWithParts, 1); assert.equal(oa.vehiclesWithParts, 1);
  const vid = await sql(`select id from pi_vehicles where model = 'Q7' and chassis_code = '4M'`);
  const inp = JSON.parse(await sql(`set role service_role; select pi_opportunity_inputs('{"vehicle_id":"${vid}"}'::jsonb)`.replace('set role service_role; ', '')));
  assert.deepEqual(inp.vehicles.map((v: any) => v.model), ['Q7']); assert.ok(inp.vehicle_parts.every((p: any) => p.vehicle_id === vid), 'only the target vehicle\'s parts');
  assert.equal(JSON.parse(await sql(`select pi_opportunity_inputs('{}'::jsonb)`)).vehicles.length >= 2, true, 'unscoped call still sees every vehicle (used only for TGK part numbers)');
});

test('integrated: competitors - real link with verified price is linked to the vehicle only when fitment is confirmed; sensor assemblies are stored restricted; TGK and Nemesis never appear', async () => {
  await sql(`delete from pi_competitor_applications; delete from pi_competitor_products where url like '%rival.example%' or url like '%sensors.example%'`);
  const pf = pages({ 'oem.example/q7/4m0616571b': Q7_PAGE, 'rival.example/q7-links': RIVAL_PAGE, 'sensors.example/q7': SENSOR_PAGE, 'nemesisautosport.com/q7': NEM.quote + LONG });
  const j = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air', note: 'competitors' });
  await drain(cfg(world([Q7F], [RIVAL, SENSOR, NEM]), { pageFetch: pf }));
  const cs = kind(await steps(j.job_id), 'competitor_search').output;
  assert.equal(cs.excluded_tgk, 1); assert.equal(cs.linked_to_target, 1, JSON.stringify(cs)); assert.deepEqual(cs.components, { link_rod: 1, sensor_with_link: 1, unknown: 0 });
  const rows = await sql(`select string_agg(cp.name || '|' || cp.component || '|' || cp.applicability || '|' || cp.basis || '|' || coalesce(cp.price::text, 'none') || '|' || (select count(*) from pi_competitor_applications ca where ca.competitor_product_id = cp.id), ';' order by cp.name)
                          from pi_competitor_products cp where cp.url like '%rival.example%' or cp.url like '%sensors.example%'`);
  assert.equal(rows, 'Q7 level sensor with linkages|sensor_with_link|ambiguous|full_page|none|0;Racingline Q7 links|link_rod|confirmed|full_page|199.00|1');
  assert.equal(await count(`select count(*) from pi_competitor_products where url ilike '%nemesis%' or name ilike '%nemesis%' or name ilike '%tgk%'`), 0);
  const ex = JSON.parse(await sql(`select e.extracted from pi_competitor_products cp join pi_evidence e on e.id = cp.evidence_id where cp.name = 'Racingline Q7 links'`));
  assert.equal(ex.basis, 'full_page'); assert.equal(ex.applicability, 'confirmed'); assert.match(ex.passage, /RLQ74M01/); assert.ok(ex.retrieved_at);
  // exact traceability for what was rejected
  assert.ok(cs.rejected_detail.some((r: any) => /TGK-owned/.test(r.reason) && /nemesis/i.test(r.source_url)), JSON.stringify(cs.rejected_detail));
  // only one verified price from one site: nothing is scored, and no score is stored
  const op = kind(await steps(j.job_id), 'opportunity').output;
  assert.equal(op.scores_generated, 0); assert.equal(await count(`select count(*) from pi_opportunities where project_id = '${j.project_id}'`), 0);
  assert.match(JSON.stringify(op.blocked), /1 of 3 required/);
});

test('integrated: a competitor page that cannot be read is stored unverified - no price, no dimensions, no fitment link', async () => {
  await sql(`delete from pi_competitor_applications; delete from pi_competitor_products where url like '%rival.example%'`);
  const j = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air', note: 'blocked rival' });
  await drain(cfg(world([Q7F], [RIVAL]), { pageFetch: pages({ 'oem.example/q7/4m0616571b': Q7_PAGE }) }));
  const cs = kind(await steps(j.job_id), 'competitor_search').output;
  assert.equal(cs.linked_to_target, 0);
  assert.equal(await sql(`select coalesce(component, '-') || '|' || coalesce(price::text, 'none') || '|' || basis from pi_competitor_products where url like '%rival.example%'`), 'unknown|none|search_snippet');
  assert.equal(await count(`select count(*) from pi_competitor_applications ca join pi_competitor_products cp on cp.id = ca.competitor_product_id where cp.url like '%rival.example%'`), 0);
});

test('integrated: the step budget - at most 10 distinct pages are fetched per step; extra ones are "not fetched", not guessed', async () => {
  const many = Array.from({ length: 12 }, (_, i) => f({ part_number: `4M0 616 5${String(i).padStart(2, '0')} B`, source_url: `https://oem.example/many/${i}`, quote: `link rod 4M0 616 5${String(i).padStart(2, '0')} B for Audi Q7 4M` }));
  const pf = pages(Object.fromEntries(many.map((m) => [`oem.example/many/${m.source_url.split('/').pop()}`, `${m.quote} ${LONG}`])));
  const j = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', suspension_system: 'air', note: 'budget' });
  await drain(cfg(world(many, []), { pageFetch: pf }));
  assert.equal(pf.calls.length, 10); const oem = kind(await steps(j.job_id), 'oem_search').output;
  // what the search returned is kept for diagnosis (at most 25 entries) and is not turned into sources
  assert.ok(Array.isArray(oem.discovered_urls) && oem.discovered_urls.length > 0 && oem.discovered_urls.length <= 25, JSON.stringify(oem.discovered_urls));
  assert.ok(oem.discovered_urls.every((r: any) => typeof r.url === 'string' && typeof r.title === 'string'));
  assert.equal(oem.evidence_basis.full_page, 10); assert.equal(oem.evidence_basis.search_snippet, 2);
});
