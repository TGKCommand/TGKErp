import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fitmentField, priceField, partNumberEvidence, nameInQuote, identityProblem, currencyOnPage, pageDollar } from '../../../functions/pi-research/competitorfields.ts';
import { sourceStatus } from '../../../functions/pi-research/partlookup.ts';

const ID = 'Cayenne Air Suspension Lowering Links CY-100A';
const PAGE = `${ID} | Price $209.99 USD | Add to cart | Adjustable stainless rods with ball joints. | Fitment: Porsche Cayenne 958 2011-2017 | Related products | Macan lowering links $99.00 USD Porsche Macan 95B`;
const T = { make: 'Porsche', model: 'Cayenne', chassis_code: '958', year_from: 2011, year_to: 2017 };
const price = (p: unknown, q: string, page: string | null = PAGE, cur: unknown = 'USD') => priceField(p, cur, q, page, ID, 'CY-100A', 'https://s.example/p', '2026-12-22T00:00:00Z');

test('identity, fitment and price are verified from separate passages of one page', () => {
  assert.ok(nameInQuote('Cayenne Air Suspension Lowering Links', ID));
  assert.equal(partNumberEvidence('CY-100A', ID, PAGE).ok, true);
  const f = fitmentField('Fitment: Porsche Cayenne 958 2011-2017', PAGE, ID, 'CY-100A', T);
  assert.equal(f.status, 'verified', f.reason ?? ''); assert.equal(f.level, 'confirmed');
  const p = price(209.99, 'Price $209.99 USD');
  assert.deepEqual([p.status, p.amount, p.currency], ['verified', 209.99, 'USD'], p.reason ?? '');
});
test('a part number with a missing or different suffix is rejected', () => {
  assert.equal(partNumberEvidence('CY-100B', ID, PAGE).ok, false); assert.equal(partNumberEvidence('CY-100', ID, PAGE).ok, false);
});
test('fitment is not established by identity: wrong vehicle, invented wording, other product and exclusions are rejected', () => {
  const no = (q: unknown, page: string | null = PAGE) => assert.notEqual(fitmentField(q, page, ID, 'CY-100A', T).status, 'verified', String(q));
  no(undefined); no('Fits Porsche Cayenne 955 and every later model year'); no('Porsche Macan 95B'); no('Adjustable stainless rods with ball joints');
  no('Porsche Cayenne 958 2011-2017', `${ID} | Does not fit Porsche Cayenne 958 2011-2017`);
  no('Fitment: Porsche Cayenne 958 2011-2017', null);
});
test('price: search excerpts, joined passages, other products, "from" prices, several prices and missing currencies are rejected', () => {
  assert.equal(price(209.99, 'Price $209.99 USD', null).status, 'rejected');
  assert.equal(price(99, '$99.00 USD').status, 'rejected', 'related product price');
  assert.equal(price(209.99, 'Lowering Links CY-100A ... Macan $209.99').status, 'rejected');
  assert.equal(price(150, 'From $150.00 USD', `${ID} From $150.00 USD`).status, 'rejected');
  assert.equal(price(250, '$250.00 $209.99 USD', `${ID} $250.00 $209.99 USD`).status, 'rejected');
  const bare = price(209.99, '$209.99', `${ID} $209.99 Add to cart`);
  assert.deepEqual([bare.status, bare.currency], ['rejected', null]);
  assert.equal(price(209.99, '$209.99', `${ID} $209.99 Add to cart`, undefined).currency, null, 'never defaults to USD');
  assert.equal(price(209.99, '$209.99', `${ID} $209.99 | Ships to: USD CAD`).status, 'rejected', 'two dollar currencies on the page');
  assert.equal(price(209.99, '$209.99', `${ID} $209.99 | Currency USD`).currency, 'USD');
});
test('currency is read from the page beside the amount', () => {
  assert.equal(currencyOnPage('£69.98', 69.98), 'GBP'); assert.equal(currencyOnPage('CA$ 80.00', 80), 'CAD'); assert.equal(currencyOnPage('$80.00', 80), null);
  assert.equal(pageDollar('$80'), null);
});
test('source status says what actually happened', () => {
  const s = (url: string, page_status: string, quote_on_page: boolean) => ({ url, page_status, quote_on_page });
  const out = sourceStatus([s('https://www.amazon.com/x', 'read', true), s('https://a.example/x', 'inaccessible', false), s('https://b.example/x', 'read', false)]).join(' ');
  assert.match(out, /Page accessible - marketplace source, retained as unverified lead \(1\)/);
  assert.match(out, /Page not accessible \(1\)/); assert.match(out, /quotation was rejected.*\(1\)/);
  assert.ok(!/No source page could be read/.test(out));
});
test('a lift kit and a related-products listing are not accepted as the product', () => {
  assert.match(identityProblem('Cayenne Air Suspension Links', 'Cayenne Air Suspension Lift Links', null, 'Cayenne Air Suspension Lift Links') ?? '', /lift kit/);
  const page = 'Cayenne Lift Links | Related products | Macan Lowering Links $99.00 USD';
  assert.match(identityProblem('Macan Lowering Links', 'Macan Lowering Links', 'Cayenne Links', page) ?? '', /related or recommended/);
  assert.equal(identityProblem('Cayenne Lowering Links', ID, ID, PAGE), null);
});
