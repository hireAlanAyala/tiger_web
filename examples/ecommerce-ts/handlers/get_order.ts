import type { RouteRequest, RouteResult, PrefetchMessage, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// An order's page, live: a browser that has it open is sent it again
// when the order changes. The order is charged after it is placed (the
// charge_payment worker), so a page opened at once shows "charging",
// and then "paid" with no reload.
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
  return { id: req.params.id };
}

// [prefetch] .get_order
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref, payment_status, charge_id, email_status FROM orders WHERE id = ?1", msg.id),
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
      return page(ctx.id, `<div id="order-line">Order ${esc(o.id)} &mdash; ${o.status} &mdash; ${price(o.total_cents)}` +
        (o.payment_status ? ` &mdash; payment: ${esc(o.payment_status)}` : ``) +
        (o.charge_id ? ` (${esc(o.charge_id)})` : ``) +
        (o.email_status ? ` &mdash; email: ${esc(o.email_status)}` : ``) +
        `</div>`);
    }
    case "not_found": return page(ctx.id, '<div id="order-line" class="error">Order not found</div>');
  }
  throw new Error("unreachable: " + ctx.status);
}

// `id` is the order's id as the server read it from the path: 32 hex
// digits.
function page(id: string, content: string): string {
  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Order</title>
<script type="module" src="https://cdn.jsdelivr.net/gh/starfederation/datastar@1.0.0-RC.7/bundles/datastar.js"></script>
</head>
<body>
<div id="order" data-init="@get('/orders/${id}')">
${content}
</div>
</body>
</html>`;
}
