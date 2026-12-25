# Active plans

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** An item below about its requests or events
is history.

## Mission critical

Defects that lose or misdirect a developer's code without a word. Fixed
before anyone outside is handed the framework.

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
  `src/framework/handler_dispatch_test.zig` (over
  `src/framework/testdata/binding/`).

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
  - A server left running across `tiger-web build` refuses the next
    sidecar it starts until it is restarted with the new build. In
    `tiger-web dev` a manifest-only change changes the project file too,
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
  manifest and not the project text), `src/framework/protocol.zig`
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
`docs/plans/worker-operations.md`. Owner, 2026-12-13: "a major problem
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
   Phase 2 (pending): scanner `[sim:*]` annotations — `docs/plans/simulation-testing.md`
   Phase 3 (pending): TS sidecar sim — same plan file.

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
   - **Sixteen dispatches waiting at once** (`in_flight_workers_max`).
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
     group (`docs/guide/workers.md`, "How long a worker may run").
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
   - [ ] **One worker can take every worker process** (found
     2026-12-10 of places; reworded 2026-12-17). The worker processes
     (4 by default, `--workers`) are shared, and a worker with a long
     timeout calling a service that has gone down can hold all of them
     for its whole timeout (up to 10 minutes, then the grace before the
     kill; a run is no longer run again). Until one ends, no other
     worker runs; dispatches wait in the 16 places, and once those are
     full every handle that dispatches one is refused. A cap per worker
     on the processes it may hold would keep the others running. Not
     designed: how the cap is set, and what a dispatch over it gets
     (refused, or waits).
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
     (`tiger_web_log`). Fixed (2026-12-11): SQLite's authorizer
     (`authorize` in `storage.zig`) denies a handler's SQL any action on
     a name beginning with `tiger_web_`, and ATTACH, DETACH and `PRAGMA
     writable_schema`; `schema apply` installs it too; the scanner stops
     at SQL literals that name the prefix.
   - [ ] **Refuse a handler's SQL a `tiger_web_` name: indirect paths
     left open.** (1) `ALTER TABLE x RENAME TO tiger_web_y`, in a schema
     or a handler's write: SQLite gives the authorizer the old name
     only, so a project can take a reserved name for a table of its
     own. It cannot reach the framework's table this way (that name is
     taken), only squat a later one. Closing it: compare the reserved
     names in `sqlite_master` before and after `schema apply`, and
     refuse ALTER in a handler's SQL. (2) A Zig handler's SQL that names
     the prefix and gets past the scanner (built outside it) stops the
     server at its prepare's assertion, as any native SQL that does not
     prepare, instead of failing the request. (3) Other PRAGMAs a
     handler's write may run (`journal_mode`, `synchronous`) are
     allowed: they do not reach the table, but change the database's
     durability.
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
   - Protocol spec: `docs/guide/sidecar-protocol.md`.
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

10. **E2e test handler failures** — 8 handler logic bugs
   update/search/dashboard rendering failures in sidecar mode.
   Not transport issues — handler TS code needs fixes.
   See: `examples/ecommerce-ts/test.ts` (67/75 pass).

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
   `tiger-web start --trace --trace-max=50mb` for startup tracing.
   `tiger-web trace --max=50mb :3000` for runtime toggle via admin socket.
   Bounded, auto-named, size limit enforced, RunState struct (no globals).
   Budget assertions in benchmark (smoke mode, ~10x actual values).

13. **Delete legacy storage methods** — cleanup, prerequisite for query cache
   All native handlers use query()/query_all()/execute(). Legacy methods
   (get/put/update/delete/list/search + per-entity variants) have zero
   external callers — only storage.zig's own tests use them. Delete:
   - 24 prepared statement fields + init + finalize (~170 lines)
   - 20 legacy methods (~500 lines)
   - 5 legacy helpers (bind_uuid, bind_ok, read_product, read_collection,
     read_order_item) (~90 lines)
   - 3 dead tests (roundtrip max u32, list filters, order insertion order)
   - 10 ReadView delegation methods (~40 lines)
   Total: ~800 lines deleted. Compiler-driven — remove fields, fix errors.
   After: storage has 3 read methods (query, query_all, query_raw) and
   1 write method (execute, execute_raw). Cache wraps these uniformly.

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
   The second command, `sidecars-restart` (`tiger-web dev`'s reload),
   came with worker gaps PR D: `src/framework/admin.zig`.

21. **build.zig: extract per-artifact builder functions** — DONE / promoted
   Done as a prerequisite of the per-operation dispatch work
   (`docs/internal/decision-runtime-topology.md`).

17. **Cut v0.1.0 release** — DEFERRED (was Phase 7 of release.md)
   All release-engineering primitives landed (Phases 0-6 + 5d of release.md,
   commits `6013ea2..58b7d02`). Phase 7's first cut deferred — at v0.1.0
   the framework boots and runs the ecommerce reference but isn't yet
   demonstrably useful to a stranger. Cutting now would use the version
   number as a CI smoke test for the release pipeline rather than mark a
   real milestone.

   **Trigger to un-defer (any one):**
   - A `docs/guide/` tutorial takes someone from `git clone` to running on
     their own server.
   - The reference app does something demonstrable end-to-end (auth flow
     working, a SaaS-y feature, a guestbook — anything one user would try).
   - One person other than the author has run the framework and given
     feedback.
   - External pressure (someone wants to depend on it).

   **Cut sequence when triggered:**
   1. Promote `CHANGELOG.md` `## TigerWeb (unreleased)` → `## TigerWeb 0.1.0`
      with date + TigerTracks song bullet (the release.zig script does this
      automatically when invoked with `--publish`).
   2. Trigger via `gh workflow run release.yml` (or web UI).
   3. Verify: both tags push (`v0.1.0` + `tigerweb-{sha}`), `release` branch
      fast-forwards, GitHub Release publishes, `release_validate.yml` runs
      against `ref: release`, devhub picks up the version, CFO begins
      fuzzing both branches per the 40/40/20 split.
   4. Re-enable npm publish if there's an actual consumer:
      - Generate npm token on npmjs.com (granular access, write to
        `tigerweb-node` package). Or set up trusted-publisher OIDC
        (preferred — no long-lived token; configure on npmjs.com
        package page → GitHub Actions → repo + `release.yml` workflow).
      - `gh secret set NPM_TOKEN` (skip if using OIDC).
      - Drop `--language=zig` from `.github/workflows/release.yml` so
        `LanguageSet.initFull()` runs all languages.
      - Restore `NODE_AUTH_TOKEN: ${{ secrets.NPM_TOKEN }}` env in the
        release.yml step (or remove for OIDC, which uses `id-token: write`
        permission already present).

   **What landed already (the substrate Phase 2 of roadmap_v1 needs):**
   - `Release` + `ReleaseTriple` types, `Multiversion`, `ReleaseList` —
     `src/framework/multiversion.zig` (cp from TB).
   - `-Dconfig-release` build option + comptime parse → exposed as
     `constants.config.process.{release, release_client_min, git_commit}`.
   - `CHANGELOG.md` initialized with TB-shape format + breaking-change
     header + `### Internals` section listing foundation commits.
   - `changelog.zig` + `release.zig` scripts wired into `zig build scripts`.
   - `release.yml` + `release_validate.yml` workflows ported from TB.
   - Two-branch model adopted (`main` + `release`).
   - CFO branch split active (40/40/20 + 3× weekend release-branch boost).
   - `breaking-change` GitHub label created.
   - `decision-package-naming.md` (locks `tigerweb-node`),
     `decision-changelog-format.md`, `decision-multiversion-format-uuid.md`.
   - `upstream-tb-sha.txt` records TB SHA `5d934474eac1c0e7bb975b9a3f23dff1b5166c55`.

18. **One name: `tiger-web`** — ✅ done 2026-12-05
   (`docs/internal/decision-project-compile.md`). The CLI is `tiger-web`,
   the config file `.tigerweb`, the generated directory `tigerweb/`.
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
   tiger-web; it's executable-but-unfuzzed and will silently rot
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
   const sim = @import("tigerweb/sim");
   var rig = try sim.Rig.init(.{ .seed = 12345 });
   defer rig.deinit();
   try rig.post("/products", "{...}");
   const resp = try rig.run_until_response(.{ .max_ticks = 500 });
   try expectEqual(resp.status, 200);
   ```
   ```ts
   // For TS handler authors:
   import { Rig } from "tigerweb-node/sim";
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
   tigerweb-node's package. Real-sidecar spawning under sim
   (instead of the stub) is the main new code path.

14. **Delete dead protocol code** — DONE
   Protocol frame functions already deleted in prior session.
   `io.readable()`, async `accept()`, and SimIO/TestIO equivalents
   deleted. Op enums cleaned up across IO, SimIO, TestIO.

---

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

The owner has parked live ("ignore live for now"; live may be switched
off). When it is picked up, settle these four on a real page before
adding any rule.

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

## `ctx.write`: a second way to write that does not work (2026-12-25)

A sidecar's handle can write with `ctx.write([sql, ...])` beside
`db.execute(sql, ...)`. It is not in `HandleContext`, the example does
not use it, and `docs/guide/where-a-rule-goes.md` names it once. A
handle that writes only by it always fails: the build decides whether an
action writes by looking for `db`, `worker` or a revoke
(`handle_may_write`, `src/annotation_body_checks.zig`), finds none and
marks it a read, and the server refuses its writes with "Rebuild the
project", which does not help. Nothing is saved.

Proposed to the owner, not ruled: remove `ctx.write`. The alternative is
to count it in `handle_may_write` and give it a type.

## Escaping in a render: after the alpha (owner, 2026-12-24)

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

## The site's essays: one story each (2026-12-24)

"Hidden control flow" and "Two copies of the truth" went live short on
purpose (owner: "pick just a few key points... and just shoot for
them"). Next to "Determinism" they assert where it proves. To do, at the
same length and in the same three-point shape:

- One short concrete story in each, in place of its most abstract
  paragraph (a moment, not a category: "a message is sent twice" is a
  category).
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
  - `tiger-web dev` watches the handlers' directory only: a change to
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
  reader, with its own guess at where a regular expression begins).
  The first two know no regular expression: one that holds
  a quote, a backtick or `//` (`/"/.test(v)`) is read as the start of
  a string or a comment, and the code after it on that line, or to the
  next such character, is not seen. Their headers say so and say each
  check errs towards refusing; that is argued per check, not built in.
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
  cannot touch `tiger_web_` tables** (2026-12-11).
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
  The count stays 8. Not bounded, and not built: a client that keeps
  taking a few bytes (each restarts the 90 s), an idle keep-alive
  connection and one that sent half a request (a live peer answers
  keepalive); they hold a connection, and the first a buffer. The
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
  refuses any other writer. Designed in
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
  get right: at most `in_flight_workers_max` rows, no finished rows
  kept, created by the server at start as `tiger_web_log` is, an id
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
  2026-12-11, `docs/internal/decision-sessions.md`): no `Secure`
  attribute (the server does not know whether it is behind TLS); no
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
- [ ] **A way to stop a server for a deploy** (the chat): the server
  is killed today. With live connections a deploy cuts every stream.
  Decide what a stop does (no new work, finish what is in flight).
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
- [ ] **Rebuild time** (the chat): 16 s for a rebuild of a project's
  server is long for a web framework's loop.
- [ ] **What nothing closes today** (measured 2026-12-11,
  `docs/internal/send-stall-findings.md`). The kernel's 90 s timeout
  closes a client that stops reading or vanishes; nothing closes a
  reader that trickles (each byte restarts the 90 s), which holds a
  large response buffer for as long as it reads, nor an idle
  keep-alive connection or a half-sent request from a live client
  (keepalive probes are answered), which hold a connection: enough
  idle clients hold all `max_connections`. Live updates' streams hold
  connections open by design, at most 64 of the 128, so idle clients
  and streams together can still take them all.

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
  by `live.zig` under `TIGER_WEB_VECTORS_WRITE` (`framework/vectors.zig`)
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

- [ ] **A request with no id still becomes the id of all zeros in the
  server and the SDK.** The example now refuses such an id in its own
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
  project made with `tiger-web new` starts with it. Fixed 2026-12-12
  as the example's create_order was: an id that is not 32 lowercase
  hex digits is refused, and the row's key is `ctx.id`.
- [x] **A comment inside a prefetch's return object drops the request
  to two round trips, silently.** Fixed 2026-12-12: the prefetch is
  read with its comments blanked (`comments_blank`), so a comment, and
  the word "for" in one, no longer changes how a request runs. The
  build prints a count of the operations of one trip and a line for
  each of two with its reason (`TwoTrips`, `two_trips_report`).
- [x] **`tiger-web build` writes a generated file that fails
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

- [x] **`tiger-web failures` through the CLI needs a release build.**
  The CLI passes the server's commands to `tigerweb/bin/tiger-web`,
  which only `tiger-web build` makes; under `dev` only the Debug server
  (`tigerweb/dev/bin/tiger-web`) exists, so a developer who never built
  is told to build first. The guide says to run the dev server's
  binary. Falling back to it for commands that only read is the
  owner's call.
  Done 2026-12-12: `failures`, which only reads, goes to the release
  server when it exists and else to the dev server; with neither, the
  CLI says to run `build` or `dev`. `start`, `trace`, `schema` and
  `benchmark` still take only the release server (`server_forward` in
  `cli.zig`).
- [ ] **`--help` after a server's subcommand is refused** (`tiger-web
  schema --help`, `tiger-web failures --help`: "unexpected argument").
  The commands' help is only in `tiger-web --help`.
- [ ] **A worker's run keeps no frames** in its record, with or without
  `--failures-inputs`: its CALL and RESULT are in the workers' shared
  memory, not a slot's. Starts with replay of workers, which the
  decision refuses.

## The browser engine (packages/client): left by its tenth review (2026-12-23)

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
  **2026-12-05, a third failure, kept** (`.git/tiger-gates/failures/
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
- **`pipeline_slots_max` is 4, measured.** Measured with the
  TypeScript sidecar across 1 to 32 slots on 2026-12-05 and 2026-12-06
  (`docs/internal/concurrency-findings.md`): the knee is 2; 4 and 8 are
  within 2% of it; 16 and more raise the mixed tail. What stays open is
  the decision below ("Reads stop gaining at 2 slots").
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
  connection of `src/framework/message_bus.zig` stuck in
  `.terminating` for 50 ticks is closed with its receive or send still
  in flight; on io_uring that operation can complete later into the
  connection after it is reused. The fix is the one streams use: shut
  the socket down and wait for both to come back.
- **The project test "the built server runs its sidecar, and restarts
  it" counts every `tiger-*` file in `/dev/shm`** (`src/project_tests.zig`,
  `shared_memory_count_all`), so the shared memory a killed server left
  behind, from any run, fails it. Remove stale regions before running
  it, or count only the test's own port.

### Investigated for the owner, 2026-12-05: nothing built

**Prefetch: lifting the restrictions on its shape.** Today a
TypeScript prefetch is one `return` of an object literal, the same
queries on every request, and not an expression-bodied arrow
(`docs/guide/prefetch.md`). The owner asked whether conditional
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
- [ ] Reads stop gaining at 2 slots; 16 and 32 slots raise the slowest
  percentile of mixed traffic from 2 ms to 17 ms. Decide the default
  (4 today) and an upper bound. Rechecked 2026-12-06 over four workloads
  on a RAM disk: 2, 4 and 8 within 2% of each other, 16 raises the
  mixed tail again. One machine only: other hardware not measured.
- [ ] More sidecar processes add no throughput. Say so in the guide.
  (Each no longer takes a core when idle, since 2026-12-06.)

### Owner decisions

Each has a recommendation; none blocks the worker work.

1. ~~Build for the builder's CPU, or pin a baseline?~~ **Done**
   (2026-12-05): baseline CPU and glibc 2.28 by default,
   `tiger-web build --cpu=native` for a server built where it runs.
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

Found while checking the architecture chat's answers about the next
tasks against the repository. "Run" means a
test showed it; "read" means it was found in the code and not run.
An item ticked off was fixed after; how is said at its end.

- [x] **The server stops when a sidecar's link closes while a two-trip
  mutation waits for the turn** (run; Debug and ReleaseSafe). Closing
  cancels the holder, giving back the turn resumes the waiter, and the
  waiter sends on the closing link: `sidecar_on_close`, `cancel_slot`,
  `drain_suspended_after_dispatch`, `resume_mutation_waiter`,
  `send_handle_render_for_slot`, then `assert(owner != 0)`
  (`src/framework/sidecar_dispatch.zig:255`). With the waiter in slot
  0 it is the `unreachable` at `src/framework/server.zig:3985`, whose
  comment says `.execute_route_prefetch` never lasts across the close.
  A sidecar crash, the 5 s response timeout, or `tiger-web dev`
  restarting the sidecar on a save all close the link, and
  `create_order` in the TypeScript example takes two trips. Shown by
  simulation tests in a scratch copy. Fixed: the close answers the
  waiting slot 503 too (since 2026-12-10: the failure page, nothing
  applied), and wakes nothing until every slot on the
  closing sidecar is reset; three "mutation turn" tests in
  `src/sim_sidecar.zig` (close with the waiter in either slot, and the
  response timeout).
- [x] **The response timeout always closes sidecar connection 0** (run,
  two sidecars): `timeout_sidecar_response` calls
  `terminate_sidecar_connection(0)` (`src/framework/server.zig:4083`)
  whichever channel the stuck slot is on. The stuck request stays
  pending, the healthy process is cut off, and the timeout fires again
  every tick. A CLI-built project has one sidecar, so only repository
  builds with more than one meet it. Fixed: the timeout closes the
  connection of the process the stuck CALL was given to, and counts
  from each CALL. Review of the fix found that a two-trip mutation that
  waited for the turn behind the stuck one was timed from its first
  CALL, so once the turn passed, its own healthy process was closed a
  tick later; its second CALL now restarts the clock. Sim tests "the
  response timeout closes the process that does not answer, not
  another" (the stuck request in slot 0 on connection 1, so slot and
  connection differ) and "a mutation that waited behind a stuck one is
  timed from its own CALL"; each fails without its fix, on every seed
  tried.
- [x] **The TypeScript reader misreads row sets with NULLs** (run:
  bytes written by `query_raw` read by `readRowSet` in
  `packages/ts/src/serde.ts`). Values carry no tag, and each column's
  type is taken from the first row (`src/framework/storage.zig`).
  `NULL` then `'ab'` reads as two nulls and leaves 4 bytes behind, so
  the next row set in the frame is misread; `'ab', NULL, 'cd'`
  throws; `SUM` over no rows throws; an empty BLOB throws. Every
  sidecar prefetch and worker query takes this path. `row_format_fuzz`
  checks Zig against Zig and the example schema is NOT NULL
  throughout, which is why nothing caught it.
  `docs/guide/sidecar-protocol.md` also gives the column layout wrongly
  (the code writes the tag, a 2-byte name length, then the name).
  Fixed (protocol version 8): each value carries its own tag, as the
  guide already said and as a parameter does, and a column is its name
  alone; an empty blob is read from SQLite as a blob, not NULL (it has
  no pointer). The cross-language vector has NULLs before and after
  values and a float in a column of integers; `query_raw` has a test
  through SQLite; `row_format_fuzz` gives each cell a type of its own.
- [x] **Multi-line HTML in a Datastar response arrives cut to its
  first line** (read): `encode_patch_event` writes one `data: elements`
  line before the whole fragment (`src/framework/sse.zig`), and in the
  SSE format every line needs its own `data:`. No page in the
  repository sends a Datastar request yet. Done 2026-12-11: one
  `data: elements` line per line, at CR LF, CR or LF (the signals
  event likewise), as Datastar's client reads them (its `fetch.ts`).
  A line break costs 15 bytes in the event, so a Datastar page fits by
  its encoded size (`http_response.page_fits`); the worst case, a page
  of only line breaks, fits up to 4,071 bytes in a connection's buffer
  and 8,167 in a large one, and over that is refused whole like any
  page over its limit. Sim tests on both paths, encoder unit tests,
  and an encode-then-read round trip in `render_fuzz`.
- [x] **TypeScript projects have no sessions** (read). Done
  2026-12-11 (`docs/internal/decision-sessions.md`): every CALL names
  the visitor and the user, a handle signs in or out, and a person's
  user id is no longer the first browser's (the example makes the user
  once, by email). What was found: The CALL carries
  no identity, so a handler never learns who is asking, and the server
  neither reads nor issues the cookie for sidecar operations. A
  TypeScript handler that returns `sessionAction` on a two-trip
  operation reaches `assert(user_id != 0)` in `format_cookie_header`
  (`src/framework/http_response.zig`) with a zeroed message, and the
  server stops. The example's login never asks for a session. On the
  Zig path, logging in re-signs the browser's anonymous id, so a
  person's id is that of the first browser they logged in from.
  Run (2026-12-09): the `sidecar_answer` fuzzer reproduces the stop
  (seeds 7 and 2 with `session_actions_sent = true` in
  `src/sidecar_answer_fuzz.zig`). It leaves session actions out until
  this is decided.
- [x] **A long two-trip prefetch can stop the server** (read; then
  run in a sim: `index out of bounds: index 4167, len 4113` in
  `execute_prefetch_query`). Declarations longer than `route_buf`
  (1 + 16 + body_max: 4,113 bytes for a TypeScript project) were cut
  with only a warning, and `execute_prefetch_query` skipped parameters
  without bounds checks, then sliced past the data. By arithmetic:
  `GET /products?q=` with 3,956 to 4,084 characters on the TypeScript
  example. Fixed: declarations that do not fit are refused whole (503,
  as an over-long route body is; since 2026-12-10 the failure page,
  trying again will not help), and a declaration is read by
  `parse_prefetch_declaration`, whose parameters go through
  `protocol.skip_params` (bounds-checked, fuzzed) instead of an
  unchecked copy of it. The log reader (`skip_writes_section`) and the
  replay tool had the same copy and use it too. Sim tests "2-RT:
  declarations longer than the slot holds are refused, not cut" and
  "2-RT: a declared parameter that runs past the RESULT fails the
  request", and a unit test of `skip_writes_section`; each fails
  without its fix. The limit itself, left to the owner then, was
  decided with the others (`docs/plans/limits.md`) and put in on
  2026-12-09 (425a837): declarations have a buffer of their own of
  128 KiB, and a prefetch declares at most 16 queries on every side;
  the slots moved to the heap first. The 4,000-character search is
  served (sim test "2-RT: a search of 4,000 characters on the
  TypeScript example is served").
- [x] **SQL from a sidecar can stop the server** (read, found
  reviewing the fix above; not run). Every SQL a sidecar sends, a
  prefetch declaration, a write or a worker's query, reaches
  `Storage.prepare_raw` (`src/framework/storage.zig`), which asserts
  the SQL is not empty and unwraps the statement SQLite prepared. For
  text that holds no statement (" ", "-- x") SQLite answers OK with no
  statement, so the unwrap stops the server too. And `bind_raw_params`
  casts SQLite's placeholder count to a byte, so SQL naming placeholder
  256 or higher (`?300`) stops it as well. The TypeScript sidecar
  refuses none of these in a prefetch, and only empty SQL in a worker.
  To do: `prepare_raw` answers null when nothing was prepared, the
  parsers refuse empty SQL instead of asserting it, and a placeholder
  count over 255 fails the query.
  Fixed (2026-12-09, 81bbe06): each fails the query or write through
  the failure its path had, with a warning; SQL is 1 to 4,096 bytes on
  every path, and more than 255 parameters fail the query. Sim tests
  for six SQL texts on the three paths (`src/sim_sidecar_sql_values.zig`);
  with each fix reverted, 13 cases stopped the server.
- [x] **A RESULT that counts writes but carries them cut short stops
  the server** (read, found reviewing the fix above; not run).
  `copy_writes_section_into_slot` (`src/framework/server.zig`) stops at
  a write that runs past the RESULT, or past the slot's buffer, without
  refusing the RESULT, so a mutation can reach `execute_parsed_writes`
  with a write count of 1 and no bytes, which it asserts against. A
  mutation's handle RESULT `[00 00][00][01][00]` does it. To do: refuse
  the RESULT when its writes section is shorter than its count says.
  Fixed (2026-12-09, ff9dd70): the answer is copied whole and read in
  place, and refused whole, nothing applied, when a write is cut short
  or over a limit. Sim tests for each refusal
  (`src/sim_sidecar_answers.zig`); each stopped the server without
  its fix.
- [x] **A value over 4 KB read by a sidecar's query stops the server**
  (read, 2026-12-07; not run). `protocol.write_value` asserted that a
  text or blob was at most `cell_value_max` (then 4,096 bytes), and
  `Storage.query_raw` hands it whatever SQLite returns. So a two-trip
  prefetch, a one-trip prefetch or a worker query that returns a longer
  value stops the server: `SELECT group_concat(name) FROM products`
  over a few hundred products, or a description a write stored (write
  parameters have no limit). To do: a value over the limit fails the
  query (500; since 2026-12-10 the failure page) instead of asserting. Whether 4,096 is the right limit
  for a value is part of the owner's limits decision.
  Fixed (2026-12-09, 181d132): `cell_value_max` is 65,535, for a value
  read and a parameter written; a longer value read fails the query
  with a warning naming the column. Sim tests for a value at the limit
  carried byte for byte and over it, for prefetches and worker queries;
  a scaffolded project stores and reads back 60,000 bytes.
- [x] **The TypeScript sidecar runs a handler with rows missing** (read,
  2026-12-07, found reviewing the limits). When a row set the server
  sent cannot be read (a value over the sidecar's own 4,096-byte limit,
  or any malformed row set), `dispatchHandleRender` logs the error and
  goes on (`packages/ts/src/sidecar.ts`, the `readRowSet` catch): that
  query's key and every later one are missing from `prefetched`, and
  handle and render run as if those rows did not exist, answering 200
  and perhaps writing on that basis. The worker path rejects instead.
  To do: fail the request.
  Fixed (2026-12-09, 5634944): rows that cannot be read fail the
  request before the handler runs (`prefetchedRead`, `answer.ts`).
  Tested in `packages/ts/test/sidecar_limits_test.ts`.
- [x] **The TypeScript sidecar cuts a page that does not fit its
  answer** (read, same review). The page is encoded into what is left
  of the 256 KiB result buffer with `encodeInto`, whose `read` is never
  checked, and the overflow check after it cannot fire. The cut page
  arrives as a valid, shorter answer; the server then cuts it again to
  the room left in the slot (`copy_html_remainder_into_slot`). With
  large writes the writes commit and the browser gets part of a page,
  with 200. To do: the SDK refuses a page that does not fit.
  Fixed (2026-12-09, 5634944 and ff9dd70): the SDK refuses at the
  render a page that does not fit what the answer has left, or is over
  `page_max`; the server cuts nothing and refuses an over-limit page
  whole. Shown by `sidecar_limits_test.ts` and by a scaffolded project
  (the request fails and its write is absent).
- [x] **A Zig handler's writes are not bounded, and the log record
  drops or corrupts what does not fit** (read, same review).
  `WriteView.execute` runs the SQL and then records it: past the record
  buffer it skips the record without a word; a parameter that does not
  fit leaves its type tag without its value, still counted; a 256th
  write overflows a byte counter; a record near 256 KiB fails an
  assertion when the entry is prepared (`src/framework/storage.zig`,
  `src/framework/wal.zig` `prepare_writes`). A skipped or corrupt
  record makes the log disagree with the database. Zig handlers only.
  Fixed (2026-12-09, 0bedee8): a native handle is held to a sidecar's
  limits (21 writes, 65,535-byte values, writes and dispatches within
  one log body; SQL length and parameter count are compile errors). A
  write over a limit is not run, and the request is rolled back and
  failed, nothing logged. Sim tests at and over each limit
  (`src/sim_sidecar_native.zig`); against the commit before, two
  stopped the server and two answered 200 with the log wrong.
- [x] **An async TypeScript handle loses its writes and reports
  success** (read, 2026-12-07, found taking stock of what a developer
  has). `dispatchHandleRender` takes the Promise an async handle
  returns as an object (`packages/ts/src/sidecar.ts`): its status reads
  as `ok`, writes made after the first `await` land after the answer is
  built and are cleared by the next request, and a rejection goes
  unhandled. The scanner refuses `async` only in a prefetch. An async
  render is sent as the text `[object Promise]`. To do: the scanner
  refuses an async handle or render, and the sidecar refuses a Promise.
  Fixed (2026-12-10, dbdae02): an async route, prefetch, handle or
  render is refused by the build, when the sidecar loads the handlers,
  and a promise one returns at the call (`packages/ts/src/synchronous.ts`).
- [ ] **A prefetch written as an arrow with an expression body is read
  with the next function's body** (found 2026-12-10). For
  `export const prefetch = (msg, db) => none;` (an expression, not
  `=> ({`), the scanner takes the next `{` of the file as the
  prefetch's body. If a worker follows in the same file and its body
  `await`s, as a worker's does, the prefetch is refused as one that
  waits. The check of `async` in its declaration was fixed the same day
  (it stops at the `=>`); its body was not. Fixing it means changing
  how the scanner finds where a function's body starts
  (`function_body_open` in `annotation_body_checks.zig`): an arrow whose
  body is an expression has no brace of its own.
- [x] **A sidecar stuck in a synchronous loop is never replaced**
  (read). The response timeout closes its connection, and the
  supervisor has no kill: it waits for the process to exit, which a
  sidecar does when it sees its control socket close
  (`src/framework/supervisor.zig`, `Process.step`). A blocked event
  loop never sees it, so the process stays, hung, and no other is
  started in its place. The comment on `pending_since` said "SIGKILL
  if exceeded" (corrected). Fixed (2026-12-10): the bus asks the
  kernel for the peer's pid at accept; a process given up on for
  cause (timeout, violation) is named by the server and killed by
  main.zig, its process group under the supervisor, the pid itself
  under `dev`; no worker is sent while a kill is not yet done
  (`decision-sidecar-fault-model.md`, "Killing a sidecar the server
  gave up on"). Held by `sim_sidecar_lifecycle.zig` and by two
  `test-project` tests with a handler in `for (;;) {}`. Since
  2026-12-23 by the id the supervisor started the process with, not a
  pid ("Killing a sidecar: only its parent signals it").
- [ ] **The request that timed out is told "try again", like the ones
  queued behind it on the same sidecar** (read, 2026-12-10). Every
  request waiting on a sidecar that is given up on gets the failure
  page, nothing applied; for the one whose handler hung, trying again
  hangs again. Telling it apart from those that were only waiting
  needs the sidecar to say which CALL it is running.
- [ ] **Sim runs at the same time break each other** (seen by the
  reviewers of the timeout fix, running tests in parallel; not rerun
  here). The worker sim tests share one log file,
  `/tmp/tiger_sim_sidecar_worker_test.wal` (`src/sim_sidecar.zig`), so
  a second run, say the gates beside another test run, fails a worker
  test with a lineage mismatch.

Found 2026-12-09, putting the limits in (`docs/plans/limits.md`):

- [ ] **A read operation's Zig handle writes outside a transaction**
  (read). A handle that is not a mutation gets a write view with no
  transaction (`commit_handle`, `src/framework/server.zig`): its
  writes, or those made before a refusal, commit one by one, and none
  is logged. The scanner decides from the source which handlers write.
- [ ] **A `u64` parameter above the signed 64-bit maximum stops the
  server** (read): `bind_param` and `record_param`
  (`src/framework/storage.zig`) cast it to `i64` unchecked.
- [ ] **A worker QUERY that cannot be parsed is never answered**
  (read): `handle_query` (`src/framework/worker_dispatch.zig`) logs it
  and returns, so it is read and logged again on every poll until the
  worker's deadline.
- [ ] **SQLite prepares only the first of several statements** (read):
  `prepare_raw` ignores the rest, so `SELECT 1; DELETE …` runs the
  `SELECT` and drops the `DELETE` without a word.
- [ ] **`Connection: close` is ignored on a sidecar operation's
  response** (run, during the pool measurement): the server answers
  keep-alive and leaves the connection open. The render sets the
  connection's flag from the response's (`commit_render_sidecar`,
  `server.zig`). The native render does the same (`commit_render`);
  not run there.
- [ ] **A new connection waits about 10 ms for its first response on a
  LAN** (run, same): the median was exactly the 10 ms tick. Not
  investigated; perhaps the same as "a new connection is accepted on
  the next tick" above.
- [ ] **A Zig handler's typed read cuts a text longer than its field**
  (read): `read_column` (`storage.zig`) warns and truncates. A
  sidecar's read of the same value fails the query instead.
- [ ] **A Zig handler's page over the send buffer stops the server**
  (read): the HTML writer's assertion (`html.zig`), or the panic in
  `encode_response` (`src/app.zig`). A native page does not borrow
  from the pool, and a Datastar page renders into a 64 KiB scratch
  buffer first.
  Partly fixed (2026-12-10, da17a4c): a Datastar page that fits the
  scratch buffer but not the response (65,137 to 65,536 bytes) is
  answered with the failure page, "saved" only if the commit kept a
  write or dispatched a worker; the server checks every page before
  `encode_response`, so its panic is no longer reached. Open: a page
  past its render buffer (65,152 bytes for a navigation, 65,536 for
  Datastar) still stops the server at the HTML writer's assertion.
- [x] **The CI example script stops before its freshness check** (run:
  the two files differ): `src/scripts/ci.zig` compares
  `examples/ecommerce-ts/schema.sql` with
  `examples/ecommerce-zig/storage/schema.sql` before it checks the
  generated files, and the TypeScript schema has six worker columns
  the shop's lacks. Fixed 2026-12-10: see "CI on the 2026-12-10 push"
  below. The comparison itself is gone the same day: the two shops'
  schemas are no longer meant to be the same
  (`docs/internal/decision-two-shops.md`).
- [ ] **`cli.zig` has no test** (read): no test block and no test
  binary, so the `.tigerweb` parser is tested only through
  `test-project`.
- [ ] **`query_dispatch_fn` in `src/app.zig` has no caller** (read),
  kept for an interface check.
- [ ] **`serde.ts` still has unused frame helpers** (read):
  `readFrameLength` and `writeFrameHeader`.
- [ ] **No fuzzer reaches a native handle's write refusal** (read): the
  shop's handlers cannot exceed the limits. It would take a test-only
  handler in the shop's project.

Reported by the same checks and not yet looked at again:

- [x] TypeScript render output over about 64 KB stops the server (the u16
  length at `src/framework/server.zig:3136`, or the send-buffer panic
  in `src/app.zig`). A writes section over about 64 KB does too, by
  reading (2026-12-07): the slot's handle buffer is 105,824 bytes but
  its offsets and lengths are 16 bits (`copy_writes_section_into_slot`
  casts them). Writes past the buffer are cut and then fail (500).
  Fixed (2026-12-09, ff9dd70 and a6ca9bb): one 262,134-byte answer
  buffer with 32-bit offsets; a page up to 130,688 bytes borrows a
  large buffer from the pool, and one over it is refused whole. Sim
  tests for writes over 64 KiB read back byte for byte and for pages
  at and over each budget. A Zig handler's page is not covered: see
  the items of 2026-12-09.
- The build plans a query assigned inside an `if` or a `while` for
  one trip, and the server then runs it on every request.
- `tiger-replay` panics on any file path (`src/replay.zig:623`).
- The scanner (taking stock, 2026-12-07): a status returned through a
  variable was not seen (refused since 2026-12-22,
  `status_not_literal`); more than 16 statuses in one handle fail
  an assertion in the scanner; a mistyped phase word (`[hanlde]`) is
  read as an ordinary comment; render SQL is checked as reads, but the
  sidecar gives render no `db`.
- [x] The C addon, given a result larger than the slot, skips the copy but
  still publishes the result's length and computes its checksum over
  that many bytes, reading past the slot (`packages/ts/native/shm.c`;
  noted by the limits review, not checked). Fixed (2026-12-09,
  5634944): a result longer than the slot is not written and no length
  is published; the addon throws. Test in
  `packages/ts/test/shm_poll_test.ts`.
- `tiger-web schema reset` leaves the log and SQLite's `-wal` and
  `-shm` beside the new database, and the next start is refused.
- ~~A worker past its deadline that then queries the database waits,
  keeping a sidecar core busy, until its slot is given to another.~~
  Done (2026-12-17): its slot is `stopping` and given to no other run;
  its process aborts `ctx.signal` and is killed after
  `worker_stop_grace_ms`.
- None of the commits since 2026-05-31 has been pushed, so CI has run
  on none of them; that day's run failed.

Documents that contradict the code: `docs/guide/live-partial-updates.md`
(a builder deleted in March; rewritten 2026-12-11), `docs/guide/pagination.md`,
`docs/guide/scaling.md`, `docs/guide/sidecar-protocol.md` (8 slots; the
code has 4), and the inbox, tick and outbox loop that CLAUDE.md still
describes, removed 2026-04-04. Seen 2026-12-09: CLAUDE.md's logging
section names `timeout_idle` in `server.zig` and a "timed out" mark;
neither exists, and the server has no idle timeout of its own (the
kernel's TCP timeout, set in `io.zig`, closes a dead peer). Its Quick
Reference points to `docs/plans/benchmark-tracking.md`, which does
not exist.

Found 2026-12-10, with the failure page (da17a4c,
`src/framework/failure_page.zig`, `docs/plans/limits.md`):

- [ ] **A project gives its own failure page.** Owner, 2026-12-10:
  wanted later, not allowed yet. The page is generic and plain, fixed
  at comptime.
- [x] **A failure page carries no cookie** (read): it is a fixed
  response with no `Set-Cookie`, so a session action on the same
  response (a login, a logout, a new visitor's cookie) is lost with the
  page. Done 2026-12-11: a new visitor's cookie is on every failure
  page, and the page of writes saved and not shown carries the
  session's change too.
- [x] **A sidecar's failure flag is answered "try again"** (read).
  Done: it is answered `failed`. Every flag comes from a sidecar that
  ran the request and refused it, and the same request fails the same
  way; no protocol change was needed (`docs/plans/limits.md`, (a)).
- [ ] **A Zig handler's query that fails returns null, the same as not
  found, so it never reaches the failure page** (read).
  `Storage.query` (`src/framework/storage.zig`) returns null for any
  step that is not a row: no row, busy, an error, corruption.
  `query_all` stops at a step that fails and returns the rows read
  before it, so a failure reads as fewer rows. A handler cannot tell a
  failed read from an empty one, and answers as for missing data.
- [x] **A protocol violation did not restart the sidecar** (read). Done:
  the server closes the connection of the process that sent it
  (`docs/plans/limits.md`, (b)).
- [x] **A worker completion whose answer is refused was delivered three
  times** (read). Done: it is dead at once, not delivered again, to the
  same process or to one replacing it (`docs/plans/limits.md`, (c)).
  Since 2026-12-17 there are no completions: a named operation that
  does not commit is followed by the failure operation, and a failure
  operation that does not commit ends the dispatch dead.
- [ ] **Four refusals the SDK does not make at the call** (read), so
  they fail their request and keep the sidecar instead of closing it:
  a dispatch naming no worker (`worker.<name>` takes any name at run
  time), writes or dispatches from a read (the SDK does not know which
  operations write), a Datastar page between 130,672 and 130,688 bytes
  (the SDK checks only a full page's budget), a two-trip route body
  over `body_max` (READY does not check that the SDK's `bodyMax` is the
  server's). Each closes once the SDK refuses it at the call with the
  server's bound: the worker names and which operations write in the
  generated registry, the request's kind in the CALL, `body_max` in
  the READY checksum.
- [ ] **`zig/download.win.ps1` still names only the mirror that was
  unreachable on 2026-12-10** (`zig/download.sh` and `src/toolchain.zig`
  fall back to ziglang.org).
- [x] **CI on the 2026-12-10 push failed in every job at the compiler
  download.** `zig/download.sh` fetched Zig only from the mirror, which
  now redirects to a host that resets the connection; the CLI
  (`src/toolchain.zig`) had the same single source, so a new user's
  first build failed too. Done: both try the mirror, then ziglang.org,
  and check the same SHA-256 whichever answered.
- [x] **CI on the 2026-12-10 push, once the compiler downloaded
  (run 48514195400), failed for three more causes.**
  - [x] `smoke`: tidy's "no large blobs" test reads the whole history
    and refuses a shallow clone; the job checked out at depth 1. Done:
    the checkout fetches the full history (TigerBeetle's
    `fetch-depth: 2147483647`). No other job runs tidy. A developer's
    clone is never shallow, so the gates cannot see this; the comment
    in `ci.yml` says why the depth is there.
  - [x] `clients` on macOS: `macos-latest` is now macOS 26 (Xcode
    26.6). From the 26.4 SDK on, libSystem's stub lists only
    arm64e-macos, and Zig 0.14.1 does not match it (fixed in Zig by PR
    #31673, after 0.14.1), so the build runner fails to link
    (`undefined symbol: _abort`). Done: the job is pinned to
    `macos-15`; back to `macos-latest` when Zig is upgraded past the
    fix. Not tested here (no Mac): the next push is the test.
  - [x] `clients` on Linux: the two shops' schemas differed (bf4f105,
    2026-12-05, added six worker columns to the TypeScript one only).
    da9cbed made them the same bytes: the six columns in the Zig
    shop's `storage/schema.sql` too, at schema version 4 (the v3
    migration displaced). Reversed the same day (owner, 2026-12-10):
    the two shops no longer share a schema, so the comparison is
    removed and the Zig shop's `schema.sql` and `project.zig` are back
    to what they were before da9cbed (version 3 and its migration).
    The decision: `docs/internal/decision-two-shops.md`; what syncing
    could have given and never did: "A differential test of the two
    runtimes on a common core of the shop" below.
  - [x] The gates did not catch the schema. da9cbed moved the
    comparison from `ci.zig`'s example section (after `npm install`)
    to `ci -- smoke`; it is now removed altogether (above). Kept from
    that fix: the gates run `ci -- smoke`, a new `ci -- scan` (the
    canonical scan with `--registry-check` and its freshness check,
    now ordered after the scan), and `bench`. What CI still runs
    beyond the gates is listed at the top of `src/scripts/gates.sh`.
- [x] **`devhub` on main fails after 21 minutes: the coverage run of
  the `wal_recovery` fuzzer passes the script's 10-minute limit**
  (run 48514195400). Metrics ran and were uploaded (6 minutes);
  coverage then ran every fuzzer under kcov at
  `--events-max=100000`, and `kcov ... tiger-fuzz --events-max=100000
  wal_recovery 92` was stopped by `shell.exec`'s default timeout
  (`ExecTimeout`, `devhub.zig` `devhub_coverage`). The fuzzer was
  added on 2026-12-05 and never ran in devhub before this push. Pages
  was not deployed. Done: each fuzzer has its own count under kcov
  (`coverage_events_max` in `devhub.zig`, as TigerBeetle's devhub
  names one per command), with its measured time; a fuzzer without one
  does not compile. `wal_recovery` runs 10,000 events: its work grows
  faster than its events (the log and its transactions grow; each
  restart reads all of it), 8.7 s under kcov here, 24.4 s at 20,000.
  The others stay as they were; the slowest is `row_format`, 39.7 s at
  100,000. `sidecar_answer` (10,000 events, 3.7 s here) runs after
  `wal_recovery` and so has never run in devhub on CI. Measured on this
  workstation (kcov 43); CI's times are not known until the next push.
- [x] **`clients` on macOS (run 48523276263, once `macos-15` linked):
  `./zig/zig build` failed twice.**
  - [x] `run patchelf failure ... FileNotFound` in `native-addon`. The
    Linux addons were built for a bare `x86_64-linux`, which Zig
    resolves to musl, whose dynamic libc is `libc.so`; f33a8ed
    (2026-05-04) renamed that entry to `libc.so.6` with `patchelf` after
    the link, on every host, so a Mac (or any machine without patchelf)
    could not build the repository. CI's Linux runners passed only
    because their image happens to carry patchelf: no workflow installs
    it. Done: the Linux addons are built for `-linux-gnu.2.27`, as
    TigerBeetle's Node client is; they need `libc.so.6` (and
    `libpthread.so.0`, `librt.so.1`) from the link, and nothing runs
    after it. `tiger-web build` on a user's machine never needed
    patchelf (the CLI carries the addon; the server build does not
    touch it). Not done: no musl addon, so the sidecar does not load on
    Alpine (the musl build it used to be was renamed to glibc's anyway).
  - [x] `src/zig_sidecar.zig:219: type 'void' has no members`: 576a000
    (2026-12-05) checked the control socket with `MSG.DONTWAIT`, which
    Zig's darwin `posix.MSG` does not have. Done: the socket is made
    non-blocking (`fcntl`) after READY, and `recv` takes no flags.
  - Cross-compiled from Linux for `aarch64-macos` and `x86_64-macos`,
    after both fixes, everything clean: `zig build` (install: the CLI,
    `tiger-web`, fuzzers, scripts, `zig-sidecar`), `native-addon`, the
    TypeScript example's server through `build_project.zig` (Debug and
    ReleaseSafe), `unit-test-build`, and the `test-project` binary
    (compiles; cannot run here).
- [ ] **macOS: what only a Mac can tell** (read, not run):
  - Every test in `src/project_tests.zig` skips on anything but Linux,
    with no reason given, so on macOS `test-project` runs nothing. The
    macOS leg checks only the build, the example's build, the addon
    rebuild, a scaffold and `tiger-web dev --timeout=3` with `sleep` as
    the sidecar: the real sidecar never loads the addon there, and no
    request reaches a server on a Mac in CI.
  - The SHM regions (`shm_bus.zig`, `worker_dispatch.zig`, the addon):
    `shm_open` + one `ftruncate` + `mmap`, which macOS allows once per
    object (a second `ftruncate` fails there; none is made). Names are
    `/tiger-<port>[-workers]`, under macOS's 31-byte limit; the addon
    gets the same leading slash. Unverified.
  - The server's IO is kqueue (`io/darwin.zig`, TigerBeetle's); our own
    additions in `io.zig` (`try_accept`, `run_once_for_ns`) compile for
    darwin and have never run on it.
  - The sidecar's process group (`supervisor.zig`, `pgid = 0`,
    `kill(-pgid)`): POSIX, unverified on macOS.
  - `tiger-web dev` watches by polling `stat` on macOS (inotify on
    Linux); `dev` reloading on a Mac has never run.
  - Clocks (`time.zig`): darwin path is TigerBeetle's.
  - Linux only, outside the macOS leg: `message_bus.zig`'s test IO
    (`MSG.DONTWAIT | MSG.NOSIGNAL`), `wal_recovery_fuzz.zig`
    (`/dev/full`, `std.os.linux.getpid`), `sidecar_limits_test.ts`
    (loads `${arch}-linux` only).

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
    its `timeout_at`) and restores inventory; TypeScript has neither
    (a TODO in its handle).
  - `cancel_order`: Zig gives the order's items back to inventory;
    TypeScript only sets the status.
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
  - A Zig query that fails returns null, read as not found; the same
    failure on the sidecar side gives the failure page. Seen only
    with storage faults: run without faults (exclude), or with them
    and it is reported, correctly.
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
  server with `npx tigerweb-sidecar`) over real processes, real TCP
  and the real clock. So the TypeScript side is not deterministic: a
  failure can be reported with its seed but not replayed exactly.
  Starting the Zig shop's server the same way exists too
  (`src/integration_tests.zig` spawns `zig-out/bin/tiger-web`). A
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

## Storage boundary gaps (from audit)

High priority:
- Assert bind parameter count matches SQL placeholders (1 line)
- Assert bind return codes `rc == SQLITE_OK` (~10 lines)

Medium priority:
- Assert column names match struct field names on first row (~15 lines)

Low priority:
- Retry cap on busy (storage can retry forever)
- query/query_all error discrimination (interface change)
- query_all truncation detection (documentation or comptime)
- Write failure model: panics (TB) vs returned errors (web) — decide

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

## Tiger Web LSP — typed handler contexts for all languages

The correct primitive for user-space type inference. Replaces the
per-language generated declaration files approach (7.8 + 7.9).

One custom LSP serves all languages:
1. Reads `tigerweb/manifest.json` (operations, prefetch keys, statuses)
2. Reads `schema.sql` (column names and types per table)
3. Maps filename → operation (`src/list_todos.ts` → `list_todos`)
4. Provides completions + hover for `ctx.prefetched.*` and `ctx.status`

Language-aware only for type FORMATTING (struct vs interface vs class).
Type EXTRACTION is language-independent (from manifest + schema).

Works alongside existing language LSPs (tsserver, gopls, pyright) —
VS Code supports multiple LSPs per file. The Tiger Web LSP provides only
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

## Typed schemas — SUPERSEDED by Tiger Web LSP

Previously: generate per-language `.d.ts` / `types.go` from schema.
Now: the Tiger Web LSP reads manifest + schema.sql and provides types inline
for all languages via a single LSP server. See "Tiger Web LSP" section above.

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
- worker_dispatch.zig SlotHeader lacks slot_state field (shm_bus.zig has
  it). Different SHM regions, different protocols — correct but needs a
  comment explaining why the layouts differ.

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
  cleared, tidy is NOT in the `tiger_unit_tests.zig` aggregator and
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
- Snap testing: `framework/stdx/testing/snaptest.zig` is ported from TB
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
- **`parse_seed` for commit-hash seeds.** Port TB's
  `testing/fuzz.zig:90` shape — accept 40-char hex (git commit
  hash) and truncate u160→u64. Lets CI pass `$(git rev-parse HEAD)`
  as the fuzzer seed so failures reproduce from the commit alone.
  ~10 lines in `src/fuzz_lib.zig`. Trigger: when a CI fuzz failure
  ships and the seed-from-commit shape would have made the repro
  one-line. Reference: `docs/plans/snaptest-ci.md` Phase 2.
- **Sidecar-mode SLA bench.** `tiger-web benchmark` exercises the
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
  The irony: the "microservice architecture done right" looks like a monolith with async workers. Which is what Tiger is. The industry spent a decade distributing systems that should have    
  stayed on one machine, then spent another decade building tools to cope with the distribution. Tiger skips both decades.                                                                     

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

## framework/io.zig wrapper — invisible TB drift (tracked, deferred)

`framework/io.zig` (292 lines) wraps `framework/io/linux.zig` (cp'd from
TB) to bridge raw-i32 callbacks → typed callbacks + add operation
tracking. The split required editing TB's `io/linux.zig:15` to import
from `../io_defs.zig` instead of `../io.zig`. **This is an inverted
cp-discipline:** TB's file now contains a tiger-web-specific edit, so a
future TB refresh of `io/linux.zig` will silently overwrite it.

Two paths to resolve:
1. Drop the wrapper. Have callers consume TB's typed callbacks directly.
   Larger surface change — every caller of `io.recv` / `io.send` / etc.
   would need to adapt. Defer until we have a session focused on this.
2. Move the wrapper logic INTO `framework/io.zig` as the only file (no
   `io_defs.zig`), and accept TB's `io/linux.zig` as the cp'd
   foundation. Less invasive but means our `io.zig` actively diverges
   from TB's `io.zig`.

Either choice is a separate session — not this one. Flag the existing
divergence at the top of `framework/io.zig` so it's visible.

## TB-saturation pass on src/framework/server.zig (deferred)

Two TB primitives are under-saturated relative to the reference repo;
both are pure documentation/cross-check (no behavioral change), but both
compound over time as the codebase grows.

- **`maybe()` saturation.** TB has 265 `maybe()` calls; tiger-web has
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
