// Product opportunity engine (pure). Missing inputs stay missing: a component with no data is left out and the remaining
// weights are renormalised, and the result reports how much of the scoring rested on real data.
import { isTgkOwned } from './exclusions.ts';
import { isMarketplace } from './marketplace.ts';
import { domainOf } from './anthropic.ts';

export interface OppInputs {
  vehicles: { id: string; make: string; model: string; chassis_code: string | null }[];
  our_parts: { part_number_id: string }[];
  vehicle_parts: { vehicle_id: string; part_number_id: string; status: string; component?: string | null; applicability?: string | null; evidence_confidence?: number | null }[];
  crossrefs: { id: string; left: string; right: string; relation: string; status: string; confidence: number; strong: boolean }[];
  competitors: { vehicle_id: string; competitor_id: string; price: number | null; name?: string | null; url?: string | null; manufacturer?: string | null; price_verified?: boolean }[];
  coverage: { vehicle_id: string; topic: string; outcome: string }[];
}
export interface UserInputs { referencePrice?: number | null; complexity?: number | null; population?: Record<string, number> | null }
export type Recommendation = 'expand_existing' | 'modify_existing' | 'new_product' | 'avoid_saturated' | 'research_more';
export interface Group {
  key: string; part_ids: string[]; vehicle_ids: string[]; confirmed_cover: boolean; potential_cover: boolean;
  score: number | null; confidence: number; coverage: number; components: Record<string, number | null>; recommendation: Recommendation; reasons: string[];
}
export interface OppResult { groups: Group[]; vehiclesWithParts: number; alreadyCovered: number; potentiallyCovered: number; uncovered: number;
                            newDesignsConfirmed: number; newDesignsIfPotentialConfirmed: number; missing: string[] }

const VERIFIED = new Set(['verified_manufacturer', 'verified_oem_doc', 'verified_measurement', 'verified_installation', 'strong_evidence']);
const WEIGHTS = { applications: 0.25, competition_gap: 0.25, reuse_potential: 0.15, evidence_confidence: 0.15, price_headroom: 0.10, complexity: 0.05, population: 0.05 };

class UF { p = new Map<string, string>(); find(x: string): string { if (!this.p.has(x)) this.p.set(x, x); let r = x; while (this.p.get(r) !== r) r = this.p.get(r)!; this.p.set(x, r); return r; }
           union(a: string, b: string) { const x = this.find(a), y = this.find(b); if (x !== y) this.p.set(x, y); } }

export function score(inp: OppInputs, user: UserInputs = {}): OppResult {
  const missing: string[] = [];
  const ours = new Set(inp.our_parts.map((o) => o.part_number_id));
  const partsOf = new Map<string, Set<string>>();
  for (const vp of inp.vehicle_parts) { if (!partsOf.has(vp.vehicle_id)) partsOf.set(vp.vehicle_id, new Set()); partsOf.get(vp.vehicle_id)!.add(vp.part_number_id); }
  const vpStatus = new Map(inp.vehicle_parts.map((v) => [v.vehicle_id + v.part_number_id, v.status]));
  // two layers of equivalence: confirmed (direct + verified/strong evidence) and potential (any direct or potential link that is not ruled out)
  const conf = new UF(); const pot = new UF();
  for (const c of inp.crossrefs) {
    if (c.relation === 'not_compatible' || c.relation === 'insufficient_evidence' || c.status === 'rejected') continue;
    const isConfirmed = c.relation === 'direct_interchange' && (VERIFIED.has(c.status));
    if (isConfirmed) conf.union(c.left, c.right);
    pot.union(c.left, c.right);
  }
  const vehicles = inp.vehicles.filter((v) => partsOf.has(v.id));
  const coverState = (vid: string): 'confirmed' | 'potential' | 'none' => {
    let potential = false;
    for (const p of partsOf.get(vid) ?? []) {
      const own = ours.has(p);
      if (own) { if (VERIFIED.has(vpStatus.get(vid + p) ?? '')) return 'confirmed'; potential = true; }
      for (const o of ours) {
        if (conf.find(p) === conf.find(o)) return 'confirmed';
        if (pot.find(p) === pot.find(o)) potential = true;
      }
    }
    return potential ? 'potential' : 'none';
  };
  const states = new Map(vehicles.map((v) => [v.id, coverState(v.id)]));
  const uncovered = vehicles.filter((v) => states.get(v.id) === 'none');
  const potentiallyCovered = vehicles.filter((v) => states.get(v.id) === 'potential');

  // design groups among vehicles not confirmed covered: vehicles whose parts sit in one confirmed-equivalence class share a design
  const todo = vehicles.filter((v) => states.get(v.id) !== 'confirmed');
  const groupBy = (uf: UF, list: typeof vehicles) => {
    const g = new Map<string, Set<string>>();
    // every part position of a vehicle (front, rear...) needs its own design class, so a vehicle can sit in more than one group
    for (const v of list) for (const p of partsOf.get(v.id) ?? []) { const key = uf.find(p); if (!g.has(key)) g.set(key, new Set()); g.get(key)!.add(v.id); }
    return g;
  };
  const vehiclesByConfirmed = groupBy(conf, todo);
  const newDesignsConfirmed = vehiclesByConfirmed.size;
  const newDesignsIfPotentialConfirmed = groupBy(pot, todo.filter((v) => states.get(v.id) === 'none')).size;

  const groups: Group[] = [];
  for (const [key, vset] of vehiclesByConfirmed) {
    const vids = [...vset]; const reasons: string[] = [];
    const parts = new Set<string>(); for (const v of vids) for (const p of partsOf.get(v) ?? []) if (conf.find(p) === key) parts.add(p);
    const potential = vids.some((v) => states.get(v) === 'potential');
    const comp: Record<string, number | null> = {};
    comp.applications = Math.min(100, vids.length * 20);
    // competition: only meaningful if competitor research was actually done for these vehicles
    const searched = vids.filter((v) => inp.coverage.some((c) => c.vehicle_id === v && c.topic === 'competitors' && ['completed', 'no_results', 'conflicting', 'unverified'].includes(c.outcome)));
    if (searched.length === vids.length) {
      const n = new Set(inp.competitors.filter((c) => vids.includes(c.vehicle_id)).map((c) => c.competitor_id)).size;
      comp.competition_gap = Math.max(0, 100 - 30 * n); reasons.push(`${n} competitor product(s) found for these vehicles`);
    } else { comp.competition_gap = null; if (searched.length) reasons.push('competitor research incomplete for some vehicles'); }
    comp.reuse_potential = potential ? 80 : 20;
    // evidence behind the group = the WEAKEST evidence under any of its vehicle parts; one unsupported part leaves it unknown
    const partEvidence = inp.vehicle_parts.filter((vp) => vids.includes(vp.vehicle_id) && parts.has(vp.part_number_id)).map((vp) => vp.evidence_confidence);
    comp.evidence_confidence = partEvidence.length && partEvidence.every((x) => typeof x === 'number') ? Math.min(...(partEvidence as number[])) : null;
    const prices = inp.competitors.filter((c) => vids.includes(c.vehicle_id) && c.price != null).map((c) => c.price as number).sort((a, b) => a - b);
    if (user.referencePrice && prices.length) { const med = prices[Math.floor(prices.length / 2)]; comp.price_headroom = Math.max(0, Math.min(100, Math.round(((med - user.referencePrice) / med) * 100))); }
    else comp.price_headroom = null;
    comp.complexity = user.complexity == null ? null : Math.max(0, Math.min(100, 100 - user.complexity));
    const pop = user.population ? vids.reduce((s, v) => s + (user.population![v] ?? 0), 0) : 0;
    comp.population = user.population && vids.every((v) => user.population![v] != null) ? Math.min(100, pop) : null;
    let wsum = 0, acc = 0, wall = 0;
    for (const [k, w] of Object.entries(WEIGHTS)) { wall += w; const v = comp[k]; if (v != null) { wsum += w; acc += w * v; } }
    const coverage = wsum / wall;
    const sc = wsum > 0 ? Math.round((acc / wsum) * 10) / 10 : null;
    const ev = comp.evidence_confidence;
    const confidence = Math.round(coverage * 100 * (ev != null ? Math.min(1, ev / 100 + 0.3) : 0.6));
    let rec: Recommendation;
    if (potential) rec = 'modify_existing';
    else if (comp.competition_gap != null && comp.competition_gap < 30) rec = 'avoid_saturated';
    else if (coverage < 0.5 || sc == null) rec = 'research_more';
    else if (sc >= 55) rec = 'new_product'; else rec = 'research_more';
    if (potential) reasons.push('a possible match with an existing TGK design is not yet confirmed - verify before designing anything new');
    for (const [k, v] of Object.entries(comp)) if (v == null) { reasons.push(`no data for ${k}`); }
    groups.push({ key, part_ids: [...parts], vehicle_ids: vids, confirmed_cover: false, potential_cover: potential, score: sc, confidence, coverage: Math.round(coverage * 100) / 100, components: comp, recommendation: rec, reasons });
  }
  if (!user.referencePrice) missing.push('reference price (needed for price headroom)');
  if (user.complexity == null) missing.push('design complexity (needed for complexity component)');
  if (!user.population) missing.push('vehicle population / sales data (not available from research; never estimated)');
  if (!inp.coverage.some((c) => c.topic === 'competitors')) missing.push('competitor research has not been run for any vehicle');
  groups.sort((a, b) => (b.score ?? -1) - (a.score ?? -1));
  return { groups, vehiclesWithParts: vehicles.length, alreadyCovered: vehicles.filter((v) => states.get(v.id) === 'confirmed').length,
           potentiallyCovered: potentiallyCovered.length, uncovered: uncovered.length, newDesignsConfirmed, newDesignsIfPotentialConfirmed, missing };
}


// ------------------------------------------------------------------------------------------------ gate
export const MIN_EVIDENCE_CONFIDENCE = 55;
export const MIN_VERIFIED_PRICES = 3;
const USABLE_COMPONENTS = new Set(['link_rod', 'sensor_with_link']);   // unknown / unclassified / sensor_only never feed an opportunity

/** Inputs as the opportunity engine may see them: only classified parts whose fitment to the target vehicle is confirmed, only genuine non-TGK competitors, and a price only when it was verified. */
export function prepareInputs(inp: OppInputs): OppInputs {
  return { ...inp,
    vehicle_parts: inp.vehicle_parts.filter((vp) => USABLE_COMPONENTS.has(String(vp.component)) && vp.applicability === 'confirmed'),   // fitment for THIS vehicle must be explicitly confirmed on the source page
    competitors: inp.competitors.filter((c) => !isTgkOwned({ name: c.name, manufacturer: c.manufacturer, url: c.url })).map((c) => (c.price_verified === true && !isMarketplace(c.url) ? c : { ...c, price: null })) };
}

export interface GateResult {
  eligible: Group[]; blocked: { vehicle_ids: string[]; missing: string[] }[]; groupCount: number; missing: string[];
  requirements: { min_evidence_confidence: number; min_verified_competitor_prices: number; competitor_domains_must_differ: true; all_components_required: true };
  vehiclesWithParts: number; alreadyCovered: number;
}
/** Score only groups for which EVERY required input exists. No partial coverage, no guessed values: a group that is missing anything is reported with
 *  the list of missing inputs and receives no score. Requirements:
 *   - evidence confidence of the group's parts >= 55
 *   - >= 3 competitor prices, each verified from the page text, from >= 3 different sites, excluding TGK-owned products and storefronts
 *   - competitor research completed for the vehicles, and the user-supplied inputs (reference price, complexity, population) present */
export function evaluate(inp: OppInputs, user: UserInputs = {}): GateResult {
  const prepared = prepareInputs(inp);
  const r = score(prepared, user);
  const eligible: Group[] = []; const blocked: GateResult['blocked'] = [];
  for (const g of r.groups) {
    const missing: string[] = [];
    const ec = g.components.evidence_confidence;
    if (ec == null) missing.push('evidence confidence: some parts have no recorded evidence');
    else if (ec < MIN_EVIDENCE_CONFIDENCE) missing.push(`evidence confidence ${ec} is below the required ${MIN_EVIDENCE_CONFIDENCE}`);
    const vset = new Set(g.vehicle_ids);
    const sites = new Set(prepared.competitors.filter((c) => vset.has(c.vehicle_id) && c.price != null && c.price_verified === true && c.url).map((c) => domainOf(c.url as string)).filter(Boolean));
    if (sites.size < MIN_VERIFIED_PRICES) missing.push(`verified competitor prices from independent sites: ${sites.size} of ${MIN_VERIFIED_PRICES} required`);
    const labels: Record<string, string> = { competition_gap: 'competitor research not completed for these vehicles', price_headroom: 'reference price (supplied by the user)', complexity: 'design complexity (supplied by the user)',
      population: 'vehicle population / sales data (supplied by the user; never estimated)', applications: 'applications', reuse_potential: 'reuse potential' };
    for (const k of ['competition_gap', 'price_headroom', 'complexity', 'population', 'applications', 'reuse_potential']) if (g.components[k] == null) missing.push(labels[k]);
    if (missing.length === 0) eligible.push(g); else blocked.push({ vehicle_ids: g.vehicle_ids, missing });
  }
  return { eligible, blocked, groupCount: r.groups.length, missing: r.missing,
           requirements: { min_evidence_confidence: MIN_EVIDENCE_CONFIDENCE, min_verified_competitor_prices: MIN_VERIFIED_PRICES, competitor_domains_must_differ: true, all_components_required: true },
           vehiclesWithParts: r.vehiclesWithParts, alreadyCovered: r.alreadyCovered };
}
