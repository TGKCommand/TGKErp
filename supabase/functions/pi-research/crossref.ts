// Universal cross-reference engine (pure functions, no I/O).
// Classes: direct_interchange | potential_interchange | not_compatible | insufficient_evidence.
// Rules: a shared platform/vehicle is NEVER evidence (there is no input for it here); AI summaries alone never reach "direct";
// a mismatch on a critical dimension is "not compatible"; missing required measurements leave the pair "potential" with a list of what to measure.
import type { CategoryConfig } from './categories.ts';
import { domainOf } from './anthropic.ts';

export interface SpecRow { spec_key: string; value_num: number | null; value_text: string | null; evidence_id: string; confidence: number; evidence_type: string; source_url: string | null }
export interface PartView { part_number_id: string; number: string; superseded_by: string | null; supersession_evidence_id?: string | null; specs: SpecRow[] }
export interface Verdict {
  relation: 'direct_interchange' | 'potential_interchange' | 'not_compatible' | 'insufficient_evidence';
  confidence: number; notes: string; evidence_ids: string[]; needs: string[]; downgraded: boolean;
}
const STRONG = new Set(['manufacturer', 'oem_doc', 'measurement', 'installation']);
const WEAK = new Set(['ai_summary', 'platform_inference']);

type Known = { value: number | string; rows: SpecRow[] } | { conflict: true } | null;
function known(part: PartView, key: string, numeric: boolean, tol: number): Known {
  const rows = part.specs.filter((s) => s.spec_key === key && (numeric ? s.value_num != null : s.value_text != null));
  if (!rows.length) return null;
  const vals = rows.map((r) => (numeric ? Number(r.value_num) : String(r.value_text).toLowerCase().replace(/\s+/g, '')));
  const first = vals[0];
  const same = vals.every((v) => (numeric ? Math.abs((v as number) - (first as number)) <= tol : v === first));
  return same ? { value: first, rows } : { conflict: true };
}

export function compareParts(a: PartView, b: PartView, cfg: CategoryConfig): Verdict {
  const ev = new Set<string>(); const needs: string[] = []; const mismatches: string[] = []; const matched: string[] = [];
  const rowsOf: SpecRow[] = [];
  let comparable = 0;
  for (const k of cfg.specKeys) {
    const ka = known(a, k.key, k.numeric, k.tolerance ?? 0); const kb = known(b, k.key, k.numeric, k.tolerance ?? 0);
    const critical = cfg.criticalKeys.includes(k.key); const required = cfg.requiredKeys.includes(k.key);
    if ((ka && 'conflict' in ka) || (kb && 'conflict' in kb)) { if (required || critical) needs.push(`${k.key} (sources disagree)`); continue; }
    if (!ka || !kb) { if (required) needs.push(k.key); continue; }
    comparable++;
    for (const r of [...ka.rows, ...kb.rows]) { ev.add(r.evidence_id); rowsOf.push(r); }
    const equal = k.numeric ? Math.abs((ka.value as number) - (kb.value as number)) <= (k.tolerance ?? 0) : ka.value === kb.value;
    if (equal) matched.push(k.key); else if (critical) mismatches.push(`${k.key}: ${ka.value} vs ${kb.value}`);
  }
  if (mismatches.length) {
    return { relation: 'not_compatible', confidence: Math.min(90, minConf(rowsOf, 60)), notes: 'critical mismatch - ' + mismatches.join('; '), evidence_ids: [...ev], needs: [], downgraded: false };
  }
  const supersession = a.superseded_by === b.part_number_id || b.superseded_by === a.part_number_id;
  const supEv = (a.superseded_by === b.part_number_id ? a : b).supersession_evidence_id;
  if (supersession && supEv) {
    return { relation: 'direct_interchange', confidence: 70, notes: 'recorded supersession with evidence', evidence_ids: [...ev, supEv], needs, downgraded: false };
  }
  if (comparable === 0 && !supersession) {
    return { relation: 'insufficient_evidence', confidence: 0, notes: 'no comparable measurements on both parts' + (needs.length ? '; needs: ' + needs.join(', ') : ''), evidence_ids: [], needs, downgraded: false };
  }
  const allRequired = cfg.requiredKeys.every((k) => matched.includes(k));
  if (!allRequired) {
    return { relation: 'potential_interchange', confidence: Math.min(60, minConf(rowsOf, 40)), notes: `compared ${comparable} measurement(s), no mismatch; missing for a direct match: ${needs.join(', ') || 'required keys'}`, evidence_ids: [...ev], needs, downgraded: false };
  }
  // all required keys match: direct only with strong or independent evidence
  const strong = rowsOf.some((r) => STRONG.has(r.evidence_type));
  const domains = new Set(rowsOf.filter((r) => r.source_url && !WEAK.has(r.evidence_type)).map((r) => domainOf(r.source_url!)));
  const aiOnly = rowsOf.every((r) => WEAK.has(r.evidence_type));
  if (!aiOnly && (strong || domains.size >= 2)) {
    return { relation: 'direct_interchange', confidence: Math.min(85, minConf(rowsOf, 50)), notes: `required keys match (${matched.join(', ')})`, evidence_ids: [...ev], needs, downgraded: false };
  }
  return { relation: 'potential_interchange', confidence: Math.min(55, minConf(rowsOf, 30)), notes: `dimensions match (${matched.join(', ')}) but evidence is ${aiOnly ? 'AI-derived only' : 'from a single non-authoritative source'}; needs a manufacturer/OEM document, a measurement or a second independent source`,
           evidence_ids: [...ev], needs: ['independent confirmation'], downgraded: true };
}
const minConf = (rows: SpecRow[], dflt: number) => (rows.length ? Math.min(...rows.map((r) => r.confidence)) : dflt);

/** Pair selection: discovered parts against each other and against the OEM parts our products replace, capped. */
export function candidatePairs(mine: string[], ours: string[], cap = 200): [string, string][] {
  const out: [string, string][] = []; const seen = new Set<string>();
  const add = (x: string, y: string) => { if (x === y) return; const k = x < y ? x + y : y + x; if (!seen.has(k) && out.length < cap) { seen.add(k); out.push([x, y]); } };
  for (let i = 0; i < mine.length; i++) { for (let j = i + 1; j < mine.length; j++) add(mine[i], mine[j]); for (const o of ours) add(mine[i], o); }
  return out;
}
