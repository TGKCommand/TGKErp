// Is this source about the kind of part and the vehicle the finding claims? A page can contain a part number and still be the wrong page
// (for example a steering-damper listing that happens to show a height-sensor number). Pure functions; no I/O.
// Used only for the ride-height link category, whose vocabulary is known. Judges the URL, the fetched page title (when there is one) and, for vehicles, the quote.
export interface RelevanceTarget { make?: string | null; model: string; chassis_code?: string | null }
export interface Relevance { ok: boolean; reason: string | null }

const UNRELATED = new Set(['steering', 'damper', 'dampers', 'brake', 'brakes', 'rotor', 'rotors', 'exhaust', 'muffler', 'intake', 'wiper', 'wipers', 'filter', 'filters', 'oil', 'spark', 'coolant', 'radiator',
  'tire', 'tires', 'wheel', 'wheels', 'seat', 'seats', 'bumper', 'mirror', 'mirrors', 'battery', 'alternator', 'starter', 'turbo', 'clutch', 'gearbox', 'axle', 'bearing', 'hub', 'camshaft']);
const RELATED = new Set(['height', 'level', 'leveling', 'levelling', 'sensor', 'sensors', 'link', 'links', 'linkage', 'linkages', 'lowering', 'ride', 'airmatic', 'rod', 'coupling']);
const MODELS = new Set(['a1', 'a3', 'a4', 'a5', 'a6', 'a7', 'a8', 's3', 's4', 's5', 's6', 's7', 's8', 'rs3', 'rs4', 'rs5', 'rs6', 'rs7', 'q2', 'q3', 'q5', 'q7', 'q8', 'sq5', 'sq7', 'sq8', 'rsq3', 'rsq8',
  'tt', 'r8', 'golf', 'passat', 'jetta', 'arteon', 'touareg', 'tiguan', 'atlas', 'cayenne', 'macan', 'panamera', 'taycan', 'urus', 'bentayga', 'phaeton']);

const tokens = (s: string) => s.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);
const urlTokens = (url: string) => { try { const u = new URL(url); return tokens(u.pathname); } catch { return tokens(url); } };

/** Model names the target vehicle is also sold or listed as (A8 -> a8, s8; Q7 -> q7, sq7, rsq7). */
export function targetTokens(t: RelevanceTarget): Set<string> {
  const out = new Set<string>();
  for (const m of tokens(String(t.model ?? ''))) {            // "A8 D4" or "Q7 (4M)" name the model and a code; every token counts
    out.add(m);
    const mm = /^([a-z]+)(\d+)$/.exec(m);
    if (mm) { const [, letter, digit] = mm; if (letter === 'a') { out.add('s' + digit); out.add('rs' + digit); } if (letter === 'q') { out.add('sq' + digit); out.add('rsq' + digit); } }
  }
  return out;
}
const chassisTokens = (t: RelevanceTarget) => tokens(String(t.chassis_code ?? '')).filter((x) => x.length >= 2);

export function assessSource(src: { url: string; title?: string | null }, quote: string, target: RelevanceTarget | null): Relevance {
  const toks = [...urlTokens(src.url), ...tokens(src.title ?? '')];
  const unrelated = [...new Set(toks.filter((x) => UNRELATED.has(x)))];
  const related = toks.some((x) => RELATED.has(x));
  if (unrelated.length && !related) return { ok: false, reason: `the source page is about ${unrelated.join('/')}, not ride-height sensors or links` };
  if (target?.model) {
    const slugModels = [...new Set(urlTokens(src.url).filter((x) => MODELS.has(x)))];
    if (slugModels.length) {
      const mine = targetTokens(target); const chassis = chassisTokens(target); const all = new Set(urlTokens(src.url));
      const slugMentionsTarget = slugModels.some((x) => mine.has(x)) || chassis.some((c) => all.has(c));
      const q = new Set(tokens(quote)); const quoteMentionsTarget = [...mine].some((x) => q.has(x)) || chassis.some((c) => q.has(c));
      if (!slugMentionsTarget && !quoteMentionsTarget) return { ok: false, reason: `the source URL is about other vehicles (${slugModels.join(', ')}), and neither it nor the quote names ${target.make ?? ''} ${target.model}${target.chassis_code ? ' ' + target.chassis_code : ''}`.replace(/\s+/g, ' ') };
    }
  }
  return { ok: true, reason: null };
}
