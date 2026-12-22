// A competitor listing makes three separate claims: what the product is, what it fits and what it costs. Each needs its own quotation that is on
// the fetched page, and none of them establishes another. Quotations may come from different sections of the same page; they are never joined.
import { matchQuote, NEGATION_RE, OTHER_SECTION_RE, partNumberLike, hasExactNumber } from './quotematch.ts';
import { priceFromQuote } from './competitor.ts';
import { assessApplicability } from './applicability.ts';
import type { Applicability, Target } from './applicability.ts';
import { targetTokens } from './relevance.ts';

const BEFORE = 700, AFTER = 5000;   // how far from the product's own wording a price may sit
export type FieldStatus = 'verified' | 'rejected' | 'not_reported';
export interface IdentityField { status: FieldStatus; quote: string | null; reason: string | null; part_number: string | null; manufacturer: string | null; seller: string; url: string }
export interface FitmentField { status: FieldStatus; quote: string | null; reason: string | null; level: Applicability | null }
export interface PriceField { status: FieldStatus; quote: string | null; reason: string | null; amount: number | null; currency: string | null; url: string; collected_at: string | null }

const words = (s: string) => s.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];
/** Most of the reported name must be the page's own words. */
export function nameInQuote(name: string, quote: string): boolean {
  const q = new Set(words(quote)); const n = words(name); return n.length > 0 && n.filter((w) => q.has(w)).length / n.length >= 0.6;
}
const LIFT = /\blift(ing)?\s+(links?|linkages?|kit)\b/i, LOWER = /\b(lower(s|ing)?|drop)\b/i;
/** A lift kit is not a lowering link, and a product listed under "related products" is not what the page sells. */
export function identityProblem(name: string, quote: string, pageTitle: string | null, page: string): string | null {
  if (!nameInQuote(name, quote)) return 'the quotation does not name this product';
  if ([quote, pageTitle ?? ''].some((t) => LIFT.test(t) && !LOWER.test(t))) return 'the page sells a lift kit, not a lowering link';
  const m = matchQuote(quote, page); const head = OTHER_SECTION_RE.exec(page);
  if (m.ok && head && m.start > head.index && !(pageTitle && nameInQuote(name, pageTitle))) return 'the product sits in a related or recommended products section';
  return null;
}

/** Where a quotation appears. A product name is often printed in the page title, the menu trail and the heading; any of them may be the anchor. */
function occurrences(quote: string, page: string, minChars = 12): { start: number; end: number }[] {
  const out: { start: number; end: number }[] = [];
  for (let at = 0; out.length < 12;) {
    const m = matchQuote(quote, page.slice(at), minChars); if (!m.ok) break;
    out.push({ start: at + m.start, end: at + m.end }); at += m.end;
  }
  return out;
}
/** Is the passage at `b` part of the product quoted at one of `ids`? Returns why not, or null. */
function linkProblem(page: string, ids: { start: number; end: number }[], b: { start: number; end: number }, own: string, near: boolean): string | null {
  let why = 'the product itself was not confirmed on the page';
  for (const id of ids) {
    if (near && (b.start < id.start - BEFORE || b.start > id.end + AFTER)) { why = 'it is too far from the product on the page'; continue; }
    const other = otherProduct(page, id, b, own);
    if (!other) return null;
    why = other;
  }
  return why;
}

const LABEL = String.raw`(?:sku|mpn|part\s*(?:number|no\.?|#)|product\s*code|item\s*(?:number|no\.?|#)|mfr\.?\s*(?:part\s*)?(?:number|no\.?|#))`;
const body = (n: string) => [...n.replace(/[^a-z0-9]/gi, '')].join('[ .\\-]?');
export interface PartNumberEvidence { ok: boolean; quote: string | null; reason: string | null }
/** The exact number, suffix included: in the product quotation, or in a labelled "SKU / Part number" passage of the same product. */
export function partNumberEvidence(partNumber: unknown, identityQuote: string, page: string | null): PartNumberEvidence {
  if (!partNumber) return { ok: true, quote: null, reason: null };
  const pn = String(partNumber).trim();
  const no = { ok: false, quote: null, reason: `part number ${pn} is not supported by the product title or a labelled part-number passage for this product` };
  const exact = (text: string) => hasExactNumber(text, pn) && !new RegExp(`${body(pn)}[-./][A-Za-z0-9]`, 'i').test(text);
  if (exact(identityQuote)) return { ok: true, quote: identityQuote, reason: null };
  if (page == null || pn.replace(/[^a-z0-9]/gi, '').length < 5) return no;
  const ids = occurrences(identityQuote, page);
  for (const m of page.matchAll(new RegExp(`(?<![A-Za-z])${LABEL}\\s*[:#|]?\\s*${body(pn)}(?![A-Za-z0-9])(?![-./][A-Za-z0-9])`, 'gi'))) {
    // "OEM part number" / "replaces" name the car maker's part, not the seller's product
    if (/\b(oem|replaces?|original|supersedes?|fits)\b[^|.]{0,20}$/i.test(page.slice(Math.max(0, m.index! - 30), m.index!))) continue;
    if (!hasExactNumber(page.slice(m.index!, m.index! + m[0].length + 3), pn)) continue;
    // only the FIRST labelled number after the product counts: a later one belongs to something else
    const earlier = new RegExp(`(?<![A-Za-z])${LABEL}\\s*[:#|]?\\s*[A-Za-z0-9.\\-]*\\d`, 'i');
    if (!ids.some((id) => id.start <= m.index! && !earlier.test(page.slice(id.end, m.index!)))) continue;
    const own = ids.filter((id) => id.start <= m.index! && !earlier.test(page.slice(id.end, m.index!)));
    if (!linkProblem(page, own, { start: m.index!, end: m.index! + m[0].length }, `${identityQuote} ${pn} ${m[0]}`, true)) return { ok: true, quote: m[0], reason: null };
  }
  return no;
}

/** The other quotation must belong to the same product: no related-products section and no other part number in between. */
function otherProduct(page: string, a: { start: number; end: number }, b: { start: number; end: number }, own: string): string | null {
  const between = a.end <= b.start ? page.slice(a.end, b.start) : page.slice(b.end, Math.max(b.end, a.start));
  if (OTHER_SECTION_RE.test(between) || OTHER_SECTION_RE.test(page.slice(0, b.start).slice(-80))) return 'it sits in a related or recommended products section';
  const mine = new Set(words(own));
  if (words(between).some((w) => partNumberLike(w) && !mine.has(w))) return 'another part number sits between it and the product';
  return null;
}

export function fitmentField(quote: unknown, page: string | null, identityQuote: string, partNumber: string | null, target: Target | null): FitmentField {
  const out = (status: FieldStatus, reason: string | null, level: Applicability | null = null): FitmentField => ({ status, quote: typeof quote === 'string' ? quote.slice(0, 500) : null, reason, level });
  if (typeof quote !== 'string' || !quote.trim()) return out('not_reported', 'no vehicle application was quoted');
  if (page == null) return out('rejected', 'the page was not read, so the quotation cannot be checked');
  const m = matchQuote(quote, page); if (!m.ok) return out('rejected', m.reason);
  if (NEGATION_RE.test(quote) || NEGATION_RE.test(page.slice(Math.max(0, m.start - 40), m.start))) return out('rejected', 'the wording excludes a vehicle, so it cannot be read as fitment');
  const other = linkProblem(page, occurrences(identityQuote, page), m, `${identityQuote} ${partNumber ?? ''}`, false);
  if (other) return out('rejected', other);
  if (!target?.model) return out('verified', null);
  const q = new Set(words(quote));
  if (![...targetTokens(target)].some((t) => q.has(t))) return out('rejected', `the quotation does not name the ${target.model}`);
  const a = assessApplicability(quote, partNumber, target, { fullPage: true, wholeText: true });
  return out('verified', null, a.level);
}

const AMOUNT = /(?:us\$|ca\$|au\$|c\$|a\$|\$|€|£|\b(?:usd|cad|aud|gbp|eur)\b)\s?(\d+(?:\.\d{1,2})?)|(?<![\d.])(\d+\.\d{2})(?![\d.])/gi;
const CODES: [RegExp, string][] = [[/£|\bgbp\b/i, 'GBP'], [/€|\beur\b/i, 'EUR'], [/us\$|\busd\b/i, 'USD'], [/ca\$|(?<![a-z])c\$|\bcad\b/i, 'CAD'], [/au\$|(?<![a-z])a\$|\baud\b/i, 'AUD']];
/** The currency as printed next to the amount on the page. A bare "$" does not say which dollar, so it proves nothing. */
export function currencyOnPage(segment: string, amount: number): string | null {
  const s = segment.replace(/(\d),(?=\d{3})/g, '$1');
  for (const f of [amount.toFixed(2), String(amount)]) {
    const m = new RegExp(`(^|[^0-9.])(${f.replace('.', '\\.')})(?![0-9]|\\.[0-9])`).exec(s); if (!m) continue;
    const at = m.index + m[1].length, near = s.slice(Math.max(0, at - 5), at) + ' ' + s.slice(at + f.length, at + f.length + 5);
    const hit = CODES.filter(([re]) => re.test(near)).map(([, c]) => c);
    return hit.length === 1 ? hit[0] : null;   // nothing beside the amount: see pageCurrency
  }
  return null;
}

/** A bare "$" counts only when the same page names exactly one dollar currency somewhere; several, or none, proves nothing. */
export function pageDollar(page: string): string | null {
  const hit = ['USD', 'CAD', 'AUD', 'NZD'].filter((c) => new RegExp(`(?<![A-Za-z])${c}(?![A-Za-z])`).test(page));
  return hit.length === 1 ? hit[0] : null;
}

export function priceField(price: unknown, claimedCurrency: unknown, quote: unknown, page: string | null, identityQuote: string, partNumber: string | null, url: string, collected: string | null): PriceField {
  const q = typeof quote === 'string' ? quote.trim() : '';
  const out = (status: FieldStatus, reason: string | null, amount: number | null = null, currency: string | null = null): PriceField => ({ status, quote: q.slice(0, 300) || null, reason, amount, currency, url, collected_at: collected });
  if (price == null || price === '') return out('not_reported', 'no price was reported');
  if (!q) return out('rejected', 'no quotation supports the price');
  if (page == null) return out('rejected', 'the page was not read; a search excerpt never proves a price');
  if (/\.{3}|\u2026/.test(q)) return out('rejected', 'a price quotation must be one unbroken passage');
  const m = matchQuote(q, page, 5); if (!m.ok) return out('rejected', m.reason);
  const n = priceFromQuote(price, q); if (n == null) return out('rejected', 'the quotation does not show this price');
  const flat = q.replace(/(\d),(?=\d{3})/g, '$1');
  const amounts = [...flat.matchAll(AMOUNT)].map((x) => ({ v: Number(x[1] ?? x[2]), at: x.index! }));
  if (/\b(from|starting at|as low as)\b/i.test(flat)) return out('rejected', 'a "from" price is not the price of a particular product');
  if (new Set(amounts.map((x) => x.v)).size > 1 && !amounts.some((x) => x.v === n && /(sale|current|now|your)\b[^\d]{0,20}$/i.test(flat.slice(0, x.at))))
    return out('rejected', 'the quotation shows several prices and does not say which one is current');
  // a price line can repeat, so any occurrence that belongs to this product counts
  const ids = occurrences(identityQuote, page); let other: string | null = null;
  for (const at of occurrences(q, page, 5)) { other = linkProblem(page, ids, at, `${identityQuote} ${partNumber ?? ''}`, true); if (!other) break; }
  if (other) return out('rejected', other);
  const near = page.slice(Math.max(0, m.start - 6), m.end + 6);
  const currency = currencyOnPage(near, n) ?? (near.includes('$') ? pageDollar(page) : null);
  if (!currency) return out('rejected', 'the page does not state the currency beside this price', n, null);
  if (claimedCurrency && String(claimedCurrency).toUpperCase() !== currency) return out('rejected', `the reported currency ${claimedCurrency} does not match the page (${currency})`, n, null);
  return out('verified', null, n, currency);
}
