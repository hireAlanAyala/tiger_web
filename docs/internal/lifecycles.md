# The lifecycles, and why each has its shape

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** A live page's stream is opened by the
engine.

One page for what the decision records hold one piece at a time: what
a request, a worker, a cron and a live page are, the rules that shape
all four, and the reason for each. Where this page and an older record
differ, this page is the newer; the records it overrules are listed at
the end. Written 2026-12-13 from the decision records, the owner's
notes of March 2026, the architecture chat's history and the syntax
audit's verdicts (`docs/plans/syntax-audit.md`).

It exists because its absence cost something: the worker was built in
December 2026 from that month's decisions, with nothing in the
repository saying what the owner had designed in March and April, and
it drifted. The owner's words are quoted where there are any.

## The one idea

Everything that changes the application's state is an **operation**: a
named unit that reads what it needs, decides, writes, and is logged.
Operations run one at a time through the part that matters, on inputs
the framework gave them and nothing else, so that any of them can be
run again and give the same answer. What cannot be like that (a call
to another service, anything that waits) is kept outside in a worker,
and comes back in as an operation.

That is TigerBeetle's state machine applied to a web application: the
owner wanted "full stack simulation testing like tiger beetle has" and,
of a bug, "I can replay it by a hash" (2026-04-29).

## A request: route, prefetch, handle, render

| Phase | Does | May not |
|---|---|---|
| route | turns the HTTP request into the operation's data `{ id?, data }`, or refuses | give a reason; choose among operations |
| prefetch | declares named queries; the server runs them | read; depend on another query's rows; build SQL |
| handle | decides from those rows: a status, writes, worker dispatches | read the database; wait |
| render | makes the page from the status and the rows | write; read the database |

Why:

- **The phases never call each other; the server runs the steps
  between them.** A pipeline that is "Impossible to miswire", and a
  place between every two phases where a simulator can inject a fault
  (`decision-user-space.md`).
- **Prefetch is split from handle** because that is how the reads of an
  operation are known before it decides: one frozen set of rows, one
  place for back-pressure, one thing to record and replay, and for a
  handler in another process one round trip
  (`decision-prefetch-commit.md`). It is TigerBeetle's own split.
- **A route only passes on or refuses.** It checks shape; what a
  person can get wrong is a status a handle returns. The owner: "Why
  would a bad form need to express itself?" A refused request is
  explained to the developer by the tools, from its real input. The
  address decides which operation owns a request (audit, piece 2).
- **The id is the developer's.** The framework never requires one and
  never makes one up (audit, piece 2).
- **A list says its limit in the SQL**, and SQL is a literal. The
  owner: "So users don't get to skip setting the limit" (audit, piece
  3).
- **Render owns the whole response**
  (`decision-handler-owns-response.md`) and reads nothing: it works
  from the prefetched rows and what its handle decided. The owner,
  2026-12-13: "there's no realistic reason why render should read from
  the db" (audit, piece 6). This is not a limitation: a write answers
  what happened and a read shows the state after it ("the commit would
  communicate back to the client and then fire a read operation"), as
  TigerBeetle answers a create with result codes and a balance is a
  lookup. One mutation at a time makes what the handle decided exactly
  what the database holds; a live page is the read that follows.
  Examples: `docs/guide/after-a-write.md`.
- **Annotations are comments bound to the function under them; a
  skipped phase is still written** (audit, piece 1).

Not explained anywhere: why four phases and not three; why a route is
code and not a declaration; the numbers 16 (queries) and 4 (the
one-trip threshold).

## A worker

The worker as the worker change of December 2026 builds it (sidecar
protocol 16), from the owner's rulings of 2026-12-13
(`docs/plans/worker-operations.md`) and 2026-12-16 (audit, piece 10).
This section was written before the code, and the code is checked
against it (the plan's order, step 2).

A handle records `worker.name(id, data)`. After the handle's commit the
worker runs: one async function, outside the rules, the only place the
application reaches another service. It may name one operation,
`operation.x(id, data)`. When it returns, the server submits that
operation, which runs as an ordinary operation from its prefetch on,
with the id and data the worker gave and no visitor or user, and
renders nothing. A run that returns having named none runs nothing.
If it threw, ran past its `// timeout` or lost its process, the
operation its `// failed` line names runs instead, given
`{ worker, ended, data }`: the worker's name, how the run ended, and
the data that was dispatched; and, when the run named an operation
that did not commit, `named`: that operation, its id and its data.

```
handle commits -> pending -> running -> ended -> submitted operation -> resolved
                                          ended(failed) -> held -> ended(failed)
```

- **Pending**: the dispatch is in the handle's log entry and in the
  pending index (16 places, and 16 more for held dispatches), waiting
  for an idle worker process. The oldest pending runs first.
- **Running**: one worker process runs it, until its `// timeout`
  counted from when it was sent.
- **Ended**, exactly one of: it named an operation; it named none; or
  it failed, with `ended` one of `"threw"`, `"no_answer"` (its
  timeout passed or its process ended) and `"operation_failed"` (the
  operation it named did not commit). A named or failed end is
  written in the log when it is set (entry 5), so a restart submits
  what the run came to and not `"no_answer"`.
- **Held**: its failure operation was answered and refused (it threw,
  a query or a write failed, its answer broke a limit or the
  protocol), or was lost twice. Nothing more is sent for it until a
  request process with other code pairs (a deploy, or a `dev` edit)
  or the server restarts; then it is ended (failed) again and its
  failure operation sent. It is logged as an error and counted at
  every metrics interval.
- **Resolved** by exactly one log entry, of one of three kinds: the
  named operation committed (1); the run named none (3); the failure
  operation committed (4). Entries 1 and 4 are written in the
  transaction of the operation's writes. Entry 2 (the dispatch ended
  with nothing recorded) is read in logs of format 4 and is no longer
  written.

What becomes of an operation submitted for a dispatch that does not
commit depends on why (the cause its slot was let go with, and its
kind, `failure_record.kind_of`):

| Why | The failure operation | The named operation |
|---|---|---|
| not its doing (its request process closed, the time limit, a CALL not sent, the marker not written) | sent again; the second loss holds it | sent again; the second loss ends the run `operation_failed`, with `named` kept |
| no log to record it in | waits for the restart, not counted | the same |
| answered and refused | held | the run ends `operation_failed`, with `named` kept |

It is never refused for room in the pending index. It dispatches at
most one worker (`submitted_dispatches_max`; the SDK refuses a second
call, and the server an answer with two, as a violation, so the run
ends `operation_failed` or the failure operation is held), and it
resolves its dispatch in the transaction that records the one it
dispatches, which takes the place the resolved one gives up. The index
grows only by a request's or a cron's handle, admitted against the 16
places of those in flight (held past the 16 count too, and so do held
dispatches once released). So no dispatch waits for a place only
another dispatch's end can free, and every row of the table leads to a
commit, a hold, or the restart.

While the log takes no writes, no run starts and nothing is submitted
or resolved: a worker entry that cannot be written (an operation's
entry 1 or 4, a dispatching handle's, an entry 3) does not take
effect, its transaction rolled back, and a run that ends then has its
end in memory only, so it is `"no_answer"` after the restart. Runs
that named none are resolved before any operation is sent, so none
waits behind one.

So a worker's function runs at most once for a dispatch, and nothing
the server does runs it again; what is sent again is the operation
that records its end, a database change through prefetch and handle,
until it commits; and exactly one of the operations submitted for a
dispatch commits, exactly once, across deaths of the request process
and of the server, and while the log takes no writes (worker work then
waits for the restart). A machine that loses power can lose the log's
end while the database keeps its write: then the failure can be
recorded twice (`decision-wal-dispatch-crash.md`).

A dispatch the log holds unresolved at start ends as the log says: as
its entry 5 has it, or `"no_answer"` when its run had none (it was cut
off by the server stopping), and what it came to is submitted; the
worker is not run again.

Why:

- **A worker is isolated.** The owner (2026-04-15, substance): a worker
  may be ephemeral or trigger another operation through the inbox; it
  never affects the pipeline that dispatched it except as a new input.
  And (2026-12-13): "a worker is already a side effect", so it carries
  no piece of the deterministic lifecycle. It has no handle of its
  own.
- **The worker chooses the operation.** The owner's note of 2026-03-19:
  "The worker decides then which operation to trigger based on the
  data."
- **Its result runs an ordinary operation** so that the decision is
  made on the rows as they are now, and so there is one way to change
  state whoever started it. It enters at its prefetch: "a worker can
  skip the route with operation.pay_sucess and operation object is only
  callable from a worker. So it's a special ability" (the owner,
  2026-12-13). The build refuses `operation` anywhere but in the body
  of a worker's function, and the SDK refuses a call outside a running
  worker.
- **The call is a record, submitted once when the worker ends**, as a
  handle's writes and dispatches are records. A call that took effect
  at its line would take effect again on any second run. One call per
  run: a second call fails the run, and so does a throw after the
  call (audit, piece 10, ruling 3). "A run has one outcome."
- **It has no visitor and no user, and nothing renders it**
  (`worker-operations.md`, decisions 4 and 5): the handle that
  dispatches passes what is needed in the data, and a live page shows
  the change.
- **Dispatch returns nothing** and is recorded in the handle's log
  entry: a value would have to be a promise, and the log is the queue
  because a table can be edited from outside
  (`decision-worker-api.md` 1, `decision-worker-architecture.md`).
- **Every worker names its failure operation, and says how long it may
  run.** The owner: "all workers must handle failure and also all
  failures must communicate back." Neither "threw" nor "did not
  answer" means the outside effect did not happen, and
  `"operation_failed"` means it did and only the recording failed. A
  `// timeout` is required because it is the one limit a developer
  sets, and it had a silent default (audit, piece 10, ruling 1).
- **Nothing is retried by itself; the failure is recorded exactly
  once** (the owner, 2026-12-23: held, not dead; a named operation
  never answered is sent again). A worker's own work is never run
  again. Only the operation that records its end is sent again, and
  only when it was lost (its process died, the server restarted) or
  is released (new code, a restart): dropping it would lose the one
  record of what happened outside.
- **No automatic retries.** The owner's note of 2026-03-19: "one
  consistent place that owns retries"; and 2026-12-13: "We favor manual
  retries", and "We will remove the automatic retries." The failure is
  written into the application's state, the person's page shows it,
  and trying again is a new request and a new dispatch. A restart that
  finds a dispatch unresolved ends it as a failure for the same reason
  (`worker-operations.md`, decision 1): running it again would be a
  retry by another road.
- **The idempotency key of an attempt outlives a person's retry**
  (audit, piece 10, ruling 6). A retry after an outcome that is not
  known is a new dispatch, and must reach the other service with the
  key of the attempt it repeats, or the customer can be charged twice.
  The key belongs to the attempt, not to the dispatch.
- **The framework stops a run at its timeout.** The worker's
  `ctx.signal` is aborted, and a run that ignores it is ended by
  killing its process (ruling 4: the signal is advisory, so the
  framework enforces the end). So a worker process runs one run at a
  time and no request handler: killing it stops exactly that run. A
  kill of a process shared with requests or other runs would fail work
  that did nothing wrong, and a thread's `terminate()` stops
  JavaScript, not a native call or what the thread opened. One run per
  process also means `operation` can never be bound to another live
  run. The cost is a Node runtime's memory per process, and that a run
  waits when every worker process is busy.
- **The kill reaches the run's process and nothing else** (worker gap
  3). Only the process's parent, the server's supervisor, signals it,
  and only while it has not reaped it: the server asks by the id the
  supervisor started the process with, never by a pid, and pairs a
  worker process only if the kernel puts its connection in that
  process's group. A slot freed at a worker process's close is freed
  after its kill, so no run is given a slot a live function still
  holds (`decision-sidecar-fault-model.md`, "Killing a sidecar: only its
  parent signals it").
- **A process runs a second run only after a first that ended
  cleanly** (review of PR #19, follow-up). A run that threw or was
  stopped may leave timers, listeners and rejections behind that would
  fail the next run. Its process runs nothing more: it exits once the
  server has its answer (`packages/ts/src/worker_host.ts`), and the
  server's supervisor starts a fresh one (under `dev` too), as it does
  for a process the server killed.
- **A worker's reads follow prefetch's rules** (ruling 5): SQL written
  out, a second row fails the read. They are one after another, each
  seeing what is committed when it runs, not one snapshot: a worker is
  not prefetch.
- **Cleanup of a job's earlier steps is the failure operation's**: the
  note's "Server should probably own the cleanup in case the client
  never retries", done by an ordinary operation that writes and may
  dispatch.
- **An operation submitted for a dispatch dispatches at most one
  worker, in its place** (worker gaps PR F). With more, a bounded index
  is not live: sixteen dispatches whose operations each dispatch two
  fill the sixteen places, and each waits for a place only another's
  end can free, forever (`worker_lifecycle_fuzz`, before the rule:
  every unresolved dispatch waiting for room). No reserve fixes that,
  since a chain of fan-outs grows past any number; and refusing for
  room would end a run by the server's load, which a replay could not
  reproduce. One in the place of one is a chain, which fits ("a job
  longer than that is several workers, each naming an operation that
  dispatches the next"); a fan-out is a request's or a cron's, admitted
  at the door, where a refusal for room asks again later. Runs start
  oldest first for the same reason: in the index's order a chain kept
  the front and starved a dispatch behind it.
- **The log says which road an entry came by** (its kinds), because
  one operation can be a request, a named result and a failure
  operation, and the log is the one record of who caused what.

Not explained anywhere: why a worker may read the database.

## A cron

`// [cron] .name` and `// every 1h` on an ordinary prefetch and handle.
The server starts it on its schedule; there is no route, no render and
no client.

Why: TigerBeetle's `pulse`. A scheduled run is "an ordinary logged
operation, with nothing of the schedule kept anywhere" else
(`decision-cron.md`). The schedule counts from the end of a run, runs
one at a time and backs off after a failure, in ticks, because ticks
are the one clock every timeout uses and the simulation drives.

## A live page

`// live` on a read. A Datastar GET to it is held open; the server
renders it again when a table its last render read has been written.

Why: no publish calls and no topics, because "A publish forgotten is a
page that stays stale with no error"; the tables come from SQLite's
authorizer; a table is coarser than a row and "never misses a change"
(`decision-live-updates.md`). It is also how a person learns what a
worker did: the page that shows the order shows its new state.

Not explained anywhere: why a live operation must be a read (inferred:
a re-render would run its writes again).

## The rules that shape all four

- **Synchronous and deterministic handlers.** A live page is rendered
  again and a recorded call is replayed; both need the same answer.
  The build refuses the clock, randomness, `fetch` and waiting in a
  phase, and the sidecar refuses them when the code runs
  (`decision-handler-determinism.md`).
- **The operation's time, identity and random seed are given**, taken
  once when the operation starts and the same in every phase
  (`decision-operation-time.md`, `decision-sessions.md`,
  `decision-handler-random.md`). "The framework owns identity; the
  project owns accounts."
- **One mutation at a time** between reading its rows and committing
  its writes. Measured without it: 2,000 transfers all answered
  "Transferred" and 500 applied (`decision-mutation-turn.md`).
- **Always HTTP 200, and the framework's own failure page.** "200
  means the server produced an answer for you"; a second signal for
  the same fact is one more thing to get wrong (`decision-teapot.md`,
  `decision-always-200.md`). A failure's reason is the developer's:
  it "is a developer detail not a user detail" (the owner,
  2026-12-12).
- **The log records what committed**: writes, dispatches, what resolved
  each dispatch, revokes. It is read against the database at every
  start (`decision-wal-dispatch-crash.md`).
- **The failure record and replay.** The page tells the user nothing,
  so the reason is kept: every failure, and in development every call,
  with its inputs, so that it can be given to the handlers again
  (`decision-failure-record.md`). The owner's note of 2026-03-19:
  record inputs and outputs, and debug the way TigerBeetle does.
- **Rules about the data go in the data** (CHECK, UNIQUE) and in
  assertions (`decision-application-rules.md`). The owner: "I find
  triggers to be an anti pattern for dbs."
- **Checked at the build where it can be.** The build reads the
  handlers: phases, statuses covered by a render, reads and writes,
  what a phase may not call. Few frameworks check as much before the
  program runs (surveyed 2026-12-13, audit piece 3).

## Records this page overrules, until they are brought up to date

- Shared addresses and a route choosing the operation:
  `decision-annotation-routing.md`; `docs/guide/prefetch.md` on the id
  of all zeros and "the same queries on every request".
- `msg` in prefetch (now `ctx`): the guides and `decision-cron.md`.
- "Each phase is a pure function" and the old phase names:
  `decision-user-space.md`.
- A render given a database handle: `decision-render-db-access.md`,
  and the Zig `render(ctx, db)`. Ruled out 2026-12-13.
- Replay and determinism: `decision-prefetch-commit.md` ("The
  determinism question doesn't arise").
- A handler "can still call `Date.now()`": `decision-operation-time.md`,
  `decision-cron.md`. Refused since 2026-12-12.
- The failure page "carries no reference yet": `decision-teapot.md`.
- `framework-design.md` and `architecture.md` describe an earlier
  framework throughout.
