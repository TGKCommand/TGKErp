// Legacy workspace import: stage raw records exactly as exported (original identifiers kept), report duplicates and conflicts,
// then (for the lowering-link dashboard only) map them into the knowledge base as unverified reference notes.
import type { Db } from './types.ts';
import { call } from './steps.ts';
import { importLegacyLinks } from './lowering.ts';
import type { ImportReport, LegacyLink } from './lowering.ts';

export const SOURCE_KEYS = ['tgk_llv_v1', 'tgk_skus_v1', 'tgk_mapper_v2', 'tgk_mm_v1'] as const;
export type SourceKey = typeof SOURCE_KEYS[number];
const ID_FIELDS = ['id', 'sku', 'SKU', 'key', 'uid', '_id'];

/** A workspace value is either a JSON array of records, or an object whose values are arrays / records (e.g. {records:[...]} or {sku: {...}}). */
export function extractRecords(value: unknown): { original_id: string; payload: unknown }[] {
  const out: { original_id: string; payload: unknown }[] = [];
  const idOf = (r: any, fallback: string) => { for (const f of ID_FIELDS) if (r && typeof r === 'object' && r[f] != null && String(r[f]).trim() !== '') return String(r[f]); return fallback; };
  const walk = (v: unknown, path: string) => {
    if (Array.isArray(v)) v.forEach((r, i) => out.push({ original_id: idOf(r, `idx:${path}${i}`), payload: r }));
    else if (v && typeof v === 'object') {
      const entries = Object.entries(v as Record<string, unknown>);
      const arrays = entries.filter(([, x]) => Array.isArray(x));
      if (arrays.length) for (const [k, x] of arrays) walk(x, `${k}.`);                       // {records:[...], other:[...]}
      else for (const [k, x] of entries) if (x && typeof x === 'object') out.push({ original_id: idOf(x, k), payload: x });   // {"SKU-1": {...}}
    }
  };
  walk(value, '');
  return out;
}

export interface StageReport { source_key: string; records: number; inserted: number; duplicates: number; conflicts: { original_id: string; id: string }[]; duplicateIds: string[]; mapped?: ImportReport }

export async function stageExport(db: Db, source_key: SourceKey, value: unknown, label: string, projectId: string | null = null): Promise<StageReport> {
  const recs = extractRecords(typeof value === 'string' ? JSON.parse(value) : value);
  const rep: StageReport = { source_key, records: recs.length, inserted: 0, duplicates: 0, conflicts: [], duplicateIds: [] };
  const batch_id: string = await call(db, 'pi_legacy_begin', { source_key, label });
  for (const r of recs) {
    const x = await call(db, 'pi_legacy_stage', { batch_id, legacy_id: r.original_id, payload: r.payload });
    if (x.status === 'imported') rep.inserted++; else if (x.status === 'duplicate') { rep.duplicates++; rep.duplicateIds.push(x.original_id); } else rep.conflicts.push({ original_id: x.original_id, id: x.id });
  }
  if (source_key === 'tgk_llv_v1') rep.mapped = await importLegacyLinks(db, recs.map((r) => ({ ...(r.payload as LegacyLink), __legacyId: r.original_id })) as LegacyLink[], projectId);
  await call(db, 'pi_legacy_finish', { batch_id, counts: { records: rep.records, inserted: rep.inserted, duplicates: rep.duplicates, conflicts: rep.conflicts.length } });
  return rep;
}
