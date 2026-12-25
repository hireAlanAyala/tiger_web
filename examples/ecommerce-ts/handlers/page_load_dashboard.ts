import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// [route] .page_load_dashboard
// match GET /
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// Only the orders of whoever asks (get_order.ts).

// [prefetch] .page_load_dashboard
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    products: db.queryAll("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE active = 1 ORDER BY id LIMIT ?1", 50),
    collections: db.queryAll("SELECT id, name, active FROM collections WHERE active = 1 ORDER BY id LIMIT ?1", 50),
    orders: db.queryAll("SELECT id, total_cents, items_len, status, timeout_at, payment_ref FROM orders WHERE visitor = ?1 OR user_id = ?2 ORDER BY id LIMIT ?3", ctx.visitor, ctx.user, 50),
  };
}

// [handle] .page_load_dashboard
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .page_load_dashboard
export function render(ctx: RenderContext, page: Page): void {
  const products = (ctx.prefetched.products || []) as any[];
  const collections = (ctx.prefetched.collections || []) as any[];
  const orders = (ctx.prefetched.orders || []) as any[];

  page.html(`<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Tiger Web</title>
<style>
* { box-sizing: border-box; margin: 0; padding: 0; }
body { font-family: system-ui, sans-serif; background: #f5f5f5; color: #333; padding: 20px; }
h1 { margin-bottom: 16px; font-size: 22px; }
h2 { margin: 20px 0 8px; font-size: 16px; border-bottom: 1px solid #ccc; padding-bottom: 4px; }
.card { background: #fff; border: 1px solid #ddd; border-radius: 4px; padding: 12px; margin: 8px 0; }
.card .meta { font-size: 12px; color: #888; }
.error { color: #f44; }
.cols { display: grid; grid-template-columns: 1fr 1fr; gap: 16px; }
</style>
</head>
<body>
<h1>Tiger Web</h1>
<div class="cols">
<div>
<section>
<h2>Products</h2>
${products.length === 0 ? '<div class="card">No products</div>' :
  products.map(p =>
    `<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)} &mdash; inv: ${esc(String(p.inventory))} &mdash; v${esc(String(p.version))}<div class="meta">${esc(p.id)}</div></div>`
  ).join("\n")}
</section>
</div>
<div>
<section>
<h2>Collections</h2>
${collections.length === 0 ? '<div class="card">No collections</div>' :
  collections.map((c: any) =>
    `<div class="card"><strong>${esc(c.name)}</strong><div class="meta">${esc(c.id)}</div></div>`
  ).join("\n")}
</section>
<section>
<h2>Orders</h2>
${orders.length === 0 ? '<div class="card">No orders</div>' :
  orders.map((o: any) =>
    `<div class="card">Order <a href="/orders/${esc(o.id)}"><strong>${esc(o.id.slice(0, 8))}...</strong></a> &mdash; ${esc(String(o.status))} &mdash; ${price(o.total_cents)} &mdash; ${esc(String(o.items_len))} items</div>`
  ).join("\n")}
</section>
</div>
</div>
</body>
</html>`);
}
