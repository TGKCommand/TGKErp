// Competitor intelligence helpers. A link between two competitor products is "appears_similar" only when the compared
// dimensions are stated and equal; this module never produces "identical" - that needs a human with the parts in hand.
export interface CompView { id: string; dims: Record<string, any> }
export function similarity(a: CompView, b: CompView, keys = ['length_mm', 'thread', 'end_fitting'], tol = 0.5): { similar: boolean; basis: string } {
  const matched: string[] = [];
  for (const k of keys) {
    const x = a.dims?.[k]; const y = b.dims?.[k];
    if (x == null || y == null) continue;
    if (typeof x === 'number' && typeof y === 'number') { if (Math.abs(x - y) > tol) return { similar: false, basis: `${k} differs (${x} vs ${y})` }; matched.push(k); }
    else if (String(x).toLowerCase() === String(y).toLowerCase()) matched.push(k); else return { similar: false, basis: `${k} differs` };
  }
  return matched.length >= 2 ? { similar: true, basis: `stated ${matched.join(', ')} are equal; not confirmed identical` } : { similar: false, basis: 'too few stated dimensions to compare' };
}

export function priceFromQuote(price: unknown, quote: string): number | null {
  const n = Number(price); if (!Number.isFinite(n) || n <= 0) return null;
  const q = quote.replace(/,/g, '');
  return [n.toFixed(2), String(n)].some((f) => new RegExp(`(^|[^0-9.])${f.replace('.', '\\.')}(?![0-9]|\\.[0-9])`).test(q)) ? n : null;
}
