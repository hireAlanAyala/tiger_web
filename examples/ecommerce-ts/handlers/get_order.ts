import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { value } from "tigerweb-node";
import { price } from "./money.js";

// An order's page, live: a browser that has it open is sent it again
// when the order changes. The order is charged after it is placed (the
// charge_payment worker), so a page opened at once shows "charging",
// and then "paid" with no reload. A payment that ends `unknown` or
// `declined` shows a button to try it again (`retry_button`), while the
// order is pending.
//
// `// live` is all the handler says. The page's script opens the
// stream itself when the page loads, and the server keeps that request
// open and sends the page again whenever a table it read (here
// `orders`) is written.
//
// The render writes the whole document both times. A navigation shows
// it; on the stream, the page's body is replaced by the new one's,
// element by element, by id. Because the stream draws the whole body,
// a call from this page cannot put markup in it: the retry's answer is
// a signal (retry_payment.ts), and the payment's new state is the
// stream's to show.

// [route] .get_order
// match GET /orders/:id
// live
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// An order is shown only to whoever placed it: the same browser, or
// the same user signed in on another. To anyone else it does not exist,
// on a navigation and on the stream alike (the stream's renders are
// for the visitor that opened it). `ctx.user` is null when nobody is
// signed in, and `user_id = NULL` matches no row.

// [prefetch] .get_order
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref, payment_status, charge_id, email_status FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
  };
}

// [handle] .get_order
export function handle(ctx: HandleContext): string {
  if (!ctx.prefetched.order) return "not_found";
  return "ok";
}

// [render] .get_order
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": {
      const o = ctx.prefetched.order;
      page.html(orderPage(ctx.id, `<div id="order-line">Order ${o.id} &mdash; ${o.status} &mdash; ${price(o.total_cents)}` +
        (o.payment_status ? ` &mdash; payment: ${o.payment_status}` : ``) +
        (o.charge_id ? ` (${o.charge_id})` : ``) +
        (o.email_status ? ` &mdash; email: ${o.email_status}` : ``) +
        `</div>` + retry_button(o.status, o.payment_status)));
      return;
    }
    case "not_found":
      page.html(orderPage(ctx.id, '<div id="order-line" class="error">Order not found</div>'));
      return;
  }
  throw new Error("unreachable: " + ctx.status);
}

// A payment the worker could not settle (`unknown`: payment_failed.ts)
// or the provider declined (payment_declined.ts) is tried again by a
// person: this button calls retry_payment.ts, which dispatches the
// charge again. The stream then sends the page with the payment
// `charging`, and no button. An order no longer pending is not charged
// again, and has none.
//
// The button is disabled while its call is in flight, so one page
// does not send a second retry over the first; a second page's retry
// is refused by the server (`not_retryable`: the payment is charging).
function retry_button(status: string, payment_status: string): string {
  if (status !== "pending") return ``;
  if (payment_status !== "unknown" && payment_status !== "declined") return ``;
  return `<div id="retry-payment"><button onclick="retry()" disabled="{{retrying}}">` +
    `Try the payment again</button></div>`;
}

// `id` is the order's id: 32 lowercase hex digits. The server
// matches `:id` in an address with nothing else.
//
// The signals script is on every render of the page, button or not, so
// that its signals live while the page is open: a retry's answer may
// arrive after the stream has taken the button away. `retryMessage` is
// what the retry's render sends when it was refused; a new retry
// empties it first.
function orderPage(id: string, content: string): string {
  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Order</title>
</head>
<body>
<script type="kissly">sig orderId = ${value(id)};
sig retrying = false;
sig retryMessage = "";
async function retry() {
  retrying = true;
  retryMessage = "";
  try { await action.retry_payment(orderId, {}); }
  finally { retrying = false; }
}</script>
<div id="order">
${content}
</div>
<p id="retry-message" class="error" role="status">{{retryMessage}}</p>
</body>
</html>`;
}
