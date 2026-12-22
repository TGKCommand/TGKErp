// Exact part-number research: query variants, source tiering and the plain-language "what is still not established" list. Pure functions; no I/O.
// A source tier is a LABEL for the reader. It never verifies anything and never changes confidence.
import { isMarketplace } from './marketplace.ts';
import { hasExactNumber, matchQuote } from './quotematch.ts';
import { alnum, headlightFields, isHeadlightText, numberInQuote } from './anthropic.ts';
import type { Checked, SearchState } from './anthropic.ts';
import type { VehicleQuery } from './categories.ts';
import { assessApplicability } from './applicability.ts';
import type { Target } from './applicability.ts';
import { isTgkOwned } from './exclusions.ts';

export const MAX_LOOKUPS = 4;          // each lookup is a paid search

/** The spellings catalogs use for one number: as typed, compact, and for VW Group numbers the spaced catalog form (4H0941285G -> 4H0 941 285 G). */
export function numberVariants(n: string): string[] {
  const compact = n.replace(/[^A-Za-z0-9]/g, '').toUpperCase(); const out = [n.trim(), compact];
  const vag = /^([0-9A-Z]{2}[0-9])(\d{3})(\d{3})([A-Z]{0,2})$/.exec(compact);
  if (vag) out.push([vag[1], vag[2], vag[3], vag[4]].filter(Boolean).join(' '));
  const porsche = /^(\d{3})(\d{3})(\d{3})(\d{2})$/.exec(compact);
  if (porsche) out.push(porsche.slice(1).join(' '));
  return [...new Set(out.filter(Boolean))];
}

export function lookupPrompt(number: string, v: VehicleQuery | undefined): string {
  return `Identify ONE automotive part number: ${numberVariants(number).map((x) => `"${x}"`).join(' / ')}. Search the exact number in each spelling. ` +
    (v ? `The user believes it may relate to a ${v.make} ${v.model}${v.chassis_code ? ' ' + v.chassis_code : ''}, but do not assume that: report what pages say. ` : '') +
    'For each page that prints this number report: part_number (as printed), designation (what the page calls the part), applications (vehicles the page itself lists), dimensions {length_mm, thread, rod_diameter_mm} (only if stated), related_numbers (supersessions or cross-references the page states), source_url, quote. ' +
    'Return ONE json code block {"findings":[...]}. "quote" must be exact words from that page containing the part number and, where possible, what the part is. Never estimate or fill gaps; omit what you cannot find.';
}

export type Tier = 'official_oem' | 'authorized_distributor' | 'independent_catalog' | 'aftermarket_maker' | 'search_lead';
/** Dealer-run genuine-parts storefronts. A label only. */
const DEALER_RE = /(^|\.)(parts\.[a-z]*(audi|porsche|vw|volkswagen)[a-z-]*\.com|parts\.vw\.com|porsche\.oempartsonline\.com|audi\.oempartsonline\.com|vw\.oempartsonline\.com)$/i;
const MAKER_RE = /(^|\.)(034motorsport|ctsturbo|racingline|performancebyie|meganracing)\.com$/i;
export function sourceTier(domain: string, trusted: string | null, quoteOnPage: boolean): Tier {
  if (isMarketplace(domain)) return 'search_lead';
  if (!quoteOnPage) return 'search_lead';
  if (trusted === 'manufacturer' || trusted === 'oem_doc') return 'official_oem';
  if (trusted === 'oem_catalog' || DEALER_RE.test(domain)) return 'authorized_distributor';
  if (MAKER_RE.test(domain)) return 'aftermarket_maker';
  return 'independent_catalog';
}

export interface Note {
  url: string; domain: string; tier: Tier; quote: string; quote_on_page: boolean; designation: string | null; about: 'headlight_leveling' | null;
  page_status: 'read' | 'inaccessible'; quote_problem: string | null;
  applications: string[]; dimensions: Record<string, string | number>; related_numbers: string[]; fit: string; fit_reason: string;
}
/** Why nothing is confirmed, saying which of the different things happened. */
export function sourceStatus(findings: { url: string; quote_on_page: boolean; page_status: string }[]): string[] {
  const n = (f: (x: (typeof findings)[number]) => boolean) => findings.filter(f).length;
  const market = n((x) => isMarketplace(x.url) && x.page_status === 'read'), shut = n((x) => x.page_status !== 'read'), missing = n((x) => !isMarketplace(x.url) && x.page_status === 'read' && !x.quote_on_page);
  const out = ['Nothing below is confirmed: these are leads only.'];
  if (market) out.push(`Page accessible - marketplace source, retained as unverified lead (${market}).`);
  if (shut) out.push(`Page not accessible (${shut}).`);
  if (missing) out.push(`Page read, but the quotation was rejected: it is not on the page (${missing}).`);
  return out;
}
export function buildNotes(number: string, accepted: Checked[], st: SearchState, trusted: Map<string, string | null>, target: Target | null) {
  const findings: Note[] = []; const rejected: { reason: string; source_url: string | null; part_number: string | null; name: string | null; quote: string | null }[] = [];
  for (const a of accepted) {
    const f = a.finding;
    const no = (reason: string) => rejected.push({ reason, source_url: a.sourceUrl, part_number: number, name: null, quote: a.quote.slice(0, 200) });
    if (!hasExactNumber(a.quote, number)) { no('the quote does not contain this part number'); continue; }
    if (isTgkOwned({ url: a.sourceUrl, sourceUrl: a.sourceUrl })) { no('TGK-owned storefront - not an independent source'); continue; }
    if (findings.some((x) => x.url === a.sourceUrl)) continue;
    const onPage = a.basis === 'full_page';
    const usable = onPage && !isMarketplace(a.sourceUrl);   // a seller's listing supplies no dimension, application or fit
    const inQuote = (s: unknown) => typeof s === 'string' && alnum(s).length >= 2 && alnum(a.quote).includes(alnum(s));
    const dimensions: Record<string, string | number> = {};
    if (usable) for (const [k, val] of Object.entries(f.dimensions ?? {})) {
      if (typeof val === 'number' ? numberInQuote(val, a.quote) : inQuote(val)) dimensions[k] = val as string | number;
    }
    const lamp = headlightFields(st, a.sourceUrl, a.quote).length > 0 || isHeadlightText(a.page?.title);
    const fit = target ? assessApplicability(a.page?.text, number, target, { fullPage: usable }) : { level: 'ambiguous', reason: 'no target vehicle' };
    findings.push({ url: a.sourceUrl, domain: a.domain, tier: sourceTier(a.domain, trusted.get(a.domain) ?? null, onPage), quote: a.quote.slice(0, 400), quote_on_page: onPage,
      designation: inQuote(f.designation) ? String(f.designation).slice(0, 120) : null, about: lamp ? 'headlight_leveling' : null,
      applications: usable ? (Array.isArray(f.applications) ? f.applications : []).filter((x: unknown) => typeof x === 'string').slice(0, 8) : [],
      dimensions, related_numbers: (Array.isArray(f.related_numbers) ? f.related_numbers : []).filter(inQuote).map(String).slice(0, 8), fit: fit.level, fit_reason: fit.reason,
      page_status: a.page?.status === 'full_page' ? 'read' : 'inaccessible', quote_problem: onPage ? null : a.page?.status === 'full_page' ? matchQuote(a.quote, a.page.text).reason : a.page?.reason ?? null });
  }
  const notEstablished: string[] = [];
  const read = findings.filter((x) => x.quote_on_page && !isMarketplace(x.url));
  if (!findings.length) notEstablished.push('No page quoting this exact number was found.');
  else if (!read.length) notEstablished.push(...sourceStatus(findings));
  if (!read.some((x) => x.tier === 'official_oem')) notEstablished.push('No official manufacturer page confirmed this number.');
  if (!read.some((x) => x.designation)) notEstablished.push('What the part is called was not confirmed on a page that was read.');
  if (!read.some((x) => Object.keys(x.dimensions).length)) notEstablished.push('No page that was read states any dimension.');
  if (target && !read.some((x) => x.fit === 'confirmed')) notEstablished.push(`Fit for ${target.make ?? ''} ${target.model}${target.chassis_code ? ' ' + target.chassis_code : ''} is not established.`.replace(/\s+/g, ' '));
  if (findings.some((x) => x.about === 'headlight_leveling')) notEstablished.push('At least one source describes a headlight leveling part; check which system this number belongs to.');
  return { findings: findings.slice(0, 12), rejected, notEstablished };
}
