import { test, before } from 'node:test';
import assert from 'node:assert/strict';
import { importLegacyLinks, isHeadlight } from '../../../functions/pi-research/lowering.ts';
import { db, sql } from './helpers.ts';

// NOTE: these records are SYNTHETIC examples of the Lowering Link Dashboard record shape (field names taken from the tool's source).
// The real workspace rows (tgk_llv_v1) were not available to this session, so nothing here proves anything about the live data.
const rec = (o: Record<string, unknown> = {}) => ({ make: 'Audi', model: 'Q7 legacy', chassis: '4M', ys: 2016, ye: 2023, region: 'US', suspsys: 'air', senstype: 'ride height', senspn: '4M0 907 503 A', lenF: 155, lenR: 155, thread: 'M6', endfitting: 'ball socket', pos: 'front', status: 'researched', ...o });

test('legacy records import as unverified reference data; headlight records are excluded; nothing is invented', async () => {
  const rows = [rec(), rec({ model: 'A6 headlight', senstype: 'headlight leveling', senspn: '8K0 941 273 A' }), rec({ model: 'A8 nopn', senspn: '' }), rec({ model: 'Q5 ambiguous', senspn: '8R0 907 503 B', pos: '', lenF: 150, lenR: 170 }), { make: '', model: '' }];
  const rep = await importLegacyLinks(db, rows as any, null);
  assert.equal(rep.records, 5); assert.equal(rep.excluded.length, 1); assert.equal(rep.skipped.length, 2); assert.equal(rep.needsReview.length, 1);
  assert.equal(await sql(`select count(*) from pi_part_numbers where number_norm = '8K0941273A'`), '0', 'the headlight part never enters the ride-height knowledge base');
  assert.equal(await sql(`select count(*) from pi_vehicles where model in ('A8 nopn')`), '0', 'a record without a part number creates nothing');
  assert.equal(await sql(`select status from pi_vehicle_parts vp join pi_vehicles v on v.id = vp.vehicle_id where v.model = 'Q7 legacy'`), 'unverified');
  assert.equal(await sql(`select cs.value_num from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '4M0907503A' and cs.spec_key = 'length_mm'`), '155');
  assert.equal(await sql(`select count(*) from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '8R0907503B' and cs.spec_key = 'length_mm'`), '0', 'front/rear lengths that differ with no stated position are not guessed');
  assert.equal(await sql(`select e.evidence_type || ':' || e.confidence from pi_component_specs cs join pi_evidence e on e.id = cs.evidence_id join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '4M0907503A' limit 1`), 'manual_note:50');
});
test('importing twice is harmless', async () => {
  await importLegacyLinks(db, [rec({ model: 'Q7 twice' })] as any, null);
  const n = await sql(`select count(*) from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '4M0907503A'`);
  await importLegacyLinks(db, [rec({ model: 'Q7 twice' })] as any, null);
  assert.equal(await sql(`select count(*) from pi_component_specs cs join pi_part_numbers p on p.id = cs.part_number_id where p.number_norm = '4M0907503A'`), n);
});
test('headlight detection', () => {
  assert.equal(isHeadlight({ senstype: 'headlight leveling' }), true); assert.equal(isHeadlight({ senspn: 'TGK-LL-ADJ01' }), true); assert.equal(isHeadlight({ senstype: 'ride height' }), false);
});
