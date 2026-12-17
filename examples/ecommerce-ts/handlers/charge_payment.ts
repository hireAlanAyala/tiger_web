// Charge payment for an order.
// Dispatched by create_order and retry_payment:
// worker.charge_payment(order_id, { amount, key }).

import type { WorkerContext, ReadDb } from "tigerweb-node";
import { operation } from "tigerweb-node";

// Stands in for the payment provider. It charges once per idempotency
// key: asked again with a key it has charged, a real provider answers
// with that charge, so the charge's id here is made from the key. It
// declines an amount over the card's limit. It stops when the signal is
// aborted, as a provider's client given the signal does.
const card_limit_cents = 100_000;

type Charge =
  | { status: "succeeded"; id: string }
  | { status: "declined"; reason: string };

const provider = {
  async charge(amount: number, options: { key: string; signal: AbortSignal }): Promise<Charge> {
    await new Promise((resolve) => setTimeout(resolve, 10));
    options.signal.throwIfAborted();
    if (amount > card_limit_cents) return { status: "declined", reason: "over the card's limit" };
    return { status: "succeeded", id: `ch_${options.key}` };
  },
};

// The worker: runs after the order is committed, at most once for each
// dispatch. It may wait and may call other services; it reads the
// database and writes nothing. It ends by naming what happened, an
// operation the server then runs: payment_charged or payment_declined.
//
// If it throws, does not answer within its timeout, or the operation it
// names does not commit, payment_failed runs instead. None of those
// means the card was not charged, which is why the key is the
// attempt's, decided by the handle that dispatched it and saved in the
// order (`charge_key`): a person's retry of an attempt whose outcome is
// not known sends the same key again (retry_payment.ts).

// [worker] .charge_payment
// timeout 30s
// failed .payment_failed
export async function charge_payment(
  ctx: WorkerContext<{ amount: number; key: string }>, db: ReadDb,
) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  if (!order) throw new Error(`order ${ctx.id} does not exist`);
  if (order.total_cents !== ctx.data.amount) throw new Error("the amount is not the order's total");

  const charge = await provider.charge(ctx.data.amount, { key: ctx.data.key, signal: ctx.signal });
  if (charge.status === "succeeded") operation.payment_charged(ctx.id, { charge_id: charge.id });
  else operation.payment_declined(ctx.id, { reason: charge.reason });
}
