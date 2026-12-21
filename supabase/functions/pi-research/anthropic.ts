// Anthropic Messages API with the web_search tool: pause_turn resume, result/error classification and finding validation.
// Nothing here invents data: a finding is accepted only if its URL really appeared in the search results, its quote is
// present, and (for numbers) the number appears in the quote.
import type { EngineConfig, Outcome } from './types.ts';
import { StepError, StepDefer } from './types.ts';

export interface ResultRef { url: string; title: string }
export interface Citation { url: string; cited_text: string }
export interface SearchState {
  messages: any[]; results: ResultRef[]; citations: Citation[]; searches: number; errors: string[]; rounds: number; text: string;
}
export const emptyState = (): SearchState => ({ messages: [], results: [], citations: [], searches: 0, errors: [], rounds: 0, text: '' });

export class AnthropicHttpError extends Error {
  status: number; retryAfterSeconds: number;
  constructor(status: number, message: string, retryAfterSeconds = 0) { super(message); this.name = 'AnthropicHttpError'; this.status = status; this.retryAfterSeconds = retryAfterSeconds; }
}

/** Run one search conversation to the end (or until the round budget is spent, in which case the state is returned for a later resume). */
export async function runWebSearch(cfg: EngineConfig, o: { system: string; prompt: string; resume?: SearchState | null; signal?: AbortSignal;
                                                      beforeRound?: () => Promise<boolean> }): Promise<{ done: boolean; state: SearchState }> {
  if (!cfg.apiKey) throw new StepError('The Anthropic key is not configured on the server (edge function secret). Nothing was searched.', { retryable: false, outcome: 'search_failed' });
  const st: SearchState = o.resume ? structuredClone(o.resume) : emptyState();
  if (!st.messages.length) st.messages = [{ role: 'user', content: o.prompt }];
  let roundsThisRun = 0;
  while (true) {
    if (roundsThisRun >= cfg.maxSearchRounds) return { done: false, state: st };
    if (o.beforeRound && !(await o.beforeRound())) return { done: false, state: st };
    roundsThisRun++; st.rounds++;
    const res = await cfg.fetchFn(cfg.anthropicUrl, {
      method: 'POST', signal: o.signal,
      headers: { 'content-type': 'application/json', 'x-api-key': cfg.apiKey, 'anthropic-version': '2023-06-01' },
      body: JSON.stringify({ model: cfg.model, max_tokens: 4096, system: o.system, messages: st.messages,
                             tools: [{ type: 'web_search_20250305', name: 'web_search', max_uses: cfg.maxSearchUses }] }),
    });
    if (!res.ok) {
      const retryAfter = Number(res.headers.get('retry-after')) || 0;
      const body = (await res.text().catch(() => '')).slice(0, 300);
      throw new AnthropicHttpError(res.status, `Anthropic HTTP ${res.status}: ${body}`, retryAfter);
    }
    const data = await res.json();
    absorb(st, data);
    if (data.stop_reason === 'pause_turn') { st.messages.push({ role: 'assistant', content: data.content }); continue; }
    return { done: true, state: st };
  }
}

function absorb(st: SearchState, data: any) {
  for (const b of data.content ?? []) {
    if (b.type === 'server_tool_use' && b.name === 'web_search') st.searches++;
    else if (b.type === 'web_search_tool_result') {
      if (Array.isArray(b.content)) for (const r of b.content) { if (r.url) st.results.push({ url: r.url, title: r.title ?? '' }); }
      else if (b.content?.type === 'web_search_tool_result_error') st.errors.push(String(b.content.error_code ?? 'unknown'));
    } else if (b.type === 'text') {
      st.text += (st.text ? '\n' : '') + (b.text ?? '');
      for (const c of b.citations ?? []) if (c.url && c.cited_text) st.citations.push({ url: c.url, cited_text: c.cited_text });
    }
  }
}

/** Map an HTTP failure to a step error/defer. 429 and 529 are retryable; 400/401/403 are not (retrying cannot help). */
export function httpToStepError(e: unknown): Error {
  if (e instanceof AnthropicHttpError) {
    if (e.status === 429) return new StepDefer('Anthropic rate limit (429)', Math.max(30, e.retryAfterSeconds));
    if (e.status === 529 || e.status >= 500) return new StepError(e.message, { retryable: true, retryAfterSeconds: e.retryAfterSeconds, outcome: 'source_unavailable' });
    return new StepError(e.message, { retryable: false, outcome: 'search_failed' });
  }
  if (e instanceof Error && (e.name === 'AbortError' || e.name === 'TimeoutError')) return new StepError('request timed out', { retryable: true, outcome: 'source_unavailable' });
  return e instanceof Error ? e : new Error(String(e));
}

// ------------------------------------------------------------------------------------------- findings
export const norm = (s: string) => s.toLowerCase().replace(/[\s\u00a0]+/g, ' ').replace(/[^\p{L}\p{N} .,%/-]/gu, '').trim();
export const alnum = (s: string) => s.toLowerCase().replace(/[^a-z0-9]/g, '');
export const urlKey = (u: string) => u.toLowerCase().replace(/^https?:\/\/(www\.)?/, '').replace(/[?#].*$/, '').replace(/\/+$/, '');
export const domainOf = (u: string) => (u.toLowerCase().match(/^(?:https?:\/\/)?(?:www\.)?([^/?#]+)/)?.[1]) ?? '';

export function parseFindings(text: string): any[] | null {
  const fenced = [...text.matchAll(/```(?:json)?\s*([\s\S]*?)```/g)].map((m) => m[1]);
  const candidates = fenced.length ? fenced.reverse() : [text.slice(text.indexOf('{'), text.lastIndexOf('}') + 1)];
  for (const c of candidates) {
    try { const j = JSON.parse(c); const f = Array.isArray(j) ? j : j?.findings; if (Array.isArray(f)) return f; } catch { /* try next */ }
  }
  return null;
}

export type Mode = 'quote_verified' | 'url_only';
export interface Checked { finding: any; mode: Mode; sourceUrl: string; domain: string; quote: string }
export interface Rejected { finding: any; reason: string }

/** Source-grounding checks shared by every research step. Type-specific rules (numbers, prices) are applied by the callers using `mode`. */
export function checkFindings(findings: any[], st: SearchState): { accepted: Checked[]; rejected: Rejected[] } {
  const known = new Map(st.results.map((r) => [urlKey(r.url), r.url]));
  for (const c of st.citations) known.set(urlKey(c.url), c.url);
  const accepted: Checked[] = []; const rejected: Rejected[] = [];
  for (const f of findings) {
    const url = typeof f?.source_url === 'string' ? f.source_url : '';
    const quote = typeof f?.quote === 'string' ? f.quote.trim() : '';
    if (!url) { rejected.push({ finding: f, reason: 'no source_url' }); continue; }
    const real = known.get(urlKey(url));
    if (!real) { rejected.push({ finding: f, reason: 'source_url did not appear in the search results' }); continue; }
    if (quote.length < 12) { rejected.push({ finding: f, reason: 'no usable quote' }); continue; }
    const q = norm(quote);
    const verified = quoteIsCited(quote, url, st.citations);
    accepted.push({ finding: f, mode: verified ? 'quote_verified' : 'url_only', sourceUrl: real, domain: domainOf(real), quote });
  }
  return { accepted, rejected };
}

/** A number is accepted only if its digits really occur in the quote. */
export function numberInQuote(value: number, quote: string): boolean {
  const q = quote.replace(/,/g, '');
  const forms = new Set([String(value), value.toFixed(1), value.toFixed(2), String(Math.round(value))].filter((x) => Number(x) === value));
  return [...forms].some((f) => new RegExp(`(^|[^0-9.])${f.replace('.', '\\.')}(?![0-9]|\\.[0-9])`).test(q));
}

const CAPS: Record<string, number> = { manufacturer: 85, oem_doc: 85, retailer: 70, spec_database: 65, forum: 50, ai_summary: 55 };
export const URL_ONLY_CAP = 40;
export function evidenceTypeFor(mode: Mode, trusted: string | null, claimedKind: unknown): string {
  if (mode === 'url_only') return 'ai_summary';
  if (trusted === 'manufacturer' || trusted === 'oem_doc') return trusted;
  return ['retailer', 'forum', 'spec_database'].includes(String(claimedKind)) ? String(claimedKind) : 'ai_summary';
}
export function confidenceFor(mode: Mode, evidenceType: string, claimed: unknown): number {
  const cap = mode === 'url_only' ? URL_ONLY_CAP : (CAPS[evidenceType] ?? 55);
  const c = Number(claimed); return Math.max(5, Math.min(cap, Number.isFinite(c) ? c : cap));
}

/** Overall outcome of a search step. Precedence: search_failed > source_unavailable > no_results > conflicting > unverified > completed. */
export function classify(i: { searches: number; resultCount: number; errors: string[]; accepted: number; rejected: number; conflicts: number; unverified: number }): Outcome {
  const unavailable = i.errors.filter((e) => e === 'unavailable' || e === 'too_many_requests');
  const hard = i.errors.filter((e) => e !== 'unavailable' && e !== 'too_many_requests' && e !== 'max_uses_exceeded');
  if (i.searches === 0 && i.errors.length === 0) return 'search_failed';             // the model never searched: that is not "no results"
  if (i.resultCount === 0 && hard.length > 0) return 'search_failed';
  if (i.resultCount === 0 && unavailable.length > 0) return 'source_unavailable';
  if (i.resultCount === 0) return 'no_results';
  if (i.accepted + i.rejected === 0) return 'no_results';
  if (i.conflicts > 0) return 'conflicting';
  if (i.accepted === 0 || i.unverified > 0) return 'unverified';
  return 'completed';
}

/** A quote counts as verified when its text really appears in what the search tool cited for that same page. Quotes the model joins with "..." are checked piece by piece (each piece >= 12 characters). */
export function quoteIsCited(quote: string, url: string, citations: { url: string; cited_text: string }[]): boolean {
  const cited = norm(citations.filter((c) => urlKey(c.url) === urlKey(url)).map((c) => c.cited_text).join(' '));
  if (!cited) return false;
  const pieces = quote.split(/\.{3}|\u2026/).map(norm).filter((x) => x.length >= 12);
  if (pieces.length === 0) return false;
  return pieces.every((p) => cited.includes(p));
}

/** Headlight-leveling pages are never ride-height links, whatever the model labelled them. Checked on the quote, the URL and the page title. */
export function isHeadlightText(...texts: (string | undefined | null)[]): boolean {
  return /head\s?(light|lamp)|leuchtweite|scheinwerfer|light[\s-]*level|lwr\b|headlamp/i.test(texts.filter(Boolean).join(' '));
}
