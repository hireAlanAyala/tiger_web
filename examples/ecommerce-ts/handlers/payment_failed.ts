// The charge_payment worker failed: `// failed .payment_failed`. The
// server runs this instead of the operation the worker would have
// named, with the id that was dispatched and, as its data, how the run
// ended (`WorkerFailure`): it threw, it did not answer in time (or its
// process ended, or the server restarted), or the operation it named
// did not commit.
//
// None of the three means the card was not charged. One that threw may
// have thrown after the provider took the money; one that did not
// answer may have been cut off just after; and `operation_failed` means
// the worker had its answer and only recording it failed: its data then
// carries what it named (`named`), so a charge the provider made is kept
// on the order (`charge_id`) for whoever looks into it. So the order is
// marked `unknown`, not `failed`: its page offers to try again with
// the same key (retry_payment.ts), and the provider answers that retry
// with the first charge if it went through. A real shop may also ask the
// provider about it by its key, from a cron that looks for orders left
// `unknown`.

import type {
  PrefetchContext, PrefetchDb, HandleContext, WriteDb, WorkerFailure,
} from "tigerweb-node";

// [prefetch] .payment_failed
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { order: db.query("SELECT payment_status FROM orders WHERE id = ?1", ctx.id) };
}

// Only an order still `charging` is marked: one a person has acted on
// since, or that another attempt has paid, is left as it is. How the
// run ended (`ctx.data.ended`) does not change what is known: the
// charge may or may not have gone through.

// [handle] .payment_failed
export function handle(ctx: HandleContext, db: WriteDb): string {
  const failure = ctx.data as WorkerFailure<{ amount: number; key: string }, { charge_id?: string }>;
  const order = ctx.prefetched.order;
  if (!order) return "not_found";
  if (order.payment_status !== "charging") return "ignored";
  const charge_id = failure.ended === "operation_failed" &&
    failure.named.operation === "payment_charged" ? (failure.named.data.charge_id ?? "") : "";
  db.execute("UPDATE orders SET payment_status = 'unknown', charge_id = ?2 WHERE id = ?1",
    ctx.id, charge_id).expectRows(1);
  return "ok";
}
