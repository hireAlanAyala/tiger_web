# Decision: Worker API — what the handler author writes

**Status:** accepted, 2026-12-04.
**Scope:** the user-facing worker API and the wire fields it needs. The
server-side mechanism (WAL as queue, separate SHM region, deadlines) is
in `decision-worker-architecture.md` and is unchanged.
**Driver:** the server half of workers was built without the SDK half
ever being specified. `decision-multi-language-sidecar.md` has no worker
section, so the TS runtime grew a `worker` proxy no handler can reach, a
`worker_failed` flag nobody sets, and a dispatch encoding that drops the
body. This document is the missing section. It is implemented; what was
left open is in `docs/plans/todo.md` ("Worker system").

Each decision below is derived from the six principles in `CLAUDE.md`,
not from taste. Where an earlier doc disagrees, this one wins.

---

## The shape

```ts
import { worker } from "tigerweb-node";

// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb): string {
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
  switch (ctx.outcome) {
    case "returned":
      db.execute("UPDATE orders SET payment_status = 'paid', charge_id = ? WHERE id = ?",
        ctx.body.charge_id, ctx.id);
      return "ok";
    case "failed":
    case "no_answer":
      db.execute("UPDATE orders SET payment_status = 'unknown' WHERE id = ?", ctx.id);
      return "failed";
  }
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

## 2. `worker` is an SDK primitive, not an argument of `handle`

**Owner's decision, 2026-12-05.** `worker` is imported from the SDK
(`import { worker } from "tigerweb-node"`), and `handle` keeps its
signature, `(ctx, db)`. For one day (steps 5 to 7 of the plan) `worker`
was a third argument of `handle`, taken without the owner; that was
reverted. The owner's constraints, which any other language's SDK
holds to as well:

- `worker` is an SDK primitive, not a dependency handed to the handler.
- `worker.<name>(...)` is an instruction to dispatch. It runs nothing,
  is synchronous, and returns neither the worker's result nor a
  promise.
- The SDK captures the instruction as part of the operation and does
  no IO. The runtime owns scheduling, execution, isolation and
  retries.
- A dispatch has the operation's commit and failure semantics: it is
  committed with the handle's writes or not at all.
- A worker's completion starts a separate operation through the
  ordinary lifecycle.
- The compiler recognizes the call and validates its target (§3).
- **`worker` is not mutable global state.** The SDK ties each
  instruction to the operation that issued it, and nothing leaks
  between executions.

How the last one is met in TypeScript (`packages/ts/src/worker.ts`):
`worker` is a frozen object with no state. The sidecar runs each handle
inside a scope of its own (`AsyncLocalStorage.run`, one new
`DispatchScope` per run), and a call finds the scope of the execution
it is made in. So:

- there is no list that a second handle could add to;
- a call that is not inside a running handle (in a worker, a render, a
  route, a prefetch, at import) finds no scope and throws;
- the scope is closed when the handle returns, so a call from a
  promise or callback the handle started, which still carries that
  handle's scope, throws as well and is not recorded.

The cost is about 10 ns per handle call (measured, Node 22). A module
variable set around the call would be free, and would be exactly the
mutable global the decision rules out.

This also settles what `decision-worker-architecture.md` left loose
("the scanner generates one global `worker` object"): one `worker`,
yes; generated, no; global state, no.

## 3. The call site is the declaration

The scanner rejects `worker.<name>(` in a `[handle]` body when no
`[worker] .<name>` exists. There is no `// workers:` comment listing
what a handle may dispatch.

- **Single source of truth.** A declaration line would be a second list
  to keep in step with the calls. See
  `feedback_collapse_paired_lists_to_single_source` in memory.

The only way to write a dispatch is `worker.<name>(...)` in the body of
the `[handle]` that makes it (owner, 2026-12-05: the compiler rejects
unauthorized calls, "including indirect calls through helper
functions"). In every file under the scanned directory the name
`worker` may appear in two places: the SDK import, and that call
(`worker_uses_check`). Everything else is a build error:

- a helper function that dispatches, and a handle that hands `worker`
  to one or stores it: the dispatch would have no `[handle]` and no
  checked target;
- a call in any other phase;
- the import under another name, `worker[name](...)`, `x.worker.a(...)`;
- a call inside a template literal, which no check reads.

The price is that `worker` is a taken name in handler files: a
variable, a parameter or a field called `worker` is refused too. That
is the same rule for every use, so there is nothing to explain case by
case.

What the build cannot see is a module outside the scanned directory
that imports the SDK itself, and a name reached through a string
(`sdk["worker"]`). For those the two checks that cannot be got around
remain: the SDK refuses a call that is not inside a running handle, and
the server refuses a target that is not a worker, with the whole
request.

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

## 6. The handler is told how the worker ended: `ctx.outcome`

Completions get their own CALL function instead of reusing
`handle_render` with a flag:

```
worker_completion args := [now_ms: u64 BE][visitor: 16 = 0][user: 16 = 0]
                          [operation: u16 BE][id: 16 bytes LE]
                          [outcome: u8][body_len: u16 BE][body]
outcome := 0 returned | 1 failed | 2 no_answer
```

`now_ms` is the completion's own operation time, which begins every
CALL's args since protocol version 10 (e6f3cb0, 2026-12-10). Since
version 11 a visitor and a user follow it, both zero for a completion,
which no browser asked for, and since version 13 the completion's own
random seed (`protocol.operation_context_size`,
`build_worker_completion_frame` in `src/framework/sidecar_dispatch.zig`).

The RESULT is identical to the `handle_render` RESULT, so the server
parses both with the same code.

The SDK gives the byte to the handler as `ctx.outcome`, a string with
the names of `protocol.WorkerOutcome`:

| `ctx.outcome` | What the server saw |
|---|---|
| `"returned"` | The worker returned, and the result fit (`worker_result_max`). `ctx.body` is the result |
| `"failed"` | The worker threw (its RESULT's failure flag); or returned more than `worker_result_max`; or asked one query more than `worker_queries_max` (`worker_dispatch.zig`, `handle_result`, `handle_query`) |
| `"no_answer"` | No answer by the worker's timeout (`expire_past_deadline`), or its process ended during the last of its `worker_runs_max` runs (`end_dead`, from `server_workers.zig`). A RESULT the server cannot read is ignored, so it too ends here, at the timeout |

`ctx.body` is a getter. It returns the result when the outcome is
`"returned"`, and throws otherwise, naming the operation and the
outcome: the handler fails, its completion is refused with nothing
written, and the dispatch is dead (a completion handler that answered
and was refused is not delivered again: "What does not change"). The CALL carries
no body for the other two, and the SDK refuses one that does. The
worker's error text goes to the server log, not to the handler.

The build checks that a worker's `[handle]` tests all three values as
string literals of its code (`worker_outcome_check` in
`annotation_body_checks.zig`): a value counts where it is tested, `case
"x":` or a comparison with `===`, `==`, `!==` or `!=` (the literal on
either side), and nowhere else. A status returned as `"failed"` is not
a test of the outcome `"failed"`, and the error says so. It refuses a
handler that reads `worker_failed`, the boolean this replaced, and
says what replaced it. It checks that each outcome is tested, not what
the handler does for it.

The names are the same in the Zig enum, on the wire and in the SDK.
Renaming the enum's values (from `success`, `failure`, `dead`) did not
change the bytes, so the protocol version did not change.

Until 2026-12-12 the handler was given `ctx.worker_failed`, a boolean,
and `ctx.body` was `{}` when it was true. Two things were wrong with
that:

- **It hid whether the worker ran out of time.** A worker that threw
  has given its answer. One that did not answer may still be running,
  and what it does (a charge, an email) may land after its handler has
  run. A handler that must not assume the work is undone has to know
  which happened; the boolean made both one value.
- **An empty body let a handler write an empty value.** A handler that
  forgot the flag, or read `ctx.body.charge_id` on the wrong branch,
  wrote `undefined` into a row and committed. Now that read throws, and
  nothing is written.

- **Explicit.** A completion is not a request: it has an outcome and no
  prefetched rows. Giving it its own function means neither side can
  mistake one for the other, and the hot request path's frame does not
  change. Three names for three cases, not a flag for two of them.
- **Safety.** A failed worker's error text is not sent as the body, so
  there is nothing to misparse; and a body that does not exist cannot
  be read as if it did.

## 7. Every outcome runs the completion handler; neither failure means nothing happened

A worker that throws, that misses its deadline, and one whose process
ended on every run, all run the completion handler, with `"failed"` or
`"no_answer"`. `decision-wal-dispatch-crash.md` promises that a
completion handler runs for every resolved dispatch; before this
decision the deadline path wrote a log entry and stopped, so an order
stayed `processing` for ever.

What the handler may conclude from each:

- **Neither `"failed"` nor `"no_answer"` means nothing happened
  outside.** A worker that threw may have thrown after the provider
  took the money.
- **After `"no_answer"` the worker may still be running.** It is not
  stopped: JavaScript cannot interrupt a function that is running
  (`expire_past_deadline` in `worker_dispatch.zig` only ends the
  server's wait; the SDK refuses what the worker sends afterwards,
  `sidecar.ts`).
  Its effect may land after the handler has run.
- **A worker can run more than once,** and so can its handler: a
  dispatch in flight when the server restarts runs again, a worker
  whose process ended is run on the next one, and a completion cut off
  before it committed is delivered again (`What does not change`,
  below).
- **A second completion can follow a machine failure.** The log is not
  synced: a machine failure can lose a completion's log entry whose
  writes the database kept, and the worker then runs again and its
  handler is told again (`decision-wal-dispatch-crash.md`, "A lost
  completion entry means a finished worker runs again").

The guide says each of these (`docs/guide/workers.md`). The example's
`charge_payment` marks an order it cannot know about `unknown`, and
only one still `charging`.

- **Safety.** "All errors must be handled." The build forces every
  completion handler to name each outcome, and the SDK makes the body
  of a worker that did not return unreadable.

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
delivered again, up to `worker_completion_deliveries_max` (3) times. A
completion handler that answers and is refused (it threw, or its answer
is over a limit) is not: its dispatch is dead at once (2026-12-10).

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

## 11. A Zig `handle` dispatches with the same call

```zig
const worker = t.worker;

// [handle] .create_order
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    db.execute(t.sql.orders.insert, .{ ... });
    worker.charge_payment(order.id, .{ .amount = total });
    return .{};
}
```

The same name, the same two arguments, nothing returned, nothing
passed in to `handle` (decided 2026-12-05, built the same day:
`src/framework/worker.zig`). `worker` is the project's
(`tiger_web.app.worker`; a prelude passes it on): one name per worker
operation, so a name that is no worker's does not compile. The body is
a struct with named fields, written as JSON, or `.{}` for none.

What the server does with it is what it does with a dispatch from the
sidecar, by the same code from the log onwards:

- The call runs nothing. It records the dispatch in the bytes the log
  entry holds; the server commits them with the handle's writes, in
  the one entry and the one transaction, and moves the marker.
- The same refusals, with the same answers: more than
  `dispatches_per_handle_max` calls or a body past the limit fails the
  request (the failure page: nothing was changed, trying again will
  not help), no room among the dispatches waiting gets the failure
  page saying nothing was changed and to try again, a marker the
  database refuses fails the request. In each case none of the
  handle's writes are kept and nothing is logged. (Before 2026-12-10:
  500 and 503. A TypeScript `worker` call the SDK refuses at a limit
  throws in the handler, which reaches the server as the sidecar's
  failure flag and is answered as the native refusal is: nothing was
  changed, trying again will not help (`docs/plans/limits.md`, (a)).)
- The same recovery: a restart reads the dispatch back from the log,
  and a server that died at the COMMIT does not run its worker.

The build reads the call off the source in either language: it must be
in the body of a `[handle]`, name a `[worker]`, and it makes the
operation one that writes.

Two things stay the sidecar's. The worker function itself runs there
(it is where external IO is allowed), so a project that dispatches
needs a sidecar to be served. And a worker's completion handler runs
only there: the server sends every completion to a sidecar
(`server.zig`, the worker poll that starts a completion), so a
completion handler cannot be written in Zig today. Running one
natively needs the server to run it as it runs a native handle, and an
API for what it is given (the outcome, and the worker's JSON result as
a Zig value): not built, and the API is the owner's to decide
(`docs/plans/todo.md`).

Proved by: `zig build test-sidecar`, the "native worker" tests, in
which one operation of the simulation's project has a Zig handler
(`src/sim_sidecar_project.zig`) and every scenario has a twin whose
dispatch comes from the sidecar.

---

## What does not change

- A worker operation is `[worker]` + `[handle]`, with no `[route]`
  and no `[prefetch]` (decided 2026-04-09: the worker queries what it
  needs; a prefetch after it adds no determinism) and no `[render]`
  (2026-12-11). A completion has no browser and no connection to send
  a page on: a page that shows what a completion wrote is updated
  because the completion's writes committed, a live page that read the
  table being sent again (`decision-live-updates.md`). The render was
  required until then and nothing ran it. Now the build refuses one
  (`phases_check` in `annotation_binding.zig`), the sidecar refuses at
  load a phases table that gives a worker one (`registryCheck` in
  `dispatch.ts`), as both do for a cron, and the server takes a page in
  a completion's or a cron's answer as a protocol violation
  (`page_refused` in `server.zig`), as it takes a session change from
  them.
- The handler author's steps are the same in Zig and TypeScript
  (section 11).
- No fire-and-forget workers (owner, 2026-04-09).
- Worker functions are the only place external IO is allowed. Enforcing
  that at build time is the handler-purity work in `roadmap_v1.md`
  Phase 3, not part of this decision.
- One worker SHM region, `in_flight_workers_max` (16) slots. No
  separate IO, CPU or memory pools: nothing in the workload asks for
  them, and each pool is another bound to size and another state space
  to fuzz.
- Returned, failed, or no answer. Two kinds of failure are tried again,
  both machinery's, never the application's: a worker whose sidecar
  process ends before it answers is run again on another process, up
  to `worker_runs_max` (3) runs in all, then `no_answer`; a completion cut off
  before its commit (its process gone, no answer in time, no room) is
  delivered again, up to `worker_completion_deliveries_max` (3), then
  dead (`src/framework/constants.zig`). A worker that answered or ran
  out of time (threw, returned too much, ran past its deadline) is not
  run again, and a
  completion handler that answered and was refused is dead at once
  (2026-12-10, e12220b). Changed from "no retries".
