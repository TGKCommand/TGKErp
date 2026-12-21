// Shared types. Only erasable TypeScript syntax is used (no enums, no parameter properties) so the same files run
// unchanged under Deno (the edge function) and under Node's type stripping (the tests).

import type { PageFetch } from './pagefetch.ts';
export type Outcome = 'completed' | 'no_results' | 'source_unavailable' | 'search_failed' | 'conflicting' | 'unverified';

export interface RpcResult { data: any; error: { message: string; code?: string } | null }
/** The only database surface the engine uses: named Postgres functions taking one jsonb argument. */
export interface Db { rpc(name: string, p: unknown): Promise<RpcResult> }

export interface ClaimedStep {
  step: { id: string; job_id: string; seq: number; kind: string; input: Record<string, any>; attempts: number; max_attempts: number };
  job: { id: string; project_id: string; owner_id: string };
  project: { id: string; title: string; research_type: string; category_id: string | null; category_slug: string | null; input: Record<string, any>; depth: string };
}

export interface EngineConfig {
  pageFetch: PageFetch;             // retrieves the real source page (tests pass a stub; production uses makePageFetch)
  apiKey: string | null;            // server-side secret; never logged, never returned
  model: string;
  anthropicUrl: string;
  fetchFn: typeof fetch;
  worker: string;
  rateLimitPerMinute: number;
  stepTimeoutMs: number;            // hard cap for one step (must stay below the lease)
  leaseSeconds: number;
  maxSearchRounds: number;          // pause_turn continuations inside one invocation before the step is deferred
  maxSearchUses: number;
  officialSearch?: boolean;         // run the official-sources-first search (audi.com, audiusa.com, volkswagen.com) before the general one; default on
  now: () => number;
}

export class StepError extends Error {
  retryable: boolean; retryAfterSeconds: number; outcome: Outcome | null;
  constructor(message: string, opts: { retryable?: boolean; retryAfterSeconds?: number; outcome?: Outcome } = {}) {
    super(message);
    this.name = 'StepError';
    this.retryable = opts.retryable ?? true;
    this.retryAfterSeconds = opts.retryAfterSeconds ?? 0;
    this.outcome = opts.outcome ?? null;
  }
}

/** Put the step back WITHOUT using an attempt (rate limit wait, web-search pause_turn resume). */
export class StepDefer extends Error {
  delaySeconds: number; state: unknown; reason: string;
  constructor(reason: string, delaySeconds: number, state?: unknown) {
    super(reason);
    this.name = 'StepDefer';
    this.reason = reason; this.delaySeconds = delaySeconds; this.state = state;
  }
}

export interface StepResult { outcome: Outcome | null; output: Record<string, unknown>; enqueue?: { kind: string; input?: Record<string, unknown>; optional?: boolean; max_attempts?: number }[] }
