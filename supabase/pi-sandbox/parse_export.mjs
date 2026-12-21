// Reads a legacy workspace export (JSON array from the SQL Editor query, or the SQL Editor "Download CSV") and returns [{id,data,updated_at}].
import fs from "node:fs";
export function parseExport(file) {
  const txt = fs.readFileSync(file, "utf8").replace(/^\uFEFF/, "");
  let rows;
  if (/^\s*[\[{]/.test(txt)) {
    rows = JSON.parse(txt);
    // the SQL Editor sometimes wraps a single-cell result as [{"export": [...]}] or [{"?column?": [...]}]
    if (Array.isArray(rows) && rows.length === 1 && !("id" in rows[0])) { const v = Object.values(rows[0])[0]; rows = typeof v === "string" ? JSON.parse(v) : v; }
  } else {
    const recs = []; let row = [], f = "", q = false;
    for (let i = 0; i < txt.length; i++) {
      const ch = txt[i];
      if (q) { if (ch === '"') { if (txt[i + 1] === '"') { f += '"'; i++; } else q = false; } else f += ch; }
      else if (ch === '"') q = true;
      else if (ch === ",") { row.push(f); f = ""; }
      else if (ch === "\n" || ch === "\r") { if (ch === "\r" && txt[i + 1] === "\n") i++; row.push(f); f = ""; if (row.some(c => c !== "")) recs.push(row); row = []; }
      else f += ch;
    }
    if (f !== "" || row.length) { row.push(f); recs.push(row); }
    const hdr = recs.shift().map(h => h.trim());
    const ix = n => { const i = hdr.indexOf(n); if (i < 0) throw new Error("CSV is missing column: " + n + " (found: " + hdr.join(",") + ")"); return i; };
    const [iid, idata, iupd] = [ix("id"), ix("data"), ix("updated_at")];
    rows = recs.map(r => ({ id: r[iid], data: JSON.parse(r[idata]), updated_at: r[iupd] }));
  }
  if (!Array.isArray(rows)) throw new Error("unrecognised export format");
  rows = rows.map(r => ({ id: r.id, data: typeof r.data === "string" ? JSON.parse(r.data) : r.data, updated_at: r.updated_at }));
  const want = ["tgk_llv_v1", "tgk_mapper_v2", "tgk_mm_v1", "tgk_skus_v1"];
  if (JSON.stringify(rows.map(r => r.id).sort()) !== JSON.stringify(want)) throw new Error("file must contain exactly the four legacy rows, got: " + rows.map(r => r.id).join(","));
  for (const r of rows) if (r.data == null || !r.updated_at) throw new Error("row " + r.id + " is missing data or updated_at");
  return rows;
}
