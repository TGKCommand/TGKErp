// Step handlers. Each handler is idempotent: a retried or duplicated run re-uses stored rows (the ingest functions upsert), so a
// crash between "wrote data" and "reported completion" never leaves duplicates.
import type { ClaimedStep, Db, EngineConfig, Outcome, StepResult } from './types.ts';
import { StepError, StepDefer } from './types.ts';
import { alnum, basisFor, checkFindings, classifyFromPassage, headlightFields, passageAround, urlKey, UNKNOWN_COMPONENT_CAP, classify, confidenceFor, evidenceTypeFor, httpToStepError, numberInQuote, parseFindings, runWebSearch, URL_ONLY_CAP } from './anthropic.ts';
import type { Checked, SearchState } from './anthropic.ts';
import { isHeadlightText, tierCounts } from './anthropic.ts';
import { isMarketplace } from './marketplace.ts';
import { hasExactNumber, matchQuote } from './quotematch.ts';
import { assessSource } from './relevance.ts';
import { categoryFor, SYSTEM_PROMPT } from './categories.ts';
import type { VehicleQuery } from './categories.ts';
import { candidatePairs, compareParts } from './crossref.ts';
import type { PartView } from './crossref.ts';
import { similarity } from './competitor.ts';
import { fitmentField, priceField, partNumberEvidence, nameInQuote, identityProblem } from './competitorfields.ts';
import { evaluate } from './opportunity.ts';
import type { OppInputs } from './opportunity.ts';
import { isTgkOwned } from './exclusions.ts';
import { buildNotes, lookupPrompt, MAX_LOOKUPS, numberVariants } from './partlookup.ts';
import { assessApplicability } from './applicability.ts';
import type { Target } from './applicability.ts';
import type { PageResult } from './pagefetch.ts';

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
  plan, part_lookup: partLookup, oem_official: oemOfficial, oem_search: oemSearch, refresh_lookup: refreshLookup, competitor_search: competitorSearch, crossref, opportunity, report,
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
  const official = ctx.cfg.officialSearch !== false && officialDomains(inp.make).length > 0;
  const lookups = numbers.filter((n) => alnum(String(n)).length >= 5).slice(0, MAX_LOOKUPS).map((n) => ({ kind: 'part_lookup', optional: true, input: { number: String(n).slice(0, 40), vehicle: pickVehicle(inp) } }));
  return { outcome: 'completed', output: { vehicle_id: veh.id, vehicle_existing: veh.existing, reused_parts: reuse.length, stale_specs: stale },
           enqueue: [...lookups, ...(official ? [{ kind: 'oem_official', optional: true, input: { vehicle_id: veh.id, vehicle: pickVehicle(inp), numbers } }] : []), { kind: 'oem_search', input: { vehicle_id: veh.id, vehicle: pickVehicle(inp), numbers } }] };
}
const pickVehicle = (i: any): VehicleQuery => ({ make: i.make, model: i.model, chassis_code: i.chassis_code ?? null, year_from: i.year_from ?? null, year_to: i.year_to ?? null, suspension_system: i.suspension_system ?? null, region: i.region ?? null });

// ------------------------------------------------------------------------------------------------ search plumbing
/** Kept with the step so a rejection can be diagnosed later without paying to search again. */
const rawResponse = (text: string) => text.slice(0, 40_000);
async function search(ctx: Ctx, c: ClaimedStep, prompt: string, allowedDomains?: string[]): Promise<SearchState> {
  const resume: SearchState | null = c.step.input.resume ?? null;
  let out;
  try {
    out = await runWebSearch(ctx.cfg, { system: SYSTEM_PROMPT, prompt, resume, signal: ctx.signal, allowedDomains,
      beforeRound: async () => await call<boolean>(ctx.db, 'pi_rate_take', { bucket: 'anthropic', limit: ctx.cfg.rateLimitPerMinute, window_seconds: 60 }) });
  } catch (e) { throw httpToStepError(e); }
  if (!out.done) throw new StepDefer('web search paused; resuming where it stopped', 15, out.state);
  return out.state;
}

function fail(outcome: Outcome, message: string, retryAfter = 0): never { throw new StepError(message, { retryable: true, outcome, retryAfterSeconds: retryAfter }); }


// ------------------------------------------------------------------------------------------------ page verification
const MAX_PAGES_PER_STEP = 10;
const inaccessible = (url: string, reason: string): PageResult => ({ status: 'inaccessible', reason, http_status: null, final_url: url, title: null, text: '', retrieved_at: new Date().toISOString() });
/** Fetch each cited page once and decide, per finding, whether its quote is really on the page. Only `full_page` becomes `quote_verified`; everything else stays unverified. */
export async function verifyPages(ctx: Ctx, accepted: Checked[]) {
  const cache = new Map<string, PageResult>();
  for (const a of accepted) {
    const key = urlKey(a.sourceUrl);
    let page = cache.get(key);
    if (!page) {
      page = cache.size >= MAX_PAGES_PER_STEP ? inaccessible(a.sourceUrl, 'page budget for this step was used up; not fetched')
           : ctx.signal?.aborted ? inaccessible(a.sourceUrl, 'step time ran out; not fetched') : await ctx.cfg.pageFetch(a.sourceUrl, ctx.signal);
      cache.set(key, page);
    }
    a.page = page; a.basis = basisFor(a, page); a.mode = a.basis === 'full_page' && !isMarketplace(a.sourceUrl) ? 'quote_verified' : 'url_only';
  }
  const basisCounts: Record<string, number> = {}; for (const a of accepted) basisCounts[a.basis!] = (basisCounts[a.basis!] ?? 0) + 1;
  return { basisCounts, pages: [...cache.entries()].map(([k, p]) => ({ url: p.final_url, status: p.status, http_status: p.http_status, reason: p.reason, title: p.title })).slice(0, 20) };
}
/** What goes into evidence.extracted so every finding can be traced to the page, the retrieval time and the passage. */
function provenance(a: Checked, extra: Record<string, unknown> = {}) {
  return { basis: a.basis, page_title: a.page?.title ?? null, page_http_status: a.page?.http_status ?? null, fetch_reason: a.page?.reason ?? null, retrieved_at: a.page?.retrieved_at ?? null,
           passage: a.basis === 'full_page' && a.page ? passageAround(a.quote, a.page.text) : null,
           quote_problem: a.basis === 'page_mismatch' && a.page ? matchQuote(a.quote, a.page.text).reason : null, ...(isMarketplace(a.sourceUrl) ? { source_class: 'unverified_lead' } : {}), ...extra };
}
/** A marketplace listing is kept, with its link and quote, as unverified evidence. No part, fitment, specification, classification or price is created from it. */
async function keepLead(ctx: Ctx, projectId: string, a: Checked, claim: string) {
  const src = await call(ctx.db, 'pi_ingest_source', { url: a.sourceUrl, title: a.page?.title ?? undefined, source_type: 'other' });
  await call(ctx.db, 'pi_ingest_evidence', { source_id: src.id, project_id: projectId, evidence_type: 'ai_summary', claim: `unverified lead: ${claim}`.slice(0, 200), quote: a.quote,
    confidence: confidenceFor('url_only', 'ai_summary', null), extracted: { mode: 'url_only', component: 'unknown', ...provenance(a) } });
  return { url: a.sourceUrl, quote: a.quote.slice(0, 300), claim: claim.slice(0, 160) };
}
/** What the search tool returned, kept in the step output for diagnosis only. It is never stored as a source or as evidence. */
const discovered = (st: SearchState) => st.results.slice(0, 25).map((r) => ({ url: r.url.slice(0, 300), title: r.title.slice(0, 160) }));
const detail = (r: { finding: any; reason: string }[]) => r.slice(0, 40).map((x) => ({ reason: x.reason, source_url: x.finding?.source_url ?? null, part_number: x.finding?.part_number ?? null, name: x.finding?.name ?? null, quote: typeof x.finding?.quote === 'string' ? x.finding.quote.slice(0, 200) : null }));
const targetOf = (v: VehicleQuery | undefined): Target | null => v?.model ? { make: v.make, model: v.model, chassis_code: v.chassis_code ?? null, year_from: v.year_from ?? null, year_to: v.year_to ?? null } : null;

// ------------------------------------------------------------------------------------------------ OEM / part search
async function oemSearch(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const inp = c.step.input; const slug = await ctx.categorySlug(); const cfg = categoryFor(slug);
  const v: VehicleQuery = inp.vehicle;
  const st = await search(ctx, c, cfg.oemPrompt(v, inp.numbers ?? []));
  const res = await ingestPartFindings(ctx, c, st, { vehicleId: inp.vehicle_id, topic: 'oem_links', target: targetOf(v) });
  await call(ctx.db, 'pi_record_coverage', { vehicle_id: inp.vehicle_id, topic: 'oem_links', outcome: res.outcome, project_id: c.project.id });
  if (res.outcome === 'search_failed') fail('search_failed', 'the search did not run or returned an error: ' + st.errors.join(','));
  if (res.outcome === 'source_unavailable') fail('source_unavailable', 'the search service was unavailable: ' + st.errors.join(','), 120);
  return { outcome: res.outcome, output: { ...res.summary, model_response: res.raw },
           enqueue: [{ kind: 'competitor_search', optional: true, input: inp }, { kind: 'crossref', input: { vehicle_id: inp.vehicle_id, part_number_ids: res.partIds } },
                     { kind: 'opportunity', optional: true, input: { vehicle_id: inp.vehicle_id } }, { kind: 'report' }] };
}

/** Official sources first: a search restricted (by the search tool itself) to the maker of the vehicle and its official parts catalog. Restricting a search grants no trust: what a domain is
 *  worth still comes only from the trusted-domain table. A make that is not listed here gets no official step. If these sites give nothing, the general search still runs next. */
export const OFFICIAL_BY_MAKE: Record<string, string[]> = {
  audi: ['audi.com', 'audiusa.com', 'volkswagen.com'], volkswagen: ['volkswagen.com', 'vw.com'], vw: ['volkswagen.com', 'vw.com'], porsche: ['porsche.com'],
};
export const officialDomains = (make: string | null | undefined): string[] => OFFICIAL_BY_MAKE[String(make ?? '').trim().toLowerCase()] ?? [];
async function oemOfficial(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const inp = c.step.input; const slug = await ctx.categorySlug(); const cfg = categoryFor(slug); const v: VehicleQuery = inp.vehicle;
  const domains = officialDomains(v.make);
  const st = await search(ctx, c, cfg.oemPrompt(v, inp.numbers ?? []) + ' Use ONLY the official manufacturer and official parts-catalog sites you are allowed to search; if they do not state it, report nothing.', domains);
  const res = await ingestPartFindings(ctx, c, st, { vehicleId: inp.vehicle_id, topic: null, target: targetOf(v) });
  if (res.outcome === 'search_failed') fail('search_failed', 'the official-source search did not run or returned an error: ' + st.errors.join(','));
  if (res.outcome === 'source_unavailable') fail('source_unavailable', 'the search service was unavailable: ' + st.errors.join(','), 120);
  return { outcome: res.outcome, output: { ...res.summary, model_response: res.raw, official_only: true, domains } };
}

async function refreshLookup(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const numbers: string[] = c.step.input.numbers ?? [];
  const prompt = `Look up these part numbers and report their current specifications and any supersession: ${numbers.join(', ')}. For each report part_number, manufacturer, part_kind ("oem" or "aftermarket"), specs {length_mm, thread, end_fitting, rod_diameter_mm, hole_dia_mm, ball_stud_dia_mm, sensor_type} (only if stated in the quote), superseded_by (only if the page says so), source_url, quote. Return ONE json code block {"findings":[...]}. Never estimate; omit what you cannot find.`;
  const st = await search(ctx, c, prompt);
  const res = await ingestPartFindings(ctx, c, st, { vehicleId: null, topic: null });
  if (res.outcome === 'search_failed') fail('search_failed', 'refresh search failed: ' + st.errors.join(','));
  if (res.outcome === 'source_unavailable') fail('source_unavailable', 'search service unavailable', 120);
  return { outcome: res.outcome, output: { ...res.summary, model_response: res.raw } };
}

// ------------------------------------------------------------------------------------------------ one known part number
/** Research notes about ONE number the user supplied: what pages call it, where it is said to fit, what is stated about it. The notes live in the step output only.
 *  Nothing here creates or changes a part, classification, fitment, evidence or confidence record. */
async function partLookup(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const number: string = c.step.input.number; const v: VehicleQuery | undefined = c.step.input.vehicle;
  const st = await search(ctx, c, lookupPrompt(number, v));
  const parsed = parseFindings(st.text);
  if (parsed === null && st.results.length > 0) throw new StepError('the model did not return findings in the required json format. Response began: ' + st.text.slice(0, 1500), { retryable: true });
  const { accepted, rejected } = checkFindings(parsed ?? [], st);
  const pv = await verifyPages(ctx, accepted);
  const trusted = new Map<string, string | null>();
  for (const a of accepted) if (!trusted.has(a.domain)) trusted.set(a.domain, await call(ctx.db, 'pi_trusted_domain', { domain: a.domain }));
  const notes = buildNotes(number, accepted, st, trusted, targetOf(v));
  const outcome = classify({ searches: st.searches, resultCount: st.results.length, errors: st.errors, accepted: notes.findings.length, rejected: rejected.length + notes.rejected.length, conflicts: 0, unverified: notes.findings.filter((f) => !f.quote_on_page).length });
  if (outcome === 'search_failed') fail('search_failed', 'the part-number search did not run or returned an error: ' + st.errors.join(','));
  if (outcome === 'source_unavailable') fail('source_unavailable', 'the search service was unavailable: ' + st.errors.join(','), 120);
  return { outcome, output: { outcome, number, searched_as: numberVariants(number), searches: st.searches, results: st.results.length, lookup: notes.findings,
    not_established: notes.notEstablished, rejected_detail: [...detail(rejected), ...notes.rejected], pages_checked: pv.pages, evidence_basis: pv.basisCounts, discovered_urls: discovered(st), model_response: rawResponse(st.text) } };
}

async function ingestPartFindings(ctx: Ctx, c: ClaimedStep, st: SearchState, o: { vehicleId: string | null; topic: string | null; target?: Target | null }) {
  const cfg = categoryFor(await ctx.categorySlug());
  const parsed = parseFindings(st.text);
  if (parsed === null && st.results.length > 0) throw new StepError('the model did not return findings in the required json format. Response began: ' + st.text.slice(0, 1500), { retryable: true });
  const { accepted, rejected } = checkFindings(parsed ?? [], st);
  const pv = await verifyPages(ctx, accepted);
  const appl = { confirmed: 0, family_only: 0, ambiguous: 0 };
  const log = (reason: string, f: any) => rejected.push({ finding: f, reason });
  let conflicts = 0, unverified = 0, ingested = 0, droppedSpecs = 0, sensorWithLink = 0, unknownComponent = 0, preserved = 0, withheld = 0; const keptBasis: { basis?: string | null }[] = []; const partIds: string[] = []; const leads: unknown[] = [];
  for (const a of accepted) {
    const f = a.finding;
    if (cfg.functionField && !cfg.functionField.allowed.includes(String(f[cfg.functionField.field]))) { log(`wrong function "${f[cfg.functionField.field]}" - only ${cfg.functionField.allowed.join('/')} accepted`, f); continue; }
    const title = st.results.find((r) => r.url === a.sourceUrl)?.title ?? '';
    const lamp = cfg.functionField ? [...headlightFields(st, a.sourceUrl, a.quote), ...(isHeadlightText(a.page?.title) ? ['fetched page title'] : [])] : [];
    if (lamp.length) { log(`headlight / lighting leveling page (${lamp.join(', ')}), not a ride-height link`, f); continue; }
    // component class: required for the lowering-link category. sensor_only is rejected; unknown stays unverified.
    let component: string | null = null;
    if (cfg.functionField) {
      const cc = classifyFromPassage(f.component, a.quote, a.basis!);   // the quoted passage alone decides; titles and URLs are only used to reject lighting pages
      if (cc.component === 'sensor_only') { log(`sensor only - not a lowering-link application (${cc.note})`, f); continue; }
      component = cc.component;
      if (component === 'sensor_with_link') sensorWithLink++;
      if (component === 'unknown') unknownComponent++;
    }
    if (cfg.functionField) {
      const rel = assessSource({ url: a.sourceUrl, title: a.page?.title ?? title }, a.quote, o.target ?? null);
      if (!rel.ok) { log(`irrelevant source: ${rel.reason}`, f); continue; }
    }
    const number = String(f.part_number ?? '').trim();
    if (alnum(number).length < 5 || !hasExactNumber(a.quote, number)) { log('part number is missing or not present in the quote', f); continue; }
    if (isMarketplace(a.sourceUrl)) { leads.push(await keepLead(ctx, c.project.id, a, number)); continue; }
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
    const fit = o.target ? assessApplicability(a.page?.text, number, o.target, { fullPage: a.basis === 'full_page' }) : null;
    if (fit) appl[fit.level]++;
    const claim = `${number}${f.position ? ' (' + String(f.position) + ')' : ''}: ` + (specs.length ? specs.map((s) => `${s.key}=${s.num ?? s.text}`).join(', ') : 'listed in source');
    const ev = await call(ctx.db, 'pi_ingest_evidence', { source_id: src.id, project_id: c.project.id, evidence_type: etype, claim, quote: a.quote, confidence: conf, extracted: { specs, position: f.position ?? null, mode: a.mode, component, ...provenance(a, fit ? { applicability: fit.level, applicability_reason: fit.reason, applicability_passage: fit.passage } : {}) } });
    const supersede = a.mode === 'quote_verified' && f.superseded_by && alnum(a.quote).includes(alnum(String(f.superseded_by)));
    const part = await call(ctx.db, 'pi_ingest_part', { number, kind: f.part_kind, manufacturer: f.manufacturer ?? null, manufacturer_kind: f.part_kind, project_id: c.project.id,
                                                       ...(supersede ? { superseded_by_number: f.superseded_by, supersession_evidence_id: ev.id } : {}) });
    if (part.supersession_conflict) conflicts++;
    if (!isUnknown) partIds.push(part.id);                         // unknown parts are not cross-referenced
    keptBasis.push({ basis: a.basis });
    if (o.vehicleId) { const vpr = await call(ctx.db, 'pi_ingest_vehicle_part', { vehicle_id: o.vehicleId, part_number_id: part.id, position: normPosition(f.position), evidence_id: ev.id, component, applicability: fit?.level ?? 'ambiguous' }); if (vpr?.preserved_classification) preserved++; if (vpr?.promotion_withheld) withheld++; }
    for (const s of specs) {
      const r = await call(ctx.db, 'pi_ingest_spec', { part_number_id: part.id, spec_key: s.key, value_num: s.num, value_text: s.text, unit: s.unit, evidence_id: ev.id, project_id: c.project.id });
      if (r.conflict) conflicts++;
    }
    if (a.mode === 'url_only' || isUnknown) unverified++;
    ingested++;
  }
  const outcome = classify({ searches: st.searches, resultCount: st.results.length, errors: st.errors, accepted: ingested, rejected: rejected.length, conflicts, unverified });
  const summary = { outcome, unverified_leads: leads, discovered_urls: discovered(st), searches: st.searches, results: st.results.length, search_errors: st.errors, accepted: ingested, rejected: rejected.map((r) => r.reason), rejected_detail: detail(rejected), evidence_basis: pv.basisCounts, pages_checked: pv.pages, applicability: appl, dropped_specs: droppedSpecs, conflicts, unverified, sensor_with_link: sensorWithLink, unknown_component: unknownComponent, preserved_classification: preserved, promotion_withheld: withheld, evidence_tiers: tierCounts(keptBasis, st.results.length), url_only_confidence_cap: URL_ONLY_CAP };
  return { outcome, raw: rawResponse(st.text), summary, partIds: [...new Set(partIds)].slice(0, 40) };
}
const sourceType = (etype: string, kind: unknown) => etype === 'manufacturer' ? 'manufacturer' : etype === 'oem_doc' ? 'oem_doc' : ['retailer', 'forum', 'spec_database'].includes(String(kind)) ? String(kind) : 'other';

// ------------------------------------------------------------------------------------------------ competitors
async function competitorSearch(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const inp = c.step.input; const cfg = categoryFor(await ctx.categorySlug());
  const st = await search(ctx, c, cfg.competitorPrompt(inp.vehicle));
  const parsed = parseFindings(st.text);
  const noStructure = parsed === null && st.results.length > 0;          // searched, but no usable json: never read as "no competitors"
  // The product quotation is the finding's quote; fitment and price carry their own quotations.
  const { accepted, rejected } = checkFindings((parsed ?? []).map((f) => ({ ...f, quote: f?.identity_quote ?? f?.quote })), st);
  const pv = await verifyPages(ctx, accepted);
  const target = targetOf(inp.vehicle); const fields: unknown[] = [];
  const ids: { id: string; dims: Record<string, any> }[] = []; let unverified = 0, droppedPrices = 0, ingested = 0, priceChanges = 0, excludedTgk = 0, linked = 0, preservedC = 0; const tierRows: { basis?: string | null }[] = []; const leads: unknown[] = [];
  const classes: Record<string, number> = { link_rod: 0, sensor_with_link: 0, unknown: 0 };
  for (const a of accepted) {
    const f = a.finding; const verified = a.basis === 'full_page';
    if (cfg.functionField && f.link_function && f.link_function !== 'ride_height_sensor') { rejected.push({ finding: f, reason: 'not a ride-height sensor link' }); continue; }
    if (isTgkOwned({ name: f.name, manufacturer: f.manufacturer, part_number: f.part_number, url: f.source_url, sourceUrl: a.sourceUrl })) { rejected.push({ finding: f, reason: 'TGK-owned product or storefront - not a competitor' }); excludedTgk++; continue; }
    let component: string | null = null;
    if (cfg.functionField) {
      const lamp = [...headlightFields(st, a.sourceUrl, a.quote), ...(isHeadlightText(a.page?.title) ? ['fetched page title'] : [])];
      if (lamp.length) { rejected.push({ finding: f, reason: `headlight / lighting leveling product (${lamp.join(', ')}), not a ride-height link` }); continue; }
      const cc = classifyFromPassage(f.component, a.quote, a.basis!);
      if (cc.component === 'sensor_only') { rejected.push({ finding: f, reason: `sensor only, not a lowering link (${cc.note})` }); continue; }
      component = cc.component; classes[component] = (classes[component] ?? 0) + 1;
    }
    if (!f.name) { rejected.push({ finding: f, reason: 'no product name' }); continue; }
    if (isMarketplace(a.sourceUrl)) { leads.push(await keepLead(ctx, c.project.id, a, `marketplace listing: ${f.name}`)); continue; }
    if (cfg.functionField) {
      const rel = assessSource({ url: a.sourceUrl, title: a.page?.title ?? null }, a.quote, target);
      if (!rel.ok) { rejected.push({ finding: f, reason: `irrelevant source: ${rel.reason}` }); continue; }
    }
    const pageText0 = a.page?.status === 'full_page' ? a.page.text : null;
    const pn = partNumberEvidence(f.part_number, a.quote, pageText0);
    if (!pn.ok) { rejected.push({ finding: f, reason: pn.reason! }); continue; }
    if (pageText0 != null && /lift kit|related or recommended/.test(identityProblem(String(f.name), a.quote, a.page?.title ?? null, pageText0) ?? '')) {
      rejected.push({ finding: f, reason: identityProblem(String(f.name), a.quote, a.page?.title ?? null, pageText0)! }); continue;
    }
    // Only a verified genuine link counts as a competitor. A sensor assembly, or a product whose class cannot be proven, is recorded for traceability but is restricted: no price, no dimensions, no fitment link.
    const genuine = component === 'link_rod' || !cfg.functionField;
    const trusted: string | null = await call(ctx.db, 'pi_trusted_domain', { domain: a.domain });
    const etype = evidenceTypeFor(a.mode, trusted, 'retailer');
    const pageText = a.page?.status === 'full_page' ? a.page.text : null;
    const idBad = verified ? identityProblem(String(f.name), a.quote, a.page?.title ?? null, pageText as string) : pageText == null ? 'the page was not read' : matchQuote(a.quote, pageText).reason;
    const identity = { status: verified && !idBad ? 'verified' : 'rejected', quote: a.quote.slice(0, 500), part_number: verified ? f.part_number ?? null : null, part_number_quote: verified ? pn.quote : null,
      reason: idBad,
      manufacturer: f.manufacturer && nameInQuote(String(f.manufacturer), `${a.quote} ${a.page?.title ?? ''} ${a.domain}`) ? String(f.manufacturer) : null, seller: a.domain, url: a.sourceUrl };
    const known = identity.status === 'verified';
    const fitment = fitmentField(f.fitment_quote, pageText, a.quote, f.part_number ?? null, target);
    const priced = priceField(f.price, f.currency, f.price_quote, pageText, a.quote, f.part_number ?? null, a.sourceUrl, a.page?.retrieved_at ?? null);
    // Fitment is confirmed only if the existing page rule AND the fitment quotation both say so.
    const byPage = target && genuine ? assessApplicability(pageText, f.part_number ?? null, target, { fullPage: verified }) : null;
    const fit = byPage && byPage.level === 'confirmed' && !(fitment.status === 'verified' && fitment.level === 'confirmed')
      ? { level: 'family_only' as const, reason: 'the page names the vehicle near the part number, but no verified fitment quotation confirms it', passage: byPage.passage } : byPage;
    const src = await call(ctx.db, 'pi_ingest_source', { url: a.sourceUrl, title: a.page?.title ?? undefined, http_status: a.page?.http_status ?? undefined, source_type: sourceType(etype, 'retailer') });
    const conf = Math.min(confidenceFor(a.mode, etype, f.confidence), genuine ? 100 : UNKNOWN_COMPONENT_CAP);
    // the page this finding was read from, recorded before the evidence that cites it
    const fetched = verified && pageText ? await call(ctx.db, 'pi_record_fetch', { step_id: c.step.id, url: a.sourceUrl, http_status: a.page?.http_status, page_text: pageText }) : null;
    const ev = await call(ctx.db, 'pi_ingest_evidence', { source_id: src.id, project_id: c.project.id, evidence_type: etype, claim: `competitor listing: ${f.name}`, quote: a.quote, confidence: conf,
      extracted: { mode: a.mode, component, ...(fetched ? { fetch_id: fetched.id } : {}), fields: { identity, fitment, price: priced }, ...provenance(a, fit ? { applicability: fit.level, applicability_reason: fit.reason, applicability_passage: fit.passage } : { applicability: 'ambiguous', applicability_reason: 'not a verified lowering link, so fitment is not assessed' }) } });
    const price = known && genuine && priced.status === 'verified' ? priced.amount : null;
    fields.push({ url: a.sourceUrl, name: String(f.name), component, identity, fitment, price: priced, price_stored: price != null });
    if (f.price != null && price == null) droppedPrices++;
    const dims: Record<string, any> = {};
    if (verified && genuine) for (const [k, val] of Object.entries(f.dimensions ?? {})) { if (typeof val === 'number' && numberInQuote(val, a.quote)) dims[k] = val; else if (typeof val === 'string' && alnum(a.quote).includes(alnum(val))) dims[k] = val; }
    const comp = await call(ctx.db, 'pi_ingest_competitor', { name: String(f.name), manufacturer: f.manufacturer ?? null, part_number: f.part_number ?? null, url: a.sourceUrl, price, currency: price != null ? priced.currency : null,
      claimed_fitment: known && genuine && fitment.status === 'verified' ? fitment.quote : null, adjustability: verified && genuine ? f.adjustability ?? null : null, materials: verified && genuine ? f.materials ?? null : null, dimensions: dims,
      source_id: src.id, project_id: c.project.id, job_id: c.job.id, component: known || component == null ? component : 'unknown', applicability: fit?.level ?? 'ambiguous', evidence_id: ev.id, basis: a.basis,
      vehicle_ids: known && genuine && fit?.level === 'confirmed' ? [inp.vehicle_id] : [] });
    if (comp.held) {   // possibly a protected record under another listing: nothing was saved, an administrator decides
      rejected.push({ finding: f, reason: 'held for review: may be a protected product' }); continue;
    }
    if (known && genuine && fit?.level === 'confirmed') linked++;
    if (comp.price_changed) priceChanges++;
    if (comp.preserved_classification) preservedC++;
    tierRows.push({ basis: a.basis });
    if (genuine) ids.push({ id: comp.id, dims });
    ingested++; if (!verified || !genuine) unverified++;
  }
  for (let i = 0; i < ids.length; i++) for (let j = i + 1; j < ids.length; j++) {
    const s = similarity(ids[i], ids[j]);
    if (s.similar) await call(ctx.db, 'pi_ingest_competitor_link', { a_id: ids[i].id, b_id: ids[j].id, relation: 'appears_similar', basis: s.basis });
  }
  const outcome: Outcome = noStructure ? 'unverified' : classify({ searches: st.searches, resultCount: st.results.length, errors: st.errors, accepted: ingested, rejected: rejected.length, conflicts: 0, unverified });
  await call(ctx.db, 'pi_record_coverage', { vehicle_id: inp.vehicle_id, topic: 'competitors', outcome, project_id: c.project.id });
  if (outcome === 'search_failed') fail('search_failed', 'competitor search failed: ' + st.errors.join(','));
  if (outcome === 'source_unavailable') fail('source_unavailable', 'search service unavailable', 120);
  return { outcome, output: { outcome, fields, unverified_leads: leads, discovered_urls: discovered(st), competitors: ingested, linked_to_target: linked, components: classes, preserved_classification: preservedC, evidence_tiers: tierCounts(tierRows, st.results.length), evidence_basis: pv.basisCounts, pages_checked: pv.pages, excluded_tgk: excludedTgk, price_changes: priceChanges, dropped_prices: droppedPrices, rejected: rejected.map((r) => r.reason), rejected_detail: detail(rejected), search_errors: st.errors, model_response: rawResponse(st.text) } };
}

// ------------------------------------------------------------------------------------------------ cross-reference
async function crossref(ctx: Ctx, c: ClaimedStep): Promise<StepResult> {
  const cfg = categoryFor(await ctx.categorySlug());
  const mine: string[] = c.step.input.part_number_ids ?? [];
  // Parts stored for this vehicle but not classified/applicable are NOT "no parts found".
  let vehicleParts = 0; const vid: string | null = c.step.input.vehicle_id ?? null;
  if (vid) { const vi: OppInputs = await call(ctx.db, 'pi_opportunity_inputs', { vehicle_id: vid }); const vps = vi.vehicle_parts.filter((x) => x.vehicle_id === vid); vehicleParts = vps.length;
    for (const x of vps) if (x.component && x.component !== 'unknown' && !mine.includes(x.part_number_id)) mine.push(x.part_number_id); }
  if (!mine.length) return vehicleParts > 0
    ? { outcome: 'no_results', output: { note: 'No classified, applicable parts available for cross-reference.', stored_parts: vehicleParts, classified_parts: 0 } }
    : { outcome: 'no_results', output: { note: 'no parts were found to cross-reference', stored_parts: 0 } };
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
  // Scoped to the target vehicle of THIS project: another project's vehicles, parts and competitors are never read. Without a target vehicle nothing can be scored.
  const vid: string | null = c.step.input?.vehicle_id ?? null;
  if (!vid) return { outcome: 'unverified', output: { requirements: null, groups: 0, stored_opportunities: 0, scores_generated: 0, withheld_groups: 0, blocked: [], global_missing: ['no target vehicle for this project'], note: 'opportunity step has no vehicle_id; nothing scored' } };
  const inputs: OppInputs = await call(ctx.db, 'pi_opportunity_inputs', { vehicle_id: vid });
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
