// Charge payment for an order.
// Dispatched by create_order: worker.charge_payment(order_id, { amount }).

import type { CompletionContext, WriteDb, RenderContext, WorkerContext, ReadDb } from "tigerweb-node";

// The worker: runs after the order is committed. It may wait and may
// call other services; it reads the database and writes nothing. What
// it returns is given to the handler below.
//
// A worker can run more than once for one dispatch (the server
// restarted before its result was recorded), so the call it makes has
// to be safe to repeat: here the order id is the payment's
// idempotency key.

// [worker] .charge_payment
export async function charge_payment(ctx: WorkerContext<{ amount: number }>, db: ReadDb) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  if (!order) throw new Error(`order ${ctx.id} does not exist`);
  if (order.total_cents !== ctx.body.amount) throw new Error("the amount is not the order's total");

  // Stands in for the payment provider.
  const charge = await (async () => {
    await new Promise(resolve => setTimeout(resolve, 10));
    return { id: `ch_${ctx.id.slice(0, 12)}`, status: "succeeded" };
  })();

  return { charge_id: charge.id };
}

// The handler: runs when the worker has ended, however it ended.
// `ctx.id` is the order id that was dispatched. `ctx.worker_failed` is
// true when the worker threw or did not answer in time, and then there
// is no result to read.

// [handle] .charge_payment
export function handle(ctx: CompletionContext<{ charge_id: string }>, db: WriteDb): string {
  if (ctx.worker_failed) {
    db.execute("UPDATE orders SET payment_status = 'failed' WHERE id = ?1 AND payment_status != 'failed'", ctx.id);
    return "failed";
  }
  db.execute(
    "UPDATE orders SET payment_status = 'paid', charge_id = ?2 WHERE id = ?1 AND payment_status != 'paid'",
    ctx.id, ctx.body.charge_id);
  return "ok";
}

// Nobody is waiting for this page: a completion is not a request.

// [render] .charge_payment
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "failed": return "";
    case "ok": return "";
  }
  throw new Error("unreachable: " + ctx.status);
}
