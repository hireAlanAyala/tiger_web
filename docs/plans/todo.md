# Backlog, in detail

**What is open and in which order: `roadmap.md`.** This page is the detail behind
many of its lines, and a store of small things found on the way.

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** An item below about its requests or events
is history.

**Fuzzing: keep the input that found a real fault.** Not begun; the steps are
in `our-own-practice.md`, "Inputs worth keeping" (owner, 2026-12-30).

## Mission critical

Defects that lose or misdirect a developer's code without a word. Fixed
before anyone outside is handed the framework.

- [x] **An answer can be changed on its way to the server, and the wrong value
  saved** (2026-12-30; made to happen on purpose, never seen outside a test).
  The way that was ours is closed: a handler given up on reaches nothing, on the
  core every adapter uses. The other, a native library in the application's own
  process that writes through a bad pointer, stays, and nobody is told; the owner
  accepted it: `adapter-kit.md`, "A known hole".
- [x] **The TypeScript adapter runs a phase by a fixed function name in
  one file per operation, not the function its annotation is above**
  (found in the syntax audit, 2026-12-13; read from the code, not yet
  reproduced in a test). The scanner records an annotation's phase,
  operation and file, not the function under it. `codegen.ts` keeps the
  first file it sees for an operation and imports it whole, and the
  sidecar calls `mod.route`, `mod.prefetch`, `mod.handle`, `mod.render`
  (`dispatch.ts`). What that does:
  - `// [handle] .save_item` above a function named anything but
    `handle`: the build passes, the handle never runs (`if (mod?.handle)`),
    its writes are never made, and the request is answered as if it had
    no handle.
  - Two operations in one file: both are given the same module, so the
    second runs the first's `route`, `handle` and `render`.
  - One operation's phases in two files: only the first file is
    imported; the phases in the other are absent.
  The owner's verdict on the syntax (`syntax-audit.md`, piece 1): a
  function's name is not checked against its phase, phases may be in
  any file, and a skipped phase is still written. So the fix is not a
  check on names. The scanner records the function each annotation is
  above (its name, its file), the generated table imports exactly that
  function for that phase of that operation, and a phase is absent only
  when its annotation has no function under it. The build refuses an
  annotation whose function it cannot name or that is not exported, and
  two functions annotated as the same phase of one operation. Tests end
  to end: a handle under another name makes its writes; two operations
  in one file each run their own phases; phases in two files all run.
  This binding, an annotation to a callable, is the first adapter
  primitive every language needs (`multi-language-adapters.md`). (This
  item said the Zig side already bound by the scanner's table. It did
  not: the scanner wrote one module per operation, the file of its
  `[handle]`, and the framework called `route`, `prefetch`, `handle`
  and `render` by those names in it.)
  **Done** (2026-12-17, branch `fix-phase-binding`). The owner, on the
  three gaps a first round left (one binding read many times, a table
  that was not exact, Zig not bound at all): "Do it in the most
  fundamentally correct way." The lost write was reproduced first
  (`packages/ts/test/binding_test.ts`: 0 writes, no page). Now:
  - **One binding per annotation, found once.** The scanner's one walk
    over a file reads the declaration under each annotation
    (`declaration_parse`, `src/annotation_binding.zig`): the function's
    name, and where its header and its body are in the file. Every
    check of a phase's code reads those, so none reads from a line on
    its own (an expression-bodied arrow, an overload or `= other;` gave
    a check the next function's body). The manifest carries the name
    (`"function"`). Which phases each kind of operation has is one
    table, `phase_need`.
  - **Stricter source rules**, shown to the owner and in: under an
    annotation come only its directives and then its function, and any
    other comment there is refused (Zig's `///` too); an arrow whose
    body is an expression ends with `;`; a phase function takes no type
    parameters; only a request's `[handle]` may be written with no
    function under it; `[worker]` is TypeScript only, as `[cron]` was.
  - **The TypeScript table is exact.** `phases` holds, for every
    operation, exactly the keys its kind has (`phasesRequired`), a
    skipped handle as `handle: null`, and no table keyed by operation
    has a prototype. The sidecar checks the whole registry once when it
    loads (`registryCheck`); a CALL for an operation with no entry
    fails, where it answered `ok` with an empty page; and a load error
    says whether the generated file is missing, a handler file is gone,
    or a function is no longer exported.
  - **Zig is bound per function.** The scanner writes `handlers` into
    the project file: for each native operation its four phases, each
    the function under its annotation, from any file and under any
    name, a skipped `[handle]` as `null`. The framework reads the
    prefetch type and the Context from the bound functions' signatures
    (`handler.PrefetchType`, `handler.ContextType`), not from fixed
    names. Two operations may share a Zig file (the scanner's stopgap
    that refused that is gone), one operation's phases may be in
    several, and a skipped Zig `[handle]` answers `ok` and writes
    nothing. A hand-written `project.zig` names `handlers`, not
    `handler_imports`.
  - **Fuzz hooks by table** (the owner: "A table in fuzz_messages.zig").
    `fuzz_hooks` in `examples/ecommerce-zig/fuzz_messages.zig` names
    each native operation's message generator (`gen`) and, when its
    body is a struct, its `input_valid`. `src/fuzz.zig` refuses at
    compile time a native operation without an entry, and an entry
    that is no native operation's.
  Tests: `packages/ts/test/binding_test.ts`,
  `src/project_tests_binding.zig`, `src/annotation_binding_test.zig`,
  `src/dte/handler_dispatch_test.zig` (over
  `src/dte/testdata/binding/`).

- [x] **A stale generated table of the same shape is not noticed**
  (found in review of the binding, 2026-12-17). READY carries a
  checksum of the operations' names and numbers only
  (`registryChecksum(OperationValues)`), so a sidecar whose
  `handlers.generated.ts` is from another build of the same operations
  (phases, prefetch keys or routes changed since) is accepted by the
  server it was not built with. Planned as its own PR: a digest of the
  manifest (the first 16 bytes of its SHA-256), written by the scanner
  into `project.generated.zig` and by codegen into
  `handlers.generated.ts`, sent in READY and compared by the server and
  by replay; protocol 14 to 15, READY 31 to 47 bytes.
  **Done** (2026-12-17, branch `stale-table-check`, PR 18). Now:
  - **The build's digest.** The scanner computes it once, over both
    files it writes: the first 16 bytes of the SHA-256 of the project
    file's text and the manifest's, each framed by its length
    (`build_digest`, `src/annotation_scanner.zig`). It writes the
    digest into both, `build_digest` at the end of
    `project.generated.zig` and in `manifest.json`, and writes the two
    together or not at all (`--project-zig` and `--manifest` are given
    together). Codegen copies it from the manifest into
    `handlers.generated.ts` (`buildDigest`) and hashes nothing.
  - **Stated in READY, compared by the server.** Protocol 15, READY 47
    bytes, the digest last. The server refuses a sidecar of another
    build, after the registry check, and logs both digests. The sidecar
    refuses at load a generated module without a digest.
  - A server left running across `kissly build` refuses the next
    sidecar it starts until it is restarted with the new build. In
    `kissly dev` a manifest-only change changes the project file too,
    so the server is recompiled.
  Where it differs from the plan above: the digest covers the project
  file as well as the manifest, since the queries the server runs itself
  and the registry are only in the project file. The registry checksum
  stays in READY (replay needs the registry without the build). Replay
  does not compare the digest, and failure records do not carry it: a
  recorded CALL is given to the handlers as they are now; records of
  protocol 14 are refused as another protocol version.
  Tests: `packages/ts/test/{round_trip,replay,sidecar_limits,binding}_test.ts`,
  `src/annotation_scanner_test.zig` (the digest's vectors, the project
  file's tail as `zig fmt` writes it, a renamed function changing the
  manifest and not the project text), `src/dte/protocol.zig`
  (READY round trip), `src/replay_command.zig` (a protocol 14 record
  refused), `src/sim_sidecar_lifecycle.zig` (READY of another build
  refused, nothing applied), `src/project_tests_build_digest.zig` (a
  scaffolded project's server refuses an older table of the same
  operations and pairs with the new one).

- [x] **`zig build test-sidecar` did not compile on `main`** (found
  2026-12-22). Two tests gave `.raw` the address of a value that was
  already a pointer; both came with the worker change (`49b399e`).
  `gates.sh` runs this gate and failed on it; CI does not, so pull
  requests passed. **Done** (`d14345f`). Behind the compile error two
  tests of that change had never run and both were wrong: one misused
  a helper, the other expected a submitted operation's handle ahead of
  a due cron, against `decision-mutation-turn.md`. No production code
  changed.
- [x] **CI does not run `test-sidecar`**, which is how the above
  stayed on `main` for five days. **Done**: `ci -- test` runs it.

~~**A worker's result does not run an ordinary operation.**~~ **Done**
(2026-12-17, sidecar protocol 16): a worker is one function and names
the operation that takes its result; a run that fails runs the
worker's failure operation; nothing is run again. For users:
`docs/guide/workers.md`; as built and what differs from the plan:
`docs/internal/decision-worker-api.md`. Owner, 2026-12-13: "a major problem
and a miss. If we do anything we should fix this next. But not yet."
Before it, a worker owned a `[handle]` of its own name that was given
the outcome and could not prefetch. The shape the owner approved: a worker is one function, and it names the ordinary
operation that takes its result (`operation.payment_charged(id,
data)`), chosen by its code; the call is a record the server takes when
the worker ends and submits once, as a handle's `worker.name(...)` is
today. Ruled: no automatic retries, the re-run after a process death
goes too; every worker names the operation a failed run runs
(`// failed .operation`, required, no opting out). It reverses parts of
`decision-worker-api.md`. Detail and what was recovered of the original
design: `syntax-audit.md`, piece 3, "Workers and crons".

~~**Two gaps PR #19 left in workers.**~~ **Done** (2026-12-23,
sidecar protocol 21, log format 5; `worker-gaps` design, PR B): a
failure operation whose request process died under it was not sent
again, and one that did not commit ended its dispatch dead, so the
application never learned of the failure; and `operation_failed` did
not carry what the run named. Now each run's end is in the log (entry
5); a lost operation is sent again (twice at most); a refused failure
operation is held until other code pairs or a restart; the failure
body carries `named`; and nothing worker-related commits without its
entry. `docs/internal/lifecycles.md`. The third gap (a kill that can
reach a reused pid) is closed by PR C: the supervisor issues each
process its id, the server pairs a process only if the kernel puts it
in that process's group and asks a kill by the id, and only the
supervisor signals, the group of a child it has not reaped
(`decision-sidecar-fault-model.md`, "Killing a sidecar: only its parent
signals it").

## The plans

1. **Simulation testing** — Phase 1 DONE, Phase 2-3 pending
   Phase 1 (done): sim.zig 220 tests, SimIO fault injection, PRNG-seeded
   deterministic replay. sim_sidecar.zig: 11 sidecar + 4 concurrent tests.
   Phase 2 (`[sim:*]` annotations): not built, `kissly check` took its place — `docs/internal/decision-correctness-tools.md`
   Phase 3 (the same in TypeScript): as phase 2.

2. **Worker system** — DONE (2026-12-05)
   A worker runs end to end through the SDK, the real sidecar and a
   restart (`zig build test-project`, "example shop"). The plan
   (`worker-sdk.md`) is closed. For users: `docs/guide/workers.md`.
   API: `docs/internal/decision-worker-api.md`. Mechanism:
   `docs/internal/decision-worker-architecture.md`. What a start checks:
   `docs/internal/decision-wal-dispatch-crash.md`.

   **Left open when the plan was closed:**
   - [x] **Completion render over SSE.** Settled by live updates
     (2026-12-11, `docs/internal/decision-live-updates.md`): a
     completion's render pushes nothing; a live page that read the
     table its writes touched is sent again.
   - [x] **A completion's render is required and never run.** Done
     (2026-12-11): a worker is `[worker]` + `[handle]`. The build
     refuses a `[render]` on one (`phases_check`,
     `annotation_binding.zig`), the sidecar a phases table that gives a
     worker one (`registryCheck`, `dispatch.ts`), and the server a
     completion's or a cron's answer that carries a page (a violation,
     `page_refused`).
   - ~~**Dispatch from native Zig handlers.**~~ **Done** (2026-12-05):
     `worker.<name>(id, body)` in a Zig `handle`, the same log entry,
     transaction, refusals and recovery as a dispatch from the sidecar
     (`decision-worker-api.md`, section 11). Not done: the reference
     shop does not use it (it is served without a sidecar, and a
     worker runs in one).
   - [ ] **A worker's named or failure operation in Zig.** Not
     possible today: the server sends a submitted operation's
     `prefetch` to a sidecar (`submitted_prefetch`) and its `handle`
     after it. Needs a native road for a submitted operation. Until
     then lifecycle parity is dispatch only. (Was "a completion
     handler in Zig"; completion handlers are gone since 2026-12-17.)
   - **Sixteen dispatches of one worker waiting at once**
     (`worker_places_max`; of all workers together until 2026-12-27).
     The request that asks for the seventeenth gets the failure page
     (nothing was changed, try again). Since 2026-12-17 a dispatch
     with no idle worker process waits here too, so busy processes
     fill it sooner. Reasoned, not measured: measure with the example
     under load.
   - ~~**A worker the server gave up on can still write into its slot**
     in the window between its check and its write.~~ **Done**
     (2026-12-17): a slot whose run ended at its deadline is
     `stopping` and is given to no other run until its process answers,
     closes, or is killed (`decision-worker-architecture.md`).
   - [x] **A sidecar's route result may name a worker** (found
     2026-12-10, while refusing one that names a cron). Two-trip
     routing (`parse_route_result`, `sidecar_answer.zig`) refuses the
     root and a cron, not a worker's operation; the SDK never names one,
     but the server does not check it. The request would run a
     completion handler with no worker behind it. Fixed (2026-12-10):
     refused as a protocol violation, with a warning naming the
     operation; the SDK refuses at load a route table that names a
     worker, as one that names a cron (`registryCheck`, `dispatch.ts`).
     Held by a simulation test (`sim_sidecar_round_trips.zig`), the
     SDK's limits test and the sidecar answer fuzzer's oracle.
   - ~~**The scanner proves a completion handler tests each value of
     `ctx.outcome`**~~ Gone (2026-12-17) with completion handlers and
     `ctx.outcome`: a failure operation is given `ended` in its data
     and nothing checks how it reads it. It proved each value
     (`"returned"`, `"failed"`, `"no_answer"`) was tested, not that the
     handler did the right thing for each. A value counts only where
     it is tested: `case "x":`, or a comparison with `===`, `==`, `!==`
     or `!=`, the literal on either side, in either quote. A status
     returned as `"failed"`, a SQL string or a comment does not count
     (fixed 2026-12-12; `body_tests_string`).
   - [x] **A worker past its timeout is not told** (found 2026-12-10,
     when a worker got its own timeout, `// timeout 2m`). The server
     stops waiting and runs the completion handler, but the sidecar is
     not told: the worker function keeps running, calling its service
     and holding memory and connections in the process, until it ends
     on its own; what it then sends is refused. A worker past its time
     is often one waiting on a service that has gone down, so these
     pile up exactly when things are already going wrong. Needs a way
     to tell the process (an abort signal handed to the worker, e.g.
     `ctx.signal`), in the protocol and the SDK. Done (2026-12-17): at
     the deadline the server withdraws the slot, the worker process
     aborts `ctx.signal`, and a process that has not answered within
     `worker_stop_grace_ms` (5 seconds) is killed with its process
     group (`docs/guide/workers.md`, "The worker's own rules").
   - [x] **A completion handler cannot tell a worker that threw from
     one that ran out of time** (found 2026-12-11, in the example's
     `charge_payment.ts`). Done (2026-12-12): `ctx.worker_failed` is
     replaced by `ctx.outcome` (`"returned"`, `"failed"`,
     `"no_answer"`), the build requires a worker's handler to name all
     three, and `ctx.body` throws unless the worker returned
     (`decision-worker-api.md`, sections 6 and 7).
   - [ ] **An operation a worker submits cannot tell which dispatch it
     is for when two were sent for one id** (recorded 2026-12-12 of
     completions; still so 2026-12-17). A handle can dispatch the same
     worker twice for one id (or two handles can), and the named or
     failure operation is given the id and the data: it cannot tell
     which of the two runs submitted it, nor whether the other has
     ended, unless the worker puts that in its data. Not designed.
   - [x] **One worker can take every worker process** (found
     2026-12-10 of places; reworded 2026-12-17; built 2026-12-27: each
     worker has its own places and leaves processes to the others, `decision-worker-architecture.md`). The worker
     processes (4 by default then, `--workers`) were shared, and a worker with a long
     timeout calling a service that has gone down can hold all of them
     for its whole timeout (up to 10 minutes, then the grace before the
     kill; a run is no longer run again). Until one ends, no other
     worker runs; dispatches wait in the 16 places, and once those are
     full every handle that dispatches one is refused. A cap per worker
     on the processes it may hold would keep the others running.
   - [x] **A dispatch made while the log is off is recorded nowhere**
     (found 2026-12-11). It ran, but was lost with no record if the
     server stopped before its completion committed, though the client
     had been told the request succeeded; and a server with no log at
     all committed a dispatching mutation whose worker never ran.
     Fixed (2026-12-11): a handle of either runtime that dispatches
     while the server has no working log is refused whole
     (`dispatches_have_log`, `CancelOutcome.no_log`): a request gets
     the failure page (asking again will not help), a completion's
     dispatch ends dead, a cron's run ends as a refusal for room. The
     `wal_op_before > 0` conditions are assertions.
     `decision-wal-dispatch-crash.md`, "When the log cannot be written".
   - [x] **A handler's SQL could read or write the log's row**
     (`framework_log`). Fixed (2026-12-11): SQLite's authorizer
     (`authorize` in `storage.zig`) denies a handler's SQL any action on
     a name beginning with `framework_`, and ATTACH, DETACH and every
     PRAGMA; a migration has its own; the scanner stops
     at SQL literals that name the prefix.
   - [ ] **Refuse a handler's SQL a `framework_` name: indirect paths
     left open.** (1) `ALTER TABLE x RENAME TO framework_y`: closed
     (2026-12-25). A migration's reserved names are counted before and
     after it, and a handler's SQL may run no ALTER. (2) A Zig handler's SQL that names
     the prefix and gets past the scanner (built outside it) stops the
     server at its prepare's assertion, as any native SQL that does not
     prepare, instead of failing the request. (3) Other PRAGMAs a
     handler's write may run (`journal_mode`, `synchronous`): closed
     (2026-12-25). The authorizer refuses every PRAGMA but the
     framework's own.
   - **A plain mutation lost from the log leaves no trace.** Only
     worker transactions write the marker (owner's decision: no cost on
     every mutation).
   - **The recovery fuzzer does not generate divergent histories** (a
     restored database beside a newer log that disagree at the marker).
     One unit test covers the refusal.
   - **A copy put back beside a file of another history can run a
     worker for a transaction the database does not hold.** Modelled
     2026-12-05 (`restore-divergence-model.py`; findings and a
     candidate, a row and an entry per start, in
     `decision-wal-dispatch-crash.md`, "Investigated: backups"). The
     guide says how to copy and put back. Owner to decide on the
     candidate; nothing built.
   - Not planned (owner, 2026-04-09): fire-and-forget workers. Crons
     dispatch workers instead (built 2026-12-10, item 22 below).
   - TIGER_STYLE naming pass: `slot_idx` → `slot_index`, `shm_fd` →
     `shm_file_descriptor`, `buf` → `buffer`, `len` → `length` throughout
     worker files. Comment punctuation (capital, period).
   - Consolidate RESULT-frame builder across test files (3 copies).
   - Protocol spec: `docs/internal/sidecar-protocol.md`.
   - SHM discovery: slot_count + frame_max in RegionHeader.
   - prefetchKeyMap codegen (no runtime fn.toString() hack).
   - Decision doc: `docs/internal/decision-worker-query-transport.md`.

22. **Crons** — DONE (2026-12-10)
   An operation the server runs on a schedule (`// [cron] .name`,
   `// every 1m`): a prefetch the server runs, a handle in the sidecar,
   committed and logged as a mutation. For users: `docs/guide/cron.md`.
   Design and why: `docs/internal/decision-cron.md`. The plan
   (`docs/plans/cron.md`) is deleted.

   **Left open:**
   - [ ] **Crons in native Zig handlers.** The build refuses a `[cron]`
     in a Zig file. Needs the server to run a native handle with no
     request; then the state-machine fuzzer (`src/fuzz.zig`, the Zig
     shop) can run crons as it runs any operation, which the old plan
     asked for.
   - [ ] **Per-cron statistics for the developer**: when each last ran,
     how late, how many failures in a row. Only logged today.
   - [x] **A cron's writes do not reach open pages.** Done with live
     updates (2026-12-11): a run's writes commit like any other, and a
     live page that read a table they wrote is sent again.
   - [x] **`Date.now()` in a cron is not refused.** It reads a clock the
     run's log entry does not hold; `ctx.now` is the run's time. The
     same holds for every handler: one check for all. Done 2026-12-12:
     the build refuses it in a cron's prefetch and handle as in every
     handler's (`nondeterminism_check`).
   - [ ] **A run does what one handle may** (21 writes, 4 dispatches).
     A cron with more due takes it in later runs; a run larger than
     that is not possible.

3. **Session as writes** — SUPERSEDED (2026-12-11)
   The session is the signed cookie, a visitor and a user; a handle
   answers `session` to sign in or out, and there is no sessions table
   (`docs/internal/decision-sessions.md`).

4. **SimSidecar sim tests** — DONE
   11 sim tests + 4 concurrent dispatch tests in sim_sidecar.zig.
   Throughput benchmark: 2x scaling with 2 slots (32→16 ticks/req).

5. **Non-blocking sidecar frame IO** — DONE (message bus)

6. **Concurrent pipeline (Stage 3)** — DONE
   PipelineSlot, per-slot handlers, handle_lock, round-robin dispatch.
   SM pure services (no handlers, no per-request state). Per-slot tracer.
   All connections active (no standby concept). Tested + benchmarked.

12. **Tracer port (TB pattern)** — DONE
   Copied TB's trace.zig + surgical edits. Time vtable (TimeSim/TimeOS),
   7 boundary events, EventTracing (concurrent stacks), EventTiming
   (aggregate by work type), EventMetric (gauge/count). Chrome Tracing
   JSON output. Server owns tracer (not SM). cancel_slot for concurrent
   pipeline. constants.zig as single source of truth. Old tracer deleted.
   4 boundary events defined but not yet instrumented (matches TB pattern).

7. **Sidecar transport optimization** — `docs/plans/sidecar-shm-transport.md`
   Committed: Phase 3 (typed schemas), Phase 1 (RT reduction),
   Phase 1b (server-side prefetch — thin sidecar).
   Future (measure-driven): request batching, QUERY batching, shm.

8. **Batch SQLite transactions per tick** — DEFERRED
   begin_batch before first .handle in a tick, commit_batch after
   last. All writes in one tick share one SQLite transaction.
   Reduces fsyncs from N to 1 under concurrent dispatch.
   Currently each .handle does its own begin/commit_batch.

9. **Adapter lifecycle flags** — DEFERRED
   READY handshake flags byte for runtime-specific kill semantics
   (process group kill for npx/poetry). See decision doc:
   `docs/internal/decision-sidecar-lifecycle.md`.
   Defer until a second adapter is added (Rust: owner, 2026-12-05;
   the Python adapter was dropped).

10. **E2e test handler failures**: gone. The test it named
   (`examples/ecommerce-ts/test.ts`) is not there any more, and the shop's own
   tests took its place.

11. **Supervisor integration test** — real spawn/waitpid/restart cycle
   The supervisor state machine (backoff, restart) is unit tested, but
   the real spawn → waitpid → restart path is never exercised. This
   gap hid two bugs:
   - `collect_sidecar_argv` returned a slice into a stack-local buffer
     (use-after-return — the supervisor read garbage argv on respawn)
   - `page_allocator` used for `Child.spawn` dupeZ wasted 4KB per
     small string, causing OOM on the second sidecar process
   Neither bug was caught by sim tests because sim mocks the spawn.
   Fix: integration test that spawns a real trivial binary (e.g.
   `sleep 0.1`), verifies the supervisor detects exit via waitpid,
   and respawns with correct argv. Not a sim test — real processes.

12. **Runtime trace toggle** — DONE
   `kissly start --trace --trace-max=50mb` for startup tracing.
   `kissly trace --max=50mb :3000` for runtime toggle via admin socket.
   Bounded, auto-named, size limit enforced, RunState struct (no globals).
   Budget assertions in benchmark (smoke mode, ~10x actual values).

13. **Delete legacy storage methods**: done. None of them is in
   `src/dte/storage.zig`.

14. **Event-driven resume_suspended** — optimization
   resume_suspended is called unconditionally every tick. TB calls
   resume_receive only when a resource frees (journal slot, repair slot).
   We should call resume_suspended only when a pipeline slot frees
   (from pipeline_reset) instead of every tick. At 128 connections
   with 0-2 suspended, the scan is trivial — defer until connection
   count grows.

15. **MessagePool for >128 connection scaling** — future
   Each connection embeds 270KB (8KB recv + 256KB send). 512
   connections = 135MB, exceeding L3 cache. TB's message_pool.zig
   (343 lines, isolated from consensus) provides shared buffer pools.
   Copy via `cp` when >128 connections is needed. Connections would
   hold pool buffer pointers instead of embedded arrays.

16. **Extract admin socket from main.zig** — DONE (2026-12-23)
   The second command, `sidecars-restart` (`kissly dev`'s reload),
   came with worker gaps PR D: `src/dte/admin.zig`.

21. **build.zig: extract per-artifact builder functions** — DONE / promoted
   Done as a prerequisite of the per-operation dispatch work
   (`docs/internal/decision-runtime-topology.md`).

17. **Cut v0.1.0 release** — prepared, the owner says when
   What a person types, how a release is made and by what steps:
   `docs/internal/decision-install.md`. Nothing is public yet: no tag, no
   branch `release`, no address. What the job had been until 2026-12-29
   could not have run: it asked for a build option that is not there, for a
   Windows build, and for a release before the first.

   Not made, though `decision-changelog-format.md` names it: the second tag,
   `framework-{sha}`. The release's own tag names the commit.

   Later, if there is somebody for it: a package on npm (`npx kissly new`),
   which needs an account.

18. **One name: `kissly`** — ✅ done 2026-12-05
   (`docs/internal/decision-project-compile.md`). The CLI is `kissly`,
   the config file `.framework`, the generated directory `framework/`.
   Not done as first planned: the CLI was not folded into
   `src/main.zig`. Every project now compiles its own server, and the
   CLI carries the source that server is built from, so it stays a
   program of its own. It passes `start`, `trace`, `schema` and
   `benchmark` on to the server the project built, which gives the
   user the one command the item asked for.

19. **Fuzz coverage for dormant multiversion code** — drift prevention
   `multiversion.zig` is ~2200 lines cp'd from TB. `parse_elf` is
   exercised by `release.zig`'s `publish()`. The other ~80% (Mach-O
   parser, PE parser, `MultiversionOS` poll loop) has no test path in
   kissly; it's executable-but-unfuzzed and will silently rot
   against future TB cps.

   **Plan:** register `parse_macho` + `parse_pe` as fuzzers in
   `src/fuzz_tests.zig` against TB's fixture binaries (TB has these
   in their test suite — find and cp). Add to `src/fuzzers.zig` and
   `src/scripts/cfo.zig` `Fuzzer` enum + weights table per
   `feedback_verify_compensating_layers_run`.

   **Trigger:** before Phase 2 (input log) lands — input log will
   stamp `Release` and read multiversion fields, so the parsers
   become load-bearing. Without fuzz coverage they'll fail under
   real upgrade traffic.

   **Estimated:** 1-2 days (locate TB fixtures + wire the fuzzers).

20. **Sim primitive for framework users — exercise their handler functions**
   The framework's correctness promise is "TigerBeetle-style sim coverage
   of user handlers." Today, that promise holds for native Zig handlers
   (sim.zig drives full handler `route`/`prefetch`/`handle`/`render`
   under PRNG-driven IO fault injection via `io.inject_post` /
   `io.inject_get`). For TS-sidecar handlers, no equivalent exists —
   `sim_sidecar.zig` is a Zig stub that fabricates RESULT frames
   ("hardcoded responses — tests the framework pipeline, not handler
   logic" per its own header). TS handler bodies never execute under sim.

   **Architectural insight:** determinism doesn't depend on sidecar
   runtime internals. It comes from the framework's tick dispatch
   (deterministic, seeded) treating each sidecar invocation as a pure
   function: `(input, db_view) → (output, write_queue)`. Writes are
   serialized via WAL regardless of sidecar. So V8's GC pauses,
   scheduler interleaving, and JIT timing only affect *speed*, not
   *output determinism* for pure handlers. Real V8 in sim is correct;
   the cost is wall-clock seed throughput, not correctness.

   **Plan:** ship a sim primitive that framework users invoke from
   their own test files to exercise their handler functions through the
   real framework + sidecar (or native) stack.

   Shape (rough — design when concrete):
   ```zig
   // For native Zig handler authors:
   const sim = @import("framework/sim");
   var rig = try sim.Rig.init(.{ .seed = 12345 });
   defer rig.deinit();
   try rig.post("/products", "{...}");
   const resp = try rig.run_until_response(.{ .max_ticks = 500 });
   try expectEqual(resp.status, 200);
   ```
   ```ts
   // For TS handler authors:
   import { Rig } from "kissly/sim";
   const rig = await Rig.init({ seed: 12345 });
   await rig.post("/products", JSON.stringify({...}));
   const resp = await rig.runUntilResponse({ maxTicks: 500 });
   expect(resp.status).toBe(200);
   ```

   The TS rig spawns a real sidecar in-process (or as a subprocess) and
   drives it via the same framework dispatch as production. PRNG-driven
   fault injection is opt-in (`{ faults: { recv: 0.01 } }`).

   Two test categories that result, both deterministic for pure
   handlers:
   - Fast/stub: existing sim_sidecar.zig stub for framework-pipeline
     bugs, thousands of seeds per second.
   - Real-runtime: real V8/native execution, slower per seed, catches
     handler logic bugs and integration mismatches.

   **Trigger:** before promoting framework usability beyond internal
   reference apps. Once users outside the repo write handlers, the
   correctness primitive needs to be available to them. Specifically:
   - Phase 7 cut prep (the v0.1.0 cut should ship with the sim
     primitive available to the first external user)
   - Or: when documenting "TigerBeetle correctness for your handlers"
     becomes a marketing claim, the primitive must exist to back it.

   **Estimated:** 3-5 days. The Zig-side rig is an extraction of
   sim.zig's existing harness; the TS-side rig is new work on top of
   kissly's package. Real-sidecar spawning under sim
   (instead of the stub) is the main new code path.

14. **Delete dead protocol code** — DONE
   Protocol frame functions already deleted in prior session.
   `io.readable()`, async `accept()`, and SimIO/TestIO equivalents
   deleted. Op enums cleaned up across IO, SimIO, TestIO.

---

## Every web application sends email (owner, 2027-01-01)

**"Sending email is an invariant of web apps now."** So Kissly treats it as what
every application has, and not as an extra. Nothing is designed or built for it.

What there is today: a worker sends the mail by calling a mail company, in code
the developer writes. A trial copy sends none. The first official plugin, sign-in
with a mailed code, needs it too, and asks the person for that code in a file.

- [ ] Settle what Kissly owes here, and bring it to the owner: a page of the
  guide, a plugin that others can use, or something of Kissly's own. Whichever it
  is, a mail is sent once, a failed one is seen, and a test shows what was sent.
- [ ] Any new name or syntax is the owner's.

## How long a developer waits (owner, 2027-01-01: "We really need to keep pursuing")

Measured on a rented machine with eight processors of its own, 2027-01-01. In the order of
how often it is met, times how long it is.

| | The wait | When | What may end it |
|---|---|---|---|
| 1 | 14 s at 50 actions, 16 s at 250 | `dev`, a query, a route, a status or an action is added or changed: the server is compiled again | Three ways, being tried: the compiler building only what changed; the framework compiled once for a version, with the project's tables linked in; and only if both fail, a server of `dev`'s own that reads the tables as it starts |
| 2 | 14 s at 50 actions, 34 s at 250, 97 s at 892 | `dev`, any save in a Zig project: all its actions are one program | The same compiler setting; or a program for each group of actions |
| 3 | 7 s at 100 actions, 51 s at 500, 195 s at 1,000 | `check`, nothing changed: every test runs all migrations from the first | Each test starts from a copy of one migrated database |
| 4 | 0.4 s, and 1.4 s at 892 actions | `dev`, any save: the handlers' module is written and their process started again | Write only the changed file; keep a process ready with the SDK loaded |
| 5 | 0.1 s at 36 actions, 1.5 s at 892 | `dev` and `build`: the scan reads every file | Keep what a file said in one SQLite file, and read only the changed one |
| 6 | 0.2 s | `dev`, every save: a pause in case another comes | Begin at once, and begin again if another comes |
| 7 | 65 s to 78 s | `build`, when the server is compiled for a deployment | The framework's part compiled once for a version |

- The guide said "a few seconds" for the first. It says what was measured now.
- [ ] 1: tried on 2027-01-01 (a stand-in for the third row). A query changed, from the save to the
  page, in a TypeScript project:

  | Actions | 10 | 50 | 250 | 900 |
  |---|---|---|---|---|
  | Today | 13.5 s | 14.0 s | 15.7 s | 22.6 s |
  | The compiler, without what a debugger reads | 9.2 s | 9.7 s | 11.1 s | 16.9 s |
  | The project's tables compiled apart, and linked with a framework compiled once | 0.95 s | 1.05 s | 1.74 s | 4.41 s |

  Then one read was built so for real, on a rented machine: as many requests a second as today
  (33,400 and 33,300 at 50 actions, 19,800 both at 900, no wrong answer in 16 million), and a
  query saved to its page in 2.8 s in place of 14.0 at 50 actions, 7.9 in place of 22.8 at
  900. Linked tables are the way. Not proved: writes, reads in two trips, and a load where the
  server and not the handlers' process is the limit. In order:

  - [ ] The tables compile without the server's whole binding: that is 3.9 of the 7.9 s, and
    why it is not yet the stand-in's second. The aim (owner, 2027-01-01: "Lets aim for
    that"): every save on its page in under 1 s at 50 actions, and under 2 s at 900.
  - [ ] Writes and reads in two trips, measured the same way.
  - [ ] A load where the server is the limit, before anything is said in public.
  - [ ] The rest: workers, crons, live pages, packs, Zig's actions, the other commands, the
    simulations and the fuzzers. Three to five times the work of the one read.

  It stays one program, the same here and where it
  is deployed. A server of `dev`'s own is not built: it ends 0.2 s sooner and is another
  program. The compiler's setting for building only what changed loses every second save on
  Zig 0.14.1 while it says the build succeeded: never use it there.
- [ ] `check` compiles a server of its own after a query changed: 21 s, and 4 s with nothing changed.
- [ ] Each save that compiles leaves 44 MB in the cache, and nothing removes it.
- [ ] 2: linked tables do not help it: the actions themselves are what is compiled, 9 s at 10 and
  33 s at 250. Their program must be split, or Zig be newer.
- [x] 3: mended, #276: the database is made once for a command, and each test begins with a
  copy. Measured again on the day: 215 s and then 92 s at 1,000 actions, 57 and 36 at 500, 8.3
  and 7.7 at 100. Every project paid it, with kept rows or none.
- [ ] 3, what is left: Node starts again for each test, and that is most of the 92 s. It needs a
  design, since no test may see what another left in memory.
- [x] A save of a page's own code, and another name for an action's file or for a bound function,
  compile no server (2027-01-01).
- 6 was looked at and left as it is (2027-01-01).
  - The pause. One save is several events over some milliseconds: an editor writes and renames, a
    `git checkout` changes many files. To begin at once is to scan half of it, and a scan is not
    without effect: it numbers a new action in `operations.json`, which is committed, and prints
    what it refuses. Half a save could leave a number for an action that never was.
  - A save made while the server compiles. Ending that compile and beginning again loses what it
    did. That is a gain only when the second save needs a compile too; for the common one, an
    action added and then its body edited, it is a loss, where today the compile ends and the body
    takes a restart of the handlers. And saves closer together than a compile would never see one
    end. Which of the two a save is, only a scan says, and the scan writes the files that the
    compiler is reading.
- [ ] To end a compile that a later save made useless: the scan writes into a folder that the
  compiler does not read, the two digests are compared (`annotation_scanner.server_digest`), and
  only another one ends the compile. Worth it only if two such saves in a row are met often.
- [ ] 5 by `self-hosted-compiler.md`. 4: the restart stays, as no old code is left running; only
  what grows with the project goes.
- [x] 4: the handlers start from JavaScript the build made, each file by itself, and only a
  changed file is made again (2027-01-01; why not one file of them all:
  `docs/internal/decision-project-compile.md`). The generator starts as JavaScript too.
- [ ] 4, what is left: measure a save whole with it, on a rented machine, at 50 and 900 actions.
  A trial of the loading alone had 0.28 s and 1.17 s before, 0.04 s and 0.21 s after; what was
  built also reads each file to see that the build is whole.
- What TigerBeetle's adviser called plain waste: 3 and 6 (6 is not: above). A sound decision,
  carried out wastefully: 1, 2 and 5. Worth its price: 4 and 7.
- [ ] 7, last: it is met at a deployment.
- [ ] Rust has no figures yet: the same table, once its adapter has landed.

## Why an action is slow (owner, 2027-01-01: a profile primitive?)

Designed with a trial: no profiler of ours, no new command, nothing for an adapter. We say
which request, action and query was slow, and how much of it was waiting; the language's own
profiler says which line. In this order, each landing alone:

- [x] 0. `kissly trace` reads its own trace again, and traces the server `dev` runs (#289).
- [ ] 1. The guide walks from "a page is slow" to the line with the tools there are. For a
  slow query it points to `audit.txt`, the only tool that names the query and the cause.
- [ ] 2. `trace` names each query with its time, those the server runs by itself too. Today
  the time of a query written the common way is in no line.
- [ ] 3. Waiting is said. A save of 0.25 ms that waited 177 ms behind another is reported as
  0.25 ms by every tool, the benchmark too: our clocks start after the wait.
- [ ] 4. `replay` runs one request many times in one process. A short request then fills a
  profile; and an action that keeps something between requests answers otherwise the second
  time, which one replay cannot show. OWNER: the flag's name, `--times=<n>`?
- Not done: `handle` apart from `render`. They come in one answer, so the server cannot
  tell them apart, and the profiler does it by the function's name.
- Later: a Rust and a Zig profile tried for real; the slowest request of each hour in a
  live site's log.

## Kissly open source ready (owner, 2027-01-01)

"Add a todo get this open source ready. Hide tests and cloud stuff and clo", and then: "And
CLI, and rewrite history". And: "Also hide plans".

**Everything is public today**: the whole repository, with its tests, plans and history, and
no license. Taking a file out hides it from now on; it stays in the history.

- [ ] The CLI is hidden. OWNER: its source, with the program still handed out to everyone?
  Read so until they say otherwise. What it costs: nobody outside can build Kissly whole, or
  see what the program on their computer does. It carries the server's source and compiles
  it, so the server, the scanner and the adapters stay open to read either way.
- [ ] OWNER: which tests are hidden? Advised: hide the attackers (fuzzers, simulations and
  the round-the-clock runner) and keep in the open the unit tests beside the code, the tests
  for a new language's adapter, which an outsider needs to write one, and the tests the
  guide and the examples show.
- [ ] How hidden tests still hold every change: they move to a private repository that runs
  them against each public commit. A change from outside is told "passed" or "failed", with
  enough words to mend it. Designed before a file moves.
- [ ] The plans are hidden (ruled): all of `docs/plans`, this page and the roadmap too, and
  `HANDOFF.md`. They move to the private repository, and the pages and the code that name
  a plan say the reason themselves. What an outsider should know of what comes next is a short
  public list. Every agent is told the new place for to-dos in the same change.
- [ ] The hosting code is in a private repository already, and the plans for it go with the
  plans. Code that keeps files in a bucket stays: it is a feature.
- [ ] Our design thinking is hidden too, as competitors now copy with AI (ruled,
  2027-01-01: "Yes, use your own recommendations"). No file moves before the rest of this
  section does:
  - Public, by a list: what Kissly promises, its limits, security, the sidecar's protocol,
    `ADAPTER.md` and the DOTS paper.
  - Private: the rest of `docs/internal` (decisions, experiments, findings, the mission),
    and what our agents are told (`AGENTS.md`, `CLAUDE.md`).
  - A comment stays when it says why the code is safe. It goes when it tells of strategy or
    of a way we turned down.
  - About 250 places in the code name a page of `docs/internal`. Each that names a hidden
    one says the reason itself.
- [ ] **One short file of rules for who develops Kissly, read by every agent** (owner, 2027-01-01:
  "we should probably also have an internal agents md for developing this framework. Like add
  asserts for all invariants etc"). Today it is `CLAUDE.md`: 57 KB, read by Claude alone, its
  rules between a description of the code and parts that are out of date. Make `AGENTS.md` at the
  root: the rules alone, a few pages, built on TigerBeetle's TIGER_STYLE (owner: "Tiger style
  coding"): which of its rules hold here, and where ours differ and why. `CLAUDE.md` then only points at it. What describes the code
  goes to `docs/internal/`, and what is no longer true goes. `templates/*/AGENTS.md` stay: they are
  for who builds an application, and its copy in a project has to have that name.
- [ ] **Comments marked as philosophy are kept apart by a tool** (the owner's idea,
  2027-01-01: "a step that extracts all of these comments if they're marked as philosophy
  and puts them into a separate repo, but on the local development computer puts it all back
  together and then separates it again at push"). To look into; nothing is ruled.
  - The simplest shape to try first: the private repository holds the whole files, and the
    public copy is made from it with the marked comments taken out. Nothing is ever put back
    together, so nothing can be put back in the wrong place.
  - The public copy is built and passes the gates itself, as its lines are not ours. A line
    number in an error from a user must lead to ours: leave an empty line for each one taken
    out, or keep a table.
  - A forgotten mark gives the secret away. So the tool also refuses to publish a comment
    that names a hidden page, and shows the comments that are new in each release.
  - A change from outside is made against the public copy, and is carried back by hand or
    by the tool.
  - Made by one tool at release, not by a hook at push: a hook that is missing in one clone
    would publish everything.
- [ ] The history is rewritten (ruled), last, when the hidden parts have moved. Advised: the
  public repository starts again from one commit, and today's is made private and kept whole.
  The owner says "go" on the day: it cannot be taken back, and every clone is made again.
- [ ] A license, the README and how a change from outside is taken: needed for this, and
  parked by the owner until they say so.
- [ ] **The adapters are private** (ruled by the owner, 2027-01-01: "In hiding stuff let's also
  keep the adapters private"). Their source leaves the public repository: `packages/ts`,
  `packages/rust`, `packages/zig`, with what is planned for Blood.
  - What it cannot hide: the program Kissly hands out holds each adapter's SDK, because a
    developer's computer builds with it. Rust and Zig are compiled there from source, and the
    TypeScript one is JavaScript. So whoever installs Kissly can read those.
  - [ ] To make that less (ruled by the owner the same day: "Yes do the how to hide more").
    Planned, not begun: [what we hand out](what-we-hand-out.md). Our comments come out
    first, then our tests, then the shared part is carried compiled.
  - The server, the scanner and `kissly check` stay public (ruled by the owner, 2027-01-01).
  - The guide for writing one (`ADAPTER.md`) stays public (ruled by the owner, 2027-01-01:
    "Yes the guide stays public but we keep some secret sauce"). Advised for the line:
    public are the contract, the tests an author must pass and one small example; private
    are our own adapters, the long and attacking runs, and why we chose what we chose.
- `cloud-offerings.md` has an older line between open and private (the scanner private too).
  The scanner is carried by the same program, and the same is true of it.

## Code from outside, in an action (2027-01-01)

A TigerBeetle engineer's review: outside code is allowed in every language, by that language's
own package file, and Kissly adds nothing beside it. The developer answers for what it does.

- [ ] **The guide and `ADAPTER.md` say whose a package is**, and plainly that a package can
  give a wrong answer that is then saved, and can open the database's file by itself.
- [ ] **A changed package or SDK changes the fingerprint, by one rule in every language**: the
  exact bytes, or the lockfile that pins them. Rust leaves out our SDK, the code the build
  writes and the lockfile (`src/annotation_rust_glue.zig`), so a replay says "same code"
  when it is not. TypeScript leaves out a package by path.
- [ ] Two rules in the adapter kit: a package beside the project builds with no network and
  works; one changed byte in an action, a package, the lockfile or the SDK changes the
  fingerprint.
- [ ] **Every adapter builds its own language's actions** (ruled by the owner, 2027-01-01:
  "it's okay for each adapter to handle its own build process. As long as handling their own
  build process is a primitive of all the adapters"). So `build` is one contract that each
  adapter keeps, and the kit checks; how it builds is its own. Today our build calls `cargo`
  and Zig itself, and an adapter has a build command for the kit's app only.
  `packages/kit/ADAPTER.md` changes with it. Designed; to be done before the next language:
  - [ ] A `build` command in `adapter.json`, with what today's build does behind it. Kissly
    checks the code and hands over a copy, its facts and one folder to write in. The adapter
    gives back a program, what it was made from, and errors with their file and line.
  - [ ] Kissly works out the fingerprint itself, so no adapter can get it wrong.
  - [ ] Errors from a language's compiler in Kissly's form, written by the adapter.
  - [ ] Ten kit rules, each checked from outside: it builds with no network, writes in its
    own folder only, names the line of an error, says what the computer lacks, and so on.
  - [ ] Then the code that joins an action to its SDK is written by the adapter, from the
    facts. Rust's needs the fields of each struct, which the facts do not hold yet. This
    turns round step 4 of `../internal/decision-adapter-core.md`: mend that page too.
  - The build downloads nothing. `kissly dev` may still fetch packages first, as a step of its
    own that it names, so a first start stays one command.
  - What stays Kissly's is reading each language's files, so a new language needs us there.
- [ ] **The package file is the developer's in every language, used where it lies**, and the
  build writes one ordinary project for each language around it (the owner's shape,
  2027-01-01: "compiled it into different projects that made the inversion the end result").
  TypeScript works so already. Designed, with small trials; begins after Kissly compiles
  itself, and after the three above.
  - Rust: the developer's `Cargo.toml` is the root, and the build writes none. An outside
    package and `cargo test` worked in a trial with a stand-in for our SDK.
  - Zig: the developer's `build.zig` and `build.zig.zon`, tried the same way. The owner asked
    for this by name (2027-01-02: "Do we have letting Zig use its language packages in the
    works?", "Put this in the todo"). Today a Zig action can use no outside package and no C
    library. Done when a project adds one with `zig fetch --save`, an action imports it, and
    `build`, `check`, `dev` and `replay` all work with it, with no network; the same for a C
    library that its `build.zig` links; and the guide shows both.
  - Pointed at, not copied in: with a copy the editor finds nothing, and the lockfile lives
    twice. No editor was tried yet: the first thing to try, as it may change the design.
  - Each language's program is built again only when its own files change. Today any save
    builds all.
  - The build never downloads: its error names the language's own command.
  - OWNER: does a new Rust or Zig project have its package file from the first day, as a
    TypeScript one has? Advised: yes.
- [ ] **The server keeps the actions' process out of the folder of the data**, by the kernel
  (Linux's Landlock), in every language, with nothing asked of an adapter. A trial worked
  with no special rights. It stops a mistake, not an attacker. The data then needs a folder
  of its own, which it does not have in development. Not ruled: when it is built, and what a
  machine without it does.
- [ ] **The clean-up of the history takes these out too** (owner, 2027-01-01: "once it's in
  history it's there forever. I think this is something we need to be careful for. Also this
  is becoming a security surface"; and then: "Don't stop publishing but note this for the
  history clean up"). Work goes on being published until then.
  - What tells an attacker where to look: the lists of flaws not mended yet in `docs/plans`
    (the adapters' audit, a package and the database's file), how the attacks work, and every
    old version of these pages.
  - What tells a competitor how: this section, the design pages, the plans, the adapters.
  - About 200 old branches hold the same files. They are deleted with the history.
  - It cannot be taken back from who has a copy. So a flaw that can hurt a live site is
    mended first, and written here after.

## A value's own type, and its column's (owner's question, 2027-01-01)

"Should we have the adapters report the primitive type of each value they send to us in a
lifecycle function?" They do: each value of a write or a query carries its type (`integer`,
`float`, `text`, `blob`, `null`), and the rest is JSON, which says its own.

Nobody compares it with the column. That is the database adapter's, and is in its plan
(`../internal/decision-database-adapter.md`, "Work that waits for the adapter").

## The privacy recipes (owner, 2027-01-01)

"Add a Todo documentin the privacy recipes". The subjects below are proposed, not ruled.

- [ ] **Delete a person**, first: one action removes or blanks every row about them, a test
  then looks for them in every table, and the page says what still holds them and for how
  long: backups, the server's log of saves, records of failures, and other companies' systems.
- [ ] **Show people only their own**: a query asks by who is signed in, never by an id from
  the address, and a test asks as the wrong person. `ask-dont-trust` is near: widen that one
  if it holds this.
- [ ] **Give a person their data**: one page with everything kept about them. It reads the
  same list of tables as the deletion, so neither can forget one.
- [ ] **Keep nothing you don't need**: a cron that deletes what is old.

Each is written by the essay recipe (`CLAUDE.md`) and has its app and its test
(`site/docs/STRUCTURE.md`). None may say more than holds: what a deletion leaves behind is in
`decision-database.md`, "A deleted row". It lands with `deleted-is-gone`, so these come after.

## Attack the App (owner, 2027-01-01)

"Make a section called Attack the App and it's a recipe for fuzzing and CFO patrol."

- [ ] The recipe, with its app and test: a script makes up steps from a seed, `kissly repl`
  plays them, a loop runs it with new seeds and keeps those that failed. With what is there,
  and no new command. The app, its test and the script are on the branch `attack-the-app`.
  The page waits for the owner's word on its draft, and the branch lands with the page.
- [ ] **`kissly attack` and `kissly patrol`, to be built** (owner, 2027-01-01). Designed first.
  Their words: "Imagine we have way more requests than 6k. I feel like the test tells us more is
  revealing a gap in the framework. We should know these details without a test implicitly. We
  won't wait on the patrol but we will make sure it's useful." And: "Don't consider the apps
  with a gate at the front."
  - `attack`: a new seed each time, or `--seed`; no test needed to know what an action is sent,
    for the framework has the routes, the pages and the tables. It says what it reached.
  - `patrol`: the same, until it is stopped, on the newest code, and it tells when it finds one.
  - What TigerBeetle's reviewer and GPT said is in the design folder (`attack-the-app/`). Both:
    an `assert` is not enough, a few rules over all the rows are needed (`expect` exists).
  - Designed (2027-01-01), with trials on one seed each: with no test, a learner reached in
    five small apps what the tests reach today, and 15 of the shop's 25 actions. A planted
    double refund was found with 5 seeds of 5 with its asserts, 0 of 5 without them, and 5 of
    5 with one rule asked after every step.
  - [ ] 1. `attack`: a seed printed first, the command that repeats it, the exit codes, and
    64 runs for each process, which gave twice the requests for the same work.
  - [ ] 2. What an action is sent is learned: from the pages' calls and values, the words of
    its file, the tables and the answers. Not the shop's orders: their body is a list.
  - [ ] 3. Rules over all rows, asked after every step, in one file, `tests/always.test`, with
    `expect` steps only (ruled by the owner, 2027-01-01: "Yes one file is good").
  - [ ] 4. The report says what it never reached, and what is written and nothing checks.
  - [ ] 5. Old pages, a worker that ends twice, a stop halfway.
  - Ruled again (owner, 2027-01-02): `patrol` stays a command, where `attack` in a loop of one's
    own would do. "Patrol might be good just for evangelizing the concept. And making the loop my
    be risky. We will add more of the proper tiger beetle cfo features into it." Of TigerBeetle's
    continuous fuzzing, in this order once it runs: the newest code and the branches in review
    share the time, each failing seed is kept with its version and its command, the shortest
    failing run is kept of several alike, and a page lists them.
  - [ ] 6. `patrol`. It prints and rings at first. OWNER, later: a command of the developer's
    that it runs when it finds something (`patrol_tell`)?
  - [ ] 7. `check` is `test`, `repl` is `play`.
- [ ] **The command line's tools, as the owner agreed** (2027-01-01: "make a to-do to fix the
  CLI tools like we agreed"; then "Yes to all" to this list, which two advisers had read).

  | A developer asks | Command | Today |
  |---|---|---|
  | Is it right? | `test`, `play a.test` | `check`, `repl` |
  | What can break it? | `attack`, `attack a.test`, `patrol` | part of `check`; none |
  | What went wrong? | `failures`, `replay <reference>` | the same |

  - In this order: `attack` and `patrol`; then `check` is `test` and `repl` is `play`.
  - A small tool takes a file of steps by name, a big one the project. The help is grouped by
    what one asks, not by that.
  - How much `attack` and `patrol` do stands in the settings (the owner's), and a flag wins.
    `test` has a fixed amount, so that nobody lowers it to pass.
  - Every result prints the command that repeats it, and what it holds with: the seed, the
    settings, the version of the code. 0 held, 1 something is wrong, 2 it could not be done.
  - `attack` always leaves only the steps that matter, and does by itself what the wrong
    person, two people and a stop halfway do. None of these is a command.
  - Not made: `diff` (play before, play after, and the ordinary `diff`), and `capture` (a
    recorded request holds the rows it read, not the steps that made them).
  - Later, and listed in the help only once they are there: `sabotage` (rules taken out one
    at a time, on a copy), `rehearse` (new code on a copy of live data), and the rules asked
    of the data there is. Not by the name `audit`: `audit.txt` is another thing.
- [ ] **Telemetry, only for who turns it on, tells us when a gap we reported was fixed**
  (owner, 2027-01-01: "opt in telemetry should tell us when we reported a gap and the user
  fixed it in their code"). It is the proof that an attack finds what matters. After `attack`.
  - How it is known: the steps of the failure, kept as a test, failed and now pass, with the
    code changed in between. That the test was deleted, or the rule taken out, is no fix.
  - What is sent: the kind of gap and that it was fixed. Never code, names, steps or rows.
  - OWNER, when it is designed: where it is sent and kept, and how a developer turns it on.
- [ ] **`kissly repl` exits 2 when a step ends a worker that is not running**, so made-up
  steps cannot end workers. Pass over such a step with a note.
- [ ] **Every error gets a number of its own, never given to another** (owner, 2027-01-01): a list of
  one line for each of about 600 errors, and a test. Small, and worth doing before the first
  renames. How: [what-the-tools-caught.md](what-the-tools-caught.md), stage 0.
- [ ] **Far out: what each tool caught at once, counted for ourselves and then for users** (owner,
  2027-01-01). After the MVP; users get it as a plugin, Snag:
  [what-the-tools-caught.md](what-the-tools-caught.md).
- [ ] **A testing agent that looks where nothing else can, and the loop round it** (owner, 2027-01-01).
  Six stages, the mending first: [agent-loop.md](agent-loop.md).
- `cfo-as-service.md` is the same thing run for a user by us. Later, and not decided.

## Who wrote a rule, and who approved it (owner, 2027-01-02)

"We have tags about if an instruction or a business rule was generated by AI or approved by
us, has it been human reviewed and approved or not. Then it come from something that we can
source to the prompter."

Why: when AI writes most of the code, a rule it guessed looks the same as one the business
asked for. `audit.txt` lists the rules and what reached each. It does not say who wrote one,
or whether a person ever read it.

- [ ] **Design it.** Three facts for each rule or instruction:
  - Written by: AI or a person.
  - Reviewed and approved by a person, or not yet, and by whom.
  - Where it came from: who asked for it, and the prompt they gave.

Our proposals, not ruled:

- The list of what waits for a person is the useful part: the rules AI wrote and nobody
  approved, found with one command, as `NOT REACHED` is today.
- A rule that changes after it was approved waits for a person again.
- AI cannot approve its own rule. A tag in a file is a claim that anything able to write the
  file can make, so the design says what makes an approval a person's.
- What Kissly cannot know it says: a rule with no source is "not known", never "a person".

Questions for the owner, at the design:

- OWNER: where do the tags stand: beside the rule in the code, in `audit.txt`, or in a file
  of their own?
- OWNER: is the whole prompt kept, or a reference to it? A prompt can hold private things,
  and a file in the project goes wherever the project goes.
- OWNER: does `kissly check` fail for a rule nobody approved, or only list it?

## `replay --all` cannot say how many calls are missing (2027-01-02)

- [ ] A server keeps at most 8 calls a tick in `site.db.failures`. Of the others nothing is in the
  file, only in its log, so `kissly replay --all` can say that some may be missing, and not how
  many. Each record should say how many were dropped before it: a field in
  `src/dte/failure_record.zig`, its format number one higher, an old file moved aside as now, and
  the field in `failure_record_fuzz.zig`. Calls dropped after the last record have no record to
  say so: either the words cover that, or the count is kept where a later write reaches it. After
  the linked tables have landed, as they change the same folder.

## What the compiler's trial found, and whose it is (owner, 2027-01-01: "so we fix things at the right primitive")

The test for each: would an application that is no compiler meet it? Then it is the
framework's, and mended there, never by an exception for the compiler.

**The framework's: any application meets it**

- [ ] **A large input cannot become rows.** A body holds 64 KiB, and a worker that reads an
  uploaded file may hand its action 4,096 bytes. So a list of 10,000 customers to import
  has no good way in, as a source file of 50 KB had none. Found as two limits; it is one
  gap. Mend that, and do not raise either number.
- [ ] **Work that waits for no write still waits its turn.** A project has one process of
  actions, which runs one at a time. With four, and the reading in `route`, the trial went
  from 776 ms to 320. The server can have up to 32 (`sidecar_count`); a project has no
  way to say it. First why four once made orders slower
  (`../internal/concurrency-findings.md`), then whether it is a setting or simply the
  machine's number.
- [ ] **Each write makes a trip of its own**: about 60 of 951 ms in trips. The batching
  below ("Writes: several in one trip").
- [ ] **The log of writes only grows**: 3.3 MB beside 3.0 MB of data after one build.
  `one-durable-thing.md` ends it.

**The Zig adapter's**

- [ ] A project stops building at about 36 to 80 actions (being mended, `zig-many-actions`).
- [ ] All actions are one program, so each save compiles all of them: 97 s at 892.
- [ ] An action cannot use a Zig package or a C library: the trial had to patch the build
  to give its actions the scanner's own functions.
- [ ] It has no benchmark and the kit keeps no report of it, so `test-kit` ends with 1 for it
  though every correctness rule it asks is met (2027-01-01). A real fault would look the same.
  Write the benchmark, then keep the report, as Rust and TypeScript have.

**The application that keeps the record of builds (`packages/compiler/`), 2027-01-02**

- [ ] `packages/compiler/BROKEN` (why, and the date), for a day when the application cannot
  be built: nothing reads it yet. It comes with the second way in `test-compile` and with
  `dev` starting the application, which are what it turns off; `tidy` refuses it after 7 days.
- [ ] F1 and F2, the two checks of the fixed point, wait for an application that writes the
  files of a build.
- [ ] Each change of Kissly or of the application leaves a `compiler-<id>` folder in the
  cache. In `.zig-cache` the gates empty it. In a user's cache something has to, before
  the application is handed out.

**The compiler's: the scan**

- [ ] It remembers nothing between two builds.
- [ ] It reads files one after another; four at a time took a third of the time.
- [ ] It throws away what it learned, so nobody can ask it anything, and rules are mixed
  with the reading, so each language writes them again ("Written again for each
  language", below).

**The tools' beside it: `dev` and `check`**: "How long a developer waits", above, rows 1, 3, 4 and 6.

**Two ways to build, compared** (`zig build test-compile`, 2027-01-01)

- [ ] OWNER: `KISSLY_GENERATE_ONLY` and `KISSLY_COMPILE_WITH` are variables for that test alone: the
  first ends `build` and `dev` before the server is compiled, the second says what makes the
  files, and with `app` two more name its port and a file to say in what it did
  (`KISSLY_COMPILE_APP`, `KISSLY_COMPILE_SAID`). None is in a help or the guide. Say if you
  want them another way.
- [ ] The projects it does not take are in `src/testdata/compile_compare_app.txt`, each with
  why. The list is to become empty.
- [ ] The planted faults of `--second=app` in what comes back count as seen when the build says
  `different` or `failed`. One expected verdict for each: a plant that only broke the answer
  would leave the run green and prove nothing.
- [ ] When `dev` first tells the seal which files it holds, a build that rightly fetched nothing
  (`ok_held`) must not count as `not_fetched`: its line needs a word for it, and the proxy
  must see that answer for that build.
- [ ] Before `dev` uses the application: a recorded build writes into `framework/compiler/` in
  the project. See that `dev` does not take those files for a save, or each build starts
  another one.
- [ ] The hook `texts_maker` of the scan is also the recorder's, which makes no texts. Name it
  for what it is, something that is shown the scan, when a third one uses it.
- [ ] One case stays the scanner's when projects of any size are taken: a single action whose own
  facts pass about 1,300 (`ActionTooLarge`). Kissly's limits allow about 8,000, and nobody
  writes one near it. It stays in that list by name; a lower limit of parameters for one
  action would end it.

What its series found in today's build: three things a used `framework/` keeps that one
from nothing does not have. Nothing reads any of them, so no build and no running site is
wrong by them. Each is counted at every run (`FaultKnown`, `src/compile_compare.zig`), and
its name goes from there when it is mended.

- [ ] `framework/assets/` stays, empty, when the last file of `assets/` is deleted
  (`assets_remove`, `src/annotation_files.zig`, removes the folders in it and not itself).
- [ ] `framework/rust/src/` keeps the copy and the glue of a Rust file that is gone or
  renamed: nothing removes one (`src/annotation_rust_glue.zig`). `main.rs` does not name
  it, so it is not compiled, but a person who opens the folder reads code that does not run.
- [ ] A killed build leaves the file it was writing under a name of random letters, for
  ever (`std.fs.AtomicFile`; `package_write` in `cli.zig`, `src/project_guide.zig`,
  `src/annotation_files.zig`). `dev` is stopped often, so they add up.

From the review of the application as the second way (2027-01-02), none of it urgent:

- [ ] Before the application makes a user's build: when it fails, the build says it on the
  screen. In the test it falls back to the scanner and writes that only in a file, which for
  a user would be a hidden default.

**The record of builds** (2027-01-02, `src/compile_record.zig`). On where
`./zig/zig build compiler-app -- --record` was run, and then for every project built with that
cache; asked with `bash src/scripts/builds.sh`. What is not there yet:

- [ ] A build that is refused is not kept, and it is the one somebody will ask about. The
  application has a table for its errors, and no action that writes it. Then "why was it
  refused" can be asked.
- [ ] "Who writes this table" cannot be asked: the SQL of a `[handle]` is no fact that a scan
  gives yet (the head of `src/compile_facts_scan.zig`).
- [ ] The time of a build is when it was kept, not when it was made: some seconds later, and more
  when several waited.
- [ ] Nothing deletes an old build. Over 256 MiB the record is begun again whole. It should keep
  the newest 1,000.
- [ ] When `gates.sh` finds a generated file out of date, show what changed since the build before.
- [ ] OWNER: a command that asks the record (`kissly builds changed 41 42`), or the
  application's own pages at an address that `dev` prints? Until you say, the script in our
  repository only.
- [ ] OWNER: when is it on for everyone? Today for nobody but us. `kissly __feed`, which a
  build starts, is an argument of the program to itself, in no help: say if you want it
  another way.
- [ ] Tried on Linux only: on a Mac a build leaves its file and nothing hands it on, so turn it on
  there only after that is written.

**Nobody's flaw: how an application is written.** A recipe, if a second one needs it.

- Work that takes many saves is prepared in them and made real by one last save. The
  trial's second build was refused because it used the number of one that was cut short:
  each takes a new number.

**Looked like flaws, and are decisions that stay**: 21 writes an action (the trial just fitted),
a page of 128 KB, the 135 MB kept free for failures (an option lowers it), one write at a time.

## What was missing or awkward in our tools while the compiler was built (owner, 2027-01-02)

- [ ] `tools-missed.md` has the list, the wrong ones first: those go with the next batch for the SDKs.
- [ ] This file is at the limit of 256 KiB for one file. Move whole subjects to pages of their own.

## A worker that runs during a test (owner, 2027-01-01)

The owner asks for new syntax that either marks a worker as one that may really
run during a test, or adds a worker that exists only for tests.

Today no worker runs in a test. The test says how it ended
(`charge_payment $order ends payment_charged {...}`), which is right for one
that charges a card. `check` runs its code apart, against a service that fails
(`workers.txt`), so no test goes from the button, through the worker's own code,
to what it saved. A worker that calls nobody, such as one that makes a small
picture or a PDF, could do that safely, and its author must make up its answer.

- [ ] Bring the owner both forms, each written out in an action and in a test:
  **a mark on the worker**, which says it is safe to run, and **a worker only for
  tests**, which takes the place of the real one and never runs on a server.
- [ ] Settle for each: what it may reach (today there is no network and files are
  read-only), whose clock it has, that a test still gives the same result every
  time, that a test can still end it in a failure, and what `kissly benchmark`
  and a trial copy do with it, since neither runs a worker today.
- [ ] The mark must not let a worker that charges or mails run by mistake.
- [ ] The words are the owner's, and the same in every language.

## Many languages in one project (owner, 2027-01-01)

A project may hold actions in many languages. Each language is configured with a
sidecar of its own, and each action is pointed at its own. All parts of one
action are in one language. The site says it already
(`site/docs/04-any-language.md`), a worker in another language included.

Not built: a project has one sidecar program, and the build refuses Zig beside
TypeScript (`zig_beside_typescript`).

**Designed and ruled, and not to be started yet** (the owner, 2027-01-01):
[many-languages.md](many-languages.md), with its steps.

- [ ] **Kissly warns when a project uses more than one adapter** (owner, 2027-01-01: "make
  sure Kissly warns when there's multiple adapters"). It comes with this feature, in the same
  change: until then the build refuses the mix (`zig_beside_typescript`,
  `rust_beside_language`). `build` and `dev` name the languages, the actions of each, and the
  cost: one more program that runs, more memory, and one more compiler on every computer
  that builds it. A mix by mistake, one file left behind, is then seen at once.
- [ ] Found while designing it: any `.zig` file in `src/`, a helper with no action
  included, makes the build take a TypeScript project for a Zig one.
- [ ] On hold (the owner, later the same day): the foundation for plugins comes
  first, for applications in Zig only. A Zig plugin beside a TypeScript
  application needs this, and is then nothing special.

## Docs for each language, with code that is right (owner, 2027-01-01)

Each language's docs show every code block in that language, and the code is
accurate. The site has an address for each language (`languages-and-addresses.md`);
this is the writing and the proof.

- [ ] Every code block of the guide and the site's chapters in each language that
  Kissly has an adapter for: TypeScript, Zig, Rust, then the next.
- [ ] Written as that language is written, not TypeScript's lines translated. Where
  an action looks different there, the words around it say so.
- [ ] **Each block is checked by the build, not by a reader**: it comes from a file
  of a real project in that language, which our checks build and play. A block
  that no longer builds fails the checks.
- [ ] Adding a language says which blocks are missing, by name.
- [ ] **The site opens on Rust once its adapter is done** (owner, 2027-01-01). Until
  then `/` sends to TypeScript. Rust's blocks come first for that reason.

## Lifecycle, not phase (owner, 2026-12-31)

- [ ] **One change renames it everywhere**: documents, build errors, code. It is
  about a thousand places, so it waits until the open branches have landed. What
  older pages call lifecycles (a request, a worker, a cron) become kinds of
  action. The site's words are the owner's and are asked about first.
- [ ] **With it, the names themselves** (owner, 2027-01-01): `route`, `read`, `decide`,
  `render`; `worker` and `cron` stay. To be done before the first outside developer,
  and not begun before the owner says so.
  - Why: `prefetch` on the web is a browser fetching the next page early, and a
    handler is the whole request. `decide` and not `save`: of 200 actions in nine of
    our applications (counted by a script, roughly) 76% write, 7% decide and write
    nothing, and 17% answer "ok" alone.
  - Every action still writes its `decide`, one of `return "ok"` too.
  - Only what a developer of an application meets is renamed, in every language: the
    annotations, the functions, the types (`PrefetchDb`), the errors, the guide, the
    templates and the examples. Inside the server TigerBeetle's words stay.
  - `ctx.prefetched` becomes `ctx.rows`: proposed, and not ruled.
  - An old name is refused by the build, which says the new one.

## The seam between Kissly and a language: each check on its right side (owner, 2027-01-01)

The owner asked for it: checks "on the right side of the responsibility", and "as light or
strong as they need to be". Two sections below hold what was found so far: "Written again for
each language" (a check is on the wrong side) and "Refusals held against the adapter rule" (a
check is too strong, or missing). All of it before Blood, so that it starts with the least to
write.

| What can show the mistake | Who catches it | How strong |
|---|---|---|
| The answer's bytes | The server, once | It refuses the whole answer. No adapter can get round it |
| The source | The build, by one rule for every language; or the language's compiler | It refuses only what breaks a promise, and says which |
| Only the run of the code (the clock, something kept between requests) | The language's own guard | As strong as the language allows. The kit's report says what it does not hold |
| Nothing: a habit, a style | Nobody | No check |

- [ ] **Walk every check once, and write for each: where it is, where it belongs, and whether it
  is too strong, right, too weak or missing.** Over the server (`src/dte/sidecar_answer.zig`), the
  build (`src/annotation_*.zig`), the core, the kit's rules (`packages/kit/rules.json`) and the
  three adapters. A check that is in two places has one that decides; the other only says it
  sooner, at the developer's line.
- [ ] Move them, the ones that guard a promise first: an empty page, and a worker that names
  nothing, to the server. Then SQL in a helper (Zig, Rust) and the clock (Rust).
- [ ] Take each moved check out of `packages/kit/rules.json` and the adapters' duties in
  `ADAPTER.md`, where the server now holds it. The kit then asks less of a new language.
- [ ] It is done when an adapter that leaves out every check of its own cannot make the server
  save or show something wrong. That is a test: such an adapter, in the simulation.

**So that the next one is refused, and not found by chance** (owner, 2027-01-01: "Is there any
way the SDK can prevent us missing the mark on this?"):

- [ ] **An SDK may reach only what its job needs.** A list in the repository says what each
  SDK's source may use of the world outside: its socket to the server, standard input and
  output, and a few files. The network, TLS and waiting timers are not on it. Our gates read each
  SDK's source and refuse the rest by file and line, and the kit does so for an adapter
  from outside. Looked at that day: in Zig the only network is `store.zig`, in Rust there is
  none, in TypeScript it is `pack.ts` beside the socket. So the check would have refused files as
  they were built, and nothing else. A place on the list is the owner's to give.
- [ ] **A feature that reaches an SDK is in the kit's app in the same change**, as it is in the
  one list of names. A feature written for two languages with no test for a third is refused. Files,
  crons and live pages are owed (`packages/kit/rules.json`, `everything`).
- [ ] `ADAPTER.md` opens with the whole job in four lines: read the bytes, run the action, write
  the bytes, guard what only the language can. What is none of these is Kissly's.

## Written again for each language, and belongs to Kissly (owner, 2027-01-01)

Kissly works out some things again in every language's adapter. Each belongs on
Kissly's side, written once. Done before the adapter after Rust (Blood), since
each language added first is one more copy to remove. Who owns what is already
decided in `../internal/decision-adapter-core.md`; this is what is left of it.

- [ ] **The build's rules.** A language's reader only reports what the code holds
  (its calls, SQL, parameters, statuses, and where each is). The rules are
  written once over that: one trip or two, a write says its rows, no status
  after a write, what a worker may read and must name. Begun for SQL:
  `src/annotation_native_sql.zig` (#268).
- [ ] **Rust's handles are checked as the others are**, the first use of it. Today
  the build lets through: a write that does not say its rows, a refusal after a
  write, SQL not written out, a write in a GET. Before the site opens on Rust.
- [ ] **Replay's pipe, and the lines `kissly check` exchanges with a worker**, go in
  the core.
- [ ] **TypeScript's generated code and its fingerprint** are made by the build, as
  for the other languages.
- [ ] **Files: an SDK sends and fetches them itself, and should not** (owner, 2027-01-01: "I feel
  like we missed the mark on this" seam). Read in the code that day. A worker's `pack` and
  `unpack` ask the server for an address, and then the SDK talks to the bucket: its own HTTP
  and TLS, three tries and their waits, which answers of the bucket mean what, the size, and
  stopping when the run is given up. It is written twice (`packages/ts/src/pack.ts`;
  `store.zig` and `worker_run.zig` in `packages/zig/src`), and each new language writes it
  again. Written twice as well: the shape of a file's name, and matching `ctx.packs` to the
  fields of the data, which the server has already done (`src/dte/pack_fields.zig`).
  - The shape wanted: the SDK hands over bytes and options and is given a name, or the
    other way round. Kissly does the rest, once. The CALL carries each file's field, size,
    kind and who may see it, ready to hand on.
  - What must stay true: the server's one thread never waits for a bucket and never copies
    a large file; an action's process holds no key. The server already has threads that talk
    to a bucket (`src/dte/pack_cloud.zig`): look there first, and at a small process of ours
    beside the workers second.
  - Before Rust is given files, so that it is not written a third time. The kit then asks a
    new language to pack and unpack one file.
- [ ] **SHA-256 and HMAC are offered by the core** to a language that has none.
  Rust keeps its own.

- [ ] **What can be judged from an answer's bytes is judged by the server, once.** An
  adapter may say it sooner, at the developer's line, and is never the only check. The kit
  tests that an adapter carries faithfully, and not how a handler is written. Against it
  today, from reading the code:
  - a render that writes nothing, and a worker that names no action, are found only by each
    adapter: the server takes an answer of no items;
  - a query with a raw byte over 0x7F is read by the adapter (`sidecar-protocol.md`).
- [ ] What no byte shows (the clock, something kept between requests) each language guards
  itself, and the kit's report says plainly which does not. Rust does not.
- [ ] OWNER: this rule in `packages/kit/ADAPTER.md` too?

What stays with the language: how `db`, `page`, `worker` and an action are
written in it, its types, its own compiler's errors, and its packaging.

Where the rules live is decided (2027-01-01): each is one Zig function over facts, which
today's scanner calls and a compiler built on Kissly will call too
(`self-hosted-compiler.md`, step 1). So nothing waits any more.

## What the second audit of the adapters found (2027-01-01)

Mended as one batch, in this order. Each is read in the code; the first four were also run.

- [ ] TypeScript: bytes given to a write are copied; `db` outside its handle, and after it,
  is refused; what an action adds to its context does not stay for the next request; a
  route that returns `true` or a list is refused.
- [ ] The smaller ones in Zig and Rust, and the two fingerprints (above).
- [ ] The kit runs on all three adapters in the gates and on GitHub, and Zig keeps its
  report. Its application shows who is signed in, says `rows`, and signs out. The long run
  compares answers.
- [ ] The server refuses a page of nothing, and a write that can miss and says no rows.
- [ ] Later, as it changes the protocol: a CALL names the action its route chose.

## Keeping adapters alive, ours and other people's (2027-01-01)

The owner asked what a team that has kept official adapters for years, beside a market of
unofficial ones, would warn us of. Writing one is the cheap part; every later change of ours is
then made, tested and written about once for each language.

Before the first adapter from outside:

- [ ] **A language can be added without changing our scanner.** Today its reader is inside
  `src/annotation_scanner.zig`, so an outsider can write an adapter and ship nothing. After
  "Written again for each language", above, a reader is a program of its own.
- [ ] **One clear project, written again in each language** (owner, 2027-01-01). Begun: the
  kit's app (`packages/kit/app`) is written in TypeScript, Zig and Rust, and 64 requests must
  get the same bytes back from each. What it lacks:
  - a worker, a cron, a live page and a file. A wrong unit in Rust's worker timeout passed
    every test;
  - a run through the real server: the same visit over HTTP, then the same pages and the
    same database at the end;
  - to be a project that a person understands. Today it is odd cases (`throw_at`,
    `say_nothing`). Those stay, in a folder of their own, beside a small shop;
  - the guide's code for each language taken from it, so that the docs cannot be wrong
    ("Docs for each language, with code that is right", above).
- [ ] **One page says what "official" promises**: who keeps it, what it does not have yet, how a
  fault in its safety is reported, and the notice given before it stops. How long the notice
  is stays open (owner, 2027-01-01: "undetermined"); the page says that it is.
- [ ] **Changes of the protocol come seldom and are told ahead.** It went from 13 to 32 in
  nineteen days. Ours all move in one commit; an outsider's is not in it.
- [ ] `ADAPTER.md` says that an adapter from outside cannot be shipped yet.
- [ ] **Blood is official** (owner, 2027-01-01). Its language is young and must be held to one
  exact version, which `../internal/decision-adapter-versions.md` does not allow: that
  document gets the exception and its reason, as Zig already needs one (0.14.1 exactly).
- [ ] "A new name goes to all languages or to none" (`../internal/decision-adapter-core.md`)
  against what is done: one name has one meaning, a language may be behind, and a table
  shows where.

With the first good one from outside: its name holds its author's (`ann/python`); it says which
protocol it speaks and the build refuses another; we run the kit on it ourselves at each
release and show the date; an error in it names it and not us. A list, and no registry.

## Writes: several in one trip, and where heavy work goes (2027-01-01)

- [ ] **Several writes in one trip to the actions.** One at a time is right and
  stays; that each makes a trip of its own is the cost (transfers went from 41k to
  30k a second, `../internal/decision-mutation-turn.md`, "Cost"). TigerBeetle's
  speed comes from handling thousands at once. To design first: a later write in
  the group must see what an earlier one changed.
- [ ] **The guide says where heavy work goes**: what needs no rows in `route`, which
  overlaps with other writes; what is long in a worker; never in `handle`, which
  holds up every other write.
- [ ] **`kissly dev` says when a list came back exactly as long as its `LIMIT`.** Rows
  past it are dropped in silence today.

## The commit, beside TigerBeetle's: revise each difference (owner, 2027-01-01)

The differences, and what can go wrong: `../internal/decision-divergences.md`, "The
commit". In the order of what they can cost a user:

- [ ] **A fault at a start, which could damage a database: make it happen first.**
  After a failed write to the disk and a restart, a power cut during SQLite's tidying
  could leave a damaged file, not only lost saves. Read in the source, never
  reproduced (`when-a-save-is-saved.md`, "A start, afterwards").
- [ ] **"Saved" is said when it is on the disk.** Designed; its cost is to be measured
  on a good disk first. Before anyone takes payments with Kissly.
- [ ] **A save and the worker it asks for stand or fall together**: the worker is a
  row, and its start waits for the disk (`workers-places-and-lost-work.md`).
- [ ] **A query that runs too long is stopped.** The cost of looking is measured first.
  Asked by the owner, 2027-01-01: "syntax that tells us how long a query should take and
  it's mandatory on all queries? All must have a limit". Settled the same day, "Do both":
  - [ ] Every query has a limit, and nobody writes it. It counts SQLite's steps and not
    time, so the same query on the same rows is stopped at the same place on every
    computer and in a test.
  - [ ] The build refuses a query that reads a whole table, unless the query says it is
    meant. That is the usual cause, and `audit.txt` only lists it today (`reads all of`).
  Designed the same day. The limit: 1,000,000 steps for the reads of one prefetch, for the
  writes of one handle, and for one read of a worker; about 60,000 reads by a key. What goes
  over it fails alone, with nothing saved. Looking costs about 10 ns a statement, measured
  on SQLite by itself: 0.3% of the smallest read, nothing to be seen on a page of 50 rows.
  The whole server is measured before it lands. Two single steps that nothing can stop are
  closed beside it: emptying a table, and counting one.
  The mark: `{ whole: "staff" }`, naming the table. Of about 440 of our own statements the
  rule refuses 47: about 37 are better with an index, about 10 need the mark.
  - [ ] Every read takes options, `{}` when it says nothing, as every write does now (owner,
    the same day: "Yes every query should take options"). 337 calls in our own code change.
- [x] **SQLite is brought to one version** (2027-01-01): 3.53.4, code and header, and a
  server stops when the two differ. It was 3.49.2 under the header of 3.53.0.
- [ ] **A newer SQLite** waits. From 3.54 on it plans a join or an ordered query by whether a
  number compared with `=` is 0 or 1. We clear a run's values after it, so each such query is
  prepared again at every run: a page that asks for a flag answered 22% fewer requests on
  3.55.0. Two ways round were tried. Leaving the numbers in place cured a repeated flag, and a
  value that goes between 0 and 1 and others stayed 18% slower. Telling SQLite never to plan by
  a value (`SQLITE_DBCONFIG_ENABLE_QPSG`) lost the index for a search by prefix (about 120 times
  slower) and for a partial index (about 240 times).
  What lets us move: the counts in "statement cache: a flag compared with = is not prepared
  again at each run" hold on the new version.
- [ ] **No other program writes while the server runs.** Needs a design.
- [ ] **Damage in the database file is found.** Not designed. First question: what a
  checksum for each page costs, and when to look.
- [ ] Several writes in one trip: "Writes", above.
- [ ] Look again at what we chose on purpose, and say if it still holds: a request
  that comes twice runs twice; reads run beside writes.
- [ ] **The rest of `decision-divergences.md` is brought up to date**: it still
  describes a server with its data in memory.

## A person who was deleted is not quite gone (found 2027-01-01)

Found while the owner's question was thought about (`requests-in-a-bucket.md`, "A person's
data"). All three held that day.

- [x] **A deleted row stays in the database's file** until SQLite writes over it, and may be
  copied into a backup. Since 2027-01-01 it is written over (`secure_delete=ON`,
  `decision-database.md`, "A deleted row"), but for the stray copies below.
- [ ] **SQLite leaves a stray copy of a few deleted rows, also with `secure_delete=ON`**: 1
  to 87 of 15,000 deleted at random beside 10,000 that stay, found 2027-01-01. When it lays a
  page out anew (`rebuildPage` in sqlite3.c) it moves the rows and does not clear where they
  were; a row deleted later is cleared in its new place only. To do: report it to SQLite.
  Nothing else is ours: a database engine's internals are its adapter maintainers' work
  (owner, 2027-01-01).
- [ ] **SQLite's own log (`site.db-wal`) keeps old pages** until it writes over them, which on a
  quiet site may be never while the server runs. A stop ends the file. A
  `wal_checkpoint(TRUNCATE)` at a quiet moment would too. What it costs is not measured.
- [ ] **A database of before this keeps what was deleted from it before.** `VACUUM` clears it, and
  the guide does not say so.
- [ ] **The failure record has a number of records and no time.** With `--failures=inputs` a
  failed sign-up on a quiet site keeps what a person typed for years.
  OWNER: `failures_days = 30` in `.framework`, required when inputs are kept? The proposal:
  `/mnt/ssd/precious/kissly-designs/deleted-person/FAILURE-TIME.md`.
- [x] **The guide shows how to make a test of a recorded request**, and says beside it that one
  from a live site holds a real person, and would be in git for ever (2027-01-01).

Found when every feature was held against the owner's ruling (the same page):

- [ ] **What is kept of a failure is a flag of `start`**, the same for every action. It
  belongs in code: an action that is given a password cannot say that it is not kept.
- [ ] **How long a sign-in lasts is a number of ours.** Ruled to be the developer's
  (`sign-out.md`). Ending one that was not used for a while needs the server to know when a
  page was last asked for.
- [x] **Two lines of our log print what a visitor sent**: the start of a body that is not
  JSON, and the query of a request no action takes. Both are said by their size since
  2027-01-01 (`decision-failure-record.md`, "What the log prints").
- [ ] A route's own `JSON.parse(req.body)` that throws puts a piece of the body in the log and
  the record: the engine's words quote it. Found 2027-01-01; the guide's examples catch it.
- [ ] **Two refusals still show a value**, found 2027-01-01 by reading, not changed: an id
  that a route returned and is none is printed (`declined_id_write`, `failure_page.zig`), and a
  route may take it from a body or a query; the Rust SDK quotes a cell that is not of its type
  (`rows.rs`: a whole number, or up to 40 bytes of a text read as an id).
- [ ] **The message of a thrown error is on the log line of its failure** (`error[...]`,
  `server_failures.zig`), on a server users reach too, and so are the words of a Rust
  `assert_eq!`, which hold both values. Not changed now (2027-01-01).
- [ ] What an action throws is kept in the failure record and printed, whatever
  `--failures` says: the guide tells to throw ids and not people.
- [ ] A page cannot ask that the browser does not keep it (`no-store`).
- [ ] A start says which old copies lie in its data folder, and how old they are: the
  folders `restore` replaced, and what was rescued or set aside. Nothing ends them.

## Worker mocks: `// [worker-mock] .name` (ruled by the owner, 2027-01-01)

This is the answer to "A worker that runs during a test", above.

- [ ] Each worker has a mock in the application: a function that runs in its place in
  tests and under `kissly dev`, and names an action as the real one does. The build
  asks for it.
- [ ] A test says `ends as mocked` where it does not say how the worker ended.
- [ ] `kissly dev --real=<name>` runs the real worker.
- [ ] `kissly check` ends workers as mocked in the requests it makes up itself, shown by
  a planted fault that is found that way.
- It waits for the rule that a worker always names an action.

## Found by making projects as large as the limits allow (2027-01-01)

On a rented machine, generated projects of 10 to 10,000 actions. TypeScript is pleasant up
to about 100 actions (a save on the page within a second), works up to the limit of 1,000,
and stops compiling between 1,000 and 2,000. No wrong answer and no crash of a running
server at any size.

- [ ] **A Zig project of about 40 ordinary actions does not build**: loops in
  `packages/zig/src` do not raise the compiler's allowance. Mended in #273, which builds
  1,000; ticked off when it lands. The test of the limits needs Rust too.
- [ ] **A TypeScript project of more than 4,096 files builds and then does not start.** The
  guide promises 65,536 files, and the help says to build again, which changes nothing
  (`fingerprint_files_max`, `packages/ts/src/fingerprint.ts`).
- [ ] **`kissly check` takes four times as long for twice the project** (500 to 1,000
  actions): "How long a developer waits", row 3.
- [x] **A page late among the routes is slower.** With 900 actions the last list page
  gave 15,782 requests a second, and the page of the first `GET` route 48,479 (the first
  row below). Every route was tried in turn, by the handlers' process (`routeFind`: 63% of
  its time at the last list page) and by the server (34%). Both look a route up now
  (`docs/internal/decision-annotation-routing.md`, "The table is looked up, not read
  through").
  - Requests a second, each an empty list page but for the first row: the middle of three
    rounds (lowest to highest), before and after in turn. Rented machine (Vultr
    voc-c-8c-16gb-150s-amd, 8 processors, Linux 6.8), ReleaseSafe, `wrk` with 32
    connections, the server and one handler process on two processors; before is ffc5c673.
    Every server gave the same pages.

    | TypeScript, which page | Before | Server alone | SDK alone | Both |
    |---|---|---|---|---|
    | 900 actions, the first `GET` route: one item's page, the item not there | 48,479 (47,752 to 48,538) | 55,661 | 48,350 | 57,185 (55,032 to 57,614) |
    | 900 actions, first list: the 181st of the 360 `GET` routes | 25,401 (25,215 to 25,446) | 25,084 | 32,952 | 57,869 (57,399 to 58,367) |
    | 900 actions, middle list: the 270th | 19,168 (18,841 to 19,209) | 18,829 | 27,108 | 56,915 (54,932 to 57,471) |
    | 900 actions, last list: the 359th | 15,782 (15,744 to 16,026) | 15,690 | 24,854 | 58,029 (56,100 to 58,161) |
    | 50 actions, last list | 56,073 (54,658 to 56,674) | 57,724 | 56,723 | 57,241 (57,084 to 57,740) |

    The server's lookup alone gains nothing on a list page of 900 actions, and is needed
    once the SDK has its own.
    A Zig project of 250 actions, last page: 50,032 (48,729 to 52,064) before, 62,468
    (62,411 to 64,159) after.
  - Seen on another machine the same day, before: 33,300 a second in a project of 50
    actions, 19,800 in one of 900. What holds a late route near an early one is a test that
    counts the work (`src/dte/route_table_test.zig`, `packages/ts/test/routing_test.ts`).
  - [ ] Rust's SDK still tries each route in turn (`packages/rust/sdk/src/route.rs`,
    `route_find`). Give it the index too, and measure it at 900 actions.
  - Not measured: saves, pages of two trips, and an address no route has (its connection
    is closed after each answer, which hid the lookup: 3,186 a second in every server).
- [ ] **`check` makes up 6,400 requests whatever the project's size**: about 6 an action at
  1,000. Let the number grow with the actions, and say what it costs in time.
- [ ] Not measured: Rust, Zig's `dev` and `check` at 1,000, the rate of writes.

## Refusals held against the adapter rule (owner, 2027-01-01)

`packages/kit/ADAPTER.md`, "whose code it is": a way of writing is refused only when it
would break a promise.

- [x] Ask the rule's three questions of every refusal the three languages give for how a
  handler is written. Found: 38 that are too wide, nearly always because the build reads
  only one way of writing. TypeScript is refused most.
- **What should be refused and is not comes first:**
  - [x] **Zig: a handle could build SQL from what a visitor typed.** Such code no longer
    compiles (#277).
  - [ ] Zig and Rust: SQL in a helper is not checked against the tables.
  - [ ] Rust: a handler may read the clock or a file, or sleep, so a request replayed may
    answer something else. Nothing refuses it and no page says so.
- [ ] The small ones that protect nothing: a plain comment between an annotation and its
  function; a parameter only called `worker`; a call written over two lines; `while (true)`
  that returns; the order of a prefetch's names; a number of rows from a variable; type
  parameters; `import type * as`; the file's own function called `fetch`.
- [ ] The middle ones: `db` by its place and not its name, a list of values in a constant,
  Rust's file layout, `render` in a file of its own, markup that is joined.
- [ ] The messages that stay each say which promise is at stake.
- SQL in a constant stays refused in TypeScript (as ruled 2026-12-22). The owner, 2027-01-01:
  "I'm afraid of allowing the constant because that would create extra work on all the
  scanning ... Are we opening ourselves up to bugs from our compiler?" The build would have
  to trace a name back, and one traced wrongly checks another SQL than the one that runs.
  Looked at again only if the server itself refuses SQL the build did not read.
- [ ] To settle with the advisers: whether a catch-all in `render` answers a status (Rust
  says yes, the others no), and whether `db` may be handed to a helper in every language.
- [ ] Rust: a row's type from another file, signals lent with `&`, a list in `html!`, any
  whole number as a query's value (checked when given), and `?` in a worker with
  `RunFailed`, which says the line. Later, with the change those calls are already owed:
  data handed over the same way in both of a worker's calls.

## What designing Kissly's own compiler found (2027-01-01)

- [ ] A large Zig project's actions stay one program; only the compiling is split (a
  TigerBeetle engineer's advice). First: no action's code depends on all the others.
- [ ] Four things a build writes do not come from the facts yet: the code that joins a Rust
  action to its SDK, the browser's copy of the handlers, the list of files the server hands
  out, and the part of the project file about tables and files.
- [ ] Making the facts of a project walks every annotation once for each file, three times a
  build. Small at 900 files; one pass, before a project of 4,096 is promised.
- [ ] A server lives on when its `kissly dev` is killed.
- [ ] Nobody can ask what a build that was refused or killed left behind.
- [ ] Of 364 kinds of build error, building a project reaches only about 75: why not the rest?
- [x] In the compiler's application, a wrong piece of a text ends its own build and no later
  one, and a source of several pieces is hashed before anything reads it (#289).
- [ ] **A first build sends about five requests for each file**: 4,508 for 900 files, where
  about 910 would do. The source and its facts of most files fit one request together, and
  `name_files` can say which texts are hashed already. After the application hands back the
  project's files, and before `dev` uses it. The counts test shows it fall.
- [ ] **The application refuses a project whose facts pass 150,000 bytes** (`too_large`), some
  hundreds of files; the scanner builds it. The seal is given every fact in one action. Make
  it several actions, or make the plans inside the application. Before `dev` uses it.
- [ ] A build with nothing changed asks 8 requests, and 3 would do: the seal is asked first,
  and a generated file is fetched only when its hash is another.
- [ ] The application is given every source again when one changed, for the same reason the
  counts test says: its own reader is not wired in yet. After that step too.

Found by writing the application itself (`packages/compiler/FINDINGS.md`). Mend in the
next SDK batch; any project meets them:

- [ ] **An `INSERT` joined from two texts is refused** when the second begins with `SELECT`
  (`handle_sql_not_write`): part of a statement is taken for a statement, so where the line
  is broken decides whether it builds.
- [ ] **A text in a plain Zig unit test is held to a page's rules**: `"a<b"` in a `test`
  block is refused as markup cut inside a tag (`client_literal_ends_in_tag`).
- [ ] The guide does not say that a route's data is counted as JSON against `body_max`, so a
  body that fits can still be refused; nor that bytes are given as `t.Blob` in Zig; nor
  where an action takes more memory than its stack holds.
- [ ] **A program that sends a request in two writes waits for the system's timer** on every
  request but a connection's first: the server acknowledges the first write late, and the
  sender holds the second until it does. Our own build met it, and now sends one write. Any
  other client that keeps its connection may meet it: look whether the server can
  acknowledge at once, and what that costs, measured by the rules.
- [ ] **`kissly check` did not find an assert two requests could reach**: the second has to
  name the hash the first was saved under. Its random requests could use again a value an
  earlier request sent. A reviewer found it, by reading.

## Zig: SQL that no one file writes out is not held to the tables (2027-01-01)

SQL in a Zig project is known when it is compiled (`statement.sql_known`), and the
build reads what a file writes out, in an action and in a helper
(`src/annotation_zig_helpers.zig`). Three forms compile and are not read, so a table
that does not exist is found when the action runs:

- SQL given to a helper: `fn save(db: *t.Db, comptime sql: []const u8)`. The build sees
  the helper's `db.execute(sql, ...)` and not the texts its callers give.
- A part that is in a constant of another file.
- A call on a database that is `anytype`.

- [ ] Ask the compiler, which has every text whole: each call could leave its SQL in the
  program, in a section of its own, and the build prepare what it finds there. That
  covers all three with one reader, for no reader of ours follows Zig across files. Its
  cost is one small function compiled for each statement: measure a project of 1,000
  actions first.
- [ ] A write in a Zig helper that can miss and says no rows, `.{}`, is not refused
  (`write_rows_unstated`), nor is a refusal after such a write. An action's own is.

## Kissly as one service in a large company's system (owner, 2027-01-02)

Asked: "Make sure in the to-do there's a spot for a stress testing if Kissly can be a
microservice to a large enterprise system". Nobody has tried it. Kissly was made for pages
that people open; here other programs call it, all day, and it calls them.

- [ ] **Write down first what such a service must do that Kissly does not.** Known already: it
  answers in HTML only (`roadmap.md` has the idea of answers in JSON, with no
  form chosen); a failure is told with the status 200; a caller is a visitor with a cookie,
  not a program with a key (`webhooks.md`); one machine holds the data, so the service stops
  while that machine is updated or lost.
- [ ] **Then the stress test**, on rented machines by the measuring rules, never here. A
  stand-in for the company's system calls it, and it calls slow and broken services:
  - many callers on connections they keep, a steady load for a day, then ten times of it;
  - the same request sent twice, late, and in another order: nothing is done twice;
  - a service it depends on slow for an hour, then gone: pages and other saves go on, and
    the work that waits is bounded and is done in the end;
  - an update, a kill and a full disk under load: no save that was told "done" is lost, and
    how long callers wait is said;
  - what their tools ask for: is it alive, its logs and numbers, a trace across services.
- [ ] The end is a page that says plainly when Kissly fits there, when it does not, and with
  which numbers. What is missing becomes an entry of its own, for the owner to rule on.

**Sooner (owner, 2027-01-02):** the list and a short form of the test, an hour in place of a day,
by 3 January. The day-long run and what is missing come after the first outside person.

**The short form ran the same night** (an hour on a rented machine, about a million calls): no
save that was answered was lost, done twice or mixed with another, through a slow, deaf and
dead service behind it, two kills of the server, an update with a migration and a full disk.
42 checks of 43 passed; the other was the test's own, a caller that gives up sooner than the
two minutes the disk was full. What came of it:

- [ ] OWNER: four things that a platform team names first, each needs a ruling: a failure
  is told with the status 200; an action is not told which program calls; there is no
  address that says the server is well; a lost machine means the last backup.
- [ ] A reference that a page shows while the disk is full cannot be looked up: the server keeps
  the first such failure and counts the rest, so that they do not push out every other
  one. Right, and nobody is told. Leave the reference off that page, or say it there.
- [ ] Before the day-long run: a caller that waits longer than the longest thing that is broken.

## Work done once on the data that is there (owner's questions, 2027-01-02)

Asked: "Sometimes applications need to process data as a one-time thing and save it into the
database as part of a software update or a migration. Do we have a clean way to do this"
"where the entire framework sees what happened as well?". What SQL can say goes in a
migration today. What needs code is a cron that takes a few rows a run until none is left.

Judged the same night by a designer, who ran three cases with a kill, restarts and saves
arriving: **no new primitive is needed.** A cron that marks its rows in the same save repeats
nothing and skips nothing already.

- [ ] OWNER: agreed that there is none, and a guide section instead? Advised: yes.
- [ ] One guide page for it all, by the question "when should this run?" (owner, 2027-01-02:
  "Maybe the guide should be routine tasks and setup"; advised: "Routine and one-time tasks",
  as "setup" reads as installing). Every so often: a cron. Once, as a version starts: a
  migration, a new site's first rows too. Once, over everything there is: a migration's list
  and a cron. When somebody asks: an action for staff. `cron.md` becomes a part of it. Drafted, each example run:
  [draft_routine-and-one-time-tasks.md](draft_routine-and-one-time-tasks.md).
- [ ] Its part about work over everything there is (drafted):
  - the migration makes the list of what was there, as nobody else writes at that moment;
    a cron works it off, a few rows in one save, and says "cannot" of a row it cannot do;
  - one write with `json_each` changes 500 rows, where a write a row does 20 a second;
  - a place in a table is its `rowid` or a number that only grows, never a time;
  - when the rule changed half way, a next migration puts the rows back on the list;
  - a later version deletes the cron and the list.
- [ ] Nothing says that the code changed half way: some rows are by the old rule and some by
  the new. Found by running it; only the guide's sentence guards it.
- [ ] A cron whose workers have no place writes two warnings each run. For one that mails
  thousands that is the normal state. Say it once, then count.
- [ ] Nothing shows a cron that goes well: its last run, how many, whether it waits longer.
  A line in something that exists; a new command would be the owner's.
- [ ] A recipe, **"keep what happened beside what is"**: one action saves the event and its
  result together, and a migration can make the results again from the events. For totals and
  reports, not for what a person was already told. Offered to the owner, not ruled.

## Small ones, found while building (2027-01-01)

- [ ] **One queue for the heavy runs of every worktree on one computer** (owner, 2027-01-02: "Is
  there a better way to run many builds on this processor"). The gates and the whole test
  steps take a turn from one lock, so two never overlap by accident and the processor does not
  run at its heat limit. Who waits is told for whom. A run that dies gives its turn back. Then
  see whether the longest runs belong on a rented machine instead.
- [ ] **Kissly's cache on a user's computer never shrinks**: 42 GB in `~/.cache/kissly`
  after a few weeks here. It should clear what was not used for a while, by itself.
- [ ] **One `.zig` helper in `src/` turns TypeScript's build off**, and nothing says so
  (`many-languages.md`).
- [ ] **A server told to stop took over 5 seconds once**, under load (the test "a stop
  for an update answers every save, or never began it"). The test should say the time
  and what was still open.
- [ ] **A build error about a file's ending says `.ts`, and speaks of JSX, in every
  project** (`annotation_folders.zig`). Say the project's own ending.
- [ ] **Some errors are named for one language** (`zig_handle_left_out`,
  `worker_names_zig_action`, `action_in_two_languages`). Neutral names.
- [ ] `annotation_audit.zig` says asserts are not listed for Zig only; Rust's are not
  either.
- [ ] **In Rust and Zig, a render whose page is not named `page` loses its client
  code.** With `render(ctx: .., p: &mut Page)`, the calls `p.run(..)` and `p.sig(..)`
  are not read (`client_literals_rust.zig`, `method_read`; `client_literals_zig.zig`,
  `call_read`), so the code is not compiled, the build says nothing, and the browser
  refuses it. TypeScript refuses the name (`render_page_not_named`). Mend it by reading
  the parameter by its place, not by its name, in every language: not by refusing the
  name in two more. It waits for the same change to `db`, among the refusals that are
  too wide. Asked 2027-01-01, from the review of the Rust adapter.
- [ ] The page of build errors shows another language's "help" and not its "why".
- [ ] **`sql_parameters_not_list` can show the wrong line to write.** For a list that
  comes from a function, `stock_values(a, b)`, it shows `[stock_values(a, b)]`, a
  list inside a list. The right one is `[...stock_values(a, b)]`.
- [ ] **`check` says "nothing went wrong" where nothing could have shown it.** With the
  tests of the shop's `cancel_order` taken out, three planted mistakes passed 6,400
  random requests, with only a "never reached" note. One assert before the write, and
  `{ rows: 1 }` for `"any"`, found all three. To decide: the guide shows this, or
  `check` says that an action's writes have nothing that checks them. One action only.
- [ ] A missing C linker is said in Rust's compiler's words: ask for `cc` as for cargo.
- [ ] The kit counts 61 calls that are kept exceptions as "not met": show them apart.
- [ ] Rust, what is left after its first release: packed files (after "Files: an SDK sends and
  fetches them itself", above), `kissly benchmark`,
  `leave_behind`.

## Asked for in the last week of 2026, and written nowhere until now (2027-01-01)

Found by reading every message of the owner's since 25 December.

- [ ] **A sign-out ends the sign-in, also for a copied cookie**, and the developer says
  how long a sign-in lasts: [sign-out](sign-out.md).
  - [ ] **When it is done, its page in the guide** (owner, 2027-01-01: "document to-do for
    when the cookie primitive is done"). `../guide/sessions.md` then says, each with its
    code in every language: signing in and for how long, signing out, what becomes of a
    copied cookie, signing a person out everywhere, and what the cookie holds and never
    holds. The example shop's sign-in is the code it shows. Not before: the cookie itself
    is not started.
- [ ] **The landing page's numbers are measured.** Its 3 hours against 10 minutes, and its
  50 and 92 percent, are made up; the owner asked for stand-ins on 2026-12-27. With the
  Next.js comparison, count both: how much of an agent's work is business rules; and, for
  the same faults in both applications, how many were made to happen again, the time
  to a tested mend, and how many came back.
- [ ] **A wrong answer on a live site can be played back.** Today a live site keeps what
  failed, and of what went well only what was saved. The gap, what it should be and what
  to settle with both advisers: [recent requests](recent-requests.md). Then one
  proposal for the owner.
- [ ] **Does the compiler keep its facts in one SQLite file and read again only the files
  that changed?** The owner, 2027-01-01: wait for the experiment and the advisers, then
  settle it without asking. The result goes in `../internal/experiments.md`.
- [ ] **Facts are made in one pass over the scan** (the facts' designer, 2027-01-01).
  `project_of_scan` walks every annotation for each file, and every handle's statuses for
  each handle; `scan_of_project` finds each file by comparing paths. That is the square
  of the files, three times a build. The annotations come file by file, so one pass does
  it, with an assert of that order.
- [ ] **One small change more for the comparison of two builds** (the facts' designer, 2027-01-01):
  an edit of a route's file alone that takes its action from one trip to two, built again from what
  was read before. The prefetch is in another file, whose own facts must have the same hash as
  before, while what the server runs for it is gone. The comparison itself is `test-compile`, when
  it is there.
- [ ] **The guide says where the state of one tab goes** (owner, 2026-12-31: "all tabs get
  their own id?"). A filter goes in the address, an open menu stays in the page, a
  half-finished order is a row with its own id. Never one "currently open" for each
  person: with two tabs it saves to the wrong one.
- [ ] **What of Linux's `io_uring` we do not use**: one request for many accepts and
  receives, and sends without a copy. Each measured alone, with TigerBeetle's new
  event loop.
- [ ] Essay: types catch typing mistakes, checks guard the business (owner,
  2026-12-31). A draft was made; its title is the owner's. OWNER: a second draft,
  "Types don't know your business", was shown 2027-01-01; which line does not sound like
  you? Published only when they say so.
- [ ] **The site tells us how many open and how many finish each essay** (owner,
  2027-01-01: "Yes to us"). Totals only: the essay's name and which of the two, with no
  name, cookie, address or id kept. The page already knows both (`essay_read` in
  `site/docs/template.html`); missing is a place that counts. `site/docs/STRUCTURE.md`
  says today that nothing is sent: that changes in the same commit.
- Parked by the owner, 2026-12-29, not to be raised: the essay on intertwined logic.
- Later, only asked about: one standby copy of the server that takes over when the
  machine dies; and a worker that says how many of it may run at once.

## Languages in the scanner: a rename, when no branch is open (2027-01-01)

Found while Rust was added. Two words of the scanner's table of languages
(`LanguageAdapter`, `src/annotation_scanner.zig`) say something else than
they are used for. It is about 85 places, so it waits until no branch is
open, and is then one change with nothing else in it.

- **`runtime` says how a file's text is read, not where its code runs**:
  `native` is "read by patterns", `sidecar` is "read as TypeScript's
  statements". A third language is neither. Rust is entered as `native`
  with the flag `Annotation.zig_in_process`, whose name is wrong for it.
  `runtime` should say where code runs and nothing else, the flag be named
  for what it asks (`beside_server`), and each language name its readers in
  the table. About 60 places read the one and 25 the other.
- **A `native` language must give patterns for handle and render** (an
  assert when the scanner is compiled), and Rust's are used by nothing: its
  statuses are read from its enum, and its compiler holds its render. With
  readers named by the table the assert goes.

The scanner's file is within a kilobyte of tidy's limit for a file: move
the table out of it in the same change.

## Two small ones (2026-12-31)

- [ ] **"File not found" says which file.** The command's error does not name the
  path, so a failure seen once under load could not be explained.
- [ ] **`kissly check` tries the DEL character** in the text it makes up
  (`check_random_steps.zig`, `specials`). It was let through to a page until
  #244, and `check` could not have found it.

## Case studies: Kissly beside what people use today (owner, 2026-12-31)

The same kind of agent is given an application on Kissly and one on another
framework, and what it does on each is compared and written up.

- [x] **One sample application, built on Kissly and on Next.js** (owner, 2026-12-31): the
  studio's booking site, from one brief and 59 rules. Both were built that day, and a sealed
  suite of 76 scenarios ran twice on each. Kissly held 72 and Next.js 73. Rules really broken:
  two and one. Both give half the money back in the exact second a day ahead; on Kissly alone a
  copied cookie outlives a sign-out. Kissly's builder took 99 minutes and 334,000 output tokens,
  Next.js's 66 and 265,000. One build each: a gap this small is chance, and nothing is quoted.
- [ ] **Both built again from scratch, later** (owner, 2027-01-02: not taken up again, "maybe we
  run it from scratch" later). After the sign-out is mended. Each is some 5,000 lines. The brief,
  the rules and the suite are kept, and the suite's own four faults (A13, R14, R17, R51) are
  mended first. Built twice on each side before a number is told.
- [ ] **The first study: an attacker on each.** Is it as successful on both, and
  what differs in how it thinks: what it takes as given, what it has to read,
  where it cannot see? Somebody else judges. Never
  run.
- [ ] Speed of the two on a rented machine, in turn: Next.js was never measured. Express and
  Fastify were (`../internal/experiments.md`), before the server's work of 31 December.
- [ ] Later on the same pair: a change asked of both, and what the
  repair application is for in `roadmap.md`, "Experiments and trials".
- [ ] A fixed shape for all of them: the question, what counts as success
  written before the first run, what it cannot show, the numbers, and where
  Kissly is the worse of the two.

## A whole application on an ARM machine, before we say ARM works (owner, 2026-12-31)

ARM is the kind of processor in newer Macs, the Raspberry Pi and some cloud
servers. It is looser than x86 about the order in which one process sees
another's writes to shared memory, and the hand-off between the server and a
sidecar rests on that order: a mistake can stay hidden on x86.

Every change already runs on GitHub's ARM machine: the unit tests, the
simulations, the hand-off's own checks and, from the core's step 4, the
transfer test between separate processes (`ci.yml`, `test-arm64`). What has not
been tried there:

- [ ] `zig build test-project`: a project made, built, run and tested whole,
  with TypeScript's side.
- [ ] The example shop under load for an hour or more, with the server, the
  request process and a worker killed and started again. Every save that was
  answered is there once, and no page holds another visitor's data.
- [ ] A fresh attack on the core on that machine, as each step had on x86.

After core step 6, and before anything of ours says that Kissly runs on ARM.

## Move the repository to an organization, for GitHub's merge queue (owner, 2026-12-31)

GitHub can line up finished changes, test them joined, and merge only what
passed. It does so for an organization's repository and not for a personal
account's. Both advisers say to move soon. Until then one session lands the
changes, by hand and with a script.

- [ ] Make a free organization and move the repository there. It stays public:
  a private one needs GitHub's expensive plan for the queue, and pays for the
  machines, at about 250 minutes a full run.
- [ ] Before the move, list what names the old address: the site and its
  domain, the install script, the CI's keys and environments, the changelog's
  links. GitHub sends the old address on; keys and Pages have to be checked.
- [ ] Turn the queue on, one run at a time, require `core-pipeline`, and refuse
  a direct push to main.
- [ ] Remove our own landing script.

## `kissly benchmark`: 337 requests failed once, and nobody knows why (2026-12-31)

One run said "the mix: 337 requests failed when played (round 4)". It did not
happen again in 165 rounds of each version on a quiet machine. The benchmark
refused to judge, as it should; the failures themselves are not explained.

- [ ] When it happens again, keep both servers' logs and failure records and
  find the cause. A failure of the server's under load would matter far more
  than the benchmark.

## Sidecars: one that can be used first, then finished (owner, 2026-12-31)

"Can we get some MVP and defer the thorough", and that evening: "we are going
a bit too deep for my liking still. Let's recalibrate." So the Zig sidecar
and the kit are stopped where they are, and one small thing comes next.

**Zig is in** (#256, 2027-01-01): a whole project, with requests, sessions, live
pages, workers, crons, packed files, `new`, `dev`, `check`, `repl` and `replay`
(`../guide/zig.md`). It works and is not official.

**Later, each when somebody needs it** (not checked again after #256, but where
said):

- [ ] Zig: a stand-in clock for a worker under `check`, and a packed file there
  (the changelog says both are missing).
- [ ] Zig: compiler messages and stacks that name the developer's own file;
  `.zon` imports, `@embedFile` outside `src/`, and a print whose text is in
  another file.
- [ ] The kit: `everything`, an app that uses each thing once, and its `benchmark`
  rule for Zig.
- [ ] TypeScript: a route parameter that is not in the match line is refused
  by the build, as in Zig.

**Smaller adapters**
(the owner, 2026-12-31: worried that each one is 10,000 more lines).
TypeScript's is 10,500 lines and Rust's 12,100, without their tests. Each
writes again what is the same in all: reading a CALL, writing an answer, JSON,
random values, limits, replay.

- **The rule:** "making the bridge too chatty could kill performance" (the
  owner). At most one call into the core to take a request and one to give its
  answer, and never one for a field, a row or a query. The core checks the
  message once and says where each part is; the adapter reads the bytes there
  itself. What would need more calls is generated in each language instead.
- **First:** reading the CALL only, in TypeScript, where a call into native
  code costs most. Measured alone first: one message read the old way and the
  new, the same recorded messages from small to large. Slower means it is not
  done. Then the whole server on a rented machine, before it lands.
- **The kit** then replaces what each adapter's own tests repeat.

**Problems found on the way, not mended:**

- [ ] An idle TypeScript process uses 3 to 4% of a processor: it looks for
  work every millisecond. `one-core.md` has the mend and its aim.
- [ ] Under attack, good visitors waited 1 to 5 seconds in about one round of
  five, with and without answers sent together. Suspected, not shown: each
  refused large page writes a log line and a failure record from the
  server's loop, and the disk was busy. On a quiet rented machine the longest
  was 9 ms in 20 rounds, and 77 ms with the disk kept busy: a slow disk does
  reach visitors, the seconds did not come back.
- [ ] `db.execute`: options given as a variable on a plain INSERT skip the
  count of parameters; `db.execute(sql, [], {}).expectRows(1)` gets two
  errors, and so does a write with two arguments whose SQL is no literal.
- [ ] A signal given an object or a list is no longer shown in the editor;
  the build or the page's render says it.
- [ ] The quick gates do not run the end-to-end tests, so a change to what a
  developer writes can pass them and fail on GitHub (twice on 2026-12-31).
- [ ] Rust owes TypeScript's five changes of #250.

## The scanner stopped once in `test-kit`, and nobody knows why (2026-12-31)

One run of `test-kit`, on a computer under heavy load, failed because the
scanner ended with an internal error. Alone it passed, and 6,000 more tries
did not bring it back. The cause is not known. The message did not quote the
scanner's own words, so nothing was left to read.

- **Next time:** the kit's second part quotes the error and keeps the run's
  files for a day in `.zig-cache/tmp/kit/_kept`. Read those first.
- **Done when** the cause is found, or the kept files show it was the
  computer and not the scanner.

## A long test whose right answer comes from git (2026-12-31)

The owner wants to test Kissly hard as a deterministic state machine: a
program outside reads files and passes them to actions. The load chosen: the
actions work out git's own hash of this repository's tree, from the files'
pieces up to the root, and the answer must be git's.

- **The program outside:** sends the pieces from many clients in an order a
  seed gives, sends again what was not answered, kills the server at random
  and starts it again.
- **At the end:** the hash is git's, `kissly replay --all` finds no
  difference, and a run with another seed leaves the same rows.
- **What it is for:** a save lost, doubled, or kept after the client was told
  nothing changed, and bytes damaged on the way, with the real server,
  sidecar and disk. It needs no new primitive.
- **What it is not:** it meets bad luck and cannot repeat it, so the
  simulation stays the better finder. Workers, crons, live pages and
  sessions are outside it.
- **Second stage (the owner, 2026-12-31): the files go through `pack`,** kept
  in the local folder `kissly dev` already uses. A worker reads each whole file
  and an action saves its hash. That adds uploads and workers to the test, and
  the size of a file no longer matters. The first stage stays, because there
  every byte passes through a request, an action and a row, and is replayed.
- **The other half: actions that cheat** (the owner, 2026-12-31: the job is
  forced determinism). Git's hash shows that honest actions are right. Beside
  it, one action for each way round that
  `../internal/decision-handler-determinism.md` lists as not caught: a value
  kept between requests, a file read, `process.env`, another road to the
  clock. Each is refused by the build, stopped when it runs, or found by
  `replay --all`. One that none of the three sees is a gap to close.
- **Check first:** whether a body carries a file's raw bytes, and whether an
  action may hash.

## Running actions in a disturbed order: tried, not built (2026-12-31)

A prototype of `check` let time pass, repeated actions and mixed two people's
steps, to find mistakes that lie between two actions. On 24 such mistakes it
found none, and neither did today's `check`. Nothing in the applications
notices the harm, so more orders do not help. Asserts do: with many more of
them today's `check` went from 2 to 11 of 40. An agent that reads the code
found 16 to 18 of 21 in three minutes.

- **Look again when** asserts notice such mistakes and random requests still
  miss them.

## Our own tools as Kissly applications (the owner, 2026-12-31)

We are our own users (`../internal/mission.md`), so these matter. In order:

1. **The long test whose answer comes from git**, above.
2. **The program that runs our fuzzers** day and night: a cron picks one, a
   worker runs it, an action saves what broke. A fuzzer may take 30 minutes
   today and a worker 10, so its runs become shorter. If it breaks, only the
   fuzzing stops. It waits for the other two things it needs: round-the-clock
   fuzzing, which the owner put off, and a first outside person.
3. **Kissly builds Kissly**, below: the far end, and an idea only.

What was awkward in each is written down as a gap, and mended.

## The idea: Kissly builds Kissly (the owner, 2026-12-31)

What it would take for a Kissly application to run Kissly's own build.

- **Two new primitives:** a file named by its content, kept beside the
  database; and a step, a worker that runs one program in a closed folder
  which holds only the files it declared.
- **The shape:** the steps and what they wait for are rows, actions add and
  finish them, workers run them. Each release builds the next one; the first
  build is plain `zig build`.
- **What it gives:** a failed step run again on the same files, no step done
  twice, a live page of the build.
- **Why not now:** the work would be in workers, which are not replayed; a
  closed step cannot use the compiler's own cache, so saving one file would
  be several times slower (estimated); and a broken Kissly could not build
  its own mend.
- **What to take from it now:** a failing step of our build, kit or benchmark
  names its inputs by their content and keeps them.

## Two places built ahead of need (2026-12-24)

Noted with the owner the day escaping was caught running ahead of what
was wanted ("Document the two more awkwardness"). Both work and are
tested; neither is to be torn out. They are written down so that the
next change to either starts from "what should this feel like?" and a
real page, not from more rules.

**The build's selector check.** `src/client_selector.zig` (about 400
lines) and `packages/vectors/selector_vectors.json` refuse, at build
time, a literal selector in `page.html(markup, { append: selector })`
or `page.remove(selector)` that no browser reads. The browser refuses
the same selector at run time, at the piece's turn, with a clear
message, and the build check is conservative besides (it passes
`:is(a]`, which only Firefox refuses). Candidate for removal in the
later cleanup of the `page` calls: keep the run-time refusal, drop the
build's copy of the browser's grammar.

**Live pages.** The rules are detailed and built (places per visitor,
fair turns, the gap between renders, backoff, what an action may draw
on a live page), and the first real page moved onto the framework's
own client (`get_order.ts`, `retry_payment.ts`) still came out
awkward:

- An action's markup is ignored on a live page, because the stream
  draws the whole body. So the answer had to be a signal, and each
  status message is written twice: once as markup, once as a signal
  (the `answer(ctx, page, message, markup)` helper).
- A second decline looks like nothing happened: the re-render is the
  same as the last, and an unchanged page is not sent.
- The engine's own line, "This page is not receiving live updates.",
  is fixed text the page cannot word or place.
- A live page can never update, without a word (found 2026-12-25, when
  Datastar was deleted). The build adds the engine only to a project
  that gives it something to do (`{{ }}`, an `onclick`, a
  `<script type="kissly">`, a `page.run`). A project with `// live` and
  none of these serves the page once. The live guide says so; the build
  does not. Either `// live` counts as a use of the engine, or the build
  refuses it.

- What would make it cheap, noted 2026-12-27 for when it is picked up
  again. Neither is measured. (1) After a save, run only the page's
  queries, which the server mostly can without the handlers, and stop when
  the rows are the same: that takes away most of the cost of watching a
  whole table. (2) A page that reads neither the visitor nor the user is
  rendered once and sent to all who have it open. What stays is the cost
  of each save times those who watch, so the promise is narrow: a small
  piece of a page, of saved data that changes now and then
  (`site/docs/recipes/chaining-actions.md` uses it so).

The owner has parked live ("ignore live for now"; live may be switched
off). When it is picked up, settle these four on a real page before
adding any rule.

The form it should take is proposed in `live-element.md`: the word goes on
an element. From the owner's questions on 2026-12-27, for the same time:

- The guide opens with when to use it, before any syntax: something
  changes while a person looks, they did not cause it by a click, and
  they would act differently if they knew. In short: if people press
  refresh, make that piece live. So: waiting for something, shared work,
  a page left open and watched. Not what a person's own click changed,
  reading, or a form. And: live shows, it does not protect; the action
  checks the row itself.
- The guide teaches one small live piece on an ordinary page first, as
  the recipe does, and a whole live page second. The whole page is the
  easiest to write and has most of the traps.
- Markup an action could not draw, because a live piece owns the spot,
  is said on the page itself in `dev`, with what to write (the spot
  outside the live piece, or a signal in it). It is only in the
  browser's console now.
- Measure how many streams a server can hold. 64 is what keeps a public
  page from being live.
- To try: an agent is given the docs and asked for something that
  updates by itself. Which does it write, the piece or the page, and
  what trips it up? Only then ask whether the small piece must be easier
  to write.
- Live stays: built, off by default, taught for those uses only, and
  given no options. The guide names polling as the choice for a public
  page with a crowd: a timer in the page that calls the same small action
  without `// live`. Try that before it is written down.

## Memory written for every request: what the slot buffers leave (2026-12-25)

A build with safety writes a pattern over every `undefined` it stores,
so whatever is large and written whole for every request costs its size
each time. The slot's own buffers and the message are out of the slot
(`PipelineSlot.Memory`). Left, none on the path of a project with no
Zig handlers but the second:

- [ ] The native prefetch cache (`PipelineSlot.cache`, 14,288 bytes for
  the Zig shop, 4 for a project with no Zig handlers) is in the slot and
  written by its reset, and is passed by value to a native `handle` and
  `render`, as the message is. Moving it needs the native handler
  interface changed (cache and message by pointer). The slot's size
  bound names it (`slot_size_max` in `server.zig`).
- [ ] `param_buf` and `value_buffer` (`server_prefetch.zig`,
  `prefetch_params.zig`): 4 KiB locals for every query of a prefetch.
  Measure before changing them.
- [ ] The server's own scratch buffers (`wal_scratch`,
  `wal_record_scratch`, `native_dispatches_buf`, `render_scratch_buf`)
  are written only for what is used, and nothing asserts that one user
  holds them at a time.

Found while giving each line of `src/write_ledger.txt` its reason
(`docs/internal/decision-bounded-work.md`):

- [ ] A handle that dispatches a worker writes about 29 KB for each
  dispatch, whatever its body's size: `PendingDispatch.init` fills an
  entry of 8,432 bytes and a name of 4,097, copies the 8,416 out, and
  `PendingIndex.add` takes it by value, 8,416 more. Built in its place
  in the index, it would write what the dispatch holds. The one large
  write of a fixed size on the path of a request that is served.
- [ ] `engine_event_write` (`failure_page.zig`) fills 44,622 bytes for
  each refusal or failure told to the engine, room for a development
  section that production never writes.

## Escaping in a render: after the alpha (owner, 2026-12-24)

Deferred again by the owner on 2026-12-26, asked whether it belongs in
MVP 2.0 now that the shop's home page has forms: "I'm ok with deferring
safe text".

Owner: "the escaping just seems too confusing. I want it to feel like
jsx", then "Can we defer excapijg for later? And keep it out of
alpha?" Then: "No pages are in prod so there's no risk of taking out
eac" (`esc`). So the alpha ships with no `esc` in the examples, the
scaffold or the guides, and with nothing escaped: a value a render
interpolates reaches the page as written until this is built. The
guides must say so plainly. **Done, 2026-12-24:** every `esc` call is
out of the example shop, the scaffold, the client's stand-in pages and
`docs/guide` (holes are plain `${x}`); `esc` is no longer exported and,
used by nothing, is deleted with its test; `after-a-write.md`, "What a
render writes", says the alpha escapes nothing. Left for the work
below: the Zig build's own tests and fuzzers still write `${esc(v)}`
holes in the source text they feed the build (the build reads a hole
as opaque whatever its call), and `pages_test.js` carries its own copy
of the encoder to check the build's half of the rule.

The goal, in the owner's words (2026-12-24): "I don't want the esc I
want it to feel like the ideal world" out of sight, out of mind, "But
deferred". So the end state has no `esc` in a developer's source at
all, and the alpha's source already looks that way.

The shape to build then (proposed, not ruled; the owner's "I want
niceties like this" was said of it):

- A template string that starts with a tag is markup. No `html(...)`
  wrapper and no `esc`: the build rewrites the string so its holes are
  escaped and its result is marked as markup at run time.
- A hole holding a string or number is text; holding markup, it goes
  in as markup; holding a list, it is flattened (no `.join("")`).
- `page.html` refuses a string that is not markup. `raw(x)` is for
  HTML from outside the app, and the build lists every use.
- Refused by the build: a markup string that starts with text, `+`
  between markup strings, a string that ends inside a tag, a hole in
  an unquoted attribute, a tag or attribute name, `<script>`,
  `<style>`, `on*`, `style=`, `srcdoc`, a comment, `<template>`.
- `href`, `src` and the other URL attributes: the scheme checked at
  run time (escaping does not stop `javascript:`). The shop has one
  such hole today, the product image `src` in `get_product.ts`.
- A hole that is a whole `id`, `name`, `form` or `for` needs a static
  prefix: the engine places markup by id.
- `raw` refuses the engine's own markers (`data-k-`, `<!--k:`).

This is a security fix as well as a nicety. With nothing escaped, a
user's text can become markup. The page's policy stops injected
scripts and inline handlers, but the engine runs a compiled handler
for any element that carries the build's marker for it
(`data-k-h-click="N"`), with that element as `this`: injected markup
cannot write code, but it can run a real handler, and so a real
`action` call, with data the attacker chose. So the engine must refuse
its own markers in markup the build did not write, wherever that
markup comes from, not only in `raw`.

Owner, same day: "When we get there we can borrow ideas from other
frameworks." So start then from how JSX, Go's html/template, Jinja's
Markup and Python's t-strings do it, not from this list alone.

Three reviewers (two Opus, the architecture chat) agreed on: the build
inserts the escape, one escape plus refusals over escaping by context,
markup marked and returnable from a helper, each piece starting and
ending outside a tag. Two wanted an explicit `html(...)`; the owner
found that confusing, and "starts with a tag" answers their objection
to guessing (no SQL string starts with `<`).

## The site's essays: two of the first ones (2026-12-24)

"Hidden control flow" and "Two copies of the truth" went live short on
purpose (owner: "pick just a few key points... and just shoot for
them"). To do, at the same length:

- "Hidden control flow": give "code is written faster than anyone reads
  it" an ending of its own; today it is half a sentence.
- "Two copies of the truth": the opening ("wrong in one of them")
  invites "not if you sync them"; consider "will disagree".
- The closing line of both ("This is one of the problems that inspired
  Kissly") ends on us after an essay about the reader.

## The client's build: found by its second review (2026-12-23)

Fixed in that round: `src/client_build_review_test.zig`. Left:

- **What the import closure leaves** (`src/client_closure.zig`; the
  build now reads every file the handlers import by a relative path,
  in or out of the handlers' directory, and the copy that runs holds
  those files and no other code):
  - `kissly dev` watches the handlers' directory only: a change to
    a helper outside it (`lib/layout.ts`) is built at the next change
    inside it. Wanted: the watcher given the closure's directories.
  - A file that is not code and is outside the handlers' directory is
    not in the copy: a helper in `lib/` that reads `lib/mail.txt` by a
    path relative to itself does not find it. Such a file belongs in
    the handlers' directory, which is copied whole apart from code the
    build did not read.
  - A `tsconfig.json` that extends a package's (`@tsconfig/node22`) is
    not followed into the package: its `paths` would name the
    package's files. A link in the project that leads to code outside
    it is followed as the file system follows it.
  - `.tsx` and `.jsx` are refused by name (`client_import_no_grammar`):
    the grammar exists and is not linked, and markup in JSX is not
    what the build reads.
- **The URL a hole writes is the developer's to check.** The guide for
  the client (step 6) must say that a hole in `href`, `src` or `action`
  takes any URL scheme through `esc`; whether `esc`'s URL places should
  refuse a `javascript:` scheme is an open question for the owner.
- **The pages test's parser is parse5, not a browser, and CFO does
  not run it.** `client_page_fuzz.zig` writes pages as bytes and
  `packages/client/test/pages_test.js` has parse5 read every page the
  build accepted (`zig build test-client`, one random seed a run: no
  visitor's attribute on an element, no marker the build did not
  write, none it wrote read as text). parse5 implements the standard's
  tree builder; a browser that differs from the standard is not seen.
  CFO runs the fuzzer without the test (it has no node), so only the
  gates' and CI's seeds are read by parse5. Wanted: the test in CFO's
  loop, and a slower run in Chromium.
- **A tag the browser drops takes its handler or binding with it,
  silently.** A start tag the tree builder ignores where it stands (a
  `<caption>`, `<tr>` or `<td>` outside a table, a `<head>`, `<body>`
  or `<frameset>` in the body) is not in the page, and neither is the
  `on<event>` or bound attribute written on it: nothing runs and
  nothing is reported. The pages test counts
  these (about one accepted page in a hundred of its pages) and does
  not fail on them: nothing of a visitor's takes the marker's place.
  The build cannot know: it reads one literal, and whether a `<tr>` is
  in a table is said by another. Wanted, to be decided: in development
  the engine told how many markers the page was sent with (a count the
  render would have to carry), or the build refusing a handler on a
  table part whose table is not in the same literal (which refuses rows
  written in a function of their own, the common way to write them).
- **The markers are not authenticated.** Markup that reaches a page
  with `data-k-` attributes or `<!--k:N-->` comments kept (a
  sanitiser that keeps `data-` attributes, text written without the
  encoder) fires the page's own compiled handlers and texts, never
  other code. Said in `client-light-state.md`, "Left to the developer";
  the guide for the client must say it when it is written. Wanted, to
  be costed: a per-build or per-answer token in the markers.
- **The scanner still reads TypeScript by hand, in two places.** The
  client's build reads a handler file from tree-sitter's tree
  (`client_literals.zig`): what is a string, a template, a hole, a
  regular expression or a comment is the grammar's word. The scanner's
  checks of a handler's body do not. `annotation_body_checks.zig`
  (`CodeTokenIterator`, `skip_string_literal`, `function_body`) and,
  over it, `annotation_sql.zig` (`CallIterator`, `call_open`,
  `argument_read`, `literal_read`, `space_skip`) walk the bytes of a
  body, for Zig and TypeScript alike, telling code from strings and
  comments themselves (`annotation_handle_checks.zig` has a third such
  reader). What a regular expression holds is blanked for them before
  they read, from the tree (`annotation_code.zig`). What else they
  misread, each tried on 2026-12-28, and the first input of the set
  "Ordinary code, and a planted mistake behind it" (`mvp-2.md`).

  Refused though valid:
  - `` `${a ? `{` : ""}` ``, a brace in a template in a hole:
    `function_without_body`.
  - `` `${/* ` */ a}` ``, a backtick in a comment in a hole:
    `handle_return_missing`.
  - ``// it`s`` in a hole, the same in a line comment:
    `handle_return_missing`.
  - `a: for (;;) break a;`, a label: `handle_return_missing`.
  - `éfetch(1)`, a letter that is not ASCII before a word they look
    for: `outside_reached`.
  - `édb.execute(s)`, the same: `sql_not_literal`.

  - `new Date()` where the file has a class `Date` of its own:
    `outside_reached`. A call of an own function is known, a `new` is
    not.
  - `db` and its `.query(` on two lines with a comment between them, or
    with the second indented by less than three columns:
    `db_call_not_read`.
  - type parameters that hold a `(`, `<F extends (a: string) => void>`:
    `function_type_parameters`.
  - `const jobs = t.worker;` in Zig, `worker` under another name: a
    writing handle is found by the word. The same name is followed.

  Not seen by the build, and stopped at run time, in a handle under
  `kissly check` (the guard, `ambient.ts`, in the build's words):
  - `Date.now()` after a `//` comment that a lone CR ends.
  - `Date.now()` after a `//` comment that U+2028 ends.
  - `Date /* x */ .now()`.
  - `Date?.now()`.
  - `Date.now?.()`.
  - `Date["now"]()`, and `Math["random"]()`.
  - `(Date.now)()`.
  - `(0, Date.now)()`.
  - `D\u0061te.now()`.
  - `fetch(...)` after a lone CR, and `globalThis["setTimeout"](...)`.
  - `return "a_new_status";` after a lone CR: the sidecar refuses the
    status, as one the build did not read.

  Not seen by the build, and not stopped at run time either (the guard
  has no wrapper for a promise; the action answers `ok`):
  - `p["then"](f)`.
  - `p?.then?.(f)`.
  - `p.then(f)` after a lone CR.
  - `new /* x */ Promise(f)`.
  - `new (Promise)(f)`.
  - `new Promise(f)` after a lone CR.

  What they decide: which calls run SQL and with what literal
  (`calls_check`, the read and write sets), a worker's outcomes and
  uses, `async`, the nondeterminism globals, what a sidecar's
  `prefetch` declares. The two readers agree on a literal's value
  (both decode with `part_decode`) and can disagree on where one is:
  `client_literals.zig` marks a literal as SQL (`Literal.sql`) from the
  tree's `db.query(...)` call, the scanner checks the SQL it found by
  bytes. Wanted: for a sidecar file the scanner takes the function
  bodies, the calls and their argument literals from the same tree
  (the tree is already parsed once a build, per file), and the byte
  reader stays for Zig handlers only, where `std.zig.Ast` is the
  primitive. Not small: every body check and its tests name byte
  offsets of tokens.
- **tree-sitter-typescript reads `f<T>`x`` as two comparisons**, not as
  a tag function given a type: such a template is read as an untagged
  one (checked as markup and rewritten, where a tagged one is left
  alone). No project file writes it today.

- **Markers, left by the third round** (2026-12-23):
  - A handler in a `<template>`'s content is not refused by the build
    (a `{{ }}` there is): the engine listens to nothing in a template,
    and development reports the marker as missing when the template
    arrives in an answer.
  - An attribute written plainly in one hole of a tag and bound in
    another (`<p ${a ? ` title="x"` : ``} ${b ? ` title="{{n}}"` :
    ``}>`) is not seen as twice: the browser keeps the plain one and
    the engine then writes the bound value over it.
  - The page a navigation loads is not counted for missing markers
    (the engine has its tree, never its text); answers are.
  - A signal's literal first value is still JSON only
    (`client_sig_not_json`). The engine no longer reads it (the build
    copies it into the table), so `'x'`, `.5` or `0x10` could be let
    through as JavaScript; left as it was because the same value in a
    template literal has a second layer of escapes the build would
    have to decode exactly.
  - A `sig` after the script's code is still refused
    (`client_sig_not_first`), though no reader needs the order now.

## Review of the month's decisions (2026-12-11)

Two reviews of everything decided from 2026-12-04 to 2026-12-10: the
architecture chat, and an audit from TigerBeetle's principles that read
the code. The owner's instruction: use the best of both. What follows
is what came of it. The order before live updates is the plan; the
rest is deferred, each with why and what would start it.

### Before live updates (in order)

- [x] **Records that contradicted the code**, corrected (2026-12-11).
  From here each change corrects its own records.
- [x] **No worker dispatch without a working log; a handler's SQL
  cannot touch `framework_` tables** (2026-12-11).
- [x] **Sessions for TypeScript handlers** (2026-12-11). One signed
  cookie holding a visitor id and a user id; every CALL carries both; a
  handle answers `session: { signIn: id }` or `session: "signOut"`;
  protocol 11. The assertion a sidecar's session answer could reach is
  gone, and the fuzzer sends session changes and checks the cookie
  (`docs/internal/decision-sessions.md`).
- [x] **A deadline on sending a response**, counted as time without
  progress, not the life of the connection (a live stream stays open),
  and **the Datastar multi-line framing** (item below, "Multi-line
  HTML in a Datastar response"). Live updates holds connections open;
  a client that stops reading must not hold a buffer for good. The
  response pool's count (8) is revisited then. Done 2026-12-11. The
  deadline already existed: the kernel's `TCP_USER_TIMEOUT` (90 s, set
  on every connection in `io.zig`) aborts a response that makes no
  progress, the send fails and the buffer is given back; measured 92.5
  to 94 s for a client that stops reading and one that vanishes, with
  all 8 buffers held and freed (`docs/internal/send-stall-findings.md`).
  The count stays 8. Bounded 2026-12-26 (`connection_bounds.zig`): a
  client that keeps taking a few bytes, an idle keep-alive connection
  and one that sent half a request. The
  framing: each line of a page is its own `data: elements` line, and a
  Datastar page is checked by its size once encoded (`sse.zig`,
  `http_response.page_fits`).
- [x] **Failure outcomes counted**: how many requests ended in each
  framework failure page, by outcome, in the metrics the server
  already emits. With every answer a 200, this is the only signal.
  Done 2026-12-11: `requests_by_failure`, `worker_completions_by_failure`
  (since 2026-12-17 `submitted_by_failure`) and `cron_runs_by_failure`,
  each by outcome (`CancelOutcome`:
  nothing_applied, no_room, failed, no_log, violation,
  saved_not_shown), counted once per piece of work the server gives up
  on (`failure_count` in `server.zig`; `src/trace_event.zig` says why
  `unmapped` is not counted), emitted with the other metrics as
  `metric: requests_by_failure outcome=no_room value=N`.
- [x] **Live updates.** Done 2026-12-11: a route marked `// live`
  keeps a Datastar GET open and sends the page again when a table it
  read is written (`docs/internal/decision-live-updates.md`; for users,
  `docs/guide/live-partial-updates.md`, rewritten). First step: a randomized
  test with many mutations in flight, answered in any order, the
  committed writes replayed in log order into a serial model and
  compared with the database after each commit; a planted lost update
  fails it (`src/mutation_turn_fuzz.zig`, fuzzer `mutation_turn`; its
  clients, commit order and model are kept apart for the streams'
  test). Design rules taken from the reviews: requests, crons and worker
  completions notify through one point, after the commit, never from
  writes not yet committed; the race between a page's first render and
  its subscription is handled; signing out closes that visitor's
  streams; a reconnect is checked again.

### Approved, not built

In the MVP by the owner's word of 2026-12-07; each was investigated on
2026-12-05 and nothing has been built since.

- [ ] **A conditional prefetch, over two trips.** A prefetch whose
  queries depend on the request (a condition, several returns) is
  allowed and takes the two-trip path, the build saying so; the server
  sends each query's name back with its rows, so the second trip names
  the rows from this request's declarations and not from the build's
  list. A frame change in Zig, TypeScript and the simulated sidecar.
  The investigation and the measurements: below, "Investigated for the
  owner, 2026-12-05", "Prefetch: lifting the restrictions on its
  shape". Piece 3 of the syntax audit ruled prefetch since: read it
  first, and ask the owner where the two differ.
- [ ] **A database or log put back from a copy.** A start compares the
  log's lineage with the database's, which catches a log of another
  database. It does not catch two files of one lineage whose histories
  parted (one file restored without the other, a copy run elsewhere).
  What a start does with each case today, and the model:
  `docs/internal/decision-wal-dispatch-crash.md`, "Investigated:
  backups, restores and histories that part". What to build is not
  designed: it is the owner's to rule.

### Deferred until after the MVP

- [ ] **Write ownership: `// writes:` and `// shared_writes:` on a
  handle** (owner, 2026-12-11: a missing feature, to be built after the
  MVP; not a design that was dropped). A handle declares the columns it
  alone may write, or the columns it writes with others, and the build
  refuses any other writer. When it comes is not ruled since (`roadmap.md`).
  Designed in
  `docs/plans/draft_handle-write-ownership.md` (2026-04-30); nothing of
  it is in the scanner, and no other list named it until now.
- [ ] **Live updates: a live operation with a Zig handler** (2026-12-11,
  `docs/internal/decision-live-updates.md`). The build refuses one
  (`src/app.zig`, after `is_live`): a stream's first render is answered
  where a sidecar's page is (`stream_first_render_end` in
  `server.zig`), and a re-render is dispatched as a sidecar's request.
  A Zig handler's page is rendered elsewhere (`commit_render`), into a
  scratch buffer for a Datastar request, and no project has a live
  one: the Zig shop holds only what its tests use, and the MVP is the
  TypeScript SDK. To lift it: the same branch in `commit_render` (a
  page that fits a stream, no session change, `first_render_end`), the
  reads of `commit_prefetch` collected (`slot_reads_begin`,
  `slot_reads_end`), a native re-render, and a simulation test of each.
- [ ] **Worker dispatches as a table in SQLite** (both reviews; reopens
  a decision rejected twice, `decision-wal-dispatch-crash.md`, "Why
  not a SQLite table?"; the owner agreed on 2026-12-11 to reopen it
  after the MVP, measured first). A row per waiting dispatch, inserted
  in the handle's transaction and deleted in the transaction of the
  operation the worker's run submits, makes a
  dispatch exactly as durable as its order. It would remove the
  marker, the lineage check of the log, setting a tail aside and the
  rebuild of the pending index from the log; the log stays as a record.
  The -27% that got it rejected was a marker in every mutation; the
  marker that shipped is written in worker transactions only, so the
  table should cost about what is paid today. Measure before building:
  no benchmark load dispatches a worker, so add one, then compare
  today's marker with an insert and a delete at 0, 10, 25 and 100% of
  requests dispatching. Time-box the prototype. What the design must
  get right: at most `worker_dispatches_max` rows a worker, no finished rows
  kept, created by the server at start as `framework_log` is, an id
  never reused, the framework's own prepared statements outside
  `writes_max`. Once it exists, a log that is off no longer needs to
  refuse dispatches.
- [x] **A worker past its time limit keeps running** (see "Worker
  system" above: the abort signal). A late result cannot be taken for
  a current one (request ids are never reused and are checked), but
  the sidecar's check and its write are not one step, so a late result
  can overwrite a reused place's fresh one, which then ends dead: lost
  work, not a wrong result. Fix: kill the process, as a request's
  timeout does. Done (2026-12-17): the run ends `no_answer` at its
  deadline, its slot is `stopping` and given to no other run, the
  process aborts `ctx.signal`, and after `worker_stop_grace_ms` the
  server kills it.
- [ ] **A real TypeScript parser for the scanner** (the chat). Text
  matching misread handlers several times this month. The worst case
  is bounded: a mutation misread as a read is refused at run time when
  it returns writes, so a misread costs a refused request, not a lost
  update. Start when the next misread is found, or before the
  one-round-trip prediction is widened.
- [ ] **What always-200 still owes the operator** (the chat): a health
  check address, a reference on each failure page that names the log
  line, and cache headers that keep a proxy from storing a failure
  page (check what the failure page sends today first).
- [ ] **Sessions, what is not done** (expiry and revocation landed
  2026-12-11, `docs/internal/decision-sessions.md`): no
  rotation of the visitor id, nor of the key (changing it makes every
  browser a new visitor); a request answered as unmapped sets no
  cookie, so a new visitor's first request to an address no route has
  gets none. Open from the revocation work:
  - a clock set back across a restart lets a cookie stamped up to 60 s
    ahead escape a revoke made in that minute (the new process does
    not know the old one's stamps);
  - start-up recovery does not replay the log's revocations into the
    table, and a restored copy of the database forgets later ones;
    decide whether a revoke's entry should move the marker as a
    worker's does;
  - a request resolved before a revoke and waiting for the mutation
    turn runs as the revoked user (accepted; documented);
  - pruning by the wall clock: a clock set far ahead and back prunes
    early.
- [ ] **Live updates, what the first version does not do**
  (`docs/internal/decision-live-updates.md`). A page is sent again for
  a whole table, not for the rows it read: per-row invalidation would
  need what each query read and each write touched. A cookie copied
  before a sign-out can still open a stream more than 5 s after it (the
  session window), until its 30 days end or its user is revoked; a
  session that expires while its stream is open keeps it to the
  stream's lifetime. Access that depends on a row the page does not read
  is not checked again when that row changes. A reader that takes each
  event in just under 30 s keeps its stream, its pages late. A page is
  the whole document each time, at most 65,095 bytes. Without a proxy,
  Datastar gives up after ten failed attempts in a row (about two and
  a half minutes), and the page needs a reload.
- [ ] **Live updates: a server not yet ready tells a stream to wait at
  least 4 s** (2026-12-11). A stream request that arrives while the
  sidecar is starting is answered with a refusal's retry, at least
  4 s, longer than Datastar's own first retries (1 then 2 s), so a
  page opened just after a deploy is live a few seconds later than it
  could be. Decide whether a not-ready answer should tell a shorter
  retry.
- [ ] **Live updates: hidden tabs in Firefox and WebKit** (2026-12-11).
  That a hidden tab closes its stream and opens it when shown was
  measured in Chromium only; headless Firefox 162 and WebKit 27.2
  report a background tab as visible, so it is unverified there.
- [ ] **`gates.sh`'s cache trim can race a build** (2026-12-11): the
  trim of the build cache over its limit runs while a build started in
  its window may be reading the cache. Trim only before any build
  starts, or under a lock.
- [ ] **A stated durability contract before anyone is told to run
  this in production**: neither file is synced, so a machine failure
  can lose acknowledged writes, and a worker's effect can outlive the
  transaction that ordered it. Decide what is promised and say it in
  the guide. The restore of a log beside a newer database is modelled
  and its fix designed, not built.
- [x] **A way to stop a server for a deploy** (the chat). Built: SIGTERM lets
  the server answer the requests it holds, and then it ends
  (`../internal/decision-stop.md`).
- [x] **A sidecar's answer read leniently**: an unknown status became
  `storage_error` with a warning (`sidecar_answer.zig`). Built
  2026-12-25: it fails the operation, nothing saved, the cause
  `status_unknown`; not a violation, being the handler's mistake. (The unknown session byte is one since sessions,
  2026-12-11.)
- [ ] **Server shape** (the audit; none of it changes behaviour):
  a slot's kind as a tagged union carrying its own data, in place of
  `kind` beside `connection`, `cron_index`, `worker_entry`; one table
  and one state for a dispatch, in place of `PendingDispatch.State`
  and `WorkerDispatch.Entry.State`; `handle_lock`, which guards
  nothing since the mutation turn; nine functions in `server.zig` and
  two in `main.zig` over 70 lines; about 13 comments that tell history
  ("Substep 2.3c", "Decision A") and two doc comments on
  `acquire_idle_slot` that contradict each other; the worker lifecycle
  and the sidecar connection lifecycle as files of their own.
- [ ] **Tests that do not exist** (the audit): workers across server
  restarts, sidecar deaths and deadlines together, through the server
  (the recovery fuzzer drives the log and storage, not the server); a
  server simulation that steps the wall clock (`TimeSim` can; only
  `time.zig`'s own tests do).
- [x] **Kill by `pidfd`**, closing the window in which a pid is reused
  between the server recording a kill and carrying it out. Not by
  pidfd (Linux 6.5 and 6.9 for a socket's and a group's; macOS has
  none): no pid is a kill target any more, and only the supervisor
  signals its unreaped child's group (worker gap 3, PR C).
- [ ] **Rebuild time**: see "How long a developer waits", below.
- [x] **What nothing closed** (measured 2026-12-11, built 2026-12-26:
  `src/dte/connection_bounds.zig`,
  `docs/internal/send-stall-findings.md`): a reader that trickles, an
  idle keep-alive connection, a half-sent request. Each has a bound, and
  an idle one gives its place to a client that waits. Left: 128 requests
  arriving and 64 streams are never ended to make room, so a new client
  can wait 20 s behind the first; whether to count by address was
  considered and left to the proxy (the same document).

### Considered and not done

- **Clamping the operation's time so it never goes backwards, and
  taking it when a mutation gets its turn** (the audit, from
  TigerBeetle's prepare timestamps). Not done: the time is not an
  order (the log's sequence is), a clamp after a clock that jumped
  ahead leaves every operation in the future, and one time per
  operation must be the same in route and handle
  (`decision-operation-time.md`; owner, 2026-12-10).
- **Keeping each cron's last run in the database** (the audit, from
  TigerBeetle's pulse). Not done: a cron runs shortly after every
  start by contract, and its query asks what is due
  (`decision-cron.md`; owner, 2026-12-10).
- **Stopping the server when the log cannot be written** (both
  reviews first; then both settled on refusing dispatches). The owner's
  decision to keep running stands; what the log could no longer
  promise is now refused.
- **A session table now** (the chat). Not for the MVP: live streams
  are in the one process's memory, so a sign-out closes them directly.

## The server's engine answers: structural work left (2026-12-23)

Left out of the structural round on the server's answers (one admission
of a request, one parsed request, a stream decided then carried out).
Each is the same kind of change: a rule written once where it is now
written twice. What each would delete is said with it.

- **The streams' rules as a table in the vectors.** What ends a stream,
  what replaces one, when a refused one is told to ask again and with
  what wait are written in `live.zig`, again in the engine
  (`packages/client/src`) and a third time in the stand-in server the
  browser checks run against. One table in `packages/vectors/`, written
  by `live.zig` under `FRAMEWORK_VECTORS_WRITE` (`dte/vectors.zig`)
  and read by the engine's tests and the stand-in. It would delete: the
  stand-in's own copy of the rules (`stand_in/server.js`: its `retry`
  values, its replace and end cases) and the constants the engine's
  tests restate.

- **A dozen of the engine's browser checks against the real server.**
  `test-client` runs the engine against the stand-in; `test-project`
  runs the real server with no browser. The checks that are about the
  wire (a stream opened, replaced, refused and reopened; a call's
  notice; a build out of date; a poll over HTTP/1.0) run in
  `test-project` against the example's server. It would delete: the
  stand-in's answers for those cases, and with them the question of
  whether the stand-in still answers as the server does (it has
  drifted once: `eventSizeMax`, now asserted against the vectors).

- **A stream takes its entry only when its first page is sent.** A
  stream's request holds its place from its decision
  (`Streams.open_decide`, `open_commit`) through its first render; a
  render that fails gives the place back. If the entry were made when
  the first event is written, a request that never renders would never
  have held a place. It would delete: the place's state between the
  decision and the first event (`pending` and its end-before-first-event
  cases in `live.zig` and `server_stream_renders.zig`), the answer
  fuzzer's `replaced_early` and `stream_ended` request fields, and the
  per-visitor count of streams still opening
  (`live_streams_per_visitor_open_max`).

## Found while fixing the example's bugs (2026-12-11)

The review of the example's handlers found bugs of the shop's own, now
fixed in the example. These were seen on the way and are open:

- [x] **A request with no id still becomes the id of all zeros in the
  server and the SDK.** Fixed 2026-12-27: `ctx.id` is `null`, a query
  given it is given NULL, and 32 zeros are no id. As it was: The example now refuses such an id in its own
  routes. Whether the framework should refuse it is proposed in
  `developer-primitives.md` ("What the example's bugs ask of the
  framework"). The present behaviour is tested (2026-12-12): the
  sidecar simulation's "ids: a request with no id in its path carries
  the zero id", and `route_request_test.ts`. A *malformed* id is no
  longer read as another (2026-12-12): a path's `:id` that is not 32
  lowercase hex digits once its dashes are removed matches no route
  (`parse.route_params_id`), and an id `route` returns that is not one
  is a route that does not match (`runRoute`); both are answered as
  unmapped. An empty string `route` returns is still no id (the zero
  id): the scaffold's own test routes return `id: ""` for that.
- [x] **`templates/ts/src/create_item.ts` has the same pattern**: a
  project made with `kissly new` starts with it. Fixed 2026-12-12
  as the example's create_order was: an id that is not 32 lowercase
  hex digits is refused, and the row's key is `ctx.id`.
- [x] **A comment inside a prefetch's return object drops the request
  to two round trips, silently.** Fixed 2026-12-12: the prefetch is
  read with its comments blanked (`comments_blank`), so a comment, and
  the word "for" in one, no longer changes how a request runs. The
  build prints a count of the operations of one trip and a line for
  each of two with its reason (`TwoTrips`, `two_trips_report`).
- [x] **`kissly build` writes a generated file that fails
  `zig fmt --check`.** Fixed 2026-12-12: a query's parameter list of two
  or more is written with spaces inside its braces, as `zig fmt` writes
  a list (the routes' query params already were). A test renders the
  whole project file with `std.zig.Ast` and compares.
- [x] **The example's complete and cancel act on any order whose id is
  known.** Fixed 2026-12-12: their prefetch reads the order only for
  the visitor or user who placed it, as get_order's does, so anyone
  else is told it was not found. The project test tries both from a
  second browser.

## Found while building the failure record (2026-12-12)

The record is built (`docs/internal/decision-failure-record.md`); what
it defers is listed there and in `developer-primitives.md`, phase 2.
Seen on the way and left open:

- [x] **`kissly failures` through the CLI needs a release build.**
  The CLI passes the server's commands to `framework/bin/server`,
  which only `kissly build` makes; under `dev` only the Debug server
  (`framework/dev/bin/server`) exists, so a developer who never built
  is told to build first. The guide says to run the dev server's
  binary. Falling back to it for commands that only read is the
  owner's call.
  Done 2026-12-12: `failures`, which only reads, goes to the release
  server when it exists and else to the dev server; with neither, the
  CLI says to run `build` or `dev`. `start`, `trace`, `schema` and
  `benchmark` still take only the release server (`server_forward` in
  `cli.zig`).
- [ ] **`--help` after a server's subcommand is refused** (`kissly
  schema --help`, `kissly failures --help`: "unexpected argument").
  The commands' help is only in `kissly --help`.
- [ ] **A worker's run keeps no frames** in its record, with or without
  `--failures-inputs`: its CALL and RESULT are in the workers' shared
  memory, not a slot's. Starts with replay of workers, which the
  decision refuses.

## The browser engine (packages/client): left by its tenth review (2026-12-23)

- [ ] **The same script twice on a page** (seen 2026-12-31). Rows added one
  after another, each with its own `<script type="kissly">` that declares a
  signal: the second row is refused whole. `kissly dev` says so in the
  browser's console; a live site says nothing, and the visitor does not see
  the row. The build should say it, or the page.

- **Trusted Types.** The engine has no policy. It makes markup from
  text in three places: `DOMParser.parseFromString` (a whole
  document), `template.innerHTML` (an answer's elements), both in
  `src/engine.js`'s `markupParse`, and the swap's own
  `innerHTML` (`src/vendor/morph.js`, `dom.innerHTMLSet`; line 516
  when the review read it). On a page whose policy says
  `require-trusted-types-for 'script'` each of them throws, so no
  answer's markup can be applied there today: the call still settles
  and the failure is logged (`browser_test.js`, section M). Owed: one
  named policy the engine creates, and `trusted-types <name>` in the
  policy the server sends.
- **For the guide (client-travel.md, step 6), one sentence:** rows of
  a list with no ids are matched by their place, so a row added above
  moves what a person typed in a row's field to the row now in that
  place; give each row an id.
- **Not redone after the engine's changes:** the measurements of
  `deployment_measure.js` (tabs, proxies) and the WebKitGTK run by
  hand.

## After the per-project compile (2026-12-05)

What `project-compile.md` and `runtime-topology.md` left open when they
were closed. The design is in `docs/internal/decision-project-compile.md`
and `docs/internal/decision-runtime-topology.md`.

### Defects and gaps

- **A new connection is accepted on the next tick,** so a client that
  does not keep its connection open waits 5 ms on average (100 req/s on
  one such connection). A request the handler's `route` declines closes
  the connection, so it shows there too. TB accepts from an IO
  completion, not from the tick.
- **`zig build fuzz -- smoke` failed twice in about 150 runs on
  2026-12-04, and the output was not kept.** Not reproduced since: 120
  runs of the fuzz binary in a row on 2026-12-05 all passed. The smoke
  seed is fixed (123), so the cause is not an input; what is left is
  the machine (timing under load, or a file two runs share). Whoever
  sees it next: keep the log.
  **2026-12-05, a third failure, kept** (`.git/gates/failures/
  20261205-022259-replay-fuzz/`: the output and the log the fuzzer
  wrote): the replay fuzzer's pending-index count after recovery
  differed from its model. It ran on work in progress that no commit
  holds (the fuzzer's lines and the log it writes match no commit), so
  it cannot be run again. The committed fuzzer before and after it
  passes 50 of 50 runs with the same seed, and reads no clock and no
  OS randomness. The two Dec 4 failures have no output. Open: not
  explained, not shown harmless. `src/scripts/gates.sh` now keeps
  every failing gate's output, with the tree it ran on.
- ~~**A native handler must export `gen_fuzz_message`.** Right for the
  shop. To decide when a user's project first has a native handler.~~
  **Decided and done** (2026-12-17, the owner: "A table in
  fuzz_messages.zig"). A handler file need not export anything but its
  phases: `fuzz_hooks` in `examples/ecommerce-zig/fuzz_messages.zig`
  names each native operation's `gen` and, when its body is a struct,
  its `input_valid`, and `src/fuzz.zig` refuses at compile time a
  native operation with no entry. Only the fuzzer and the benchmark
  read it, so a project with no `fuzz_messages` compiles without one.
- **`pipeline_slots_max` is 8, measured** on 2026-12-31, once the
  answers of a look left together
  (`docs/internal/decision-runtime-topology.md`). Before that, on
  2026-12-05 and 2026-12-06, 2, 4 and 8 were within 2% of each other
  (`docs/internal/concurrency-findings.md`); 16 and more raise the
  mixed tail.
- **The per-project compile has not been run on macOS.**
- **Shipping SQLite precompiled per platform** would take about 9 s off
  a machine's first build. Not proposed; recorded.
- **A handler can still call `Date.now()`.** Every phase is given the
  operation's time, `now` (2026-12-10,
  `docs/internal/decision-operation-time.md`), but nothing refuses the
  system clock in a handler. The first phase of
  `docs/plans/developer-primitives.md` is where it is refused. Done
  2026-12-12 for the annotated function's own body
  (`nondeterminism_check`), and at run time for any code a phase calls,
  helpers included (`packages/ts/src/ambient.ts`,
  `docs/internal/decision-handler-determinism.md`). Still open there:
  module-level state, synchronous file reads, `process.env`.
- **The build cache filled the disk (2026-12-11).** The repository's
  `.zig-cache` reached 99 GB in six days. 24 GB was the project test's
  cache for the CLI under test: every change to the framework source
  gives the CLI a new copy of the source and a new set of build output
  beside the old ones, and nothing removed the old ones. 75 GB was
  Zig's own cache, which Zig never trims and the gates never did. Two
  bounds now: the project test empties its cache at the start of a run
  when it is over 2 GiB (`toolchain_cache_size_max` in
  `src/project_tests.zig`, about five versions of the source), and the
  gates empty the whole build cache before they run when it is over 8
  GiB (`build_cache_trim` in `src/scripts/gates.sh`, about five cold
  runs). Neither empties a cache another run is using: Zig does not
  survive its cache being removed under a running build. Tried on
  2026-12-11: emptied while it compiles, the build hangs, one thread
  spinning, with no output (three times of three, killed after 5 to 7
  minutes); emptied while tests run, it passes; build output removed
  with its records kept, every later build fails ("FileNotFound") until
  the cache is emptied. Never silently wrong, but not safe either. A
  build started in the second or two the gates take to empty the cache
  is the one case left open.
  `.zig-cache` is now a symlink to the SATA drive; both bounds empty
  what is inside it and keep the link.
- **A user's CLI cache grows the same way, more slowly.** Each CLI
  release unpacks its own copy of the source into the user's cache and
  builds a new set of output beside the old; nothing removes an old
  one. The cache on the development machine held 22 copies of the
  source (12 MB each) and 1.3 GB of build output on 2026-12-11. Not
  fixed: to decide (for example, remove the other
  `source-*` copies and empty `zig-cache` when the release changes).
- **The sidecar socket's forced close can complete into a reused
  connection** (read, found while building streams, 2026-12-11). A
  connection of `src/dte/message_bus.zig` stuck in
  `.terminating` for 50 ticks is closed with its receive or send still
  in flight; on io_uring that operation can complete later into the
  connection after it is reused. The fix is the one streams use: shut
  the socket down and wait for both to come back.
- **The project test "the built server runs its sidecar, and restarts
  it" counts every `framework-*` file in `/dev/shm`** (`src/project_tests.zig`,
  `shared_memory_count_all`), so the shared memory a killed server left
  behind, from any run, fails it. Remove stale regions before running
  it, or count only the test's own port.
- **Test runs leave their servers' shared memory behind** (found
  2026-12-31). A killed server leaves its regions, and the next server on
  the same port replaces them; tests take a new port each time, so nothing
  does. About 2,000 pairs held 24 GB of a development machine's memory
  after a week. A test that starts a server is to remove its regions when
  it ends.
- **Two servers on one port in separate networks of one machine break each
  other** (found 2026-12-31): the shared memory is named by port, and
  `/dev/shm` is not separated with the network. Refuse the second, or name
  the regions so that they cannot meet.

### Investigated for the owner, 2026-12-05: nothing built

**Prefetch: lifting the restrictions on its shape.** Today a
TypeScript prefetch is one `return` of an object literal, the same
queries on every request, and not an expression-bodied arrow
(`docs/guide/actions.md`). The owner asked whether conditional
declarations, several returns and expression bodies can be allowed,
and whether a query can be tied to its name per request without more
round trips or real overhead.

- *Naming per request needs no round trip and nearly no bytes.* On
  two round trips the sidecar already runs the prefetch, finds each
  query's name by identity, and already sends the names to the server
  with the queries. The server stores them with the request and
  throws them away; the second trip names the rows from the build's
  list instead. Either the server sends the names back with the rows
  (a few tens of bytes copied, the call stays self-contained, every
  adapter reads names off the frame), or the sidecar remembers them
  per request between the two trips (no bytes, but state in the
  adapter, which each language then has to get right).
  *Recommendation: send them back.* A frame change in Zig,
  TypeScript and the simulated sidecar.
- *What it cannot do is keep such a prefetch on one round trip.* One
  trip means the server ran the queries before the sidecar was
  called, from what the build read in the source. A condition is
  code; the server does not run the developer's code. So a
  conditional prefetch takes the existing two-trip path. Measured on
  the product page, the same query both ways (64 connections, 100,000
  requests, five alternating rounds): 83,900 req/s and p50 0.73 ms on
  one trip, 52,300 req/s and 1.15 ms on two. The build already
  prints which operations take two trips and why.
- *An expression-bodied arrow costs nothing:* the same literal,
  without `return`. Only the scanner changes, and it stays on one
  trip. **Done 2026-12-06** (owner approved): the scanner reads
  `(msg, db) => ({ ... })` as the literal it returns; one trip, checked
  with the product page built and served that way.
- *What stays refused either way:* `async`, `await`, a promise, a
  returned value that is not one of this run's queries, a query made
  and not returned, more than 16.
- *A third way, not recommended:* keep one trip for a conditional
  prefetch by having the server run every query the source contains
  and the sidecar keep the ones this request declared (matching by
  SQL and parameters). It runs the queries the condition was written
  to skip, and adds a third path beside the two.
- To decide: allow the relaxed shapes at the price of the second
  trip, with the build saying so; and which of the two ways to carry
  the names.

**SSE and what a worker's completion can reach:**
`docs/internal/sse-as-built.md`. **Backups and restores:**
`decision-wal-dispatch-crash.md`, "Investigated: backups, restores
and histories that part".

**Concurrency (slots, sidecars, connections):**
`docs/internal/concurrency-findings.md`. Open from it, in order:

- [x] Writes stall in some runs (2,700 to 18,000 a second where
  25,000 is usual). The drive: its syncs slow from 1-4 ms to 100 ms
  under sustained writes, with or without the server; on a RAM disk
  the server holds 35,600 a second without a stall. Each request
  writes two 4 KB pages; batching a tick's commits is the deferred
  item 8 above.
- [x] With four sidecars the order workload accepts fewer orders, each
  takes 7 to 63 ms, and the server is at 96% of a core. The sidecar's
  request loop went idle between requests; fixed 2026-12-06 with the
  idle core (`concurrency-findings.md`, "Polling").
- [ ] One connection placing orders takes about 18% fewer since that
  fix. Not explained. Related, and a decision: the server sees a
  worker's query and result only when something else wakes it, up to
  a 10 ms tick later (`Server.wait_next` polls only while a request is
  with the sidecar).
- [x] The default number of requests in flight: 8, decided 2026-12-31
  (`docs/internal/decision-runtime-topology.md`). 16 and 32 raise a
  save's wait among pages from 2 ms to 15 ms. Open still: an upper
  bound below the build's 32, and other hardware.
- [ ] More sidecar processes add no throughput. Say so in the guide.
  (Each no longer takes a core when idle, since 2026-12-06.)

### Owner decisions

Each has a recommendation; none blocks the worker work.

1. ~~Build for the builder's CPU, or pin a baseline?~~ **Done**
   (2026-12-05): baseline CPU and glibc 2.28 by default,
   `kissly build --cpu=native` for a server built where it runs.
   The cost is 0.4 µs per request with a session cookie, not the 6 µs
   first written here (those were Debug builds). Figures and the two
   ways to close the rest (key states kept from startup; SHA chosen at
   run time), neither built: `decision-project-compile.md`, limits.
   Left open by it:
   - `zig build bench` without `--release` measures Debug builds, and
     so do `devhub.zig` and `bench_calibrate.zig`, which run it that
     way: the tracked numbers and the budgets are Debug figures
     (`benchmark-budgets.md` says so). To decide: track ReleaseSafe.
   - `zig build -Dtarget=aarch64-macos` fails in `zig_sidecar.zig`
     (the IPC benchmark tool uses a Linux-only receive flag); the
     server itself builds. Before this change too.
2. ~~255 operations for the life of a project, deleted ones
   included.~~ **Done** (2026-12-05): an operation's number is two
   bytes in the log entry, the message, the frames and the registry
   checksum (protocol version 5). Taken before the worker wire changes
   so that the frames change once. The log header got a format version
   with it, so a log in another layout is refused and not misread.
3. ~~Should a log remember which operation list wrote it?~~ **No**
   (2026-12-05, checked against the code). Nothing the server reads
   back from the log depends on an operation's number: an entry holds
   the SQL that was run, and recovery finds a pending dispatch's
   handler by the worker's name. The number is a label, read only by
   the inspection tool (`replay.zig`). A list that moved would
   mislabel old entries there and run nothing wrongly, which does not
   pay for a format feature. The registry rules stay: they are what
   keeps the labels true.
4. ~~Where the shop lives.~~ **Done** (2026-12-05): moved to
   `examples/ecommerce-zig/`. The route-matching test and its vectors,
   which are the framework's and only sat beside the shop's generated
   files, went to `packages/ts/test/` and `packages/vectors/`.

## Found 2026-12-07: defects in work counted as done

In a file of its own: [defects-of-2026-12-07.md](defects-of-2026-12-07.md).

## A differential test of the two runtimes on a common core of the shop

Open, not scheduled: the owner's call. Written 2026-12-10, when the two
shops stopped sharing a schema (`docs/internal/decision-two-shops.md`).
Facts below were read from the code that day unless marked otherwise;
none of this has been built or run.

**What it is.** One seeded sequence of HTTP requests, run through the
Zig shop (`examples/ecommerce-zig`, native handlers) and through the
TypeScript shop (`examples/ecommerce-ts`, the real sidecar). Then the
database rows and the pages of the two are compared. Any difference is
a defect, in the framework or in one of the two copies. The second
implementation is the judge, so no expected value is written by hand.

**Why it is worth having.** It is the benefit that keeping the two
shops in sync could have given and never did: the only check there was
(a byte comparison of the two `schema.sql` files, eba8a9e to the
decision above) compared text, not behaviour, and nothing ever ran the
same requests through both. It would also give the "what does the
sidecar cost" benchmark a guarantee that both sides do the same work.

**The core, proposed, not decided.** The operations both shops
implement today (the 24 handler files in each `handlers/` directory,
the same names in both scans' `manifest.json`):

- Products: `create_product`, `get_product`, `list_products`,
  `update_product`, `delete_product`, `get_product_inventory`,
  `transfer_inventory`, `search_products`.
- Collections: `create_collection`, `get_collection`,
  `list_collections`, `delete_collection`, `add_collection_member`,
  `remove_collection_member`.
- Orders: `create_order`, `get_order`, `list_orders`,
  `complete_order`, `cancel_order`.
- Login and session: `request_login_code`, `verify_login_code`,
  `logout`.
- Pages: `page_load_dashboard`, `page_load_login`.

Outside the core: the three workers, only in the TypeScript shop
(`charge_payment`, `send_order_email`, `process_image`), and the
dispatches of them made by `create_order`, `complete_order` (given an
email) and `update_product` (given an `image_url`). Both operation
registries also number `list_items` and `create_item`; they are the
scaffold template's operations (`templates/ts/src/`), handlers of
neither shop.

**The boundary rule.** The list of core operations is written in the
test itself. An operation outside it may exist in one shop only.
Adding an operation to the core means writing it twice, the same.

**Known differences it would meet on day one.** For each: whether the
test would have to exclude it, or would correctly report it.

- *The two are not the same shop yet.* Every item in this group is a
  difference between the copies, which the test would report, and
  each has to be settled (one copy changed) before its operation can
  be in the core:
  - Routes differ for five operations: `add_collection_member` (Zig
    `POST /collections/:id/products/:sub_id`, TypeScript
    `POST /collections/:id/members`), `remove_collection_member`
    (`.../products/:sub_id` against `.../members/:sub_id`),
    `request_login_code` (`/login/code` against `/login/request`), and
    the cursor parameter of `list_products`, `list_collections` and
    `list_orders` (Zig only).
  - Lists: Zig reads 18 rows (`list_max`) and pages with a cursor;
    TypeScript reads 50 and has no cursor.
  - `complete_order`: Zig has an `order_expired` status (an order past
    its `timeout_at`), and TypeScript none. Both restore inventory
    (TypeScript since 2026-12-26, which also holds an order's end to
    its payment).
  - `cancel_order`: both give the order's items back to inventory
    (TypeScript since 2026-12-26).
  - `create_order`: Zig's route refuses more than 20 items
    (`order_items_max`) or a product listed twice; TypeScript's checks
    only that `items` is a non-empty array. Zig writes `timeout_at` as
    now plus 60 seconds; TypeScript writes 0.
  - Stored values: Zig writes `orders.status` as an integer (1 to 4,
    `OrderStatus`); TypeScript writes text (`"pending"`,
    `"cancelled"`, the request's `result`). Zig binds an id as a
    16-byte BLOB; a sidecar's id parameters are 32 hex characters of
    TEXT (`server.zig` writes `msg.id` as text for a sidecar's
    prefetch; the SDK sends a JS string as text). Read, not run: no
    database of the TypeScript shop was inspected.
  - Login: Zig's `request_login_code` and `verify_login_code` write
    nothing (TODOs); TypeScript's write and delete `login_codes`, the
    code drawn from `ctx.random` since 2026-12-12 (its time is
    `ctx.now` since 2026-12-10;
    `docs/internal/decision-handler-random.md`).
  - Pages: see "pages" below; nearly every success page differs.
- *The framework's own differences*, which the test would correctly
  report as defects, or must avoid until they are fixed:
  - A Zig handler's page is limited to the connection's 64 KiB buffer
    (no pool), and one past its render buffer (65,152 bytes for a
    navigation, 65,536 for Datastar) stops the server at the HTML
    writer's assertion; a sidecar's page up to 130,688 bytes is
    served. The generator would have to keep pages under 64 KiB
    (exclude) until this is fixed; past it the test reports a crash,
    not a difference.
  - A Zig typed read cuts a text longer than its struct field, with a
    warning (`read_column`); a sidecar's read of the same value fails
    the query. The test would report it, correctly, if the generator
    writes longer text; until it is fixed, generate within the Zig
    field sizes (exclude).
  - (Mended.) A Zig query that failed returned null, read as not
    found, and a list gave the rows before the failure. The request now
    fails, as with a sidecar (`Storage.native_read_failed`;
    `src/sim_sidecar_native.zig`, "a read that fails"). It was so of a
    handler compiled into the server alone: a project's Zig program is
    given rows the server read, and no CALL when a read failed.
  - A native prefetch is not held to `queries_max` (16); the Zig
    `create_order` makes up to 20. Not visible to this test: the
    TypeScript `create_order` makes one query (`IN (...)`) over two
    round trips. Neither excluded nor reported.
  - The schemas differ by the six worker columns of the TypeScript
    shop (`image_status`, `thumbnail_url`, `image_url` on products;
    `payment_status`, `charge_id`, `email_status` on orders). Compare
    the common columns only (exclude).

**What it needs that does not exist.**

- *One seed driving both.* Not today. `fuzz_messages.zig` makes typed
  `Message`s for the state-machine fuzzer, below HTTP, so it cannot
  drive a sidecar. `benchmark_load.zig` builds HTTP requests from a
  seed but only `create_product` and `list_products` (any other op is
  `unreachable`). The closest generator is the `Fuzzer` in
  `src/sim.zig` (`zig build test`): seeded, stateful (id pools), HTTP
  requests for 20 operations of the core, but written into `SimIO`
  with the Zig shop's paths. It would have to be lifted out, made to
  emit request bytes only, and given the core's routes once they agree.
- *Starting the TypeScript shop with the real sidecar.*
  `src/project_tests.zig` does it (`project_scaffold_example` copies
  the shop's handlers and schema into a scaffolded project;
  `ProjectServer.start` runs the CLI's `dev`, `start_built` the built
  server with `npx framework-sidecar`) over real processes, real TCP
  and the real clock. So the TypeScript side is not deterministic: a
  failure can be reported with its seed but not replayed exactly.
  Starting the Zig shop's server the same way exists too
  (`src/integration_tests.zig` spawns `zig-out/bin/server`). A
  deterministic TypeScript side needs the simulation of
  `docs/plans/developer-primitives.md`.
- *Comparing pages.* Not identical bytes, and not close enough to
  normalise: checked 2026-12-10, operation by operation. Most error
  pages are the same strings (`Order not found`, `Product not found`,
  `Version conflict`, `Insufficient inventory`, ...), and
  `create_product` is the same in both states. Everything else
  differs in content, not form: success pages (`""` against
  `<div>Created</div>`, `Added`, `Deleted`, `Transferred`; `Order
  created — Pending` against `Order created`); list cards (Zig's
  carry the id, description and a cursor sentinel; TypeScript's do
  not, and its `list_orders` adds an item count); `get_collection`
  (a card with name and id against `<div>Collection: name</div>`,
  and its not-found text without a `div` in Zig); the order status
  (`Pending` against the stored text); `get_order` (empty in Zig, a
  TODO); `get_product_inventory` (`inventory: 5` against
  `<div class="inventory">5</div>`, and its not-found text without a
  `div` in Zig); the login, logout and dashboard pages.
  `get_product` is the same for a product without an image. The
  renders of the core would have to be made the same, which is part
  of writing it twice.
- *Comparing rows.* The common columns of each table, read in key
  order, with the two value encodings above (id BLOB against hex
  TEXT, order status integer against text) either made the same in
  the shops or normalised in the comparison. Not built.

**Cost.** Everything in the core is written twice from then on, and
kept the same.

**Relation to other plans.** `docs/plans/developer-primitives.md`
(deterministic TypeScript handlers, simulation of the application,
replay by hash, running a lifecycle function on recorded data) may
provide the same machinery. Decide this item when that plan's phases
are ordered.

**History.** eba8a9e (2026-12-05) added the byte comparison of the
schemas; bf4f105 (2026-12-05) added six columns to the TypeScript one;
da9cbed (2026-12-10) copied them to the Zig shop; the owner's decision
of 2026-12-10 removed the comparison and the copy.

## Tickets

## 1: JSON parser rejects whitespace around colons

`{"name" : "Widget"}` silently fails. Today only Datastar's
JSON.stringify() produces JSON (compact), so doesn't fire.

Fix: skip optional spaces before and after `:` in all extractors.

## 2: JSON string parser truncates escaped quotes

`"name":"Widget \"Pro\""` parses as `Widget \`.

Fix: walk byte-by-byte, skip `\"` when looking for closing quote.

## 3: Price parsing bug

Sent `"price_cents":999` but response shows `price_cents:9`.
Possible Datastar serializer nesting or Content-Length truncation.

## Observability translator — document the split, not build the tool

The framework already emits all the data a user needs. Three primitives,
three time horizons, three output formats:

| Primitive | Source | Horizon | Format | Answers |
|-----------|--------|---------|--------|---------|
| Metric logs | `tracer.emit_metrics()` → stderr | Live / last N min | Structured text, periodic (~100s) | Rate, errors, health |
| Trace JSON | `--trace=trace.json` | Debugging session | Chrome Tracing JSON (Perfetto) | Per-request stage breakdown |
| WAL | `wal.append_writes()` → `.wal` file | All time | Binary, replay via `replay.zig` | Audit, recovery, replay |

**What each metric covers:**
- `requests_by_operation` (count): which operations are hot
- `requests_by_status` (count): the statuses handlers returned
- `requests_by_failure`, `submitted_by_failure`,
  `cron_runs_by_failure` (count, by `outcome`): what the server gave
  up on, and how: every answer is a 200, so these are where failures
  show (`metric: requests_by_failure outcome=violation value=3`)
- `pipeline_stage` timing (min/max/avg/count): per-stage latency (route/prefetch/handle/render)
- `connections_*` gauges: server health

**The gap:** timing is per-stage, not per-operation. "Prefetch averages
200us" but not "create_product prefetch vs list_products prefetch."
Per-operation × per-stage timing would need 5 × N slots (multiplicative).
Instead: periodic metrics answer "what's slow" (which stage), trace.json
answers "where exactly" (which operation × which stage). Two tools,
two granularities.

**What the user does:** pipe stderr metric lines to their monitoring
(Prometheus, DataDog, Grafana). Each emit window = one data point.
count ÷ window = rate. Compare windows = trends. When something looks
off, enable `--trace`, open Perfetto, find the specific operation.

**Framework's job:** emit correct, structured, bounded data. Not build
a dashboard. Document the output format so translators are trivial.

---

## The route benchmark's alarm was false (2026-12-28)

What happened, and how to check such an alarm:
`docs/internal/decision-benchmark-tracking.md`, "When a number jumps:
first the machine, then the code".

- [ ] Record the processor's model with each run on the tracker.
- [ ] Track the count of instructions beside the time, and look at that
  first.
- [ ] Give `route_match` a new name on the tracker, so that its history
  starts at 6ab70c7a, which changed what the benchmark measures.

## SHM transport: unified wait — EXPLORED, RESOLVED

Busy-poll with adaptive idle is the correct primitive. Explored and
rejected alternatives:

- IORING_OP_FUTEX_WAIT: kernel 6.18 DOES support it (verified with
  liburing). But TB's batched io_uring submission model means new
  futex_wait SQEs aren't flushed within completion callbacks. Under
  sustained load, futex_wait was SLOWER than busy-poll (28K vs 45K).
  See commits 5ff1088 (WIP) and 687761f (revert).
- eventfd, SCM_RIGHTS, tick-based polling: all inferior.

Current approach: run_for_ns(0) when SHM slots are in-flight (busy-
poll at CPU speed), run_for_ns(10ms) when idle. Sidecar adaptive idle
(setImmediate → setTimeout 1ms after 1000 idle ticks). 52K req/s TS,
64K Zig sidecar, 75K native.

## Kissly LSP — typed handler contexts for all languages

**Dropped** (2026-12-29, `ideas-kept-and-dropped.md`). Kept as it was written.
Help in the editor is meant to come some day, with no date (owner, 2026-12-30),
and errors on save need no language server: `editor-help.md`.

The correct primitive for user-space type inference. Replaces the
per-language generated declaration files approach (7.8 + 7.9).

One custom LSP serves all languages:
1. Reads `framework/manifest.json` (operations, prefetch keys, statuses)
2. Reads `schema.sql` (column names and types per table)
3. Maps filename → operation (`src/list_todos.ts` → `list_todos`)
4. Provides completions + hover for `ctx.prefetched.*` and `ctx.status`

Language-aware only for type FORMATTING (struct vs interface vs class).
Type EXTRACTION is language-independent (from manifest + schema).

Works alongside existing language LSPs (tsserver, gopls, pyright) —
VS Code supports multiple LSPs per file. The Kissly LSP provides only
handler-specific intelligence.

Prerequisite: extend scanner to emit type information in manifest:
```json
{
  "types": {
    "list_todos": {
      "prefetch": {
        "todos": { "mode": "queryAll", "columns": [
          {"name": "id", "type": "text"},
          {"name": "title", "type": "text"},
          {"name": "done", "type": "integer"}
        ]}
      },
      "statuses": ["ok"]
    }
  }
}
```

Engineering cost: ~1 week for basic LSP (hover + completions).
Scales to all languages with zero per-language codegen.
Replaces plan items 7.8 (typed prefetch) and 7.9 (status unions).

## Status-to-HTTP-code mapping — handler returns domain status, framework owns the code

Handlers return a domain status string (`"ok"`, `"not_found"`, `"version_conflict"`).
The framework maps it to an HTTP status code. The handler author never thinks in codes.

The invariant: if handle returns `"ok"`, the response is 200. Everything else is a
non-200 derived from the status. The mapping is a compile-time table — exhaustive,
scanner-enforced, no missing cases.

```
ok                     → 200
not_found              → 404
version_conflict       → 409
insufficient_inventory → 409
order_expired          → 410
invalid_code           → 422
code_expired           → 422
storage_error          → 500
```

Two audiences, two channels, one return value:
- **Transport status** (is the server working?) — for load balancers, monitoring, retry
  logic. Derived automatically. The handler author doesn't think about it.
- **Domain status** (what happened?) — for the application. A bounded enum, scanner-enforced
  exhaustive, compile-time known. The handler author only thinks about this.

For HTML: status code is informational, page renders the domain status visually.
For JSON: `{"status": "version_conflict", "data": {...}}` + HTTP 409. Client switches
on `status` field, not the code. The code is for infrastructure.

This replaces the always-200 model for API responses while keeping the handler interface
unchanged. Same handler serves HTML and JSON — the framework picks the encoding.

Right primitive: the developer states what happened, the framework handles the protocol.

## Native read-only fast path (0-RT) — skip sidecar for trivial operations

For get/list operations where the Zig handler can render HTML directly,
skip the SHM round trip entirely. Saves ~5µs IPC cost per request.
get_product would go from 98K to ~160K (native Zig is 80K without
sidecar overhead). Requires: Zig-native render templates for handlers
that opt in. The native handlers already exist — just need to wire them
into the 1-RT dispatch as a "0-RT" path when the operation has a native
renderer.

## Typed schemas — SUPERSEDED by Kissly LSP

Previously: generate per-language `.d.ts` / `types.go` from schema.
Now: the Kissly LSP reads manifest + schema.sql and provides types inline
for all languages via a single LSP server. See "Kissly LSP" section above, and
`editor-help.md` for what is meant since 2026-12-30.

## Remote auth via worker pattern

Auth strategies requiring remote validation (JWT JWKS, API key sync,
revocation lists, user/permission sync) can't resolve in the
single-threaded pipeline — no outbound HTTP client. Pattern: worker
fetches periodically, keeps local storage current, state machine
resolves per-request from local data. Already works for login codes.
Generalize when a second auth strategy is needed.

## Cross-platform gaps (from macOS port audit)

- musl Linux variants: NativePlatform has glibc only. Alpine/Docker
  containers need x86_64-linux-musl + aarch64-linux-musl. TS platform
  detection needs glibcVersionRuntime check (TB pattern). Add when a
  user reports it or Docker deployment is prioritized.
- Vendored node-api-headers unversioned: copied from /usr/include/node/
  without version tracking. TB uses node-api-headers npm package (^0.0.2).
  N-API is ABI-stable so functionally equivalent, but no audit trail.

## Backlog

- **Render fuzz: extend to escaping/XSS once user-controlled strings flow into HTML.**
  Trigger: first feature that interpolates seller-edited or user-submitted
  text into the render output (product descriptions, reviews, search-result
  rendering of user queries). Today render emits framework-shaped HTML
  with no user-controlled content, so the wire-format checks already in
  `render_fuzz.zig` are sufficient. When the trigger fires, add a mode
  that runs random adversarial strings (`<script>`, `"><img onerror>`,
  null bytes, unicode boundary cases) through real handler render
  functions and asserts no escape gets dropped.
- **Codec fuzz: incremental/partial-recv mode.** The HTTP parser is
  documented to handle being called repeatedly with growing input
  (`.incomplete` → call again with more bytes). `codec_fuzz` only
  exercises single-shot. Trigger: real partial-recv lands on a hot
  path, OR a recv-state bug ships. Pattern: TB's `message_buffer`
  fuzzes both shot modes — match it.
- **message_bus_fuzz: per-run corruption-class selection (TB-shape).**
  Round-8 audit (2026-04-30) landed three fixes — generator
  constrained to CRC bytes only, error rate capped at 0..1/100,
  destructive-action weights capped at 1 — and verified disabled-CRC
  detection at smoke seed 123. Catch rate at the broader seed set is
  2/9: most seeds happen to inject `inject_oversized_frame` before
  `inject_corrupt_frame`, oversized terminates the connection on the
  length check, corrupt frames queued in the byte stream never
  process. This is a fundamental property of "first-rejection
  terminates" — once any malformed frame is rejected, the connection
  is dead and no other rejection path can be exercised in the same
  run. Real fix: per-run corruption-class selection (set ONE of
  inject_corrupt_frame or inject_oversized_frame to weight 0 at init,
  PRNG-chosen). Each run tests exactly one rejection path; across
  many seeds both paths get coverage. ~10 lines. Trigger: when a
  CRC regression in the wild ships through smoke despite seed 123
  catching, OR when adding a third fault category (which would make
  the n-way race even harder).
- **Tidy CI gate.** `zig build tidy` ported 1:1 from TigerBeetle but
  has ~1000 violations across the codebase (long lines, defer
  blank-line, banned `@memcpy`, `@This()`, dead-code imports). Until
  cleared, tidy is NOT in the `unit_tests.zig` aggregator and
  CI doesn't gate on it. Cleaning it up is the deepest TB-1:1
  alignment work remaining. Full plan in
  `benchmark-tracking.md` "tidy.zig codebase cleanup → CI-gating"
  entry. Path: fix one category at a time, eventually add
  `_ = @import("tidy.zig");` to the aggregator. Then delete
  `scripts/style_check.zig` (tidy subsumes it).
- **Replay fuzz: per-op `(name, args_len)` model match.** Today
  `assert_pending_matches_model` compares ops as a set + asserts
  payload-shape sanity (every recovered entry's name == "fuzz_worker"
  and args_len ≤ 32, since phase 1 is the only writer). A stronger
  check would build a per-op map in phase 1 of `(op → name, args_len)`
  and assert each recovered entry matches its specific record. Catches
  parser bugs that swap fields between dispatches but produce
  individually-valid shapes. Defer until phase 1 ever generates
  multiple worker names — currently the constant name limits the
  per-op map to a one-line entry.
- **Codec fuzz: handler-aware JSON body generators.** Most adversarial
  inputs route to `null` (only ~5% reach a typed Message at seed 42).
  The codec's JSON-to-typed-struct step is unfuzzed under random
  input. Two TB-shaped options: extend `codec_fuzz` with body
  generators per Operation, or add per-handler fuzzers. Pick when
  the body grammar starts mattering — e.g., when a JSON parser bug
  ships, or when handler bodies grow beyond trivial shapes.
- Snap testing: `dte/stdx/testing/snaptest.zig` is ported from TB
  but unused outside its own tests. Wiring it into render output (golden
  HTML for canonical operations), the scanner manifest shape, and the
  Chrome Tracing JSON skeleton would catch accidental shape drift cheaply.
  Deferred — sim tests cover render via raw byte assertions, and the
  manifest has a freshness gate. Revisit if either layer starts producing
  noisy diffs on unrelated edits, or when adding a third generated
  artifact tips the balance.
- ensure the server is compatible with http 2/3
- Component benchmarks: HTTP parser, auth sign+verify, render encoding,
  tracer overhead, frame build/parse, sidecar e2e (µs/op). Add as
  dual-mode in bench.zig when touching those components.
- CI benchmark tracking: run `zig build bench` on merge, store JSON,
  week-over-week comparison. TB does this manually — defer until
  automated CI is set up.
- **Open-loop load generator mode.** Blocking prerequisite for any
  public performance claim off the dashboard (README, marketing,
  external comparison). The failure mode is invisible by design;
  remediation is time-boxed to "before first public claim," not
  signal-driven. The current single-threaded client loop in
  `benchmark_load.zig` (H.4 shape) is a prerequisite.
- **CI observability pipeline (single bundled follow-up).** Three
  related items land together; separating them produces a stale
  dependency chain. (1) Split devhub onto its own workflow
  triggered by `workflow_run: workflows: [CI], types: [completed]`.
  Unblocks a meaningful `ci_pipeline_duration_s` (the completed-run
  record carries `updatedAt = end-of-pipeline`). (2) Restore
  `ci_pipeline_duration_s` to `scripts/devhub.zig` with TB's exact
  shape (TB:311-332). Currently deferred in-code — see comment at
  `src/scripts/devhub.zig:68,210,258`. (3) Subscribe to GitHub
  Actions runner-image deprecation announcements; annotate the
  dashboard within 24h of any switch so the resulting discontinuity
  is explicit rather than misread as a regression. ~1.5h total.
- **`pending_index_benchmark.zig` + `ring_buffer_benchmark.zig` at
  API boundary.** Add if container-choice stabilizes and we want
  regression detection. Until then, pipeline-tier bench covers them
  implicitly.
- **Per-endpoint load shapes.** Default `--ops` mix in the SLA bench
  will need tuning as domain grows.
- **Sidecar-mode SLA bench.** `kissly benchmark` exercises the
  HTTP → native → SQLite path only; the 1-RT SHM sidecar dispatch
  isn't covered at SLA tier. Two shapes: `--sidecar=<cmd>` flag, or
  a second bench invocation in `scripts/devhub.zig:run_sla_benchmark`
  emitting `benchmark_sidecar_*` metrics. Add when sidecar-path
  performance becomes a dashboard story.

- design a system for deriving docs from the code, and documenting the bible, architecture, and docs separately
- TS sidecar render: effects array instead of single string
- Login code delivery via worker (not server logging)
- Storage retry cap on busy
- SDK: assert no panic in prod
- Plugin API for adapters + packaged addons
- SSE fan-out to all users on a page
- Compiler/runtime output file for AI consumption
- WAL: track prod vs local origin
- CLI scaffolding (`tiger init`, `tiger add operation`)
- Marketing: fuzz test counter in repo, open-source counter program, coverage CLI with branching
- rotate github pad code, we leaked it in claude
- figure out a webscraping + html assertion flow
- figure out how to ingest large payloads from post like images etc, without passing the heavy data through the tick and passing a reference instead (local object storage, but auto hidden frm user)
- add a way to inspect the start/stop time for all annotations/features and read trends so you can see when things are getting slow.
- some things are tested against /examples for regression/performance we might want to isolate some of these tests into more user space agnostic code to protect them from example churn
- worst case json allocation in message should probably be configurable in case a framework user needs to up the value
- is ci/cd tracking benchmarks/loadtest/perf?
- annotation settings should start with @ so they're obvious special syntax
- ensure all errors absorbed by the framework like, db, network, worker, etc. are logged correctly for debugging.
- change prefetch from epoll to io_uring to 15x if a user uses a network db as the db interface postgres would go from 2k to 50k req/s (copy linux.zig from og tb, it has everything cleanly isolated)
- assert the args passed to the sidecar functions are not directly mutated like ctx.something = ""
- if storage is a network db, commit will probably need to be async, right now it blocks
- Rust-style error messages for scanner/compiler output: source code front-and-center, underline the problem, suggest the fix. Reference: https://blog.rust-lang.org/2016/08/10/Shape-of-errors-to-come/ — proven adoption/retention factor, especially during the learning curve. Applies to annotation validation, SQL mismatches, status exhaustiveness, type errors.
## clean up
- ensure we use cli/program defaults very carefully. i like no defaults or few defaults over heavy defaults
- think about 10 years from now, what parts of the user space would have likely been violated? we should pull back a primitive for these.

## plugins
potential pulled at runtime? or compiled with the server's binary?
should they not allocate after init?
I think for sure zig only as the language
Should they pin their zig version and then be packaged as a binary of handles? so we can communicate to it isolated through binary?
render should be vanilla html and js only
plugins should copy into your binary, so you can inspect nad debug them



Theres a pattern of annotations needing settings
[worker]
interval 5s
timeout 3m
it's probably best to collapse this to
[worker]
settings: interval 5s, timeout 3m, etc..
====
So we can enforce settings sitting directly under the annotation and we can keep the space between annotation and function super tight


Questions:
what would happen if the server crashed? what are our avenues of recovery? how do they compare to hot cloud trends for high availability
Explore open source repos and see if they use ai


Try a table sync pattern:
microservices should have a local table of the data, write to it, and from from it.
where theres a background job that syncs changes to the real service
Claude said:
  The irony: the "microservice architecture done right" looks like a monolith with async workers. Which is what Kissly is. The industry spent a decade distributing systems that should have    
  stayed on one machine, then spent another decade building tools to cope with the distribution. Kissly skips both decades.                                                                     

## industries capped by language speed
shopify liquid
wordpress websites
jamstack tooling

They cant serve as many req/s or load as fast as they need to due to the stuck ecosystem


## Tidy: cleanup complete (2026-05-02)

**Done.** `zig build tidy` exits 0; `zig build ci -- smoke` runs full
tidy (along with fmt-check, compile-check, scripts compile). Any new
banned pattern, long line, defer-newline, dead-code declaration,
type-function-naming violation, or benchmark-discipline regression
fails CI on the next push.

**Final per-file skips in `src/tidy.zig:tidy_lines`** (all
TB-shape — match TB's `state_machine_tests.zig` / `vsr.zig` /
`trace.zig` selective skips):

  - `examples/ecommerce-zig/generated/*` — codegen output, not human-edited.
  - `src/state_machine_test.zig`, `src/sim.zig` — table-test
    fixtures with intentionally-wide raw literals.
  - `examples/ecommerce-zig/storage.zig`, `src/app.zig` — SQL DDL/DML test fixtures.
  - `examples/ecommerce-zig/sql.zig` — bare table of SQL DDL/DML constants.
  - `examples/ecommerce-zig/handlers/*` — user-space handler code; long lines are SQL
    strings, db.execute arg tuples, and HTML/CSS templates.
  - `adapters/*` — protocol adapters with multi-language test fixtures.
  - `annotation_scanner.zig` raw literals containing `@import(`,
    `sql:`, or `fn prefetch_one` (Zig + TS scanner test fixtures).

These are bucket-tagged in tidy.zig's `tidy_lines`. Future TB-port
passes can review them alongside TB's existing skips.

## TigerBeetle: their larger new pieces, and what else to borrow (owner, 2026-12-30)

Later, not before the first person. The faults they mended are apart from
this: `roadmap.md`, "TigerBeetle's faults". Neither part is begun.

**Bring in the larger pieces they made since we copied their code**
(their commit 5d934474e of 2026-02-21). Each is decided on its own:

- [ ] **Their new event loop** (2e133ca78, 2026-05-08): on Linux the kernel
  waits with a deadline, with no timer entries of its own. The one change of
  theirs for speed that reaches what our server does on Linux while it
  serves. Measure before and after on a rented machine. Our wrapper around
  their file has to be settled with it: "dte/io.zig wrapper" below.
- [ ] **Their later shape of it** (b93fd3e0b, 2026-10-15, and fd229a03e,
  2026-12-03): the loop in their standard library, one type for every
  backend. Read before taking the first, so that it is not taken twice.
- [ ] **Zig 0.16** (87dd415c5, 2026-09-28): they went there straight from the
  0.14.1 we use. The compiler fault we work around is closed there. The move
  brought them faults of its own, which they mended afterwards: take those
  with it.

**Scope out what else of theirs is worth borrowing.** The list of 2026-12-30
looked only at files we had already copied.

- [ ] Go through the primitives they have and we do not, those we wrote
  ourselves where they have one, and those we copied and use too little (the
  "TB-saturation pass" below is one).
- [ ] For each: what it does, what of ours it would replace or protect, what
  it costs, and take or refuse with the reason. The bar is the owner's: much
  better than what we have, and more correct. What is taken is copied
  exactly first, then edited.

## dte/io.zig wrapper — invisible TB drift (tracked, deferred)

`dte/io.zig` (292 lines) wraps `dte/io/linux.zig` (cp'd from
TB) to bridge raw-i32 callbacks → typed callbacks + add operation
tracking. The split required editing TB's `io/linux.zig:15` to import
from `../io_defs.zig` instead of `../io.zig`. **This is an inverted
cp-discipline:** TB's file now contains a framework-specific edit, so a
future TB refresh of `io/linux.zig` will silently overwrite it.

Two paths to resolve:
1. Drop the wrapper. Have callers consume TB's typed callbacks directly.
   Larger surface change — every caller of `io.recv` / `io.send` / etc.
   would need to adapt. Defer until we have a session focused on this.
2. Move the wrapper logic INTO `dte/io.zig` as the only file (no
   `io_defs.zig`), and accept TB's `io/linux.zig` as the cp'd
   foundation. Less invasive but means our `io.zig` actively diverges
   from TB's `io.zig`.

Either choice is a separate session — not this one. Flag the existing
divergence at the top of `dte/io.zig` so it's visible.

## TB-saturation pass on src/dte/server.zig (deferred)

Two TB primitives are under-saturated relative to the reference repo;
both are pure documentation/cross-check (no behavioral change), but both
compound over time as the codebase grows.

- **`maybe()` saturation.** TB has 265 `maybe()` calls; kissly has
  20. `maybe()` is the dual of `assert` — it documents that a condition
  is intentionally non-deterministic, distinguishing "this branch is
  expected sometimes" from "this branch is a bug." Compiles to a
  tautology, so the cost is purely the discipline of writing it. Hot
  files for the gap (server.zig, connection.zig, wal.zig,
  state_machine.zig) are where the dual-of-assert lens has the highest
  payoff — branches that the reader currently has to guess about.

- **`defer server.invariants()` saturation.** Server has 3 sites
  (server.zig:398, 526, 1375) in a 2362-line / 63-fn file. TB's pattern
  is `defer self.invariants()` after every state-mutating method, so
  structural invariants are cross-checked after every tick. Connection,
  message_bus, wal already follow this; server is the gap. ~10-15 new
  sites once audited.

Bundle as one session: read TB's `src/state_machine.zig` and `src/vsr/`
to calibrate where `maybe()` lives in their hottest files, walk our
server.zig + connection.zig with the dual-of-assert lens, add `defer
invariants()` to every `Server` mutator. Verify with `zig build ci -- smoke`.

## An image's own error was not seen once, in Firefox (2026-12-29)

Section T of `packages/client/test/browser_test.js` waited eight seconds for
the handler of `#own`, an image that fails to load, and it did not run. The
page's two other images ran theirs. Seen once, in a full run of the gates.
After it: 6 whole runs and 250 of this section passed, 14 at a time.

The cause is not known. The engine listens on the document from before the
first element, and keeps an event that comes before the first fill, so by
reading it cannot miss one. `#own` and `#other-handler` have the same
broken address, so Firefox may have told only one of the two: not proved.
If it is seen again, give each image an address of its own and count the
error events with a listener of the test's.

## A notice stays after a live part follows again (2026-12-30)

Found while the gotchas of `guide/update-one-part.md` were tried. Looks only: the
part itself is right in both.

- [ ] A first call that failed says "This could not be done", and the notice stays
  after a later call follows.
- [ ] After 30 seconds with no place or no server, "No answer came. Please try
  again." appears, and stays after the page follows again by itself.
- [ ] When both are mended, their gotcha goes from the guide's page.

## What a server keeps on its disk, and what could live in a bucket (owner, 2026-12-30)

The owner: Kissly makes a lot of data on a server's disk. Take an inventory of what
can be copied to a bucket and fetched when it is wanted, so that it need not always be
on the disk. For later: after the first outside person.

- [ ] **The inventory first**: for each file, its size on a new site and on a busy one,
  how it grows, who reads it and how soon, and what is lost if it is gone.

| What | Size today | Could it leave the disk? |
|---|---|---|
| The database | The application's own | No: every request reads it |
| The server's log (`<db>.wal`) | **Grows with every save, for ever; a start reads all of it** | The most to gain. A design is there in which it goes altogether (`one-durable-thing.md`); before that, its old part |
| The failure record (`<db>.failures`) | 130 MB from the first start, never more | The older failures, fetched by their reference |
| Each deployed version | About 70 MB for a small application | All but the running one and the one before it |
| Backups | A whole copy each | Yes |
| Uploaded files | The application's own | A real site's are in a bucket already |

- [ ] What must hold: nothing leaves the disk before its copy was read back whole; a
  start never waits for the bucket; and what a person asked to be erased is erased there
  too.
- [ ] **One write says where a thing now lives** (from Dropbox's Magic Pocket, 2026-12-31):
  copy it, read the copy back, write one record that says "in the bucket", and only then
  delete it here. Stopped before the record, it lives on the disk and the copy is waste;
  after it, in the bucket and the file here is waste. No moment needs a person.

## Far ahead (owner, 2027-01-01)

Nothing waits for these, and they wait for everything above.

- [ ] Every request in a bucket, with copies of the database: `requests-in-a-bucket.md`.
- [ ] One person deleted from the past, and the rest still replayed: `delete-from-history.md`.
  The simple way first: delete, make a new copy, end the older files.
