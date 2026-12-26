import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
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
    order: db.query("SELECT id, status, total_cents, payment_status, charge_key FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
  };
}

// [handle] .retry_payment
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  // A cancelled or failed order is never charged again.
  if (order.status !== "pending") return "order_not_pending";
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

// The order's page is live and its stream draws the whole page
// (get_order.ts), so a call from it cannot put markup there: its answer
// is the page's `retryMessage`, empty when the retry was taken (the
// stream then shows the payment charging) and the reason when it was
// refused. A request no page's script made (`ctx.dispatch` null: a
// form, curl) cannot carry a signal, and is answered with the message
// as markup.

// [render] .retry_payment
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok":
      answer(ctx, page, "", '<div id="retry-payment">Trying the payment again</div>');
      return;
    case "not_found":
      answer(ctx, page, "Order not found",
        '<div id="retry-payment" class="error">Order not found</div>');
      return;
    case "order_not_pending":
      answer(ctx, page, "Order is not pending",
        '<div id="retry-payment" class="error">Order is not pending</div>');
      return;
    case "not_retryable":
      answer(ctx, page, "The payment is not one to try again",
        '<div id="retry-payment" class="error">The payment is not one to try again</div>');
      return;
  }
  throw new Error("unreachable: " + ctx.status);
}

// The page's signal for a call of the page's script; the markup for
// any other request. Given the render's page by its name, `page`, so
// that the build reads what it writes there.
function answer(ctx: RenderContext, page: Page, message: string, markup: string): void {
  if (ctx.dispatch === null) {
    page.html(markup);
    return;
  }
  page.sig({ retryMessage: message });
}
