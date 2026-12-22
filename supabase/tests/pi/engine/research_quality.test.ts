import { test } from 'node:test';
import assert from 'node:assert/strict';
import { tick } from '../../../functions/pi-research/engine.ts';
import { seed, start, scripted, ok, findingsText, cfg, db, ageAll, one } from './helpers.ts';
import { robotsAllows, robotsMatch } from '../../../functions/pi-research/pagefetch.ts';
import { numberVariants, sourceTier, buildNotes } from '../../../functions/pi-research/partlookup.ts';
import { officialDomains } from '../../../functions/pi-research/steps.ts';

const shopify = 'User-agent: *\nDisallow: /admin\nDisallow: /cart\nDisallow: /*/checkouts\nDisallow: /collections/*sort_by*\nDisallow: /*?*preview_theme_id*\n';
test('wildcard rules no longer block the whole site', () => {
  assert.equal(robotsAllows(shopify, '/products/lowering-links'), true);
  assert.equal(robotsAllows('User-agent: *\nAllow: /\nDisallow: *?lightbox=', '/lowering-links-audi-c7'), true);
  assert.equal(robotsAllows('User-agent: *\nDisallow: /*.php$', '/audi/a6/level-sensor'), true);
});
test('what a site really forbids stays forbidden', () => {
  for (const p of ['/cart', '/admin/x', '/en/checkouts', '/collections/links?sort_by=price', '/products/a?x=1&preview_theme_id=9']) assert.equal(robotsAllows(shopify, p), false, p);
  assert.equal(robotsAllows('User-agent: *\nDisallow: *?lightbox=', '/a?lightbox=1'), false);
  assert.equal(robotsAllows('User-agent: *\nDisallow: /*.php$', '/a/index.php'), false);
  assert.equal(robotsAllows('User-agent: *\nDisallow: /', '/products/x'), false);
  assert.equal(robotsAllows('User-agent: a\nUser-agent: *\nDisallow: /private', '/private/x'), false);
  assert.equal(robotsAllows('User-agent: *\nUser-agent: b\nDisallow: /private', '/private/x'), false);
});
test('groups, precedence and anchors', () => {
  assert.equal(robotsAllows('User-agent: *\nDisallow: /\nUser-agent: TGK-PartsIntel\nDisallow: /x', '/y'), true);
  assert.equal(robotsAllows('User-agent: *\nDisallow:\nUser-agent: tgk-partsintel\nDisallow: /', '/y'), false);
  assert.equal(robotsAllows('User-agent: *\nDisallow: /shop\nAllow: /shop/parts', '/shop/parts/1'), true);
  assert.equal(robotsAllows('User-agent: ClaudeBot\nDisallow: /\n\nUser-agent: *\nDisallow: /lib/', '/audi'), true);
  assert.equal(robotsMatch('/a$', '/a/b'), false);
  assert.equal(robotsMatch('/*.pdf$', '/x/y.pdf'), true);
  assert.equal(robotsMatch('/' + '*a'.repeat(3000) + '$', '/' + 'a'.repeat(2000)), false);
});
test('official search follows the make', () => {
  assert.deepEqual(officialDomains('Porsche'), ['porsche.com']);
  assert.ok(officialDomains('audi').includes('audi.com'));
  assert.deepEqual(officialDomains('BMW'), []);
});
test('part number spellings', () => {
  assert.ok(numberVariants('4H0941285G').includes('4H0 941 285 G'));
  assert.ok(numberVariants('95834107500').includes('958 341 075 00'));
});
test('source tier never promotes an unread page', () => {
  assert.equal(sourceTier('audi.com', 'manufacturer', false), 'search_lead');
  assert.equal(sourceTier('audi.com', 'manufacturer', true), 'official_oem');
  assert.equal(sourceTier('parts.byersporsche.com', null, true), 'authorized_distributor');
  assert.equal(sourceTier('randomshop.com', null, true), 'independent_catalog');
});
test('lookup notes keep unread claims out', () => {
  const st: any = { results: [], citations: [] };
  const mk = (basis: string, url: string, quote: string) => ({ finding: { designation: 'Level sensor', dimensions: { length_mm: 90 }, applications: ['Audi A8'], related_numbers: ['4H0941285H', 'NOTQUOTED1'] }, mode: 'url_only', sourceUrl: url, domain: 'x.com', quote, basis, page: null }) as any;
  const unread = buildNotes('4H0941285G', [mk('search_snippet', 'https://x.com/1', 'Level sensor 4H0941285G 90 mm replaces 4H0941285H')], st, new Map(), null);
  assert.equal(unread.findings[0].tier, 'search_lead');
  assert.deepEqual(unread.findings[0].dimensions, {});
  assert.deepEqual(unread.findings[0].applications, []);
  assert.deepEqual(unread.findings[0].related_numbers, ['4H0941285H']);
  const other = buildNotes('4H0941285G', [mk('full_page', 'https://x.com/2', 'Some other part 123456789 entirely')], st, new Map(), null);
  assert.equal(other.findings.length, 0);
  assert.equal(other.rejected.length, 1);
});

test('a known number runs its own lookup step and creates no part records', async () => {
  await seed();
  const url = 'https://parts.example.com/p/4H0941285Z';
  const quote = 'Level sensor 4H0941285Z for Audi S6 2013';
  const f = scripted((r) => String(r.body.messages[0].content).startsWith('Identify ONE')
    ? ok({ results: [{ url, title: 'Level sensor' }], citations: [{ url, cited_text: quote }], text: findingsText([{ part_number: '4H0941285Z', designation: 'Level sensor', source_url: url, quote }]) })
    : ok({ results: [], text: findingsText([]) }));
  const before = await one('select count(*) from pi_part_numbers');
  const j = await start({ make: 'Audi', model: 'S6 lookup', known_part_numbers: ['4H0941285Z'] });
  for (let i = 0; i < 12; i++) { await ageAll(); if ((await tick(db, cfg(f.fetchFn), 60_000)).idle) break; }
  const out = JSON.parse(await one(`select output from pi_job_steps where job_id = '${j.job_id}' and kind = 'part_lookup'`));
  assert.equal(out.number, '4H0941285Z');
  assert.equal(out.lookup.length, 1);
  assert.equal(out.lookup[0].designation, 'Level sensor');
  assert.equal(out.lookup[0].quote_on_page, true);
  assert.equal(await one('select count(*) from pi_part_numbers'), before);
});
