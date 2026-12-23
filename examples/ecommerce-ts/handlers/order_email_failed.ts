// The send_order_email worker failed: `// failed .order_email_failed`.
// Whether the mail service sent the email is not known (a worker that
// threw or did not answer may have been cut off after it was sent), so
// the order says so, `failed`, and a person decides whether to send it
// again.

import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// [prefetch] .order_email_failed
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { order: db.query("SELECT email_status FROM orders WHERE id = ?1", ctx.id) };
}

// [handle] .order_email_failed
export function handle(ctx: HandleContext, db: WriteDb): string {
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.email_status !== "sending") return "ignored";
  db.execute("UPDATE orders SET email_status = 'failed' WHERE id = ?1", ctx.id).expectRows(1);
  return "ok";
}
