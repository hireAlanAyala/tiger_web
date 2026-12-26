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

A frame on a process's control socket after its READY, a request
process's or a worker process's, is a violation whatever it holds
(`Server.sidecar_on_frame`): a process answers in shared memory and
says nothing more on its socket. A RESULT read there would be taken
for the answer to a CALL still out in its slot to that process, which
may yet answer it there; its request would go on to a second trip on
that slot, or be refused with its slot held while the CALL was out
(an assertion of the server's, 2026-12-25). The connection is ended
and the process killed; its requests get the failure page, nothing
applied, and a slot whose CALL it had not finished (`done`, rule H)
is held until it is reaped.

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

As built, the number in READY is a 64-bit id, not a pid: the one the
supervisor started the process with (`TIGERWEB_PROCESS`, protocol 22),
or, for a sidecar someone else runs, one it drew. The server tells its
processes apart by it and asks a kill by it; no pid is ever a kill
target (below, "Killing a sidecar: only its parent signals it").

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

Superseded on 2026-12-23 by "Killing a sidecar: only its parent
signals it", below: the pid read at accept could be another process's
by the time it was signalled. Kept for what it decided that stands
(the server decides, main kills; who is not killed; workers).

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

## Killing a sidecar: only its parent signals it (2026-12-23)

Worker gap 3 (PR #19's third gap): the kill could reach a reused pid.
The pid read at accept is the pid of the process that connected
(`node`, which the supervisor's child `sh`/`npx` started), not a child
of the server's: nothing kept its number. Once it exited and its parent
reaped it, the next process anyone started could have it, and the kill
went to that process, or, through `getpgid`, to a healthy group. The
supervisor could also signal a group after reaping its leader, whose
number was free too.

The primitive that is correct on every POSIX system is a parent's
unreaped child: until the parent waits for it, neither its pid nor the
number of the group it leads can be anyone else's. (pidfd is not it: a
race-free pidfd from a socket needs Linux 6.5, a group signal through
one 6.9, and macOS has neither.) So:

- **The supervisor issues the identity.** Each process it starts gets a
  random non-zero u64 in its environment (`TIGERWEB_PROCESS`), which the
  SDK says as READY's `process`. Random, so that a process that is not
  that child's cannot know it; distinct from every id the supervisor's
  places hold.
- **The server asks a kill by that id** (`sidecar_kills: ?u64`), and
  names no pid. main.zig carries it out: `Supervisor.kill_process(id)`
  finds the process last started with it, and while its child is not
  reaped kills its group; one reaped already signals nothing.
- **The reap keeps the group pinned.** The supervisor looks at an exit
  without reaping it (waitid with `WNOWAIT`), kills the group while the
  zombie still holds its number, then reaps. A member that outlives its
  leader is killed with it, so no group runs on that no one can signal
  with certainty. `kill_group` only in `.running`. SIGCHLD is set to its
  default before the first child (`OS.children_wait_ensure`): a child
  of a parent that ignores it is reaped by the kernel, and nothing pins
  it.
- **The kernel attests who pairs.** An id in the environment is a
  claim, inherited by everything the process starts. At accept the
  bus reads the peer's process group (the pid `SO_PEERCRED` or
  `LOCAL_PEERPID` gives, then `getpgid`: `IO.peer_group`); main.zig
  tells the server each process the supervisor starts and reaps (its
  id, role and group: `Server.Processes.supervised_started`,
  `supervised_reaped`, from `supervision.zig`, before the server runs
  again). A READY pairs only if its id is one of those, in its role, and
  the connection's peer group is that process's group
  (`sidecar_ready_attested`). That has no race in the unsafe direction:
  the group's number is the process's own while the server holds it, so
  a stale or reused peer pid names another group, and is refused. It
  replaces `sidecar_worker_unkillable` and keeps its meaning: a worker
  process is paired only if a kill of it would reach it (I7, I8).
- **One owner in every mode.** `tiger-web dev` runs the server
  supervised (above). A server that started none (`--sidecar` without
  `--`) pairs a request process unchecked, kills none (whoever runs it
  ends it), and pairs no worker process.

The limits, stated: a process that leaves its group after it paired
(`setsid`, a start hook that daemonizes) is not reached by the kill. One
that left before the server accepted its connection, or that runs in
another pid namespace (`docker run`), is refused; one that leaves
between the accept and its READY is read in the group it left, and is
not reached either. Containers do not work this way: a sidecar runs as
the server's child, in its pid namespace.

Held by the sidecar simulation, which runs the real supervisor against
a simulated OS that gives a freed pid to the next process at once
(`sim_os.zig`, `sim_sidecar_harness.zig`), and by `supervisor_fuzz.zig`:
no signal reaches a group whose leader is not the supervisor's unreaped
child, nor a process outside that instance; each kill asked is one
signal or, for a process reaped, none; no worker slot is freed while a
process of its instance runs; no process pairs outside its group; no
member outlives its leader's reap.

## A started process dies with the server: its guard (2026-12-24)

The server has no shutdown procedure: it is killed, and after a SIGKILL
nothing of it runs. `PR_SET_PDEATHSIG` on the forked child was how a
started process noticed: it reached that child only. What the child
started in its group (`sh -c 'sleep 3000' &`, npm's tree while it
loads the handlers) lived on, held the server's output open, and the
SDK's connected to whichever server next listened on the socket's path.

Each command now starts under a guard (`OS.spawn`). The guard is the
server's child and leads the group; the command is its child, in that
group. Server and guard share a socket pair, close-on-exec, of which
only the server holds the other end. The kernel closes that end at the
server's death, however it dies, and the guard, waiting on it and on
the command at once (a pidfd and `poll` on Linux, kqueue on macOS),
kills its whole group. When the command exits first, the guard writes
how it ended on the socket and kills the group the same way; the server
reads that at the reap. Everything above stands unchanged from outside:
the server's child is the group's leader, it signals only that group
while the child is unreaped, and reaps one child per process.

`PR_SET_PDEATHSIG` is gone: beside the guard it would add only that the
command dies when the guard alone is killed by someone else, and the
server's reap kills the group then. The guard runs only async-signal-
safe libc calls after the fork, allocates nothing, logs nothing, and
exits by `_exit` (libc's `exit`, which `posix.exit` is when libc is
linked, would run the server's atexit handlers in a copy of it).

The limit is the one above: a descendant that leaves the group
(`setsid`, `setpgid`) is reached by no kill of the group. The cost: the
guard is a fork that does not exec, so it holds the server's memory as
it was at the fork, copy-on-write, while it lives.

## The process the server reaps is the command, and the one a READY comes from (2026-12-24)

Shared memory a process was given is to be given out again only when
that process is reaped: a closed socket or a kill asked is not a
death, and `kill()` returns when the signal is queued, while a thread
of the process may still run on another processor. `waitpid` proves the
death of the one process waited for, every thread of it. So the
process the server waits for must be the one that maps the region, and
under the guard above it was not: after a SIGKILL of the group the
guard's reap said nothing of the command.

- **The command is the server's child.** The server forks it, it makes
  its group and leads it, and it executes the command itself. Its reap
  reads the command's own status; only an exec that failed writes on
  the link (execvp's errno), and that report is how it ended even when
  a kill of the group lands between the write and its `_exit`.
- **The watcher is the server's second child, beside it.** It does the
  guard's work: it joins the command's group, waits on its end of the
  link and on the command (a pidfd the server opened while the command
  was its unreaped child, so it is the command's; kqueue on macOS), and
  kills the group at either. It is not the command's child: a child of
  the command is reparented, at the command's exit, to the namespace's
  reaper, which is the server itself when it is PID 1 (the template's
  Dockerfile, a pod), and the server, which waits only for what it
  forked, left one zombie for every restart of a process. The server
  reaps the watcher with the command, killed by its pid first, so the
  wait is bounded. A watcher that ends alone (the OOM killer picks a
  fork of the server) is seen, as the server's child, and its group is
  killed: no command runs unwatched.
- **No command executes before its watcher watches.** It waits, before
  its exec, for a byte the watcher writes on a pipe once it is in the
  group and armed. A server that dies before it forks the watcher, or a
  watcher that cannot join, leaves the pipe closed with no byte: the
  command exits before its exec.
- **A READY is paired only from that child** (contract clause P9,
  `Server.Processes.sidecar_ready_child`): the peer's pid, as the
  kernel recorded it at the connect, must be the pid `fork` returned,
  which no one else can have while the child is not reaped. A wrapper
  (`sh -c` without `exec`, which dash forks for; `npx`) would map the
  region from a process below the child, and run on when the child is
  reaped. It is a fixed property of the launch line, so the server
  stops at the first such READY and says the line to use (`Server.stop`;
  main.zig kills the sidecars it started and exits 1): a supervisor's
  restart loop would serve nothing for ever. Not caught: a process that
  forks after it connected and leaves the mapping to its child (a wrong
  adapter; Linux reports the connector, macOS the last user of the
  socket).
- **Shared memory is given back at the reap.** A request slot whose
  CALL was out to a process that closed, or whose kill was asked, and a
  worker's entry whose run ended with its process, is held until the
  supervisor reaps that process (`ShmBus.process_gone`,
  `WorkerDispatch.end_lost`, `supervised_reaped`); closed and reaped
  come in either order, and nothing a gone process writes is read. Every
  close asks the process's kill: a process that closed its socket and
  runs on would hold its slots with no bound, and the kill bounds that by
  a SIGKILL and the reap. The slot of a RESULT that broke the protocol is
  held so too: the read gave it back before the answer was judged, and
  the process that wrote it may write it again.
- **A server that supervises nothing sees no reap.** A request slot
  whose process ended with its CALL out is quarantined for the
  server's life, logged once; when every slot is, the server stops.
- **The kill reaches the command by its pid too.** A group's leader may
  move itself to another group of its session (`setpgid`; only `setsid`
  is refused it), and the kill of its old group would miss it, and
  `shutdown`'s wait would hang. Both numbers are the command's while it
  is not reaped.

The cost: two pids for each process, one more `waitid` for each at each
tick. The limit: a process the command started that outlives it is
reparented to the namespace's reaper, and, the server being PID 1, its
zombie is not reaped (a start line that execs the handlers' process
starts none). A descendant that leaves the group is reached by no kill
of it, as above.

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
  (`Supervisor.notify_paired`, by the id it paired with), resets the
  wait; so does a restart.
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
| Server | Binary state, failure page, render fallback, which process to kill (by id), who may pair (`sidecar_ready_attested`), handshake |
| main.zig | Tells the server of each process started and reaped, kills the processes the server names (`Supervisor.kill_process`, `supervision.zig`); the admin socket (`sidecars-restart`); stops the processes at SIGTERM and SIGINT |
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
