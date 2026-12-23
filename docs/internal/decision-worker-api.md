# Decision: Worker API — what the handler author writes

**Status:** accepted, 2026-12-04. Sections 5, 6, 7, 9 and 10 revised
on 2026-12-17 by the worker change (sidecar protocol 16), which builds
the owner's rulings of 2026-12-13 (`docs/plans/worker-operations.md`)
and 2026-12-16 (`docs/plans/syntax-audit.md`, piece 10): a worker is
one function that names an ordinary operation, and the completion
handler, `ctx.outcome` and the reruns are gone.
**Scope:** the user-facing worker API and the wire fields it needs. The
server-side mechanism (WAL as queue, separate SHM region, deadlines,
worker processes) is in `decision-worker-architecture.md`.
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
import { operation, worker } from "tigerweb-node";

// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  db.execute("INSERT INTO orders ...", ctx.id, total);
  worker.charge_payment(ctx.id, { amount: total, key: ctx.id });
  return "ok";
}

// [worker] .charge_payment
// timeout 30s
// failed .payment_failed
export async function charge_payment(ctx: WorkerContext, db: ReadDb) {
  const charge = await provider.charge(ctx.data.amount, { key: ctx.data.key, signal: ctx.signal });
  if (charge.status === "succeeded") operation.payment_charged(ctx.id, { charge_id: charge.id });
  else operation.payment_declined(ctx.id, { reason: charge.reason });
}

// [prefetch] .payment_charged       an ordinary operation
// [handle] .payment_charged

// [prefetch] .payment_failed        an ordinary operation, given
// [handle] .payment_failed          { worker, ended, data }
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
  silent drop is a lost payment. The handle of an operation a worker's
  run submitted dispatches at most `submitted_dispatches_max` (1), in
  the place of the dispatch it resolves (worker gaps PR F,
  `lifecycles.md`: with more, sixteen such operations each dispatching
  two waited for one another's places forever).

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
  failure operation's message. With a fixed layout that is a 16-byte
  read.

## 5. The failure operation's `id` is the id that was dispatched

Not a field picked out of anything the worker gave. The `// id field`
directive on `[worker]` is deleted. A named operation's id is the one
the worker passes to `operation.x(id, data)`, usually `ctx.id`.

- **Safety.** A failed or timed-out worker gives nothing, so an id
  taken from its answer does not exist on the path that most needs it:
  marking the order failed.
- **Right primitive.** The framework already holds the id in the WAL
  dispatch record. Asking the worker to hand it back is a round trip
  for data we already have.

Until 2026-12-17 this section said the same of the completion handler's
`ctx.id`, whatever the outcome.

## 6. The worker names its operation: `operation.x(id, data)`

Reversed on 2026-12-17. Until then a worker returned a value and its
own `[handle]`, the completion handler, was told how the worker ended
(`ctx.outcome`, `"returned"`, `"failed"` or `"no_answer"`) through a
`worker_completion` CALL. The owner, on seeing that it was not what
was designed in March 2026: "a major problem and a miss." The note of
2026-03-19: "The worker decides then which operation to trigger based
on the data."

A worker is one `async` function and nothing else. It names the
operation that takes its result with a call its code chooses:

```ts
operation.payment_charged(ctx.id, { charge_id: charge.id });
```

- **The call is a record.** It returns nothing. The SDK keeps it in
  the run's scope and writes it into the worker's RESULT when the
  function has returned; the server submits it once. A call that took
  effect at its line would take effect again on any second run.
- **One call per run** (piece 10, ruling 3). A second call fails the
  run even if the worker catches what it throws, and so does a throw
  after the call: the recorded call is dropped. A run has one outcome.
- **A worker returns nothing.** A returned value other than
  `undefined` fails the run, so that a worker written for the old
  shape fails loudly and not silently (decided in building; the owner
  may reverse it).
- **The named operation is ordinary.** It enters at its prefetch with
  the id and data given, then its handle, in two trips to a request
  sidecar (`submitted_prefetch`, then `handle_render` with no route
  section). No route, no visitor, no user, no render
  (`worker-operations.md`, decisions 4 and 5). It may have an address
  of its own.
- **The build checks the names** (`operation_uses_check` in
  `annotation_body_checks.zig`, `worker_targets_check` in the scanner):
  `operation` may appear in a handler file only as the SDK import and
  as `operation.<name>(` in the body of a `[worker]`'s function. A
  target exists, is not a worker or a cron, is not `// live`, has a
  `[handle]` with a function, and is no worker's failure operation
  ("to fail, throw"). The server checks again that the RESULT's
  operation is one this worker's source names (`App.worker_names`); a
  RESULT that fails is the run's failure, cause `answer_violation`.

How the TypeScript SDK binds the call to its run is the adapter's
(decision 3 of `worker-operations.md`, ruled by the owner: a global,
not a parameter). It is imported as `worker` is (`import { operation }
from "tigerweb-node"`), and found through one `AsyncLocalStorage` scope
per run (`packages/ts/src/operation.ts`). A call outside a running
worker, or after its run has ended, throws. Because a worker process
runs one run at a time (`decision-worker-architecture.md`), the scope
of another live run cannot be reached by mistake.

The wire (protocol 16): a worker's RESULT is `[flag: 0][operation:
u16 BE]`, then nothing for a run that named none, or `[id: 16 LE][data:
JSON]` for a named one; a failure is `[flag: 1][text]` as before
(`protocol.parse_worker_result`). The `worker_completion` CALL and
function index 6 went; index 6 is `submitted_prefetch`.

- **Explicit.** One kind of operation changes state, whoever starts it,
  and the worker's code says which.
- **Safety.** The operation that takes the result prefetches the rows
  as they are now, not as they were when the worker was dispatched.

## 7. A failed run runs the failure operation; no failure means nothing happened

Reversed on 2026-12-17 with section 6. Every `[worker]` says
`// failed .operation`, and the build refuses one without it (the
owner: "all workers must handle failure and also all failures must
communicate back"). Several workers may name the same one. The server
submits it, with the id that was dispatched and the body:

```
{ "worker": "<name>", "ended": "<how>", "data": <what was dispatched> }
```

| `ended` | What the server saw |
|---|---|
| `"threw"` | The RESULT's failure flag: the worker threw, broke a rule of `operation`, or passed a limit (`worker_queries_max`); or a RESULT the server cannot take (`answer_violation`) |
| `"no_answer"` | No answer by the worker's timeout (`expire_past_deadline`); its process ended while it ran; or the dispatch was found unresolved in the log at start (`recovered_end`, cause `worker_server_restarted`) |
| `"operation_failed"` | The worker named an operation, and that operation did not commit |

`"operation_failed"` is the one value not in the ruling of 2026-12-16,
which lists `"threw"` and `"no_answer"`. Built as recommended, because
neither word is true of a worker that returned, and the failure
operation must know that the outside effect happened and only its
recording failed. It waits on the owner's word; refused, the value
goes and that case is told `"threw"` (`protocol.WorkerEnded`, the
type in `types.ts`, a row of the guide).

If the failure operation does not commit either, the dispatch is
held: a failure record and an error in the log, and the failure
operation is sent again only when a request process with other code
pairs, or the server restarts (since 2026-12-23, `lifecycles.md`).
Until then the dispatch was resolved by a log entry of its own
(`dead_dispatch`), and nothing more ran (`worker-operations.md`,
decision 2).

What the failure operation may conclude:

- **No value of `ended` means nothing happened outside.** A worker that
  threw may have thrown after the provider took the money; one that
  did not answer may have been cut off after it.
- **A worker runs at most once for a dispatch.** No restart, no process
  death and no failed operation runs it again
  (`worker-operations.md`, decision 1). A late answer is never read: at
  its timeout its slot stops naming its process, `ctx.signal` is
  aborted, and the process is killed after a grace period if the
  function has not settled (`decision-worker-architecture.md`).
- **The failure operation can follow a named one that committed.** The
  log is not synced: a machine failure can lose the entry that
  resolved a dispatch while the database kept its writes, and the next
  start then ends the dispatch `"no_answer"`
  (`decision-wal-dispatch-crash.md`). So a failure operation writes
  only when the row is still in the state the worker was dispatched
  for.

The guide says each of these (`docs/guide/workers.md`). The example's
`payment_failed` marks an order it cannot know about `unknown`, and
only one still `charging`.

- **Safety.** "All errors must be handled." The build forces every
  worker to name the operation that handles its failure, and the
  failure operation is told which worker failed and how.

## 8. A dispatch is identified by (WAL op, index)

All dispatches from one handle share one WAL entry, so the op alone
cannot tell them apart. The pending index and the entry that resolves
the dispatch both carry the index.

- **Safety.** Today the pending index keys on op and rejects the second
  dispatch as a duplicate, with only a log line.
- This is the one on-disk format change in the plan. It is taken now,
  before the first release, because the WAL has no users to migrate.

## 9. A run's end is kept until the operation submitted for it commits

The server keeps what a run ended with (the named operation, its id
and data, or how it failed) in the dispatch's place in the pending
index until the operation submitted for it commits, which resolves the
dispatch in the same transaction. Each operation is submitted once: a
named operation that does not commit is followed by the failure
operation (`"operation_failed"`), and a failure operation that does not
commit ends the dispatch. Nothing is delivered twice.

Until 2026-12-17 a completion cut off before its commit was delivered
again, up to `worker_completion_deliveries_max` (3) times; that number
is gone with the rule against automatic retries.

- **Bounded.** At most two operations are submitted for a dispatch, and
  at most one commits.

## 10. Named and failure operations may dispatch

They are ordinary operations: a submitted operation's dispatches are
written to the WAL in the entry that resolves its own dispatch, like
any handle's. `dispatches_have_room` counts the dispatch it resolves
as leaving.

- **Bounded fan-out, unbounded chains.** Four dispatches per handle
  covers fan-out; anything longer is a chain (`payment_charged`
  dispatches `send_order_email`).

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
- The same recovery: a restart reads the dispatch back from the log
  and ends it `"no_answer"`, and a server that died at the COMMIT runs
  nothing for it.

The build reads the call off the source in either language: it must be
in the body of a `[handle]`, name a `[worker]`, and it makes the
operation one that writes.

Two things stay the sidecar's. The worker function itself runs there,
in a worker process (it is where external IO is allowed), so a project
that dispatches needs a sidecar to be served. And the operation a run
names, or its failure operation, is sent to a request sidecar: the
server submits it with `submitted_prefetch` (`server_workers.zig`,
`submitted_start`), so an operation a worker submits cannot have a Zig
handler today. Running one natively needs the server to run its
prefetch and handle as it runs a native handle's: not built
(`docs/plans/todo.md`).

Proved by: `zig build test-sidecar`, the "native worker" tests, in
which one operation of the simulation's project has a Zig handler
(`src/sim_sidecar_project.zig`) and every scenario has a twin whose
dispatch comes from the sidecar.

---

## What does not change

- A worker has no `[route]`, no `[prefetch]` (decided 2026-04-09: the
  worker queries what it needs; a prefetch before it adds no
  determinism) and no `[render]` (2026-12-11), and since 2026-12-17 no
  `[handle]`: its result is an ordinary operation, which has its own
  prefetch. The build refuses each (`phase_need` in
  `annotation_binding.zig`), and the sidecar refuses at load a phases
  table that gives a worker one (`registryCheck` in `dispatch.ts`). A
  submitted operation has no browser: the server takes a page in its
  answer as a protocol violation, as it takes one in a cron's, and a
  page that shows what it wrote is updated because its writes
  committed (`decision-live-updates.md`).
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
- No automatic retries. Until 2026-12-17 two kinds of failure were
  tried again, both machinery's: a worker whose sidecar process ended
  before it answered was run again, up to `worker_runs_max` (3) runs,
  and a completion cut off before its commit was delivered again, up
  to `worker_completion_deliveries_max` (3). The owner, 2026-12-13: "We
  will remove the automatic retries." Both numbers are gone; a process
  that ends under a run ends it `"no_answer"`, and a retry is a
  person's, a new request and a new dispatch.
