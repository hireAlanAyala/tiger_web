// Charge payment for an order.
// Dispatched by create_order: worker.charge_payment(order_id, { amount }).

import type { CompletionContext, WriteDb, WorkerContext, ReadDb } from "tigerweb-node";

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
    // One charge per order: its id is the order's whole id, so no two
    // orders are given the same one (schema.sql, `order_charge_once`).
    return { id: `ch_${ctx.id}`, status: "succeeded" };
  })();

  return { charge_id: charge.id };
}

// The handler: runs when the worker has ended, however it ended.
// `ctx.id` is the order id that was dispatched. `ctx.outcome` says how
// the worker ended: "returned" (and `ctx.body` is what it returned),
// "failed" (it threw), or "no_answer" (it did not answer in time).
//
// Neither "failed" nor "no_answer" means the card was not charged. One
// that ran out of time may still be running, and its charge may still
// go through; one that threw may have thrown after the provider took
// the money. So the order is marked `unknown`, not `failed`: a real
// shop asks the provider about it by its idempotency key (the order
// id), for example from a cron that looks for orders left `unknown`,
// and only then marks it paid or failed.
//
// Only an order still `charging` is marked: the worker can run again
// after its charge was recorded (a machine failure that lost the log's
// record of the completion: docs/internal/decision-wal-dispatch-crash.md),
// and a second run that fails must not overwrite `paid`.

// [handle] .charge_payment
export function handle(ctx: CompletionContext<{ charge_id: string }>, db: WriteDb): string {
  switch (ctx.outcome) {
    case "returned":
      db.execute(
        "UPDATE orders SET payment_status = 'paid', charge_id = ?2 WHERE id = ?1 AND payment_status != 'paid'",
        ctx.id, ctx.body.charge_id);
      return "ok";
    case "failed":
    case "no_answer":
      db.execute("UPDATE orders SET payment_status = 'unknown' WHERE id = ?1 AND payment_status = 'charging'", ctx.id);
      return "failed";
  }
}

// No render: a completion answers no browser. A page that shows the
// payment shows it because these writes committed.
