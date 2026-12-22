// Marketplace listings are written by whoever is selling. They are kept as research leads and establish nothing:
// no part record, specification, component class, fitment or competitor price comes from them.
const MARKETPLACE_RE = /(^|\.)(amazon|ebay|aliexpress|alibaba|temu|etsy|walmart|mercadolibre|mercadolivre|allegro|otomoto)\.(com|co\.[a-z]{2}|com\.[a-z]{2}|[a-z]{2})$/i;

export function isMarketplace(urlOrDomain: string | null | undefined): boolean {
  const host = String(urlOrDomain ?? '').toLowerCase().replace(/^https?:\/\//, '').split(/[/?#]/)[0].split(':')[0].replace(/\.$/, '');
  return MARKETPLACE_RE.test(host);
}
