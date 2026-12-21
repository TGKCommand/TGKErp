import { test, before } from 'node:test';
import assert from 'node:assert/strict';
import { tick } from '../../../functions/pi-research/engine.ts';
import { ok, scripted, findingsText, cfg, db, sql, asUser, seed, STAFF } from './helpers.ts';

before(seed);
test('runner functions: start on behalf of a named staff user; non-staff refused; report carries sources and quotes', async () => {
  const q = 'Audi 4H0 616 571 Z height sensor link, length 155 mm, ball socket end';
  const f = { part_number: '4H0 616 571 Z', part_kind: 'oem', manufacturer: 'Audi', position: 'front', link_function: 'ride_height_sensor', component: 'link_rod', specs: { length_mm: 155 }, source_kind: 'retailer', source_url: 'https://parts.example/z', quote: q };
  const fx = scripted((r) => (String(r.body.messages[0].content).includes('aftermarket adjustable') ? ok({ text: findingsText([]) }) : ok({ results: [{ url: 'https://parts.example/z', title: 'Z' }], citations: [{ url: 'https://parts.example/z', cited_text: q }], text: findingsText([f]) })));
  const started = await db.rpc('pi_start_research_for', { owner_id: STAFF, title: 'runner', research_type: 'vehicle', category_slug: 'air-suspension-lowering-links', depth: 'quick', input: { make: 'Audi', model: 'A4 runner' } });
  assert.equal(started.error, null);
  assert.equal(await sql(`select owner_id from pi_jobs where id = '${started.data.job_id}'`), STAFF);
  assert.equal((await db.rpc('pi_start_research_for', { owner_id: '00000000-0000-0000-0000-00000000dead', research_type: 'vehicle' })).error?.code, '42501');
  for (let i = 0; i < 12; i++) { await sql(`update pi_job_steps set run_after = now() - interval '1 second' where status = 'queued'`); if ((await tick(db, cfg(fx.fetchFn), 20000)).idle) break; }
  const rep = (await db.rpc('pi_project_report', { project_id: started.data.project_id })).data;
  assert.equal(rep.project.status, 'completed');
  assert.equal(rep.evidence[0].source_url, 'https://parts.example/z'); assert.equal(rep.evidence[0].quote, q);
  assert.equal(rep.parts[0].number, '4H0 616 571 Z'); assert.equal(rep.specs[0].value_num, 155); assert.equal(rep.vehicle_parts[0].status, 'unverified');
  await assert.rejects(asUser(STAFF, `select pi_project_report('{}'::jsonb)`), /42501|permission/);
});
