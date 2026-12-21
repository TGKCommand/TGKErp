// Anthropic Messages API with the web_search tool: pause_turn resume, result/error classification and finding validation.
// Nothing here invents data: a finding is accepted only if its URL really appeared in the search results, its quote is
// present, and (for numbers) the number appears in the quote.
import type { EngineConfig, Outcome } from './types.ts';
import { StepError, StepDefer } from './types.ts';
import type { PageResult } from './pagefetch.ts';

export interface ResultRef { url: string; title: string }
export interface Citation { url: string; cited_text: string; title?: string }
export interface SearchState {
  messages: any[]; results: ResultRef[]; citations: Citation[]; searches: number; errors: string[]; rounds: number; text: string;
}
export const emptyState = (): SearchState => ({ messages: [], results: [], citations: [], searches: 0, errors: [], rounds: 0, text: '' });

export class AnthropicHttpError extends Error {
  status: number; retryAfterSeconds: number;
  constructor(status: number, message: string, retryAfterSeconds = 0) { super(message); this.name = 'AnthropicHttpError'; this.status = status; this.retryAfterSeconds = retryAfterSeconds; }
}

/** Run one search conversation to the end (or until the round budget is spent, in which case the state is returned for a later resume). */
export async function runWebSearch(cfg: EngineConfig, o: { system: string; prompt: string; resume?: SearchState | null; signal?: AbortSignal; allowedDomains?: string[];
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
                             tools: [{ type: 'web_search_20250305', name: 'web_search', max_uses: cfg.maxSearchUses, ...(o.allowedDomains?.length ? { allowed_domains: o.allowedDomains } : {}) }] }),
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
      for (const c of b.citations ?? []) if (c.url && c.cited_text) st.citations.push({ url: c.url, cited_text: c.cited_text, title: c.title ?? '' });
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
/** How far a quote was checked. Only `full_page` (the quote was found in the retrieved page text) counts as verified.
 *  full_page: found on the fetched page | page_mismatch: page fetched but the quote is not on it | search_snippet: only the search tool's snippet contains it
 *  url_only: nothing but a URL | inaccessible: the page could not be fetched (and no snippet backs the quote) */
export type Basis = 'full_page' | 'page_mismatch' | 'search_snippet' | 'url_only' | 'inaccessible';
export interface Checked { finding: any; mode: Mode; sourceUrl: string; domain: string; quote: string; basis?: Basis; page?: PageResult | null; snippetCited?: boolean }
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
    accepted.push({ finding: f, mode: verified ? 'quote_verified' : 'url_only', sourceUrl: real, domain: domainOf(real), quote, snippetCited: verified, basis: verified ? 'search_snippet' : 'url_only' });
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
  // The domain decides what kind of source it is, never the model's claim. A retailer domain is always "retailer" evidence, whatever the page or the model says.
  if (trusted === 'manufacturer' || trusted === 'oem_doc') return trusted;
  if (trusted === 'oem_catalog') return 'oem_doc';
  if (trusted === 'retailer') return 'retailer';
  if (trusted === 'spec_database') return 'spec_database';
  return ['retailer', 'forum', 'spec_database'].includes(String(claimedKind)) ? String(claimedKind) : 'ai_summary';   // an untrusted domain can never be manufacturer / OEM documentation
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

/** Headlight / lighting pages are never ride-height links, whatever the model labelled them. */
export const HEADLIGHT_RE = /head\s?(light|lamp)|leuchtweite|scheinwerfer|light[\s-]*level|\blwr\b|xenon|auto[\s-]?level(l)?ing[\s-]+(kit|sensor)|adaptive[\s-]+(front|light)|\bafs\b|lighting|lichtsensor|beam[\s-]*(level|aim|height)/i;
export function isHeadlightText(...texts: (string | undefined | null)[]): boolean { return HEADLIGHT_RE.test(texts.filter(Boolean).join(' ')); }

/** Checks the search-result title, the source page's own title (from the citations), the URL and the quote. Returns which of them is lighting-related, or [] when none is.
 *  A quote that says "suspension height sensor" does not rescue a page whose URL or title is about headlight / xenon leveling. */
export function headlightFields(st: { results: ResultRef[]; citations: Citation[] }, url: string, quote: string): string[] {
  const k = urlKey(url); const hit: string[] = [];
  const resultTitles = st.results.filter((r) => urlKey(r.url) === k).map((r) => r.title);
  const pageTitles = st.citations.filter((c) => urlKey(c.url) === k).map((c) => c.title ?? '');
  if (resultTitles.some((t) => HEADLIGHT_RE.test(t))) hit.push('search result title');
  if (pageTitles.some((t) => HEADLIGHT_RE.test(t))) hit.push('page title');
  let decoded = url; try { decoded = decodeURIComponent(url); } catch { /* keep the raw URL */ }
  if (HEADLIGHT_RE.test(decoded) || HEADLIGHT_RE.test(url)) hit.push('URL');
  if (HEADLIGHT_RE.test(quote)) hit.push('quote');
  return hit;
}

// ------------------------------------------------------------------------------------------- component classification
export const COMPONENTS = ['link_rod', 'sensor_with_link', 'sensor_only', 'unknown'] as const;
export type Component = typeof COMPONENTS[number];
export const UNKNOWN_COMPONENT_CAP = 30;       // a part whose component class is unknown stays unverified: low confidence, no dimensions, never used for scoring or cross-reference
const SENSOR_RE = /sensor|geber|niveau|level\s+sensor|height\s+sensor/i;
const LINK_WORD_RE = /\blinks?\b|\blinkages?\b|\brods?\b|coupling|gest[aä]nge|koppelstange|verbindungsstange|\blever\b|\bstay\b/i;
const SENSOR_ASSEMBLY_RE = /sensor[^.;|]{0,50}(?:\b(?:with|incl\w*|and|mit)\b\.?|[&+])[^.;|]{0,40}(link|rod|coupling|gest[aä]nge|stange)|(niveau|level|height)[\s-]*sensor\s+(assembly|kit)|sensor\s*(assembly|\/\s*link)|geber\s+mit\s+(gest[aä]nge|stange)/i;

/** Decide the component class. The model's label is only a claim: it is checked against the words of the quote, titles and URL, and can only be downgraded, never upgraded.
 *  - a coupling rod on a sensor assembly does not make it a lowering link (that is sensor_with_link)
 *  - a "link" label needs link / rod words in the text and no sensor-assembly wording
 *  - a "sensor with link" label needs link / rod words in the text, otherwise the class is unknown
 *  - anything missing, invalid or unprovable is "unknown" and stays unverified */
export function classifyComponent(modelValue: unknown, ...texts: (string | undefined | null)[]): { component: Component; note: string } {
  const claimed = COMPONENTS.includes(modelValue as Component) ? (modelValue as Component) : 'unknown';
  const t = texts.filter(Boolean).join(' ');
  const hasSensor = SENSOR_RE.test(t), hasLink = LINK_WORD_RE.test(t), assembly = SENSOR_ASSEMBLY_RE.test(t);
  if (claimed === 'unknown') return { component: 'unknown', note: modelValue == null || modelValue === '' ? 'no component classification given' : 'component classification not recognised' };
  if (claimed === 'sensor_only') return { component: 'sensor_only', note: 'classified as a sensor without a link' };
  if (claimed === 'link_rod') {
    if (assembly) return { component: 'sensor_with_link', note: 'labelled a link, but the text describes a sensor assembly that includes a link; a coupling rod does not make it a lowering link' };
    if (!hasLink) return { component: hasSensor ? 'sensor_only' : 'unknown', note: hasSensor ? 'labelled a link, but the text describes a sensor and mentions no link or rod' : 'labelled a link, but the text never mentions a link or rod' };
    return { component: 'link_rod', note: 'link or rod named in the text' };
  }
  // sensor_with_link
  if (!hasLink && !assembly) return { component: 'unknown', note: 'labelled sensor-with-link, but the text mentions no link or rod, so this cannot be confirmed' };
  return { component: 'sensor_with_link', note: 'sensor assembly with a link or rod named in the text' };
}


// ------------------------------------------------------------------------------------------------ page-based verification
/** Every piece of the quote (pieces are split at "...", each >= 12 characters) occurs in the page text. */
export function passageOnPage(quote: string, pageText: string): boolean {
  const page = norm(pageText);
  const pieces = quote.split(/\.{3}|\u2026/).map(norm).filter((x) => x.length >= 4);   // short pieces (a price, a number) must be on the page too
  return pieces.some((p) => p.length >= 12) && pieces.every((p) => page.includes(p));
}
/** A short stretch of the page text around the quote, stored with the evidence so the exact supporting passage can be inspected later. */
export function passageAround(quote: string, pageText: string, max = 400): string | null {
  const first = quote.split(/\.{3}|\u2026/).map((x) => x.trim()).filter((x) => x.length >= 12)[0]; if (!first) return null;
  const i = pageText.toLowerCase().indexOf(first.replace(/\s+/g, ' ').slice(0, 60).toLowerCase()); if (i < 0) return null;
  return pageText.slice(Math.max(0, i - 60), Math.min(pageText.length, i + max - 60)).trim();
}
export function basisFor(c: { quote: string; snippetCited?: boolean }, page: PageResult | null | undefined): Basis {
  if (page?.status === 'full_page') return passageOnPage(c.quote, page.text) ? 'full_page' : 'page_mismatch';
  if (c.snippetCited) return 'search_snippet';
  return page ? 'inaccessible' : 'url_only';
}
/** Component class decided by the quoted passage ONLY. A positive class (link_rod / sensor_with_link) additionally needs a passage that was verified on the real page. */
export function classifyFromPassage(modelValue: unknown, quote: string, basis: Basis): { component: Component; note: string } {
  const r = classifyComponent(modelValue, quote);
  if ((r.component === 'link_rod' || r.component === 'sensor_with_link') && basis !== 'full_page') return { component: 'unknown', note: `passage not verified on the source page (${basis}); the class stays unknown` };
  return r;
}

/** The four evidence tiers, kept apart everywhere: a search hit is only DISCOVERY; a URL with a quote the search returned is URL-ONLY; a page we actually read is PAGE-FETCHED;
 *  only a quote found in that page's text is QUOTE-VERIFIED. Prices and fitment can only ever come from the last tier. */
export type Tier = 'url_only' | 'page_fetched' | 'quote_verified';
export const tierOf = (basis: string | null | undefined): Tier => basis === 'full_page' ? 'quote_verified' : basis === 'page_mismatch' ? 'page_fetched' : 'url_only';
export function tierCounts(rows: { basis?: string | null }[], discovered: number) {
  const out = { discovered, url_only: 0, page_fetched: 0, quote_verified: 0 }; for (const r of rows) out[tierOf(r.basis)]++; return out;
}
