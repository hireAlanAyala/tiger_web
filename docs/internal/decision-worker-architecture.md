# Decision: Worker architecture

## Context

Workers handle background tasks (payment processing, image resizing,
external API calls). A handler dispatches a worker; the worker runs
asynchronously on the sidecar; its outcome is given to the worker's own
`[handle]`, which writes it. The developer-facing shape is in
`decision-worker-api.md`; what a crash can lose is in
`decision-wal-dispatch-crash.md`.

## Key decisions

**WAL is the queue.** No `_worker_queue` table. The WAL is the single
writer — mutable tables can be corrupted with `sqlite3`. Dispatch
entries are recorded atomically with handler SQL writes. Pending
index is rebuilt from WAL on recovery.

**A worker that answered is not retried.** Automatic retries add
hidden state and hide failures. Every dispatch ends once: the worker
returned, it threw, or it ran past its timeout (its own `// timeout`,
or 30 seconds: `protocol.worker_timeout_default_ms`), and in each
case its completion handler runs and is told which
(`ctx.outcome`: `"returned"`, `"failed"`, `"no_answer"`). What is tried again is the delivery of a result
the server already holds: a completion handler cut off before it
committed (its process gone, no answer in time) is given it again, up
to `worker_completion_deliveries_max` times, and then the dispatch is
recorded dead. One that answered and was refused (its failure flag, an
answer the server cannot accept, a write that failed) would be refused
again: its dispatch is recorded dead at once, delivered once. A restart
of the server runs again every worker whose completion is not in the
log.

**The server owns which worker runs where.** A sidecar process is
somewhere to run a worker; it decides nothing. Each process gives
itself an id (random, 64 bits, never 0) and sends it in READY; the
server refuses a process whose id is 0 or another's. A slot of the
worker region names the process its CALL is for (`SlotHeader.owner`),
written with the CALL and taken away on every way out of `in_flight`:
answered, past its deadline, its process gone. A process runs the CALL
of a slot that names it and whose checksum holds, and nothing else
(`packages/ts/src/worker_slot.ts`). What follows:

| What happens | What the server does |
|---|---|
| A sidecar process with nothing running is replaced | Nothing. No slot names the new process |
| A worker finished, then its process is replaced | Nothing. Its slot names no process |
| A process ends while a worker runs in it | The server cannot know how far the worker got. It decides: the worker is given to a ready process again, up to `worker_runs_max` (3) runs in all, each with a whole deadline; after that it ends as a failed worker and its completion handler is told |
| A second sidecar process starts | Nothing changes for any worker. Each is given to one process, the ready one with the fewest running |
| A worker runs past its deadline | Its slot stops naming its process; its completion handler is told it failed |

The two kinds of failure are kept apart. A worker that threw, returned
too much or ran past its deadline has answered: that is the
application's failure, its completion handler is told, and nothing is
run again. A worker whose process ended under it never answered: that
is the machinery's failure, and only that is run again. An interrupted
worker may already have done its work outside (the charge went
through, then the process died), so a worker's effect must be safe to
repeat under a key that names the effect (`docs/guide/workers.md`).

So how many sidecar processes there are decides how much runs at once,
and nothing about what runs or how often. The run count
(`PendingDispatch.runs`) is the server's memory, not the log's: a
server restart starts it again, as it starts the worker again.

The slot header is memory a sidecar can write, so the server asserts
nothing of it; what it gave out is its own (`Entry.owner`). And a
process answers a frame by setting `sidecar_seq` to that frame's
`server_seq`, not by adding one: a process that died between a frame
and its answer would otherwise leave the next one a count behind for
good (found by `test-project`'s restart test, 2026-12-05).

The request region follows the same rule, at the same place in its
slot header (`shm_layout.slot_owner_offset`): a request's CALLs name
the process of the channel its slot is bound to, and name none once
the server is done with them. A request goes to the ready process with
the fewest requests (`ready_channel`). When its process ends the
request is given up (the client is told), not run again: only the
client knows whether to ask again.

**Separate SHM region.** Request handling (data plane) is bounded
latency. Worker dispatch (control plane) is unbounded latency. Mixing
them in one SHM region violates the boundedness principle. Two regions,
same binary protocol, independent lifecycles.

**WorkerDispatch doesn't reuse ShmBus.** ShmBus carries one request per
slot through the HTTP pipeline's callback model. WorkerDispatch has the
same slot layout and CRC convention over its own region, with its own
entry states, and both sides busy-poll the slots' sequence numbers.

**Completion in two steps.** When a worker has ended
(`process_worker_completions`), the server takes a pipeline slot and
sends the sidecar a `worker_completion` CALL: the operation, the id
that was dispatched, the outcome and the result. The answer is a
handle RESULT like any other, and `commit_execute_writes` applies it:
the handler's writes, the log's completion entry and the resolution of
the pending index are one commit. The worker's result is kept until
that commit.

**A completion handler is a `[handle]`.** A worker's file holds
`[worker]` and `[handle]`, and no `[route]`, `[prefetch]` or
`[render]`: nothing requests it from outside, it is given the
worker's result, not rows, and no browser waits for it. The scanner refuses a completion handler
that does not name each value of `ctx.outcome`
(`decision-worker-api.md`, section 6).

**Backpressure is comptime.** `in_flight_workers_max` (16) is a
comptime constant: the pending index and the worker region are sized
by it. A handler whose dispatches would not fit is refused before
anything of its request is applied or logged (the failure page:
nothing was changed, try again; a 503 before 2026-12-10), so the log never
holds a dispatch the index has no place for.

**A completion handler has no prefetch.** Its `ctx.prefetched` is
empty. Idempotency uses conditional SQL (`WHERE status != 'paid'`), not
prefetch-then-check: the WHERE clause is the atomic guard, and it holds
when a completion is delivered twice.

**Crash can lose dispatches.** No fsync. The application recovers
orphans via schema-level checks. See `decision-wal-dispatch-crash.md`.

**`entry_flags` as parallel discriminator.** The WAL header uses
`entry_flags` (normal/completion/dead_dispatch) alongside `operation`.
The operation field identifies the handler; the flags field identifies
the entry type. This avoids consuming Operation enum values for
framework-internal concepts.

**Workers are reusable.** Any handle can dispatch any worker, with
`worker.<name>(id, body)`. `worker` is one object of the SDK, not
generated per project; the scanner checks each call's target and that
the call is written in a `[handle]` (`decision-worker-api.md`, sections
2 and 3).
