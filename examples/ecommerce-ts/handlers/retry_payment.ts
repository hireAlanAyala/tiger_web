import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext } from "tigerweb-node";
import { worker } from "tigerweb-node";

// A person's retry of an order's payment: the button on the order's
// page (get_order.ts) when its payment is `unknown` (the worker failed:
// payment_failed.ts) or `declined` (payment_declined.ts). The server
// never runs a worker again by itself; trying again is this request,
// and a new dispatch.
//
// The idempotency key names the attempt, not the dispatch:
//
// - `unknown`: whether the last attempt charged the card is not known.
//   This retry repeats that attempt, with its key unchanged: if the
//   first charge went through, the provider answers with it, and the
//   customer is not charged twice.
// - `declined`: the last attempt is over, and its key would be answered
//   "declined" again. This retry is a new attempt, with a new key,
//   saved in the order before it is dispatched.

// [route] .retry_payment
// match POST /orders/:id/retry_payment
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// Only whoever placed the order may act on it, as complete_order.ts.

// [prefetch] .retry_payment
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, payment_status, charge_key FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
  };
}

// [handle] .retry_payment
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.payment_status !== "unknown" && order.payment_status !== "declined") {
    return "not_retryable";
  }
  let key: string = order.charge_key; // unknown: the same attempt again
  if (order.payment_status === "declined") { // declined: a new attempt
    key = ctx.random.id("charge_key");
    db.execute("UPDATE orders SET charge_key = ?2 WHERE id = ?1", ctx.id, key).expectRows(1);
  }
  db.execute("UPDATE orders SET payment_status = 'charging' WHERE id = ?1", ctx.id).expectRows(1);
  worker.charge_payment(ctx.id, { amount: order.total_cents, key });
  return "ok";
}

// The button's own element, by its id: Datastar puts this in its place.
// The order's page, live, is then sent again as the payment goes on.

// [render] .retry_payment
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": return '<div id="retry-payment">Trying the payment again</div>';
    case "not_found": return '<div id="retry-payment" class="error">Order not found</div>';
    case "not_retryable": return '<div id="retry-payment" class="error">The payment is not one to try again</div>';
  }
  throw new Error("unreachable: " + ctx.status);
}
