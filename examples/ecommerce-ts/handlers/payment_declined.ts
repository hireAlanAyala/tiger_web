// The provider declined the charge: named by the charge_payment worker,
// operation.payment_declined(order_id, { reason }). A decline is the
// worker's answer, not a failure: the outcome is known, and the order's
// page offers to try again, as a new attempt (retry_payment.ts).

import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// [prefetch] .payment_declined
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { order: db.query("SELECT payment_status FROM orders WHERE id = ?1", ctx.id) };
}

// [handle] .payment_declined
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.payment_status !== "charging") return "ignored";
  db.execute("UPDATE orders SET payment_status = 'declined' WHERE id = ?1", ctx.id).expectRows(1);
  return "ok";
}
