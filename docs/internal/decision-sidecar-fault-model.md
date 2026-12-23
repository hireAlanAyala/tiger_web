# Decision: Sidecar Fault Model

## The sidecar is a presentation layer with two states

Connected or disconnected. No partial states, no retries, no
graceful degradation of the sidecar itself. It works or it gets
killed and restarted. The hypervisor owns restart timing.

## Crash safety per pipeline stage

The table first written here had a separate `render` CALL after the
writes were committed. No such CALL exists today: handle and render
are one `handle_render` CALL, and its RESULT carries the writes and the
page together. What happens to a request whose process ends, by the
stage its slot is in (`sidecar_on_close` in `src/framework/server.zig`,
which answers each with `cancel_slot(..., .nothing_applied)`):

| Stage | Waiting on the sidecar for | When its process ends | Why |
|---|---|---|---|
| `.route_prefetch_pending` | two-trip route + prefetch | failure page, nothing applied | Read-only |
| `.execute_route_prefetch` | the mutation turn (a two-trip mutation) | failure page, nothing applied | Nothing run yet |
| `.handle_pending` | handle + render (one CALL) | failure page, nothing applied | Writes come back as data; no RESULT, no writes |
| `.execute_writes`, `.render` | nothing | not affected | Synchronous in the server, after the RESULT; the page is already in it |

The server never runs a request again: the page tells the client to
try again. Writes, once committed, are never followed by a CALL.

## Render crash response

Superseded: there is no render CALL after the writes (above), so a
sidecar cannot fail between commit and page. The framework's
`saved_not_shown` page ("your changes were saved, this page could not
be shown", `src/framework/failure_page.zig`) is sent today only for a
Zig handler's Datastar page that fits its render buffer and not the
response, when the commit kept something (`docs/plans/limits.md`).

Never retry the pipeline after writes are committed.

## Binary state — no retries

The server checks `sidecar_connected` before routing. If false,
every request gets the framework's failure page, saying nothing was
changed and to try again, immediately (a 503 before 2026-12-10;
`src/framework/failure_page.zig`). No retry
counter, no backoff, no queuing. The hypervisor restarts the
sidecar; the bus re-accepts via `tick_accept`; the READY handshake
completes; `sidecar_connected = true`. Requests flow again.

Why no retries: retry logic is a state space explosion (count,
backoff, mutation safety, queue management) that buys nothing if
the hypervisor restarts the sidecar in milliseconds.

## Kill on protocol violation

Corrupt frame, request_id mismatch, invalid READY frame, query
limit exceeded → SIGKILL the sidecar process. Not SIGTERM — don't
trust a broken process to clean up. The hypervisor restarts it from
clean state.

Built (2026-12-10): an answer that does not parse, or is over a limit
the SDK refuses at the call, is refused, its request answered with the
failure page (trying again will not help), and then the server gives
up on the process that sent it, as the response timeout does: it
closes that process's connection and has the process killed (see
"Killing a sidecar the server gave up on" below). Requests still
waiting on it get the failure page, nothing applied. The condition is that no client can cause a
close: an answer the SDK lets through is never a violation, so a
refusal the SDK does not make at the call fails its request and keeps
the sidecar (the gaps are listed in `docs/plans/limits.md`, (b)). A
frame that fails its CRC or names no request in flight is not read at
all: its request waits out the response timeout, which closes the
connection and kills the process too. A READY that is refused (malformed, another protocol
version, another operation registry, a process id that is none or
another's) is closed and not killed: that sidecar is healthy, and
exits when its socket closes.

A GC pause does NOT cause a protocol violation. It causes a
response timeout (separate concern). These have different kill
triggers: violation = broken code, timeout = degraded environment.

### Why SIGKILL is always correct

Every error on a unix domain socket means one of:

1. **Kernel bug / hardware fault** — machine is broken. Restart
   won't help, but SIGKILL is harmless. Hypervisor restart
   counter trips, escalates to human.

2. **Sidecar memory corruption** — V8 heap corruption (native
   addon bug, JIT bug, prototype pollution). Restart WILL help
   — fresh address space, clean heap. Not killing risks silent
   data corruption (wrong writes applied to database).

3. **Sidecar code bug** (e.g., sendFrame builds a bad frame) —
   restart won't help (same code, same bug). But SIGKILL is
   harmless — hypervisor restart counter trips after repeated
   failures, escalates to human.

You can't distinguish case 2 from case 3 without debugging.
Case 2 is the one where SIGKILL + restart IS the recovery.
The cost of unnecessary SIGKILL: 500ms-2s of failure pages. The cost
of not killing a corrupted process: wrong writes applied to
the database. Safety > availability.

### Why "drop bad frame, stay connected" is impossible

We considered having the Connection survive CRC errors by
skipping the bad frame and continuing. This requires finding
the next frame boundary after a CRC failure. But the protocol
uses length-prefixed framing with no sync markers. After a CRC
failure, the declared length can't be trusted — it might be the
corrupted field. Skipping `len` bytes could land in the middle
of the next frame. Every subsequent read is garbage.

Adding sync markers (HDLC-style flag bytes between frames)
would make recovery possible but adds wire format complexity
and escape byte handling in both Zig and TS. For unix domain
sockets where CRC errors are near-impossible, the trade-off
isn't worth it.

## Handshake before routing

The sidecar sends a READY frame after connecting:
`[tag: 0x20][version: u16 BE][pid: u32 BE]`

The server validates the version and stores the PID. Only after
valid READY does `sidecar_connected = true`. This prevents the
race between restart and first request.

As built, the number in READY is a random 64-bit id the sidecar
picks, not a pid: the server tells its processes apart by it, and
never kills by it. The pid it kills comes from the kernel (below).

No startup health-check CALL needed. The first real request IS
the health check. If it fails, same recovery path: failure page +
kill + restart.

## Writes as data — trust boundary

The sidecar never touches the database. Handle() returns:
`[status][session][write_count][writes...]`

Each write is `[sql][params]`. The server applies them atomically
via `execute_writes()` inside a transaction. A compromised sidecar
can only produce bad write requests, which the server can validate
and reject. The WAL records what the server applied, not what the
sidecar requested.

This is the trust boundary. The sidecar is outside it. The server
+ storage are inside it.

## Writes-as-data expressiveness ceiling

The sidecar can express any SQL statement with parameters. This
covers: INSERT, UPDATE by ID, DELETE by ID, bulk UPDATE/DELETE
with WHERE clauses.

The sidecar CANNOT read results of its own writes within a single
handle() call. It cannot do "insert row, read back computed
column, use that value in next write."

For multi-step transactions: break into multiple CALL cycles.
Each is independently atomic. Chain via client requests (POST
creates resource → redirect → GET reads committed state). This
is how web apps naturally work.

Pre-generate IDs during route (UUIDs in `msg.id`). Don't depend
on auto-increment IDs that require a round-trip.

Document for users: "one CALL cycle, one atomic write set.
Pre-generate IDs during route. Chain operations via client
requests, not multi-step transactions in a single handler."

## Response timeout

5-second deadline (500 ticks at 10ms/tick). If the pipeline has
been pending (waiting for sidecar RESULT) for this long, SIGKILL
the sidecar. Checked every tick in `timeout_sidecar_response`.
Only fires when `is_handler_pending()` is true — the .handle
stage is synchronous and never triggers this.

Uses the existing recovery path: kill → on_close → disconnect →
the failure page, nothing applied (a 503 before 2026-12-10). Until
2026-12-10 the code only closed the sidecar's connection, and a
sidecar stuck in a synchronous loop (`for (;;) {}` in a handler)
never returned to its event loop to see the close: nothing replaced
it. It is now killed as well (below).

## Killing a sidecar the server gave up on (2026-12-10)

- **The pid comes from the kernel, at accept.** When the sidecar bus
  accepts a control connection it asks the kernel which process is
  on the other end (`SO_PEERCRED` on Linux, `LOCAL_PEERPID` on macOS;
  `IO.peer_pid`) and keeps it with the connection
  (`message_bus.zig`). When the kernel gives none, a warning is logged
  at accept and a process on that connection is never killed.
- **The server decides, main kills.** `terminate_sidecar_connection`
  (a response timeout, a protocol violation) records the pid in
  `Server.sidecar_kills`, before it closes the connection. The server
  makes no kill syscall: the simulation has no processes, and the
  pipeline only updates state. main.zig takes the record after every
  call into the server (`sidecar_kill_take`) and kills.
- **Who kills what.** With a supervisor (`start ... -- <command>`,
  and `tiger-web dev`, which starts the server so since 2026-12-23):
  the process group the sidecar runs in, when the supervisor started
  that group (`kill(-pgid, SIGKILL)`); the supervisor reaps it and
  starts another after its backoff. With no supervisor (`--sidecar`
  with a sidecar started by someone else): the pid itself, and whoever
  started it notices. SIGKILL, because a process in a loop handles no
  signal.
- **Not killed:** a refused READY (healthy, exits on the close), and
  a connection that closed from the sidecar's side or broke (EOF, a
  socket error): that process is gone or going.
- **Workers.** On the close of a worker process, the run it held ends
  `no_answer` and is never run again; its failure operation records
  it. No worker CALL is sent while a kill the server asked for is not
  yet taken (`dispatch_pending_workers`), so a worker is not given to
  another process while the one given up on may still be running it.
- **A request process that ends under an operation a worker's end
  submitted** (the one the run named, or its failure operation): the
  operation did not commit, and that is not its doing. It is sent
  again, to the next ready process, and counted
  (`submitted_lost_max`, 2): at the second loss a named operation ends
  `operation_failed` and its failure operation is sent, given what was
  named; a failure operation is held until a process with other code
  pairs, or the server restarts (`lifecycles.md`). The worker is not
  run again.
- **Pid reuse.** The pid is read when the process connects and used
  while its connection is still open from the server's side. A pid is
  reused only after its process exited and was reaped; the gap left
  is a sidecar whose connecting process exits while another keeps the
  socket open. Through the supervisor the kill only reaches a group it
  started.

Held by the sidecar simulation (`sim_sidecar_lifecycle.zig`) and end
to end, with a handler in a loop, by `zig build test-project`.

## Restarting every sidecar process (2026-12-23)

`tiger-web dev` used to start the sidecar and the worker processes
itself, and restart them after a handler's edit by killing them and
starting new ones. The server then knew of each death only when it read
the connection's close, and the CLI slept twice (the bus deadline) so
that a worker's failure operation would not go to a sidecar about to
die. Now `dev` starts the server as production does, and asks it on
its admin socket (`sidecars-restart`, `src/framework/admin.zig`) to
replace them all:

- **The server gives up on every connection at once**
  (`Server.Processes.sidecars_restart`), as on one for cause: not ready
  from that moment, so no CALL reaches the code being replaced, and
  each process's kill asked, once. main.zig carries the kills out
  before the server runs again, and the supervisor kills each process
  it started that has no connection yet (still starting), and starts
  each again at the tick after its reap, with no backoff
  (`Supervisor.restart`). The answer is `restarting: <n> processes`; a
  server that started none refuses.
- **What the processes held** comes to what it comes to at any
  process's end (the tables above, and `lifecycles.md`): a request
  waiting on the sidecar is answered the failure page, nothing
  applied; a worker's run ends `no_answer` and its failure operation is
  submitted to a request process started in the sidecar's place; an
  operation a run submitted is sent again and counted
  (`submitted_lost_max`). Nothing is run again. No order of kills or
  sleep is needed: the losses are the server's to count, and none
  reaches a process that is going.
- **A start that fails is backed off.** A process that exits before it
  paired with the server, and that nobody killed, did not start (a
  start command that does not run, handlers that do not load): the
  next start waits 1, 2, 4 ... ticks, up to 5 s, as long as `dev`
  waited. Its pairing, which main.zig tells the supervisor
  (`Supervisor.notify_paired`, by the kernel's pid for the
  connection), resets the wait; so does a restart.
- **The server stops its processes as it stops.** At SIGTERM or SIGINT
  a server that started them kills each group and reaps it, then dies
  by the signal (main.zig, `stop_signal_check`). A process stuck in a
  handler's loop would not see its socket close, and `dev` stops a
  server at every rebuild.

## Responsibility boundaries

| Component | Responsibility |
|---|---|
| Connection | Terminates on socket error (3-phase) |
| MessageBus | Re-accepts on reconnect (tick_accept) |
| SidecarClient | Protocol state machine (CALL/RESULT, request_id) |
| SidecarHandlers | Pipeline dispatch, prefetch phase sequencing |
| Server | Binary state, failure page, render fallback, which process to kill, handshake |
| main.zig | Kills the processes the server names (`supervisor.kill_sidecar`); the admin socket (`sidecars-restart`); stops the processes at SIGTERM and SIGINT |
| Sidecar process | READY handshake, handler execution, returns data |
| Hypervisor (the supervisor) | Restarts sidecar after SIGKILL; replaces every process on `sidecars-restart` |

## Single sidecar is acceptable

Superseded. The server runs `App.sidecar_count` sidecar processes (a
build option, `-Dsidecar-count` in this repository; a project's build
takes 1), each with its own channel in `sidecar_channels` (since
7eba93d, 2026-05-12). The processes hold no state, so there is no
routing of state and no distributed transaction: the server stays the
only writer, and one mutation at a time holds across processes
(`decision-mutation-turn.md`). A request goes to the ready process with
the fewest requests; when a process ends, only the requests and
workers it held are affected (above, and
`decision-worker-architecture.md`); the others keep serving. Why one
pipeline serves every process and runtime:
`decision-runtime-topology.md`. More processes add no throughput
(`concurrency-findings.md`).

The hypervisor restart time is the recovery time when every process is
down. Keep it fast (Node.js cold start ~500ms-2s).
