// Offline regression cases from the v8/v9 sandbox runs. No network and no model calls.
// NOTE: the engine never stored whole pages. "captured" text below is what the run recorded (quotes, passage starts);
// the rest of each page is RECONSTRUCTED around those facts and is not proof of how the live page is laid out.
import { test, before } from 'node:test';
import assert from 'node:assert/strict';
import { identityProblem, partNumberEvidence, fitmentField, priceField } from '../../../functions/pi-research/competitorfields.ts';
import { ok, scripted, findingsText, cfg, db, sql, seed, start, ageAll, page, isCompetitor } from './helpers.ts';
import { tick } from '../../../functions/pi-research/engine.ts';

before(async () => { await seed(); await sql(`update pi_jobs set status = 'cancelled', cancel_requested = true where status in ('queued','running'); update pi_job_steps set status = 'skipped' where status = 'queued'`); });
async function drain(c: ReturnType<typeof cfg>) { for (let i = 0; i < 20; i++) { await ageAll(); if ((await tick(db, c, 20_000)).idle) break; } }

const S6 = { make: 'Audi', model: 'S6', chassis_code: 'C7', year_from: 2013, year_to: 2018 };
const CAY = { make: 'Porsche', model: 'Cayenne', chassis_code: '958', year_from: 2011, year_to: 2018 };
const A8 = { make: 'Audi', model: 'A8', chassis_code: 'D4', year_from: 2011, year_to: 2017 };
const NOW = '2026-12-22T00:00:00Z';
const price = (p: number, c: string, q: string, pg: string, id: string, pn: string | null = null) => priceField(p, c, q, pg, id, pn, 'https://x.example/p', NOW);

test('CTS Turbo SUS-2001: the part number in a separate SKU line is accepted; price and fitment verify', () => {
  const id = 'CTS Turbo Adjustable Lowering Links AUDI C7/D4 A6/A7/S6/S7/S8 and with Air Suspension';   // captured
  const pg = `${id} - CTS Turbo | Menu | Cart | ${id} | SKU: SUS-2001 | US$119.99 US$101.99 | Add to cart | For All C7 Models with Factory Air Suspension | AUDI S6 2012-2018`;
  const pn = partNumberEvidence('SUS-2001', id, pg); assert.equal(pn.ok, true, pn.reason ?? ''); assert.match(pn.quote!, /SKU: SUS-2001/);
  assert.equal(price(101.99, 'USD', 'US$101.99', pg, id, 'SUS-2001').status, 'verified');
  assert.equal(fitmentField('AUDI S6 2012-2018', pg, id, 'SUS-2001', S6).status, 'verified');
});
test('SOUL POR.CAY.LLK: accepted from the SKU line under the title', () => {
  const id = 'Porsche Cayenne 955 / 957 / 958 SOUL Air Suspension Lowering Links';   // captured
  const pg = `${id} - SOUL Performance Products | Shop | ${id} | SKU: POR.CAY.LLK | $120.00 USD | FITMENT: Fits Porsche Cayenne 955 / 957 / 958 (Up to 2018) vehicles equipped with factory air ride suspension.`;
  assert.equal(partNumberEvidence('POR.CAY.LLK', id, pg).ok, true);
  assert.equal(price(120, 'USD', '$120.00 USD', pg, id, 'POR.CAY.LLK').status, 'verified');
  assert.equal(fitmentField('Fits Porsche Cayenne 955 / 957 / 958 (Up to 2018)', pg, id, 'POR.CAY.LLK', CAY).status, 'verified');
});
test('034Motorsport: a "related products" menu after the page title no longer rejects the product\'s own fitment table', () => {
  const id = 'Adjustable Lowering Link Kit, Billet Aluminum, Audi C7 with Adaptive Air Suspension';   // captured
  const nav = 'The store will not work correctly when cookies are disabled. | Skip to Content | Sign In | Toggle Nav | My Cart | Recently Viewed Products | Search | Menu | Shop By Vehicle';
  const pg = `${id} | ${nav} | ${id} | SKU 034-401-Z067 | $166.00 USD | Fitment Guide | Audi | S6 | 2012-2018 | C7/C7.5 | 4.0 TFSI | Related Products | Strut Mount $46.00 USD`;
  const f = fitmentField('Audi | S6 | 2012-2018 | C7/C7.5 | 4.0 TFSI', pg, id, '034-401-Z067', S6); assert.equal(f.status, 'verified', f.reason ?? '');
  assert.equal(price(166, 'USD', '$166.00 USD', pg, id, '034-401-Z067').status, 'verified');
  assert.equal(price(46, 'USD', '$46.00 USD', pg, id).status, 'rejected', 'the related item price is still refused');
});
test('MODE Auto Concepts: identity and fitment hold; the joined sale-price quotation stays rejected', () => {
  const id = 'Airmatic Lowering Links for Audi A6/S6/RS6 C7/4G (2013-2018)';   // captured
  const pg = `${id} | MODE Auto Concepts | Skip to Main Content | ${id} | Sale price $289.00 USD Regular price $341.00 USD Save $52.00 USD`;
  assert.equal(fitmentField(id.slice(id.indexOf('Audi')), pg, id, null, S6).status, 'verified');
  assert.equal(price(289, 'USD', '$289.00 USD $341.00 USD Save $52.00 USD', pg, id).status, 'rejected', 'captured quote skipped words that are on the page');
  assert.equal(price(289, 'USD', 'Sale price $289.00 USD', pg, id).status, 'verified');
});
test('edgymods: the lift kit and the other product\'s $209.99 are both refused', () => {
  const title = 'Porsche Cayenne w Air Suspension Lift Links. Fits 2003 – 2017';
  const pg = `${title} | The links allow going from the stock height to a 2.5" lift. | Related products | Audi Lowering Links $209.99 USD`;
  assert.match(identityProblem('Porsche Cayenne Air Suspension Lift Links', title, title, pg) ?? '', /lift kit/);
  assert.notEqual(price(209.99, 'USD', '$209.99 USD', pg, title).status, 'verified');
  assert.notEqual(price(209.99, 'USD', 'Porsche Cayenne w Air Suspension Lowering Links. Fits 2003 – 2017... $209.99', pg, title).status, 'verified', 'the v8 quotation');
});
test('creationsmotorsport GBP 69.98: verifies as GBP for A8 D4 TDI; it is never read as USD', () => {
  const id = 'AIR SUSPENSION LOWERING LINKAGE KIT For AUDI A8 / S8 TDI D4 QUATTRO (AL0151)';   // captured
  const pg = `${id} | Product code AL0151 | £69.98 | They simply replace the factory items`;
  assert.equal(partNumberEvidence('AL0151', id, pg).ok, true);
  const p = price(69.98, 'GBP', '£69.98', pg, id, 'AL0151'); assert.deepEqual([p.status, p.currency], ['verified', 'GBP'], p.reason ?? '');
  assert.equal(price(69.98, 'USD', '£69.98', pg, id, 'AL0151').status, 'rejected');
  assert.equal(fitmentField('For AUDI A8 / S8 TDI D4 QUATTRO', pg, id, 'AL0151', A8).status, 'verified');
});
test('part-number safeguards: wrong number, missing or extra suffix, OEM reference and another product\'s SKU are refused', () => {
  const id = 'Example Adjustable Lowering Links';
  const bad = (pn: string, pg: string) => assert.equal(partNumberEvidence(pn, id, pg).ok, false, `${pn} in ${pg}`);
  bad('SUS-2002', `${id} | SKU: SUS-2001`);
  bad('SUS-2001', `${id} | SKU: SUS-2001A`); bad('SUS-2001', `${id} | SKU: SUS-2001-B`); bad('SUS-2001', `${id} | SKU: SUS-2001 A`);
  bad('SUS-2001B', `${id} | SKU: SUS-2001`);
  bad('4H0941285G', `${id} | Replaces OEM part number: 4H0941285G`);
  bad('SUS-2001', `${id} | Related products | Other links | SKU: SUS-2001`);
  bad('SUS-2001', `${id} | SKU: ABC-12345 | Another kit SKU: SUS-2001`);
  bad('SUS-2001', `${id} | compatible with SUS-2001`);
});

// ------------------------------------------------------------------ whole pipeline, mocked model, real Postgres
test('pipeline: separate SKU stored, no USD for an unstated currency, marketplace stays a lead, unsupported fitment not promoted, raw response kept', async () => {
  const good = { url: 'https://cts.example/links', name: 'Acme Lowering Links', text: 'Acme Lowering Links | SKU: ACM-2001 | $101.99 USD | Fits Audi S6 C7 2013-2018 lowering links' + ' .'.repeat(50) };
  const bare = { url: 'https://bare.example/links', name: 'Bare Lowering Links', text: 'Bare Lowering Links | $88.00 add to cart' + ' .'.repeat(50) };
  const mkt = { url: 'https://www.amazon.com/dp/ZZZ', name: 'Zed Lowering Links', text: 'Zed Lowering Links | $20.00 USD' + ' .'.repeat(50) };
  const mk = (x: typeof good, extra: Record<string, unknown>) => ({ name: x.name, component: 'link_rod', link_function: 'ride_height_sensor', source_url: x.url, identity_quote: x.name, currency: 'USD', ...extra });
  const rivals = [mk(good, { part_number: 'ACM-2001', price: 101.99, price_quote: '$101.99 USD', fitment_quote: 'Fits every Audi ever made' }),
    mk(bare, { price: 88, price_quote: '$88.00 add to cart' }), mk(mkt, { price: 20, price_quote: '$20.00 USD' })];
  const all = [good, bare, mkt];
  const { fetchFn } = scripted((r) => isCompetitor(r) ? ok({ results: all.map((x) => ({ url: x.url, title: x.name })), citations: all.map((x) => ({ url: x.url, cited_text: x.name })), text: findingsText(rivals) }) : ok({ text: findingsText([]) }));
  const j = await start({ make: 'Audi', model: 'S6 offline', chassis_code: 'C7', year_from: 2013, year_to: 2018, suspension_system: 'air' });
  await drain(cfg(fetchFn, { pageFetch: async (u: string) => { const x = all.find((y) => y.url === u)!; return page(x.text, x.name, u); } }));
  const rows = await sql(`select string_agg(name || '|' || coalesce(price::text,'none') || '|' || coalesce(currency,'none'), ';' order by name) from pi_competitor_products where url like '%cts.example%' or url like '%bare.example%' or url like '%amazon.com/dp/ZZZ%'`);
  assert.equal(rows, 'Acme Lowering Links|101.99|USD;Bare Lowering Links|none|none');
  assert.equal(await sql(`select count(*) from pi_competitor_applications a join pi_competitor_products p on p.id = a.competitor_product_id where p.url like '%cts.example%'`), '0');
  assert.equal(await sql(`select (output->>'model_response' like '%ACM-2001%')::text from pi_job_steps where job_id = '${j.job_id}' and kind = 'competitor_search'`), 'true');
});

test('database: unclassified rows can be classified from a fetched page; conflicts and weaker evidence cannot; currency is never invented', async () => {
  const ing = (url: string, o: Record<string, unknown>) => sql(`select pi_ingest_competitor('${JSON.stringify({ name: 'R', url, evidence_id: ev, ...o })}'::jsonb)`);
  const row = (url: string) => sql(`select component || '|' || coalesce(price::text,'none') || '|' || coalesce(currency,'none') from pi_competitor_products where url = '${url}'`);
  const u = 'https://db.example/a';
  const ev = await sql(`insert into pi_evidence (evidence_type, claim, confidence, extracted) values ('manual_note', 'db identity', 70, '{"basis":"full_page","fields":{"identity":{"status":"verified"}}}') returning id`);
  await ing(u, { component: 'unknown', basis: 'search_snippet' }); assert.equal(await row(u), 'unknown|none|none');
  await ing(u, { component: 'link_rod', basis: 'search_snippet' }); assert.equal(await row(u), 'unknown|none|none', 'unverified evidence cannot classify');
  await ing(u, { component: 'link_rod', basis: 'full_page', price: 10 }); assert.equal(await row(u), 'link_rod|none|none', 'a price without a currency is not stored');
  await ing(u, { component: 'unknown', basis: 'full_page', price: 10, currency: 'gbp' }); assert.equal(await row(u), 'link_rod|10.00|GBP');
  await ing(u, { component: 'sensor_with_link', basis: 'full_page' }); assert.equal((await row(u)).split('|')[0], 'unknown', 'two positives conflict');
  await ing(u, { component: 'link_rod', basis: 'full_page' }); assert.equal((await row(u)).split('|')[0], 'unknown', 'a conflict stays unknown');
});
