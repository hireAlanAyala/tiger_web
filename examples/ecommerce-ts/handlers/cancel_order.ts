import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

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
    order: db.query("SELECT status, payment_status FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
    items: db.queryAll("SELECT product_id, quantity FROM order_items WHERE order_id = ?1", ctx.id),
  };
}

// [handle] .cancel_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.status !== "pending") return "order_not_pending";
  // The shop has no refunds: an order is cancelled only when no charge
  // has gone through, and none still may.
  if (order.payment_status === "paid") return "order_paid";
  if (order.payment_status === "charging") return "payment_charging";
  if (order.payment_status === "unknown") return "payment_unknown";
  db.execute("UPDATE orders SET status = ?2 WHERE id = ?1", ctx.id, "cancelled").expectRows(1);
  // Its stock goes back, saved together with the order's end: an order
  // ends once, so its stock goes back once. A deleted product keeps its
  // row (delete_product.ts) and takes its stock back like any other; one
  // whose row is no longer in the table has nowhere to take it.
  for (const item of ctx.prefetched.items) {
    db.execute(
      "UPDATE products SET inventory = inventory + ?2, version = version + 1 WHERE id = ?1",
      item.product_id, item.quantity,
    ).expectRows("any");
  }
  return "ok";
}

// [render] .cancel_order
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Cancelled</div>"); return;
    case "not_found": page.html('<div class="error">Order not found</div>'); return;
    case "order_not_pending": page.html('<div class="error">Order is not pending</div>'); return;
    case "order_paid": page.html('<div class="error">The order is paid, and cannot be cancelled</div>'); return;
    case "payment_charging": page.html('<div class="error">The payment is being taken: try again in a moment</div>'); return;
    case "payment_unknown": page.html('<div class="error">It is not known whether the payment went through: try the payment again first</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
