# Decision: Worker architecture

## Context

Workers handle background tasks (payment processing, image resizing,
external API calls). A handler dispatches a worker; the worker runs
asynchronously in a worker process; it names an ordinary operation,
which the server submits, or, when it fails, the server submits its
failure operation (`// failed`). The developer-facing shape is in
`decision-worker-api.md`; the lifecycle and its reasons in
`lifecycles.md`; what a crash can lose in
`decision-wal-dispatch-crash.md`. Revised on 2026-12-17 by the worker
change (sidecar protocol 16): the three runs and the completion went,
and workers run in processes of their own.

## Key decisions

**WAL is the queue.** No `_worker_queue` table. The WAL is the single
writer — mutable tables can be corrupted with `sqlite3`. Dispatch
entries are recorded atomically with handler SQL writes. Pending
index is rebuilt from WAL on recovery.

**A worker runs at most once for a dispatch.** Automatic retries add
hidden state and hide failures (the owner, 2026-12-13: "We will remove
the automatic retries"). A dispatch in the pending index is `pending`,
then `running`, then `ended` with exactly one end: it named an
operation, it named none, or it failed (`threw`, `no_answer`,
`operation_failed`). The end is never set back to `pending`
(`PendingDispatch.end_set`; `run_again` is gone), and is written to
the log as it is set (entry 5, `run_ended`). The server submits the
one operation the end calls for, and, when a named operation does not
commit, the failure operation after it, given what was named. Only
that operation is sent again, until it commits: after a loss that was
not its doing (at most twice), after a restart, and, for a failure
operation the request process refused, once a request process with
other code pairs (it is **held** until then). A restart of the server
keeps the end the log holds for each dispatch it left unresolved, ends
the others as `no_answer` (`recovered_end`), and runs none of their
workers (`worker-operations.md`, decision 1; `lifecycles.md`).

Until 2026-12-17 a worker whose process ended under it was run again,
up to `worker_runs_max` (3) runs in one server process, a restart ran
every unfinished worker again, and a completion was delivered up to
`worker_completion_deliveries_max` (3) times.

**The server owns which worker runs where.** A worker process is
somewhere to run a worker; it decides nothing. Each process gives
itself an id (random, 64 bits, never 0) and sends it in READY; the
server refuses a process whose id is 0 or another's. READY also says
the process's role, `requests` or `worker` (protocol 16): a worker is
given only to a worker process, a request only to a request process.
A slot of the
worker region names the process its CALL is for (`SlotHeader.owner`),
written with the CALL and taken away on every way out of `in_flight`:
answered, past its deadline, its process gone. A process runs the CALL
of a slot that names it and whose checksum holds, and nothing else
(`packages/ts/src/worker_slot.ts`). What follows:

| What happens | What the server does |
|---|---|
| A worker process with nothing running is replaced | Nothing. No slot names the new process |
| A worker finished, then its process is replaced | Nothing. Its slot names no process |
| A process ends while a worker runs in it | The run ends `no_answer` (cause `worker_process_ended`), and its failure operation is submitted. The worker is not given to another process |
| A worker runs past its deadline | The run ends `no_answer` at once; its slot stops naming its process (`stopping`), and the process is killed if it has not answered by the end of the grace period |
| Every worker process is running a run | The dispatch waits `pending`; its deadline counts from when it is sent |

A worker whose process ended under it never answered, and may already
have done its work outside (the charge went through, then the process
died). It is not run again: its failure operation is told
`"no_answer"`, and a person's retry reaches the service with the key
of the attempt it repeats (`docs/guide/workers.md`, "Naming what the
worker does").

So how many worker processes there are decides how much runs at once,
and nothing about what runs or how often.

The slot header is memory a sidecar can write, so the server asserts
nothing of it; what it gave out is its own (`Entry.owner`,
`assignments`). Since protocol 25 the worker region follows rule H, the
hand-off, as the request region does since 24 (`shm_layout.zig`,
`docs/guide/sidecar-protocol.md`): a run is published under a number
never used twice (`assignment = g`), its queries take turns under
`turn = g + k` and `reply = g + k`, and its process gives the slot back
with `done = g`, its last store. Every word is compared for equality
alone, so a value left by an earlier run, or an earlier process,
matches nothing. (Before it, a process answered a frame by setting
`sidecar_seq` to that frame's `server_seq`; a stopped run's process
said it was free in three stores, and with a query standing the
server could settle on the first: design rev 4's M1.)

The request region follows the same rule (`owner` and `assignment` in
the same header): a request's CALLs are assigned to the process of
the channel its slot is bound to. A request goes to the ready process with
the fewest requests (`ready_channel`). When its process ends the
request is given up (the client is told), not run again: only the
client knows whether to ask again.

**One run per worker process, and the server stops a run by killing
its process** (2026-12-17; the owner's ruling 4 of piece 10: workers
get `ctx.signal`, and the framework stops a worker at its timeout).
Workers run in processes of their own, started by the server's
supervisor (`TIGERWEB_ROLE=worker` in their environment, beside `SHM` and
`SOCK`; the same `start` hook), 4 by default (`--workers`, 1 to
`worker_processes_max`, 16), 2 under `dev`, none for a project with no
worker. No request handler runs in a worker process, and a worker
process runs one run at a time. At a run's deadline the server ends
the run `no_answer` and moves its slot to `stopping`: it stores
`cancel = g`, one store that takes nothing away, and sets a stop
deadline `worker_stop_grace_ticks` later (the grace is
`sidecar_response_timeout_ms`, the patience the server has for any
answer from handler code, not a second knob). The process sees
`cancel` and aborts the run's `AbortSignal`. When the function settles
it finishes with nothing (`done = g`), which the server reads only as
"this process is done with its slot". If the
stop deadline passes first, the server asks the process's kill, by the
id its supervisor started it with, and the supervisor kills its group
while it has not reaped it, and starts another. A worker process is
paired only if the server's supervisor started it and the kernel puts
its connection in that process's group (`decision-sidecar-fault-model.md`,
"Killing a sidecar: only its parent signals it"): the kill of the group
reaches it, so its close frees its slot only once it is gone. A server
that started no sidecar process pairs none. A slot in `stopping` is not given to
another run, and a process with one is not idle, so a late answer can
never land in a slot that was given to another run.

Why this and not the alternatives:

- *Killing a shared sidecar process* ends every request in it and every
  other run with it: a timeout in one worker would fail unrelated
  requests.
- *`worker_threads`*: `terminate()` stops JavaScript, not a native call
  in progress, and does not give back what the thread held outside the
  heap (sockets a library opened, a child it started). The thread
  shares the process, so a request sidecar killed for its own time
  limit takes every run with it. SIGKILL of a process is the operating
  system's unit of isolation. (Right primitive, Safety.)
- *Several runs in one worker process*: the kill would end the other
  runs as `no_answer` for something they did not do. One run per
  process makes "stop this run" exact, and means `operation` can never
  be bound to another live run, because a process has one. (Safety,
  Explicit.)
- *Worker processes started by the sidecar*: the server kills a
  sidecar's process group, which would take the workers with a request
  sidecar; put in groups of their own they would outlive a killed
  parent. The party that may kill a process must be the one that
  started it. (Right primitive.)

The cost: concurrency is the number of worker processes, not 16
interleaved runs in one process, and each process is a Node runtime's
memory. A dispatch with no idle process waits in the pending index, as
one with no free slot did before.

**Separate SHM region.** Request handling (data plane) is bounded
latency. Worker dispatch (control plane) is unbounded latency. Mixing
them in one SHM region violates the boundedness principle. Two regions,
same binary protocol, independent lifecycles.

**WorkerDispatch doesn't reuse ShmBus.** ShmBus carries one request per
slot through the HTTP pipeline's callback model. WorkerDispatch has the
same slot layout, CRC convention and rule over its own region, with
its own entry states, and both sides busy-poll the slots' words.

**A run's end is submitted as an ordinary operation, in two trips.**
When a run has ended (`runs_take`), the server takes a pipeline slot
of kind `.submitted` for the named operation, or for the failure
operation with `{ worker, ended, data }` as its body
(`submitted_start`). It sends a request sidecar `submitted_prefetch`
(the context, the operation, the id and the data); the sidecar runs
the operation's `prefetch` and answers with its query declarations;
the server runs them as it runs a two-trip request's and sends
`handle_render` with no route section and no visitor, so nothing is
rendered. `commit_execute_writes` applies the answer: the handle's
writes, the log entry that resolves the dispatch and the resolve of
the pending index are one commit. Every operation a worker can submit
is marked as one that writes, so its commit always appends an entry
and takes the mutation turn.

Why two trips and not one: one trip is a prediction, the server
guessing each query's parameters from the build's trace of a route.
A submitted operation has no route to trace through, so one trip would
need a second trace and a second prefetch spec beside the first. Two
trips need neither: the handler's own `prefetch` says what to read,
from the id and data it was given. The cost is one more round trip on
a road that runs once per worker run.

**A worker has no `[handle]`.** A worker's file holds `[worker]` and its
function, and nothing else: its result is an ordinary operation with a
prefetch of its own (`decision-worker-api.md`, section 6).

**Backpressure is comptime.** `in_flight_workers_max` (16) is a
comptime constant: the pending index and the worker region are sized
by it. A handler whose dispatches would not fit is refused before
anything of its request is applied or logged (the failure page:
nothing was changed, try again; a 503 before 2026-12-10), so the log never
holds a dispatch the index has no place for.

**The operation a worker names reads the rows as they are now.** It
has a prefetch, and its handle decides on what that read. Idempotency
is the handle's check of the row's state
(`payment_status = 'charging'`): it holds when the failure operation
runs after a named one whose record a machine failure lost.

**Crash can lose dispatches.** No fsync. The application recovers
orphans via schema-level checks. See `decision-wal-dispatch-crash.md`.

**`entry_flags` as parallel discriminator.** The WAL header uses
`entry_flags` alongside `operation`: `normal`; three kinds that
resolve a dispatch, `completion` (the named operation committed),
`run_named_none` (the run named none) and `completion_failure` (the
failure operation committed); and `run_ended`, which resolves none and
says how a run ended. `dead_dispatch` (neither the named nor the
failure operation committed) is read, and no longer written. One
operation can be a request, a named result and a failure operation,
and the log is the one record of who caused what, so the entry says
which road it came by. The kinds are part of the log's format: kinds 3
and 4 came with format version 4, kind 5 with version 5, and a start
refuses an entry of a kind its version does not have
(`wal.entry_kind_known`) rather than skip it.
The operation field identifies the handler; the flags field identifies
the entry type. This avoids consuming Operation enum values for
framework-internal concepts.

**Workers are reusable.** Any handle can dispatch any worker, with
`worker.<name>(id, body)`. `worker` is one object of the SDK, not
generated per project; the scanner checks each call's target and that
the call is written in a `[handle]` (`decision-worker-api.md`, sections
2 and 3).
