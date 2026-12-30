import { createClient } from 'npm:@supabase/supabase-js@2'
const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)
// [AUDIT v23.65] How the last deductForShipment call ended: deducted | duplicate | manual | notfound | failed
let _lastDeduct = ''
let _pendingColumnOk = true
// Per-line ledger: sales.deduct_pending is set BEFORE a line is marked Shipped and cleared once its stock is
// deducted (or found already deducted). Anything left pending is retried automatically.
async function markDeductPending(ids: string[], on: boolean): Promise<void> {
  if (!_pendingColumnOk || !ids.length) return
  const upd: any = { deduct_pending: on }
  if (!on) upd.stock_deducted_at = new Date().toISOString()
  const { error } = await db.from('sales').update(upd).in('id', ids)
  if (error) {
    if (/deduct_pending|stock_deducted_at|column/i.test(error.message || '')) { _pendingColumnOk = false; console.warn('[SS] sales.deduct_pending not migrated - per-line retry disabled until the migration runs') }
    else console.warn('[SS] could not update deduct_pending:', error.message)
  }
}
async function logEdgeError(message: string): Promise<void> {
  await db.from('error_log').insert({ page: 'shipstation-ship', app_version: 'edge shipstation-ship', message }).then(() => {}, () => {})
}
// Deduct one sales line and settle its pending flag. Returns false only when it must be retried.
async function deductLine(line: any, tracking: string, orderRef: string): Promise<boolean> {
  _lastDeduct = 'failed'
  const _owed = Number(line.deduct_qty) > 0 ? Number(line.deduct_qty) : (Number(line.qty) || 1) // [v23.102] what was actually shipped, not the whole line
  try { await deductForShipment(line.pn, _owed, tracking, orderRef, line.id) } catch (e) { _lastDeduct = 'failed'; console.error('[SS] deduction threw for', line.pn, e) }
  if (_lastDeduct === 'failed') {
    await logEdgeError('Stock deduction failed for ' + line.pn + ' on ' + orderRef + ' (tracking ' + tracking + ') - left pending, retried automatically')
    return false
  }
  if (_lastDeduct === 'notfound') await logEdgeError(line.pn + ' on ' + orderRef + ' shipped but is not in Parts or Assemblies - no stock deducted')
  await markDeductPending([line.id], false)
  await setLineQtyCols(line.id, { deduct_qty: null })
  return true
}
async function retryPendingDeductions(limit: number): Promise<{ tried: number, done: number, failed: number, remaining: number | null }> {
  const out = { tried: 0, done: 0, failed: 0, remaining: null as number | null }
  if (!_pendingColumnOk) return out
  let { data: rows, error } = await db.from('sales').select('id,pn,qty,order_number,tracking_number,deduct_qty').eq('deduct_pending', true).limit(limit)
  if (error && /deduct_qty/i.test(error.message || '') && !/deduct_pending/i.test(error.message || '')) { _qtyColsOk = false; ({ data: rows, error } = await db.from('sales').select('id,pn,qty,order_number,tracking_number').eq('deduct_pending', true).limit(limit)) }
  if (error) { if (/deduct_pending|column/i.test(error.message || '')) _pendingColumnOk = false; return out }
  for (const l of (rows || [])) {
    // Never retry without a tracking number: it is the duplicate guard that makes a retry safe.
    if (!l.tracking_number) { await logEdgeError('Pending deduction for ' + l.pn + ' on ' + l.order_number + ' has no tracking number - fix the line, then retry'); continue }
    out.tried++
    if (await deductLine(l, l.tracking_number, l.order_number || '')) out.done++; else out.failed++
  }
  const { count } = await db.from('sales').select('id', { count: 'exact', head: true }).eq('deduct_pending', true)
  out.remaining = count ?? null
  return out
}
// One stock rule, same as the ERP's apply_stock_delta: on hand never goes below 0, the shortfall is backorder,
// and stock coming back clears backorder first. Uses the database function when it exists.
async function stockDelta(kind: 'assembly' | 'part', id: string, delta: number): Promise<{ prev: number, next: number } | null> {
  try {
    const { data, error } = await db.rpc('apply_stock_delta', { p_kind: kind, p_id: String(id), p_delta: delta })
    if (!error && data) { const row = Array.isArray(data) ? data[0] : data; if (row && row.new_qty != null) return { prev: Number(row.prev_qty || 0), next: Number(row.new_qty) } }
  } catch (_) { /* fall through */ }
  const table = kind === 'assembly' ? 'assemblies' : 'parts', field = kind === 'assembly' ? 'total_on_hand' : 'total_unpckgd'
  const { data: r, error: rErr } = await db.from(table).select(field + ',backorder_qty').eq('id', id).maybeSingle()
  if (rErr || !r) return null
  const prev = Number((r as any)[field]) || 0
  let bo = Number((r as any).backorder_qty) || 0
  let next: number
  if (delta >= 0) { const settle = Math.min(bo, delta); bo -= settle; next = prev + (delta - settle) }
  else { next = prev + delta; if (next < 0) { bo += -next; next = 0 } }
  const upd: any = { backorder_qty: bo, updated_at: new Date().toISOString() }
  upd[field] = next
  const { error: uErr } = await db.from(table).update(upd).eq('id', id)
  if (uErr) return null
  return { prev, next }
}
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}
// ===================================================================================================================
// [v23.102] SHIPPED QUANTITY, VOIDED LABELS, STOREFRONT AVAILABILITY
//  * The quantity ShipStation actually shipped is what gets deducted. Before, a line was marked fully Shipped and its whole
//    ERP quantity deducted on the first label even if only part of it went out. sales.qty_shipped records the running total
//    and sales.deduct_qty the amount still owed to a retry (both added by the v23.33 migration; without it the old
//    whole-line behaviour is kept).
//  * Items are matched by Shopify line item id, then by exact canonical SKU. The substring guess is gone.
//  * A voided label puts the order and its stock back (void_sweep).
//  * Backorder rule (v23.86): stock on hand = never backorder; none on hand but buildable from raw components (packaging never counts) = in stock; only unbuildable with none on hand = backorder. Open orders do not reduce availability, and settings.backorder_net_open_orders is ignored.
// ===================================================================================================================
let _qtyColsOk = true
async function setLineQtyCols(id: string, patch: { qty_shipped?: number, deduct_qty?: number | null }): Promise<void> {
  if (!_qtyColsOk || !id) return
  const { error } = await db.from('sales').update(patch).eq('id', id)
  if (error) {
    if (/qty_shipped|deduct_qty|column/i.test(error.message || '')) { _qtyColsOk = false; console.warn('[SS] sales.qty_shipped / deduct_qty not migrated - shipping whole lines until the v23.33 migration runs') }
    else console.warn('[SS] could not update line quantities:', error.message)
  }
}
const _NOT_SHIPPABLE = ['cancelled', 'canceled', 'refunded', 'returned']
function lineShippedSoFar(l: any): number {
  const st = String(l?.fulfillment_status || '').toLowerCase()
  if (st === 'shipped' || st === 'delivered' || st === 'fulfilled') return Number(l?.qty) || 1 // terminal = the whole line went out
  const q = Number(l?.qty_shipped)
  return isFinite(q) && q > 0 ? q : 0
}
function lineRemaining(l: any): number { return Math.max(0, (Number(l?.qty) || 1) - lineShippedSoFar(l)) }
// [v23.109] A label must count towards a line ONCE. The stock deduction was already protected against a repeat (pn + tracking + line), but the line's own status and
// shipped quantity were not: a line that had correctly gone Partial (16 of 25) was topped up to Shipped (25 of 25) when the same 16-unit label was read again, by a
// later "Sync All Tracking", the scheduled sync or a repeated webhook. Stock stayed right, but the line said everything had shipped and the 9 still owed dropped off
// the open orders. A line that has already counted some units now ignores a label it has already counted.
async function shipmentAlreadyCounted(line: any, tracking: string): Promise<boolean> {
  if (!tracking) return false
  if (!(lineShippedSoFar(line) > 0)) return false // nothing counted on this line yet, so this label cannot have been counted
  if (String(line?.tracking_number || '').trim() === String(tracking).trim()) return true // the label counted last
  try { // an earlier label: its stock deduction carries this line's marker
    const marker = ' [line ' + String(line?.id || '').slice(0, 8) + ']'
    const { data } = await db.from('inv_corrections').select('id').eq('source', 'shipment').eq('pn', line.pn).ilike('reason', '%' + tracking + marker).limit(1)
    return !!(data && data.length)
  } catch (_) { return false }
}
// Works out how many units of each ERP line one shipment covers. Pure: no database, no network.
//   1. an item whose lineItemKey is a line's Shopify line item id belongs to that line, whatever its SKU says
//   2. otherwise by exact canonical SKU (never substring); several lines with the same SKU are filled in turn, largest remainder first
// Lines already fully shipped stay in the result with 0 (so a re-label still refreshes their tracking).
function allocateShipment(lines: any[], items: any[], canon: (s: string) => string): { got: Map<string, number>, unmatched: any[] } {
  const norm = (s: any) => String(s || '').trim().toUpperCase()
  const eligible = lines.filter((l) => !_NOT_SHIPPABLE.includes(String(l?.fulfillment_status || '').toLowerCase()))
  const got = new Map<string, number>()
  const left = new Map<string, number>()
  eligible.forEach((l) => left.set(l.id, lineRemaining(l)))
  const unmatched: any[] = []
  for (const it of items || []) {
    let q = ssItemQty(it)
    if (!(q > 0)) continue
    const key = String(it?.lineItemKey ?? '').trim()
    let cands: any[] = []
    let viaSku = false // matched by SKU although the item named a Shopify line that is not one of this order's lines
    if (key) cands = eligible.filter((l) => l.shopify_line_item_id != null && String(l.shopify_line_item_id).trim() === key)
    if (!cands.length) {
      viaSku = key.length >= 8
      const sku = norm(it?.sku), name = norm(it?.name)
      const cs = sku ? canon(sku) : '', cn = !sku && name ? canon(name) : ''
      cands = eligible.filter((l) => { const cl = canon(l.pn); return (cs && (cl === cs || norm(l.pn) === sku)) || (cn && (cl === cn || norm(l.pn) === name)) })
    }
    if (!cands.length) { unmatched.push(it); continue }
    cands = cands.map((c, i) => ({ c, i })).sort((a, b) => ((left.get(b.c.id) || 0) - (left.get(a.c.id) || 0)) || (a.i - b.i)).map((x) => x.c)
    for (const l of cands) {
      if (q <= 0) break
      const cap = left.get(l.id) || 0
      const take = Math.min(q, cap)
      if (take > 0) { got.set(l.id, (got.get(l.id) || 0) + take); left.set(l.id, cap - take); q -= take }
    }
    if (!got.has(cands[0].id)) got.set(cands[0].id, 0) // matched, but already fully shipped
    // [v23.103] The item named a different Shopify line (a merged-in order) and this order has no room left for it: report the
    // leftover so the caller can look for the line elsewhere, instead of silently dropping the quantity.
    if (viaSku && q > 0) unmatched.push({ ...it, quantity: q })
  }
  return { got, unmatched }
}

// ---- storefront availability = on hand - open orders -------------------------------------------------------------------
let _lastSync = '' // how the last syncShopifyBackorder call ended: skipped | unchanged | changed
let _netCache: { v: boolean, t: number } | null = null
async function netBackorderEnabled(): Promise<boolean> {
  if (_netCache && Date.now() - _netCache.t < 60000) return _netCache.v
  let v = true
  try {
    const { data } = await db.from('settings').select('value').eq('key', 'backorder_net_open_orders').limit(1)
    const x = data?.[0]?.value
    if (x === false || x === 'false') v = false
  } catch (_) { /* default on */ }
  _netCache = { v, t: Date.now() }
  return v
}
// Units on open (not yet shipped) orders for one item, counting a partly shipped line at what is still to ship.
async function openDemandFor(canonPn: string, newSku?: string | null): Promise<number> {
  if (!(await netBackorderEnabled())) return 0
  const keys = [...new Set([canonPn, newSku || ''].map((x) => String(x || '').trim()).filter(Boolean))]
  if (!keys.length) return 0
  // the ERP's stock reservation: Open, Packed and the rest of a Partial order always reserve; an On Hold order only when the setting says held orders reserve too
  let holdsReserve = false
  try { const { data: hr } = await db.from('settings').select('value').eq('key', 'alloc_holds_reserve').limit(1); const hv = hr?.[0]?.value; holdsReserve = hv === true || hv === 'true' } catch (_) { /* default off */ }
  const st = 'fulfillment_status.is.null,fulfillment_status.in.(Open,Packed,Partial,partial' + (holdsReserve ? ',"On Hold"' : '') + ')'
  let { data, error } = await db.from('sales').select('qty,qty_shipped,fulfillment_status').in('pn', keys).or(st).limit(20000)
  if (error) ({ data, error } = await db.from('sales').select('qty,fulfillment_status').in('pn', keys).or(st).limit(20000))
  if (error) return 0
  let n = 0
  for (const r of (data || []) as any[]) {
    const q = Number(r.qty) || 1
    const partial = String(r.fulfillment_status || '').toLowerCase() === 'partial'
    n += Math.max(0, q - (partial ? (Number(r.qty_shipped) || 0) : 0))
  }
  return n
}
// [v23.120] WHAT OPEN ORDERS HAVE CLAIMED, DOWN THE WHOLE BILL OF MATERIALS (the ERP's boNeed). An open order for a finished good spoils its parts too: the units it still needs beyond what is built use up its
// sub-assemblies and raw parts, and so on down. need(pn) = the open orders on the item itself plus what building every assembly that uses it will take. Read once and kept for a few seconds.
// [v23.279] Who uses what (the bill of materials) hardly ever changes, so it is kept for a minute. What open orders have claimed and what is on the shelf are still read fresh, exactly as before.
let _parentsCache: { t: number, map: Record<string, { parent: string, qty: number }[]> } | null = null
async function bomParents(allAsm: string[]): Promise<Record<string, { parent: string, qty: number }[]>> {
  if (_parentsCache && Date.now() - _parentsCache.t < 60000) return _parentsCache.map
  const parentsOf: Record<string, { parent: string, qty: number }[]> = {}
  let whole = allAsm.length > 0
  for (let i = 0; i < allAsm.length; i += 150) {
    const read = await readBomRows(allAsm.slice(i, i + 150))
    let rows: any[] = read.rows || []
    if (!rows.length) whole = false   // an empty batch may be a failed read: use it now, do not keep it
    const kid = await aliasToCanonical(rows.map((r: any) => r.child_pn))
    rows.forEach((r: any) => { if (kid[r.child_pn]) r.child_pn = kid[r.child_pn] })
    if (!read.exploded) rows = expandKitRows(rows, await loadKitMap())
    for (const r of rows) (parentsOf[r.child_pn] = parentsOf[r.child_pn] || []).push({ parent: r.parent_pn, qty: Number(r.qty) || 1 })
  }
  if (whole) _parentsCache = { t: Date.now(), map: parentsOf }
  return parentsOf
}
let _needCache: { t: number, need: (pn: string) => number } | null = null
async function reservedNeeds(): Promise<(pn: string) => number> {
  if (_needCache && Date.now() - _needCache.t < 5000) return _needCache.need   // short on purpose: an order or a shipment a moment ago must be seen (it is also cleared on every order event and deduction)
  const direct: Record<string, number> = {}
  if (await netBackorderEnabled()) {
    let holdsReserve = false
    try { const { data: hr } = await db.from('settings').select('value').eq('key', 'alloc_holds_reserve').limit(1); const hv = hr?.[0]?.value; holdsReserve = hv === true || hv === 'true' } catch (_) { /* default off */ }
    const st = 'fulfillment_status.is.null,fulfillment_status.in.(Open,Packed,Partial,partial' + (holdsReserve ? ',"On Hold"' : '') + ')'
    let { data: srows, error: serr } = await db.from('sales').select('pn,qty,qty_shipped,fulfillment_status').or(st).limit(20000)
    if (serr) ({ data: srows } = await db.from('sales').select('pn,qty,fulfillment_status').or(st).limit(20000))
    const alias = await aliasToCanonical((srows || []).map((r: any) => String(r.pn || '')))
    for (const r of (srows || []) as any[]) {
      const k = alias[r.pn] || r.pn; if (!k) continue
      const partial = String(r.fulfillment_status || '').toLowerCase() === 'partial'
      direct[k] = (direct[k] || 0) + Math.max(0, (Number(r.qty) || 1) - (partial ? (Number(r.qty_shipped) || 0) : 0))
    }
  }
  const { data: asms } = await db.from('assemblies').select('pn,total_on_hand,discontinued,stage').limit(10000)
  const asmMap: Record<string, { oh: number, live: boolean }> = {}
  for (const a of (asms || []) as any[]) asmMap[a.pn] = { oh: Number(a.total_on_hand) || 0, live: !a.discontinued && a.stage !== 'dev' }
  const parentsOf = await bomParents(Object.keys(asmMap))
  const memo: Record<string, number> = {}
  const need = (pn: string, d = 0): number => {
    if (d > 6) return 0
    if (pn in memo) return memo[pn]
    memo[pn] = 0   // a bill-of-materials loop counts nothing twice
    let n = direct[pn] || 0
    for (const r of (parentsOf[pn] || [])) {
      const P = asmMap[r.parent]
      if (!P || !P.live || r.parent === pn) continue
      n += Math.max(0, need(r.parent, d + 1) - P.oh) * r.qty
    }
    return (memo[pn] = n)
  }
  _needCache = { t: Date.now(), need: (pn: string) => need(pn) }
  return _needCache.need
}
async function onHandOf(pn: string): Promise<{ kind: 'assembly' | 'part', id: string, oh: number, row: any } | null> {
  const { data: a } = await db.from('assemblies').select('id,pn,new_sku,total_on_hand').eq('pn', pn).limit(1)
  if (a?.length) return { kind: 'assembly', id: String(a[0].id), oh: Number(a[0].total_on_hand) || 0, row: a[0] }
  const { data: p } = await db.from('parts').select('id,pn,new_sku,total_unpckgd').eq('pn', pn).limit(1)
  if (p?.length) return { kind: 'part', id: String(p[0].id), oh: Number(p[0].total_unpckgd) || 0, row: p[0] }
  return null
}
// Zero an inventory item at EVERY location it is stocked at (locations(first: 1) only covered a one-location store).
async function zeroAllLocations(gq: (q: string) => Promise<any>, invId: string): Promise<string[]> {
  let locIds: string[] = []
  try {
    const r = await gq('{ inventoryItem(id: "' + invId + '") { inventoryLevels(first: 20) { edges { node { location { id } } } } } }')
    locIds = (r?.data?.inventoryItem?.inventoryLevels?.edges || []).map((e: any) => e?.node?.location?.id).filter(Boolean)
  } catch (_) { /* fall back to the first location below */ }
  if (!locIds.length) {
    const loc = await gq('{ locations(first: 1) { edges { node { id } } } }')
    const l1 = loc?.data?.locations?.edges?.[0]?.node?.id
    if (l1) locIds = [l1]
  }
  if (!locIds.length) return []
  const sets = locIds.map((l) => '{inventoryItemId: "' + invId + '", locationId: "' + l + '", quantity: 0}').join(', ')
  const z = await gq('mutation { inventorySetOnHandQuantities(input: {reason: "correction", setQuantities: [' + sets + ']}) { userErrors { message } } }')
  return (z?.data?.inventorySetOnHandQuantities?.userErrors || []).map((u: any) => String(u?.message || u))
}

// ===================================================================================================================
// [v23.103] COMBINED (MERGED) ORDERS. Merging orders in ShipStation produces one record that carries items from two ERP orders,
// under a number the ERP may never have seen (or under one of the originals). The ERP used to look the shipment up by order
// NUMBER only, so an unknown number was skipped without a trace and the other order's items matched nothing. Every item still
// carries its Shopify line item id (lineItemKey), which no merge changes, so lines are now found by that id across ALL orders.
// ===================================================================================================================
async function foreignLinesFor(items: any[], exclude?: Set<string>): Promise<any[]> {
  const keys = [...new Set((items || []).map((i: any) => String(i?.lineItemKey ?? '').trim()).filter((k: string) => k.length >= 8))] // Shopify line item ids are long; short keys are ShipStation's own 1,2,3 on manual orders
  if (!keys.length) return []
  const sel = 'id,order_number,pn,fulfillment_status,qty,deduct_pending,shopify_line_item_id'
  let { data, error } = await db.from('sales').select(sel + ',qty_shipped,deduct_qty').in('shopify_line_item_id', keys)
  if (error) ({ data, error } = await db.from('sales').select(sel).in('shopify_line_item_id', keys))
  if (error) return []
  return (data || []).filter((l: any) => !(exclude && exclude.has(l.id)) && !_NOT_SHIPPABLE.includes(String(l.fulfillment_status || '').toLowerCase()))
}
function isMergedOrder(order: any): boolean {
  const a = order?.advancedOptions || {}
  return (Array.isArray(a.mergedIds) && a.mergedIds.length > 0) || a.mergedOrSplit === true
}
// Remember which ERP order a combined ShipStation order stands for, so later hold / release / cancel notices for its number resolve.
async function linkMergedOrder(order: any): Promise<string | null> {
  const adv = order?.advancedOptions || {}
  let primary: string | null = null
  const fl = await foreignLinesFor(order?.items || [])
  if (fl.length) primary = fl[0].order_number
  if (!primary && Array.isArray(adv.mergedIds)) {
    for (const id of adv.mergedIds) {
      const o = await fetchSSOrder(id)
      const n = o?.orderNumber ? await erpOrderNumberFor(stripHash(o.orderNumber)) : null
      if (n) { primary = n; break }
    }
  }
  if (!primary) return null
  const childNum = stripHash(order?.orderNumber || '')
  if (childNum && childNum !== stripHash(primary)) {
    await db.from('ss_order_links').upsert({ ss_order_number: childNum, erp_order_number: primary, ss_order_id: order?.orderId ?? null,
      child_skus: (order?.items || []).map((i: any) => String(i?.sku || i?.name || '').trim().toUpperCase()).filter(Boolean) }, { onConflict: 'ss_order_number' })
  }
  console.log('[SS][merge] combined order', childNum, 'stands for ERP order', primary, '(' + fl.length + ' line(s) found by line item id)')
  return primary
}

function ok(body: string) { return new Response(body, { headers: CORS }) }
function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: { ...CORS, 'Content-Type': 'application/json' } })
}
function stripHash(s: string): string { return s.replace(/^#/, '').replace(/^Manual_/i, '') }

// [FIX] Same falsy-zero trap fixed in shopify-orders.ts: `item.quantity || 1` reads an explicit
// quantity of 0 as ONE, because 0 is falsy in JS. ShipStation genuinely does report zeroed line
// items this way - confirmed live on order #10497, whose payload carried
// {"sku":"JXB-C7001A0-S","quantity":0} - so every import path below would resurrect an item that
// was deliberately removed from the order, as a quantity of one. A missing/undefined quantity
// still defaults to 1 (unchanged for normal orders); an explicit 0 or negative means the line is
// not part of the order and callers skip it entirely.
function ssItemQty(item: any): number {
  return (item?.quantity === undefined || item?.quantity === null) ? 1 : Number(item.quantity)
}

function centralDateOnly(d?: string): string {
  const dt = d ? new Date(d) : new Date()
  return new Date(dt.getTime() - 6 * 60 * 60 * 1000).toISOString().slice(0, 10)
}

// [v23.111] PART-SHIPPED LINES AND HOLDS. A line some of whose goods have shipped reads Partial. When ShipStation holds the REST of it (the second half of a split shipment) the line must read On Hold:
// it used to stay Partial, because the 5-minute sweep only put Open and Packed lines on hold, so it stayed in the open orders while it was held. And when the hold is released it must go back to
// Partial, not Open: qty_shipped and is_split_shipment are left untouched while it is on hold and say what it was.
const HOLDABLE = ['Open', 'Packed', 'Partial', 'partial']
const wasPartShipped = (l: any): boolean => Number(l?.qty_shipped) > 0 || l?.is_split_shipment === true
async function releaseHeld(rows: any[]): Promise<void> {
  const back = rows.filter(wasPartShipped).map((l: any) => l.id as string), open = rows.filter((l: any) => !wasPartShipped(l)).map((l: any) => l.id as string)
  if (back.length) await db.from('sales').update({ fulfillment_status: 'Partial' }).in('id', back)
  if (open.length) await db.from('sales').update({ fulfillment_status: 'Open' }).in('id', open)
}
// [v23.112] ORDER STATUS: what ShipStation itself says about an order, for screens that want to show it beside the ERP's own status (Dealer Orders). Read only.
// An order can be several ShipStation records under one number (a split): the summary says what the whole order is doing.
// [v23.113] CUSTOMS LINES THE MOMENT AN INTERNATIONAL ORDER ARRIVES. ShipStation tells this function about every order it imports or updates (ORDER_NOTIFY). For the ones that are international and
// still waiting to ship (or on hold) it now asks the customs-fill function to put the customs lines on them AT ONCE, instead of leaving it to the 5-minute schedule, so the lines are there before
// anyone opens the order. The schedule stays as the safety net. The call runs in the background (the webhook still answers straight away), a failure only means the schedule does it, and
// customs-fill applies its own rules (the on/off switch, hand edits, ignored and undone orders, all-or-nothing). Same "international" test as customs-fill: not the US, or a US territory / military address.
const SS_CUSTOMS_STATES = ['PR', 'GU', 'VI', 'AS', 'MP', 'FM', 'MH', 'PW', 'AA', 'AE', 'AP']
function ssNeedsCustoms(o: any): boolean {
  if (!['awaiting_shipment', 'on_hold'].includes(String(o?.orderStatus || ''))) return false
  const c = String(o?.shipTo?.country || '').trim().toUpperCase()
  if (!c) return false
  if (c !== 'US' && c !== 'USA' && c !== 'UNITED STATES') return true
  return SS_CUSTOMS_STATES.includes(String(o?.shipTo?.state || '').trim().toUpperCase())
}
function queueCustomsFill(orders: any[]): void {
  try {
    const nums = [...new Set(orders.filter(ssNeedsCustoms).map((o: any) => stripHash(String(o.orderNumber || '')).trim()).filter(Boolean))].slice(0, 10) as string[]
    if (!nums.length) return
    let base = Deno.env.get('SUPABASE_URL') || ''
    while (base.endsWith('/')) base = base.slice(0, -1)
    const call = fetch(base + '/functions/v1/customs-fill', { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '') }, body: JSON.stringify({ action: 'new_order', order_numbers: nums }) })
      .then(async (r) => { console.log('[SS] customs-fill for', nums.join(','), '->', r.status, (await r.text().catch(() => '')).slice(0, 240)) })
      .catch((e) => console.log('[SS] customs-fill call failed (the 5-minute schedule will cover it):', String((e as any)?.message || e)))
    try { (globalThis as any).EdgeRuntime?.waitUntil?.(call) } catch (_) { /* the call still runs; it may only be cut short once the response has been sent */ }
  } catch (e) { console.log('[SS] customs-fill could not be queued:', String((e as any)?.message || e)) }
}
function ssSummary(recs: any[]): string {
  if (!recs.length) return 'not_found'
  const live = recs.filter((o: any) => String(o.orderStatus) !== 'cancelled')
  if (!live.length) return 'cancelled'
  const st = new Set(live.map((o: any) => String(o.orderStatus)))
  if (st.size === 1) return [...st][0]
  if (st.has('shipped')) return 'partly_shipped'
  if (st.has('on_hold')) return 'partly_held'
  return st.has('awaiting_shipment') ? 'awaiting_shipment' : [...st][0]
}
function ssBrief(o: any): any {
  return { id: o.orderId, status: String(o.orderStatus || ''), held_until: o.holdUntilDate || null, modified: o.modifyDate || null,
    items: (o.items || []).filter((i: any) => !i.adjustment).map((i: any) => ({ sku: i.sku || i.name || '', qty: Number(i.quantity) || 0 })) }
}
async function buildOrderMap() {
  const _bomSel = async (cols: string) => await db.from('sales').select(cols)
    .in('fulfillment_status', ['Open', 'Packed', 'Partial', 'partial', 'On Hold', 'Pre-Order', 'Pre-order'])
    .limit(100000)
  let { data, error: _omErr } = await _bomSel('id,order_number,pn,fulfillment_status,qty,shopify_line_item_id,qty_shipped,tracking_number,is_split_shipment')
  if (_omErr) ({ data, error: _omErr } = await _bomSel('id,order_number,pn,fulfillment_status,qty,shopify_line_item_id,qty_shipped,tracking_number'))
  if (_omErr) ({ data, error: _omErr } = await _bomSel('id,order_number,pn,fulfillment_status,qty,shopify_line_item_id'))
  if (_omErr) ({ data } = await _bomSel('id,order_number,pn,fulfillment_status,qty')) // [v23.97] column missing: fall back to SKU-only matching
  const map: any = {}
  for (const line of (data || [])) {
    const key = stripHash(line.order_number || '')
    if (!map[key]) map[key] = []
    map[key].push(line)
  }
  const { data: links } = await db.from('ss_order_links').select('ss_order_number,erp_order_number')
  for (const l of (links || [])) {
    const parentKey = stripHash(l.erp_order_number || '')
    const childKey = stripHash(l.ss_order_number || '')
    if (childKey && !map[childKey] && map[parentKey]) map[childKey] = map[parentKey]
  }
  return map
}
// Resolves a set of SKU strings to canonical pn, honouring the pn/new_sku duality. Used where a
// ShipStation SKU has to be compared against an ERP sales line: the two sides frequently carry
// DIFFERENT aliases of the same item, and a plain or substring string match then misses the real
// match or grabs the wrong one. Anything with no assemblies/parts record resolves to itself.
// [v23.97] buildCanonMap for a long list: a page of ShipStation shipments can carry hundreds of SKUs, too many for one request.
async function buildCanonMapBig(skus: string[]): Promise<(raw: string) => string> {
  const norm = (x: string) => String(x || '').trim().toUpperCase()
  const list = [...new Set(skus.map((x) => String(x || '').trim()).filter(Boolean))]
  const m: Record<string, string> = {}
  for (let i = 0; i < list.length; i += 150) {
    const part = list.slice(i, i + 150)
    const f = await buildCanonMap(part)
    for (const s of part) m[norm(s)] = f(s)
  }
  return (raw: string) => { const n = norm(raw); return m[n] || n }
}
async function buildCanonMap(skus: string[]): Promise<(raw: string) => string> {
  const norm = (x: string) => String(x || '').trim().toUpperCase()
  const list = [...new Set(skus.map((x) => String(x || '').trim()).filter(Boolean))]
  const m: Record<string, string> = {}
  if (list.length) {
    const { data: a1 } = await db.from('assemblies').select('pn').in('pn', list)
    ;(a1 || []).forEach((r: any) => { m[norm(r.pn)] = r.pn })
    const { data: a2 } = await db.from('assemblies').select('pn,new_sku').in('new_sku', list)
    ;(a2 || []).forEach((r: any) => { if (r.new_sku) m[norm(r.new_sku)] = r.pn })
    const { data: p1 } = await db.from('parts').select('pn').in('pn', list)
    ;(p1 || []).forEach((r: any) => { if (!(norm(r.pn) in m)) m[norm(r.pn)] = r.pn })
    const { data: p2 } = await db.from('parts').select('pn,new_sku').in('new_sku', list)
    ;(p2 || []).forEach((r: any) => { if (r.new_sku && !(norm(r.new_sku) in m)) m[norm(r.new_sku)] = r.pn })
  }
  return (raw: string) => { const n = norm(raw); return m[n] || n }
}

function ssAuth(): string {
  const k = Deno.env.get('SS_KEY') || '', s = Deno.env.get('SS_SECRET') || ''
  return btoa(k + ':' + s)
}

async function fetchSSOrder(orderId: number | string): Promise<any | null> {
  try {
    const r = await fetch('https://ssapi.shipstation.com/orders/' + orderId, {
      headers: { Authorization: 'Basic ' + ssAuth() }
    })
    if (!r.ok) { console.warn('[SS][split] GET /orders/' + orderId + ' -> ' + r.status); return null }
    return await r.json()
  } catch (e) { console.warn('[SS][split] GET /orders/' + orderId + ' threw:', e); return null }
}

async function erpOrderNumberFor(rawNum: string): Promise<string | null> {
  if (!rawNum) return null
  const { data: a } = await db.from('sales').select('id').eq('order_number', rawNum).limit(1)
  if (a?.length) return rawNum
  const { data: b } = await db.from('sales').select('id').eq('order_number', '#' + rawNum).limit(1)
  if (b?.length) return '#' + rawNum
  return null
}

async function linkSplitChild(order: any): Promise<string | null> {
  const childNum = stripHash(order?.orderNumber || '')
  if (!childNum) return null
  const { data: known } = await db.from('ss_order_links')
    .select('erp_order_number').eq('ss_order_number', childNum).limit(1)
  if (known?.[0]?.erp_order_number) return known[0].erp_order_number
  const adv = order?.advancedOptions || {}
  const parentId = adv.parentId ?? adv.parentOrderId ?? null
  if (!parentId) return null
  const parent = await fetchSSOrder(parentId)
  if (!parent?.orderNumber) return null
  const erpNum = await erpOrderNumberFor(stripHash(parent.orderNumber))
  if (!erpNum) { console.warn('[SS][split] child', childNum, 'parent', parent.orderNumber, 'not in ERP either'); return null }
  const childSkus = (order.items || [])
    .map((i: any) => String(i.sku || i.name || '').trim().toUpperCase()).filter(Boolean)
  await db.from('ss_order_links').upsert({
    ss_order_number: childNum,
    erp_order_number: erpNum,
    ss_order_id: order.orderId ?? null,
    parent_ss_order_id: parentId,
    child_skus: childSkus,
  }, { onConflict: 'ss_order_number' })
  await db.from('sales').update({ is_split_shipment: true }).eq('order_number', erpNum)
  console.log('[SS][split] linked', childNum, '-> ERP', erpNum, 'skus', JSON.stringify(childSkus))
  return erpNum
}

async function resolveShipmentOrder(salesNum: string, ship: any): Promise<{ num: string | null, viaSplit: boolean }> {
  const direct = await erpOrderNumberFor(salesNum)
  if (direct) return { num: direct, viaSplit: false }
  const { data: lk } = await db.from('ss_order_links')
    .select('erp_order_number').eq('ss_order_number', salesNum).limit(1)
  if (lk?.[0]?.erp_order_number) return { num: lk[0].erp_order_number, viaSplit: true }
  if (ship?.orderId) {
    const ssOrder = await fetchSSOrder(ship.orderId)
    if (ssOrder) { const n = await linkSplitChild(ssOrder); if (n) return { num: n, viaSplit: true } }
  }
  return { num: null, viaSplit: false }
}

function isHWPackServer(pn: string): boolean {
  return /^TGK-P\d/i.test(pn || '')
}
async function reconcileProductTemplate(gqlFn: any, prodId: string): Promise<any> {
  const out: {changed: boolean, from: string | null, to: string | null, skipped: string | null, errors: string[]} =
    {changed: false, from: null, to: null, skipped: null, errors: []}
  if (!prodId) return out
  try {
    const q = await gqlFn('{ product(id: "' + prodId + '") { templateSuffix variants(first: 100) { edges { node { id inventoryQuantity inventoryItem { tracked } } } } } }')
    const prod = q?.data?.product
    if (!prod) { out.errors.push('product lookup returned nothing'); return out }
    const vs = (prod.variants?.edges || []).map((e: any) => e.node)
    const n = vs.length
    if (!n) return out
    const boCount = vs.filter((v: any) => v?.inventoryItem?.tracked && (Number(v.inventoryQuantity) || 0) <= 0).length
    const shouldBO = (n <= 1) ? (boCount >= 1) : (boCount === n)
    const boTpl = Deno.env.get('SHOPIFY_BACKORDER_TEMPLATE') || 'backorder'
    const desired = shouldBO ? boTpl : ''
    const current = prod.templateSuffix || ''
    const cnorm = current.trim().toLowerCase()
    const isDefaultTpl = (cnorm === '' || cnorm === 'default' || cnorm === 'default product')
    const currentEff = isDefaultTpl ? '' : current
    out.from = current; out.to = desired
    if (currentEff !== '' && currentEff !== boTpl) { out.skipped = 'custom template "' + current + '" - not managed'; return out }
    if (currentEff === desired) return out
    let applied = false
    const tryUpdate = async (argName: string) => {
      const m = await gqlFn('mutation { productUpdate(' + argName + ': {id: "' + prodId + '", templateSuffix: "' + desired + '"}) { product { templateSuffix } userErrors { field message } } }')
      const ue = (m?.data?.productUpdate?.userErrors || []).map((u: any) => u.message)
      ue.forEach((x: string) => out.errors.push(x))
      if (m?.data?.productUpdate?.product) { applied = true; return true }
      return false
    }
    if (!(await tryUpdate('product'))) { await tryUpdate('input') }
    out.changed = applied
    if (applied) console.log('[template] product ' + prodId + ': "' + current + '" -> "' + desired + '" (' + boCount + '/' + n + ' variants backordered)')
    else console.warn('[template] product ' + prodId + ': could NOT set templateSuffix to "' + desired + '"' + (out.errors.length ? (' - ' + out.errors.join('; ')) : ''))
  } catch (e) {
    out.errors.push(String((e as any)?.message || e))
  }
  return out
}

// [FIX] The backorder automation was managing NON-TGK products - resale/vendor items such as
// BIK-ER10S (Brisk plugs) and DNP-* (Denso) showed up in shopify_sync_log having been tracked,
// zeroed and templated by it. Two separate holes caused that:
//   1. No prefix rule at all: nothing restricted the automation to TGK's own manufactured goods.
//   2. Every caller wrote `if (eligItem && !isEligibleForBackorderSync(eligItem))`, so a SKU that
//      exists in NEITHER assemblies nor parts produced no eligItem and skipped the gate entirely -
//      precisely the case for a pure resale item the ERP does not build or stock-manage.
// Checked against pn AND new_sku because of this catalog's legacy/new SKU duality: a TGK product
// may be keyed on either, and it should be managed if either one carries the prefix. The prefix is
// env-configurable rather than hardcoded so it can change without a code edit.
function isTgkManagedSku(pn: string | null | undefined, newSku?: string | null): boolean {
  const prefix = (Deno.env.get('BACKORDER_SKU_PREFIX') || 'TGK').trim().toUpperCase()
  if (!prefix) return true
  const a = String(pn || '').trim().toUpperCase()
  const b = String(newSku || '').trim().toUpperCase()
  return a.startsWith(prefix) || b.startsWith(prefix)
}
function isEligibleForBackorderSync(item: any): boolean {
  if (!item) return false
  if (!isTgkManagedSku(item.pn, item.new_sku)) return false
  if (item.discontinued || item.stage === 'dev') return false
  if (item.is_subassembly || isHWPackServer(item.pn)) return false
  if ((item.category || '') === 'Pre-Order') return false
  return true
}

// [v23.96] ALIAS RESOLUTION. The catalog keys every bill of materials on an item's CANONICAL pn, but the SKU a shipment or a
// sales line carries is the Shopify variant SKU: the item's new_sku when use_new_sku is set, and always upper-cased by the order
// webhook (the catalog has mixed-case part numbers such as TGK-Card-01). Looking a bill of materials up under that alias finds
// nothing, and "no BOM" is treated as "cannot be built" -- which is how an item that sold out but was still fully buildable
// got put on backorder on the website. Everything that asks "can this be built?" must resolve to the canonical item first.
async function resolveItem(raw: string): Promise<{ pn: string, new_sku: string | null } | null> {
  const v = String(raw || '').trim()
  if (!v) return null
  const esc = v.replace(/[\\%_]/g, (c) => '\\' + c) // LIKE wildcards must match literally
  const tries: Array<[string, string, boolean]> = [
    ['assemblies', 'pn', false], ['assemblies', 'new_sku', false], ['parts', 'pn', false], ['parts', 'new_sku', false],
    ['assemblies', 'pn', true], ['assemblies', 'new_sku', true], ['parts', 'pn', true], ['parts', 'new_sku', true],
  ]
  for (const [table, col, ci] of tries) {
    const q = db.from(table).select('pn,new_sku')
    const { data } = await (ci ? q.ilike(col, esc) : q.eq(col, v)).limit(1)
    if (data?.length) return { pn: data[0].pn, new_sku: data[0].new_sku || null }
  }
  return null
}
async function canonicalPn(raw: string): Promise<string> {
  const r = await resolveItem(raw)
  return r ? r.pn : String(raw || '').trim()
}
// alias -> canonical pn for the values in `list` that are some item's new_sku (a value that is itself a pn is left alone)
async function aliasToCanonical(list: string[]): Promise<Record<string, string>> {
  const out: Record<string, string> = {}
  const uniq = [...new Set((list || []).filter(Boolean))]
  if (!uniq.length) return out
  const isPn = new Set<string>()
  const { data: ap } = await db.from('assemblies').select('pn').in('pn', uniq)
  ;(ap || []).forEach((r: any) => isPn.add(r.pn))
  const { data: pp } = await db.from('parts').select('pn').in('pn', uniq)
  ;(pp || []).forEach((r: any) => isPn.add(r.pn))
  const rest = uniq.filter((x) => !isPn.has(x))
  if (!rest.length) return out
  const { data: an } = await db.from('assemblies').select('pn,new_sku').in('new_sku', rest)
  ;(an || []).forEach((r: any) => { if (r.new_sku) out[r.new_sku] = r.pn })
  const { data: pn2 } = await db.from('parts').select('pn,new_sku').in('new_sku', rest)
  ;(pn2 || []).forEach((r: any) => { if (r.new_sku && !(r.new_sku in out)) out[r.new_sku] = r.pn })
  return out
}

// [v23.114] PURCHASE KITS. A bill of materials can hold a kit line: one vendor part number that is really several parts (a sway bar kit = front bar, rear bar, 2 front bushings, 2 rear bushings).
// The ERP reads such a line as its parts everywhere (cost, can-I-build-it, packing, unpacking), so this function must too: a kit line has no stock of its own, and counting it as a part would read
// "none in stock" and put the finished product on backorder on the live site. Kit definitions live in the ERP's settings under purchase_kits: { kitPn: { items: [{ pn, qty }] } }.
let _kitCache: { at: number, map: Record<string, { pn: string, qty: number }[]> } | null = null
async function loadKitMap(): Promise<Record<string, { pn: string, qty: number }[]>> {
  if (_kitCache && Date.now() - _kitCache.at < 60000) return _kitCache.map
  const map: Record<string, { pn: string, qty: number }[]> = {}
  try {
    const { data } = await db.from('settings').select('value').eq('key', 'purchase_kits').limit(1)
    const v: any = data?.[0]?.value
    if (v && typeof v === 'object' && !Array.isArray(v)) for (const k of Object.keys(v)) {
      const items = Array.isArray(v[k]?.items) ? v[k].items.map((i: any) => ({ pn: String(i.pn || ''), qty: Number(i.qty) || 0 })).filter((i: any) => i.pn && i.qty > 0) : []
      if (items.length) map[k] = items
    }
  } catch (_) { /* no kits, or the settings table cannot be read: lines are used exactly as they are */ }
  _kitCache = { at: Date.now(), map }
  return map
}
// each kit line becomes the parts inside it (x the line's quantity); every other line passes through untouched
function expandKitRows(rows: any[], kits: Record<string, { pn: string, qty: number }[]>): any[] {
  if (!rows || !Object.keys(kits).length) return rows
  const out: any[] = []
  for (const r of rows) {
    const k = r && r.child_pn ? kits[String(r.child_pn)] : null
    if (!k || String(r.parent_pn) === String(r.child_pn)) { out.push(r); continue }
    const m = Number(r.qty) || 1
    for (const i of k) out.push({ ...r, child_pn: i.pn, qty: m * i.qty, item_type: 'part' })
  }
  return out
}
// [v23.115] The kit expansion now lives in ONE place in the database: the view bom_items_exploded (purchase_kits.sql) is the bill of materials with every kit line already replaced by the parts inside it,
// and the ERP, this function and the dealer portal all read it. Until that file has been run (or if the view cannot be read) this falls back to exactly what v23.114 did: the plain bom_items plus the kit
// definitions in the settings. The view is tried again every 5 minutes, so running the SQL later needs no redeploy.
let _explodedMissing = false
let _explodedMissingAt = 0
function explodedAvailable(): boolean { return !_explodedMissing || Date.now() - _explodedMissingAt > 300000 }
function noteExplodedError(error: any): void {
  if (/does not exist|schema cache|relation|PGRST20[0-9]|42P01/i.test(String((error && error.message) || '') + ' ' + String((error && error.code) || ''))) { _explodedMissing = true; _explodedMissingAt = Date.now() }
  else console.warn('[kits] exploded BOM read failed, using the plain BOM:', error && error.message)
}
async function readBomRows(parents: string[]): Promise<{ rows: any[], exploded: boolean }> {
  if (explodedAvailable()) {
    const { data, error } = await db.from('bom_items_exploded').select('parent_pn,child_pn,qty,item_type').in('parent_pn', parents)
    if (!error) { _explodedMissing = false; return { rows: data || [], exploded: true } }
    noteExplodedError(error)
  }
  const { data } = await db.from('bom_items').select('parent_pn,child_pn,qty,item_type').in('parent_pn', parents)
  return { rows: data || [], exploded: false }
}
// [v23.279] DOES THIS BILL-OF-MATERIALS LINE DECIDE WHETHER THE PRODUCT CAN BE BUILT? Boxes, labels, stickers and inserts never do. This is bomMaxBuild's own rule, moved here unchanged so the
// "what else shares this part?" recheck uses exactly the same one: a line that cannot change the answer is not worth re-checking a product for.
type PackInfo = { cat: string, desc: string, pk: boolean | null }
const NONRAW_SUPPLY_CATS = ['box', 'boxes', 'packaging', 'packing', 'carton', 'cartons', 'label', 'labels', 'shipping', 'bulk pieces', 'sticker', 'stickers', 'decal', 'decals', 'rebate', 'rebate card', 'rebate cards', 'marketing', 'insert', 'inserts', 'literature', 'card', 'cards', 'flyer', 'flyers', 'brochure', 'brochures']
const NONRAW_SUPPLY_KW = ['sticker', 'decal', 'rebate', 'flyer', 'brochure', 'mailer', 'pamphlet']
function bomLineCounts(pr: PackInfo | undefined, childPn: string, itemType: string): boolean {
  if (pr && pr.pk === true) return false    // marked as packaging on the part
  if (pr && pr.pk === false) return true    // marked as a real part on the part: no guess overrides it
  if (itemType === 'packaging') return false
  if (pr) {
    const c = pr.cat
    if (c) {
      const top = c.split('/')[0].trim()
      if (NONRAW_SUPPLY_CATS.includes(c) || NONRAW_SUPPLY_CATS.includes(top)) return false
    }
    if (NONRAW_SUPPLY_KW.some(k => pr.desc.includes(k) || childPn.toLowerCase().includes(k))) return false
  }
  return true
}
// What the rule above needs to know about each part, remembered for a minute. If it cannot be read the part counts as a real one: that only means more checking, never less.
const _packCache = new Map<string, { t: number, v: PackInfo | undefined }>()
async function packInfoOf(pns: string[]): Promise<Record<string, PackInfo | undefined>> {
  const now = Date.now(), out: Record<string, PackInfo | undefined> = {}, ask: string[] = []
  for (const p of new Set(pns)) { const c = _packCache.get(p); if (c && now - c.t < 60000) out[p] = c.v; else ask.push(p) }
  for (let i = 0; i < ask.length; i += 150) {
    const part = ask.slice(i, i + 150)
    let { data, error }: any = await db.from('parts').select('pn,category,description,is_packaging').in('pn', part)
    if (error) ({ data, error } = await db.from('parts').select('pn,category,description').in('pn', part))
    if (error) continue
    for (const p of (data || []) as any[]) out[p.pn] = { cat: (p.category || '').toLowerCase(), desc: (p.description || '').toLowerCase(), pk: p.is_packaging === true ? true : (p.is_packaging === false ? false : null) }
    for (const p of part) _packCache.set(p, { t: now, v: out[p] })
  }
  return out
}
async function bomMaxBuild(pn: string, netStock?: (pn: string, stock: number) => number): Promise<{ hasBOM: boolean, maxBuild: number }> {   // netStock (optional): what is left of an item's stock after open orders have claimed theirs
  pn = await canonicalPn(pn) // [v23.96] callers may hand us the Shopify SKU; the bill of materials is keyed by the canonical pn
  const bomOf: Record<string, { child_pn: string, qty: number, item_type: string }[]> = {}
  const childPns = new Set<string>()
  let frontier: string[] = [pn]; let depth = 0; const fetched = new Set<string>()
  while (frontier.length && depth <= 6) {
    const toFetch = frontier.filter(p => !fetched.has(p)); toFetch.forEach(p => fetched.add(p))
    if (!toFetch.length) break
    const _read = await readBomRows(toFetch)
    let rows: any[] = _read.rows
    // [v23.96] a BOM line may reference its part / sub-assembly by new_sku: map those to the canonical pn so stock and sub-BOMs are found
    const _kidAlias = await aliasToCanonical((rows || []).map((r: any) => r.child_pn))
    ;(rows || []).forEach((r: any) => { if (_kidAlias[r.child_pn]) r.child_pn = _kidAlias[r.child_pn] })
    if (!_read.exploded) rows = expandKitRows(rows, await loadKitMap())   // [v23.114] only the plain BOM still has kit lines in it
    toFetch.forEach(p => { if (!bomOf[p]) bomOf[p] = [] })
    const next: string[] = []
    ;(rows || []).forEach((r: any) => {
      (bomOf[r.parent_pn] = bomOf[r.parent_pn] || []).push({ child_pn: r.child_pn, qty: Number(r.qty) || 1, item_type: r.item_type })
      childPns.add(r.child_pn)
      if (r.item_type === 'assembly' || r.item_type === 'subassembly') next.push(r.child_pn)
    })
    frontier = next; depth++
  }
  if (!(bomOf[pn] || []).length) return { hasBOM: false, maxBuild: 0 }
  const allChildren = [...childPns]
  const partRec: Record<string, { stock: number, cat: string, desc: string, pk: boolean | null }> = {}
  const asmRec: Record<string, { oh: number }> = {}
  if (allChildren.length) {
    // [v23.107] the part's own Packaging setting (parts.is_packaging: true / false / not set) wins over every guess, exactly as in the ERP.
    // The column is optional: if it has not been added yet the read falls back and the category and keyword rules apply as before.
    let { data: prows, error: perr } = await db.from('parts').select('pn,total_unpckgd,category,description,is_packaging').in('pn', allChildren)
    if (perr) ({ data: prows } = await db.from('parts').select('pn,total_unpckgd,category,description').in('pn', allChildren))
    ;(prows || []).forEach((p: any) => { partRec[p.pn] = { stock: Number(p.total_unpckgd) || 0, cat: (p.category || '').toLowerCase(), desc: (p.description || '').toLowerCase(), pk: p.is_packaging === true ? true : (p.is_packaging === false ? false : null) } })
    const { data: arows } = await db.from('assemblies').select('pn,total_on_hand').in('pn', allChildren)
    ;(arows || []).forEach((a: any) => { asmRec[a.pn] = { oh: Number(a.total_on_hand) || 0 } })
  }
  if (netStock) {
    for (const k of Object.keys(partRec)) partRec[k].stock = Math.max(0, netStock(k, partRec[k].stock))
    for (const k of Object.keys(asmRec)) asmRec[k].oh = Math.max(0, netStock(k, asmRec[k].oh))
  }
  // [FIX] Ported from the ERP's shared isNonRawSupplyItem (index.html) - this used to check only
  // SUPPLY (Shipping/Bulk Pieces) plus a raw substring scan for 'box'/'packaging'/'shipping'
  // across the WHOLE category string. That missed PACK_CATS entries like "Boxes"/"Cartons"/
  // "Labels"/"Packing" entirely (no substring overlap with the three words checked), and missed
  // marketing/sticker/rebate-card categories altogether - meaning a product could be marked
  // backordered on the live Shopify storefront because a shipping carton or a rebate card ran
  // out, not because an actual component was missing. Also matches the client's fix for the
  // opposite failure mode: a raw substring check on the full category path would wrongly treat a
  // real part like "Products/Drivetrain/DUMPBOXES" as packaging purely because of a name
  // collision - matching only the exact full category or its top-level "Category/Subcategory"
  // segment avoids that.
  const inc = (i: { child_pn: string, item_type: string }): boolean => bomLineCounts(partRec[i.child_pn], i.child_pn, i.item_type)   // [v23.279] the rule itself is bomLineCounts, above
  const isSub = (i: { child_pn: string, item_type: string }): boolean => (i.child_pn in asmRec) || i.item_type === 'assembly' || i.item_type === 'subassembly'
  const ub = (node: string, d: number): number => {
    if (d > 6) return 0
    const bom = bomOf[node] || []; const per: number[] = []
    for (const i of bom) {
      if (!inc(i)) continue
      let avail: number
      if (isSub(i)) { const oh = (asmRec[i.child_pn]?.oh) || 0; const cap = ub(i.child_pn, d + 1); avail = oh + (cap === Infinity ? 0 : cap) }
      else { avail = (partRec[i.child_pn]?.stock) || 0 }
      per.push(i.qty > 0 ? Math.floor(avail / i.qty) : Infinity)
    }
    if (!per.length) return Infinity
    return Math.max(0, Math.min(...per))
  }
  const UB = ub(pn, 0)
  if (UB === Infinity) return { hasBOM: true, maxBuild: 1 }
  if (UB <= 0) return { hasBOM: true, maxBuild: 0 }
  const feasible = (N: number): boolean => {
    const partUsed: Record<string, number> = {}, subLeft: Record<string, number> = {}; let ok = true
    const explode = (node: string, count: number, d: number): void => {
      if (!ok || count <= 0) return
      if (d > 8) { ok = false; return }
      const bom = bomOf[node] || []
      for (const i of bom) {
        if (!ok) break
        if (!inc(i)) continue
        const need = count * (i.qty || 1); if (need <= 0) continue
        if (isSub(i)) {
          if (subLeft[i.child_pn] === undefined) subLeft[i.child_pn] = (asmRec[i.child_pn]?.oh) || 0
          const fromStock = Math.min(need, subLeft[i.child_pn]); subLeft[i.child_pn] -= fromStock
          const toBuild = need - fromStock
          if (toBuild > 0) { if (!(bomOf[i.child_pn] || []).length) { ok = false; return } explode(i.child_pn, toBuild, d + 1) }
        } else {
          partUsed[i.child_pn] = (partUsed[i.child_pn] || 0) + need
          const stock = (partRec[i.child_pn]?.stock) || 0
          if (partUsed[i.child_pn] > stock) { ok = false; return }
        }
      }
    }
    explode(pn, N, 0)
    return ok
  }
  let lo = 0, hi = UB
  while (lo < hi) { const mid = lo + Math.ceil((hi - lo) / 2); if (feasible(mid)) lo = mid; else hi = mid - 1 }
  return { hasBOM: true, maxBuild: lo }
}

// [FIX] A product deliberately put on a PRE-ORDER template in Shopify was still being forced into
// backorder by this automation. The only guard that existed was isEligibleForBackorderSync, which
// checks the ERP's OWN category field for the literal string 'Pre-Order' - so a product merchandised
// as pre-order purely on the Shopify side (its template_suffix set there, which is how it's actually
// done) had nothing stopping it: the variant got tracked, zeroed and stamped with a backorder ETA,
// overwriting the pre-order presentation the customer was meant to see.
// reconcileProductTemplate already refuses to touch a bespoke template ("custom template - not
// managed"), but that only ever protected the PRODUCT's template field - not the variant-level
// inventory/metafield writes that happen before it, which are what actually break a pre-order.
// This applies the same rule one level earlier and to the whole operation: if the product is
// sitting on any template that isn't the default or the backorder template, it is intentional
// merchandising (pre-order or otherwise) and the backorder automation leaves it completely alone,
// in BOTH directions - "revert to available" would untrack a pre-order variant just as wrongly.
function isManagedBackorderTemplate(templateSuffix: string | null | undefined): boolean {
  const cur = String(templateSuffix || '').trim().toLowerCase()
  const boTpl = (Deno.env.get('SHOPIFY_BACKORDER_TEMPLATE') || 'backorder').trim().toLowerCase()
  if (cur === '' || cur === 'default' || cur === 'default product') return true
  return cur === boTpl
}

// [v23.86] THE BACKORDER RULE, in one place (the ERP's decideBackorder() is the same three lines):
//   1. A SKU with stock on hand is NEVER on backorder, whatever the open orders say.
//   2. A SKU with none on hand is NOT on backorder if it can be built from its raw components. Packaging and supplies never count (a box can always be found).
//   3. Only a SKU with nothing on hand that cannot be built is on backorder. A manual hold (force_backorder) is the one deliberate exception.
// [v23.119 supersedes the note below] open orders DO reserve stock again, but an item that can still be built is never backordered just because its shelf stock is spoken for (see decideBackorder).
// [v23.119] RESERVED STOCK COUNTS: what open orders have already claimed is not for sale. On hand less reserved is what is left to sell; when that reaches 0 the item is on backorder UNLESS one more can still be built.
// [v23.120] maxBuild is what can be built AFTER every open order has claimed its parts down the whole bill of materials (bomMaxBuild with the net stock below), so "one more" is simply maxBuild >= 1. Same rule in the ERP's decideBackorder().
function decideBackorder(forced: boolean, onHand: number, hasBOM: boolean, maxBuild: number, reserved: number = 0): boolean {
  if (forced) return true
  const oh = Number(onHand) || 0, rs = Math.max(0, Number(reserved) || 0)
  if (oh - rs > 0) return false
  return !(hasBOM && maxBuild >= 1)
}
async function syncShopifyBackorder(pn: string, newOh: number, trigger: string = 'shipstation_webhook', opts: { onlyIfChanged?: boolean } = {}): Promise<void> {
  _lastSync = 'skipped'
  const { data: toggleRow } = await db.from('settings').select('value').eq('key', 'shopify_backorder_sync_enabled').limit(1)
  const syncEnabled = toggleRow?.[0]?.value
  if (syncEnabled === false || syncEnabled === 'false') {
    console.log('[SS->Shopify] sync disabled via ERP toggle - skipped for', pn)
    return
  }
  const canonPn = await canonicalPn(pn) // [v23.96] the item's real pn: bills of materials and stock are keyed on it, never on the Shopify SKU
  let { data: asmCheck } = await db.from('assemblies').select('pn,new_sku,use_new_sku,discontinued,stage,is_subassembly,category,force_backorder').eq('pn', canonPn).limit(1)
  if (!asmCheck?.length) { const _r = await db.from('assemblies').select('pn,new_sku,use_new_sku,discontinued,stage,is_subassembly,category,force_backorder').eq('new_sku', pn).limit(1); asmCheck = _r.data }
  const { data: partCheck } = asmCheck?.length ? { data: null } : await db.from('parts').select('pn,new_sku,use_new_sku,discontinued,category').eq('pn', canonPn).limit(1)
  const eligItem = asmCheck?.[0] || partCheck?.[0]
  if (!eligItem) {
    // No assemblies/parts record at all - a resale or drop-ship SKU the ERP neither builds nor
    // stocks. Previously this bypassed the gate entirely (the check was guarded on eligItem being
    // truthy), which is how non-TGK vendor products ended up managed by this automation.
    if (!isTgkManagedSku(pn)) {
      console.log('[SS->Shopify] skipped - no ERP catalog record and not a managed prefix SKU:', pn)
      return
    }
  } else if (!isEligibleForBackorderSync(eligItem)) {
    console.log('[SS->Shopify] skipped - not eligible (non-managed prefix/subassembly/hardware pack/pre-order/discontinued/dev):', pn)
    return
  }
  const shopSkuBO = (eligItem && eligItem.use_new_sku && eligItem.new_sku) ? eligItem.new_sku : pn
  if (shopSkuBO !== pn) console.log('[SS->Shopify] resolved canonical', pn, '-> variant SKU', shopSkuBO)
  const store = (Deno.env.get('SHOPIFY_STORE') || '').replace('https://', '').replace('http://', '')
  const key = Deno.env.get('SHOPIFY_KEY') || ''
  if (!store || !key) return
  let template = ''
  let ssRestock = ''
  const forcedBO = !!(eligItem && eligItem.force_backorder)
  if (forcedBO) {
    template = Deno.env.get('SHOPIFY_BACKORDER_TEMPLATE') || 'backorder'
    console.log('[SS->Shopify]', pn, 'FORCED on backorder by manual override')
  } else {
    // [v23.119] Left to sell = on hand less what open orders have reserved. While that is above 0 it is in stock. At 0 it is on backorder unless one more can still be built from its raw components
    // (packaging never counts, a manual hold always wins).
    const reserved = await openDemandFor(canonPn, eligItem?.new_sku)
    const oh0 = Number(newOh) || 0
    let hasBOM = false, maxBuild = 0
    if (oh0 - reserved <= 0) {
      const needOf = await reservedNeeds()   // what is left to build from once every open order has claimed its parts
      ;({ hasBOM, maxBuild } = await bomMaxBuild(canonPn, (p, stock) => stock - needOf(p)))
    }
    if (decideBackorder(false, newOh, hasBOM, maxBuild, reserved)) {
      template = Deno.env.get('SHOPIFY_BACKORDER_TEMPLATE') || 'backorder'
      const { data: rdRow } = await db.from('settings').select('value').eq('key', 'shopify_restock_days').limit(1)
      const rdDays = Number(rdRow?.[0]?.value) || 30
      ssRestock = new Date(Date.now() + rdDays * 86400000).toISOString().slice(0, 10)
    }
    console.log('[SS->Shopify]', pn, 'newOh='+newOh, 'reserved='+reserved, 'hasBOM='+hasBOM, 'maxBuild='+maxBuild, '->', template || '(in stock)', ssRestock ? 'restock:'+ssRestock : '')
  }
  try {
    const isBO = template !== ''
    const gqlTopErrorsBO:string[] = []
    const gqlBO = async (q: string) => {
      const r = await fetch('https://' + store + '/admin/api/2024-01/graphql.json', {method:'POST', headers:{'X-Shopify-Access-Token':key,'Content-Type':'application/json'}, body: JSON.stringify({query:q})}).then(x => x.json())
      if (r && Array.isArray(r.errors) && r.errors.length) r.errors.forEach((e:any)=>gqlTopErrorsBO.push(e?.message || JSON.stringify(e)))
      return r
    }
    const safeBO = shopSkuBO.replace(/"/g, '')
    const findBO = await gqlBO('{ productVariants(first: 10, query: "sku:' + safeBO + '") { edges { node { id sku inventoryQuantity inventoryPolicy inventoryItem { id tracked } product { id templateSuffix } metafield(namespace: "custom", key: "estimated_arrival_date") { value } } } } }')
    const edgesBO = findBO?.data?.productVariants?.edges || []
    const mBO = edgesBO.find((e:any) => (e.node.sku || '').trim().toUpperCase() === shopSkuBO.toUpperCase())
    if (!mBO) { console.warn('[SS->Shopify] no variant for SKU', shopSkuBO, '(from canonical ' + pn + ')'); return }
    // Pre-order (or any other bespoke template) is deliberate merchandising - never override it.
    if (!isManagedBackorderTemplate(mBO.node.product?.templateSuffix)) {
      console.log('[SS->Shopify] skipped', pn, '- product is on the "' + (mBO.node.product?.templateSuffix || '') + '" template (pre-order/custom), not managed by backorder automation')
      return
    }
    const vId = mBO.node.id
    const iId = mBO.node.inventoryItem?.id
    const pId = mBO.node.product?.id
    if (opts.onlyIfChanged) {
      // repair-only mode (order events and the audit job): leave Shopify and the sync log alone when it already matches
      const _bo = template !== ''
      const _actualBO = !!mBO.node.inventoryItem?.tracked && (Number(mBO.node.inventoryQuantity) || 0) <= 0
      if (_actualBO === _bo && (!_bo || mBO.node.inventoryPolicy === 'CONTINUE')) { _lastSync = 'unchanged'; return }
    }
    _lastSync = 'changed'
    const existingEtaBO = String(mBO.node.metafield?.value || '').trim()
    if (isBO && existingEtaBO) ssRestock = existingEtaBO
    if (isBO) {
      if (iId) {
        await gqlBO('mutation { inventoryItemUpdate(id: "' + iId + '", input: {tracked: true}) { userErrors { message } } }')
        await zeroAllLocations(gqlBO, iId)
      }
      const pBO = await gqlBO('mutation { productVariantsBulkUpdate(productId: "' + pId + '", variants: [{id: "' + vId + '", inventoryPolicy: CONTINUE}]) { productVariants { id inventoryPolicy } userErrors { field message } } }')
      const polBO = pBO?.data?.productVariantsBulkUpdate?.productVariants?.[0]?.inventoryPolicy || null
      const polErrsBO = (pBO?.data?.productVariantsBulkUpdate?.userErrors || []).map((u:any)=>u.message)
      if (polBO !== 'CONTINUE') {
        console.warn('[SS->Shopify] ' + pn + ': could NOT set inventoryPolicy CONTINUE (got ' + (polBO || 'null') + ')'
          + (polErrsBO.concat(gqlTopErrorsBO).length ? (' - Shopify said: ' + polErrsBO.concat(gqlTopErrorsBO).join(' | ')) : '')
          + ' -- untracking variant so it stays orderable. Check the write_products API scope.')
        if (iId) await gqlBO('mutation { inventoryItemUpdate(id: "' + iId + '", input: {tracked: false}) { userErrors { message } } }')
        template = ''
        ssRestock = ''
      } else if (ssRestock) {
        await gqlBO('mutation { metafieldsSet(metafields: [{ownerId: "' + vId + '", namespace: "custom", key: "estimated_arrival_date", value: "' + ssRestock + '", type: "single_line_text_field"}]) { userErrors { message } } }')
      }
    } else {
      if (iId) await gqlBO('mutation { inventoryItemUpdate(id: "' + iId + '", input: {tracked: false}) { userErrors { message } } }')
      await gqlBO('mutation { productVariantsBulkUpdate(productId: "' + pId + '", variants: [{id: "' + vId + '", inventoryPolicy: CONTINUE}]) { productVariants { id inventoryPolicy } userErrors { field message } } }')
      await gqlBO('mutation { metafieldsSet(metafields: [{ownerId: "' + vId + '", namespace: "custom", key: "estimated_arrival_date", value: " ", type: "single_line_text_field"}]) { userErrors { message } } }')
    }
    console.log('[SS->Shopify] variant', pn, isBO ? '-> backorder' : '-> available')
    if (pId) await reconcileProductTemplate(gqlBO, pId)
    const ssRestockDate = ssRestock || ''
    try {
      const { maxBuild: logMaxBuild } = await bomMaxBuild(canonPn)
      await db.from('shopify_sync_log').insert({ pn: canonPn, action: isBO ? 'backorder' : 'reverted', trigger_source: trigger, new_oh: newOh, max_build: logMaxBuild || null, restock_date: ssRestockDate || null })
    } catch (e) { console.warn('[SS->Shopify] log insert failed:', e) }
  } catch (e) {
    console.warn('[SS->Shopify] error for', pn, e)
  }
}

// [v23.95] Re-check the finished goods built from a part whose stock just changed.
// This used to look only at the part's DIRECT parents and skip any parent that is not itself a sellable finished good, so a
// finished good built from sub-assemblies (finished good -> 12-0001 / 12-0002 -> raw parts) was never re-checked when its raw
// parts changed. Now it keeps climbing through every parent that is not a finished good (sub-assemblies, hardware packs,
// anything not Shopify-managed) until it reaches the finished goods, and keeps going above a finished good too (bundles).
// [v23.96] The part is resolved to its canonical item first, and the BOM is searched under every name it may be stored by.
async function cascadeShopifyBackorder(childPn: string, seen: Set<string> = new Set(), opts: { onlyIfChanged?: boolean, cap?: number, stopAt?: number } = {}): Promise<void> {
  if (opts.stopAt && Date.now() > opts.stopAt) return   // [v23.279] out of time: the 10-minute backorder audit covers whatever is left
  const it = await resolveItem(childPn)
  const canon = it ? it.pn : childPn
  if (seen.has(canon) || seen.size > (opts.cap || 60)) return
  seen.add(canon)
  const keys = [...new Set([childPn, canon, ...(it && it.new_sku ? [it.new_sku] : [])])]
  let boms: any[] | null = null
  if (explodedAvailable()) {   // [v23.115] the exploded view lists a part inside a kit as a child of the product, so the parents are found directly
    const r = await db.from('bom_items_exploded').select('parent_pn,child_pn,item_type').in('child_pn', keys)
    if (!r.error) boms = r.data || []; else noteExplodedError(r.error)
  }
  if (boms === null) {   // the view is not there: the plain BOM, plus the kits that contain the part (as in v23.114)
    const kits = await loadKitMap(); for (const kp of Object.keys(kits)) if (kits[kp].some((i) => keys.includes(i.pn))) keys.push(kp)
    const r = await db.from('bom_items').select('parent_pn,child_pn,item_type').in('child_pn', keys); boms = r.data || []
  }
  // [v23.279] a box or a label is in nearly every product and never decides whether one can be built, so nothing above such a line needs checking
  const info = boms.length ? (await packInfoOf([canon]))[canon] : undefined
  boms = boms.filter((b: any) => bomLineCounts(info, canon, b.item_type))
    const parentPns = [...new Set((boms || []).map((b: any) => b.parent_pn))]
  if (!parentPns.length) return
  const { data: parents } = await db.from('assemblies').select('pn,new_sku,total_on_hand,discontinued,stage,is_subassembly,category').in('pn', parentPns)
  for (const parent of (parents || [])) {
    if (opts.stopAt && Date.now() > opts.stopAt) return
    if (isEligibleForBackorderSync(parent) && !seen.has('S:' + parent.pn)) {
      seen.add('S:' + parent.pn)
      if ((Number(parent.total_on_hand) || 0) - (await openDemandFor(parent.pn, (parent as any).new_sku)) <= 0) await syncShopifyBackorder(parent.pn, parent.total_on_hand || 0, 'shipstation_webhook', opts.onlyIfChanged ? { onlyIfChanged: true } : {})   // [v23.86] only a finished good with nothing on hand can change state when a component's stock changes
    }
    await cascadeShopifyBackorder(parent.pn, seen, opts)
  }
}

// [v23.120] An order placed, cancelled or edited changes what is claimed of every part inside the product it is for, so every OTHER product that shares one of those parts may have just gone on (or come off) backorder.
// Walks down from the product to its parts and sub-assemblies and re-checks everything that uses them; only what actually changed is written to Shopify.
async function recheckSharedParts(pn: string, stopAt?: number): Promise<void> {
  const kids = new Set<string>(); let frontier = [await canonicalPn(pn)]; let depth = 0
  while (frontier.length && depth <= 6) {
    const read = await readBomRows(frontier)
    let rows: any[] = read.rows || []
    if (!read.exploded) rows = expandKitRows(rows, await loadKitMap())
    const alias = await aliasToCanonical(rows.map((r: any) => r.child_pn))
    const info = await packInfoOf(rows.map((r: any) => alias[r.child_pn] || r.child_pn))   // [v23.279] packaging is left out: see bomLineCounts
    const next: string[] = []
    for (const r of rows) { const c = alias[r.child_pn] || r.child_pn; if (!bomLineCounts(info[c], c, r.item_type)) continue; if (!kids.has(c)) { kids.add(c); next.push(c) } }
    frontier = next; depth++
  }
  const seen = new Set<string>([await canonicalPn(pn), 'S:' + (await canonicalPn(pn))])
  for (const c of [...kids].slice(0, 80)) await cascadeShopifyBackorder(c, seen, { onlyIfChanged: true, cap: 400, stopAt })
}

async function deductForShipment(pn: string, qty: number, tracking: string, orderRef: string, lineId?: string): Promise<boolean> {
  // [v23.102] The duplicate guard used to be pn + tracking only, so two orders combined in one box (same SKU, one tracking number)
  // looked like one deduction delivered twice and the second was skipped. It now includes the sales line (or the order when there
  // is no line), and the history reason carries a short line marker so each line's deduction is recognisable on its own.
  const baseReason = 'Shipped via ShipStation ' + orderRef + ' ' + tracking
  const reason = baseReason + (lineId ? ' [line ' + String(lineId).slice(0, 8) + ']' : '')
  // [AUDIT] Manual ERP orders created before ERP v23.62 had stock taken at creation. Don't take it twice.
  try {
    const { data: mc } = await db.from('inv_corrections').select('id').eq('source', 'manual').eq('pn', pn).eq('reason', 'Manual ERP order ' + orderRef).limit(1)
    if (mc?.length) {
      const { data: un } = await db.from('inv_corrections').select('id').eq('source', 'unship').eq('pn', pn).ilike('reason', '%order ' + orderRef + ' reverted%').limit(1)
      if (!un?.length) { console.log('[SS] skip deduct', pn, orderRef, '- manual ERP order, stock already taken at creation'); _lastDeduct = 'manual'; return false }
    }
  } catch (e) { console.warn('[SS] manual-order check failed', e) }
  if (tracking) {
    // Deductions made before v23.102 used the old key and the plain reason: recognise them so a retry can never take stock twice.
    try {
      const { data: priorSame } = await db.from('inv_corrections').select('id').eq('source', 'shipment').eq('pn', pn).in('reason', lineId ? [baseReason, reason] : [reason]).limit(1)
      if (priorSame?.length) { console.log('[SS] Already deducted', pn, 'for', orderRef, tracking, '- skipping (idempotent)'); _lastDeduct = 'duplicate'; return false }
    } catch (e) { console.warn('[SS] prior-deduction check failed', e) }
    const dedupKey = 'shipment|' + pn + '|' + tracking + '|' + (lineId || orderRef)
    try {
      const { data: rpcRes, error: rpcErr } = await db.rpc('apply_shipment_deduction', {
        p_pn: pn, p_qty: qty, p_dedup_key: dedupKey, p_reason: reason, p_source: 'shipment'
      })
      if (!rpcErr) {
        const row = Array.isArray(rpcRes) ? rpcRes[0] : rpcRes
        if (row && row.applied === false) {
          console.log('[SS]', pn, 'tracking', tracking, '-> not applied (' + (row.kind || 'duplicate') + ') - skipping')
          _lastDeduct = 'duplicate'
          return false
        }
        if (row && row.applied === true) {
          console.log('[SS] Deducted', qty, 'of', pn, 'on', orderRef, '| atomic |', row.kind, 'on_hand:', row.prev_qty, '->', row.new_qty)
          _needCache = null
  _lastDeduct = 'deducted' // stock is down - a Shopify sync error below must not mark this as a failed deduction
          if (Number(row.prev_qty) < qty) await logEdgeError('Shipment of ' + qty + ' x ' + pn + ' (' + orderRef + ') was more than the ' + row.prev_qty + ' on hand: stock floored at 0 and ' + (qty - Number(row.prev_qty)) + ' went to backorder. Count this item - it usually means a count error or a build that was never recorded.')
          try { await syncShopifyBackorder(pn, Number(row.new_qty)); if (row.kind === 'part') await cascadeShopifyBackorder(pn) } catch (e) { console.warn('[SS] Shopify sync after deduction failed', e) }
          return true
        }
      } else {
        console.warn('[SS] apply_shipment_deduction unavailable (' + rpcErr.message + ') - falling back to non-atomic path. Run migration-atomic-shipment-deduction.sql to close the concurrency gap.')
      }
    } catch (e) {
      console.warn('[SS] apply_shipment_deduction threw - falling back to non-atomic path:', e)
    }
  }
  if (tracking) {
    const { data: dup } = await db.from('inv_corrections')
      .select('id').eq('source', 'shipment').eq('pn', pn)
      .in('reason', lineId ? [baseReason, reason] : [reason]).limit(1)
    if (dup?.length) {
      console.log('[SS] Already deducted', pn, 'for tracking', tracking, '- skipping (idempotent)')
      _lastDeduct = 'duplicate'
      return false
    }
  }
  let { data: asms } = await db.from('assemblies').select('id').eq('pn', pn).limit(1)
  if (!asms?.length) { const _r = await db.from('assemblies').select('id').eq('new_sku', pn).limit(1); asms = _r.data }
  const asm = asms?.[0]
  let prt: any = null
  if (!asm) {
    let { data: prts } = await db.from('parts').select('id').eq('pn', pn).limit(1)
    if (!prts?.length) { const _r = await db.from('parts').select('id').eq('new_sku', pn).limit(1); prts = _r.data }
    prt = prts?.[0] || null
  }
  if (!asm && !prt) {
    console.warn('[SS] SKU not found in parts or assemblies - no deduction:', pn)
    _lastDeduct = 'notfound'
    return false
  }
  const kind: 'assembly' | 'part' = asm ? 'assembly' : 'part'
  const res = await stockDelta(kind, String((asm || prt).id), -qty)
  if (!res) {
    console.error('[SS] stock update FAILED for', pn)
    _lastDeduct = 'failed'
    return false
  }
  await db.from('inv_corrections').insert({ pn, previous_qty: res.prev, new_qty: res.next, adjustment: -qty, reason, source: 'shipment' })
  console.log('[SS] Deducted', qty, 'of', pn, '(' + kind + ') on', orderRef, '| on_hand:', res.prev, '->', res.next)
  if (res.prev < qty) await logEdgeError('Shipment of ' + qty + ' x ' + pn + ' (' + orderRef + ') was more than the ' + res.prev + ' on hand: stock floored at 0 and the shortfall went to backorder. Count this item.')
  _needCache = null
  _lastDeduct = 'deducted' // stock is down - a Shopify sync error below must not mark this as a failed deduction
  try { await syncShopifyBackorder(pn, res.next); if (kind === 'part') await cascadeShopifyBackorder(pn) } catch (e) { console.warn('[SS] Shopify sync after deduction failed', e) }
  return true
}


// ---- scheduled job: compare Shopify availability with the ERP and repair drift --------------------------------------------
// Looks at the items most likely to be wrong: everything the sync log last put on backorder, and every finished good with nothing on hand. A cursor (settings.backorder_audit_cursor) walks the list a few at a time, so one run stays short.
async function backorderAudit(limit: number): Promise<any> {
  const out: any = { candidates: 0, examined: 0, repaired: 0, unchanged: 0, skipped: 0, errors: 0, cursor: 0 }
  const cand = new Set<string>()
  const { data: logRows } = await db.from('shopify_sync_log').select('pn,action,created_at').order('created_at', { ascending: false }).limit(4000)
  const seen = new Set<string>()
  for (const r of (logRows || []) as any[]) {
    if (!r.pn || seen.has(r.pn)) continue
    seen.add(r.pn)
    if (r.action === 'backorder' || r.action === 'partial') cand.add(r.pn)
  }
  // [v23.86] plus every finished good with nothing on hand: those are the only ones that can be on backorder, and one that can no longer be built (or
  // can be built again) needs its state checked. Open orders no longer matter.
  try {
    const { data: zero } = await db.from('assemblies').select('pn,new_sku,discontinued,stage,is_subassembly,category,total_on_hand').lte('total_on_hand', 0).limit(5000)
    for (const r of (zero || []) as any[]) { if (isEligibleForBackorderSync(r)) cand.add(r.pn) }
    // [v23.119] and every finished good whose open orders have reserved all of what is on the shelf
    const { data: openRows } = await db.from('sales').select('pn').or('fulfillment_status.is.null,fulfillment_status.in.(Open,Packed,Partial,partial)').limit(20000)
    const openPns = [...new Set((openRows || []).map((r: any) => String(r.pn || '')).filter(Boolean))]
    for (let i = 0; i < openPns.length; i += 200) {
      const { data: fg } = await db.from('assemblies').select('pn,new_sku,discontinued,stage,is_subassembly,category,total_on_hand').or('pn.in.(' + openPns.slice(i, i + 200).map((x) => '"' + x.replace(/"/g, '') + '"').join(',') + '),new_sku.in.(' + openPns.slice(i, i + 200).map((x) => '"' + x.replace(/"/g, '') + '"').join(',') + ')')
      for (const r of (fg || []) as any[]) { if (isEligibleForBackorderSync(r)) cand.add(r.pn) }
    }
  } catch (e) { console.warn('[SS] backorder_audit: zero-stock lookup failed', e) }
  const list = [...cand].sort()
  out.candidates = list.length
  let cursor = 0
  try { const { data } = await db.from('settings').select('value').eq('key', 'backorder_audit_cursor').limit(1); cursor = Number(data?.[0]?.value) || 0 } catch (_) { /* start at 0 */ }
  if (cursor >= list.length) cursor = 0
  const slice = list.slice(cursor, cursor + limit)
  for (const pn of slice) {
    try {
      const it = await onHandOf(pn)
      if (!it) { out.skipped++; continue }
      _lastSync = ''
      await syncShopifyBackorder(pn, it.oh, 'backorder_audit', { onlyIfChanged: true })
      out.examined++
      if (_lastSync === 'changed') out.repaired++
      else if (_lastSync === 'unchanged') out.unchanged++
      else out.skipped++
    } catch (e) { out.errors++; console.warn('[SS] backorder_audit failed for', pn, e) }
    await new Promise((r) => setTimeout(r, 350)) // stay well inside Shopify's request limits
  }
  out.cursor = cursor + slice.length >= list.length ? 0 : cursor + slice.length
  try { await db.from('settings').upsert({ key: 'backorder_audit_cursor', value: out.cursor }, { onConflict: 'key' }) } catch (_) { /* best effort */ }
  if (out.repaired) await logEdgeError('backorder_audit repaired ' + out.repaired + ' Shopify availability setting(s) that had drifted from the ERP')
  return out
}

// ---- scheduled job: voided labels --------------------------------------------------------------------------------------
// SHIP_NOTIFY fires when a label is CREATED, so an order is marked Shipped and its stock taken at that moment. Voiding the label
// (wrong address, rate shopping, cancelled order) sends no webhook, so nothing used to put either back.
// For every recently voided label: if an ERP line still points at it and no other live label covers that line, the line goes
// back to Open and exactly what was deducted under that label is returned to stock. A re-label that already replaced the
// tracking number is left alone (the goods did ship, under the new label). Split-order children and lines where only part
// of the quantity was voided are reported for a human instead of guessed at.
async function deductionTakenFor(line: any, tracking: string): Promise<{ qty: number, keys: string[] }> {
  const it = await resolveItem(line.pn)
  const keys = [...new Set([line.pn, it?.pn, it?.new_sku].filter(Boolean) as string[])]
  const { data } = await db.from('inv_corrections').select('adjustment,reason').eq('source', 'shipment').in('pn', keys).ilike('reason', '%' + tracking + '%')
  const marker = '[line ' + String(line.id).slice(0, 8) + ']'
  let qty = 0
  for (const r of (data || []) as any[]) {
    const why = String(r.reason || '')
    if (why.includes('[line ') && !why.includes(marker)) continue // another line's deduction under the same label
    qty += Math.max(0, -(Number(r.adjustment) || 0))
  }
  return { qty, keys }
}
async function voidSweep(): Promise<any> {
  const out: any = { shipments_checked: 0, voided_found: 0, unshipped: 0, repointed: 0, stock_restored_lines: 0, needs_a_human: 0, errors: 0 }
  if (!Deno.env.get('SS_KEY')) return { error: 'SS_KEY or SS_SECRET not set' }
  const auth = ssAuth()
  const norm = (s: any) => String(s || '').trim().toUpperCase()
  const since = new Date(Date.now() - 4 * 86400000).toISOString().slice(0, 10)
  const voids: any[] = []
  for (let page = 1; page <= 4; page++) {
    const r = await fetch('https://ssapi.shipstation.com/shipments?shipDateStart=' + since + '&pageSize=500&page=' + page + '&includeShipmentItems=true', { headers: { Authorization: 'Basic ' + auth } })
    if (!r.ok) return { error: 'ShipStation error ' + r.status }
    const d = await r.json()
    for (const sh of (d.shipments || [])) { out.shipments_checked++; if (sh.voided && sh.trackingNumber) voids.push(sh) }
    if (page >= (d.pages || 1)) break
  }
  out.voided_found = voids.length
  for (const v of voids.slice(0, 40)) {
    try {
      const rawNum = stripHash(v.orderNumber || '')
      if (!rawNum || rawNum.startsWith('SHERROR-') || rawNum.startsWith('WARRANTY-')) continue
      const tracking = String(v.trackingNumber)
      const { num, viaSplit } = await resolveShipmentOrder(rawNum, v)
      if (!num) continue
      const { data: pointing } = await db.from('sales').select('id,pn,qty,fulfillment_status,tracking_number,qty_shipped,shopify_line_item_id')
        .eq('order_number', num).eq('tracking_number', tracking).in('fulfillment_status', ['Shipped', 'Partial'])
      if (!pointing || !pointing.length) continue // nothing points at the voided label any more
      if (viaSplit) { await logEdgeError('Label ' + tracking + ' on split-order child ' + rawNum + ' (ERP order ' + num + ') was voided - put the order back by hand'); out.needs_a_human++; continue }
      // live (non-voided) labels for the same order
      const lr = await fetch('https://ssapi.shipstation.com/shipments?orderNumber=' + encodeURIComponent(rawNum) + '&pageSize=100&includeShipmentItems=true', { headers: { Authorization: 'Basic ' + auth } })
      const live: any[] = lr.ok ? ((await lr.json()).shipments || []).filter((s: any) => !s.voided && s.trackingNumber && s.trackingNumber !== tracking) : []
      const aliasPns = [...new Set([...(pointing as any[]).map((l) => l.pn), ...live.flatMap((s: any) => (s.shipmentItems || []).map((i: any) => i.sku))].filter(Boolean))] as string[]
      const canon = await buildCanonMap(aliasPns)
      for (const line of pointing as any[]) {
        const covers = (s: any) => (s.shipmentItems || []).filter((i: any) => {
          const k = String(i?.lineItemKey ?? '').trim()
          return (k && line.shopify_line_item_id != null && k === String(line.shopify_line_item_id).trim()) || (i?.sku && canon(i.sku) === canon(line.pn))
        })
        const coverShip = live.find((s) => covers(s).length)
        if (coverShip) {
          const liveQty = live.reduce((n, s) => n + covers(s).reduce((m: number, i: any) => m + ssItemQty(i), 0), 0)
          const needed = Number(line.qty_shipped) > 0 ? Number(line.qty_shipped) : (Number(line.qty) || 1)
          if (liveQty < needed) { await logEdgeError('Order ' + num + ' ' + line.pn + ': label ' + tracking + ' was voided but other labels cover only ' + liveQty + ' of ' + needed + ' shipped - correct stock and the line by hand'); out.needs_a_human++; continue }
          await db.from('sales').update({ tracking_number: coverShip.trackingNumber, carrier: (coverShip.carrierCode || '').toUpperCase() }).eq('id', line.id).eq('tracking_number', tracking)
          out.repointed++
          continue
        }
        // nothing live covers it: claim the line first (the tracking guard makes this safe against a second sweep), then put the stock back
        const claim = await db.from('sales').update({ fulfillment_status: 'Open', tracking_number: null, carrier: null, shipped_at: null, deduct_pending: false, is_split_shipment: false })
          .eq('id', line.id).eq('tracking_number', tracking).select('id')
        if (!claim.data || !claim.data.length) continue
        await setLineQtyCols(line.id, { qty_shipped: 0, deduct_qty: null })
        out.unshipped++
        const { qty, keys } = await deductionTakenFor(line, tracking)
        if (qty <= 0) continue // never deducted (still pending, or shipped from stock the ERP never counted)
        const { data: already } = await db.from('inv_corrections').select('id').eq('source', 'unship').in('pn', keys).ilike('reason', '%voided%' + tracking + '%').limit(1)
        if (already && already.length) continue
        const item = await resolveItem(line.pn)
        const target = item ? await onHandOf(item.pn) : null
        if (!target) { await logEdgeError('Voided label ' + tracking + ': ' + line.pn + ' put back to Open but stock could not be restored (item not found) - add ' + qty + ' back by hand'); out.needs_a_human++; continue }
        const res = await stockDelta(target.kind, target.id, qty)
        if (!res) { await logEdgeError('Voided label ' + tracking + ': ' + line.pn + ' put back to Open but the stock restore FAILED - add ' + qty + ' back by hand'); out.errors++; continue }
        await db.from('inv_corrections').insert({ pn: target.row.pn, previous_qty: res.prev, new_qty: res.next, adjustment: qty, reason: 'Label voided - order ' + num + ' reverted (tracking ' + tracking + ')', source: 'unship' })
        out.stock_restored_lines++
        try { await syncShopifyBackorder(target.row.pn, res.next, 'void_sweep'); if (target.kind === 'part') await cascadeShopifyBackorder(target.row.pn) } catch (e) { console.warn('[SS] Shopify sync after void restore failed', e) }
      }
    } catch (e) { out.errors++; console.warn('[SS] void_sweep failed on', v?.orderNumber, e) }
  }
  if (out.unshipped || out.needs_a_human) await logEdgeError('void_sweep: ' + out.unshipped + ' line(s) put back to Open after a voided label, ' + out.stock_restored_lines + ' stock restore(s), ' + out.needs_a_human + ' needing a human')
  return out
}

// [v23.77 #1] Who may call this function's ACTIONS (webhooks are separate and never gated). Mode comes from
// the EDGE_AUTH_MODE secret: 'log' (default - allow, but record every call without an ERP login in error_log
// so you can see which tool still needs updating), 'enforce' (refuse them), 'off'.
const EDGE_BUILD = 'v23.279'
const _gateLogged: Record<string, number> = {}
function isShipStationUrl(raw: string): boolean {
  try {
    const u = new URL(raw)
    return u.protocol === 'https:' && /^ssapi\d*\.shipstation\.com$/.test(u.hostname) && !u.port && !u.username && !u.password
  } catch (_) { return false }
}

async function authGate(req: Request, fn: string, action: string): Promise<Response | null> {
  const mode = (Deno.env.get('EDGE_AUTH_MODE') || 'log').toLowerCase()
  if (mode === 'off') return null
  const tok = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '')
  if (tok && tok === (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '')) return null // [v23.98] the server's own scheduled jobs (ops-cron)
  let ok = false
  if (tok) { try { const r = await db.auth.getUser(tok); ok = !!(r && r.data && r.data.user) } catch (_) { ok = false } }
  if (ok) return null
  const origin = req.headers.get('origin') || req.headers.get('referer') || 'no origin'
  const key = action + '|' + origin
  if (!_gateLogged[key] || Date.now() - _gateLogged[key] > 3600000) { // at most once an hour per action+caller
    _gateLogged[key] = Date.now()
    try { await db.from('error_log').insert({ page: fn, app_version: 'edge ' + fn + ' ' + EDGE_BUILD, message: (mode === 'enforce' ? 'Refused' : 'Allowed (log mode)') + ' call without an ERP login: action "' + action + '" from ' + origin }) } catch (_) { /* logging must never block */ }
  }
  if (mode === 'enforce') return new Response(JSON.stringify({ error: 'Not signed in to the ERP - request refused' }), { status: 401, headers: { ...CORS, 'Content-Type': 'application/json' } })
  return null
}

// [v23.106] The full hold sync, unchanged, as a function: the 5-minute job and the quick hold_poll check below both run it.
async function holdSyncCore(): Promise<Response> {
    const auth = ssAuth()
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY or SS_SECRET not set' }, 400)
    const orderMap = await buildOrderMap()
    const norm = (s: string) => (s || '').trim().toUpperCase()

    // Fetch every on_hold and awaiting_shipment order up front (same two calls as before, just
    // collected before processing instead of interleaved) so every SKU seen anywhere can be
    // canonicalized in one batch pass before any matching happens.
    let page = 1, totalPages = 1
    const onHoldOrders: any[] = []
    while (page <= totalPages) {
      const res = await fetch('https://ssapi.shipstation.com/orders?orderStatus=on_hold&pageSize=500&page=' + page, { headers: { Authorization: 'Basic ' + auth } })
      if (!res.ok) return json({ error: 'ShipStation error ' + res.status }, 502)
      const data = await res.json()
      totalPages = data.pages || 1
      onHoldOrders.push(...(data.orders || []))
      page++
    }
    let rPage = 1, rTotalPages = 1
    const awaitingOrders: any[] = []
    while (rPage <= rTotalPages) {
      const relRes = await fetch('https://ssapi.shipstation.com/orders?orderStatus=awaiting_shipment&pageSize=500&page=' + rPage, { headers: { Authorization: 'Basic ' + auth } })
      if (!relRes.ok) break
      const relData = await relRes.json()
      rTotalPages = relData.pages || 1
      awaitingOrders.push(...(relData.orders || []))
      rPage++
    }

    // [FIX] Root cause confirmed on order #10497 via a live comparison: ShipStation's item list
    // was NOT truncated or reordered between endpoints (ruled that out first) - the actual bug
    // was comparing ShipStation's reported SKU directly against the raw sales.pn string. This
    // ERP has a known, previously-documented legacy-pn/new_sku duality on its own TGK-numbered
    // catalog (9 SKUs already flagged with a mismatch between the two fields). A sales row's pn
    // was captured verbatim from Shopify at order-creation time under WHICHEVER alias was live
    // then; if the underlying variant's SKU has since been repointed to the other alias,
    // ShipStation can report that line under a different string than what sales.pn still holds.
    // The two vendor drop-ship SKUs that released correctly aren't part of this catalog at all
    // (no assemblies/parts record, so no duality) - which is exactly why only they matched a
    // plain string comparison. Resolving both sides to the assembly/part's canonical pn before
    // comparing - same alias-resolution pattern deductForShipment and shopify-orders.ts's
    // fulfillment-mirroring already use elsewhere - fixes this regardless of which alias either
    // side happens to report.
    const allOrders = [...onHoldOrders, ...awaitingOrders]
    const rawSkuSet = new Set<string>()
    for (const o of allOrders) for (const i of (o.items || [])) {
      const sk = (i.sku || i.name || '').trim()
      if (sk) rawSkuSet.add(sk)
    }
    const involvedOrderNums = new Set(allOrders.map((o: any) => stripHash(o.orderNumber || '')))
    for (const num of involvedOrderNums) for (const l of (orderMap[num] || [])) if (l.pn) rawSkuSet.add(l.pn)
    const skuList = [...rawSkuSet]
    const canonMap: Record<string, string> = {}
    const chunk = <T,>(arr: T[], n: number): T[][] => { const out: T[][] = []; for (let i = 0; i < arr.length; i += n) out.push(arr.slice(i, i + n)); return out }
    for (const c of chunk(skuList, 200)) {
      const { data: a1 } = await db.from('assemblies').select('pn').in('pn', c)
      ;(a1 || []).forEach((r: any) => { canonMap[norm(r.pn)] = r.pn })
      const { data: a2 } = await db.from('assemblies').select('pn,new_sku').in('new_sku', c)
      ;(a2 || []).forEach((r: any) => { if (r.new_sku) canonMap[norm(r.new_sku)] = r.pn })
      const { data: p1 } = await db.from('parts').select('pn').in('pn', c)
      ;(p1 || []).forEach((r: any) => { if (!(norm(r.pn) in canonMap)) canonMap[norm(r.pn)] = r.pn })
      const { data: p2 } = await db.from('parts').select('pn,new_sku').in('new_sku', c)
      ;(p2 || []).forEach((r: any) => { if (r.new_sku && !(norm(r.new_sku) in canonMap)) canonMap[norm(r.new_sku)] = r.pn })
    }
    // Falls back to the normalized raw string itself when nothing matched (e.g. drop-ship SKUs
    // with no assemblies/parts record at all) - identical to today's behavior for those.
    const canon = (raw: string): string => { const n = norm(raw); return canonMap[n] || n }

    let markedHold = 0, markedOpen = 0
    const stillOnHoldLineIds = new Set<string>()
    // [v23.104] Orders combined in ShipStation carry a number the ERP does not know, so the number-based matching below never saw
    // their lines and they stayed On Hold for good. Every item still carries its Shopify line item id: find the lines by that too.
    const byKey = new Map<string, any>()
    const _keys = new Set<string>()
    for (const o of allOrders) for (const i of (o.items || [])) { const k = String(i?.lineItemKey ?? '').trim(); if (k.length >= 8) _keys.add(k) }
    const _keyList = [..._keys]
    for (let i = 0; i < _keyList.length; i += 150) {
      let { data: kl, error: kerr } = await db.from('sales').select('id,order_number,pn,fulfillment_status,shopify_line_item_id,qty_shipped,is_split_shipment').in('shopify_line_item_id', _keyList.slice(i, i + 150))
      if (kerr) ({ data: kl, error: kerr } = await db.from('sales').select('id,order_number,pn,fulfillment_status,shopify_line_item_id').in('shopify_line_item_id', _keyList.slice(i, i + 150)))
      if (kerr) break
      for (const l of (kl || []) as any[]) if (l.shopify_line_item_id != null) byKey.set(String(l.shopify_line_item_id).trim(), l)
    }
    const linesByKey = (order: any): any[] => (order.items || []).map((i: any) => byKey.get(String(i?.lineItemKey ?? '').trim())).filter(Boolean)
    for (const order of onHoldOrders) {
      const rawNum = stripHash(order.orderNumber || '')
      const lines = orderMap[rawNum] || []
      const heldCanonSkus = new Set((order.items || []).map((i: any) => canon((i.sku || i.name || '').trim())).filter(Boolean))
      // [FIX] The protection set used to be built from the same Open/Packed-filtered list as the
      // write below, so a line ALREADY On Hold was never protected. On the run after a line was
      // held, it fell outside the set, the release pass saw it matching a ready sibling record,
      // and released it - then the following run held it again. It alternated every 5 minutes.
      // Every line an on-hold record contains is protected, whatever its current status; only the
      // WRITE is limited to lines that are not already held.
      lines.filter((l: any) => heldCanonSkus.has(canon(l.pn || ''))).forEach((l: any) => stillOnHoldLineIds.add(l.id as string))
      const ids = lines.filter((l: any) => HOLDABLE.includes(l.fulfillment_status) && heldCanonSkus.has(canon(l.pn || ''))).map((l: any) => l.id as string)   // [v23.111] Partial lines too
      if (ids.length) {
        await db.from('sales').update({ fulfillment_status: 'On Hold' }).in('id', ids)
        markedHold += ids.length
      }
      // [v23.104] lines of other ERP orders that were merged into this record
      const keyed = linesByKey(order).filter((l: any) => !ids.includes(l.id))
      keyed.forEach((l: any) => stillOnHoldLineIds.add(l.id))
      const kids = keyed.filter((l: any) => HOLDABLE.includes(l.fulfillment_status)).map((l: any) => l.id as string)
      if (kids.length) { await db.from('sales').update({ fulfillment_status: 'On Hold' }).in('id', kids); markedHold += kids.length }
    }
    let heldRes: any = await db.from('sales').select('id,order_number,pn,qty_shipped,is_split_shipment').eq('fulfillment_status', 'On Hold').limit(5000)
    if (heldRes.error) heldRes = await db.from('sales').select('id,order_number,pn').eq('fulfillment_status', 'On Hold').limit(5000)   // columns not migrated: release to Open, as before
    const heldLines = heldRes.data
    if (heldLines?.length) {
      for (const order of awaitingOrders) {
        const rawNum = stripHash(order.orderNumber || '')
        const readyCanonSkus = new Set((order.items || []).map((i: any) => canon((i.sku || i.name || '').trim())).filter(Boolean))
        const toReleaseRows = (heldLines || []).filter((l: any) =>
          stripHash(l.order_number || '') === rawNum
          && !stillOnHoldLineIds.has(l.id)
          && readyCanonSkus.has(canon(l.pn || ''))
        )
        const toRelease = toReleaseRows.map((l: any) => l.id as string)
        if (toRelease.length) {
          await releaseHeld(toReleaseRows)   // [v23.111] a part-shipped line goes back to Partial, not Open
          markedOpen += toRelease.length
        }
        // [v23.104] release lines of merged-in orders that this record now has ready to ship
        const kRelRows = linesByKey(order).filter((l: any) => l.fulfillment_status === 'On Hold' && !stillOnHoldLineIds.has(l.id) && !toRelease.includes(l.id))
        const kRel = kRelRows.map((l: any) => l.id as string)
        if (kRel.length) { await releaseHeld(kRelRows); markedOpen += kRel.length }
      }
    }
    return json({ markedHold, markedOpen, message: markedHold + ' marked On Hold, ' + markedOpen + ' released to Open' })
  }
// [v23.106] FAST HOLD-RELEASE CHECK. hold_sync walks every on-hold and awaiting-shipment order in ShipStation, which is far too heavy to run every few seconds, so a
// release taken in ShipStation used to wait for the next 5-minute pass. This is the cheap gate in front of it: it reads only the ERP's held lines and ShipStation's
// awaiting-shipment list, and runs the FULL hold_sync (with all its split-order and flip-flop protections) only when a held order has actually reappeared as ready
// to ship. Safe to call every ~20 seconds: with nothing held, or nothing released, it costs at most one or two ShipStation calls.
let _holdPollSig = '', _holdPollAt = 0, _holdPollIdle = false, _holdPollLast = 0
async function holdPoll(): Promise<any> {
  if (!Deno.env.get('SS_KEY')) return { error: 'SS_KEY or SS_SECRET not set' }
  const now = Date.now()
  if (now - _holdPollLast < 8000) return { ok: true, throttled: true }   // several browser tabs asking at once cost a single check
  _holdPollLast = now
  const { data: held } = await db.from('sales').select('order_number,shopify_line_item_id').eq('fulfillment_status', 'On Hold').limit(5000)
  if (!held || !held.length) return { ok: true, held: 0, candidates: 0, markedOpen: 0 }
  const nums = new Set<string>(), keys = new Set<string>()
  for (const l of held as any[]) {
    const n = stripHash(String(l.order_number || '')); if (n) nums.add(n)
    const k = String(l.shopify_line_item_id ?? '').trim(); if (k.length >= 8) keys.add(k)   // orders merged in ShipStation carry a number the ERP does not know: match by line item id too
  }
  const auth = ssAuth(), cand: any[] = []
  let page = 1, pages = 1
  while (page <= pages && page <= 4) {
    const r = await fetch('https://ssapi.shipstation.com/orders?orderStatus=awaiting_shipment&pageSize=500&page=' + page, { headers: { Authorization: 'Basic ' + auth } })
    if (!r.ok) return { error: 'ShipStation error ' + r.status }
    const d = await r.json(); pages = d.pages || 1
    for (const o of (d.orders || [])) {
      if (nums.has(stripHash(o.orderNumber || '')) || (o.items || []).some((i: any) => keys.has(String(i?.lineItemKey ?? '').trim()))) cand.push(o)
    }
    page++
  }
  if (!cand.length) { _holdPollSig = ''; return { ok: true, held: held.length, candidates: 0, markedOpen: 0 } }   // everything held is still on hold in ShipStation
  const sig = cand.map((o: any) => String(o.orderId)).sort().join(',')
  // the same ready orders as last time that released nothing (a split order whose other half is still held): do not repeat the full sync every few seconds
  if (sig === _holdPollSig && _holdPollIdle && now - _holdPollAt < 5 * 60000) return { ok: true, held: held.length, candidates: cand.length, markedOpen: 0, unchanged: true }
  const res = await holdSyncCore()
  let out: any = {}
  try { out = await res.clone().json() } catch (_) { /* not json */ }
  if (res.status >= 400) return { error: out.error || 'hold_sync failed' }
  _holdPollSig = sig; _holdPollAt = now; _holdPollIdle = !(Number(out.markedOpen) > 0)
  return { ok: true, held: held.length, candidates: cand.length, markedHold: out.markedHold || 0, markedOpen: out.markedOpen || 0 }
}
// [v23.108] MARKED AS SHIPPED BY HAND. When someone marks an order shipped in ShipStation and types a tracking number (no label printed), ShipStation
// does not create a shipment: it records a "fulfillment", in a separate list. The webhook and the shipment sync only ever read shipments, so such an
// order stayed open in the ERP for good. This reads the fulfillments for the period and hands each one to the same code that applies a shipment.
// A fulfillment carries no item list, so the order's own items are read (one call per fulfillment, only for orders the ERP still has open).
let _fulCount = 0
async function fulfillmentsAsShipments(since: string, until: string, auth: string, orderMap: any): Promise<any[]> {
  const out: any[] = []
  _fulCount = 0
  try {
    let fetched = 0
    for (let page = 1; page <= 3; page++) {
      const r = await fetch('https://ssapi.shipstation.com/fulfillments?shipDateStart=' + since + '&shipDateEnd=' + until + '&pageSize=500&page=' + page, { headers: { Authorization: 'Basic ' + auth } })
      if (!r.ok) break
      const d = await r.json()
      for (const f of (d.fulfillments || [])) {
        if (f.voided || f.voidDate || !f.trackingNumber) continue
        const rawNum = stripHash(String(f.orderNumber || ''))
        if (!(orderMap[rawNum] || []).length) continue          // nothing open for it in the ERP: already applied, or not ours
        if (fetched >= 40) continue                               // keeps one run short; the rest are picked up on the next pass
        fetched++
        let items: any[] = []
        try {
          const or = await fetch('https://ssapi.shipstation.com/orders/' + encodeURIComponent(String(f.orderId)), { headers: { Authorization: 'Basic ' + auth } })
          if (or.ok) items = ((await or.json()).items || []).filter((i: any) => !i.adjustment && Number(i.quantity) > 0)
        } catch (_) { /* no items: the one-line rule below still applies */ }
        out.push({ orderNumber: f.orderNumber, orderId: f.orderId, trackingNumber: String(f.trackingNumber), carrierCode: f.carrierCode || '', shipDate: f.shipDate || f.createDate, voided: false, _fulfillment: true,
          shipmentItems: items.map((i: any) => ({ sku: i.sku, name: i.name, quantity: i.quantity, lineItemKey: i.lineItemKey })) })
      }
      if (!d.pages || page >= d.pages) break
    }
  } catch (e) { console.warn('[SS] fulfillments could not be read:', e) }
  _fulCount = out.length
  return out
}
// [v23.116] HOLD DESK: PUSH A HOLD OR A RELEASE FROM THE ERP TO SHIPSTATION. Until now holds only flowed one way (ShipStation -> ERP). The ERP's Hold Desk decides which orders are fully shippable (in stock or
// buildable) and which are not, then asks this to make ShipStation agree: 'release' takes every on-hold record of the order out of hold; 'hold' puts every awaiting-shipment record on hold until a date
// that never comes. Both are safe to repeat (an order already in the wanted state is reported 'already'). The ERP's own lines are moved to match at once, so the screen does not wait for the webhook.
// A flagged (fraud-review) order is never touched here: that flow owns its own hold.
const HD_FAR = '2099-12-31'
async function hdSs(path: string, init: any = {}): Promise<any> {
  const ctl = new AbortController(), timer = setTimeout(() => ctl.abort(), 12000)
  try {
    const r = await fetch('https://ssapi.shipstation.com' + path, Object.assign({}, init, { headers: Object.assign({ Authorization: 'Basic ' + ssAuth(), 'Content-Type': 'application/json' }, init.headers || {}), signal: ctl.signal }))
    if (r.status === 429) throw new Error('busy')
    if (!r.ok) { let m = ''; try { m = (await r.text()).slice(0, 160) } catch (_e) { /* status only */ } throw new Error('HTTP ' + r.status + (m ? ': ' + m : '')) }
    const txt = await r.text(); try { return txt ? JSON.parse(txt) : {} } catch (_e) { return {} }
  } finally { clearTimeout(timer) }
}
async function hdFindRecords(n: string): Promise<any[]> {
  const bare = stripHash(n).trim(), out: any[] = [], seen = new Set<string>()
  for (const q of [bare, '#' + bare]) {
    const r = await hdSs('/orders?orderNumber=' + encodeURIComponent(q) + '&pageSize=50')
    for (const o of (r.orders || [])) { const id = String(o.orderId); if (!seen.has(id) && stripHash(String(o.orderNumber || '')).trim() === bare) { seen.add(id); out.push(o) } }
    if (out.length) break
  }
  return out
}
// [v23.118] SPLIT SHIP: after an order is released for a split shipment, put ShipStation's own "Split Ship" tag on it so the person packing sees it. Needs a tag named "Split Ship" to exist in ShipStation
// (the API cannot create tags). A missing tag or a refused call never blocks the release: it is reported as 'tag: no-tag' / 'tag: failed'.
async function hdTagSplit(orderId: any): Promise<string> {
  try {
    const tags: any = await hdSs('/accounts/listtags')
    const list: any[] = Array.isArray(tags) ? tags : (tags.tags || [])
    const t = list.find((x: any) => String(x?.name || '').trim().toLowerCase() === 'split ship')
    if (!t) return 'no-tag'
    await hdSs('/orders/addtag', { method: 'POST', body: JSON.stringify({ orderId: Number(orderId), tagId: Number(t.tagId) }) })
    return 'tagged'
  } catch (_e) { return 'failed' }
}
async function hdApplyOne(n: string, mode: string, split = false): Promise<any> {
  const bare = stripHash(n).trim()
  if (/^(WARRANTY|SHERROR)[-_]/i.test(bare)) return { order: bare, result: 'skipped', why: 'warranty / ship-error orders are never held or released here' }
  const flagged = await db.from('sales').select('id').in('order_number', [bare, '#' + bare]).eq('risk_flagged', true).limit(1)
  if (flagged.data && flagged.data.length) return { order: bare, result: 'skipped', why: 'flagged for fraud review: that flow owns this hold' }
  const recs = await hdFindRecords(bare)
  if (!recs.length) return { order: bare, result: 'notfound', why: 'ShipStation has no order with this number' }
  let changed = 0, already = 0, tag = ''
  for (const o of recs) {
    const st = String(o.orderStatus || '')
    if (mode === 'release') {
      if (st === 'on_hold') { await hdSs('/orders/restorefromhold', { method: 'POST', body: JSON.stringify({ orderId: Number(o.orderId) }) }); changed++; if (split) tag = await hdTagSplit(o.orderId) }
      else if (st === 'awaiting_shipment' && split && !tag) { tag = await hdTagSplit(o.orderId); already++ }
    } else {
      if (st === 'awaiting_shipment') {
        let last: any = null, done = false
        for (const date of [HD_FAR, new Date(Date.now() + 365 * 86400000).toISOString().slice(0, 10), new Date(Date.now() + 90 * 86400000).toISOString().slice(0, 10)]) {
          try { await hdSs('/orders/holduntil', { method: 'POST', body: JSON.stringify({ orderId: Number(o.orderId), holdUntilDate: date }) }); done = true; break }
          catch (e) { last = e; if (!/HTTP 400/.test(String((e as any)?.message || e))) break }
        }
        if (!done) throw last
        changed++
      } else if (st === 'on_hold') already++
    }
  }
  // the ERP's own lines follow, the same way the webhook would have moved them
  const variants = [bare, '#' + bare]
  if (mode === 'release') {
    for (const v of variants) {
      let r: any = await db.from('sales').select('id,qty_shipped,is_split_shipment').eq('order_number', v).eq('fulfillment_status', 'On Hold')
      if (r.error) r = await db.from('sales').select('id').eq('order_number', v).eq('fulfillment_status', 'On Hold')
      if (r.data && r.data.length) await releaseHeld(r.data)
    }
  } else {
    for (const v of variants) {
      await db.from('sales').update({ fulfillment_status: 'On Hold' }).eq('order_number', v).in('fulfillment_status', ['Open', 'Partial', 'partial'])
    }
  }
  return { order: bare, result: changed ? (mode === 'release' ? 'released' : 'held') : 'already', records: recs.length, changed, already, tag }
}
// [v23.260] An automatic hold never overrides a person's release. An ERP tab left open on old code does not read the saved choices, so the check lives here:
// without the manual flag, an order whose saved choice is "released" or "split" is left alone. If the choices cannot be read, nothing is held automatically.
async function hdReleasedByChoice(): Promise<Set<string>> {
  const { data, error } = await db.from('settings').select('value').eq('key', 'hold_desk_decisions').maybeSingle()
  if (error) throw new Error('saved Hold Desk choices could not be read, so nothing was held')
  let v: any = data?.value || {}
  if (typeof v === 'string') { try { v = JSON.parse(v) } catch (_e) { throw new Error('saved Hold Desk choices could not be read, so nothing was held') } }
  return new Set(Object.keys(v || {}).filter((k) => ['released', 'split'].includes(String(v[k]?.action || ''))).map((k) => stripHash(k).trim()))
}
async function holdDeskApply(orders: string[], mode: string, split = false, manual = false): Promise<any> {
  if (!Deno.env.get('SS_KEY')) return { error: 'SS_KEY or SS_SECRET not set' }
  const list = [...new Set(orders.map((x) => stripHash(String(x || '')).trim()).filter(Boolean))].slice(0, 10)
  const results: any[] = []
  for (const n of list) {
    try {
      if (mode === 'hold' && !manual && (await hdReleasedByChoice()).has(n)) { results.push({ order: n, result: 'skipped', why: 'released on the Hold Desk: it is only held again when someone holds it by hand (reload the ERP if this was you)' }); continue }
      results.push(await hdApplyOne(n, mode, split))
    }
    catch (e) {
      const m = String((e as any)?.message || e)
      results.push({ order: n, result: m === 'busy' ? 'busy' : 'error', why: m === 'busy' ? 'ShipStation is busy: try again in a moment' : m })
      if (m === 'busy') break
    }
  }
  if (orders.length > list.length) results.push({ order: '', result: 'deferred', why: (orders.length - list.length) + ' more order(s) not asked yet' })
  return { ok: true, mode, results }
}
async function handleRequest(req: Request): Promise<Response> {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS })
  const body = await req.json().catch(() => ({})) as any
  if (req.method === 'GET' || body.ping) return new Response('pong', { headers: CORS })
  if (body.action === 'version') return json({ fn: 'shipstation-ship', build: EDGE_BUILD })
  if (body.action || body.check_secrets) { // ShipStation's own webhooks carry resource_url, never an action
    const _gate = await authGate(req, 'shipstation-ship', String(body.action || 'check_secrets'))
    if (_gate) return _gate
  }
  if (body.check_secrets) {
    const k = Deno.env.get('SS_KEY') || '', s = Deno.env.get('SS_SECRET') || ''
    return json({ ss_key_set: k.length > 0, ss_key_length: k.length, ss_key_preview: k.length > 4 ? k.slice(0,2)+'...'+k.slice(-2) : '(empty)', ss_secret_set: s.length > 0, ss_secret_length: s.length, ss_secret_preview: s.length > 4 ? s.slice(0,2)+'...'+s.slice(-2) : '(empty)', ss_v2_key_set: (Deno.env.get('SS_V2_KEY') || '').length > 0 })
  }
  if (body.action === 'retry_pending_deductions') {
    return json(await retryPendingDeductions(200))
  }
  if (body.action === 'resync_backorder') {
    // [v23.102] shopify-orders calls this when an order is placed, cancelled or edited: open demand changed, so availability may have.
    _needCache = null   // an order was placed, cancelled or edited: what is claimed has changed
    const pns: string[] = Array.isArray(body.pns) ? body.pns.map((x: any) => String(x).trim()).filter(Boolean).slice(0, 20) : []
    const done: string[] = []
    const stopAt = Date.now() + 60000   // [v23.279] well inside the 150-second limit. The ordered products themselves are always done first; anything not reached is covered by the 10-minute backorder audit
    for (const raw of pns) {
      try {
        const it = await resolveItem(raw)
        const target = it ? await onHandOf(it.pn) : null
        if (!target) continue
        await syncShopifyBackorder(target.row.pn, target.oh, 'order_event', { onlyIfChanged: true })
        done.push(target.row.pn)
      } catch (e) { console.warn('[SS] resync_backorder failed for', raw, e) }
    }
    for (const p of done) {
      if (Date.now() > stopAt) break
      try { await recheckSharedParts(p, stopAt) } catch (e) { console.warn('[SS] shared-part recheck failed for', p, e) }
    }
    const cut = Date.now() > stopAt
    if (cut) console.log('[SS] resync_backorder stopped at its time limit; the backorder audit will finish', pns.join(','))
    return json({ ok: true, rechecked: done.length, pns: done, stopped_early: cut })
  }
  if (body.action === 'backorder_audit') return json(await backorderAudit(Math.min(Math.max(parseInt(body.limit) || 25, 1), 40)))
  if (body.action === 'void_sweep') return json(await voidSweep())
  if (body.action === 'bulk_sync') {
    const auth = ssAuth()
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY or SS_SECRET not set' }, 400)
    const since = body.since || new Date(Date.now() - 30*24*60*60*1000).toISOString().slice(0,10)
    const until = body.until || new Date().toISOString().slice(0,10)
    const orderMap = await buildOrderMap()
    const norm = (s: string) => s.trim().toUpperCase()
    const updateGroups: any = {}
    const deductQueue: any[] = []
    let page = 1, totalPages = 1, synced = 0, skipped = 0, notFound = 0
    let _fulDone = false
    if (body.fulfillments_only) totalPages = 0     // [v23.108] the quick check the ERP runs every few minutes: only orders marked shipped by hand
    while (page <= totalPages || !_fulDone) {
      let data: any
      if (page <= totalPages) {
        const url = 'https://ssapi.shipstation.com/shipments?shipDateStart=' + since + '&shipDateEnd=' + until + '&pageSize=500&page=' + page + '&includeShipmentItems=true'
        const res = await fetch(url, { headers: { Authorization: 'Basic ' + auth } })
        if (!res.ok) return json({ error: 'ShipStation error ' + res.status }, 502)
        data = await res.json()
        totalPages = data.pages || 1
      } else {
        // [v23.108] after the label shipments: orders marked as shipped by hand, applied by exactly the same code below
        data = { shipments: await fulfillmentsAsShipments(since, until, auth, orderMap) }
        _fulDone = true
      }
      const _pageSkus: string[] = []
      for (const _s of (data.shipments || [])) {
        for (const i of (_s.shipmentItems || [])) { const v = String(i?.sku || i?.name || '').trim(); if (v) _pageSkus.push(v) }
        for (const l of (orderMap[stripHash(_s.orderNumber || '')] || [])) if (l.pn) _pageSkus.push(l.pn)
      }
      const _bcanon = await buildCanonMapBig(_pageSkus)
      for (const ship of (data.shipments || [])) {
        if (ship.voided || !ship.trackingNumber) { skipped++; continue }
        const rawNum = stripHash(ship.orderNumber || '')
        const lines = orderMap[rawNum] || []
        if (!lines.length) { notFound++; continue }
        const tracking = ship.trackingNumber
        const carrier = (ship.carrierCode || '').toUpperCase()
        const shippedAt = ship.shipDate ? new Date(ship.shipDate).toISOString() : new Date().toISOString()
        // [v23.102] same allocation as the live webhook: line item id, then exact canonical SKU, quantity-aware. No substring guessing.
        const { got } = allocateShipment(lines, ship.shipmentItems || [], _bcanon)
        if (!got.size) {
          const _only = lines.filter((l: any) => String(l.fulfillment_status || '').toLowerCase() !== 'on hold')
          const _its = (ship.shipmentItems || []).filter((i: any) => ssItemQty(i) > 0)
          if (_only.length === 1 && _its.length === 1) got.set(_only[0].id, ssItemQty(_its[0])) // one line, one item: unambiguous
          else { notFound++; continue }
        }
        for (const line of lines) {
          if (!got.has(line.id)) continue
          const lineQty = Number(line.qty) || 1
          const soFar = lineShippedSoFar(line)
          if (_qtyColsOk && soFar > 0 && await shipmentAlreadyCounted(line, tracking)) continue // [v23.109] this label is already counted on the line
          const deduct = _qtyColsOk ? Math.min(got.get(line.id) || 0, Math.max(0, lineQty - soFar)) : Math.max(0, lineQty - soFar)
          if (deduct <= 0) continue
          const full = !_qtyColsOk || soFar + deduct >= lineQty
          const gKey = tracking + '|' + carrier + '|' + shippedAt.slice(0, 10) + '|' + (full ? 'S' : 'P')
          if (!updateGroups[gKey]) updateGroups[gKey] = { ids: [], tracking, carrier, shippedAt, status: full ? 'Shipped' : 'Partial' }
          updateGroups[gKey].ids.push(line.id)
          deductQueue.push({ id: line.id, pn: line.pn, qty: deduct, tracking, order: rawNum, partial: _qtyColsOk ? soFar + deduct : null }) // [v23.109] the running shipped total is recorded when the line completes too, not only while it is partial
          // later shipments in this same run see this one
          line.qty_shipped = soFar + deduct
          line.tracking_number = tracking
          line.fulfillment_status = full ? 'Shipped' : 'Partial'
        }
        synced++
      }
      page++
    }
    await markDeductPending([...new Set(deductQueue.map((d: any) => d.id))] as string[], true)
    for (const d of deductQueue) if (d.partial != null) await setLineQtyCols(d.id, { qty_shipped: d.partial, deduct_qty: d.qty })
    let applied = 0
    for (const g of Object.values(updateGroups)) {
      const deduped = [...new Set((g as any).ids)]
      for (let i = 0; i < deduped.length; i += 200) {
        await db.from('sales').update({
          fulfillment_status: (g as any).status, tracking_number: (g as any).tracking,
          carrier: (g as any).carrier, shipped_at: (g as any).shippedAt
        }).in('id', deduped.slice(i, i+200))
        applied += Math.min(200, deduped.length - i)
      }
    }
    let deducted = 0
    for (const d of deductQueue) {
      const did = await deductLine({ id: d.id, pn: d.pn, qty: d.qty, deduct_qty: d.qty }, d.tracking, d.order)
      if (did && _lastDeduct === 'deducted') deducted++
    }
    return json({ synced, skipped, notFound, applied, deducted, pages: totalPages, fulfillments: _fulCount, message: 'Synced ' + synced + ' shipments, applied ' + applied + ' line updates, deducted ' + deducted + ' line(s)' })
  }
  if (body.action === 'mark_shipped') {
    // [v23.121] DROP-SHIP: the ERP has the vendor's tracking number; this records the shipment on the order in ShipStation (marks it shipped, with that tracking) so it leaves Awaiting Shipment.
    // The ERP asked for this action for drop-ships but nothing here answered it, so ShipStation was never updated. Neither the customer nor the sales channel is notified from here (the ERP already fulfils Shopify).
    if (!Deno.env.get('SS_KEY')) return json({ ok: false, error: 'SS_KEY or SS_SECRET not set' }, 400)
    const num = stripHash(String(body.orderNumber == null ? '' : body.orderNumber).trim()).replace(/^#+/, '').trim()
    const tracking = String(body.trackingNumber || '').trim()
    if (!num || !tracking) return json({ ok: false, error: 'Order number and tracking number are required' }, 400)
    const hdr = { Authorization: 'Basic ' + ssAuth(), 'Content-Type': 'application/json' }
    let found: any[] = []
    for (const q of [num, '#' + num]) {   // ShipStation keeps a Shopify order's number with or without the #
      const r = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(q) + '&pageSize=50', { headers: hdr })
      if (r.status === 429) return json({ ok: false, error: 'ShipStation is busy, try again in a minute' }, 429)
      if (!r.ok) return json({ ok: false, error: 'ShipStation answered ' + r.status + ' looking up the order' }, 502)
      const j = await r.json()
      found = (j.orders || []).filter((o: any) => stripHash(String(o.orderNumber || '')).replace(/^#+/, '') === num && String(o.orderStatus) !== 'cancelled')
      if (found.length) break
    }
    if (!found.length) return json({ ok: false, error: 'No order ' + num + ' in ShipStation' }, 404)
    const open = found.filter((o: any) => String(o.orderStatus) !== 'shipped')
    if (!open.length) return json({ ok: true, already: true, orderId: found[0].orderId, message: 'Order ' + num + ' is already shipped in ShipStation' })
    const want = String(body.carrier || '').trim().toLowerCase()
    const codes = want === 'usps' ? ['stamps_com', 'usps', 'other'] : want === 'ups' ? ['ups', 'ups_walleted', 'other'] : want === 'fedex' ? ['fedex', 'fedex_walleted', 'other'] : want === 'dhl' ? ['dhl_express', 'dhl_express_worldwide', 'other'] : ['other']
    const done: any[] = [], errs: string[] = []
    for (const o of open) {
      let ok = false
      for (const code of codes) {
        const r = await fetch('https://ssapi.shipstation.com/orders/markasshipped', { method: 'POST', headers: hdr, body: JSON.stringify({ orderId: o.orderId, carrierCode: code, shipDate: new Date().toISOString().slice(0, 10), trackingNumber: tracking, notifyCustomer: false, notifySalesChannel: false }) })
        if (r.ok) { ok = true; done.push({ orderId: o.orderId, carrierCode: code }); break }
        if (r.status === 429) { errs.push('ShipStation is busy'); break }
        errs.push(code + ': ' + r.status + ' ' + (await r.text()).slice(0, 160))
      }
      if (!ok) errs.push('order ' + o.orderId + ' not marked shipped')
    }
    return json({ ok: done.length === open.length, shipped: done, errors: errs.length ? errs : undefined, message: done.length ? 'Marked shipped in ShipStation with tracking ' + tracking : undefined }, done.length ? 200 : 502)
  }
  if (body.action === 'order_status') {
    // [v23.112] up to 12 orders per call, one lookup each (ShipStation allows about 40 calls a minute); the caller asks again for the rest
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY or SS_SECRET not set' }, 400)
    const nums = [...new Set((Array.isArray(body.orders) ? body.orders : []).map((x: any) => stripHash(String(x == null ? '' : x)).trim()).filter(Boolean))] as string[]
    if (!nums.length) return json({ error: 'No orders to check' }, 400)
    const hdr = { Authorization: 'Basic ' + ssAuth() }, out: any[] = []
    let limited = false
    for (const num of nums.slice(0, 12)) {
      if (limited) { out.push({ order: num, summary: 'unchecked', records: [], error: 'ShipStation is busy' }); continue }
      if (out.length) await new Promise((r) => setTimeout(r, 1500))
      const recs: any[] = [], seen = new Set<string>()
      let err = ''
      for (const q of [num, '#' + num]) {   // ShipStation keeps a Shopify order's number with or without the #
        try {
          const r = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(q) + '&pageSize=50', { headers: hdr })
          if (r.status === 429) { limited = true; break }
          if (!r.ok) { err = 'ShipStation answered ' + r.status; break }
          const j = await r.json()
          for (const o of (j.orders || [])) { const id = String(o.orderId); if (stripHash(o.orderNumber || '') === num && !seen.has(id)) { seen.add(id); recs.push(o) } }
          if (recs.length) break
        } catch (e) { err = String((e as any)?.message || e).slice(0, 120); break }
      }
      if (limited || err) { out.push({ order: num, summary: 'unchecked', records: [], error: err || 'ShipStation is busy' }); continue }
      const summary = ssSummary(recs)
      out.push({ order: num, summary, held: recs.some((o: any) => String(o.orderStatus) === 'on_hold'), records: recs.map(ssBrief) })
    }
    nums.slice(12).forEach((n) => out.push({ order: n, summary: 'unchecked', records: [], error: 'Not asked yet' }))
    return json({ orders: out, checked_at: new Date().toISOString(), limited })
  }
  if (body.action === 'hold_desk_apply') {
    const _m = body.mode === 'hold' ? 'hold' : 'release'
    const _r = await holdDeskApply(Array.isArray(body.orders) ? body.orders : [], _m, body.split === true, body.manual === true)
    return json(_r, _r.error ? 502 : 200)
  }
  if (body.action === 'hold_sync') return await holdSyncCore()
  if (body.action === 'hold_poll') { const _hp = await holdPoll(); return json(_hp, _hp.error ? 502 : 200) }
  if (body.action === 'cancel_sync') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const days = body.days || 30
    const since = new Date(Date.now() - days * 24 * 60 * 60 * 1000).toISOString().slice(0, 10)
    let page = 1, totalPages = 1, markedCancelled = 0
    while (page <= totalPages) {
      const res = await fetch('https://ssapi.shipstation.com/orders?orderStatus=cancelled&pageSize=500&page=' + page + '&modifyDateStart=' + since, { headers: { Authorization: 'Basic ' + auth } })
      if (!res.ok) return json({ error: 'ShipStation error ' + res.status }, 502)
      const data = await res.json()
      totalPages = data.pages || 1
      for (const order of (data.orders || [])) {
        const rawNum = stripHash(order.orderNumber || '')
        if (!rawNum) continue
        const { data: ex1 } = await db.from('sales').select('id,fulfillment_status').eq('order_number', '#' + rawNum).in('fulfillment_status', ['Open','Packed','Partial','On Hold']).limit(1)
        const { data: ex2 } = await db.from('sales').select('id,fulfillment_status').eq('order_number', rawNum).in('fulfillment_status', ['Open','Packed','Partial','On Hold']).limit(1)
        const resolvedNum = ex1?.length ? '#' + rawNum : rawNum
        const found = (ex1?.length || 0) + (ex2?.length || 0)
        if (found) {
          await db.from('sales').update({ fulfillment_status: 'Cancelled', cancelled_at: new Date().toISOString() }).eq('order_number', resolvedNum).in('fulfillment_status', ['Open','Packed','Partial','On Hold'])
          markedCancelled += found
        }
      }
      page++
    }
    return json({ markedCancelled, message: markedCancelled + ' orders marked Cancelled' })
  }
  if (body.action === 'hold_sync_debug') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const ssRes = await fetch('https://ssapi.shipstation.com/orders?orderStatus=on_hold&pageSize=50&page=1', { headers: { Authorization: 'Basic ' + auth } })
    if (!ssRes.ok) return json({ error: 'ShipStation error ' + ssRes.status }, 502)
    const ssData = await ssRes.json()
    const ssOrders = (ssData.orders || []).map((o: any) => ({
      raw: o.orderNumber,
      stripped: stripHash(o.orderNumber || ''),
      status: o.orderStatus,
      customer: o.shipTo?.name || '',
    }))
    const { data: erpSample } = await db.from('sales')
      .select('order_number,fulfillment_status')
      .in('fulfillment_status', ['Open','Packed','Partial','On Hold'])
      .limit(20)
    const erpSample2 = (erpSample || []).map((r: any) => ({
      raw: r.order_number,
      stripped: stripHash(r.order_number || ''),
      status: r.fulfillment_status
    }))
    const erpKeys = new Set((erpSample || []).map((r: any) => stripHash(r.order_number || '')))
    const matches = ssOrders.filter((o: any) => erpKeys.has(o.stripped))
    return json({
      ss_on_hold_count: ssData.total || ssOrders.length,
      ss_on_hold_sample: ssOrders.slice(0, 10),
      erp_open_sample: erpSample2.slice(0, 10),
      matches_found: matches.length,
      matched_orders: matches,
      diagnosis: ssOrders.length === 0
        ? 'ShipStation returned 0 on-hold orders - nothing to sync'
        : matches.length === 0
          ? 'SS has on-hold orders but NONE match ERP order numbers - likely a format mismatch. Compare ss_on_hold_sample vs erp_open_sample.'
          : matches.length + ' orders matched - hold_sync should work. Run normal hold_sync to apply.'
    })
  }
  if (body.action === 'inspect_order') {
    // [DEBUG] One-shot inspection tool, same purpose as hold_sync_debug above but for a
    // different failure: an order ShipStation has split into multiple shipments UNDER THE SAME
    // order number (Jon found #10497 showing this way - one shipment on_hold, one
    // awaiting_shipment, both labeled "Order #10497" in ShipStation's own UI). Neither hold_sync
    // nor the ORDER_NOTIFY webhook has ever looked past orderNumber to see which SKUs belong to
    // which shipment - both currently flip EVERY non-terminal sales row sharing that order
    // number to On Hold the moment ANY shipment for that order number reports on_hold. This is
    // a different case from the existing ss_order_links "split creates a new order number"
    // mechanism, which does not apply here since the order number is identical.
    //
    // This dumps the raw ShipStation response for both the /orders and /shipments endpoints for
    // one order number, unfiltered, so the actual field that distinguishes shipment membership
    // (a shipmentId, a per-item status, something else entirely) can be identified before
    // guessing at a fix. Deploy this, hit it once with the order number, paste the JSON back.
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const orderNumber = String(body.orderNumber || body.order_number || '').trim()
    if (!orderNumber) return json({ error: 'orderNumber is required' }, 400)
    const results: any = { orderNumber }
    try {
      const ordersRes = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(orderNumber) + '&pageSize=50', { headers: { Authorization: 'Basic ' + auth } })
      results.orders_endpoint_status = ordersRes.status
      results.orders = ordersRes.ok ? await ordersRes.json() : await ordersRes.text()
    } catch (e) { results.orders_error = String((e as any)?.message || e) }
    try {
      const shipRes = await fetch('https://ssapi.shipstation.com/shipments?orderNumber=' + encodeURIComponent(orderNumber) + '&pageSize=50&includeShipmentItems=true', { headers: { Authorization: 'Basic ' + auth } })
      results.shipments_endpoint_status = shipRes.status
      results.shipments = shipRes.ok ? await shipRes.json() : await shipRes.text()
    } catch (e) { results.shipments_error = String((e as any)?.message || e) }
    // [DEBUG] Second theory to test: hold_sync got 2 of 7 releasable lines right on #10497
    // (both drop-ship, no ERP stock record) and left 5 real-inventory SKUs stuck On Hold, even
    // though their SKUs are plainly present in the unfiltered /orders?orderNumber= response
    // above. hold_sync's release pass does NOT use that unfiltered call though - it walks
    // /orders?orderStatus=awaiting_shipment&pageSize=500 (the bulk LIST endpoint) and reads
    // order.items straight off each entry in that list. If ShipStation's list endpoint returns a
    // truncated or reordered items array compared to the single-order lookup, that would exactly
    // explain a partial release. This re-fetches using the SAME status+orderNumber combined
    // filter hold_sync's release loop effectively narrows down to (proven elsewhere in this file,
    // in the ORDER_NOTIFY on_hold recheck) and reports item counts side by side with the
    // unfiltered lookup above, per orderId, so the two can be compared directly instead of
    // guessed at.
    try {
      const directOrders = (results.orders && results.orders.orders) || []
      const compare: any[] = []
      for (const o of directOrders) {
        const statusFilteredRes = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(orderNumber) + '&orderStatus=' + encodeURIComponent(o.orderStatus || '') + '&pageSize=50', { headers: { Authorization: 'Basic ' + auth } })
        const statusFilteredData = statusFilteredRes.ok ? await statusFilteredRes.json() : null
        const matchInFiltered = (statusFilteredData?.orders || []).find((x: any) => x.orderId === o.orderId)
        compare.push({
          orderId: o.orderId,
          orderStatus: o.orderStatus,
          direct_lookup_item_count: (o.items || []).length,
          direct_lookup_skus: (o.items || []).map((i: any) => i.sku || i.name),
          status_filtered_endpoint_status: statusFilteredRes.status,
          status_filtered_item_count: matchInFiltered ? (matchInFiltered.items || []).length : null,
          status_filtered_skus: matchInFiltered ? (matchInFiltered.items || []).map((i: any) => i.sku || i.name) : null,
          found_in_status_filtered_list: !!matchInFiltered
        })
      }
      results.item_count_comparison = compare
    } catch (e) { results.compare_error = String((e as any)?.message || e) }
    return json(results)
  }
  if (body.action === 'repair_split_order') {
    // [FIX] Repairs the concrete damage from the duplicate-row / wrong-tracking bug (order
    // #10497): a duplicate sales row per canonical SKU (created by the now-fixed alias mismatch
    // in shopify-orders.ts's orders/updated reconciliation), each possibly carrying a bogus
    // tracking number and a bogus inventory deduction from the now-fixed matchedPns fallback in
    // the webhook handler above. Ground truth is pulled fresh from ShipStation itself rather than
    // trusted from the ERP's own (corrupted) rows:
    //   - what ACTUALLY shipped -> /shipments (real, non-voided shipment records + their items)
    //   - what is genuinely still open/on-hold right now -> /orders (current order status)
    //   - what was actually deducted -> inv_corrections, tied to the specific tracking numbers
    // Everything is matched through the same canonical-pn resolution as the other fixes, so a
    // duplicate created under one SKU alias is still recognized as the same physical item as the
    // original row under the other alias.
    //
    // Two modes: apply:false (default) computes and RETURNS the full repair plan without writing
    // anything - review this before rerunning with apply:true. apply:true executes exactly that
    // plan: reverses any inventory wrongly deducted under a bogus tracking number, applies a
    // correct deduction if a genuine shipment's deduction never actually landed, updates ONE
    // surviving row per canonical SKU to the real ground-truth state (normalizing its pn to the
    // canonical form in the process), and deletes the other duplicate row(s).
    // Any group this can't confidently resolve (e.g. rows disagree on qty, or ShipStation has no
    // record at all for that SKU) is left completely untouched and flagged under "issues" for
    // manual review instead of being guessed at.
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const orderNumber = String(body.orderNumber || body.order_number || '').trim()
    if (!orderNumber) return json({ error: 'orderNumber is required' }, 400)
    const apply = body.apply === true
    const norm = (s: string) => (s || '').trim().toUpperCase()

    const shipRes = await fetch('https://ssapi.shipstation.com/shipments?orderNumber=' + encodeURIComponent(orderNumber) + '&pageSize=50&includeShipmentItems=true', { headers: { Authorization: 'Basic ' + auth } })
    if (!shipRes.ok) return json({ error: 'ShipStation shipments lookup failed: ' + shipRes.status }, 502)
    const shipData = await shipRes.json()
    const realShipments = (shipData.shipments || []).filter((sh: any) => !sh.voided)

    const ordRes = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(orderNumber) + '&pageSize=50', { headers: { Authorization: 'Basic ' + auth } })
    if (!ordRes.ok) return json({ error: 'ShipStation orders lookup failed: ' + ordRes.status }, 502)
    const ordData = await ordRes.json()
    const orderRecords = ordData.orders || []

    // [FIX] sales.order_number is stored exactly as Shopify's order.name, which normally includes
    // the leading '#' (e.g. '#10497') - every other place in this file that looks up a sales row
    // by order number already tries both forms (see erpOrderNumberFor, cancel_sync, etc.); this
    // action needs the same, or a bare-number lookup like the one just used above 404s even
    // though the rows are right there under the '#' form.
    const { data: erpRowsBare } = await db.from('sales')
      .select('id,pn,qty,fulfillment_status,tracking_number,carrier,shipped_at,created_at')
      .eq('order_number', orderNumber)
    const { data: erpRowsHash } = await db.from('sales')
      .select('id,pn,qty,fulfillment_status,tracking_number,carrier,shipped_at,created_at')
      .eq('order_number', '#' + orderNumber)
    const erpRows = (erpRowsBare?.length ? erpRowsBare : null) || erpRowsHash || []
    if (!erpRows.length) return json({ error: 'No sales rows found for order_number ' + orderNumber + ' (tried both "' + orderNumber + '" and "#' + orderNumber + '")' }, 404)

    const aliasCandidates = new Set<string>()
    erpRows.forEach((r: any) => { if (r.pn) aliasCandidates.add(r.pn) })
    realShipments.forEach((sh: any) => (sh.shipmentItems || []).forEach((i: any) => { const v = (i.sku || i.name || '').trim(); if (v) aliasCandidates.add(v) }))
    orderRecords.forEach((o: any) => (o.items || []).forEach((i: any) => { const v = (i.sku || i.name || '').trim(); if (v) aliasCandidates.add(v) }))
    const aliasList = [...aliasCandidates]
    const canonMap: Record<string, string> = {}
    if (aliasList.length) {
      const { data: a1 } = await db.from('assemblies').select('pn').in('pn', aliasList)
      ;(a1 || []).forEach((r: any) => { canonMap[norm(r.pn)] = r.pn })
      const { data: a2 } = await db.from('assemblies').select('pn,new_sku').in('new_sku', aliasList)
      ;(a2 || []).forEach((r: any) => { if (r.new_sku) canonMap[norm(r.new_sku)] = r.pn })
      const { data: p1 } = await db.from('parts').select('pn').in('pn', aliasList)
      ;(p1 || []).forEach((r: any) => { if (!(norm(r.pn) in canonMap)) canonMap[norm(r.pn)] = r.pn })
      const { data: p2 } = await db.from('parts').select('pn,new_sku').in('new_sku', aliasList)
      ;(p2 || []).forEach((r: any) => { if (r.new_sku && !(norm(r.new_sku) in canonMap)) canonMap[norm(r.new_sku)] = r.pn })
    }
    const canon = (raw: string): string => { const n = norm(raw); return canonMap[n] || n }

    const shippedTruth: Record<string, { trackingNumber: string, carrier: string, shippedAt: string }> = {}
    for (const sh of realShipments) {
      for (const item of (sh.shipmentItems || [])) {
        const c = canon((item.sku || item.name || '').trim())
        if (!c || shippedTruth[c]) continue
        shippedTruth[c] = { trackingNumber: sh.trackingNumber, carrier: (sh.carrierCode || '').toUpperCase(), shippedAt: sh.shipDate ? new Date(sh.shipDate).toISOString() : new Date().toISOString() }
      }
    }
    const distinctRealTrackings = new Set(Object.values(shippedTruth).map(v => v.trackingNumber))
    const currentStatusTruth: Record<string, string> = {}
    for (const ord of orderRecords) {
      for (const item of (ord.items || [])) {
        const c = canon((item.sku || item.name || '').trim())
        if (!c || (c in currentStatusTruth)) continue
        currentStatusTruth[c] = ord.orderStatus
      }
    }
    const fsMap: Record<string, string> = { awaiting_shipment: 'Open', on_hold: 'On Hold', pending_fulfillment: 'Open', awaiting_payment: 'Open' }

    const groupsBy: Record<string, any[]> = {}
    for (const r of erpRows) { const c = canon(r.pn || ''); (groupsBy[c] = groupsBy[c] || []).push(r) }

    const report: any[] = []
    for (const [c, rows] of Object.entries(groupsBy)) {
      if (rows.length < 2) continue
      const qtySet = new Set(rows.map((r: any) => r.qty || 1))
      const issues: string[] = []
      if (qtySet.size > 1) issues.push('rows in this group disagree on qty (' + [...qtySet].join(', ') + ') - skipped, needs manual review')
      const group: any = {
        canonicalSku: c,
        rows: rows.map((r: any) => ({ id: r.id, pn: r.pn, qty: r.qty, fulfillment_status: r.fulfillment_status, tracking_number: r.tracking_number, carrier: r.carrier })),
        issues
      }
      if (issues.length) { report.push(group); continue }

      const qty = rows[0].qty || 1
      const realShip = shippedTruth[c] || null
      const curStatus = currentStatusTruth[c] || null
      let target: any
      if (realShip) {
        target = { pn: c, fulfillment_status: 'Shipped', tracking_number: realShip.trackingNumber, carrier: realShip.carrier, shipped_at: realShip.shippedAt, is_split_shipment: distinctRealTrackings.size > 1 }
      } else if (curStatus && fsMap[curStatus]) {
        target = { pn: c, fulfillment_status: fsMap[curStatus], tracking_number: null, carrier: null, shipped_at: null }
      } else {
        group.issues.push('no ShipStation ground truth found for this SKU (not in any real shipment, not in a current order record) - skipped, needs manual review')
        report.push(group)
        continue
      }

      const sorted = rows.slice().sort((a: any, b: any) => String(a.created_at || a.id).localeCompare(String(b.created_at || b.id)))
      const keeper = rows.find((r: any) => target.tracking_number && r.tracking_number === target.tracking_number) || sorted[0]
      const toDelete = rows.filter((r: any) => r.id !== keeper.id)

      const groupAliases = [...new Set(rows.map((r: any) => r.pn))]
      const bogusTrackings = [...new Set(rows.map((r: any) => r.tracking_number).filter(Boolean).filter((t: string) => t !== (realShip?.trackingNumber || null)))]
      const inventoryOps: any[] = []
      for (const bt of bogusTrackings) {
        for (const alias of groupAliases) {
          const { data: badDeds } = await db.from('inv_corrections').select('id,adjustment').eq('source', 'shipment').eq('pn', alias).ilike('reason', '%' + bt + '%')
          for (const d of (badDeds || [])) {
            inventoryOps.push({ type: 'reverse', pn: c, qty: Math.abs(d.adjustment || 0), badTracking: bt })
          }
        }
      }
      if (realShip) {
        let realDeductionFound = false
        for (const alias of groupAliases) {
          const { data: goodDeds } = await db.from('inv_corrections').select('id').eq('source', 'shipment').eq('pn', alias).ilike('reason', '%' + realShip.trackingNumber + '%')
          if (goodDeds && goodDeds.length) realDeductionFound = true
        }
        if (!realDeductionFound) inventoryOps.push({ type: 'deduct', pn: c, qty, tracking: realShip.trackingNumber })
      }

      group.plan = { keepRowId: keeper.id, target, deleteRowIds: toDelete.map((r: any) => r.id), inventoryOps }
      report.push(group)

      if (apply) {
        for (const op of group.plan.inventoryOps) {
          if (op.type === 'reverse') {
            const { data: asm } = await db.from('assemblies').select('id,total_on_hand').eq('pn', c).limit(1)
            if (asm?.length) {
              const prev = asm[0].total_on_hand || 0, next = prev + op.qty
              await db.from('assemblies').update({ total_on_hand: next, updated_at: new Date().toISOString() }).eq('id', asm[0].id)
              await db.from('inv_corrections').insert({ pn: c, previous_qty: prev, new_qty: next, adjustment: op.qty, reason: 'Reversal of duplicate-row deduction (bogus tracking ' + op.badTracking + ') - order ' + orderNumber, source: 'correction' })
              op.applied = true
            } else {
              const { data: prt } = await db.from('parts').select('id,total_unpckgd').eq('pn', c).limit(1)
              if (prt?.length) {
                const prev = prt[0].total_unpckgd || 0, next = prev + op.qty
                await db.from('parts').update({ total_unpckgd: next, updated_at: new Date().toISOString() }).eq('id', prt[0].id)
                await db.from('inv_corrections').insert({ pn: c, previous_qty: prev, new_qty: next, adjustment: op.qty, reason: 'Reversal of duplicate-row deduction (bogus tracking ' + op.badTracking + ') - order ' + orderNumber, source: 'correction' })
                op.applied = true
              } else {
                // [FIX] Should not be reachable in practice - a group only gets here because its
                // canonical SKU already resolved to a real assemblies/parts row earlier - but a
                // silent no-op on an inventory correction is exactly the kind of thing that must
                // never happen invisibly. Surfaced in both the log and the returned report instead.
                console.warn('[repair_split_order] reversal skipped - canonical pn', c, 'matches neither assemblies nor parts')
                op.applied = false
                op.note = 'SKIPPED - canonical pn matches neither assemblies nor parts, nothing to correct against'
              }
            }
          } else if (op.type === 'deduct') {
            op.applied = await deductForShipment(c, op.qty, op.tracking, orderNumber)
          }
        }
        await db.from('sales').update(group.plan.target).eq('id', group.plan.keepRowId)
        for (const delId of group.plan.deleteRowIds) {
          await db.from('sales').delete().eq('id', delId)
        }
      }
    }

    return json({ orderNumber, apply, groupsWithDuplicates: report.length, report, note: apply ? 'Plan executed - check each group.plan.inventoryOps[].applied for per-op confirmation.' : 'Dry run only - nothing was written. Review "report", then rerun with apply:true to execute exactly this plan.' })
  }
  if (body.action === 'delivery_sync') {
    const auth = ssAuth()
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY or SS_SECRET not set' }, 400)
    const since = body.since || new Date(Date.now() - 45*24*60*60*1000).toISOString().slice(0,10)
    const { data: shipped } = await db.from('sales')
      .select('id,order_number,tracking_number')
      .eq('fulfillment_status', 'Shipped')
      .not('tracking_number', 'is', null)
      .limit(2000)
    if (!shipped?.length) return json({ delivered: 0, message: 'No shipped orders to check' })
    const trackMap: any = {}
    for (const s of (shipped || [])) trackMap[(s.tracking_number || '').toUpperCase()] = s.id
    const res = await fetch('https://ssapi.shipstation.com/shipments?shipDateStart=' + since + '&pageSize=500&includeShipmentItems=false', { headers: { Authorization: 'Basic ' + auth } })
    if (!res.ok) return json({ error: 'ShipStation error ' + res.status }, 502)
    const data = await res.json()
    const toDeliver: string[] = []
    for (const ship of (data.shipments || [])) {
      if (!ship.deliveryDate && ship.shipmentStatus !== 'delivered') continue
      const id = trackMap[(ship.trackingNumber || '').toUpperCase()]
      if (id) toDeliver.push(id)
    }
    let delivered = 0
    const now = new Date().toISOString()
    for (let i = 0; i < toDeliver.length; i += 200) {
      await db.from('sales').update({ fulfillment_status: 'Delivered', delivered_at: now }).in('id', toDeliver.slice(i, i+200))
      delivered += Math.min(200, toDeliver.length - i)
    }
    return json({ delivered, checked: shipped?.length || 0, message: delivered + ' orders marked Delivered' })
  }
  if (body.action === 'track_po') {
    const trackingNum = (body.tracking || '').trim()
    const rawCarrier = (body.carrier || '').trim()
    const poTrackingId = body.po_tracking_id || null
    if (!trackingNum) return json({ error: 'tracking number required' }, 400)

    const v2key = Deno.env.get('SS_V2_KEY') || ''
    if (!v2key) {
      return json({ error: 'Live ETA needs a ShipStation V2 API key. Set the SS_V2_KEY secret, or use the Carrier link on the PO line.' }, 501)
    }

    const cu = rawCarrier.toUpperCase()
    const carrierCode =
        cu.includes('FEDEX') || cu.includes('FED') ? 'fedex'
      : cu.includes('UPS') ? 'ups'
      : cu.includes('USPS') || cu.includes('STAMPS') || cu.includes('ENDICIA') ? 'stamps_com'
      : cu.includes('DHL') ? 'dhl_express'
      : cu.includes('ONTRAC') ? 'ontrac'
      : cu.toLowerCase()

    const trackUrl = 'https://api.shipstation.com/v2/tracking'
      + '?carrier_code=' + encodeURIComponent(carrierCode)
      + '&tracking_number=' + encodeURIComponent(trackingNum)

    const res = await fetch(trackUrl, { headers: { 'API-Key': v2key } })
    if (!res.ok) {
      const detail = await res.text().catch(() => '')
      console.warn('[track_po] V2 tracking', res.status, carrierCode, trackingNum, detail.slice(0, 300))
      return json({
        error: 'ShipStation V2 tracking ' + res.status
          + (res.status === 404 ? ' - carrier/tracking pair not recognised (is this carrier connected in ShipStation?)' : '')
          + (res.status === 401 || res.status === 403 ? ' - SS_V2_KEY rejected' : '')
          + (detail ? ' - ' + detail.slice(0, 180) : '')
      }, res.status)
    }
    const data = await res.json()
    const estimatedDelivery = data.estimated_delivery_date ? String(data.estimated_delivery_date).slice(0, 10) : null
    const statusDesc = data.status_description || data.carrier_status_description || data.status_code || null
    if (poTrackingId && (estimatedDelivery || statusDesc)) {
      const patch: any = { updated_at: new Date().toISOString() }
      if (estimatedDelivery) patch.estimated_delivery = estimatedDelivery
      if (statusDesc) patch.carrier_status = statusDesc
      await db.from('po_tracking').update(patch).eq('id', poTrackingId)
    }
    return json({ estimatedDelivery, statusDesc, events: (data.events || []).slice(0, 5) })
  }
  if (body.action === 'ss_order_audit') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const days = body.days || 90
    const since = new Date(Date.now() - days * 24 * 60 * 60 * 1000).toISOString().slice(0, 10)
    const doImport = body.import === true
    const stripH = (s: string) => (s || '').replace(/^#/, '')
    const allSSOrders: any[] = []
    for (const status of ['awaiting_shipment', 'on_hold', 'awaiting_payment', 'pending_fulfillment', 'shipped']) {
      let p = 1, pages = 1
      while (p <= pages && p <= 5) {
        const r = await fetch(
          'https://ssapi.shipstation.com/orders?orderStatus=' + status + '&pageSize=500&page=' + p + '&modifyDateStart=' + since,
          { headers: { Authorization: 'Basic ' + auth } }
        )
        if (!r.ok) break
        const d = await r.json()
        pages = d.pages || 1
        allSSOrders.push(...(d.orders || []))
        p++
      }
    }
    const seenNums = new Set()
    const uniqueSSOrders = allSSOrders.filter((o: any) => {
      const k = stripH(o.orderNumber || '')
      if (!k || seenNums.has(k)) return false
      seenNums.add(k)
      return true
    })
    const erpFound = new Set()
    const ssNums = uniqueSSOrders.map((o: any) => stripH(o.orderNumber || ''))
    for (let i = 0; i < ssNums.length; i += 100) {
      const chunk = ssNums.slice(i, i + 100)
      const bothForms = [...chunk, ...chunk.map((n: string) => '#' + n)]
      const { data: rows } = await db.from('sales').select('order_number').in('order_number', bothForms).limit(bothForms.length)
      for (const r of (rows || [])) erpFound.add(stripH(r.order_number || ''))
    }
    const { data: knownLinks } = await db.from('ss_order_links').select('ss_order_number')
    const linkedChildren = new Set((knownLinks || []).map((l: any) => stripH(l.ss_order_number || '')))
    const splitChildren = uniqueSSOrders.filter((o: any) =>
      linkedChildren.has(stripH(o.orderNumber || '')) || o?.advancedOptions?.parentId || o?.advancedOptions?.parentOrderId)
    const splitChildNums = new Set(splitChildren.map((o: any) => stripH(o.orderNumber || '')))
    const missing = uniqueSSOrders.filter((o: any) =>
      !erpFound.has(stripH(o.orderNumber || '')) && !splitChildNums.has(stripH(o.orderNumber || '')))
    let imported = 0
    if (doImport) {
      const fsMap: any = { awaiting_shipment: 'Open', on_hold: 'On Hold', shipped: 'Shipped', cancelled: 'Cancelled', awaiting_payment: 'Open', pending_fulfillment: 'Open' }
      for (const order of missing) {
        const fs = fsMap[order.orderStatus] || 'Open'
        for (const item of (order.items || [])) {
          if (item.adjustment) { console.log('[SS] ss_order_audit: skipping discount/adjustment line', order.orderNumber, (item.name || '')); continue }   // v23.110: a discount code is not a product
          const pn = item.sku ? item.sku.trim().toUpperCase() : (item.name || '').trim()
          if (!pn) continue
          const _auditQty = ssItemQty(item)
          if (_auditQty <= 0) { console.log('[SS] ss_order_audit: skipping zero-quantity line', order.orderNumber, pn); continue }
          const { data: ex } = await db.from('sales').select('id').in('order_number', [order.orderNumber, '#' + order.orderNumber]).eq('pn', pn).limit(1)
          if (ex?.length) continue
          await db.from('sales').insert({
            order_number: order.orderNumber, pn,
            qty: _auditQty, fulfillment_status: fs,
            source: 'ShipStation Import',
            sale_date: centralDateOnly(order.orderDate),
            customer_name: order.shipTo?.name || null,
            customer_email: order.customerEmail || null,
            created_at: order.orderDate
              ? new Date(order.orderDate.slice(0, 10) + 'T12:00:00.000Z').toISOString()
              : new Date().toISOString(),
          })
          imported++
        }
      }
    }
    return json({
      ssTotal: uniqueSSOrders.length,
      erpFound: erpFound.size,
      missingCount: missing.length,
      splitChildCount: splitChildren.length,
      splitChildren: splitChildren.map((o: any) => ({ orderNumber: o.orderNumber, parentId: o?.advancedOptions?.parentId ?? o?.advancedOptions?.parentOrderId ?? null })),
      imported,
      missing: missing.map((o: any) => ({
        orderNumber: o.orderNumber,
        date: (o.orderDate || '').slice(0, 10),
        customer: o.shipTo?.name || '',
        status: o.orderStatus,
        tracking: o.trackingNumber || '',
        carrier: (o.carrierCode || '').toUpperCase(),
        items: (o.items || []).map((i: any) => ({ sku: i.sku || i.name, qty: ssItemQty(i) }))
      }))
    })
  }
  if (body.action === 'ss_import_batch') {
    const orders = body.orders || []
    const fsMap: any = { awaiting_shipment: 'Open', on_hold: 'On Hold', shipped: 'Shipped', cancelled: 'Cancelled', awaiting_payment: 'Open', pending_fulfillment: 'Open' }
    let imported = 0
    for (const order of orders) {
      const fs = fsMap[order.status] || 'Open'
      for (const item of (order.items || [])) {
        const pn = (item.sku || '').trim().toUpperCase()
        if (!pn) continue
        // This path receives items already mapped by the caller (ss_order_audit's report shape),
        // so the field is `qty` rather than ShipStation's raw `quantity` - same zero handling.
        const _batchQty = (item.qty === undefined || item.qty === null) ? 1 : Number(item.qty)
        if (_batchQty <= 0) { console.log('[SS] ss_import_batch: skipping zero-quantity line', order.orderNumber, pn); continue }
        const { data: ex } = await db.from('sales').select('id')
          .in('order_number', [order.orderNumber, '#' + order.orderNumber])
          .eq('pn', pn).limit(1)
        if (ex?.length) continue
        await db.from('sales').insert({
          order_number: order.orderNumber, pn,
          qty: _batchQty, fulfillment_status: fs,
          source: 'ShipStation Import',
          sale_date: order.date || centralDateOnly(),
          customer_name: order.customer || null,
          tracking_number: order.tracking || null,
          carrier: order.carrier || null,
          created_at: order.date ? new Date(order.date + 'T12:00:00.000Z').toISOString() : new Date().toISOString(),
        })
        imported++
      }
    }
    return json({ imported })
  }
  const { resource_url, resource_type } = body
  console.log('[SS]', resource_type, resource_url)
  if (body.action === 'create_order') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const { orderNumber, customerName, customerEmail, pn, description, qty, shipTo, internalNotes, ssItems, requestedShippingService } = body
    if (!orderNumber || !pn) return json({ error: 'orderNumber and pn are required' }, 400)
    const items = (Array.isArray(ssItems) && ssItems.length)
      ? ssItems.map((it: any, i: number) => ({ lineItemKey: String(i + 1), sku: it.sku || it.pn || pn, name: it.name || it.description || it.sku || pn, quantity: it.quantity || it.qty || 1, unitPrice: 0 }))
      : [{ lineItemKey: '1', sku: pn, name: description || pn, quantity: qty || 1, unitPrice: 0 }]
    const safe = shipTo || {}
    const addrName = safe.name || customerName || 'Customer'
    const billToObj = { name: addrName, street1: safe.street1 || '', city: safe.city || '', state: safe.state || '', postalCode: safe.postal_code || '', country: safe.country || 'US' }
    const shipToObj = { ...billToObj, ...(safe.street2 ? { street2: safe.street2 } : {}) }
    const ssPayload: any = {
      orderNumber,
      orderDate: new Date().toISOString(),
      orderStatus: 'awaiting_shipment',
      customerUsername: customerEmail || undefined,
      customerEmail: customerEmail || undefined,
      billTo: billToObj,
      shipTo: shipToObj,
      items,
      internalNotes: internalNotes || ('TGK ERP order - ' + orderNumber),
      ...(requestedShippingService ? { requestedShippingService: String(requestedShippingService).slice(0, 100) } : {}),
      advancedOptions: { source: 'TGK ERP' }
    }
    // v23.101: pre-select the carrier and service on the ShipStation order when the typed speed matches
    // one of the account's services (names are compared ignoring case, spaces and symbols).
    let svcMatched = ''
    if (requestedShippingService) {
      try {
        const want = String(requestedShippingService).toLowerCase().replace(/[^a-z0-9]/g, '')
        const cRes = await fetch('https://ssapi.shipstation.com/carriers', { headers: { Authorization: 'Basic ' + auth } })
        const carriers: any[] = cRes.ok ? await cRes.json() : []
        let found: any = null
        const partial: any[] = []
        for (const c of carriers) {
          if (found) break
          const sRes = await fetch('https://ssapi.shipstation.com/carriers/listservices?carrierCode=' + encodeURIComponent(c.code), { headers: { Authorization: 'Basic ' + auth } })
          const svcs: any[] = sRes.ok ? await sRes.json() : []
          for (const sv of svcs) {
            const nm = String(sv.name || '').toLowerCase().replace(/[^a-z0-9]/g, '')
            if (nm === want) { found = { carrierCode: c.code, serviceCode: sv.code, name: sv.name }; break }
            if (want.length !== 0 ? (nm.indexOf(want) !== -1) : false) partial.push({ carrierCode: c.code, serviceCode: sv.code, name: sv.name })
          }
        }
        if (!found) { if (partial.length === 1) found = partial[0] }
        if (found) { ssPayload.carrierCode = found.carrierCode; ssPayload.serviceCode = found.serviceCode; svcMatched = String(found.name || '') }
      } catch (_) {}
    }
    const ssRes2 = await fetch('https://ssapi.shipstation.com/orders/createorder', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Basic ' + auth },
      body: JSON.stringify(ssPayload)
    })
    const ssRaw2 = await ssRes2.text()
    let ssData2: any = {}
    try { ssData2 = JSON.parse(ssRaw2) } catch (_) {}
    if (!ssRes2.ok) return json({ error: 'ShipStation ' + ssRes2.status + ': ' + (ssData2.ExceptionMessage || ssData2.message || ssRaw2.slice(0, 300)) }, 502)
    return json({ orderId: ssData2.orderId, orderNumber: ssData2.orderNumber, status: ssData2.orderStatus, service: svcMatched || null, requestedService: requestedShippingService || null })
  }
  if (body.action === 'check_tracking') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const orders = body.orders || []
    const results = []
    for (const ord of orders) {
      try {
        const res = await fetch('https://ssapi.shipstation.com/shipments?orderNumber=' + encodeURIComponent(ord.orderNumber) + '&pageSize=10', {
          headers: { Authorization: 'Basic ' + auth }
        })
        if (!res.ok) continue
        const payload = await res.json()
        const ship = (payload.shipments || [])[0]
        if (!ship?.trackingNumber) continue
        const tracking = ship.trackingNumber
        const carrier = (ship.carrierCode || '').toUpperCase()
        const shippedAt = ship.shipDate || new Date().toISOString()
        if (ord.type === 'warranty') {
          await db.from('warranty_claims').update({ tracking_number: tracking, carrier, shipped_at: shippedAt, status: 'Shipped' }).eq('id', ord.id)
        } else {
          await db.from('shipment_errors').update({ tracking_number: tracking, carrier, shipped_at: shippedAt }).eq('id', ord.id)
        }
        results.push({ id: ord.id, type: ord.type, tracking, carrier })
      } catch (_) {  }
    }
    return json({ updated: results.length, results })
  }
  if (body.action === 'get_box_dimensions') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const orderNumber = String(body.orderNumber || '')
    if (!orderNumber) return json({ error: 'orderNumber is required' }, 400)
    const auth = ssAuth()
    try {
      const res = await fetch('https://ssapi.shipstation.com/shipments?orderNumber=' + encodeURIComponent(orderNumber) + '&pageSize=5', {
        headers: { Authorization: 'Basic ' + auth }
      })
      if (!res.ok) return json({ error: 'ShipStation request failed (' + res.status + ')' }, 502)
      const payload = await res.json()
      const ship = (payload.shipments || [])[0]
      if (!ship) return json({ ok: true, found: false, note: 'No shipment on file yet for this order' })
      const dims = ship.dimensions
      // [FEATURE] 0" x 0" x 0" is NOT the same as "nobody entered dimensions". ShipStation records
      // an explicit all-zero size when a shipment went out in something with no rigid box
      // dimensions to speak of - in practice, a bubble mailer. Both cases previously collapsed to
      // the same hasDimensions:false result (0 is falsy, so the old check could not tell them
      // apart), which meant the ERP could only ever say "no dimensions on file, pick manually".
      // Flagging the all-zero case separately lets the Log Box modal suggest the mailer directly.
      const _dl = Number(dims?.length) || 0, _dw = Number(dims?.width) || 0, _dh = Number(dims?.height) || 0
      if (dims && _dl === 0 && _dw === 0 && _dh === 0) {
        return json({ ok: true, found: true, hasDimensions: false, zeroDimensions: true,
          units: dims.units || 'inches',
          note: 'ShipStation recorded this shipment as 0 x 0 x 0 - no rigid box' })
      }
      if (!dims || !dims.length || !dims.width || !dims.height) {
        return json({ ok: true, found: true, hasDimensions: false, note: 'ShipStation has this shipment but no dimensions were entered for it' })
      }
      return json({
        ok: true, found: true, hasDimensions: true,
        length: Number(dims.length), width: Number(dims.width), height: Number(dims.height),
        units: dims.units || 'inches'
      })
    } catch (e) {
      return json({ error: 'ShipStation lookup failed: ' + String((e as any)?.message || e) }, 500)
    }
  }
  if (body.action === 'create_return_label') {
    if (!Deno.env.get('SS_KEY')) return json({ error: 'SS_KEY not set' }, 400)
    const auth = ssAuth()
    const { orderNumber, trackingNumber, weightOz, carrierCode, serviceCode } = body
    let shipFrom: any = null, shipTo: any = null
    const searchUrl = trackingNumber
      ? 'https://ssapi.shipstation.com/shipments?trackingNumber=' + encodeURIComponent(trackingNumber) + '&pageSize=10'
      : 'https://ssapi.shipstation.com/shipments?orderNumber=' + encodeURIComponent(orderNumber||'') + '&pageSize=10'
    const ssSearch = await fetch(searchUrl, { headers: { Authorization: 'Basic ' + auth } })
    if (ssSearch.ok) {
      const sd = await ssSearch.json()
      const shipment = sd.shipments?.[0]
      if (shipment?.shipTo) { shipFrom = shipment.shipTo; shipTo = shipment.shipFrom }
    }
    if (!shipFrom && orderNumber) {
      const ordRes = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(orderNumber) + '&pageSize=5', { headers: { Authorization: 'Basic ' + auth } })
      if (ordRes.ok) { const od = await ordRes.json(); const ord = od.orders?.[0]; if (ord?.shipTo) shipFrom = ord.shipTo }
    }
    if (!shipFrom) return json({ error: 'Original shipment not found in ShipStation - ensure the order was fulfilled through ShipStation' }, 404)
    if (!shipTo) shipTo = { name: 'TGK Motorsport', company: 'TGK Motorsport', street1: '123 Warehouse Dr', city: 'Your City', state: 'CA', postalCode: '90210', country: 'US', residential: false }
    const labelPayload = {
      carrierCode: carrierCode || 'stamps_com',
      serviceCode: serviceCode || 'usps_priority_mail',
      packageCode: 'package',
      confirmation: 'none',
      shipDate: new Date().toISOString().slice(0, 10),
      weight: { value: weightOz || 16, units: 'ounces' },
      shipFrom, shipTo,
      isReturnLabel: true,
      testLabel: false
    }
    const labelRes = await fetch('https://ssapi.shipstation.com/shipments/createlabel', {
      method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Basic ' + auth },
      body: JSON.stringify(labelPayload)
    })
    const labelData = await labelRes.json()
    if (!labelRes.ok) return json({ error: labelData.ExceptionMessage || labelData.message || 'Label creation failed' }, 502)
    return json({ labelUrl: labelData.labelDownload?.pdf || null, trackingNumber: labelData.trackingNumber, carrier: labelData.carrierCode })
  }
  if (!resource_url) return new Response('no resource_url', { status: 400, headers: CORS })
  const ssKey = Deno.env.get('SS_KEY')!, ssSec = Deno.env.get('SS_SECRET')!
  const auth = btoa(ssKey + ':' + ssSec)
  // [v23.99] ShipStation's own SHIP_NOTIFY webhook delivers a URL ending "...&includeShipmentItems=False". The old check only asked "does the URL mention
  // includeShipmentItems?", so that URL was used as is, the shipment came back WITHOUT its items, nothing could be matched to an ERP line, and the
  // fallback (which deliberately never sweeps an On Hold line into Shipped) left every held line On Hold with no tracking and no stock deducted.
  // The "Get Tracking" button built its own URL with the items switched on, which is why only that worked. Always ask for the items.
  const fetchUrl = /includeShipmentItems=/i.test(resource_url)
    ? resource_url.replace(/includeShipmentItems=\w+/i, 'includeShipmentItems=true')
    : resource_url + (resource_url.includes('?') ? '&' : '?') + 'includeShipmentItems=true'
  // [security] The ShipStation key is only ever sent to ShipStation. Redirects are refused.
  if (!isShipStationUrl(fetchUrl)) return new Response('resource_url not allowed', { status: 400, headers: CORS })
  const ssRes = await fetch(fetchUrl, { headers: { Authorization: 'Basic ' + auth }, redirect: 'error' })
  if (!ssRes.ok) return new Response('SS fetch failed: ' + ssRes.status, { status: 502, headers: CORS })
  const data = await ssRes.json()
  // [AUDIT] Every ShipStation delivery first finishes any deduction an earlier delivery left pending.
  if (resource_type === 'SHIP_NOTIFY' || resource_type === 'ORDER_SHIPPED') {
    try { const r = await retryPendingDeductions(25); if (r.tried) console.log('[SS] pending deductions retried:', JSON.stringify(r)) } catch (e) { console.warn('[SS] pending retry failed', e) }
  }
  if (resource_type === 'SHIP_NOTIFY' || resource_type === 'ORDER_SHIPPED' || resource_type === 'ITEM_SHIP_NOTIFY'
      || resource_type === 'ITEM_SHIPPED' || resource_type === 'FULFILLMENT_SHIPPED') {
    const shipments = data.shipments ?? [data]
    for (const ship of shipments) {
      const orderNum = ship.orderNumber
      if (ship.voided) { console.log('[SS] voided shipment ignored:', orderNum, ship.trackingNumber); continue }
      const tracking = ship.trackingNumber
      const carrier = ship.carrierCode?.toUpperCase() || ''
      const shippedAt = new Date().toISOString()
      const rawSkus = (ship.shipmentItems ?? []).flatMap((i: any) => [i.sku, i.name, i.lineItemKey].filter(Boolean))
      console.log('[SS] order', orderNum, 'tracking', tracking, 'rawSkus', JSON.stringify(rawSkus))
      if (orderNum?.startsWith('SHERROR-')) {
        const errorId = orderNum.replace('SHERROR-', '')
        const { data: seRow } = await db.from('shipment_errors')
          .select('expected_pn,expected_qty,line_items,resolution,status').eq('id', errorId).maybeSingle()
        await db.from('shipment_errors').update({
          tracking_number: tracking, carrier, shipped_at: shippedAt,
          status: 'Resolved', resolved_at: shippedAt
        }).eq('id', errorId)
        const seRes = String(seRow?.resolution || '').toLowerCase()
        const seShipsNothing = (seRes === 'refund' || seRes === 'refunded' || seRes === 'write_off' || seRes === 'no_action')
        if (!seShipsNothing) {
          const seItems = (Array.isArray(seRow?.line_items) && seRow.line_items.length)
            ? seRow.line_items
            : (seRow?.expected_pn ? [{ pn: seRow.expected_pn, qty: seRow.expected_qty }] : [])
          for (const it of seItems) {
            if (!it || !it.pn || it.own_unit) continue
            await deductForShipment(it.pn, Number(it.qty) || 1, tracking, 'SHERROR-' + errorId)
          }
        }
        console.log('[SS] SHERROR', errorId, 'resolved + deducted, tracking', tracking)
        continue
      }
      if (orderNum?.startsWith('WARRANTY-')) {
        const claimId = orderNum.replace('WARRANTY-', '')
        const { data: wRow } = await db.from('warranty_claims')
          .select('pn,claim_items,resolution_type,status').eq('id', claimId).maybeSingle()
        await db.from('warranty_claims').update({
          tracking_number: tracking, carrier, shipped_at: shippedAt,
          status: 'Resolved', resolved_at: shippedAt
        }).eq('id', claimId)
        const wRes = String(wRow?.resolution_type || '').toLowerCase()
        const wShips = (wRes === 'replacement' || wRes === 'repair' || wRes === '')
        if (wRow && wShips) {
          const items = (Array.isArray(wRow.claim_items) && wRow.claim_items.length)
            ? wRow.claim_items
            : (wRow.pn ? [{ pn: wRow.pn, qty: 1 }] : [])
          for (const it of items) {
            if (!it || !it.pn || it.own_unit) continue
            await deductForShipment(it.pn, Number(it.qty) || 1, tracking, 'WARRANTY-' + claimId)
          }
        }
        console.log('[SS] WARRANTY', claimId, 'resolved + deducted, tracking', tracking)
        continue
      }
      const salesNum = (orderNum || '').replace(/^Manual_/i, '')
      let { num: resolvedOrderNumOrNull, viaSplit } = await resolveShipmentOrder(salesNum, ship)
      if (!resolvedOrderNumOrNull) {
        // [v23.103] a combined order has a number of its own: find its lines by Shopify line item id instead
        const _fl = await foreignLinesFor(ship.shipmentItems ?? [])
        if (_fl.length) {
          resolvedOrderNumOrNull = _fl[0].order_number; viaSplit = false
          await db.from('ss_order_links').upsert({ ss_order_number: salesNum, erp_order_number: _fl[0].order_number }, { onConflict: 'ss_order_number' })
          console.log('[SS][merge] shipment for', salesNum, 'is not an ERP order number; its items belong to ERP order', _fl[0].order_number)
        } else {
          console.warn('[SS] order not in ERP, not a split child and no line item id matches:', salesNum, '- skipping')
          await logEdgeError('Shipment ' + tracking + ' for ShipStation order ' + salesNum + ' matched no ERP order (not a known order number, split or merge). Nothing was changed - mark the order(s) shipped in the ERP by hand.')
          continue
        }
      }
      const resolvedOrderNum = resolvedOrderNumOrNull as string
      let { data: erpLinesRaw, error: _elErr } = await db.from('sales')
        .select('id,pn,fulfillment_status,qty,deduct_pending,shopify_line_item_id,qty_shipped,deduct_qty,tracking_number').eq('order_number', resolvedOrderNum)
      if (_elErr) ({ data: erpLinesRaw, error: _elErr } = await db.from('sales').select('id,pn,fulfillment_status,qty,deduct_pending,shopify_line_item_id').eq('order_number', resolvedOrderNum))
      if (_elErr) ({ data: erpLinesRaw, error: _elErr } = await db.from('sales').select('id,pn,fulfillment_status,qty,deduct_pending').eq('order_number', resolvedOrderNum))
      if (_elErr) ({ data: erpLinesRaw } = await db.from('sales').select('id,pn,fulfillment_status,qty').eq('order_number', resolvedOrderNum))
      let erpLines: any[] = erpLinesRaw ?? []
      const qtyTracking = _qtyColsOk && erpLines.length > 0 && ('qty_shipped' in erpLines[0])
      const allErpPns = erpLines.map((l: any) => l.pn as string)
      const norm = (s: string) => s.trim().toUpperCase()
      // The two sides often carry DIFFERENT aliases of the same item (legacy pn vs new_sku), so both are resolved to the canonical pn.
      const _aliasList = [...new Set([...allErpPns, ...rawSkus])].filter(Boolean)
      const _canonMap: Record<string, string> = {}
      if (_aliasList.length) {
        const { data: a1 } = await db.from('assemblies').select('pn').in('pn', _aliasList)
        ;(a1 || []).forEach((r: any) => { _canonMap[norm(r.pn)] = r.pn })
        const { data: a2 } = await db.from('assemblies').select('pn,new_sku').in('new_sku', _aliasList)
        ;(a2 || []).forEach((r: any) => { if (r.new_sku) _canonMap[norm(r.new_sku)] = r.pn })
        const { data: p1 } = await db.from('parts').select('pn').in('pn', _aliasList)
        ;(p1 || []).forEach((r: any) => { if (!(norm(r.pn) in _canonMap)) _canonMap[norm(r.pn)] = r.pn })
        const { data: p2 } = await db.from('parts').select('pn,new_sku').in('new_sku', _aliasList)
        ;(p2 || []).forEach((r: any) => { if (r.new_sku && !(norm(r.new_sku) in _canonMap)) _canonMap[norm(r.new_sku)] = r.pn })
      }
      const canon = (raw: string): string => { const n = norm(raw); return _canonMap[n] || n }
      const _TERMINAL = ['shipped', 'delivered', 'cancelled', 'canceled', 'refunded', 'returned', 'fulfilled']
      // [v23.102] Match by Shopify line item id, then exact canonical SKU, and work out how many units of each line this label covers.
      // (The substring fallback is gone: a short SKU matching a longer one marked the wrong line Shipped and deducted the wrong part.)
      const { got, unmatched } = allocateShipment(erpLines, ship.shipmentItems ?? [], canon)
      // [v23.103] items that belong to ANOTHER ERP order (a merge) are matched by Shopify line item id and shipped with this one
      if (unmatched.length) {
        const _more = await foreignLinesFor(unmatched, new Set(erpLines.map((l: any) => l.id)))
        if (_more.length) {
          const _a2 = allocateShipment(_more, unmatched, canon)
          for (const [k, v] of _a2.got) got.set(k, (got.get(k) || 0) + v)
          erpLines = erpLines.concat(_more)
          unmatched.splice(0, unmatched.length, ..._a2.unmatched)
          console.log('[SS][merge]', _more.length, 'line(s) from other ERP order(s) matched by line item id:', JSON.stringify(_more.map((l: any) => l.order_number)))
        }
      }
      if (!got.size && !viaSplit) {
        // The one safe guess: an order with a single open line and a shipment with a single item can only be that line.
        const _open = erpLines.filter((l: any) => { const st = String(l.fulfillment_status || '').toLowerCase(); return !_TERMINAL.includes(st) && st !== 'on hold' })
        const _its = (ship.shipmentItems ?? []).filter((i: any) => ssItemQty(i) > 0)
        if (_open.length === 1 && _its.length === 1) {
          got.set(_open[0].id, ssItemQty(_its[0]))
          console.warn('[SS] order', resolvedOrderNum, 'item', JSON.stringify({ sku: _its[0]?.sku, name: _its[0]?.name }), 'matched nothing by id or SKU; it is the order\'s only open line, so it was used')
        }
      }
      if (!got.size) {
        const _held = erpLines.filter((l: any) => l.fulfillment_status === 'On Hold').length
        if (viaSplit) console.warn('[SS] split child', salesNum, 'matched no SKU on parent', resolvedOrderNum, '- refusing blanket update, no lines touched')
        await logEdgeError('Shipment ' + tracking + ' for order ' + resolvedOrderNum + ' matched NO ERP line' + (_held ? ' - ' + _held + ' On Hold line(s) were left On Hold' : '')
          + '. ERP lines: ' + allErpPns.join(', ') + ' | ShipStation items: ' + JSON.stringify((ship.shipmentItems ?? []).map((i: any) => ({ sku: i?.sku, name: i?.name, lineItemKey: i?.lineItemKey }))).slice(0, 500)
          + ' - nothing was changed; mark the line(s) Shipped in the ERP by hand.')
        continue
      }
      if (unmatched.length) console.warn('[SS] shipment', tracking, 'order', resolvedOrderNum, ':', unmatched.length, 'shipped item(s) matched no ERP line:', JSON.stringify(unmatched.map((i: any) => i?.sku || i?.name)))
      console.log('[SS] matched lines', JSON.stringify([...got.entries()]), 'of', allErpPns.length, viaSplit ? '(via split link)' : '')

      // What this label means for each matched line.
      const _activeLines = erpLines.filter((l: any) => !l.order_number && !_NOT_SHIPPABLE.includes(String(l.fulfillment_status || '').toLowerCase())) // this order's own lines (merged-in lines carry order_number)
      const plans: any[] = []
      let anyPartialQty = false
      for (const line of erpLines) {
        if (!got.has(line.id)) continue
        const lineQty = Number(line.qty) || 1
        const soFar = lineShippedSoFar(line)
        if (qtyTracking && soFar > 0 && await shipmentAlreadyCounted(line, tracking)) { console.log('[SS] label', tracking, 'is already counted on line', line.id, '(' + soFar + ' of ' + lineQty + ' shipped) - not counting it again'); continue }
        let deduct: number, full: boolean
        if (qtyTracking) { deduct = Math.min(got.get(line.id) || 0, Math.max(0, lineQty - soFar)); full = soFar + deduct >= lineQty }
        else { deduct = Math.max(0, lineQty - soFar); full = true } // columns not migrated: whole line, as before
        if (!full) anyPartialQty = true
        // a deduction an earlier delivery left unfinished is finished now, together with this label's share
        const carry = line.deduct_pending === true ? (Number(line.deduct_qty) > 0 ? Number(line.deduct_qty) : soFar) : 0
        plans.push({ line, deduct, full, newShipped: soFar + deduct, pend: carry + deduct })
      }
      const isSplit = plans.length > 0 && (anyPartialQty || plans.filter((p: any) => !p.line.order_number).length < _activeLines.length)

      // [AUDIT v23.65] each line is flagged deduct_pending BEFORE it is marked shipped, and cleared once its stock is deducted.
      for (const pl of plans) {
        if (pl.pend > 0) {
          await markDeductPending([pl.line.id], true)
          await setLineQtyCols(pl.line.id, { deduct_qty: pl.pend })
        }
        const upd: any = { tracking_number: tracking, carrier, shipped_at: shippedAt }
        if (pl.deduct > 0) { upd.fulfillment_status = pl.full ? 'Shipped' : 'Partial'; if (!pl.line.order_number) upd.is_split_shipment = isSplit }
        await db.from('sales').update(upd).eq('id', pl.line.id)
        if (pl.deduct > 0 && qtyTracking) await setLineQtyCols(pl.line.id, { qty_shipped: pl.newShipped })
      }
      if (isSplit) {
        for (const l of erpLines) {
          if (got.has(l.id) || l.order_number) continue
          if (['Open', 'Packed'].includes(l.fulfillment_status)) await db.from('sales').update({ fulfillment_status: 'Partial', is_split_shipment: true }).eq('id', l.id)
        }
      }
      for (const pl of plans) if (pl.pend > 0) await deductLine({ ...pl.line, deduct_qty: pl.pend }, tracking, pl.line.order_number || resolvedOrderNum)
    }
  }
  if (resource_type === 'NEW_ORDER') {
    const order = data
    const orderNum = order.orderNumber
    const source = (order.orderSource || order.advancedOptions?.source || '').toLowerCase()
    const isShopify = source.includes('shopify') || source.includes('api')
    if (order?.advancedOptions?.parentId || order?.advancedOptions?.parentOrderId) {
      await linkSplitChild(order)
      console.log('[SS] NEW_ORDER: split child', orderNum, '- linked to parent, not imported')
      return ok('ok')
    }
    if (isMergedOrder(order)) {
      await linkMergedOrder(order)
      console.log('[SS] NEW_ORDER: combined order', orderNum, '- linked to its ERP order(s), not imported as a new order')
      return ok('ok')
    }
    if (!isShopify && orderNum) {
      const salesNum = (orderNum || '').replace(/^Manual_/i, '')
      const { data: existing } = await db.from('sales').select('id').eq('order_number', salesNum).limit(1)
      if (!existing?.length) {
        for (const item of (order.items || [])) {
          const _newOrderQty = ssItemQty(item)
          if (_newOrderQty <= 0) { console.log('[SS] NEW_ORDER: skipping zero-quantity line', salesNum, item.sku || item.name); continue }
          await db.from('sales').insert({
            order_number: salesNum,
            pn: item.sku ? item.sku.trim().toUpperCase() : (item.name || '').trim(),
            qty: _newOrderQty,
            fulfillment_status: 'Open',
            source: 'ShipStation Manual',
            customer_name: order.shipTo?.name || null,
            customer_email: order.customerEmail || null,
            sale_date: centralDateOnly(order.orderDate)
          })
        }
        console.log('[SS] NEW_ORDER: created', orderNum, 'from ShipStation (source:', source || 'manual', ')')
      }
    }
  }
  if (resource_type === 'ORDER_NOTIFY') {
    const orders = Array.isArray(data?.orders) ? data.orders : (data?.orderNumber ? [data] : [])
    queueCustomsFill(orders)   // [v23.113] customs lines on a new international order at once
    for (const order of orders) {
      if (!order.orderNumber) continue
      const rawNum = stripHash(order.orderNumber)
      let resolvedNum = await erpOrderNumberFor(rawNum)
      if (!resolvedNum) resolvedNum = await linkSplitChild(order)
      if (!resolvedNum) resolvedNum = await linkMergedOrder(order) // [v23.103]
      if (!resolvedNum) continue
      // [FIX] Same root cause as hold_sync above, confirmed on order #10497: a single order
      // number can have MULTIPLE ShipStation order records (one per split shipment), each with
      // its own orderId, orderStatus, and item list. Selecting pn alongside id/fulfillment_status
      // so both branches below can match against THIS webhook's specific order.items instead of
      // touching every ERP line sharing the order number.
      let { data: erpLinesRaw, error: _elErr } = await db.from('sales')
        .select('id,pn,fulfillment_status,qty_shipped,is_split_shipment').eq('order_number', resolvedNum)
      if (_elErr) ({ data: erpLinesRaw } = await db.from('sales').select('id,pn,fulfillment_status').eq('order_number', resolvedNum))   // [v23.111] split columns not migrated
      const erpLines = erpLinesRaw ?? []
      if (!erpLines.length) continue
      const rawSkus = (order.items || []).map((i: any) => (i.sku || i.name || '').trim()).filter(Boolean)
      // [FIX] Was a raw substring match (e === k || e.includes(k) || k.includes(e)). That both
      // missed real matches when the ERP line and ShipStation carried different aliases of the
      // same item, and made false ones - a short SKU is a substring of plenty of longer ones.
      // Canonical resolution, same as hold_sync, so the two paths agree on which line is which.
      const canon = await buildCanonMap([...rawSkus, ...erpLines.map((l: any) => l.pn || '')])
      const recCanon = new Set(rawSkus.map((x: string) => canon(x)))
      const matchesThisRecord = (l: any) => recCanon.has(canon(l.pn || ''))
      // [v23.103] lines of OTHER ERP orders that were merged into this ShipStation record follow its hold / release
      const _merged = order.orderStatus === 'cancelled' ? [] : await foreignLinesFor(order.items || [], new Set(erpLines.map((l: any) => l.id)))
      if (_merged.length) {
        const _ids = _merged.filter((l: any) => order.orderStatus === 'on_hold' ? ['Open', 'Packed', 'Partial'].includes(l.fulfillment_status) : (order.orderStatus === 'awaiting_shipment' && l.fulfillment_status === 'On Hold')).map((l: any) => l.id)
        if (_ids.length) { if (order.orderStatus === 'on_hold') await db.from('sales').update({ fulfillment_status: 'On Hold' }).in('id', _ids); else await releaseHeld(_merged.filter((l: any) => _ids.includes(l.id))) }   // [v23.111]
      }
      if (order.orderStatus === 'cancelled' && order?.advancedOptions?.mergedOrSplit === true) {
        // a record that was merged away reads as cancelled; the customer's order is not. Shopify's own cancel webhook is the authority.
        console.log('[SS] ORDER_NOTIFY: cancelled record is flagged merged/split - not cancelling', resolvedNum, 'in the ERP')
      } else if (order.orderStatus === 'cancelled') {
        await db.from('sales').update({ fulfillment_status: 'Cancelled', cancelled_at: new Date().toISOString() }).eq('order_number', resolvedNum).in('fulfillment_status', ['Open', 'Packed', 'Partial', 'partial', 'On Hold', 'Pre-Order', 'Pre-order'])
        console.log('[SS] ORDER_NOTIFY -> Cancelled:', resolvedNum)
      } else if (order.orderStatus === 'on_hold') {
        // matchesThisRecord scopes the hold to the SKUs actually on THIS ShipStation record -
        // rawSkus falls back to "match everything" only if ShipStation's payload carried no
        // items at all, same fallback philosophy the SHIP_NOTIFY handler already uses elsewhere
        // in this file rather than silently doing nothing.
        // An item-less payload still holds the whole order: over-holding is safe and recoverable,
        // whereas guessing which lines to leave open is not.
        const ids = erpLines.filter((l: any) => ['Open','Packed','Partial'].includes(l.fulfillment_status) && (!rawSkus.length || matchesThisRecord(l))).map((l: any) => l.id)
        if (ids.length) await db.from('sales').update({ fulfillment_status: 'On Hold' }).in('id', ids)
        console.log('[SS] ORDER_NOTIFY -> On Hold:', resolvedNum, ids.length, 'of', erpLines.length, 'line(s) matched')
      } else if (order.orderStatus === 'awaiting_shipment') {
        // [FIX] Root cause of lines flip-flopping Open <-> On Hold (and the dashboard alert that
        // depends on Open lines blinking with them). A split order has several ShipStation records
        // under ONE order number, and the same SKU can sit in more than one of them - qty 2 with
        // one unit ready and one held. This released any line matching the READY record, without
        // looking at the siblings; the next hold_sync then saw the sibling still on_hold and
        // re-held it; the next ORDER_NOTIFY (ShipStation sends one on nearly any edit) released it
        // again, indefinitely. A line is now released only if NO on-hold sibling still contains it.
        // An item-less payload releases nothing: releasing on a guess is the unsafe direction.
        let ids: string[] = []
        if (rawSkus.length) {
          const heldBySibling = new Set<string>()
          let siblingsOk = false
          try {
            const sr = await fetch('https://ssapi.shipstation.com/orders?orderNumber=' + encodeURIComponent(rawNum) + '&pageSize=50', { headers: { Authorization: 'Basic ' + ssAuth() } })
            if (sr.ok) {
              const sd = await sr.json()
              const sibs = (sd.orders || []).filter((o: any) => stripHash(o.orderNumber || '') === rawNum && o.orderId !== order.orderId)
              const sibSkus: string[] = []
              sibs.forEach((o: any) => (o.items || []).forEach((i: any) => { const v = (i.sku || i.name || '').trim(); if (v) sibSkus.push(v) }))
              const sibCanon = await buildCanonMap(sibSkus)
              sibs.filter((o: any) => o.orderStatus === 'on_hold').forEach((o: any) =>
                (o.items || []).forEach((i: any) => { const v = (i.sku || i.name || '').trim(); if (v) heldBySibling.add(sibCanon(v)) }))
              siblingsOk = true
            }
          } catch (_e) { /* siblingsOk stays false - handled below */ }
          if (!siblingsOk) {
            // Could not see the siblings, so cannot rule out a flip-flop. Leave it for hold_sync,
            // which evaluates every record at once and so cannot disagree with itself.
            console.log('[SS] ORDER_NOTIFY -> could not read sibling records for', resolvedNum, '- release deferred to hold_sync')
          } else {
            ids = erpLines.filter((l: any) => l.fulfillment_status === 'On Hold' && matchesThisRecord(l) && !heldBySibling.has(canon(l.pn || ''))).map((l: any) => l.id)
            const blocked = erpLines.filter((l: any) => l.fulfillment_status === 'On Hold' && matchesThisRecord(l) && heldBySibling.has(canon(l.pn || ''))).length
            if (blocked) console.log('[SS] ORDER_NOTIFY ->', blocked, 'line(s) on', resolvedNum, 'kept On Hold - an on-hold sibling record still holds that SKU')
          }
        }
        if (ids.length) {
          // Re-check THIS SPECIFIC ShipStation order record's live status by orderId rather than
          // searching the on-hold list by order number - a search by number would find a
          // DIFFERENT still-held sibling record sharing the same order number and wrongly refuse
          // to release lines that belong to the shipment this webhook is actually about.
          let stillOnHold = false, checkSucceeded = false
          if (order.orderId) {
            const live = await fetchSSOrder(order.orderId)
            if (live) { stillOnHold = (live.orderStatus === 'on_hold'); checkSucceeded = true }
          }
          if (checkSucceeded && !stillOnHold) {
            await releaseHeld(erpLines.filter((l: any) => ids.includes(l.id)))   // [v23.111] a part-shipped line goes back to Partial
            console.log('[SS] ORDER_NOTIFY -> Released hold:', resolvedNum, ids.length, 'line(s)')
          } else if (!checkSucceeded) {
            console.log('[SS] ORDER_NOTIFY -> could not verify hold status for', resolvedNum, '(orderId', order.orderId, ') - release skipped this time, hold_sync will catch it on the next pass if appropriate')
          } else {
            console.log('[SS] ORDER_NOTIFY -> awaiting_shipment received for', resolvedNum, 'but this specific ShipStation record still reports on_hold - release skipped')
          }
        }
      }
    }
  }
  if (resource_type === 'ORDER_CANCELLED') {
    const rawNum = stripHash(data?.orderNumber || '')
    if (rawNum) {
      const { data: ex1 } = await db.from('sales').select('id').eq('order_number', '#' + rawNum).limit(1)
      const resolvedNum = ex1?.length ? '#' + rawNum : rawNum
      await db.from('sales').update({ fulfillment_status: 'Cancelled', cancelled_at: new Date().toISOString() }).eq('order_number', resolvedNum).in('fulfillment_status', ['Open', 'Packed', 'Partial', 'partial', 'On Hold', 'Pre-Order', 'Pre-order'])
    }
  }
  return ok('ok')
}

// ===================================================================================================================
// [v23.98] WEBHOOK LOG. Needs the tables from ops_setup.sql; until they exist this does nothing at all.
//   * Every webhook is recorded (topic, order, ok / error, how long it took) so a missing or failing one is visible in the ERP
//     (Integrations > Background Jobs) and the nightly reconciliation can tell whether webhooks are still arriving.
//
//   * Logging never throws, never changes what the handler does, and costs two quick queries.
// ===================================================================================================================
const _errByReq = new WeakMap<Request, string>()
let _whTable = true
const _missingTable = (m: unknown) => /does not exist|schema cache|relation/i.test(String(m || ''))

async function whRecord(source: string, topic: string, extId: string | null, ref: string, via: string, err: string | null, ms: number): Promise<void> {
  if (!_whTable) return
  try {
    const row = { status: err ? 'error' : 'ok', error: err ? String(err).slice(0, 500) : null, finished_at: new Date().toISOString(), duration_ms: ms }
    if (extId) {
      const { data } = await db.from('webhook_events').select('id,deliveries').eq('source', source).eq('external_id', extId).limit(1)
      if (data && data.length) { await db.from('webhook_events').update({ ...row, deliveries: (data[0].deliveries || 1) + 1 }).eq('id', data[0].id); return }
    }
    const { error } = await db.from('webhook_events').insert({ source, topic, external_id: extId, ref, via, ...row })
    if (error && _missingTable(error.message)) _whTable = false
    else if (error && extId && /duplicate key|23505|unique/i.test(String(error.code || '') + ' ' + String(error.message || ''))) {
      // two deliveries of the same webhook finished at the same instant and the other one logged first: count this one on its row
      const { data } = await db.from('webhook_events').select('id,deliveries').eq('source', source).eq('external_id', extId).limit(1)
      if (data && data.length) await db.from('webhook_events').update({ ...row, deliveries: (data[0].deliveries || 1) + 1 }).eq('id', data[0].id)
    }
  } catch (_) { /* never let logging break a webhook */ }
}

Deno.serve(async (req) => {
  let hook: { type: string; ref: string } | null = null
  if (req.method === 'POST') {
    try { const b: any = await req.clone().json(); if (b && b.resource_type && b.resource_url && !b.action) hook = { type: String(b.resource_type), ref: String(b.resource_url).split('?').pop()!.slice(0, 80) } } catch (_) { /* not a ShipStation webhook */ }
  }
  const t0 = Date.now()
  let res: Response
  try { res = await handleRequest(req) }
  catch (e) { if (hook) await whRecord('shipstation', hook.type, null, hook.ref, 'webhook', String((e as any)?.message || e), Date.now() - t0); throw e }
  if (hook) {
    let err: string | null = null
    if (res.status >= 400) { err = 'HTTP ' + res.status; try { err += ' ' + (await res.clone().text()).slice(0, 200) } catch (_) { /* keep the status only */ } }
    await whRecord('shipstation', hook.type, null, hook.ref, 'webhook', err, Date.now() - t0)
  }
  return res
})