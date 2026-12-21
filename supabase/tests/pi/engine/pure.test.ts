import { test } from 'node:test';
import assert from 'node:assert/strict';
import { compareParts, candidatePairs } from '../../../functions/pi-research/crossref.ts';
import type { PartView, SpecRow } from '../../../functions/pi-research/crossref.ts';
import { LOWERING_LINKS } from '../../../functions/pi-research/categories.ts';
import { score } from '../../../functions/pi-research/opportunity.ts';
import type { OppInputs } from '../../../functions/pi-research/opportunity.ts';
import { similarity, priceFromQuote } from '../../../functions/pi-research/competitor.ts';
import { numberInQuote, parseFindings, checkFindings, emptyState } from '../../../functions/pi-research/anthropic.ts';

let ev = 0;
const row = (spec_key: string, v: number | string, evidence_type = 'retailer', url = 'https://a.example/p', confidence = 70): SpecRow =>
  ({ spec_key, value_num: typeof v === 'number' ? v : null, value_text: typeof v === 'string' ? v : null, evidence_id: 'e' + ++ev, confidence, evidence_type, source_url: url });
const part = (id: string, specs: SpecRow[], extra: Partial<PartView> = {}): PartView => ({ part_number_id: id, number: id, superseded_by: null, specs, ...extra });
const C = LOWERING_LINKS;

test('cross-reference: a critical mismatch is not compatible', () => {
  const v = compareParts(part('a', [row('length_mm', 155), row('end_fitting', 'ball')]), part('b', [row('length_mm', 170), row('end_fitting', 'ball')]), C);
  assert.equal(v.relation, 'not_compatible'); assert.match(v.notes, /length_mm/);
});
test('cross-reference: a shared platform or vehicle is never evidence (no measurements -> insufficient_evidence)', () => {
  const v = compareParts(part('a', []), part('b', []), C);
  assert.equal(v.relation, 'insufficient_evidence'); assert.deepEqual(v.evidence_ids, []);
});
test('cross-reference: matching dimensions from AI summaries alone never reach direct', () => {
  const ai = (k: string, x: number | string, url: string) => row(k, x, 'ai_summary', url, 40);
  const v = compareParts(part('a', [ai('length_mm', 155, 'https://x.example/1'), ai('end_fitting', 'ball', 'https://x.example/1')]), part('b', [ai('length_mm', 155, 'https://y.example/2'), ai('end_fitting', 'ball', 'https://y.example/2')]), C);
  assert.equal(v.relation, 'potential_interchange'); assert.equal(v.downgraded, true);
});
test('cross-reference: one retailer page alone stays potential; two independent domains or one authoritative document make it direct', () => {
  const one = compareParts(part('a', [row('length_mm', 155, 'retailer', 'https://shop.example/a'), row('end_fitting', 'ball', 'retailer', 'https://shop.example/a')]),
                           part('b', [row('length_mm', 155.2, 'retailer', 'https://shop.example/b'), row('end_fitting', 'ball', 'retailer', 'https://shop.example/b')]), C);
  assert.equal(one.relation, 'potential_interchange');
  const two = compareParts(part('a', [row('length_mm', 155, 'retailer', 'https://shop.example/a'), row('end_fitting', 'ball', 'retailer', 'https://shop.example/a')]),
                           part('b', [row('length_mm', 155, 'forum', 'https://forum.example/b'), row('end_fitting', 'ball', 'forum', 'https://forum.example/b')]), C);
  assert.equal(two.relation, 'direct_interchange');
  const oem = compareParts(part('a', [row('length_mm', 155, 'oem_doc', 'https://oem.example/c'), row('end_fitting', 'ball', 'oem_doc', 'https://oem.example/c')]),
                           part('b', [row('length_mm', 155, 'retailer', 'https://shop.example/b'), row('end_fitting', 'ball', 'retailer', 'https://shop.example/b')]), C);
  assert.equal(oem.relation, 'direct_interchange'); assert.ok(oem.confidence <= 85);
});
test('cross-reference: missing required measurements stay potential and say what to measure; conflicting values are not compared', () => {
  const v = compareParts(part('a', [row('length_mm', 155)]), part('b', [row('length_mm', 155)]), C);
  assert.equal(v.relation, 'potential_interchange'); assert.ok(v.needs.includes('end_fitting'));
  const k = compareParts(part('a', [row('length_mm', 155), row('length_mm', 160), row('end_fitting', 'ball')]), part('b', [row('length_mm', 155), row('end_fitting', 'ball')]), C);
  assert.notEqual(k.relation, 'direct_interchange'); assert.ok(k.needs.some((n) => n.includes('sources disagree')));
});
test('cross-reference: supersession is direct only when it has evidence', () => {
  const noEv = compareParts(part('a', [], { superseded_by: 'b' }), part('b', []), C);
  assert.equal(noEv.relation, 'potential_interchange', 'a supersession without evidence is only a hint');
  const withEv = compareParts(part('a', [], { superseded_by: 'b', supersession_evidence_id: 'ev-s' }), part('b', []), C);
  assert.equal(withEv.relation, 'direct_interchange'); assert.ok(withEv.evidence_ids.includes('ev-s'));
});
test('cross-reference: candidate pairs are capped and never pair a part with itself', () => {
  const mine = Array.from({ length: 40 }, (_, i) => 'm' + i);
  const p = candidatePairs(mine, ['o1', 'o2'], 200);
  assert.equal(p.length, 200); assert.ok(p.every(([x, y]) => x !== y));
});

const base = (): OppInputs => ({ vehicles: [], our_parts: [], vehicle_parts: [], crossrefs: [], competitors: [], coverage: [] });
test('opportunity: missing inputs stay missing, weights renormalise, and coverage of the score is reported', () => {
  const i = base(); i.vehicles = [{ id: 'v1', make: 'A', model: 'B', chassis_code: null }]; i.vehicle_parts = [{ vehicle_id: 'v1', part_number_id: 'p1', status: 'unverified' }];
  const r = score(i, {});
  const g = r.groups[0];
  assert.equal(g.components.population, null); assert.equal(g.components.price_headroom, null); assert.equal(g.components.competition_gap, null);
  assert.ok(g.coverage < 0.6); assert.equal(g.recommendation, 'research_more', 'too little data to recommend building anything');
  assert.ok(r.missing.some((m) => m.includes('population')) && r.missing.some((m) => m.includes('competitor research')));
});
test('opportunity: "no competitors found" needs completed competitor research; never-searched is not a gap', () => {
  const i = base(); i.vehicles = [{ id: 'v1', make: 'A', model: 'B', chassis_code: null }]; i.vehicle_parts = [{ vehicle_id: 'v1', part_number_id: 'p1', status: 'unverified' }];
  assert.equal(score(i, {}).groups[0].components.competition_gap, null);
  i.coverage = [{ vehicle_id: 'v1', topic: 'competitors', outcome: 'no_results' }];
  assert.equal(score(i, {}).groups[0].components.competition_gap, 100);
  i.coverage = [{ vehicle_id: 'v1', topic: 'competitors', outcome: 'source_unavailable' }];
  assert.equal(score(i, {}).groups[0].components.competition_gap, null, 'a failed search says nothing about competitors');
});
test('opportunity: saturated markets are flagged; price headroom only with a supplied reference price', () => {
  const i = base(); i.vehicles = [{ id: 'v1', make: 'A', model: 'B', chassis_code: null }]; i.vehicle_parts = [{ vehicle_id: 'v1', part_number_id: 'p1', status: 'unverified' }];
  i.coverage = [{ vehicle_id: 'v1', topic: 'competitors', outcome: 'completed' }];
  i.competitors = [1, 2, 3, 4].map((n) => ({ vehicle_id: 'v1', competitor_id: 'c' + n, price: 100 }));
  assert.equal(score(i, {}).groups[0].recommendation, 'avoid_saturated');
  assert.equal(score(i, {}).groups[0].components.price_headroom, null);
  assert.equal(score(i, { referencePrice: 60 }).groups[0].components.price_headroom, 40);
});
test('opportunity: confirmed and potential coverage are separate, and the smallest number of new designs is computed', () => {
  const i = base();
  i.vehicles = ['v1', 'v2', 'v3', 'v4'].map((id) => ({ id, make: 'A', model: id, chassis_code: null }));
  i.our_parts = [{ part_number_id: 'ours' }];
  i.vehicle_parts = [{ vehicle_id: 'v1', part_number_id: 'ours', status: 'verified_measurement' },     // v1: our own verified part
                     { vehicle_id: 'v2', part_number_id: 'p2', status: 'unverified' },                 // v2: p2 verified-direct to ours -> confirmed
                     { vehicle_id: 'v3', part_number_id: 'p3', status: 'unverified' },                 // v3: p3 only potential to ours
                     { vehicle_id: 'v4', part_number_id: 'p4', status: 'unverified' }];                // v4: nothing known
  i.crossrefs = [{ id: 'c1', left: 'p2', right: 'ours', relation: 'direct_interchange', status: 'verified_oem_doc', confidence: 90, strong: true },
                 { id: 'c2', left: 'p3', right: 'ours', relation: 'potential_interchange', status: 'unverified', confidence: 40, strong: false }];
  const r = score(i, {});
  assert.equal(r.alreadyCovered, 2); assert.equal(r.potentiallyCovered, 1); assert.equal(r.uncovered, 1);
  assert.equal(r.newDesignsConfirmed, 2, 'p3 and p4 each need a design unless p3 is confirmed');
  assert.equal(r.newDesignsIfPotentialConfirmed, 1, 'only p4 would remain');
  const g3 = r.groups.find((g) => g.vehicle_ids.includes('v3'))!; assert.equal(g3.recommendation, 'modify_existing'); assert.equal(g3.potential_cover, true);
});
test('opportunity: an unverified direct crossref does not count as confirmed coverage', () => {
  const i = base(); i.vehicles = [{ id: 'v2', make: 'A', model: 'v2', chassis_code: null }]; i.our_parts = [{ part_number_id: 'ours' }];
  i.vehicle_parts = [{ vehicle_id: 'v2', part_number_id: 'p2', status: 'unverified' }];
  i.crossrefs = [{ id: 'c1', left: 'p2', right: 'ours', relation: 'direct_interchange', status: 'unverified', confidence: 80, strong: true }];
  const r = score(i, {}); assert.equal(r.alreadyCovered, 0); assert.equal(r.potentiallyCovered, 1);
});

test('competitors: similar designs are never called identical; prices must be in the quote', () => {
  assert.equal(similarity({ id: 'a', dims: { length_mm: 155, thread: 'M6' } }, { id: 'b', dims: { length_mm: 155.2, thread: 'm6' } }).similar, true);
  assert.match(similarity({ id: 'a', dims: { length_mm: 155, thread: 'M6' } }, { id: 'b', dims: { length_mm: 155 } }).basis, /too few/);
  assert.equal(similarity({ id: 'a', dims: { length_mm: 155, thread: 'M6' } }, { id: 'b', dims: { length_mm: 170, thread: 'M6' } }).similar, false);
  assert.equal(priceFromQuote(49.99, 'Now only $49.99 with free shipping'), 49.99);
  assert.equal(priceFromQuote(39.99, 'Now only $49.99 with free shipping'), null);
  assert.equal(priceFromQuote(1249.5, 'Price: $1,249.50'), 1249.5); assert.equal(priceFromQuote(49.99, 'Price: $49.995'), null); assert.equal(priceFromQuote(50, 'Price: $49.99'), null);
});
test('grounding helpers: numbers must occur in the quote as whole numbers; findings must be parseable', () => {
  assert.equal(numberInQuote(155, 'length 155 mm'), true); assert.equal(numberInQuote(55, 'length 155 mm'), false); assert.equal(numberInQuote(15, 'length 155 mm'), false);
  assert.equal(numberInQuote(155.5, 'length 155.5 mm'), true); assert.equal(numberInQuote(155, 'length 155.5 mm'), false);
  assert.deepEqual(parseFindings('x ```json\n{"findings":[{"a":1}]}\n``` y'), [{ a: 1 }]); assert.equal(parseFindings('no json here'), null);
  const st = emptyState(); st.results = [{ url: 'https://a.example/p?x=1', title: '' }];
  const r = checkFindings([{ source_url: 'https://www.a.example/p', quote: 'twelve chars or more here' }, { source_url: 'https://b.example', quote: 'twelve chars or more here' }, { source_url: 'https://a.example/p', quote: 'short' }], st);
  assert.equal(r.accepted.length, 1); assert.equal(r.rejected.length, 2);
});

import { normPosition } from '../../../functions/pi-research/steps.ts';
test('normPosition: model wording maps to allowed positions; anything else is unspecified', () => {
  assert.equal(normPosition('Front Left'), 'front_left'); assert.equal(normPosition('rear-right'), 'rear_right'); assert.equal(normPosition('front'), 'front');
  for (const bad of ['left', 'driver side', '', null, undefined, 'ALL AXLES']) assert.equal(normPosition(bad), 'unspecified');
  assert.equal(normPosition('ALL'), 'all');
});

import { quoteIsCited, isHeadlightText } from '../../../functions/pi-research/anthropic.ts';
test('quoteIsCited: pieces joined with "..." are checked against the cited text of the same page only', () => {
  const cit = [{ url: 'https://a.example/p?utm_source=x', cited_text: 'Front Left (Driver\'s Side) | 4H0941285G | This is the most common number for the front left.' }, { url: 'https://b.example/q', cited_text: 'something else entirely about 4H0941999Z' }];
  assert.equal(quoteIsCited('Front Left (Driver\'s Side) | 4H0941285G ... most common number for the front left.', 'https://www.a.example/p', cit), true);
  assert.equal(quoteIsCited('4H0941285G is listed for the A8', 'https://a.example/p', cit), false);            // not in the cited text
  assert.equal(quoteIsCited('Front Left (Driver\'s Side) | 4H0941285G', 'https://b.example/q', cit), false);   // cited text belongs to another page
  assert.equal(quoteIsCited('short ... x', 'https://a.example/p', cit), false);                                // pieces too short to prove anything
});
test('isHeadlightText: catches headlight/headlamp leveling pages in English and German, leaves ride-height pages alone', () => {
  assert.equal(isHeadlightText('HEADLAMP LEVEL CONTROL, rear'), true);
  assert.equal(isHeadlightText('x', 'https://parts.audiusa.com/p/Audi__Q7/Headlight-Level-Sensor/64369282/4M0941310H.html'), true);
  assert.equal(isHeadlightText('Niveausensor links hinten Leuchtweitenregelung'), true);
  assert.equal(isHeadlightText('Audi A8 D4 Rear Left Height Control Sensor 4H0-941-309-C', 'https://aerosus.com/x'), false);
});
