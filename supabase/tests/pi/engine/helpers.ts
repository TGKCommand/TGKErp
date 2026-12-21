// Test support: a Db backed by a real throwaway Postgres (through psql, running as service_role exactly like the edge function),
// and a scripted stand-in for the Anthropic API. Nothing here talks to the internet.
import { spawn } from 'node:child_process';
import type { Db, EngineConfig, RpcResult } from '../../../functions/pi-research/types.ts';
import type { PageFetch, PageResult } from '../../../functions/pi-research/pagefetch.ts';

const DB = process.env.PI_TEST_DB ?? 'pi_test_engine';
export const KEY = 'sk-ant-TESTKEY-0123456789';

export function psql(sql: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const p = spawn('psql', ['-qAtX', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=verbose', '-d', DB]);
    let out = '', err = '';
    p.stdout.on('data', (d) => (out += d)); p.stderr.on('data', (d) => (err += d));
    p.on('close', (code) => (code === 0 ? resolve(out.trim()) : reject(Object.assign(new Error(err.trim()), { code: err.match(/ERROR:\s+(\w{5}):/)?.[1] }))));
    p.stdin.end(sql);
  });
}
export const sql = (s: string) => psql(s);                                    // superuser: fixtures and "time travel" only
export async function asUser(sub: string, s: string) { return psql(`set role authenticated; set request.jwt.claim.sub = '${sub}'; ${s}`); }

function parse(out: string): any {
  if (out === '') return null; if (out === 't') return true; if (out === 'f') return false;
  try { return JSON.parse(out); } catch { return out; }
}
export const db: Db = {
  async rpc(name: string, p: unknown): Promise<RpcResult> {
    try { return { data: parse(await psql(`set role service_role; select ${name}($pi$${JSON.stringify(p ?? {})}$pi$::jsonb);`)), error: null }; }
    catch (e: any) { return { data: null, error: { message: String(e.message).split('\n')[0], code: e.code } }; }
  },
};

// ---- Anthropic stand-in
export interface Req { body: any }
const CITED = new Map<string, string>();   // url -> text the scripted search tool cited for it; the default page stand-in serves exactly that text
export function ok(o: { results?: { url: string; title: string }[]; text?: string; citations?: { url: string; cited_text: string; title?: string }[]; searches?: number; stop?: string; error?: string } = {}): Response {
  for (const c of o.citations ?? []) { const k = keyOf(c.url); CITED.set(k, ((CITED.get(k) ?? '') + ' ' + c.cited_text).trim()); }
  const content: any[] = [];
  for (let i = 0; i < (o.searches ?? 1); i++) content.push({ type: 'server_tool_use', id: 'srv' + i, name: 'web_search', input: { query: 'q' } });
  if (o.error) content.push({ type: 'web_search_tool_result', tool_use_id: 'srv0', content: { type: 'web_search_tool_result_error', error_code: o.error } });
  else content.push({ type: 'web_search_tool_result', tool_use_id: 'srv0', content: (o.results ?? []).map((r) => ({ type: 'web_search_result', url: r.url, title: r.title, page_age: null, encrypted_content: 'x' })) });
  content.push({ type: 'text', text: o.text ?? '', citations: (o.citations ?? []).map((c) => ({ type: 'web_search_result_location', url: c.url, title: c.title ?? '', cited_text: c.cited_text, encrypted_index: 'x' })) });
  return new Response(JSON.stringify({ id: 'msg', type: 'message', role: 'assistant', content, stop_reason: o.stop ?? 'end_turn', usage: {} }), { status: 200, headers: { 'content-type': 'application/json' } });
}
export const httpErr = (status: number, body = '{"error":"x"}', headers: Record<string, string> = {}) => new Response(body, { status, headers });
export const isCompetitor = (r: Req) => String(r.body.messages[0].content).includes('aftermarket adjustable');
export function scripted(route: (r: Req, n: number) => Response | Promise<Response>) {
  const calls: Req[] = [];
  const fetchFn = (async (_u: any, init: any) => { const r = { body: JSON.parse(init.body) }; calls.push(r); return await route(r, calls.length); }) as unknown as typeof fetch;
  return { fetchFn, calls };
}
export const findingsText = (findings: unknown[]) => 'Here is what I found.\n```json\n' + JSON.stringify({ findings }) + '\n```';
/** Page-fetch stand-ins. `pages` maps a URL (without scheme/www) to the page text; unknown URLs are inaccessible, exactly like a site that refuses a bot. */
export const keyOf = (u: string) => u.toLowerCase().replace(/^https?:\/\/(www\.)?/, '').replace(/[?#].*$/, '').replace(/\/+$/, '');
export const page = (text: string, title: string | null = 'Test page', url = 'https://example.test/'): PageResult => ({ status: 'full_page', reason: null, http_status: 200, final_url: url, title, text, retrieved_at: new Date().toISOString() });
export const refused = (url: string, reason = 'the site refused automated access (not bypassed)', http = 403): PageResult => ({ status: 'inaccessible', reason, http_status: http, final_url: url, title: null, text: '', retrieved_at: new Date().toISOString() });
export function pages(map: Record<string, string | PageResult>): PageFetch & { calls: string[] } {
  const calls: string[] = [];
  const f = (async (url: string) => { calls.push(url); const v = map[keyOf(url)]; return v == null ? refused(url) : typeof v === 'string' ? page(v, 'Test page', url) : v; }) as PageFetch & { calls: string[] };
  f.calls = calls; return f;
}
export function cfg(fetchFn: typeof fetch, o: Partial<EngineConfig> = {}): EngineConfig {
  return { apiKey: KEY, pageFetch: (async (url: string) => { const t = CITED.get(keyOf(url)); return t ? page(t, 'Test page', url) : refused(url); }) as PageFetch, model: 'test-model', anthropicUrl: 'http://fake.invalid/v1/messages', fetchFn, worker: 'w-' + Math.random().toString(36).slice(2, 7), rateLimitPerMinute: 1000,
           stepTimeoutMs: 5000, leaseSeconds: 60, maxSearchRounds: 4, maxSearchUses: 5, officialSearch: false, now: () => Date.now(), ...o };
}

export const STAFF = 'e1000000-0000-0000-0000-000000000001';
export const STAFF2 = 'e1000000-0000-0000-0000-000000000002';
export async function seed() {
  await sql(`insert into auth.users values ('${STAFF}','s1@t'),('${STAFF2}','s2@t') on conflict do nothing;
             insert into profiles (id,email,role) values ('${STAFF}','s1@t','warehouse'),('${STAFF2}','s2@t','warehouse') on conflict do nothing;`);
}
export async function start(input: Record<string, unknown>, type = 'vehicle', depth = 'full') {
  const out = await asUser(STAFF, `select pi_start_research(${`$pi$${JSON.stringify({ title: 'engine test', research_type: type, category_slug: 'air-suspension-lowering-links', depth, input })}$pi$`}::jsonb);`);
  return JSON.parse(out) as { project_id: string; job_id: string };
}
export const ageAll = () => sql(`update pi_job_steps set run_after = now() - interval '1 second' where status = 'queued'`);
export const one = async (q: string) => (await sql(q));
