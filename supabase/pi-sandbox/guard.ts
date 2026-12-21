// Hard safeguards. The ONLY place the production project ref appears in the sandbox tooling.
// assertSandbox() runs before any network call: it fails closed unless the URL, the allow-listed SANDBOX_REF and the service key's own `ref` claim all agree
// and none of them is the production project.
const PRODUCTION_REF = 'piamamighqiielfztgic';

export function jwtRef(key: string): { ref?: string; role?: string } {
  try { const p = JSON.parse(Buffer.from(key.split('.')[1].replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8')); return { ref: p.ref, role: p.role }; } catch { return {}; }
}

export function assertSandbox(url: string, serviceKey: string, allowedRef: string): string {
  const u = String(url ?? '').trim().replace(/\/$/, ''); const want = String(allowedRef ?? '').trim().toLowerCase();
  if (!want) throw new Error('SANDBOX_REF is not set (the allow-listed sandbox project ref).');
  if (want === PRODUCTION_REF) throw new Error('Refusing: SANDBOX_REF is the production project.');
  const m = /^https:\/\/([a-z0-9]{10,30})\.supabase\.co$/.exec(u);
  if (!m) throw new Error('SANDBOX_URL must look like https://<project-ref>.supabase.co');
  if (m[1] === PRODUCTION_REF || u.includes(PRODUCTION_REF)) throw new Error('Refusing: that URL is the production project.');
  if (m[1] !== want) throw new Error('Refusing: SANDBOX_URL does not match the allow-listed SANDBOX_REF.');
  const k = jwtRef(serviceKey);
  if (k.ref !== undefined) {               // legacy JWT-style keys carry the project ref; if present it must match. (New-style sb_secret_ keys carry none: URL + ref check still applies.)
    if (k.ref === PRODUCTION_REF) throw new Error('Refusing: the service key belongs to the production project.');
    if (k.ref !== want) throw new Error('Refusing: the service key belongs to a different project than SANDBOX_REF.');
  }
  return m[1];
}

if (process.argv[1]?.endsWith('guard.ts')) {          // CLI: node guard.ts   (reads SANDBOX_URL, SANDBOX_SERVICE_KEY, SANDBOX_REF from env; prints nothing secret)
  try { const ref = assertSandbox(process.env.SANDBOX_URL ?? '', process.env.SANDBOX_SERVICE_KEY ?? '', process.env.SANDBOX_REF ?? ''); console.log(`sandbox guard passed for ref ${ref}`); }
  catch (e) { console.error(String((e as Error).message)); process.exit(3); }
}
