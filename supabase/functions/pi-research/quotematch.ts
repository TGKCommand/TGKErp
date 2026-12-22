// Is a quotation really on the page? Formatting (block breaks, dashes, punctuation, spacing) is ignored; words and their order are not.
// A quote shortened with "..." is accepted only if its pieces appear in order, close together, and nothing left out could change what it says.
const MAX_GAP = 300;      // characters of page text an ellipsis may skip
const MAX_SPAN = 700;     // first to last piece

interface Tok { t: string; start: number; end: number }
const tokens = (s: string): Tok[] => [...s.toLowerCase().matchAll(/[\p{L}\p{N}]+(?:[.,][\p{N}]+[\p{L}\p{N}]*)*/gu)].map((m) => ({ t: m[0], start: m.index!, end: m.index! + m[0].length }));

export const NEGATION_RE = /\b(not|no|never|without|except|excluding|exclude[sd]?|cannot|doesn|isn|won|discontinued)\b|\bw\/o\b|\bn\/a\b/i;
export const OTHER_SECTION_RE = /related (products|items)|you (may|might) also|customers (also|who)|similar (products|items)|recently viewed|frequently bought|more from/i;
const MONEY_RE = /(?:[$€£]|\b(?:usd|eur|gbp)\b)\s?\d/i;
export const partNumberLike = (t: string) => t.length >= 7 && (t.match(/\d/g)?.length ?? 0) >= 5;

function gapProblem(gap: string, quoteWords: Set<string>, nextPiece: string): string | null {
  if (gap.length > MAX_GAP) return 'the pieces are too far apart on the page';
  if (NEGATION_RE.test(gap)) return 'the text left out contains a negation';
  if (OTHER_SECTION_RE.test(gap)) return 'the pieces come from different sections of the page';
  if (tokens(gap).some((x) => partNumberLike(x.t) && !quoteWords.has(x.t))) return 'the text left out names a different part number';
  if (MONEY_RE.test(nextPiece) && MONEY_RE.test(gap)) return 'another price sits between the pieces';
  return null;
}

export interface QuoteMatch { ok: boolean; start: number; end: number; reason: string | null }
const no = (reason: string): QuoteMatch => ({ ok: false, start: -1, end: -1, reason });

/** minChars is lowered only for a price line, which is short by nature and is then held next to its product. */
export function matchQuote(quote: string, pageText: string, minChars = 12): QuoteMatch {
  const pieces = quote.split(/\[?\s*(?:\.{3,}|\u2026)\s*\]?/).map((raw) => ({ raw, toks: tokens(raw).map((x) => x.t) })).filter((p) => p.toks.length);
  if (!pieces.some((p) => p.toks.join(' ').length >= minChars)) return no('the quote is too short to check');
  if (pieces.length > 1 && pieces.some((p) => p.toks.length < 2 && !/\d/.test(p.toks[0]))) return no('a piece of the quote is a single word');
  const page = tokens(pageText);
  const at = new Map<string, number[]>(); page.forEach((x, i) => { const l = at.get(x.t); if (l) l.push(i); else at.set(x.t, [i]); });
  const find = (toks: string[]) => (at.get(toks[0]) ?? []).filter((i) => toks.every((t, k) => page[i + k]?.t === t));
  const found = pieces.map((p) => find(p.toks));
  if (found.some((f) => !f.length)) return no('a piece of the quote is not on the page');
  const words = new Set(pieces.flatMap((p) => p.toks));
  let reason = 'the pieces are not on the page in the quoted order';
  const chain = (n: number, prevEnd: number, first: number): number => {          // returns the end offset, or -1
    if (n === pieces.length) return prevEnd;
    for (const i of found[n]) {
      const start = page[i].start, end = page[i + pieces[n].toks.length - 1].end;
      if (start < prevEnd) continue;
      const bad = gapProblem(pageText.slice(prevEnd, start), words, pieces[n].raw) ?? (end - first > MAX_SPAN ? 'the pieces are too far apart on the page' : null);
      if (bad) { reason = bad; if (start - prevEnd > MAX_GAP) break; continue; }
      const r = chain(n + 1, end, first); if (r >= 0) return r;
    }
    return -1;
  };
  for (const i of found[0]) {
    const start = page[i].start, end = chain(1, page[i + pieces[0].toks.length - 1].end, start);
    if (end >= 0) return { ok: true, start, end, reason: null };
  }
  return no(reason);
}

/** The exact number, however it is spaced or hyphenated. A longer number or a different suffix letter (571 vs 571A) is a different part. */
export function hasExactNumber(text: string, number: string): boolean {
  const chars = number.replace(/[^a-z0-9]/gi, ''); if (chars.length < 5) return false;
  const body = [...chars].join('[ .\\-]?');
  for (const m of text.matchAll(new RegExp(`(?<![A-Za-z0-9])${body}(?![A-Za-z0-9])`, 'gi'))) {
    if (!/^[ .\-]?[A-Z](?![A-Za-z0-9])/.test(text.slice(m.index! + m[0].length))) return true;
  }
  return false;
}
