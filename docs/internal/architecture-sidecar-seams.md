# Sidecar Architecture — Responsibility Seams

## One primitive

A sidecar is a compute unit. It runs handler code — pure functions
that take input and return output. The framework sends it work via
CALL/RESULT over a CRC-framed connection. The sidecar doesn't know
or care what triggered the work.

There is no "worker" as a separate primitive. Background work is a
CALL to a sidecar process, same as a request-path handler; the
difference is dispatch policy (server concern). Since protocol 16 a
process says its role in READY, `requests` or `worker`: a worker's run
goes to a worker process, which runs one run at a time and no request,
so that the server can stop exactly that run by killing its process
(`decision-worker-architecture.md`). The operation a worker names, or
its failure operation, is a CALL to a request process like any other
(`submitted_prefetch`, then `handle_render`).

## Architecture

```
HTTP → Server (1 core) → Bus (1 listen socket, N connections)
                           ├── Connection[0] → Sidecar A
                           ├── Connection[1] → Sidecar B
                           └── Connection[2] → Sidecar C
                                    ↓
                                 SQLite
```

## Responsibility seam

| Concern | Owner | Mechanism |
|---|---|---|
| Connection pool | Bus | connections array, accept fills slots |
| Frame delivery | Bus | on_frame_fn(context, connection_index, frame) |
| Close notification | Bus | on_close_fn(context, connection_index, reason) |
| Active routing | Server sets, Bus stores | server calls bus.set_active(index) |
| READY tracking | Server | connections_ready[N] per-connection bools |
| Failover | Server | sidecar_on_close switches active to standby |
| Request timeout | Server | 5s default, terminates connection |
| Process lifecycle | Supervisor | spawn N, reap (waitpid), respawn with backoff |
| Wiring | main.zig | reads server + supervisor state, no cross-refs |

The bus stores active but never decides its value. The server sets
active but never manages connections. main.zig never stores pointers
to either. Clean seams.

## Sidecar slot lifecycle

No cross-component state machine — each component owns its own
state (Connection, Process, pipeline). Callbacks enforce transitions.
invariants() catches violations. See decision-no-cross-component-state-machine.md.

```
  Supervisor spawns process
          ↓
  Process connects to unix socket
          ↓
  Bus accepts → connection[i].state = .connected
          ↓
  Sidecar sends READY → server: connections_ready[i] = true
          ↓
  First ready → server: bus.set_active(i)
          ↓
  Serving requests (CALL/RESULT on active connection)
          ↓
  Crash / timeout / protocol violation
          ↓
  Server: bus.terminate() → connection closes → on_close fires
          ↓
  Server: connections_ready[i] = false, find_next_ready
          ↓
  Sidecar detects closed socket → exits
          ↓
  Supervisor: waitpid reaps → schedules respawn
          ↓
  (cycle repeats)
```

## More than one sidecar process

With -Dsidecar-count=2, two request processes connect, and both are
used, beside the worker processes (`--workers`). Each gives itself an
id and its role in READY; a request goes to the ready request process
with the fewest requests, a worker to an idle worker process, and its
slot names that process: no other runs it
(`decision-worker-architecture.md`, "The server owns which worker runs
where"). When a process ends:

1. Bus connection closes → `sidecar_on_close` fires for its channel.
2. Requests bound to that channel are given up (the client is told);
   a run in a worker process that ended ends `no_answer`, and its
   failure operation is submitted. Nothing is run again.
3. The next request goes to the process that is left: no failure
   page.
4. Supervisor reaps the dead process and respawns it; the new process
   sends READY with a new id and takes its share.

## Key implementation files

| File | Role |
|---|---|
| framework/message_bus.zig | Multi-connection bus, active routing, pool |
| framework/server.zig | READY tracking, failover, timeout enforcement |
| supervisor.zig | N processes, spawn/reap/respawn |
| sidecar.zig | SidecarClientType(Bus) — protocol state machine |
| sidecar_handlers.zig | SidecarHandlersType(Storage, Bus) |
| app.zig | Composition root, sidecar_enabled + sidecar_count |
| main.zig | Wiring, CLI (-- separator), supervisor lifecycle |
| sim_io.zig | SimIO (shared by sim.zig + sim_sidecar.zig) |
| sim_sidecar.zig | 11 sim tests, TestHarness |

## Related decisions

- [Sidecar is the compute primitive](decision-sidecar-primitive.md) (memory)
- [Supervisor architecture](decision-supervisor.md) (memory)
- [Handler timeout contract](decision-handler-timeout-contract.md)
- [No cross-component state machine](decision-no-cross-component-state-machine.md)
