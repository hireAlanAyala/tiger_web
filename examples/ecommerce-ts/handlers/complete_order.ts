import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { worker } from "tigerweb-node";
import { email_length_max } from "./limits.js";
import { price } from "./money.js";

// [route] .complete_order
// match POST /orders/:id/complete
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const result = String(parsed.result || "");
  if (result !== "confirmed" && result !== "failed") return null;
  const email = String(parsed.email || "");
  if (email.length > email_length_max) return null;
  return {
    id: req.params.id,
    data: { result, email },
  };
}

// Only whoever placed the order may act on it: the same browser, or
// the same user signed in on another (get_order.ts). Anyone else is
// told it does not exist, as for an id no order has.

// [prefetch] .complete_order
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, status, payment_status FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
    items: db.queryAll("SELECT product_id, quantity FROM order_items WHERE order_id = ?1", ctx.id),
  };
}

// [handle] .complete_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.status !== "pending") return "order_not_pending";
  if (ctx.data.result === "confirmed" && order.payment_status !== "paid") return "not_paid";
  // The shop has no refunds: an order fails, as it is cancelled
  // (cancel_order.ts), only when no charge has gone through, and none
  // still may.
  if (ctx.data.result === "failed") {
    if (order.payment_status === "paid") return "order_paid";
    if (order.payment_status === "charging") return "payment_charging";
    if (order.payment_status === "unknown") return "payment_unknown";
  }
  db.execute(
    "UPDATE orders SET status = ?2 WHERE id = ?1",
    ctx.id, ctx.data.result,
  ).expectRows(1);
  if (ctx.data.result === "failed") {
    // Its stock goes back, as a cancelled order's does (cancel_order.ts).
    for (const item of ctx.prefetched.items) {
      db.execute(
        "UPDATE products SET inventory = inventory + ?2, version = version + 1 WHERE id = ?1",
        item.product_id, item.quantity,
      ).expectRows("any");
    }
  }
  // A confirmed order with somewhere to write to gets its email
  // (send_order_email.ts), which is `sending` until the worker's
  // action records how it went.
  if (ctx.data.result === "confirmed" && ctx.data.email) {
    db.execute("UPDATE orders SET email_status = 'sending' WHERE id = ?1", ctx.id).expectRows(1);
    worker.send_order_email(ctx.id, { email: ctx.data.email });
  }
  return "ok";
}

// [render] .complete_order
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": {
      // The row was read before the write, and holds the old status: the
      // new one is the one asked for.
      const o = ctx.prefetched.order;
      page.html(`<div class="card">Order ${o.id.slice(0, 8)}... &mdash; ${ctx.data.result} &mdash; ${price(o.total_cents)}</div>`); return;
    }
    case "not_found": page.html('<div class="error">Order not found</div>'); return;
    case "order_not_pending": page.html('<div class="error">Order is not pending</div>'); return;
    case "not_paid": page.html('<div class="error">The order is not paid, and cannot be confirmed</div>'); return;
    case "order_paid": page.html('<div class="error">The order is paid, and cannot fail</div>'); return;
    case "payment_charging": page.html('<div class="error">The payment is being taken: try again in a moment</div>'); return;
    case "payment_unknown": page.html('<div class="error">It is not known whether the payment went through: try the payment again first</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
