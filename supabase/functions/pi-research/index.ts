// Supabase Edge Function: pi-research
// Called by (a) the scheduler (pg_cron/pg_net or the GitHub Actions fallback) with header x-pi-tick-secret, or
// (b) a signed-in staff browser with its normal session token, as a "kick" right after a project is started.
// Either way it only drains the queue; all authority over what may be written lives in Postgres.
// Scheduler secret: either the function secret PI_TICK_SECRET, or the Vault secret 'pi_tick_secret' (checked by pi_tick_valid; nothing to type anywhere). Anthropic key: ANTHROPIC_API_KEY (or the name given in PI_ANTHROPIC_SECRET_NAME).
import { createClient } from 'npm:@supabase/supabase-js@2';
import { tick as runTick } from './engine.ts';
import type { Db, EngineConfig } from './types.ts';
import { makePageFetch } from './pagefetch.ts';

const env = (k: string) => Deno.env.get(k) ?? '';
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { 'content-type': 'application/json' } });
function safeEqual(a: string, b: string) { if (a.length !== b.length || !a) return false; let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i); return d === 0; }

Deno.serve(async (req) => {
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);
  const url = env('SUPABASE_URL'); const serviceKey = env('SUPABASE_SERVICE_ROLE_KEY');
  let who = '';
  const tick = req.headers.get('x-pi-tick-secret') ?? '';
  const tickOk = async () => {
    if (!tick) return false;
    if (safeEqual(tick, env('PI_TICK_SECRET'))) return true;                    // option 1: a function secret
    const r = await createClient(url, serviceKey, { auth: { persistSession: false } }).rpc('pi_tick_valid', { p: { secret: tick } });   // option 2: the Vault value, checked inside Postgres
    return r.data === true;
  };
  if (await tickOk()) who = 'scheduler';
  else {
    const token = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
    if (!token) return json({ error: 'unauthorised' }, 401);
    const { data, error } = await createClient(url, serviceKey).auth.getUser(token);
    if (error || !data?.user) return json({ error: 'unauthorised' }, 401);
    const { data: prof } = await createClient(url, serviceKey).from('profiles').select('role').eq('id', data.user.id).maybeSingle();
    if (!prof) return json({ error: 'forbidden' }, 403);              // staff only
    who = 'staff';
  }
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
  const db: Db = { rpc: async (name, p) => { const r = await admin.rpc(name, { p }); return { data: r.data, error: r.error ? { message: r.error.message, code: r.error.code } : null }; } };
  const keyName = env('PI_ANTHROPIC_SECRET_NAME') || 'ANTHROPIC_API_KEY';
  const cfg: EngineConfig = {
    apiKey: env(keyName) || null, model: env('PI_MODEL') || 'claude-sonnet-4-6', anthropicUrl: env('PI_ANTHROPIC_URL') || 'https://api.anthropic.com/v1/messages',
    fetchFn: fetch, pageFetch: makePageFetch(fetch), worker: `${who}-${crypto.randomUUID().slice(0, 8)}`, rateLimitPerMinute: Number(env('PI_RATE_PER_MIN')) || 20,
    stepTimeoutMs: 100_000, leaseSeconds: 150, maxSearchRounds: 4, maxSearchUses: 5, now: () => Date.now(),
  };
  const summary = await runTick(db, cfg, 110_000);
  return json({ ok: true, ...summary });
});
