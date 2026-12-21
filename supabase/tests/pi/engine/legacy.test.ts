import { test } from 'node:test';
import assert from 'node:assert/strict';
import { extractRecords, stageExport } from '../../../functions/pi-research/legacy.ts';
import { db, sql } from './helpers.ts';

// These are PARSER/LOGIC fixtures, not business data. The real exports were not available to this session.
test('extractRecords understands arrays, wrapped arrays and keyed objects, and keeps original identifiers', () => {
  assert.deepEqual(extractRecords([{ id: 'a1', x: 1 }, { x: 2 }]).map((r) => r.original_id), ['a1', 'idx:1']);
  assert.deepEqual(extractRecords({ records: [{ sku: 'S-1' }], meta: [{ id: 'm' }] }).map((r) => r.original_id), ['S-1', 'm']);
  assert.deepEqual(extractRecords({ 'KEY-1': { a: 1 }, 'KEY-2': { a: 2 } }).map((r) => r.original_id), ['KEY-1', 'KEY-2']);
  assert.deepEqual(extractRecords(null), []);
});
test('staging keeps raw records, reports duplicates and conflicts, and is safe to repeat', async () => {
  const v1 = [{ id: 'L-1', make: 'Audi', model: 'Stage Q8', senspn: '4M0 907 503 B', lenF: 150, pos: 'front' }, { id: 'L-2', make: 'Audi', model: 'Stage Q9', senspn: '4M0 907 503 C', lenF: 151, pos: 'front' }, { id: 'L-1', make: 'Audi', model: 'Stage Q8', senspn: '4M0 907 503 B', lenF: 155, pos: 'front' }];
  const a = await stageExport(db, 'tgk_llv_v1', v1, 'test-batch-1');
  assert.equal(a.records, 3); assert.equal(a.inserted, 2); assert.equal(a.conflicts.length, 1, 'a repeated id with different content inside one export is a conflict; both records are kept (L-1 and L-1#2)');
  assert.equal(await sql(`select count(*) from pi_legacy_records where tool = 'lowering_link' and legacy_id in ('L-1', 'L-1#2')`), '2');
  const b = await stageExport(db, 'tgk_llv_v1', v1, 'test-batch-2');
  assert.equal(b.inserted, 0); assert.equal(b.duplicates, 3, 're-importing the same export changes nothing'); assert.equal(b.conflicts.length, 0);
  const c = await stageExport(db, 'tgk_llv_v1', [{ id: 'L-2', make: 'Audi', model: 'Stage Q9', senspn: '4M0 907 503 C', lenF: 999, pos: 'front' }], 'test-batch-3');
  assert.equal(c.conflicts.length, 1, 'same original id with different content is a conflict'); assert.equal(c.conflicts[0].original_id, 'L-2');
  assert.equal(await sql(`select payload->>'senspn' from pi_legacy_records where legacy_id = 'L-2' and outcome = 'imported'`), '4M0 907 503 C', 'payload kept exactly as exported');
  assert.equal(await sql(`select count(*) from pi_evidence where extracted->>'legacy_id' = 'L-2'`), '2', 'the original id travels with the evidence (both the original and the conflicting version)');
  const other = await stageExport(db, 'tgk_skus_v1', { 'TGK-X-1': { name: 'staged only' } }, 'test-batch-1');
  assert.equal(other.inserted, 1); assert.equal(other.mapped, undefined, 'only the lowering-link dashboard is mapped into the knowledge base');
});
test('legacy staging is not writable by staff or anonymous users', async () => {
  await assert.rejects(sql(`set role anon; select count(*) from pi_legacy_records`), /42501|permission/);
  await assert.rejects(sql(`set role authenticated; insert into pi_legacy_records (batch_id, tool, legacy_id, payload, outcome) values (gen_random_uuid(),'lowering_link','x','{}','imported')`), /42501|permission/);
  await assert.rejects(sql(`set role authenticated; select pi_legacy_begin('{}'::jsonb)`), /42501|permission/);
});
