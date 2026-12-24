import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// [route] .list_orders
// match GET /orders
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// The orders of whoever asks: placed by this browser, or by the user
// signed in on it (get_order.ts).

// [prefetch] .list_orders
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    orders: db.queryAll("SELECT id, total_cents, items_len, status, timeout_at, payment_ref FROM orders WHERE visitor = ?1 OR user_id = ?2 ORDER BY id LIMIT ?3", ctx.visitor, ctx.user, 50),
  };
}

// [handle] .list_orders
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .list_orders
export function render(ctx: RenderContext, page: Page): void {
  const orders = ctx.prefetched.orders as unknown[] | null;
  if (!orders || orders.length === 0) { page.html("<div>No orders</div>"); return; }
  page.html(orders.map((o: any) =>
    `<div class="card">Order ${esc(o.id.slice(0, 8))}... &mdash; ${esc(String(o.status))} &mdash; ${price(o.total_cents)} &mdash; ${esc(String(o.items_len))} items</div>`
  ).join(""));
}
