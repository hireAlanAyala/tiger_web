# Workers name ordinary operations

A plan, not built. The owner's rulings of 2026-12-13 are recorded in
`syntax-audit.md` ("Workers and crons: the owner's direction"); this
page turns them into the work. The inventory of the code was read on
2026-12-13 by an agent and spot-checked; statements about the code
below are from it.

## Why

A worker's result is to enter the application the way everything else
does: as an ordinary operation, with a prefetch that reads the rows as
they are now. The owner's design from March and April 2026 said so
("The worker decides then which operation to trigger based on the
data"); what was built in December gave each worker a special `handle`
of its own name, told the outcome, that cannot prefetch. The owner, on
seeing the difference: "a major problem and a miss."

## What a developer writes

```ts
// [handle] .create_order
export function handle(ctx, db) {
  db.execute("INSERT INTO orders ...", ctx.id);
  worker.charge_payment(ctx.id, { amount });      // unchanged
  return "ok";
}

// [worker] .charge_payment
// failed .payment_failed
export async function charge_payment(ctx, db) {
  const charge = await provider.charge(ctx.id, ctx.data.amount);
  if (charge.status === "succeeded") operation.payment_charged(ctx.id, { charge_id: charge.id });
  else operation.payment_declined(ctx.id, { reason: charge.reason });
}

// [prefetch] .payment_charged       an ordinary operation
// [handle] .payment_charged

// [prefetch] .payment_failed        an ordinary operation
// [handle] .payment_failed          ctx.data: what was dispatched, and how the run ended
```

## The rules (ruled by the owner unless marked)

1. A worker is one async function. It has no handle of its own.
2. It names the operation that takes its result with a call its code
   chooses. The call is a record: the server takes it when the worker
   ends and submits it once. A run that returns having named none runs
   nothing.
3. The named operation is ordinary. Submitted by a worker it enters at
   its prefetch with the id and data it was given, then its handle; no
   route runs and nothing is rendered. It may also have an address.
4. Every worker says `// failed .operation`. The build refuses a worker
   without it. A run that threw, passed its timeout or lost its process
   runs that operation, given the id and data that were dispatched and,
   in its data, whether the worker threw or did not answer. There is no
   opting out: "all workers must handle failure and also all failures
   must communicate back."
   The owner confirmed the line itself on 2026-12-13 ("I like this"),
   after asking whether it is idiomatic and whether one project-wide
   handler would do. It has the shape of the other directives
   (`// match`, `// timeout`, `// every`). Several workers may name the
   same failure operation, which is the generic catch-all for whoever
   wants one (`// failed .job_failed` on each), with no second
   mechanism. One operation is told both "threw" and "did not answer";
   there is no separate operation per kind. Left: the failure
   operation found by name (`charge_payment_failed`, nothing written:
   it forbids sharing); one project-wide failure operation (it knows
   only the worker's name, id and data, so it cannot set the order's
   or the product's own state, and a failed job's record is already
   kept by the failure record); naming it at the dispatch (`operation`
   would be reachable from a handle). Why per worker: a worker fails
   after its request was answered, so the failure reaches a person
   only as the state of the record they are looking at, and which
   record and column that is differs per worker. It is the cloud's
   on-failure destination (declared outside the function, because a
   timed-out or dead function runs no code), made mandatory and
   without the hidden retries.
5. No automatic retries. The server never runs a worker again by
   itself; a retry is a person's, a new request and a new dispatch.
6. (The session's, to confirm) One named operation per run. A second
   call in one run fails the run.

### Where a named operation enters: the evidence

Rule 3 (it skips its route and enters at its prefetch) was first
written in by the session from the chat's recovery. **The owner
confirmed it on 2026-12-13: "I agree"**, and gave the reason it holds:
"a worker can skip the route with operation.pay_sucess and operation
object is only callable from a worker. So it's a special ability."
So `operation` exists only in a worker: no route, prefetch, handle or
render can reach it, and the build refuses a use of it anywhere else.
What the history holds (asked again 2026-12-13):

- The chat, 2026-03-29 22:25 UTC, the owner's position in substance,
  not verbatim: the lifecycle is route, prefetch, handle, render; the
  handle that dispatched answers at once; "the worker subsequently
  executes another pipeline starting with prefetch".
- The chat, 2026-03-30, the proxy pattern: the worker selects the
  destination operation; the assistant's advice then was to feed it
  into the pipeline and not to have a worker invoke a route.
- The owner's notes, 2026-03-19: the proxy pattern ("The worker
  decides then which operation to trigger based on the data"), which
  does not say where it enters; and an open question of the owner's
  own: "Messages should carry the http request that triggered them,
  but then we'd need to stub it out?"
- Nothing recovered says a route validates every input whatever its
  source.

Not settled by the history: who checks the shape of the data a worker
passes (a route does it for a request; nothing does it here), and
whether a submitted operation carries the HTTP request that first
caused it.

## What stays underneath

The dispatch recorded in the handle's log entry (at most 4), the
pending index rebuilt at start, each worker's timeout, the marker that
detects a crash between the database and the log, a dispatch resolved
by exactly one committed entry (`completes_op`, `completes_index`: the
log format need not change, since the completing entry's operation is
free to be the named one), `worker.name(id, body)` in TypeScript and
Zig, the worker's read queries.

## Decisions the inventory raised (the owner's)

These are not syntax; each changes behaviour. The recommendation is
the session's. **The owner, 2026-12-13: "I like your other
recommendations"**: decisions 1, 2, 4, 5 and 6 are ruled as
recommended. Decision 3 the owner ruled otherwise, below.

1. **A restart with a dispatch whose completion did not commit.** The
   pending index is rebuilt from the log, and today the worker is run
   again. That is an automatic retry by another road. *Recommend:* at
   start such a dispatch is a failure ("did not answer"): its failure
   operation is submitted, the worker is not run. Then "a worker runs
   at most once for one dispatch" is true without exception, and the
   idempotency warning in the guide goes. The cost: a server restart
   during a charge shows the person "unknown, try again" where today
   it is retried unseen.
2. **The named operation itself fails** (its handler throws, its
   answer is refused, the sidecar dies under it). Today a completion
   is delivered up to three times and then given up on with a log
   line and a failure record. Under "no automatic retries" and "all
   failures communicate back": *recommend* one delivery; if it does
   not commit, the worker's failure operation is submitted; if that
   does not commit either, the dispatch is ended with a failure record
   and nothing more (the chain must end somewhere, and a handler that
   cannot run is a bug the record shows).
3. **How the worker's code reaches `operation`.** Ruled by the owner,
   2026-12-13: a global, with no extra parameter
   (`operation.payment_charged(ctx.id, { ... })` in a worker written
   `charge_payment(ctx, db)`). The session had recommended passing it
   as an argument, because several async workers run interleaved in
   one process and a plain global cannot know which run called it.
   The owner: "It can tell if [we] change it at compile time of the
   framework. We can transpile it from nice syntax to the user into
   good syntax to the machine", and of the cost (the code that runs is
   then not the code written): "since our framework is a compile step
   in the tooling and a lot of the value comes from there we will need
   source maps eventually anyway."
   - *The contract, the same in every language:* `operation` used
     inside a worker's own body is bound to that worker's run. The
     build refuses it anywhere else, a helper outside the worker's
     body included. That rule is enforced from the first day: it is
     what lets an adapter change how it binds the call without a
     developer changing a line.
   - *How an adapter binds it is the adapter's.* The TypeScript
     adapter uses Node's `AsyncLocalStorage` now. A build step that
     rewrites the worker (`operation.x(` to a call on a hidden run
     argument), with source maps, is the owner's expected direction
     and its own piece of work: it needs a real parser of the
     language, not the token scanner, and is not part of this plan.
   - *The known risk of the Node mechanism:* a callback a library
     invokes can lose the run's context (the call then fails the run,
     loudly) or, rarely, carry another run's (a shared connection
     pool whose callback was registered under another run): that one
     is silent, and would resolve one dispatch with another's
     operation. A test plants it; the guide says where `operation`
     may be called from.
4. **Whose identity the named operation runs with.** A dispatch
   records no visitor or user today, so the named operation would be
   given none, as a completion is now. An operation that also has an
   address would then see a user on one road and none on the other.
   *Recommend:* none, stated in the guide; the handle that dispatches
   passes what it needs in the data.
5. **A named operation with a browser-facing render.** If the
   operation has an address it has a render; submitted by a worker
   nothing is rendered. *Recommend:* render is simply not called on
   that road (as for a cron); live pages show the change.
6. **Limits.** A worker's result is at most 4,096 bytes today
   (`worker_result_max`) and so is what a dispatch carries
   (`worker_args_max`); the failure operation is given the dispatched
   data plus one field, which must fit the project's body limit.
   *Recommend:* keep both numbers, and the build checks the project's
   body limit is at least `worker_args_max` plus the field when the
   project has workers.

## The work, by layer

**Scanner** (`annotation_scanner.zig`, `annotation_binding.zig`,
`annotation_body_checks.zig`): `// failed .op` is one more directive,
a row of `Directive` with its word, listed for `[worker]` in
`phase_directives` and parsed as `// timeout` is, required. Under an
annotation only its own directives may stand before its function
(any other comment is refused), so it is written directly under
`[worker]`. The failure operation exists, is not a worker or a cron
and has a handle. Which phases each kind of operation has is one
table, `phase_need` (with `operation_kind`), and the TypeScript SDK's
`phasesRequired`: the worker's row loses its `[handle]`, and an
operation a worker names, submitted with no request, gains a kind of
its own there (a prefetch and a handle; with an address of its own,
also the route and render a request has). `worker_outcome_check` goes;
a body check finds `operation.X(` in the worker function's body span
(as `worker_uses_check` finds `worker.X(`) to check the names and to
mark the targets. Two things the inventory found that are easy to
miss:

- *Every operation a worker can submit must leave a log entry even
  when it writes nothing*, or its dispatch is never resolved. Today
  the scanner forces worker operations to count as mutations for this
  reason; a read writes no entry. So the targets (named and failure
  operations) are marked, or a submitted operation always writes its
  entry.
- *The prefetch of a submitted operation has no route to trace its
  parameters through.* One trip depends on the build knowing where a
  query's parameters come from; for a submitted entry they come from
  the id and the data directly. That needs its own trace, and for an
  operation that also has an address a second prefetch spec.

**Generated project file and `project.zig`:** the failure operation per
worker (a table and a check, as `worker_timeouts_check`), `failed` in
the manifest.

**Wire** (`protocol.zig`, `worker_dispatch.zig`,
`sidecar_dispatch.zig`): a worker's RESULT carries the named operation
(or none), its id and its data; the worker_completion CALL
(`build_worker_completion_frame`, function index 6) goes; protocol 15;
the vectors regenerate. Zig, TypeScript and the simulated sidecar in
one commit (the wire-widening lesson).

**Server** (`server_workers.zig`, `server.zig`, `server_failures.zig`,
`sidecar_answer.zig`): a worker's end starts a slot for the named or
failure operation the way a cron's run starts one (`cron_run_send`:
prefetch run by the server, then the combined CALL with no route
section), carrying `worker_completes_op/index` so its commit resolves
the dispatch. What stands in the way today: `send_combined_for_slot`
asserts the slot completes no dispatch; there is no CALL that runs a
prefetch on an id and a body without running a route (the two-trip
road is `route_prefetch`, which needs a method and a path); "no
browser" is decided by "is a completion or a cron" in the answer
reader. A run that named nothing needs a log entry of its own that
resolves the dispatch. The entry of a submitted operation says
which road it came by (a worker's run, with the dispatch it resolves),
explicitly and not by inference, now that one operation can be both a
request and a worker's result: the log is the one record of who caused
what. `worker_runs_max` and its code go.
`server.zig` is 19.7 KB under the blob limit: additions there are call
sites, the rest goes in `server_workers.zig`.

**SDK** (`sidecar.ts`, `dispatch.ts`, `codegen.ts`, `types.ts`): the
worker's `operation` global, bound to its run (decision 3), and
`ctx.data`; the run's one
call is written into the RESULT; `dispatchWorkerCompletion`,
`CompletionContext` and the outcome guard go; `dispatchHandleRender`
learns the third road (no visitor, no render) beside a cron's.

**Replay and the text form** (`call_text.zig`, `replay_command.zig`):
`Kind.worker_completion` goes; an operation may now have two roles (a
request and a submitted entry), where `call_check` allows one today.

**Simulation and tests:** the simulated sidecar's worker answers
(`sim_sidecar_harness.zig`: `complete_worker`, `run_worker_lifecycle`);
about 70 tests across 13 files encode completions or the three runs
(28 in `sim_sidecar_workers.zig`, 11 in `sim_sidecar_failures.zig`, 15
in the scanner's tests); `worker_dispatch_fuzz` generates today's
RESULT; `sidecar_limits_test.ts`, `worker_test.ts`. New: every failed
run commits its failure operation exactly once; a run that named
nothing resolves; a restart (decision 1); the named operation failing
(decision 2); mutate the other language after the wire change.

**Example and guide:** `charge_payment`, `send_order_email`,
`process_image` become one function each, with named and failure
operations beside them and a retry button on the order's page;
`docs/guide/workers.md` rewritten.

**Decision documents:** `decision-worker-api.md` sections 6 and 7 are
reversed, 5 and 10 change, the rest stays; `decision-worker-
architecture.md` (the three runs); `decision-wal-dispatch-crash.md`
(wording, and decision 1); `decision-failure-record.md` (`attempt`);
`CLAUDE.md`.

## Order

1. Decisions 1 to 6 ruled.
2. The lifecycles page (`docs/internal/lifecycles.md`) states the
   worker as it is to be, so the build has something to be checked
   against.
3. Scanner and generated tables, additive (old shape still accepted).
4. The server's submitted-operation road, additive, tested with the
   simulated sidecar.
5. The flip: wire, SDK, simulated sidecar, example, removal of
   completions and of the three runs, in one commit; then the guide
   and the decision documents.

Crons are not changed by this plan: a cron is already an annotation on
an ordinary prefetch and handle. Whether it should be reshaped is
piece 11 of the audit.
