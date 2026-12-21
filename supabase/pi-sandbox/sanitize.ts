// What may leave the sandbox toward GitHub. Business data (legacy records, ERP rows, the contents of legacy-derived notes) never does.
export function scrubSecrets(text: string, secrets: string[]): string {
  let t = String(text); for (const s of secrets) if (s && s.length >= 8) t = t.split(s).join('[redacted]');
  return t.replace(/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g, '[redacted-jwt]').replace(/sk-ant-[A-Za-z0-9_-]{8,}/g, '[redacted-key]').replace(/sb_secret_[A-Za-z0-9_-]{8,}/g, '[redacted-key]');
}
export function leaksSecret(text: string): boolean { return /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}|sk-ant-[A-Za-z0-9_-]{8,}|sb_secret_[A-Za-z0-9_-]{8,}|SERVICE_KEY\s*[=:]/.test(text); }

/** Research report -> GitHub-safe copy: public-source evidence only, no legacy notes, no raw step output, no free-text log bodies. */
export function sanitizeReport(r: any): any {
  const evidence = (r.evidence ?? []).filter((e: any) => e.type !== 'manual_note' && e.source_url);
  const keep = new Set(evidence.map((e: any) => e.id));
  const dropped = (r.evidence ?? []).length - evidence.length;
  return {
    project: r.project ? { id: r.project.id, title: r.project.title, type: r.project.type, status: r.project.status, input: r.project.input } : null,
    steps: (r.steps ?? []).map((s: any) => ({ seq: s.seq, kind: s.kind, status: s.status, outcome: s.outcome, attempts: s.attempts, error: s.error ? String(s.error).slice(0, 300) : null })),
    evidence,
    parts: r.parts ?? [], vehicle_parts: r.vehicle_parts ?? [], crossrefs: r.crossrefs ?? [], competitors: r.competitors ?? [], coverage: r.coverage ?? [], opportunities: r.opportunities ?? [],
    specs: (r.specs ?? []).filter((s: any) => s.evidence_id == null || keep.has(s.evidence_id)),
    log_counts: (r.log ?? []).reduce((a: any, l: any) => { a[l.level] = (a[l.level] ?? 0) + 1; return a; }, {}),
    withheld: { legacy_or_unsourced_evidence_rows: dropped, note: 'Legacy-derived and source-less evidence stays in the sandbox database only.' },
    runner: r.runner,
  };
}
/** Import report -> counts only (numbers). No ids, no payloads, no field values. */
export function numbersOnly(v: any): any {
  if (typeof v === 'number') return v;
  if (Array.isArray(v)) return v.some((x) => x && typeof x === 'object' && !Array.isArray(x) && Object.values(x).some((y) => typeof y === 'number')) && v.every((x) => x && typeof x === 'object') && v.length && (v[0] as any).source_key !== undefined ? v.map(numbersOnly) : v.length;   // list of per-file reports keeps its shape; a list of ids becomes its length
  if (v && typeof v === 'object') { const o: any = {}; for (const [k, x] of Object.entries(v)) { const n = numbersOnly(x); if (n !== undefined && typeof n !== 'string') o[k] = n; } return o; }
  return undefined;
}
