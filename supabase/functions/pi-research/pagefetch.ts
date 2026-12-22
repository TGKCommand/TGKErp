// Source-page retrieval. The model's search tool only returns short snippets; a claim counts as verified only when its quote is found in the page text fetched here.
// Rules: https only, public hostnames only (every redirect hop is re-validated), small size and time limits, honest User-Agent, robots.txt respected.
// A page that answers 401/403/429, is blocked by robots.txt, is not text, or cannot be reached is reported as "inaccessible" and is NEVER worked around.
export interface PageResult {
  status: 'full_page' | 'inaccessible';
  reason: string | null;            // why the page was not retrieved
  http_status: number | null;
  final_url: string;
  title: string | null;
  text: string;                     // visible text, whitespace-collapsed ('' when inaccessible)
  retrieved_at: string;             // ISO time of the attempt
}
export type PageFetch = (url: string, signal?: AbortSignal) => Promise<PageResult>;

export const USER_AGENT = 'TGK-PartsIntel/1.0 (+https://tgkmotorsport.com; parts research; contact support@tgkmotorsport.com)';
const MAX_BYTES = 1_500_000, MAX_REDIRECTS = 3, TIMEOUT_MS = 8000, MAX_TEXT = 400_000;

/** null when the URL may be fetched, otherwise the reason it may not. Hostname rules only (no DNS lookup is available in the edge runtime), so private IP literals and internal names are refused. */
export function urlProblem(raw: string): string | null {
  let u: URL; try { u = new URL(raw); } catch { return 'not a valid URL'; }
  if (u.protocol !== 'https:') return 'only https pages are fetched';
  if (u.username || u.password) return 'URLs with credentials are refused';
  if (u.port && u.port !== '443') return 'non-standard port refused';
  const h = u.hostname.toLowerCase().replace(/\.$/, '');
  if (!h.includes('.') || h === 'localhost' || /\.(local|localhost|internal|lan|home|corp|intranet)$/.test(h)) return 'internal hostname refused';
  if (/^\[/.test(u.hostname) || h.includes(':')) return 'IPv6 literals refused';
  const m = h.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
  if (m) {
    const [a, b] = [Number(m[1]), Number(m[2])];
    if (a === 10 || a === 127 || a === 0 || a >= 224 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127)) return 'private or reserved IP refused';
    return 'IP literals refused';
  }
  if (/^\d+$/.test(h.replace(/\./g, '')) || /^0x/i.test(h)) return 'numeric host refused';
  return null;
}

const ENT: Record<string, string> = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', ndash: '-', mdash: '-', deg: '°', reg: '®', trade: '™' };
export function htmlToText(html: string): { title: string | null; text: string } {
  const t = html.match(/<title[^>]*>([\s\S]*?)<\/title>/i)?.[1];
  const dec = (s: string) => s.replace(/&(#x?[0-9a-f]+|[a-z]+);/gi, (_m, e: string) => e[0] === '#' ? String.fromCodePoint(Number(e[1].toLowerCase() === 'x' ? '0' + e.slice(1) : e.slice(1)) || 32) : (ENT[e.toLowerCase()] ?? ' '));
  const body = html.replace(/<!--[\s\S]*?-->/g, ' ').replace(/<(script|style|noscript|svg|template)[\s\S]*?<\/\1>/gi, ' ').replace(/<\/?(p|div|br|li|tr|td|th|h[1-6]|section|article|table|ul|ol|header|footer)[^>]*>/gi, ' | ').replace(/<[^>]+>/g, ' ');
  return { title: t ? dec(t).replace(/\s+/g, ' ').trim().slice(0, 300) || null : null, text: dec(body).replace(/\s+/g, ' ').replace(/(\|\s*)+/g, '| ').trim().slice(0, MAX_TEXT) };
}

/** robots.txt as RFC 9309 defines it: consecutive user-agent lines share one group; a group naming this crawler replaces the "*" group;
 *  "*" matches any run of characters and a trailing "$" anchors the end; the longest matching rule wins and Allow wins a tie. Nothing published = allowed. */
export function robotsAllows(robots: string, path: string): boolean {
  type Rule = { allow: boolean; pattern: string };
  const own: Rule[] = [], any: Rule[] = []; let named = false;
  let agents: string[] = [], inRules = false;
  for (const raw of robots.replace(/^\uFEFF/, '').split(/\r?\n|\r/)) {
    const line = raw.replace(/#.*/, '').trim(); const i = line.indexOf(':'); if (i < 0) continue;
    const k = line.slice(0, i).trim().toLowerCase(), v = line.slice(i + 1).trim();
    if (k === 'user-agent') { if (inRules) { agents = []; inRules = false; } agents.push(v.toLowerCase()); if (v.toLowerCase().startsWith('tgk-partsintel')) named = true; continue; }
    if (k !== 'allow' && k !== 'disallow') continue;
    inRules = true; if (!v) continue;
    const rule = { allow: k === 'allow', pattern: v };
    if (agents.some((a) => a.startsWith('tgk-partsintel'))) own.push(rule);
    if (agents.includes('*')) any.push(rule);
  }
  let best: Rule | null = null;
  for (const r of named ? own : any) {
    if (!robotsMatch(r.pattern, path)) continue;
    if (!best || r.pattern.length > best.pattern.length || (r.pattern.length === best.pattern.length && r.allow)) best = r;
  }
  return !best || best.allow;
}
/** Linear wildcard match (no regular expression built from site-supplied text, so a hostile file cannot stall the worker). */
export function robotsMatch(pattern: string, path: string): boolean {
  const anchored = pattern.endsWith('$'); const parts = (anchored ? pattern.slice(0, -1) : pattern).split('*');
  if (!path.startsWith(parts[0])) return false;
  let at = parts[0].length;
  for (let i = 1; i < parts.length; i++) {
    const seg = parts[i];
    if (anchored && i === parts.length - 1) return path.length - seg.length >= at && path.endsWith(seg);
    const j = path.indexOf(seg, at); if (j < 0) return false; at = j + seg.length;
  }
  return !anchored || at === path.length;
}

const bad = (url: string, reason: string, http: number | null = null): PageResult => ({ status: 'inaccessible', reason, http_status: http, final_url: url, title: null, text: '', retrieved_at: new Date().toISOString() });

export function makePageFetch(fetchFn: typeof fetch = fetch): PageFetch {
  const robotsCache = new Map<string, string | null>();
  const get = async (url: string, signal: AbortSignal | undefined, accept: string) => {
    const ac = new AbortController(); const timer = setTimeout(() => ac.abort(), TIMEOUT_MS);
    const onAbort = () => ac.abort(); signal?.addEventListener('abort', onAbort);
    try { return await fetchFn(url, { redirect: 'manual', signal: ac.signal, headers: { 'user-agent': USER_AGENT, accept } }); }
    finally { clearTimeout(timer); signal?.removeEventListener('abort', onAbort); }
  };
  return async (start, signal) => {
    let url = start;
    try {
      for (let hop = 0; hop <= MAX_REDIRECTS; hop++) {
        const p = urlProblem(url); if (p) return bad(url, p);
        const u = new URL(url);
        if (!robotsCache.has(u.origin)) {
          let txt: string | null = null;
          try { const r = await get(u.origin + '/robots.txt', signal, 'text/plain'); if (r.status === 200) txt = (await r.text()).slice(0, 500_000); else if (r.status >= 500) txt = 'User-agent: *\nDisallow: /'; } catch { /* unreachable robots.txt: the page request that follows fails the same way */ }
          robotsCache.set(u.origin, txt);
        }
        const robots = robotsCache.get(u.origin);
        if (robots && !robotsAllows(robots, u.pathname + u.search)) return bad(url, 'blocked by robots.txt');
        const r = await get(url, signal, 'text/html,text/plain;q=0.9');
        if ([301, 302, 303, 307, 308].includes(r.status)) {
          const loc = r.headers.get('location'); if (!loc) return bad(url, 'redirect without a location', r.status);
          if (hop === MAX_REDIRECTS) return bad(url, 'too many redirects', r.status);
          url = new URL(loc, url).toString(); continue;
        }
        if ([401, 403, 429].includes(r.status)) return bad(url, r.status === 429 ? 'rate limited by the site (not retried)' : 'the site refused automated access (not bypassed)', r.status);
        if (r.status !== 200) return bad(url, `HTTP ${r.status}`, r.status);
        const ct = (r.headers.get('content-type') ?? '').toLowerCase();
        if (!/^(text\/html|text\/plain|application\/xhtml)/.test(ct)) return bad(url, `not a text page (${ct || 'no content type'})`, 200);
        const len = Number(r.headers.get('content-length') ?? 0); if (len > MAX_BYTES) return bad(url, 'page too large', 200);
        const buf = new Uint8Array(await r.arrayBuffer()); if (buf.length > MAX_BYTES) return bad(url, 'page too large', 200);
        const html = new TextDecoder('utf-8', { fatal: false }).decode(buf);
        const { title, text } = /html/.test(ct) ? htmlToText(html) : { title: null, text: html.replace(/\s+/g, ' ').trim().slice(0, MAX_TEXT) };
        if (text.length < 40) return bad(url, 'page has no readable text (it may need JavaScript)', 200);
        return { status: 'full_page', reason: null, http_status: 200, final_url: url, title, text, retrieved_at: new Date().toISOString() };
      }
      return bad(url, 'too many redirects');
    } catch (e) { return bad(url, signal?.aborted ? 'fetch aborted' : 'fetch failed: ' + (e instanceof Error ? e.name : 'error')); }
  };
}
