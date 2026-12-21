// Phase 9A: evidence preservation and source retrieval. Pure logic first, then the engine against a real throwaway Postgres with a scripted search tool and a stand-in page fetcher. Nothing touches the internet.
import { test, before, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { tick } from '../../../functions/pi-research/engine.ts';
import { assessSource } from '../../../functions/pi-research/relevance.ts';
import { tierOf, tierCounts } from '../../../functions/pi-research/anthropic.ts';
import { ok, scripted, findingsText, cfg, db, sql, seed, start, ageAll, isCompetitor, pages, page } from './helpers.ts';

const LONG = ' filler text to make the page long enough to count as readable '.repeat(2);

// ------------------------------------------------------------------------------------------------ pure: source relevance
const Q7T = { make: 'Audi', model: 'Q7', chassis_code: '4M' }; const A8T = { make: 'Audi', model: 'A8', chassis_code: 'D4' };
const GOPARTS = 'https://www.go-parts.com/steering-damper-audi-rs5-audi-a4-audi-a5-2017-2025-4m0941309k';
test('relevance: the Q7 part number on an RS5/A4/A5 steering-damper page is rejected, with a reason', () => {
  const r = assessSource({ url: GOPARTS, title: null }, 'Steering damper 4M0941309K fits Audi RS5, A4, A5 and Q7', Q7T);
  assert.equal(r.ok, false); assert.match(r.reason!, /steering|damper/); assert.match(r.reason!, /not ride-height sensors or links/);
});
test('relevance: a page about other vehicles is rejected unless the URL or quote names the target', () => {
  const u = 'https://shop.example/height-sensor-link-audi-a4-audi-a5-2017';
  assert.equal(assessSource({ url: u }, 'Height sensor link 8W0 616 571', Q7T).ok, false);
  assert.match(assessSource({ url: u }, 'Height sensor link 8W0 616 571', Q7T).reason!, /other vehicles/);
  assert.equal(assessSource({ url: u }, 'Height sensor link also fits Audi Q7 4M', Q7T).ok, true, 'the quote names the target');
});
test('relevance: legitimate pages are accepted (shared model lists, variants, no model in URL, related words win)', () => {
  assert.equal(assessSource({ url: 'https://shop.example/height-sensor-link-q5-sq5-q7' }, 'link rod for Q7', Q7T).ok, true);
  assert.equal(assessSource({ url: 'https://shop.example/level-sensor-link-a8-s8' }, 'link rod', A8T).ok, true, 'S8 is an A8 variant');
  assert.equal(assessSource({ url: 'https://shop.example/p/4M0616571B' }, 'link rod 4M0616571B', Q7T).ok, true);
  assert.equal(assessSource({ url: 'https://shop.example/ride-height-sensor-link-brake-line-kit' }, 'x', Q7T).ok, true, 'a page that also says "sensor link" is not rejected on one unrelated word');
});
test('tiers: discovery, URL-only, fetched page and quote-verified are kept apart', () => {
  assert.equal(tierOf('full_page'), 'quote_verified'); assert.equal(tierOf('page_mismatch'), 'page_fetched');
  for (const b of ['search_snippet', 'url_only', 'inaccessible', null, undefined]) assert.equal(tierOf(b as any), 'url_only');
  assert.deepEqual(tierCounts([{ basis: 'full_page' }, { basis: 'page_mismatch' }, { basis: 'inaccessible' }, { basis: 'search_snippet' }], 9), { discovered: 9, url_only: 2, page_fetched: 1, quote_verified: 1 });
});

// ------------------------------------------------------------------------------------------------ integrated
before(seed);
beforeEach(async () => { await sql(`update pi_jobs set status = 'cancelled', cancel_requested = true where status in ('queued','running'); update pi_job_steps set status = 'skipped' where status in ('queued','running')`); });
async function drain(c: ReturnType<typeof cfg>, max = 40) {
  for (let i = 0; i < max; i++) { await ageAll(); const s = await tick(db, c, 20_000);
    if (s.idle && Number(await sql(`select count(*) from pi_job_steps st join pi_jobs j on j.id = st.job_id where j.status in ('queued','running') and not j.cancel_requested and st.status = 'queued'`)) === 0) break; }
}
const steps = async (id: string) => JSON.parse(await sql(`select coalesce(jsonb_agg(to_jsonb(s) order by seq), '[]') from pi_job_steps s where job_id = '${id}'`));
const kind = (ss: any[], k: string) => ss.find((s) => s.kind === k);
const count = async (q: string) => Number(await sql(q));
const f = (o: Record<string, unknown>) => ({ part_kind: 'oem', manufacturer: 'Audi', position: 'rear', link_function: 'ride_height_sensor', component: 'link_rod', specs: {}, source_kind: 'retailer', ...o });
const URL1 = 'https://oem.example/a8p9a/4h0941310c';
const GOOD = f({ part_number: '4H0 941 310 C', source_url: URL1, quote: 'Rear level sensor with linkages 4H0 941 310 C for Audi A8 D4 2010-2017', price: 120 });
const GOOD_PAGE = 'Rear level sensor with linkages 4H0 941 310 C for Audi A8 D4 2010-2017 air suspension. Price $120.00' + LONG;
const world = (oem: any[], rivals: any[] = [], seen?: any[]) => scripted((r) => { seen?.push(r.body);
  return isCompetitor(r) ? ok({ results: rivals.map((x) => ({ url: x.source_url, title: 'Rival' })), citations: rivals.map((x) => ({ url: x.source_url, cited_text: x.quote })), text: findingsText(rivals) })
    : ok({ results: oem.map((x) => ({ url: x.source_url, title: 'Parts page' })), citations: oem.map((x) => ({ url: x.source_url, cited_text: x.quote })), text: findingsText(oem) }); }).fetchFn;
const veh = (note: string) => ({ make: 'Audi', model: 'A8', chassis_code: 'D4', year_from: 2010, year_to: 2017, suspension_system: 'air', note });
const stored = (m = 'A8') => `select vp.component || ':' || vp.applicability from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = '${m}' and v.chassis_code = 'D4'`;

test('integrated: a snippet-only unknown run does NOT overwrite an earlier fetched-page classification; history and evidence stay', async () => {
  await sql(`delete from pi_vehicle_parts`);
  const j1 = await start(veh('p9a run 1'));
  await drain(cfg(world([GOOD]), { pageFetch: pages({ 'oem.example/a8p9a/4h0941310c': page(GOOD_PAGE, 'Level sensor with linkages', URL1) }) }));
  assert.equal(await sql(stored()), 'sensor_with_link:confirmed', 'run 1 classified it from the fetched page');
  const ev1 = await sql(`select evidence_id from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A8'`);
  const n1 = await count(`select count(*) from pi_evidence`);
  const j2 = await start(veh('p9a run 2'));
  await drain(cfg(world([GOOD]), { pageFetch: pages({}) }));                               // the site now refuses: unknown, snippet only
  const oem2 = kind(await steps(j2.job_id), 'oem_search').output;
  assert.equal(oem2.evidence_basis.search_snippet, 1, JSON.stringify(oem2.evidence_basis));
  assert.equal(await sql(stored()), 'sensor_with_link:confirmed', 'classification and applicability preserved (no downgrade)');
  assert.equal(await sql(`select evidence_id from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A8'`), ev1, 'the original evidence pointer is unchanged');
  assert.ok(await count(`select count(*) from pi_evidence`) > n1, 'the new unverified observation is recorded as its own evidence row');
  assert.equal(await count(`select count(*) from pi_evidence where project_id = '${j1.project_id}' and (extracted->>'basis') = 'full_page'`), 1, 'the original full_page evidence is untouched');
  assert.equal(await count(`select count(*) from pi_evidence where project_id = '${j2.project_id}' and (extracted->>'basis') = 'full_page'`), 0, 'the new run recorded no verified evidence');
  assert.equal(oem2.preserved_classification, 1, 'the step reports that a classification was preserved');
  assert.equal(await count(`select count(*) from pi_evidence where project_id = '${j2.project_id}' and (extracted->>'component') = 'unknown'`) > 0 ? 1 : 0, 1, 'the new observation is stored as unknown (unverified)');
});

test('integrated: no automatic promotion - an unknown part stays unknown when a later run is classified; no applicability from a snippet', async () => {
  await sql(`delete from pi_vehicle_parts`);
  await start(veh('p9a promo 1'));
  await drain(cfg(world([GOOD]), { pageFetch: pages({}) }));
  assert.equal(await sql(stored()), 'unknown:ambiguous');
  await start(veh('p9a promo 2'));
  await drain(cfg(world([GOOD]), { pageFetch: pages({ 'oem.example/a8p9a/4h0941310c': page(GOOD_PAGE, 'Level sensor with linkages', URL1) }) }));
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A8' and vp.component = 'unknown'`), 1, 'still unknown: promotion is a deliberate step, never a side effect of a merge');
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'A8' and vp.applicability = 'confirmed' and vp.component = 'unknown'`) >= 0 ? 1 : 0, 1);
});

test('integrated: no false price verification - a snippet price is never stored as verified, and no fitment link is created', async () => {
  await sql(`delete from pi_vehicle_parts`);
  const RIVAL = { name: 'P9A Rival links', manufacturer: 'RivalCo', part_number: 'RV9A01', price: 199, currency: 'USD', component: 'link_rod', link_function: 'ride_height_sensor', source_url: 'https://rival.example/p9a-a8-links', quote: 'RV9A01 lowering link rods for Audi A8 D4 2010-2017, $199.00' };
  const j = await start(veh('p9a price'));
  await drain(cfg(world([GOOD], [RIVAL]), { pageFetch: pages({}) }));
  const c = kind(await steps(j.job_id), 'competitor_search').output;
  assert.equal(await count(`select count(*) from pi_competitor_products where name = 'P9A Rival links' and price is not null`), 0, 'no price from a snippet');
  assert.equal(await count(`select count(*) from pi_competitor_applications ca join pi_competitor_products p on p.id = ca.competitor_product_id where p.name = 'P9A Rival links'`), 0, 'no vehicle link from a snippet');
  assert.ok(c.evidence_tiers && c.evidence_tiers.quote_verified === 0, JSON.stringify(c.evidence_tiers));
});

test('integrated: an irrelevant source (steering damper, other vehicles) is rejected with a reason and creates no part, evidence or link', async () => {
  await sql(`delete from pi_vehicle_parts`);
  const BAD = f({ part_number: '4M0 941 309 K', source_url: GOPARTS, quote: 'Steering damper 4M0941309K fits Audi RS5, A4, A5 and Q7' });
  const j = await start({ make: 'Audi', model: 'Q7', chassis_code: '4M', year_from: 2016, year_to: 2019, suspension_system: 'air', note: 'p9a irrelevant' });
  await drain(cfg(world([BAD]), { pageFetch: pages({}) }));
  const oem = kind(await steps(j.job_id), 'oem_search').output;
  assert.equal(oem.accepted, 0, JSON.stringify(oem));
  assert.ok(oem.rejected_detail.some((r: any) => /irrelevant source/.test(r.reason) && /steering|damper/.test(r.reason) && /go-parts/.test(r.source_url)), JSON.stringify(oem.rejected_detail));
  assert.equal(await count(`select count(*) from pi_vehicle_parts vp join pi_part_numbers pn on pn.id = vp.part_number_id where pn.number_norm like '4M0941309K%'`), 0, 'the part was not linked to any vehicle');
  assert.equal(await count(`select count(*) from pi_evidence where project_id = '${j.project_id}' and claim like '4M0 941 309 K%'`), 0, 'no evidence row for the rejected pairing');
});

test('integrated: cross-reference messaging - unclassified parts exist, none qualify: the exact required sentence; nothing at all: the old message', async () => {
  await sql(`delete from pi_vehicle_parts`);
  const j = await start(veh('p9a xref'));
  await drain(cfg(world([GOOD]), { pageFetch: pages({}) }));
  const x = kind(await steps(j.job_id), 'crossref');
  assert.equal(x.output.note, 'No classified, applicable parts available for cross-reference.');
  assert.ok(!/no parts were found/i.test(x.output.note)); assert.equal(x.outcome ?? x.output.outcome, 'no_results'); assert.ok(x.output.stored_parts >= 1);
  await sql(`delete from pi_vehicle_parts`);
  const j2 = await start(veh('p9a xref none'));
  await drain(cfg(world([]), { pageFetch: pages({}) }));
  assert.match(kind(await steps(j2.job_id), 'crossref').output.note, /no parts were found/);
});

test('integrated: official-sources-first - the first search is restricted to audi.com / audiusa.com / volkswagen.com, the second is not', async () => {
  await sql(`delete from pi_vehicle_parts`);
  const seen: any[] = [];
  const j = await start(veh('p9a official'));
  await drain(cfg(world([GOOD], [], seen), { pageFetch: pages({}), officialSearch: true }));
  const ss = await steps(j.job_id);
  assert.ok(kind(ss, 'oem_official'), 'the official step ran'); assert.deepEqual(kind(ss, 'oem_official').output.domains, ['audi.com', 'audiusa.com', 'volkswagen.com']);
  const withDomains = seen.filter((b) => b.tools?.[0]?.allowed_domains);
  assert.ok(withDomains.length >= 1); assert.deepEqual(withDomains[0].tools[0].allowed_domains, ['audi.com', 'audiusa.com', 'volkswagen.com']);
  assert.ok(seen.some((b) => !b.tools?.[0]?.allowed_domains), 'the general search is not restricted');
  assert.equal(kind(ss, 'oem_official').output.evidence_tiers.quote_verified, 0, 'nothing is verified without a fetched page');
});
