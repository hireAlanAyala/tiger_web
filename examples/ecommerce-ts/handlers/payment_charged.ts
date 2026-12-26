// The charge went through: named by the charge_payment worker,
// action.payment_charged(order_id, { charge_id }). The server runs it
// once the worker has returned, with no visitor and no user, and
// renders nothing: a page that shows the order shows it because these
// writes committed (get_order.ts is live).

import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// [prefetch] .payment_charged
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { order: db.query("SELECT payment_status FROM orders WHERE id = ?1", ctx.id) };
}

// The order as it is now, after whatever happened while the worker
// ran. Only an order still waiting for its charge is marked: `charging`,
// or `unknown` (an earlier attempt that did not answer, whose retry this
// is). Anything else was decided since, and is left as it is. The order is
// still pending: while its payment is either, it cannot be cancelled or
// fail (cancel_order.ts, complete_order.ts).

// [handle] .payment_charged
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.payment_status !== "charging" && order.payment_status !== "unknown") return "ignored";
  db.execute("UPDATE orders SET payment_status = 'paid', charge_id = ?2 WHERE id = ?1",
    ctx.id, ctx.data.charge_id).expectRows(1);
  return "ok";
}
