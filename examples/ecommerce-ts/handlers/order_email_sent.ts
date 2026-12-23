// The confirmation email went out: named by the send_order_email worker,
// operation.order_email_sent(order_id).

import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// [prefetch] .order_email_sent
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { order: db.query("SELECT email_status FROM orders WHERE id = ?1", ctx.id) };
}

// [handle] .order_email_sent
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.email_status !== "sending") return "ignored";
  db.execute("UPDATE orders SET email_status = 'sent' WHERE id = ?1", ctx.id).expectRows(1);
  return "ok";
}
