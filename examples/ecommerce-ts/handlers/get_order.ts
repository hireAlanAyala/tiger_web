import type { RouteRequest, RouteResult, PrefetchMessage, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// An order's page, live: a browser that has it open is sent it again
// when the order changes. The order is charged after it is placed (the
// charge_payment worker), so a page opened at once shows "charging",
// and then "paid" with no reload. A payment that ends `unknown` or
// `declined` shows a button to try it again (`retry_button`).
//
// `// live` is all the handler says. The page opens its stream itself:
// the element with `data-init` asks for this same route with Datastar,
// and the server keeps that request open and sends the page again
// whenever a table it read (here `orders`) is written.
//
// The render returns the whole document both times. A navigation shows
// it; on the stream, Datastar morphs the open page into it, element by
// element, by id. The element that opens the stream is kept as it is
// (its `data-init` text never changes), so the stream is not opened
// again.

// [route] .get_order
// match GET /orders/:id
// live
export function route(req: RouteRequest): RouteResult | null {
  // An order's id is 32 lowercase hex digits (create_order.ts). Any
  // other path is not an order's page: the render puts the id into an
  // attribute and a Datastar expression, so nothing else may reach it.
  if (!/^[0-9a-f]{32}$/.test(req.params.id)) return null;
  return { id: req.params.id };
}

// An order is shown only to whoever placed it: the same browser, or
// the same user signed in on another. To anyone else it does not exist,
// on a navigation and on the stream alike (the stream's renders are
// for the visitor that opened it). `msg.user` is null when nobody is
// signed in, and `user_id = NULL` matches no row.

// [prefetch] .get_order
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref, payment_status, charge_id, email_status FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", msg.id, msg.visitor, msg.user),
  };
}

// [handle] .get_order
export function handle(ctx: HandleContext): string {
  if (!ctx.prefetched.order) return "not_found";
  return "ok";
}

// [render] .get_order
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": {
      const o = ctx.prefetched.order;
      return page(ctx.id, `<div id="order-line">Order ${esc(o.id)} &mdash; ${esc(String(o.status))} &mdash; ${price(o.total_cents)}` +
        (o.payment_status ? ` &mdash; payment: ${esc(o.payment_status)}` : ``) +
        (o.charge_id ? ` (${esc(o.charge_id)})` : ``) +
        (o.email_status ? ` &mdash; email: ${esc(o.email_status)}` : ``) +
        `</div>` + retry_button(ctx.id, o.payment_status));
    }
    case "not_found": return page(ctx.id, '<div id="order-line" class="error">Order not found</div>');
  }
  throw new Error("unreachable: " + ctx.status);
}

// A payment the worker could not settle (`unknown`: payment_failed.ts)
// or the provider declined (payment_declined.ts) is tried again by a
// person: this button posts to retry_payment.ts, which dispatches the
// charge again. Its answer takes the button's place, and the stream
// then sends the page with the payment `charging`, and no button.
function retry_button(id: string, payment_status: string): string {
  if (payment_status !== "unknown" && payment_status !== "declined") return ``;
  return `<div id="retry-payment"><button data-on:click="@post('/orders/${id}/retry_payment')">` +
    `Try the payment again</button></div>`;
}

// `id` is the order's id: 32 hex digits, which `route` checked.
//
// `retry: 'error'`: a stream answered with an error status (a proxy's
// 502 while the server restarts) is asked for again, as a failed
// connection is; Datastar's default ends it for good.
//
// The two notes say when the page is not being kept current: one while
// the stream reconnects (shown after two seconds, since every stream's
// ten-minute end reconnects within one), one once Datastar has given up
// and the page needs a reload. Their scripts are in the head, which the
// morph leaves alone.
function page(id: string, content: string): string {
  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Order</title>
<script type="module" src="https://cdn.jsdelivr.net/gh/starfederation/datastar@1.0.0-RC.7/bundles/datastar.js"></script>
<script>
  let reconnecting = null;
  document.addEventListener("datastar-fetch", (event) => {
    const type = event.detail.type;
    if ((type === "retrying" || type === "error") && reconnecting === null) {
      reconnecting = setTimeout(() => {
        document.getElementById("reconnecting").hidden = false;
      }, 2000);
    }
    if (type === "datastar-patch-elements") {
      clearTimeout(reconnecting);
      reconnecting = null;
      document.getElementById("reconnecting").hidden = true;
    }
    if (type === "retries-failed") {
      document.getElementById("stale").hidden = false;
    }
  });
</script>
</head>
<body>
<p id="reconnecting" hidden>Reconnecting…</p>
<p id="stale" hidden>This page has stopped updating. Reload it to see changes.</p>
<div id="order" data-init="@get('/orders/${id}', {retry: 'error'})">
${content}
</div>
</body>
</html>`;
}
