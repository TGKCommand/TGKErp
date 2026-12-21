// Phase 6 fixes: component classification, headlight rejection, TGK exclusion, trusted-source typing, opportunity gate, citations. Pure logic, no database.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { classifyComponent, headlightFields, isHeadlightText, evidenceTypeFor, confidenceFor, quoteIsCited, checkFindings, emptyState, UNKNOWN_COMPONENT_CAP } from '../../../functions/pi-research/anthropic.ts';
import { isTgkOwned, isTgkDomain } from '../../../functions/pi-research/exclusions.ts';
import { evaluate, prepareInputs, MIN_EVIDENCE_CONFIDENCE, MIN_VERIFIED_PRICES } from '../../../functions/pi-research/opportunity.ts';
import type { OppInputs } from '../../../functions/pi-research/opportunity.ts';
import { compareParts } from '../../../functions/pi-research/crossref.ts';
import { LOWERING_LINKS } from '../../../functions/pi-research/categories.ts';

// ------------------------------------------------------------------------------------------------ headlight false positives
const st = (results: { url: string; title: string }[] = [], citations: { url: string; cited_text: string; title?: string }[] = []) => ({ results, citations });
test('headlight: a "suspension height sensor" quote does not rescue a page whose URL is about xenon auto-leveling (the live cars-equipment.com false positive)', () => {
  const url = 'https://www.cars-equipment.com/en/shop/xenon-autoleveling-kits/4h0941309c';
  const hit = headlightFields(st([{ url, title: 'Level sensor 4H0941309C' }]), url, '4H0941309C Audi A6 / A7 / A8 Suspension Height Sensor - Rear Left');
  assert.deepEqual(hit, ['URL']);
});
test('headlight: the search-result title alone is enough', () => {
  const url = 'https://shop.example/p/4h0941286g';
  assert.deepEqual(headlightFields(st([{ url, title: 'Headlight Level Sensor 4H0941286G' }]), url, 'Audi 4H0941286G suspension height sensor'), ['search result title']);
});
test('headlight: the source page title (from the citation) alone is enough', () => {
  const url = 'https://shop.example/p/8k0941273';
  assert.deepEqual(headlightFields(st([{ url, title: 'Sensor 8K0941273' }], [{ url, cited_text: 'suspension height sensor', title: 'Leuchtweitenregulierung Sensor hinten' }]), url, 'suspension height sensor 8K0941273'), ['page title']);
});
test('headlight: lighting wording in any of the three places is caught, in several languages and spellings', () => {
  for (const t of ['Headlamp leveling sensor', 'HEADLIGHT-LEVEL-SENSOR', 'Scheinwerfer Niveausensor', 'Leuchtweitenregelung', 'Xenon autoleveling kit', 'bi-xenon level sensor', 'LWR sensor', 'Lighting sensor rear', 'adaptive front lighting AFS sensor'])
    assert.equal(isHeadlightText(t), true, t);
  for (const t of ['Air suspension lowering link kit', 'Ride height sensor link, adjustable', 'Niveausensor mit Gestänge', 'Audi A8 D4 height sensor rod'])
    assert.equal(isHeadlightText(t), false, t);
});
test('headlight: a clean ride-height page passes', () => {
  const url = 'https://aerosus.com/audi/a8-d4/level-sensor-with-linkages';
  assert.deepEqual(headlightFields(st([{ url, title: 'Audi A8 D4 rear right level sensor with linkages' }], [{ url, cited_text: 'x', title: 'Level sensor with linkages' }]), url, 'Level sensor with linkages 4H0941310C'), []);
});

// ------------------------------------------------------------------------------------------------ component classification
test('component: sensor_only is classified and (by the engine) rejected', () => {
  const r = classifyComponent('sensor_only', 'Rear air suspension level height sensor 4M0907503');
  assert.equal(r.component, 'sensor_only');
});
test('component: a link-rod label on a page with no link or rod wording becomes sensor_only, never a link', () => {
  const r = classifyComponent('link_rod', 'Rear air suspension level height sensor 4M0907503 taken from Audi Q7');
  assert.equal(r.component, 'sensor_only');
});
test('component: a sensor assembly that includes a coupling rod is sensor_with_link, even when the model calls it a link', () => {
  for (const text of ['Package includes: Level sensor with linkages 4H0941310C', 'Niveausensor mit Gestänge 4H0941285G', 'height sensor incl. coupling rod 4H0941285H', 'sensor assembly 4H0941286G with rod']) {
    assert.equal(classifyComponent('link_rod', text).component, 'sensor_with_link', text);
    assert.equal(classifyComponent('sensor_with_link', text).component, 'sensor_with_link', text);
  }
});
test('component: sensor_with_link needs link or rod wording in the text, otherwise it is unknown (unverified)', () => {
  assert.equal(classifyComponent('sensor_with_link', 'Height sensor 4H0941310C Audi A8 rear right').component, 'unknown');
});
test('component: an actual aftermarket lowering link is link_rod', () => {
  for (const text of ['Air Suspension Lowering Link Kit - Stage 1 012740LA01 - 13mm drop', 'VWR436000 4x Billet Aluminum Adjuster Rods, 4x Ball Joint', 'Fully adjustable ride height sensor links for Audi A8 / S8'])
    assert.equal(classifyComponent('link_rod', text).component, 'link_rod', text);
});
test('component: missing, empty or invalid classifications are unknown - never guessed', () => {
  for (const v of [undefined, null, '', 'link', 'LINK_ROD ', 42]) assert.equal(classifyComponent(v, 'Air Suspension Lowering Link Kit').component, 'unknown', String(v));
});
test('component: the label can only be downgraded by the text, never upgraded', () => {
  assert.notEqual(classifyComponent('unknown', 'Air Suspension Lowering Link Kit').component, 'link_rod');
  assert.notEqual(classifyComponent('sensor_only', 'Air Suspension Lowering Link Kit').component, 'link_rod');
});

// ------------------------------------------------------------------------------------------------ TGK exclusion
test('TGK exclusion: TGK Motorsport, Nemesis Autosport and TGK-owned storefronts are never competitors', () => {
  assert.equal(isTgkOwned({ name: 'TGK Motorsport Lowering Links - Audi D4/D4.5 A8/A8L/S8' }), true);
  assert.equal(isTgkOwned({ name: 'Anything', manufacturer: 'TGK Motorsport' }), true);
  assert.equal(isTgkOwned({ name: 'Lowering Links', url: 'https://www.nemesisautosport.com/products/tgk-motorsport-d4-lowering-links' }), true);
  assert.equal(isTgkOwned({ name: 'Some other brand link', url: 'https://nemesisautosport.com/products/other' }), true, 'any listing on a TGK-owned storefront');
  assert.equal(isTgkOwned({ name: 'Nemesis Autosport Link Kit' }), true);
  assert.equal(isTgkOwned({ name: 'x', url: 'https://shop.tgkmotorsport.com/p/1' }), true, 'subdomains of TGK domains');
  assert.equal(isTgkOwned({ name: 'x', part_number: 'TGK-LL-0412' }), true);
  assert.equal(isTgkDomain('https://tgkcommand.github.io/TGK/'), true);
});
test('TGK exclusion: genuine competitors are not caught', () => {
  assert.equal(isTgkOwned({ name: 'Air Suspension Lowering Link Kit - Stage 1', manufacturer: 'ECS Tuning', url: 'https://www.ecstuning.com/b-ecs-parts/air-suspension-lowering/' }), false);
  assert.equal(isTgkOwned({ name: 'Racingline VWR436000', url: 'https://www.racingline.com/lowering-links-audi-c7' }), false);
  assert.equal(isTgkDomain('https://notnemesisautosport.com/'), false, 'only exact domains and their subdomains');
});

// ------------------------------------------------------------------------------------------------ trusted sources / retailer vs manufacturer
test('sources: a retailer domain is always retailer evidence, even when the model or the page claims manufacturer', () => {
  assert.equal(evidenceTypeFor('quote_verified', 'retailer', 'manufacturer'), 'retailer');
  assert.equal(evidenceTypeFor('quote_verified', 'retailer', 'forum'), 'retailer');
  assert.notEqual(evidenceTypeFor('quote_verified', 'retailer', 'manufacturer'), 'manufacturer');
});
test('sources: manufacturer and OEM-catalog domains give manufacturer / OEM-document evidence; an unlisted domain can never', () => {
  assert.equal(evidenceTypeFor('quote_verified', 'manufacturer', 'retailer'), 'manufacturer');
  assert.equal(evidenceTypeFor('quote_verified', 'oem_catalog', 'retailer'), 'oem_doc');
  for (const claimed of ['manufacturer', 'oem_doc', 'oem_catalog', 'anything']) assert.equal(evidenceTypeFor('quote_verified', null, claimed), 'ai_summary', claimed);
});
test('sources: an unverified quote is an AI summary at confidence 40 whatever the domain', () => {
  for (const trusted of ['manufacturer', 'retailer', 'oem_catalog', null]) { assert.equal(evidenceTypeFor('url_only', trusted, 'manufacturer'), 'ai_summary'); assert.equal(confidenceFor('url_only', 'ai_summary', 95), 40); }
  assert.equal(confidenceFor('quote_verified', 'retailer', 99), 70, 'retailer evidence is capped below manufacturer evidence');
  assert.equal(confidenceFor('quote_verified', 'manufacturer', 99), 85);
});

// ------------------------------------------------------------------------------------------------ verified vs unverified citations
test('citations: a quote counts as verified only when the cited text of the same page contains it', () => {
  const cit = [{ url: 'https://a.example/p', cited_text: 'Level sensor with linkages 4H0941310C - Audi A8 rear right' }];
  assert.equal(quoteIsCited('Level sensor with linkages 4H0941310C', 'https://a.example/p', cit), true);
  assert.equal(quoteIsCited('Level sensor with linkages 4H0941310C', 'https://b.example/other', cit), false, 'cited text of a different page does not count');
  assert.equal(quoteIsCited('Lowering link, length 155 mm, ball joint', 'https://a.example/p', cit), false, 'invented wording is not verified');
  assert.equal(quoteIsCited('Level sensor with linkages 4H0941310C ... Audi A8 rear right', 'https://a.example/p', cit), true, 'pieces joined with ... are each checked');
  assert.equal(quoteIsCited('Level sensor with linkages 4H0941310C ... made up words here', 'https://a.example/p', cit), false);
});
test('citations: checkFindings marks verified vs url_only and rejects unseen URLs', () => {
  const s = emptyState(); s.results = [{ url: 'https://a.example/p', title: 'A' }]; s.citations = [{ url: 'https://a.example/p', cited_text: 'Lowering Link Kit 012740LA01 price $199.00' }];
  const { accepted, rejected } = checkFindings([
    { source_url: 'https://a.example/p', quote: 'Lowering Link Kit 012740LA01 price $199.00' },
    { source_url: 'https://a.example/p', quote: 'Lowering Link Kit 012740LA01 only $9.99 today' },
    { source_url: 'https://never.example/x', quote: 'Lowering Link Kit 012740LA01 price $199.00' }], s);
  assert.deepEqual(accepted.map((a) => a.mode), ['quote_verified', 'url_only']);
  assert.equal(rejected.length, 1);
});

// ------------------------------------------------------------------------------------------------ insufficient evidence
test('insufficient evidence: parts with no comparable stated dimensions are never matched', () => {
  const v = compareParts({ part_number_id: 'a', number: 'a', superseded_by: null, specs: [] }, { part_number_id: 'b', number: 'b', superseded_by: null, specs: [] }, LOWERING_LINKS);
  assert.equal(v.relation, 'insufficient_evidence'); assert.deepEqual(v.evidence_ids, []);
});

// ------------------------------------------------------------------------------------------------ opportunity gate
const V = (id: string) => ({ id, make: 'Audi', model: id, chassis_code: null });
interface Opts { conf?: number | null; component?: string | null; prices?: { url: string; price: number | null; verified?: boolean; name?: string; manufacturer?: string }[]; searched?: boolean }
function inputs(o: Opts = {}): OppInputs {
  const prices = o.prices ?? [];
  return { vehicles: [V('v1')], our_parts: [],
    vehicle_parts: [{ vehicle_id: 'v1', part_number_id: 'p1', status: 'unverified', component: o.component === undefined ? 'sensor_with_link' : o.component, applicability: (o as any).appl === undefined ? 'confirmed' : (o as any).appl, evidence_confidence: o.conf === undefined ? 70 : o.conf }],
    crossrefs: [],
    competitors: prices.map((p, i) => ({ vehicle_id: 'v1', competitor_id: 'c' + i, price: p.price, name: p.name ?? 'Lowering Link Kit ' + i, url: p.url, manufacturer: p.manufacturer ?? null, price_verified: p.verified ?? true })),
    coverage: o.searched === false ? [] : [{ vehicle_id: 'v1', topic: 'competitors', outcome: 'completed' }] };
}
const THREE = [{ url: 'https://a.example/x', price: 150 }, { url: 'https://b.example/y', price: 180 }, { url: 'https://c.example/z', price: 210 }];
const USER = { referencePrice: 120, complexity: 40, population: { v1: 60 } };

test('opportunity gate: with every required input the group is scored', () => {
  const r = evaluate(inputs({ prices: THREE }), USER);
  assert.equal(r.eligible.length, 1, JSON.stringify(r.blocked)); assert.equal(r.blocked.length, 0);
  assert.equal(typeof r.eligible[0].score, 'number'); assert.equal(r.eligible[0].coverage, 1);
  assert.equal(r.requirements.min_evidence_confidence, MIN_EVIDENCE_CONFIDENCE); assert.equal(r.requirements.min_verified_competitor_prices, MIN_VERIFIED_PRICES);
});
test('opportunity gate: missing data produces no score, and says exactly what is missing (the live run scored 41-51 from almost nothing)', () => {
  const r = evaluate(inputs({ conf: 40, prices: [] }), {});
  assert.equal(r.eligible.length, 0); assert.equal(r.blocked.length, 1);
  const m = r.blocked[0].missing.join(' | ');
  assert.match(m, /evidence confidence 40 is below the required 55/); assert.match(m, /0 of 3 required/); assert.match(m, /reference price/); assert.match(m, /complexity/); assert.match(m, /population/);
  assert.ok(!('score' in r.blocked[0]), 'a blocked group carries no score');
});
test('opportunity gate: evidence confidence must be at least 55 (54 fails, 55 passes) and must exist', () => {
  assert.equal(evaluate(inputs({ conf: 54, prices: THREE }), USER).eligible.length, 0);
  assert.equal(evaluate(inputs({ conf: 55, prices: THREE }), USER).eligible.length, 1);
  const none = evaluate(inputs({ conf: null, prices: THREE }), USER); assert.equal(none.eligible.length, 0); assert.match(none.blocked[0].missing.join(' '), /no recorded evidence/);
});
test('opportunity gate: AI-summary evidence (confidence 40) can never support a score', () => {
  const r = evaluate(inputs({ conf: confidenceFor('url_only', 'ai_summary', 90), prices: THREE }), USER); assert.equal(r.eligible.length, 0);
});
test('opportunity gate: three verified competitor prices from three independent sites are required (two fail, same site three times fails)', () => {
  assert.equal(evaluate(inputs({ prices: THREE.slice(0, 2) }), USER).eligible.length, 0);
  const same = [1, 2, 3].map((n) => ({ url: `https://a.example/p${n}`, price: 100 + n }));
  const r = evaluate(inputs({ prices: same }), USER); assert.equal(r.eligible.length, 0); assert.match(r.blocked[0].missing.join(' '), /1 of 3 required/);
});
test('opportunity gate: unverified prices and missing prices do not count', () => {
  const r = evaluate(inputs({ prices: [{ ...THREE[0], verified: false }, THREE[1], { url: 'https://c.example/z', price: null }] }), USER);
  assert.equal(r.eligible.length, 0); assert.match(r.blocked[0].missing.join(' '), /1 of 3 required/);
  assert.equal(prepareInputs(inputs({ prices: [{ ...THREE[0], verified: false }] })).competitors[0].price, null, 'an unverified price is removed before scoring');
});
test('opportunity gate: TGK products and TGK-owned storefronts do not count as competitors or as prices', () => {
  const withTgk = [...THREE.slice(0, 2), { url: 'https://www.nemesisautosport.com/products/tgk-motorsport-d4-lowering-links', price: 199 }];
  assert.equal(evaluate(inputs({ prices: withTgk }), USER).eligible.length, 0, 'two genuine prices + one Nemesis listing is still two');
  assert.equal(prepareInputs(inputs({ prices: withTgk })).competitors.length, 2);
  const byName = [...THREE.slice(0, 2), { url: 'https://shop.example/q', price: 199, name: 'TGK Motorsport Lowering Links' }];
  assert.equal(evaluate(inputs({ prices: byName }), USER).eligible.length, 0);
  assert.equal(evaluate(inputs({ prices: [...THREE, ...withTgk.slice(2)] }), USER).eligible.length, 1, 'three genuine prices still pass when a TGK listing is also present');
});
test('opportunity gate: competitor research that never completed blocks the score', () => {
  const r = evaluate(inputs({ prices: THREE, searched: false }), USER); assert.equal(r.eligible.length, 0); assert.match(r.blocked[0].missing.join(' '), /competitor research not completed/);
});
test('opportunity gate: user-supplied reference price, complexity and population are all required - nothing is guessed', () => {
  assert.equal(evaluate(inputs({ prices: THREE }), { complexity: 40, population: { v1: 60 } }).eligible.length, 0);
  assert.equal(evaluate(inputs({ prices: THREE }), { referencePrice: 120, population: { v1: 60 } }).eligible.length, 0);
  assert.equal(evaluate(inputs({ prices: THREE }), { referencePrice: 120, complexity: 40 }).eligible.length, 0);
});
test('opportunity gate: parts of unknown, unclassified or sensor-only kind never create an opportunity', () => {
  for (const component of ['unknown', null, 'sensor_only']) { const r = evaluate(inputs({ component, prices: THREE }), USER); assert.equal(r.groupCount, 0, String(component)); assert.equal(r.eligible.length, 0); }
  assert.equal(evaluate(inputs({ component: 'link_rod', prices: THREE }), USER).eligible.length, 1);
});
test('component cap constant: unknown parts stay at or below 30', () => { assert.ok(UNKNOWN_COMPONENT_CAP <= 30); });
