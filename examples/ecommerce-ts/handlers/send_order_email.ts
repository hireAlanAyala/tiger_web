// Send the confirmation email of a completed order.
// Dispatched by complete_order: worker.send_order_email(order_id, { email }).

import type { CompletionContext, WriteDb, WorkerContext, ReadDb } from "tigerweb-node";

// [worker] .send_order_email
export async function send_order_email(ctx: WorkerContext<{ email: string }>, db: ReadDb) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  if (!order) throw new Error(`order ${ctx.id} does not exist`);

  // Stands in for the mail service.
  await new Promise(resolve => setTimeout(resolve, 10));

  return { email: ctx.body.email, total_cents: order.total_cents };
}

// [handle] .send_order_email
export function handle(ctx: CompletionContext, db: WriteDb): string {
  switch (ctx.outcome) {
    case "returned":
      db.execute("UPDATE orders SET email_status = 'sent' WHERE id = ?1 AND email_status != 'sent'", ctx.id);
      return "ok";
    case "failed":
    case "no_answer":
      db.execute("UPDATE orders SET email_status = 'failed' WHERE id = ?1 AND email_status != 'failed'", ctx.id);
      return "failed";
  }
}
