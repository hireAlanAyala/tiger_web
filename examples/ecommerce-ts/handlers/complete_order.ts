import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { worker } from "tigerweb-node";
import { price } from "./money.js";

// [route] .complete_order
// match POST /orders/:id/complete
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const result = String(parsed.result || "");
  if (result !== "confirmed" && result !== "failed") return null;
  return {
    id: req.params.id,
    data: {
      result,
      payment_ref: String(parsed.payment_ref || ""),
      email: String(parsed.email || ""),
    },
  };
}

// Only whoever placed the order may act on it: the same browser, or
// the same user signed in on another (get_order.ts). Anyone else is
// told it does not exist, as for an id no order has.

// [prefetch] .complete_order
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
  };
}

// [handle] .complete_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.order) return "not_found";
  if (ctx.prefetched.order.status !== "pending") return "order_not_pending";
  // TODO: restore inventory if failed, set payment_ref
  db.execute(
    "UPDATE orders SET status = ?2 WHERE id = ?1",
    ctx.id, ctx.data.result,
  ).expectRows(1);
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
      const o = ctx.prefetched.order;
      page.html(`<div class="card">Order ${o.id.slice(0, 8)}... &mdash; ${o.status} &mdash; ${price(o.total_cents)}</div>`); return;
    }
    case "not_found": page.html('<div class="error">Order not found</div>'); return;
    case "order_not_pending": page.html('<div class="error">Order is not pending</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
