// Lowering-link specialisation (Stage 5). Ride-height sensor links (TGK-LL) and headlight adjustment links (TGK-LL-ADJ01) are
// different products and never share rows. The Lowering Link Dashboard records are used as reference data: they are imported as
// UNVERIFIED manual notes (nothing in them was verified by this system), and values that cannot be placed unambiguously are
// reported for review instead of guessed.
import type { Db } from './types.ts';
import { call } from './steps.ts';

export interface LegacyLink {
  make?: string; model?: string; chassis?: string; ys?: number | string; ye?: number | string; region?: string; suspsys?: string; senstype?: string; senscount?: number | string;
  senspn?: string; lenF?: number | string; lenR?: number | string; thread?: string; adjrange?: string; endfitting?: string; endfittingLower?: string;
  rodDiameterMM?: number | string; endHoleType?: string; pos?: string; drop?: number | string; status?: string;
  __legacyId?: string;   // the record's original identifier in the dashboard, kept on the evidence
}
export interface ImportReport { records: number; vehicles: number; parts: number; specs: number; vehicleParts: number; excluded: { index: number; reason: string }[]; needsReview: { index: number; reason: string }[]; skipped: { index: number; reason: string }[] }

export const isHeadlight = (r: LegacyLink) => /headlight|head light|levell?ing|lwr|aim/i.test(`${r.senstype ?? ''} ${r.adjrange ?? ''} ${r.pos ?? ''}`) || /^TGK-LL-ADJ/i.test(r.senspn ?? '');
const num = (v: unknown) => { const n = Number(v); return v === '' || v == null || !Number.isFinite(n) ? null : n; };

export async function importLegacyLinks(db: Db, records: LegacyLink[], projectId: string | null): Promise<ImportReport> {
  const rep: ImportReport = { records: records.length, vehicles: 0, parts: 0, specs: 0, vehicleParts: 0, excluded: [], needsReview: [], skipped: [] };
  for (let i = 0; i < records.length; i++) {
    const r = records[i];
    if (!r.make || !r.model) { rep.skipped.push({ index: i, reason: 'no make/model' }); continue; }
    if (isHeadlight(r)) { rep.excluded.push({ index: i, reason: 'headlight adjustment link - not a ride-height record' }); continue; }
    const pn = String(r.senspn ?? '').trim();
    if (!pn || pn.replace(/[^a-z0-9]/gi, '').length < 5) { rep.skipped.push({ index: i, reason: 'no sensor part number - nothing is invented to replace it' }); continue; }
    const veh = await call(db, 'pi_ingest_vehicle', { make: r.make, model: r.model, chassis_code: r.chassis || null, year_from: num(r.ys), year_to: num(r.ye), region: r.region || null, suspension_system: r.suspsys || null, project_id: projectId });
    rep.vehicles++;
    const part = await call(db, 'pi_ingest_part', { number: pn, kind: 'oem', manufacturer: r.make, manufacturer_kind: 'oem', description: r.senstype ? `height sensor (${r.senstype})` : null, project_id: projectId });
    rep.parts++;
    const position = ['front', 'rear', 'left', 'right'].includes(String(r.pos).toLowerCase()) ? String(r.pos).toLowerCase() : 'unspecified';
    await call(db, 'pi_ingest_vehicle_part', { vehicle_id: veh.id, part_number_id: part.id, position }); rep.vehicleParts++;
    // lengths: only when they cannot be confused between front and rear
    const lf = num(r.lenF), lr = num(r.lenR);
    let length: number | null = null;
    if (position === 'front') length = lf; else if (position === 'rear') length = lr;
    else if (lf != null && lr != null && lf !== lr) rep.needsReview.push({ index: i, reason: 'front and rear lengths differ but the position is not stated; length not stored' });
    else length = lf ?? lr;
    const specs: [string, number | null, string | null, string | null][] = [['length_mm', length, null, 'mm'], ['rod_diameter_mm', num(r.rodDiameterMM), null, 'mm'], ['thread', null, r.thread || null, null],
                                                                           ['end_fitting', null, r.endfitting || null, null], ['sensor_type', null, r.senstype || null, null]];
    const have = specs.filter(([, n, t]) => n != null || t);
    if (have.length) {
      const ev = await call(db, 'pi_ingest_evidence', { evidence_type: 'manual_note', project_id: projectId, confidence: 50,
        claim: `Lowering Link Dashboard record: ${r.make} ${r.model} ${r.chassis ?? ''} ${position} sensor ${pn}: ${have.map(([k, n, t]) => `${k}=${n ?? t}`).join(', ')}`,
        extracted: { source: 'legacy lowering link dashboard', legacy_id: r.__legacyId ?? null, status: r.status ?? null, drop: r.drop ?? null, imported: true } });
      for (const [k, n, t, u] of have) { const s = await call(db, 'pi_ingest_spec', { part_number_id: part.id, spec_key: k, value_num: n, value_text: t, unit: u, evidence_id: ev.id, project_id: projectId }); if (s.inserted) rep.specs++; }
    }
  }
  return rep;
}
