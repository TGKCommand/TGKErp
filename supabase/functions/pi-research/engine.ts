// The worker loop. One invocation = reap dead leases, then claim and run steps until the time budget is spent.
// Safety properties (all enforced in Postgres, tested in tests/pi):
//  - a step is claimed by exactly one worker (SKIP LOCKED + lease); completed steps are never claimed again
//  - results from a worker that lost its lease are ignored (attempt-number fencing)
//  - handlers are idempotent, so a crash after writing and before reporting only repeats harmless upserts
import type { ClaimedStep, Db, EngineConfig, StepResult } from './types.ts';
import { StepDefer, StepError } from './types.ts';
import { HANDLERS, call } from './steps.ts';

export interface TickSummary { worker: string; claimed: number; completed: number; retried: number; failed: number; deferred: number; stale: number; reaped: unknown; idle: boolean; errors: string[] }

export async function tick(db: Db, cfg: EngineConfig, budgetMs: number): Promise<TickSummary> {
  const t0 = cfg.now();
  const sum: TickSummary = { worker: cfg.worker, claimed: 0, completed: 0, retried: 0, failed: 0, deferred: 0, stale: 0, reaped: null, idle: false, errors: [] };
  sum.reaped = (await db.rpc('pi_reap', {})).data;
  while (cfg.now() - t0 + cfg.stepTimeoutMs < budgetMs || sum.claimed === 0) {
    const claim = await db.rpc('pi_claim_step', { worker: cfg.worker, lease_seconds: cfg.leaseSeconds });
    if (claim.error) { sum.errors.push('claim: ' + claim.error.message); break; }
    if (!claim.data) { sum.idle = true; break; }
    sum.claimed++;
    await runOne(db, cfg, claim.data as ClaimedStep, sum);
    if (cfg.now() - t0 >= budgetMs) break;
  }
  return sum;
}

async function runOne(db: Db, cfg: EngineConfig, c: ClaimedStep, sum: TickSummary) {
  const base = { step_id: c.step.id, attempt: c.step.attempts, worker: cfg.worker };
  const ac = new AbortController(); const timer = setTimeout(() => ac.abort(), cfg.stepTimeoutMs);
  try {
    const h = HANDLERS[c.step.kind];
    if (!h) throw new StepError(`unknown step kind "${c.step.kind}"`, { retryable: false });
    const res: StepResult = await h({ db, cfg, signal: ac.signal, categorySlug: async () => c.project.category_slug }, c);
    const done = await db.rpc('pi_complete_step', { ...base, outcome: res.outcome, output: res.output, enqueue: res.enqueue ?? [] });
    if (done.error) throw new Error('complete: ' + done.error.message);
    if (done.data?.ok) sum.completed++; else sum.stale++;
  } catch (e) {
    if (e instanceof StepDefer) {
      const r = await db.rpc('pi_defer_step', { ...base, delay_seconds: e.delaySeconds, reason: e.reason, state: e.state });
      if (r.error) sum.errors.push('defer: ' + r.error.message); else if (r.data?.ok) sum.deferred++; else sum.stale++;
      return;
    }
    const retryable = e instanceof StepError ? e.retryable : true;
    const msg = scrub(e instanceof Error ? e.message : String(e), cfg);
    const r = await db.rpc('pi_fail_step', { ...base, error: msg, retryable, retry_after_seconds: e instanceof StepError ? e.retryAfterSeconds : 0, outcome: e instanceof StepError ? e.outcome : null });
    if (r.error) sum.errors.push('fail: ' + r.error.message);
    else if (r.data?.gave_up) sum.failed++; else if (r.data?.ok) sum.retried++; else sum.stale++;
  } finally { clearTimeout(timer); }
}

/** Error text goes into the job log that every staff member can read: make sure the key can never be in it. */
function scrub(s: string, cfg: EngineConfig): string { let o = s; if (cfg.apiKey) o = o.split(cfg.apiKey).join('[redacted]'); return o.replace(/sk-ant-[A-Za-z0-9_-]+/g, '[redacted]').slice(0, 1000); }

export { call };
