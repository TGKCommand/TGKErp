/* Drop-ship queue add-on: shows Shopify's outside vendor and status (Printful, Collective),
   and the shipping option the customer picked at checkout.
   Also moves an Open line to Ordered once the supplier has accepted it or is working on it. */
(() => {
  const URL_ = 'https://piamamighqiielfztgic.supabase.co'
  const KEY = 'sb_publishable_JHTuiKlkCD_EHoyDtWtKsQ_gyQ6kgfJ'
  const cache = new Map() // order number -> { at, parts }
  let busy = false

  const token = () => { try { return JSON.parse(localStorage.getItem('sb-piamamighqiielfztgic-auth-token'))?.access_token } catch { return null } }
  const call = async (path, opts = {}) => {
    const r = await fetch(URL_ + path, { ...opts, headers: { apikey: KEY, Authorization: 'Bearer ' + token(), 'Content-Type': 'application/json', ...(opts.prefer ? { Prefer: opts.prefer } : {}) } })
    if (!r.ok) throw new Error(path.split('?')[0] + ' ' + r.status)
    return r.json()
  }

  function queueRows() {
    const out = []
    for (const table of document.querySelectorAll('table')) {
      const heads = [...table.querySelectorAll('th')].map(h => h.textContent.trim().toUpperCase())
      const col = n => heads.indexOf(n)
      if (['SKU', 'ORDER', 'SHIP TO', 'VENDOR', 'STATUS'].some(n => col(n) < 0)) continue
      for (const tr of table.querySelectorAll('tbody tr')) {
        const td = tr.children
        if (td.length < heads.length) continue
        const order = (td[col('ORDER')].textContent.match(/#\d+/) || [])[0]
        if (order) out.push({ tr, order, sku: td[col('SKU')].textContent.trim().toUpperCase(), pn: td[col('SKU')].textContent.trim(), ship: td[col('SHIP TO')], vendor: td[col('VENDOR')], status: td[col('STATUS')] })
      }
    }
    return out
  }

  const partFor = row => (cache.get(row.order)?.parts || []).find(p =>
    (p.outside || /printful|collective/i.test(p.vendor)) && p.skus.some(s => s.trim().toUpperCase() === row.sku))

  // Only ever Open -> Ordered. Shipped, On Hold and rejected lines are left alone.
  const tried = new Set()
  async function markOrdered(rows) {
    let moved = 0
    for (const row of rows) {
      const id = row.order + '|' + row.pn
      if (tried.has(id) || !['Accepted', 'In progress'].includes(partFor(row)?.status)) continue
      tried.add(id)
      try {
        const q = `order_number=eq.${encodeURIComponent(row.order)}&pn=eq.${encodeURIComponent(row.pn)}&fulfillment_status=eq.Open`
        const done = await call('/rest/v1/sales?' + q, { method: 'PATCH', prefer: 'return=representation', body: JSON.stringify({ fulfillment_status: 'Ordered' }) })
        moved += done.length
      } catch (e) { console.warn('[vendor-status]', e.message) }
    }
    // reload the queue so tabs and counts are right
    if (moved) [...document.querySelectorAll('button')].find(b => /^\W*Refresh$/.test(b.textContent.trim()) && b.offsetParent)?.click()
  }

  // Anything quicker than the usual service stands out, so it is not ordered by ground.
  const FAST = /express|expedit|overnight|next.?day|second.?day|2nd.?day|[123].?day|priority|\bair\b|rush|saver/i
  const NOT_FAST = /standard|ground|economy|international|worldwide|[3-9] ?(-|to) ?\d+/i
  function paintShipping(row) {
    const lines = cache.get(row.order)?.shipping
    if (!lines || row.ship.querySelector('[data-sm]')) return
    const el = document.createElement('div')
    el.dataset.sm = '1'
    const text = lines.map(l => l.title + (l.amount > 0 ? ' ($' + l.amount.toFixed(2) + ')' : /free/i.test(l.title) ? '' : ' (free)')).join(' + ')
    const fast = lines.some(l => FAST.test(l.title) && !NOT_FAST.test(l.title))
    el.textContent = text || 'No shipping option on this order'
    el.title = text ? 'What the customer chose at checkout' : 'Shopify has no shipping line for this order'
    el.style.cssText = 'margin-top:3px;font-size:var(--t-xs);font-weight:600;' + (fast
      ? 'display:inline-block;background:#fff0d9;color:#8a5200;border-radius:4px;padding:1px 6px'
      : 'color:var(' + (text ? '--teal' : '--text3') + ')')
    ;(row.ship.querySelector('div > div') || row.ship).appendChild(el)
  }

  function paint(row) {
    paintShipping(row)
    const part = partFor(row)
    if (!part || row.status.querySelector('[data-vs]')) return
    const tag = (cell, text, bg, fg) => {
      const el = document.createElement('span')
      el.dataset.vs = '1'
      el.textContent = text
      el.style.cssText = `display:inline-block;border-radius:20px;padding:3px 10px;font-weight:600;background:${bg};color:${fg}`
      cell.replaceChildren(el)
    }
    const bad = part.status === 'Rejected' || part.status === 'Cancelled'
    tag(row.vendor, part.vendor, 'transparent', 'inherit')
    tag(row.status, part.status, bad ? '#fde1e1' : part.status === 'Shipped' ? '#dcf3e6' : '#fff0d9', bad ? '#a11d1d' : part.status === 'Shipped' ? '#12653a' : '#8a5200')
    if (!bad) for (const b of row.tr.querySelectorAll('button'))
      if (/Mark Ordered|Mark Shipped|Fulfilled via Shopify/i.test(b.textContent)) b.style.display = 'none'
  }

  async function run() {
    if (busy || !token()) return
    const rows = queueRows()
    if (!rows.length) return
    const need = [...new Set(rows.map(r => r.order))].filter(o => !(Date.now() - cache.get(o)?.at < 300000))
    if (need.length) {
      busy = true
      try {
        const list = need.map(o => `"${o}"`).join(',')
        const sales = await call('/rest/v1/sales?select=order_number,shopify_order_id&shopify_order_id=not.is.null&order_number=in.' + encodeURIComponent('(' + list + ')'))
        const ids = [...new Set(sales.map(s => s.shopify_order_id))]
        need.forEach(o => cache.set(o, { at: Date.now(), parts: [] }))
        for (let i = 0; i < ids.length; i += 25) {
          const data = await call('/functions/v1/shopify-vendor-status', { method: 'POST', body: JSON.stringify({ orderIds: ids.slice(i, i + 25) }) })
          if (!data.canSeeVendors) console.warn('[vendor-status] Shopify token cannot see outside vendors')
          data.orders.forEach(o => cache.set(o.order, { at: Date.now(), parts: o.parts, shipping: o.shipping }))
        }
      } catch (e) {
        need.forEach(o => cache.set(o, { at: Date.now(), parts: [] }))
        console.warn('[vendor-status]', e.message)
      } finally { busy = false }
    }
    const now = queueRows()
    now.forEach(paint)
    await markOrdered(now)
  }

  let timer
  new MutationObserver(() => { clearTimeout(timer); timer = setTimeout(run, 300) }).observe(document.body, { childList: true, subtree: true })
  run()
})()
