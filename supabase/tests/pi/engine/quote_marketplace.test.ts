import test from 'node:test';
import assert from 'node:assert/strict';
import { matchQuote, hasExactNumber } from '../../../functions/pi-research/quotematch.ts';
import { isMarketplace } from '../../../functions/pi-research/marketplace.ts';
import { sourceTier } from '../../../functions/pi-research/partlookup.ts';
import { tick } from '../../../functions/pi-research/engine.ts';
import { seed, start, scripted, ok, findingsText, cfg, db, ageAll, one } from './helpers.ts';

const PAGE = 'Adjustable Lowering Link Kit Audi C7 | Billet aluminum | These links replace the factory height sensor links – front and rear. | Part # 4G0 616 571 | Price $199.00 | Ships in 2 days';
const yes = (q: string, p = PAGE) => assert.equal(matchQuote(q, p).ok, true, q + ' -> ' + matchQuote(q, p).reason);
const not = (q: string, p = PAGE) => assert.equal(matchQuote(q, p).ok, false, q);

test('genuine quotes survive formatting and shortening', () => {
  yes('Adjustable Lowering Link Kit Audi C7 Billet aluminum');                 // runs across a block break
  yes('height sensor links - front and rear.');                                  // dash style
  yes('Adjustable Lowering Link Kit Audi C7...These links replace the factory height sensor links');
  yes('Lowering Link Kit Audi C7 … Part # 4G0 616 571 … Price $199.00');
});
test('unsupported quotes stay rejected', () => {
  not('Adjustable Lowering Link Kit Audi C8');                                   // wrong word
  not('Ships in 2 days...Adjustable Lowering Link Kit');                          // out of order
  not('Lowering Link Kit Audi C7 ... Price $99.00');                              // price not on the page
  not('links replace the factory struts');
  not('Audi ... links replace the factory height sensor links');                  // single word glued on
  not('Lowering Link Kit Audi C7 ... front and rear', 'Lowering Link Kit Audi C7 ' + 'filler words here '.repeat(30) + 'front and rear');
  not('This link kit ... Audi Q7 4L models', 'This link kit does not fit Audi Q7 4L models');
  not('Lowering Link Kit Audi C7 ... Price $49.00', 'Lowering Link Kit Audi C7 $199.00 Sway bar Price $49.00');
  not('Lowering Link Kit Audi C7 ... Price $49.00', 'Lowering Link Kit Audi C7 | Related products | Sway bar Price $49.00');
  not('Height sensor link kit ... fits Cayenne 958', 'Height sensor link kit 4M0907503 bracket 7L0616571 fits Cayenne 958');
});
test('the exact part number is required', () => {
  assert.equal(hasExactNumber('Part # : 4G0 412 020 A', '4G0412020A'), true);
  assert.equal(hasExactNumber('OEM 7L0-616-571', '7L0616571'), true);
  assert.equal(hasExactNumber('OEM 7L0616571A rear', '7L0616571'), false);
  assert.equal(hasExactNumber('OEM 7L0 616 571 A rear', '7L0616571'), false);
  assert.equal(hasExactNumber('OEM 17L0616571', '7L0616571'), false);
});
test('marketplaces are unverified leads whatever was read', () => {
  for (const u of ['https://www.amazon.com/dp/B0', 'amazon.co.uk', 'https://smile.amazon.de/x', 'https://www.ebay.com.au/itm/1', 'aliexpress.com']) assert.equal(isMarketplace(u), true, u);
  for (const u of ['https://amazonperformance.example.com', 'https://www.ecstuning.com/x', 'https://amazon.parts-shop.net']) assert.equal(isMarketplace(u), false, u);
  assert.equal(sourceTier('amazon.com', null, true), 'search_lead');
  assert.equal(sourceTier('amazon.com', 'retailer', true), 'search_lead');
});
test('a marketplace listing creates no part, fitment, spec or competitor, and keeps its link', async () => {
  await seed();
  const url = 'https://www.amazon.com/dp/B0TESTLEAD';
  const quote = 'Height sensor link 4H0941285Y for Audi S6 C7 2013 length 92 mm $20.00';
  const f = scripted((r) => {
    const p = String(r.body.messages[0].content);
    const finding = p.startsWith('Identify ONE') || !p.includes('aftermarket adjustable')
      ? { part_number: '4H0941285Y', part_kind: 'oem', link_function: 'ride_height_sensor', component: 'link_rod', source_url: url, quote, designation: 'Height sensor link', specs: { length_mm: 92 } }
      : { name: 'Amazon link', link_link_function: 'ride_height_sensor', component: 'link_rod', price: 20, source_url: url, quote };
    return ok({ results: [{ url, title: 'listing' }], citations: [{ url, cited_text: quote }], text: findingsText([finding]) });
  });
  const count = () => one("select (select count(*) from pi_part_numbers)||'/'||(select count(*) from pi_vehicle_parts)||'/'||(select count(*) from pi_component_specs)||'/'||(select count(*) from pi_competitor_products)");
  const before = await count();
  const j = await start({ make: 'Audi', model: 'S6 marketplace', known_part_numbers: ['4H0941285Y'] });
  for (let i = 0; i < 20; i++) { await ageAll(); if ((await tick(db, cfg(f.fetchFn), 60_000)).idle) break; }
  assert.equal(await count(), before);
  const out = JSON.parse(await one(`select output from pi_job_steps where job_id = '${j.job_id}' and kind = 'oem_search'`));
  assert.ok(out.unverified_leads?.length, JSON.stringify(out));
  assert.equal(out.unverified_leads[0].url, url);
  assert.equal(await one(`select string_agg(distinct evidence_type||':'||(extracted->>'source_class'), ',') from pi_evidence e join pi_sources s on s.id=e.source_id where s.domain='amazon.com' and e.quote like '%4H0941285Y%'`), 'ai_summary:unverified_lead');
});
