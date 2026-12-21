import { test } from 'node:test';
import assert from 'node:assert/strict';
import { assertSandbox } from '../../../pi-sandbox/guard.ts';
import { sanitizeReport, scrubSecrets, numbersOnly, leaksSecret } from '../../../pi-sandbox/sanitize.ts';

const PROD = 'piamamighqiielfztgic'; const SB = 'abcdefghij1234567890';
const jwt = (ref: string) => 'eyJhbGciOiJIUzI1NiJ9.' + Buffer.from(JSON.stringify({ ref, role: 'service_role' })).toString('base64url') + '.c2lnbmF0dXJlLXNpZ25hdHVyZQ';

test('guard: accepts only the allow-listed sandbox; refuses production in every form', () => {
  assert.equal(assertSandbox(`https://${SB}.supabase.co`, jwt(SB), SB), SB);
  assert.equal(assertSandbox(`https://${SB}.supabase.co/`, 'sb_secret_newstylekey0123456789', SB), SB);
  assert.throws(() => assertSandbox(`https://${PROD}.supabase.co`, jwt(PROD), PROD), /production/);          // even if someone sets SANDBOX_REF to production
  assert.throws(() => assertSandbox(`https://${PROD}.supabase.co`, jwt(SB), SB), /production|does not match/);
  assert.throws(() => assertSandbox(`https://${SB}.supabase.co`, jwt(PROD), SB), /production/);               // production service key with a sandbox URL
  assert.throws(() => assertSandbox(`https://${SB}.supabase.co`, jwt('zzzzzzzzzzzzzzzzzzzz'), SB), /different project/);
  assert.throws(() => assertSandbox(`https://${SB}.supabase.co`, jwt(SB), ''), /SANDBOX_REF/);
  assert.throws(() => assertSandbox(`https://${SB}.supabase.co`, jwt(SB), 'someotherref12345678'), /does not match/);
  for (const bad of ['http://' + SB + '.supabase.co', `https://${SB}.supabase.co.evil.com`, `https://evil.com/${SB}.supabase.co`, `https://${SB}.supabase.co?x=${PROD}`, '', 'https://localhost:54321'])
    assert.throws(() => assertSandbox(bad, jwt(SB), SB));
});

test('sanitize: legacy notes, raw step output and log text never leave; counts only for imports; secrets scrubbed', () => {
  const rep = { project: { id: 'p', title: 't', type: 'vehicle', status: 'completed', input: { make: 'Audi' } },
    steps: [{ seq: 0, kind: 'plan', status: 'completed', outcome: 'completed', attempts: 1, error: null, output: { legacy: 'SECRET LEGACY ROW' } }],
    evidence: [{ id: 'e1', type: 'retailer', claim: 'c', quote: 'q', source_url: 'https://x.example/a' }, { id: 'e2', type: 'manual_note', claim: 'LEGACY DETAIL', quote: 'LEGACY DETAIL', source_url: null }],
    specs: [{ part: 'A', evidence_id: 'e1' }, { part: 'B', evidence_id: 'e2' }], parts: [], vehicle_parts: [], crossrefs: [], competitors: [], coverage: [], opportunities: [],
    log: [{ level: 'info', message: 'row 44 payload ...' }, { level: 'warn', message: 'x' }], runner: { final_status: 'completed' } };
  const out = JSON.stringify(sanitizeReport(rep));
  assert.ok(!out.includes('LEGACY') && !out.includes('row 44') && !out.includes('output'));
  assert.deepEqual(sanitizeReport(rep).specs.map((s: any) => s.part), ['A']);
  assert.equal(sanitizeReport(rep).withheld.legacy_or_unsourced_evidence_rows, 1);
  assert.deepEqual(numbersOnly([{ source_key: 'k', records: 9, inserted: 7, conflicts: [{ original_id: 'SKU-1', id: 'u' }], duplicateIds: ['a', 'b'], mapped: { imported: 5, skipped: 2, review: ['x'] } }]),
    [{ records: 9, inserted: 7, conflicts: 1, duplicateIds: 2, mapped: { imported: 5, skipped: 2, review: 1 } }].map((o) => o));
  const t = scrubSecrets('boom SECRETKEY12345 and ' + jwt(SB) + ' sk-ant-abc12345678', ['SECRETKEY12345']);
  assert.ok(!leaksSecret(t) && !t.includes('SECRETKEY12345'));
});
