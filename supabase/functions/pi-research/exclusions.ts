// TGK-owned products and storefronts are never "competitors". Checked when competitor findings are ingested AND again when opportunities are scored,
// so rows that got into the database some other way cannot inflate the competition numbers either.
// Add a domain here when TGK opens another storefront or reseller account. Nothing here is guessed from search results.
export const TGK_OWNED_DOMAINS = ['tgkmotorsport.com', 'nemesisautosport.com', 'tgkcommand.github.io'];
const TGK_NAME_RE = /\btgk\b|tgk[\s-]*motorsport|nemesis[\s-]*auto[\s-]*sport/i;

const hostOf = (u: string) => (u.toLowerCase().match(/^(?:https?:\/\/)?(?:www\.)?([^/?#:]+)/)?.[1]) ?? '';
export const isTgkDomain = (urlOrHost: string | null | undefined): boolean => {
  if (!urlOrHost) return false; const h = hostOf(urlOrHost);
  return TGK_OWNED_DOMAINS.some((d) => h === d || h.endsWith('.' + d));
};
/** True when any of the listing's name, maker, part number, listing URL or the page it was found on is TGK's or a TGK-owned storefront's. */
export function isTgkOwned(o: { name?: string | null; manufacturer?: string | null; part_number?: string | null; url?: string | null; sourceUrl?: string | null }): boolean {
  if (isTgkDomain(o.url) || isTgkDomain(o.sourceUrl)) return true;
  if (TGK_NAME_RE.test(`${o.name ?? ''} ${o.manufacturer ?? ''}`)) return true;
  if (/^TGK[-\s]/i.test(String(o.part_number ?? '').trim())) return true;
  // the product's own URL slug (a TGK product listed on someone else's storefront)
  return /tgk[-_]?motorsport|\/tgk[-_]/i.test(o.url ?? o.sourceUrl ?? '');
}
