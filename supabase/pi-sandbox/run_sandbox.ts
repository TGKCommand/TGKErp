// Runs real research against a SANDBOX Supabase project and writes the evidence report as JSON. Used by the GitHub Actions workflow
// (workflow/pi-sandbox-run.yml) or by Jon on his own machine. Refuses the production project (guard.ts) and any database that is not marked as a sandbox. Never prints keys. Research output is sanitized (sanitize.ts) so no legacy/business data is written for GitHub.
//   env: SANDBOX_URL, SANDBOX_REF (allow-listed project ref), SANDBOX_SERVICE_KEY, ANTHROPIC_API_KEY, SANDBOX_OWNER_ID (a staff user id in the sandbox), optional PI_MODEL, PI_RATE_PER_MIN
//   node --experimental-strip-types run_sandbox.ts research request.json out.json
//   node --experimental-strip-types run_sandbox.ts import out.json tgk_llv_v1=llv.json tgk_skus_v1=skus.json ...
// request.json: { "title": "...", "research_type": "vehicle|part|product|oem_reverse", "category_slug": "air-suspension-lowering-links", "depth": "quick|full|deep", "input": { ... } }
import { readFileSync, writeFileSync } from 'node:fs';
import { tick } from '../functions/pi-research/engine.ts';
import { stageExport, SOURCE_KEYS } from '../functions/pi-research/legacy.ts';
import type { SourceKey } from '../functions/pi-research/legacy.ts';
import type { Db, EngineConfig } from '../functions/pi-research/types.ts';
import { assertSandbox } from './guard.ts';
import { sanitizeReport, scrubSecrets, numbersOnly } from './sanitize.ts';

const env = (k: string) => process.env[k] ?? '';
const url = env('SANDBOX_URL').trim().replace(/\/$/, ''); const key = env('SANDBOX_SERVICE_KEY'); const aKey = env('ANTHROPIC_API_KEY');
const secrets = [key, aKey].filter(Boolean);
const scrub = (s: string) => scrubSecrets(s, secrets);
try { assertSandbox(url, key, env('SANDBOX_REF')); } catch (e) { console.error(String((e as Error).message)); process.exit(2); }   // before any network call

const db: Db = { async rpc(name: string, p: unknown) {
  const r = await fetch(`${url}/rest/v1/rpc/${name}`, { method: 'POST', headers: { apikey: key, authorization: `Bearer ${key}`, 'content-type': 'application/json' }, body: JSON.stringify({ p }) });
  const t = await r.text();
  if (!r.ok) { let m = t, c; try { const j = JSON.parse(t); m = j.message; c = j.code; } catch { /* raw */ } return { data: null, error: { message: scrub(String(m)), code: c } }; }
  return { data: t ? JSON.parse(t) : null, error: null };
} };

const [cmd, ...rest] = process.argv.slice(2);
{ const m = await db.rpc('pi_is_sandbox', {}); if (m.data !== true) { console.error('Refusing: this database does not identify itself as a sandbox (pi_is_sandbox missing or false). Run prereqs.sql in the sandbox.'); process.exit(2); } }
if (cmd === 'import') {
  const [out, ...args] = rest; const reports = [];
  for (const a of args) { const [k, f] = a.split('='); if (!(SOURCE_KEYS as readonly string[]).includes(k) || !f) { console.error('bad argument', a); process.exit(2); }
    reports.push(await stageExport(db, k as SourceKey, JSON.parse(readFileSync(f, 'utf8')), `import ${new Date().toISOString()}`)); }
  writeFileSync(out, JSON.stringify(reports, null, 2)); writeFileSync(out.replace(/\.json$/, '') + '.summary.json', JSON.stringify(numbersOnly(reports), null, 2));
  console.log('import done. Full detail (original ids) is in', out, '- keep it local. Counts-only summary is in', out.replace(/\.json$/, '') + '.summary.json'); process.exit(0);
}
if (cmd === 'research') {
  const [reqFile, out] = rest; const req = JSON.parse(readFileSync(reqFile, 'utf8')); const owner = env('SANDBOX_OWNER_ID');
  if (!aKey) { console.error('ANTHROPIC_API_KEY is not set'); process.exit(2); } if (!owner) { console.error('SANDBOX_OWNER_ID is not set'); process.exit(2); }
  const cfg: EngineConfig = { apiKey: aKey, model: env('PI_MODEL') || 'claude-sonnet-4-6', anthropicUrl: 'https://api.anthropic.com/v1/messages', fetchFn: fetch, worker: 'sandbox-runner', rateLimitPerMinute: Number(env('PI_RATE_PER_MIN')) || 20,
                           stepTimeoutMs: 100000, leaseSeconds: 150, maxSearchRounds: 4, maxSearchUses: 5, now: Date.now };
  const started = await db.rpc('pi_start_research_for', { owner_id: owner, title: req.title, research_type: req.research_type, category_slug: req.category_slug, depth: req.depth ?? 'quick', input: req.input ?? {} });
  if (started.error) { console.error('could not start:', started.error.message); process.exit(1); }
  const project_id = (started.data as any).project_id; const deadline = Date.now() + 50 * 60_000; let ticks = 0; let status = '';
  while (Date.now() < deadline) {
    const t: any = await tick(db, cfg, 110000); ticks++;
    const rep: any = (await db.rpc('pi_project_report', { project_id })).data; status = rep?.project?.status ?? '';
    if (['completed', 'failed', 'cancelled', 'partial'].includes(status)) break;
    if (t?.idle) await new Promise((r) => setTimeout(r, 5000));
  }
  const report: any = (await db.rpc('pi_project_report', { project_id })).data;
  report.runner = { ticks, final_status: status, model: cfg.model, finished_at: new Date().toISOString() };
  writeFileSync(out, scrub(JSON.stringify(sanitizeReport(report), null, 2))); console.log(`project ${project_id} finished with status "${status}" after ${ticks} ticks; report written`); process.exit(status ? 0 : 1);
}
console.error('usage: run_sandbox.ts research <request.json> <out.json> | import <out.json> key=file ...'); process.exit(2);
