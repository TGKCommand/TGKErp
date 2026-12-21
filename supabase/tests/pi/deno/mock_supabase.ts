// Local stand-in for the Supabase REST/auth endpoints, used only to run the real edge function under real Deno.
const calls: { path: string; body: unknown }[] = [];
let claimQueue: unknown[] = [];
Deno.serve({ port: 8791, hostname: '127.0.0.1' }, async (req) => {
  const url = new URL(req.url); const body = req.method === 'POST' ? await req.json().catch(() => null) : null;
  const j = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { 'content-type': 'application/json' } });
  if (url.pathname === '/__calls') return j(calls);
  if (url.pathname === '/__queue') { claimQueue = body as unknown[]; calls.length = 0; return j({ ok: true }); }
  if (url.pathname === '/auth/v1/user') {
    const t = (req.headers.get('authorization') ?? '').replace('Bearer ', '');
    return t === 'good-staff' || t === 'good-nonstaff' ? j({ id: t, email: 'x@t' }) : j({ msg: 'bad jwt' }, 401);
  }
  if (url.pathname === '/rest/v1/profiles') {            // maybeSingle(): one object, or PGRST116 when there is no row
    return url.search.includes('good-nonstaff') ? j({ code: 'PGRST116', message: 'no rows', details: '', hint: '' }, 406) : j({ role: 'warehouse' });
  }
  if (url.pathname.startsWith('/rest/v1/rpc/')) {
    const name = url.pathname.split('/').pop()!; calls.push({ path: name, body });
    if (name === 'pi_claim_step') return j(claimQueue.shift() ?? null);
    if (name === 'pi_complete_step') return j({ ok: true });
    return j(null);
  }
  return j({ error: 'not found' }, 404);
});
