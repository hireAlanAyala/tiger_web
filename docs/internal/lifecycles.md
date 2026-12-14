# The lifecycles, and why each has its shape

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

As ruled by the owner on 2026-12-13; what is built differs, and
`docs/plans/worker-operations.md` is the plan to close the gap.

A handle records `worker.name(id, data)`. After the handle's commit the
worker runs: one async function, outside the rules, the only place the
application reaches another service. When it ends, the operation it
named runs, as an ordinary operation from its prefetch on. If it threw,
ran out of time or lost its process, the operation its `// failed` line
names runs instead.

Why:

- **A worker is isolated.** The owner (2026-04-15, substance): a worker
  may be ephemeral or trigger another operation through the inbox; it
  never affects the pipeline that dispatched it except as a new input.
  And (2026-12-13): "a worker is already a side effect", so it carries
  no piece of the deterministic lifecycle.
- **The worker chooses the operation.** The owner's note of 2026-03-19:
  "The worker decides then which operation to trigger based on the
  data."
- **Its result runs an ordinary operation** so that the decision is
  made on the rows as they are now, and so there is one way to change
  state whoever started it.
- **The call is a record, submitted once when the worker ends**, as a
  handle's writes and dispatches are records. A call that took effect
  at its line would take effect again on any second run.
- **Dispatch returns nothing** and is recorded in the handle's log
  entry: a value would have to be a promise, and the log is the queue
  because a table can be edited from outside
  (`decision-worker-api.md` 1, `decision-worker-architecture.md`).
- **Every worker names its failure operation.** The owner: "all workers
  must handle failure and also all failures must communicate back."
  Neither "threw" nor "did not answer" means the outside effect did
  not happen.
- **No automatic retries.** The owner's note of 2026-03-19: "one
  consistent place that owns retries"; and 2026-12-13: "We favor manual
  retries." The failure is written into the application's state, the
  person's page shows it, and trying again is a new request.
- **Cleanup of a job's earlier steps is the failure operation's**: the
  note's "Server should probably own the cleanup in case the client
  never retries", done by an ordinary operation that writes and may
  dispatch.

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

- Worker retries (three runs after a process death):
  `decision-worker-architecture.md`, `decision-worker-api.md` 7,
  `docs/guide/workers.md`. Ruled out 2026-12-13.
- The worker's own `[handle]` and `ctx.outcome`: `decision-worker-api.md`
  6 and 7. To be replaced by named operations.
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
