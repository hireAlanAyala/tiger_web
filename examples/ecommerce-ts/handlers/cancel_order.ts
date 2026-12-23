import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext } from "tigerweb-node";
// No imports needed from tiger-web beyond types.

// [route] .cancel_order
// match POST /orders/:id/cancel
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// Only whoever placed the order may act on it: the same browser, or
// the same user signed in on another (get_order.ts). Anyone else is
// told it does not exist, as for an id no order has.

// [prefetch] .cancel_order
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
  };
}

// [handle] .cancel_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.order) return "not_found";
  if (ctx.prefetched.order.status !== "pending") return "order_not_pending";
  db.execute("UPDATE orders SET status = ?2 WHERE id = ?1", ctx.id, "cancelled").expectRows(1);
  return "ok";
}

// [render] .cancel_order
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": return "<div>Cancelled</div>";
    case "not_found": return '<div class="error">Order not found</div>';
    case "order_not_pending": return '<div class="error">Order is not pending</div>';
  }
  throw new Error("unreachable: " + ctx.status);
}
