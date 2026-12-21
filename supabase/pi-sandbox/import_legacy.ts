// Stage the four legacy workspace exports into a SANDBOX Parts Intelligence database as unverified historical reference data.
//   SANDBOX_URL=https://<sandbox-ref>.supabase.co SANDBOX_SERVICE_KEY=... \
//   node --experimental-strip-types import_legacy.ts tgk_llv_v1=llv.json tgk_skus_v1=skus.json tgk_mapper_v2=mapper.json tgk_mm_v1=mm.json
// Each file holds the exported `value` of that workspace row. It refuses to run against the production project and never reads or writes `workspace`.
import { readFileSync } from 'node:fs';
import { stageExport, SOURCE_KEYS } from '../functions/pi-research/legacy.ts';
import type { SourceKey } from '../functions/pi-research/legacy.ts';

const PRODUCTION_REF = 'piamamighqiielfztgic';
const url = (process.env.SANDBOX_URL ?? '').replace(/\/$/, ''); const key = process.env.SANDBOX_SERVICE_KEY ?? '';
if (!url || !key) { console.error('Set SANDBOX_URL and SANDBOX_SERVICE_KEY (sandbox project only).'); process.exit(2); }
if (url.includes(PRODUCTION_REF)) { console.error('Refusing: that is the production project.'); process.exit(2); }
const db = { async rpc(name: string, p: unknown) {
  const r = await fetch(`${url}/rest/v1/rpc/${name}`, { method: 'POST', headers: { apikey: key, authorization: `Bearer ${key}`, 'content-type': 'application/json' }, body: JSON.stringify({ p }) });
  const t = await r.text(); if (!r.ok) { let m = t; try { m = JSON.parse(t).message; } catch { /* keep raw */ } return { data: null, error: { message: String(m).split(key).join('[redacted]'), code: (() => { try { return JSON.parse(t).code; } catch { return undefined; } })() } }; }
  return { data: t ? JSON.parse(t) : null, error: null };
} };
const reports = [];
for (const arg of process.argv.slice(2)) {
  const [k, file] = arg.split('='); if (!(SOURCE_KEYS as readonly string[]).includes(k) || !file) { console.error('bad argument', arg); process.exit(2); }
  reports.push(await stageExport(db, k as SourceKey, JSON.parse(readFileSync(file, 'utf8')), `import ${new Date().toISOString()}`));
}
console.log(JSON.stringify(reports, null, 2));
