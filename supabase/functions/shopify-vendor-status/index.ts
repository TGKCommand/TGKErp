// shopify-vendor-status: read-only. Reports what Shopify says about who is fulfilling an order
// (Printful, Collective, etc) and how far along it is. Writes nothing; returns no customer data.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const CORS = {
  'Access-Control-Allow-Origin': 'https://erp.tgkmotorsport.com',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } })

const STAFF_ROLES = ['admin', 'super_user']
const API = '2026-07'

const ORDERS = `query($ids: [ID!]!) { nodes(ids: $ids) { ... on Order {
  id name
  fulfillmentOrders(first: 10) { nodes {
    status requestStatus
    assignedLocation { name location { isFulfillmentService } }
    lineItems(first: 50) { nodes { sku } }
    fulfillments(first: 5) { nodes { status trackingInfo { number company url } } }
  } }
} } }`

// One plain label per fulfillment order. Shipped needs a real, successful fulfillment.
export function label(fo: any): string {
  const done = (fo.fulfillments?.nodes || []).some((f: any) => f.status === 'SUCCESS')
  if (fo.status === 'CLOSED' && done) return 'Shipped'
  if (fo.status === 'CANCELLED') return 'Cancelled'
  if (fo.requestStatus === 'REJECTED') return 'Rejected'
  if (fo.status === 'ON_HOLD') return 'On hold'
  if (fo.status === 'IN_PROGRESS') return 'In progress'
  if (fo.requestStatus === 'ACCEPTED') return 'Accepted'
  if (fo.requestStatus === 'SUBMITTED') return 'Sent'
  return 'Open'
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS })
  if (req.method !== 'POST') return reply({ error: 'POST only' }, 405)

  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)
  const token = (req.headers.get('Authorization') || '').replace('Bearer ', '')
  const { data: who } = await db.auth.getUser(token)
  if (!who?.user) return reply({ error: 'Not signed in to the ERP' }, 401)
  const { data: profile } = await db.from('profiles').select('role').eq('id', who.user.id).maybeSingle()
  if (!STAFF_ROLES.includes(profile?.role)) return reply({ error: 'Staff only' }, 403)

  const store = (Deno.env.get('SHOPIFY_STORE') || '').replace(/^https?:\/\//, '')
  const key = Deno.env.get('SHOPIFY_KEY') || ''
  if (!store || !key) return reply({ error: 'SHOPIFY_STORE or SHOPIFY_KEY is not set' }, 400)

  const gql = async (query: string, variables?: unknown) => {
    const res = await fetch(`https://${store}/admin/api/${API}/graphql.json`, {
      method: 'POST',
      headers: { 'X-Shopify-Access-Token': key, 'Content-Type': 'application/json' },
      body: JSON.stringify({ query, variables }),
    })
    const json = await res.json().catch(() => ({}))
    if (!res.ok || json.errors) throw new Error(JSON.stringify(json.errors || res.status))
    return json.data
  }

  try {
    const body = await req.json().catch(() => ({}))
    const app = await gql('{ currentAppInstallation { accessScopes { handle } } }')
    const canSeeVendors = app.currentAppInstallation.accessScopes
      .some((s: any) => /^(read|write)_third_party_fulfillment_orders$/.test(s.handle))

    const ids = (Array.isArray(body.orderIds) ? body.orderIds : [])
      .map(String).filter((id: string) => /^\d+$/.test(id)).slice(0, 25)
    const data = ids.length
      ? await gql(ORDERS, { ids: ids.map((id: string) => 'gid://shopify/Order/' + id) })
      : { nodes: [] }

    const orders = data.nodes.filter(Boolean).map((o: any) => ({
      order: o.name,
      parts: o.fulfillmentOrders.nodes.map((fo: any) => ({
        vendor: fo.assignedLocation?.name || '',
        outside: !!fo.assignedLocation?.location?.isFulfillmentService,
        status: label(fo),
        skus: fo.lineItems.nodes.map((l: any) => l.sku).filter(Boolean),
        tracking: fo.fulfillments.nodes.flatMap((f: any) => f.trackingInfo || []),
      })),
    }))
    return reply({ canSeeVendors, orders })
  } catch (e) {
    return reply({ error: 'Shopify lookup failed: ' + (e as Error).message }, 502)
  }
})
