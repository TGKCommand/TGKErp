// Step handlers. Each handler is idempotent: a retried or duplicated run re-uses stored rows (the ingest functions upsert), so a
// crash between "wrote data" and "reported completion" never leaves duplicates.
import type { ClaimedStep, Db, EngineConfig, Outcome, StepResult } from './types.ts';
import { StepError, StepDefer } from './types.ts';
import { alnum, checkFindings, classifyComponent, headlightFields, UNKNOWN_COMPONENT_CAP, classify, confidenceFor, evidenceTypeFor, httpToStepError, numberInQuote, parseFindings, runWebSearch, URL_ONLY_CAP } from './anthropic.ts';
import type { SearchState } from './anthropic.ts';
import { categoryFor, SYSTEM_PROMPT } from './categories.ts';
import type { VehicleQuery } from './categories.ts';
import { candidatePairs, compareParts } from './crossref.ts';
import type { PartView } from './crossref.ts';
import { priceFromQuote, similarity } from './competitor.ts';
import { evaluate } from './opportunity.ts';
import type { OppInputs } from './opportunity.ts';
import { isTgkOwned } from './exclusions.ts';

export interface Ctx { db: Db; cfg: EngineConfig; signal?: AbortSignal; categorySlug: () => Promise<string | null> }  // categorySlug comes from the claimed project

export async function call<T = any>(db: Db, name: string, p: unknown): Promise<T> {
  const { data, error } = await db.rpc(name, p);
  if (error) {
    const permanent = /^(23|42|22)/.test(error.code ?? '');                // constraint / privilege / bad-input errors cannot be fixed by retrying
    throw new StepError(`${name}: ${error.message}`, { retryable: !permanent });
  }
  return data as T;
}

export const HANDLERS: Record<string, (ctx: Ctx, c: ClaimedStep) => Promise<StepResult>> = {
  plan, oem_search: oemSearch, refresh_lookup: refreshLookup, competitor_search: competitorSearch, crossref, opportunity, report,
};

// ------------------------------------------------------------------------------------------------ plan
async function plan(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const inp = c.project.input ?? {};
  if (c.project.research_type === 'refresh') {
    const targets: { number: string; kind: string }[] = await call(ctx.db, 'pi_refresh_targets', { source_ids: inp.source_ids ?? [] });
    if (!targets.length) return { outcome: 'completed', output: { note: 'nothing to refresh' } };
    const batches = []; for (let i = 0; i < targets.length; i += 5) batches.push({ kind: 'refresh_lookup', optional: true, input: { numbers: targets.slice(i, i + 5).map((t) => t.number) } });
    return { outcome: 'completed', output: { targets: targets.length }, enqueue: [...batches.slice(0, 12), { kind: 'report' }] };
  }
  if (!inp.make || !inp.model) throw new StepError('A vehicle research project needs make and model.', { retryable: false });
  const veh = await call(ctx.db, 'pi_ingest_vehicle', { ...inp, project_id: c.project.id });
  const numbers: string[] = Array.isArray(inp.known_part_numbers) ? inp.known_part_numbers.slice(0, 10) : [];
  let reuse: any[] = [];
  if (numbers.length) reuse = await call(ctx.db, 'pi_reuse_lookup', { part_numbers: numbers });
  const stale = reuse.flatMap((r) => r.specs).filter((s: any) => s.is_stale).length;
  return { outcome: 'completed', output: { vehicle_id: veh.id, vehicle_existing: veh.existing, reused_parts: reuse.length, stale_specs: stale },
           enqueue: [{ kind: 'oem_search', input: { vehicle_id: veh.id, vehicle: pickVehicle(inp), numbers } }] };
}
const pickVehicle = (i: any): VehicleQuery => ({ make: i.make, model: i.model, chassis_code: i.chassis_code ?? null, year_from: i.year_from ?? null, year_to: i.year_to ?? null, suspension_system: i.suspension_system ?? null, region: i.region ?? null });

// ------------------------------------------------------------------------------------------------ search plumbing
async function search(ctx: Ctx, c: ClaimedStep, prompt: string): Promise<SearchState> {
  const resume: SearchState | null = c.step.input.resume ?? null;
  let out;
  try {
    out = await runWebSearch(ctx.cfg, { system: SYSTEM_PROMPT, prompt, resume, signal: ctx.signal,
      beforeRound: async () => await call<boolean>(ctx.db, 'pi_rate_take', { bucket: 'anthropic', limit: ctx.cfg.rateLimitPerMinute, window_seconds: 60 }) });
  } catch (e) { throw httpToStepError(e); }
  if (!out.done) throw new StepDefer('web search paused; resuming where it stopped', 15, out.state);
  return out.state;
}

function fail(outcome: Outcome, message: string, retryAfter = 0): never { throw new StepError(message, { retryable: true, outcome, retryAfterSeconds: retryAfter }); }

// ------------------------------------------------------------------------------------------------ OEM / part search
async function oemSearch(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const inp = c.step.input; const slug = await ctx.categorySlug(); const cfg = categoryFor(slug);
  const v: VehicleQuery = inp.vehicle;
  const st = await search(ctx, c, cfg.oemPrompt(v, inp.numbers ?? []));
  const res = await ingestPartFindings(ctx, c, st, { vehicleId: inp.vehicle_id, topic: 'oem_links' });
  await call(ctx.db, 'pi_record_coverage', { vehicle_id: inp.vehicle_id, topic: 'oem_links', outcome: res.outcome, project_id: c.project.id });
  if (res.outcome === 'search_failed') fail('search_failed', 'the search did not run or returned an error: ' + st.errors.join(','));
  if (res.outcome === 'source_unavailable') fail('source_unavailable', 'the search service was unavailable: ' + st.errors.join(','), 120);
  return { outcome: res.outcome, output: res.summary,
           enqueue: [{ kind: 'competitor_search', optional: true, input: inp }, { kind: 'crossref', input: { vehicle_id: inp.vehicle_id, part_number_ids: res.partIds } },
                     { kind: 'opportunity', optional: true, input: { vehicle_id: inp.vehicle_id } }, { kind: 'report' }] };
}

async function refreshLookup(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const numbers: string[] = c.step.input.numbers ?? [];
  const prompt = `Look up these part numbers and report their current specifications and any supersession: ${numbers.join(', ')}. For each report part_number, manufacturer, part_kind ("oem" or "aftermarket"), specs {length_mm, thread, end_fitting, rod_diameter_mm, hole_dia_mm, ball_stud_dia_mm, sensor_type} (only if stated in the quote), superseded_by (only if the page says so), source_url, quote. Return ONE json code block {"findings":[...]}. Never estimate; omit what you cannot find.`;
  const st = await search(ctx, c, prompt);
  const res = await ingestPartFindings(ctx, c, st, { vehicleId: null, topic: null });
  if (res.outcome === 'search_failed') fail('search_failed', 'refresh search failed: ' + st.errors.join(','));
  if (res.outcome === 'source_unavailable') fail('source_unavailable', 'search service unavailable', 120);
  return { outcome: res.outcome, output: res.summary };
}

async function ingestPartFindings(ctx: Ctx, c: ClaimedStep, st: SearchState, o: { vehicleId: string | null; topic: string | null }) {
  const cfg = categoryFor(await ctx.categorySlug());
  const parsed = parseFindings(st.text);
  if (parsed === null && st.results.length > 0) throw new StepError('the model did not return findings in the required json format', { retryable: true });
  const { accepted, rejected } = checkFindings(parsed ?? [], st);
  const log = (reason: string, f: any) => rejected.push({ finding: f, reason });
  let conflicts = 0, unverified = 0, ingested = 0, droppedSpecs = 0, sensorWithLink = 0, unknownComponent = 0; const partIds: string[] = [];
  for (const a of accepted) {
    const f = a.finding;
    if (cfg.functionField && !cfg.functionField.allowed.includes(String(f[cfg.functionField.field]))) { log(`wrong function "${f[cfg.functionField.field]}" - only ${cfg.functionField.allowed.join('/')} accepted`, f); continue; }
    const title = st.results.find((r) => r.url === a.sourceUrl)?.title ?? '';
    const lamp = cfg.functionField ? headlightFields(st, a.sourceUrl, a.quote) : [];
    if (lamp.length) { log(`headlight / lighting leveling page (${lamp.join(', ')}), not a ride-height link`, f); continue; }
    // component class: required for the lowering-link category. sensor_only is rejected; unknown stays unverified.
    let component: string | null = null;
    if (cfg.functionField) {
      const cc = classifyComponent(f.component, a.quote, title, a.sourceUrl, ...st.citations.filter((x) => x.url === a.sourceUrl).map((x) => x.title));
      if (cc.component === 'sensor_only') { log(`sensor only - not a lowering-link application (${cc.note})`, f); continue; }
      component = cc.component;
      if (component === 'sensor_with_link') sensorWithLink++;
      if (component === 'unknown') unknownComponent++;
    }
    const number = String(f.part_number ?? '').trim();
    if (alnum(number).length < 5 || !alnum(a.quote).includes(alnum(number))) { log('part number is missing or not present in the quote', f); continue; }
    if (!['oem', 'aftermarket'].includes(f.part_kind)) { log('part_kind must be oem or aftermarket', f); continue; }
    const trusted: string | null = await call(ctx.db, 'pi_trusted_domain', { domain: a.domain });
    const etype = evidenceTypeFor(a.mode, trusted, f.source_kind);
    const isUnknown = component === 'unknown';
    const conf = Math.min(confidenceFor(a.mode, etype, f.confidence), isUnknown ? UNKNOWN_COMPONENT_CAP : 100);
    const src = await call(ctx.db, 'pi_ingest_source', { url: a.sourceUrl, title: st.results.find((r) => r.url === a.sourceUrl)?.title, source_type: sourceType(etype, f.source_kind) });
    const specs: { key: string; num: number | null; text: string | null; unit: string | null }[] = [];
    for (const k of cfg.specKeys) {
      const val = f.specs?.[k.key]; if (val == null || val === '') continue;
      if (a.mode !== 'quote_verified' || isUnknown) { droppedSpecs++; continue; }   // unverified source text, or a part of unknown kind, can never supply a dimension
      if (k.numeric) { const n = Number(val); if (Number.isFinite(n) && numberInQuote(n, a.quote)) specs.push({ key: k.key, num: n, text: null, unit: k.unit }); else droppedSpecs++; }
      else if (alnum(String(val)).length >= 2 && alnum(a.quote).includes(alnum(String(val)))) specs.push({ key: k.key, num: null, text: String(val), unit: null }); else droppedSpecs++;
    }
    const claim = `${number}${f.position ? ' (' + String(f.position) + ')' : ''}: ` + (specs.length ? specs.map((s) => `${s.key}=${s.num ?? s.text}`).join(', ') : 'listed in source');
    const ev = await call(ctx.db, 'pi_ingest_evidence', { source_id: src.id, project_id: c.project.id, evidence_type: etype, claim, quote: a.quote, confidence: conf, extracted: { specs, position: f.position ?? null, mode: a.mode, component } });
    const supersede = a.mode === 'quote_verified' && f.superseded_by && alnum(a.quote).includes(alnum(String(f.superseded_by)));
    const part = await call(ctx.db, 'pi_ingest_part', { number, kind: f.part_kind, manufacturer: f.manufacturer ?? null, manufacturer_kind: f.part_kind, project_id: c.project.id,
                                                       ...(supersede ? { superseded_by_number: f.superseded_by, supersession_evidence_id: ev.id } : {}) });
    if (part.supersession_conflict) conflicts++;
    if (!isUnknown) partIds.push(part.id);                         // unknown parts are not cross-referenced
    if (o.vehicleId) await call(ctx.db, 'pi_ingest_vehicle_part', { vehicle_id: o.vehicleId, part_number_id: part.id, position: normPosition(f.position), evidence_id: ev.id, component });
    for (const s of specs) {
      const r = await call(ctx.db, 'pi_ingest_spec', { part_number_id: part.id, spec_key: s.key, value_num: s.num, value_text: s.text, unit: s.unit, evidence_id: ev.id, project_id: c.project.id });
      if (r.conflict) conflicts++;
    }
    if (a.mode === 'url_only' || isUnknown) unverified++;
    ingested++;
  }
  const outcome = classify({ searches: st.searches, resultCount: st.results.length, errors: st.errors, accepted: ingested, rejected: rejected.length, conflicts, unverified });
  const summary = { outcome, searches: st.searches, results: st.results.length, search_errors: st.errors, accepted: ingested, rejected: rejected.map((r) => r.reason), dropped_specs: droppedSpecs, conflicts, unverified, sensor_with_link: sensorWithLink, unknown_component: unknownComponent, url_only_confidence_cap: URL_ONLY_CAP };
  return { outcome, summary, partIds: [...new Set(partIds)].slice(0, 40) };
}
const sourceType = (etype: string, kind: unknown) => etype === 'manufacturer' ? 'manufacturer' : etype === 'oem_doc' ? 'oem_doc' : ['retailer', 'forum', 'spec_database'].includes(String(kind)) ? String(kind) : 'other';

// ------------------------------------------------------------------------------------------------ competitors
async function competitorSearch(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const inp = c.step.input; const cfg = categoryFor(await ctx.categorySlug());
  const st = await search(ctx, c, cfg.competitorPrompt(inp.vehicle));
  const parsed = parseFindings(st.text);
  const noStructure = parsed === null && st.results.length > 0;          // searched, but no usable json: never read as "no competitors"
  const { accepted, rejected } = checkFindings(parsed ?? [], st);
  const ids: { id: string; dims: Record<string, any> }[] = []; let unverified = 0, droppedPrices = 0, ingested = 0, priceChanges = 0, excludedTgk = 0;
  for (const a of accepted) {
    const f = a.finding; const verified = a.mode === 'quote_verified';
    if (cfg.functionField && f.link_function && f.link_function !== 'ride_height_sensor') { rejected.push({ finding: f, reason: 'not a ride-height sensor link' }); continue; }
    if (isTgkOwned({ name: f.name, manufacturer: f.manufacturer, part_number: f.part_number, url: f.source_url, sourceUrl: a.sourceUrl })) { rejected.push({ finding: f, reason: 'TGK-owned product or storefront - not a competitor' }); excludedTgk++; continue; }
    if (cfg.functionField) {
      const lamp = headlightFields(st, a.sourceUrl, a.quote);
      if (lamp.length) { rejected.push({ finding: f, reason: `headlight / lighting leveling product (${lamp.join(', ')}), not a ride-height link` }); continue; }
      const cc = classifyComponent(f.component, a.quote, String(f.name ?? ''), a.sourceUrl, st.results.find((r) => r.url === a.sourceUrl)?.title);
      if (cc.component !== 'link_rod') { rejected.push({ finding: f, reason: `not a genuine lowering link (${cc.component}: ${cc.note}) - not counted as a competitor` }); continue; }
    }
    if (!f.name) { rejected.push({ finding: f, reason: 'no product name' }); continue; }
    const trusted: string | null = await call(ctx.db, 'pi_trusted_domain', { domain: a.domain });
    const etype = evidenceTypeFor(a.mode, trusted, 'retailer');
    const src = await call(ctx.db, 'pi_ingest_source', { url: a.sourceUrl, source_type: sourceType(etype, 'retailer') });
    const ev = await call(ctx.db, 'pi_ingest_evidence', { source_id: src.id, project_id: c.project.id, evidence_type: etype, claim: `competitor listing: ${f.name}`, quote: a.quote, confidence: confidenceFor(a.mode, etype, f.confidence) });
    const price = verified ? priceFromQuote(f.price, a.quote) : null;
    if (f.price != null && price == null) droppedPrices++;
    const dims: Record<string, any> = {};
    if (verified) for (const [k, val] of Object.entries(f.dimensions ?? {})) { if (typeof val === 'number' && numberInQuote(val, a.quote)) dims[k] = val; else if (typeof val === 'string' && alnum(a.quote).includes(alnum(val))) dims[k] = val; }
    const comp = await call(ctx.db, 'pi_ingest_competitor', { name: String(f.name), manufacturer: f.manufacturer ?? null, part_number: f.part_number ?? null, url: a.sourceUrl, price, currency: f.currency ?? 'USD',
      claimed_fitment: verified ? f.claimed_fitment ?? null : null, adjustability: verified ? f.adjustability ?? null : null, materials: verified ? f.materials ?? null : null, dimensions: dims,
      source_id: src.id, project_id: c.project.id, vehicle_ids: verified && f.fits_vehicle === true ? [inp.vehicle_id] : [] });
    if (comp.price_changed) priceChanges++;
    ids.push({ id: comp.id, dims }); ingested++; if (!verified) unverified++;
    void ev;
  }
  for (let i = 0; i < ids.length; i++) for (let j = i + 1; j < ids.length; j++) {
    const s = similarity(ids[i], ids[j]);
    if (s.similar) await call(ctx.db, 'pi_ingest_competitor_link', { a_id: ids[i].id, b_id: ids[j].id, relation: 'appears_similar', basis: s.basis });
  }
  const outcome: Outcome = noStructure ? 'unverified' : classify({ searches: st.searches, resultCount: st.results.length, errors: st.errors, accepted: ingested, rejected: rejected.length, conflicts: 0, unverified });
  await call(ctx.db, 'pi_record_coverage', { vehicle_id: inp.vehicle_id, topic: 'competitors', outcome, project_id: c.project.id });
  if (outcome === 'search_failed') fail('search_failed', 'competitor search failed: ' + st.errors.join(','));
  if (outcome === 'source_unavailable') fail('source_unavailable', 'search service unavailable', 120);
  return { outcome, output: { outcome, competitors: ingested, excluded_tgk: excludedTgk, price_changes: priceChanges, dropped_prices: droppedPrices, rejected: rejected.map((r) => r.reason), search_errors: st.errors } };
}

// ------------------------------------------------------------------------------------------------ cross-reference
async function crossref(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const cfg = categoryFor(await ctx.categorySlug());
  const mine: string[] = c.step.input.part_number_ids ?? [];
  if (!mine.length) return { outcome: 'no_results', output: { note: 'no parts were found to cross-reference' } };
  const inputs: OppInputs = await call(ctx.db, 'pi_opportunity_inputs', {});
  const ours = inputs.our_parts.map((o) => o.part_number_id);
  const rows: any[] = await call(ctx.db, 'pi_reuse_lookup', { part_number_ids: [...mine, ...ours] });
  const views = new Map<string, PartView>(rows.map((r) => [r.part_number_id, { part_number_id: r.part_number_id, number: r.number, superseded_by: r.superseded_by, supersession_evidence_id: r.supersession_evidence_id,
    specs: r.specs.map((s: any) => ({ spec_key: s.spec_key, value_num: s.value_num, value_text: s.value_text, evidence_id: s.evidence_id, confidence: s.confidence, evidence_type: s.evidence_type, source_url: s.source_url })) }]));
  const counts: Record<string, number> = { direct_interchange: 0, potential_interchange: 0, not_compatible: 0, insufficient_evidence: 0 }; let conflicts = 0;
  for (const [x, y] of candidatePairs(mine.filter((i) => views.has(i)), ours.filter((i) => views.has(i)))) {
    const verdict = compareParts(views.get(x)!, views.get(y)!, cfg);
    const r = await call(ctx.db, 'pi_ingest_crossref', { left_part_id: x, right_part_id: y, relation: verdict.relation, confidence: verdict.confidence, notes: verdict.notes,
      evidence: verdict.evidence_ids.map((id) => ({ evidence_id: id, stance: 'supports' })), project_id: c.project.id });
    counts[verdict.relation]++; if (r.conflict) conflicts++;
  }
  return { outcome: conflicts ? 'conflicting' : 'completed', output: { pairs: Object.values(counts).reduce((a, b) => a + b, 0), ...counts, conflicts_with_admin_rulings: conflicts } };
}

// ------------------------------------------------------------------------------------------------ opportunity
async function opportunity(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const cfgSlug = await ctx.categorySlug();
  const inputs: OppInputs = await call(ctx.db, 'pi_opportunity_inputs', { suspension_system: c.project.input?.suspension_system ?? null });
  const user = c.project.input?.user ?? {};
  const ev = evaluate(inputs, { referencePrice: user.reference_price ?? null, complexity: user.complexity ?? null, population: user.population ?? null });
  const vname = new Map(inputs.vehicles.map((v) => [v.id, `${v.make} ${v.model}${v.chassis_code ? ' ' + v.chassis_code : ''}`]));
  const label = (ids: string[]) => ids.slice(0, 3).map((v) => vname.get(v)).join(', ') + (ids.length > 3 ? ' +' + (ids.length - 3) : '');
  // Only groups with EVERY required input are scored and stored. Everything else is reported as missing inputs - never as a score.
  for (const g of ev.eligible.slice(0, 20)) {
    await call(ctx.db, 'pi_ingest_opportunity', {
      category_slug: cfgSlug ?? 'air-suspension-lowering-links', project_id: c.project.id, title: `Design group: ${label(g.vehicle_ids)}`,
      recommendation: g.recommendation, score: g.score, confidence: g.confidence, vehicle_ids: g.vehicle_ids,
      score_breakdown: Object.fromEntries(Object.entries(g.components).map(([k, val]) => [k, { value: val, basis: 'sourced_or_user_supplied' }])),
      summary: g.reasons.join('; ') });
  }
  const stored = Math.min(20, ev.eligible.length);
  return { outcome: stored === ev.groupCount && stored > 0 ? 'completed' : 'unverified',
           output: { requirements: ev.requirements, groups: ev.groupCount, stored_opportunities: stored, withheld_groups: ev.blocked.length, scores_generated: stored,
                     blocked: ev.blocked.slice(0, 20).map((b) => ({ vehicles: label(b.vehicle_ids), missing_inputs: b.missing })), global_missing: ev.missing,
                     vehiclesWithParts: ev.vehiclesWithParts, alreadyCovered: ev.alreadyCovered } };
}

async function report(_ctx: Ctx, c: ClaimedStep): Promise<StepResult> { return { outcome: 'completed', output: { project: c.project.id, finished: true } }; }

const POSITIONS = ['front', 'rear', 'front_left', 'front_right', 'rear_left', 'rear_right', 'all', 'unspecified'];
/** The model's wording ("Front Left", "front-left") -> a stored position. Anything the database does not allow ("left" alone, free text) becomes 'unspecified' rather than failing the step. */
export function normPosition(p: unknown): string {
  const v = String(p ?? '').toLowerCase().trim().replace(/[\s-]+/g, '_');
  return POSITIONS.includes(v) ? v : 'unspecified';
}
