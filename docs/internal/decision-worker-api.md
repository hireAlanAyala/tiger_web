# Decision: Worker API — what the handler author writes

**Status:** accepted, 2026-12-04.
**Scope:** the user-facing worker API and the wire fields it needs. The
server-side mechanism (WAL as queue, separate SHM region, deadlines) is
in `decision-worker-architecture.md` and is unchanged.
**Driver:** the server half of workers was built without the SDK half
ever being specified. `decision-multi-language-sidecar.md` has no worker
section, so the TS runtime grew a `worker` proxy no handler can reach, a
`worker_failed` flag nobody sets, and a dispatch encoding that drops the
body. This document is the missing section. Implementation is tracked in
`docs/plans/worker-sdk.md`.

Each decision below is derived from the six principles in `CLAUDE.md`,
not from taste. Where an earlier doc disagrees, this one wins.

---

## The shape

```ts
// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb, worker: Workers): string {
  db.execute("INSERT INTO orders ...", ctx.id, total);
  worker.charge_payment(ctx.id, { amount: total });
  return "ok";
}

// [worker] .charge_payment
export async function charge_payment(ctx: WorkerContext, db: ReadDb) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?", ctx.id);
  const charge = await stripe.charge(order.total_cents);   // external IO allowed here
  return { charge_id: charge.id };
}

// [handle] .charge_payment
export function handle(ctx: CompletionContext, db: WriteDb): string {
  if (ctx.worker_failed) {
    db.execute("UPDATE orders SET payment_status = 'failed' WHERE id = ?", ctx.id);
    return "failed";
  }
  db.execute("UPDATE orders SET payment_status = 'paid', charge_id = ? WHERE id = ?",
    ctx.body.charge_id, ctx.id);
  return "ok";
}
```

## 1. Dispatch is `worker.<name>(id, body)` and returns nothing

The call records an intent. It performs no IO and has no result to wait
for. The framework writes the intent to the WAL in the same entry as the
handler's SQL writes, and runs the worker afterwards.

- **Determinism.** Handle stays a function of its arguments: same input,
  same write queue, same dispatch list. A return value would have to be
  a promise, and `decision-handler-api.md` already rules out `await` in
  handle.
- **Bounded.** At most `dispatches_per_handle_max` (4) per handle. The
  SDK throws on the fifth, the same way it throws past `writes_max`. A
  silent drop is a lost payment.

## 2. `worker` is the third argument to `handle`

This reverses a recorded decision. `decision-worker-architecture.md`
said "the scanner generates one global `worker` object". The owner
proposed `handler(ctx, db, worker)` on 2026-03-27 and was argued out of
it; the reasoning from that session is lost.

Taken on 2026-12-05 without the owner in the room, from the principles
below, and built that way: the sidecar passes `worker` as the third
argument. If the owner picks the global instead, the change is in one
place (`sidecar.ts`, where `handle` is called) and no wire format moves.

The case for the argument: not an import, not a global, not a field on
`db`.

- **Explicit.** The dispatch list is an effect of this one call to
  `handle`. An imported `worker` object would be module-level mutable
  state shared across requests, which is exactly the hidden channel the
  determinism note in memory warns about.
- **Symmetry with `db`.** `db` is the queue of SQL writes; `worker` is
  the queue of dispatches. Both are committed together or not at all.
  They are separate objects because they are separate things: `db` is
  SQL, and overloading it would give one name two meanings.
- **Uniform across languages.** A parameter exists in every language.
  Handlers that never dispatch omit it where the language allows
  (TS, Ruby, PHP) and ignore it where it does not (Rust, Go).

## 3. The call site is the declaration

The scanner rejects `worker.<name>(` in a `[handle]` body when no
`[worker] .<name>` exists. There is no `// workers:` comment listing
what a handle may dispatch.

- **Single source of truth.** A declaration line would be a second list
  to keep in step with the calls. See
  `feedback_collapse_paired_lists_to_single_source` in memory.

What the scanner sees is the call as written: the argument named
`worker`, a dot, a name, a parenthesis (`WorkerCallIterator`). A
dispatch made another way (the argument renamed or handed to a helper,
a name worked out at run time) passes the build. The server refuses
that one when it arrives, with the whole request: the build check is
the early answer, the server's is the one that cannot be got around.

## 4. Dispatch arguments have a fixed layout

```
dispatch := [name_len: u8][name][args_len: u16 BE][args]
args     := [id: 16 bytes][body: JSON, remaining bytes]
```

`id` uses the same encoding as the `id` field of the `handle_render`
CALL, and moves with it when the wire format is unified.

- **Explicit.** Every dispatch is `(id, body)`. A self-describing list
  of type-tagged values rediscovers at runtime a shape that is known at
  design time, and the current encoder has no tag for an object, so it
  writes the body as null.
- **Right primitive.** The server needs the id as a `u128` to build the
  completion message. With a fixed layout that is a 16-byte read.

## 5. The completion's `ctx.id` is the id that was dispatched

Not a field picked out of the worker's return value. The `// id field`
directive on `[worker]` is deleted.

- **Safety.** A failed or timed-out worker has no return value, so an id
  taken from the result does not exist on the path that most needs it:
  marking the order failed.
- **Right primitive.** The framework already holds the id in the WAL
  dispatch record. Asking the worker to hand it back is a round trip for
  data we already have.

## 6. Failure reaches the handler as an explicit outcome

Completions get their own CALL function instead of reusing
`handle_render` with a flag:

```
worker_completion args := [operation: u16 BE][id: 16 bytes][outcome: u8]
                          [body_len: u16 BE][body]
outcome := 0 success | 1 failure | 2 dead
```

The RESULT is identical to the `handle_render` RESULT, so the server
parses both with the same code.

The SDK sets `ctx.worker_failed = outcome != success`, always, as a real
boolean. On failure or dead, `ctx.body` is `{}`. The worker's error
text goes to the server log, not to the handler.

A worker's return value longer than `worker_result_max` is a failure,
not a shortened success: half a JSON value is not a result.

- **Explicit.** A completion is not a request: it has an outcome and no
  prefetched rows. Giving it its own function means neither side can
  mistake one for the other, and the hot request path's frame does not
  change.
- **Safety.** Today a failed worker's error text is sent as the body and
  the SDK tries to parse it as JSON. With a separate outcome byte there
  is nothing to misparse.

## 7. Dead dispatches run the completion handler

A worker that misses its deadline resolves with `outcome = dead`, and
its completion handler runs with `worker_failed = true`.

- **Safety.** "All errors must be handled." The scanner already forces
  every completion handler to check `worker_failed`;
  `decision-wal-dispatch-crash.md` already promises "completion handlers
  always run for resolved dispatches". Today the deadline path writes a
  WAL entry and stops, so the order stays `processing` forever.

## 8. A dispatch is identified by (WAL op, index)

All dispatches from one handle share one WAL entry, so the op alone
cannot tell them apart. The pending index and the completion entry both
carry the index.

- **Safety.** Today the pending index keys on op and rejects the second
  dispatch as a duplicate, with only a log line.
- This is the one on-disk format change in the plan. It is taken now,
  before the first release, because the WAL has no users to migrate.

## 9. The worker's result stays until its completion commits

The server keeps the worker's result until the completion handler's
writes are committed. If the sidecar dies in between, the completion is
delivered again.

- **Safety.** Today the result is released when the completion CALL is
  sent. If that CALL is lost, the dispatch is stuck until restart, and
  on restart the worker runs a second time.
- Completion handlers must still be idempotent
  (`WHERE payment_status != 'paid'`): a crash between the commit and the
  WAL flush replays the dispatch.

## 10. Completion handlers may dispatch

A completion's dispatches are written to the WAL in its completion
entry, like any handle's.

- **Bounded fan-out, unbounded chains.** Four dispatches per handle
  covers fan-out; anything longer is a chain (`charge_payment` completes,
  then dispatches `send_order_email`).

---

## What does not change

- A worker operation is `[worker]` + `[handle]` + `[render]` with no
  `[route]` and no `[prefetch]` (decided 2026-04-09: the worker queries
  what it needs; a prefetch after it adds no determinism).
- The completion's render exists to push an update to the client over
  SSE: the request that dispatched the worker has already answered.
  That delivery is not built, so today the HTML is discarded. See the
  plan.
- The handler author's steps are the same in Zig and TypeScript. A
  native Zig `handle` must be able to dispatch a worker the same way.
- No fire-and-forget workers (owner, 2026-04-09).
- Worker functions are the only place external IO is allowed. Enforcing
  that at build time is the handler-purity work in `roadmap_v1.md`
  Phase 3, not part of this decision.
- One worker SHM region, `in_flight_workers_max` (16) slots. No
  separate IO, CPU or memory pools: nothing in the workload asks for
  them, and each pool is another bound to size and another state space
  to fuzz.
- No retries. Success, failure, or dead.
