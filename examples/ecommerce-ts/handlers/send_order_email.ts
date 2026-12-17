// Send the confirmation email of a completed order.
// Dispatched by complete_order: worker.send_order_email(order_id, { email }).

import type { WorkerContext, ReadDb } from "tigerweb-node";
import { operation } from "tigerweb-node";

// Stands in for the mail service. It stops when the signal is aborted,
// as a client given the signal does.
const mail = {
  async send(_to: string, _total_cents: number, options: { signal: AbortSignal }): Promise<void> {
    await new Promise((resolve) => setTimeout(resolve, 10));
    options.signal.throwIfAborted();
  },
};

// [worker] .send_order_email
// timeout 30s
// failed .order_email_failed
export async function send_order_email(ctx: WorkerContext<{ email: string }>, db: ReadDb) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  if (!order) throw new Error(`order ${ctx.id} does not exist`);
  await mail.send(ctx.data.email, order.total_cents, { signal: ctx.signal });
  operation.order_email_sent(ctx.id);
}
