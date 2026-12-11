# Decision: one pipeline, the runtime chosen per operation

**Date:** 2026-05-08 (design), finished 2026-12-05. Replaces the plan
`runtime-topology.md` (deleted; its substeps and audit trail are in
git). The naming and delivery half of that plan ended differently and
is in `decision-project-compile.md`.

## The decision

One server binary holds both ways of running a handler: native Zig, in
process, and a sidecar over shared memory. Which one serves a request
is decided per operation, from the project's table of native handlers
(`runtime_for_op`). There is one staged pipeline for both. The build
flag that chose between them (`-Dsidecar`) is gone.

Whether a sidecar is actually attached is a fact of the running
process (`Server.sidecar_bus_wired`), not of the build.

## Where this diverges from TigerBeetle

**Mechanism: the same.** One stage machine; a
`switch (op) { inline else => |comptime_op| ... }` with a comptime
branch on the operation's runtime at the execution stage, as in TB's
`state_machine.zig`. The compiler removes the branch not taken, per
operation. No vtable.

**Architecture: ours.** TigerBeetle has no second runtime, so its
execution stage always calls a Zig function. Ours calls a native
function or writes a CALL frame and waits. The justification is what
the framework is for: handlers in more than one language behind one
server.

Before this there were two pipelines: native dispatch was synchronous
and locked to one request in flight, sidecar dispatch was staged. Native
handlers joined the staged shape, so they use every pipeline slot too.

## Decisions taken on the way

**A. Re-entrancy: one server-level guard, synchronous resume.**
TB's `commit_dispatch_entered` (`vsr/replica.zig`) is on the replica,
not per stage. Ours is on the server, not per slot: a frame callback
calls `commit_dispatch_resume(slot)` synchronously, and the guard stops
one slot's dispatch from being entered inside another's. TB holds its
flag across the asynchronous wait because it commits one thing at a
time; with several slots in flight ours is a stack-frame guard only,
set on entry and cleared on every exit. This holds while the pipeline
is bounded by construction. If unbounded fan-out (broadcast) ever runs
inside `commit_dispatch`, revisit it. Live updates (2026-12-11,
`decision-live-updates.md`) put none there: a commit only marks the
tables it wrote, and an open page is sent again by a slot of its own
kind (`.stream`), one at a time, dispatched like any request. The one
scan at a commit is a session change ending that visitor's streams, at
most 64.

**B. A request is identified by a 64-bit id.** A late frame from a
cancelled request must not match a reused slot. The fix is a
`request_id` wide enough never to wrap, not a second generation
counter with a wraparound of its own.

**C. Which stages branch on the runtime.** Route and prefetch do not.
Handle and render do. The sidecar has one stage of its own,
`execute_writes`, between the handle RESULT and render: the server
applies the writes the handler returned, under the same rule as a
native handle. Native render writes straight into the connection's send
buffer; the sidecar's page is copied there once.

**Slots and channels are two pools.** `pipeline_slots` are request
state machines. `sidecar_channels` are per-socket transport state. A
native operation takes a slot only. A channel is not exclusive: one
sidecar serves every slot at once, and the slot count is the bound.

**The handle lock never waits.** `handle_lock` names the slot that is
applying writes. In a single-threaded, synchronous dispatch it is
always free between dispatches, so taking it is an assert, not a wait;
the stage that waited for it was unreachable and was deleted. What keeps
two requests from overwriting each other across the sidecar's round
trip is the mutation turn (`decision-mutation-turn.md`).

## Not done, each with its trigger

- **`pipeline_slots_max` (4) was measured on 2026-12-05 and 2026-12-06**
  with the TypeScript sidecar across 1 to 32 slots
  (`concurrency-findings.md`): two slots reach the ceiling, four and
  eight are within 2% of two, sixteen and more raise the slowest
  percentile of mixed traffic. Nothing there argues for changing the
  default. Open: the upper bound, and other hardware (`docs/plans/todo.md`).
- **More than one sidecar runtime at once** (a supervisor for several
  runtime configurations, a version handshake per runtime). Trigger: a
  second language adapter that is used.
- **Choosing the runtime by annotation** instead of by the handler
  file's language. Trigger: a deployment that needs it.
- **Handler-to-handler calls across runtimes.** Trigger: demand.
- **Resource limits per runtime** (memory, CPU). Trigger: a production
  failure they would have contained.
