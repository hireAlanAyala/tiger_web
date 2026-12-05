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

**A worker is not retried.** Automatic retries add hidden state and
hide failures. Every dispatch ends once: the worker returned, it threw,
or it missed its deadline (`worker_deadline_ms`), and in each case its
completion handler runs and is told which (`ctx.worker_failed`). What
is tried again is only the delivery of a result the server already
holds: a completion handler that did not commit is given it again, up
to `worker_completion_deliveries_max` times, and then the dispatch is
recorded dead. A restart runs again every worker whose completion is
not in the log.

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
`[worker]`, `[handle]` and `[render]`, and no `[route]` or
`[prefetch]`: nothing requests it from outside, and it is given the
worker's result, not rows. The scanner refuses a completion handler
that never reads `ctx.worker_failed`.

**Backpressure is comptime.** `in_flight_workers_max` (16) is a
comptime constant: the pending index and the worker region are sized
by it. A handler whose dispatches would not fit is refused before
anything of its request is applied or logged (503), so the log never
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
