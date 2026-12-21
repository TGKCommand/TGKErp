// Verifies a (separate, spend-limited) Anthropic key against the real API, using the same request shape as the pi-research function.
// Run on YOUR machine; the key stays in your environment and is never printed or written anywhere.
//   ANTHROPIC_API_KEY=... node --experimental-strip-types verify_anthropic.ts      (or: deno run -A verify_anthropic.ts)
// Optional: PI_MODEL (default claude-sonnet-4-6), PI_ANTHROPIC_URL (default https://api.anthropic.com/v1/messages)
// Spend per run: about 3 small requests, at most 2 web searches. Prints a JSON report you can paste back (it contains no key).
import { runWebSearch } from '../functions/pi-research/anthropic.ts';
import type { EngineConfig } from '../functions/pi-research/types.ts';

const env = (k: string) => (globalThis as any).process?.env?.[k] ?? (globalThis as any).Deno?.env?.get(k) ?? '';
const KEY = env('ANTHROPIC_API_KEY'); const URL = env('PI_ANTHROPIC_URL') || 'https://api.anthropic.com/v1/messages'; const MODEL = env('PI_MODEL') || 'claude-sonnet-4-6';
const report: Record<string, unknown> = { model: MODEL, url: URL, checks: {} };
const checks = report.checks as Record<string, unknown>;
const hdr = (r: Response) => Object.fromEntries([...r.headers.entries()].filter(([k]) => /ratelimit|retry-after|request-id/.test(k)));
const post = (key: string, body: unknown) => fetch(URL, { method: 'POST', headers: { 'content-type': 'application/json', 'x-api-key': key, 'anthropic-version': '2023-06-01' }, body: JSON.stringify(body) });

async function main() {
  if (!KEY) { console.log(JSON.stringify({ error: 'ANTHROPIC_API_KEY is not set in this shell' })); return; }
  // 1. authentication + model availability (tiny request, no tools)
  let r = await post(KEY, { model: MODEL, max_tokens: 16, messages: [{ role: 'user', content: 'Reply with the single word ok.' }] });
  const j1: any = await r.json().catch(() => ({}));
  checks.authentication_and_model = { http: r.status, ok: r.ok, error: j1?.error?.type ?? null, message: r.ok ? null : String(j1?.error?.message ?? '').slice(0, 200), usage: j1?.usage ?? null, rate_limit_headers: hdr(r) };
  if (!r.ok) { console.log(JSON.stringify(report, null, 2)); return; }
  // 2. error handling: a deliberately wrong key must be refused with 401 (and nothing else is learned from it)
  r = await post(['sk-ant', 'invalid-key-for-test'].join('-'), { model: MODEL, max_tokens: 8, messages: [{ role: 'user', content: 'x' }] });
  checks.bad_key_is_refused = { http: r.status, as_expected: r.status === 401 };
  // 3. web search compatibility + pause/resume through the engine's own code path
  const cfg: EngineConfig = { apiKey: KEY, model: MODEL, anthropicUrl: URL, fetchFn: fetch, worker: 'verify', rateLimitPerMinute: 1000, stepTimeoutMs: 90000, leaseSeconds: 150, maxSearchRounds: 1, maxSearchUses: 2, now: Date.now };
  let state: any = null; let rounds = 0; let pauses = 0;
  try {
    while (rounds < 4) {
      rounds++;
      const out = await runWebSearch(cfg, { system: 'You report only what search results say.', prompt: 'Use web search once: what is the official website domain of the Python programming language? Answer in one sentence.', resume: state });
      state = out.state;
      if (out.done) break; pauses++;
    }
    checks.web_search = { works: state.searches > 0 && state.results.length > 0, searches: state.searches, results: state.results.length, sample_urls: state.results.slice(0, 3).map((x: any) => x.url), search_errors: state.errors, citations: state.citations.length,
                          pause_turn_seen: pauses > 0, resumed_rounds: rounds, answer_excerpt: state.text.slice(0, 160) };
  } catch (e: any) { checks.web_search = { works: false, error: String(e?.message ?? e).split(KEY).join('[redacted]').slice(0, 300) }; }
  console.log(JSON.stringify(report, null, 2));
}
main().catch((e) => console.log(JSON.stringify({ error: String(e?.message ?? e).split(KEY || '\u0000').join('[redacted]') })));
