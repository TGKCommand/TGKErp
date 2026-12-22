// Does a source page say the part fits THE TARGET vehicle? Evidence that a part exists is kept separate from evidence that it fits.
//   confirmed   - the page, near the part number, names the target model together with its chassis code or a year range that overlaps the target's. Model names that sit in a shared
//                 list ("Cayenne / Q7 / Q8") do not count: a shared page never establishes fitment for one member of the list.
//   family_only - the model or platform is mentioned, but not explicitly for this part and generation (list mentions, no chassis/year, platform wording)
//   ambiguous   - nothing usable: the page was not retrieved, the part number is not on the page, the vehicle is not named, or the years/chassis point at another generation
// Nothing is inferred: no year, generation, engine, trim or chassis is ever filled in.
export type Applicability = 'confirmed' | 'family_only' | 'ambiguous';
export interface Target { make?: string | null; model: string; chassis_code?: string | null; year_from?: number | null; year_to?: number | null }
export interface Assessment { level: Applicability; reason: string; passage: string | null }

const esc = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const WINDOW = 350, NEAR = 45;
const edge = (tok: string, flags = 'gi') => new RegExp(`(?<![A-Za-z0-9])${esc(tok).replace(/\\?\s+/g, '[\\s-]?')}(?![A-Za-z0-9])`, flags);
const PLATFORMS = /\b(MLB(?:\s?evo)?|MQB(?:\s?evo)?|PL\d{2}|PL7|C[678]\s?platform|VAG\s+platform)\b/i;

function pnRegex(pn: string): RegExp | null {
  const a = pn.replace(/[^A-Za-z0-9]/g, ''); if (a.length < 5) return null;
  return new RegExp(a.split('').map(esc).join('[\\s.\\-]?'), 'gi');
}
const yearsIn = (s: string): [number, number][] => {
  const out: [number, number][] = []; const now = new Date().getFullYear() + 1;
  for (const m of s.matchAll(/\b((?:19|20)\d{2})\s*(?:[-–—]|to|through)\s*((?:19|20)\d{2}|present|on|now|current)?\b/gi)) out.push([Number(m[1]), /^\d/.test(m[2] ?? '') ? Number(m[2]) : now]);
  for (const m of s.matchAll(/\b((?:19|20)\d{2})\s*\+/g)) out.push([Number(m[1]), now]);
  for (const m of s.matchAll(/(?<![-–\d])\b((?:19|20)\d{2})\b(?!\s*(?:[-–—+]|to\b))/g)) out.push([Number(m[1]), Number(m[1])]);
  return out;
};
const overlaps = (r: [number, number], t: Target) => (t.year_from == null && t.year_to == null) ? false : r[0] <= (t.year_to ?? 9999) && r[1] >= (t.year_from ?? 0);
/** The model sits in a list of several models (separated by / & or a comma and another model name). */
function inSharedList(text: string, start: number, end: number): boolean {
  const before = text.slice(Math.max(0, start - 14), start), after = text.slice(end, end + 18);
  if (/[\/&]\s*$/.test(before) || /^\s*[\/&]\s*[A-Za-z0-9]/.test(after)) return true;
  if (/[A-Za-z][A-Za-z0-9]*\s*,\s*$/.test(before)) return true;
  return /^\s*,\s*(?:Audi\s+|VW\s+|Porsche\s+|Bentley\s+|Lamborghini\s+)?(?:[A-Z]{1,2}\d{1,2}\b|Q\d\b|[A-Z][a-z]{3,}\b)(?!\s*,?\s*(?:19|20)\d{2})/.test(after);
}

export function assessApplicability(pageText: string | null | undefined, partNumber: string | null | undefined, target: Target, opts: { fullPage: boolean; wholeText?: boolean }): Assessment {
  if (!opts.fullPage || !pageText) return { level: 'ambiguous', reason: 'the page text was not retrieved, so fitment is unsupported', passage: null };
  const text = pageText;
  const modelRe = edge(target.model); const chassisRe = target.chassis_code ? edge(target.chassis_code) : null;
  const pn = partNumber ? pnRegex(partNumber) : null;
  const windows: { s: number; e: number }[] = [];
  if (opts.wholeText) windows.push({ s: 0, e: text.length });   // judging one already-verified fitment quotation on its own
  else if (pn) for (const m of text.matchAll(pn)) windows.push({ s: Math.max(0, m.index! - WINDOW), e: Math.min(text.length, m.index! + m[0].length + WINDOW) });
  if (!windows.length) return { level: 'ambiguous', reason: partNumber ? 'the part number does not appear on the page' : 'no part number to anchor fitment to', passage: null };
  let loose: string | null = null, wrongGen: string | null = null;
  for (const w of windows) {
    const seg = text.slice(w.s, w.e);
    for (const mm of seg.matchAll(modelRe)) {
      const a = mm.index!, b = a + mm[0].length;
      const near = seg.slice(Math.max(0, a - NEAR), Math.min(seg.length, b + NEAR));
      const shared = inSharedList(seg, a, b);
      const tightChassis = chassisRe ? new RegExp('^[\\s(\\-]{0,2}' + chassisRe.source, 'i').test(seg.slice(b, Math.min(seg.length, b + 10))) : false;   // "Q7 4M": the code is attached to this model
      const chassisNear = chassisRe ? new RegExp(chassisRe.source, 'i').test(near) : false;
      const ranges = yearsIn(near); const yearOk = ranges.some((r) => overlaps(r, target)); const yearBad = ranges.length > 0 && !yearOk && (target.year_from != null || target.year_to != null);
      const passage = seg.slice(Math.max(0, a - 120), Math.min(seg.length, b + 160)).trim();
      if (yearBad && !chassisNear) { wrongGen ??= passage; continue; }
      if ((!shared || tightChassis) && (chassisNear || yearOk)) return { level: 'confirmed', reason: `names ${target.model}${chassisNear ? ' ' + target.chassis_code : ''}${yearOk ? ' with a matching year range' : ''} next to the part number`, passage: passage.slice(0, 400) };
      loose ??= passage;
    }
    if (!loose && PLATFORMS.test(seg)) loose = seg.match(PLATFORMS)![0];
  }
  if (wrongGen && !loose) return { level: 'ambiguous', reason: 'the page ties the part to years outside the target vehicle\'s range', passage: wrongGen.slice(0, 400) };
  if (loose) return { level: 'family_only', reason: 'the model or platform is mentioned, but not explicitly for this generation (shared list, no chassis code or matching years)', passage: loose.slice(0, 400) };
  return { level: 'ambiguous', reason: 'the target vehicle is not named near the part number', passage: null };
}
