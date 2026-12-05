# Runtime topology — config-driven polyglot dispatch

## Goal

Land the runtime topology primitive correctly: one `tiger-web` binary that
dispatches each request to the right handler runtime (native Zig, TS sidecar,
future Python/Go) based on per-operation routing. Config file declares
runtimes; codegen records per-operation runtime; framework dispatches via
table at runtime. **Closes out the brand fragmentation** (`focus` binary
disappears) and **the comptime split** (`-Dsidecar=true|false` flag is
removed) in one architectural commit.

**Prerequisites land first** (Phases 0a + 0b): SQLite bundling discipline
(framework storage primitive, plugin substrate ready) and per-artifact
builder functions in `build.zig` (match TB's orchestration pattern, so
Phase 2's new wiring lands in clean per-builder functions instead of
adding to a monolithic `build()`).

Deferred subsystems (multi-runtime supervisor, cross-runtime dispatch,
per-runtime resource limits) are filed as separate plans triggered by
real demand.

## TB alignment per phase (audit trail)

Each phase has one of three labels documenting its relationship to
TigerBeetle's patterns. Used loosely the term "TB-shape" obscures real
divergences; this table makes them explicit.

| Phase | Label | Reasoning |
|---|---|---|
| 0a — SQLite bundling discipline | **TB-1:1** | Per-artifact `link_sqlite()` matches TB's per-artifact `linkLibC()`. No abstraction layer over C linking. |
| 0b — per-artifact builder functions | **TB-1:1** | Mirrors `build_tigerbeetle_executable`, `build_vopr`, `build_vortex` — struct-of-deps pattern, modules created once, thin orchestrator. |
| 1a — `pipeline_slots_max` measurement | **TB-different problem** | Deferred (not tractable pre-Phase-2). TB sizes constants like `replicas_max` from consensus protocol analysis, not workload measurement, because they don't have variable-cost-per-slot in the same shape. |
| 1b — codegen records runtime per operation | **TB-different problem** | TB doesn't host polyglot user code. Per-operation runtime metadata is tiger-web-specific. The mechanism (codegen output as comptime data) IS TB-shape (matches TB's state-machine variant selection at `vopr.zig:25-29`). |
| 2 — unify request pipeline, drop `-Dsidecar` | **TB-1:1 mechanism, arch divergence** | Mechanism (one stage machine; comptime switch with `inline else` at EXECUTION stage) matches TB exactly per `state_machine.zig:2473-2519`. Architectural choice (one binary hosting both transports vs TB's separate binaries) diverges; justified by polyglot value prop and framework category. See divergence section below. |
| 3 — brand merge, one binary with subcommands | **TB-1:1** | Mirrors `tigerbeetle format/start/version/recover` pattern. Eliminates the second user-facing binary. |
| 4 — gates green + migration | **TB-shape (process)** | All four CI gates is our adoption of TB's `ci -- smoke` discipline. Migration cleanup has no TB-specific shape. |

## Documented divergences from TB

Listed in detail because TB-discipline says burden of proof is on the
divergence, and these need explicit justification when audited later.

### Phase 2: unified request pipeline (native + sidecar via staged dispatch)

**What we're doing:** unify native and sidecar request handling into
ONE stage machine. Native handlers become staged (like sidecar is
today) — same slot lifecycle, same stage transitions, same dispatch
contract. The transport differs per op at the EXECUTION stage:
- Native ops: in-process function call to the Zig handler
- Sidecar ops: SHM CALL frame written, awaiting RESULT

The stage machine doesn't care about transport. Per-op routing happens
inside the EXECUTION stage filler via `runtime_for_op(comptime_op)`.

**What TB would do:** TB has one stage machine for all replica
requests. They don't have parallel pipelines for different transports.
Their `inline else` over operation tags dispatches to per-op
execution functions inside the same stage machine. We're adopting
the same primitive — one pipeline, comptime per-op dispatch within it.

**The architectural divergence isn't dispatch shape — it's transport
choice.** TB has no polyglot, so their EXECUTION stage filler is
always "call the appropriate Zig function." Our EXECUTION stage filler
is "call native function OR send SHM CALL frame," chosen comptime per
op. Same stage machine; different filler.

**Why this is more TB-shape than the prior sketch:**

The earlier Phase 2 plan proposed two parallel pipelines with a
comptime branch at the entry point. Audit caught the deeper issue:
sidecar dispatch is async/staged today (`server.zig:457` early-returns
to `try_shm_dispatch`), native dispatch is sync (function-call chain
within a tick). Branching at entry preserves the parallel-pipeline
architecture forever.

Unification removes the parallel pipelines. Native joins the staged
shape sidecar already uses. After the unification, only one pipeline
exists; the `try_shm_dispatch` early-return goes away; the stage
machine handles both transports per op.

**Free wins from unification:**

1. **Native gets pipelining.** Today native is locked at 1 in-flight
   request (synchronous dispatch). With staged dispatch, N concurrent
   in-flight requests (one per slot). Up to ~4× throughput at peak
   for native deployments. Closes the deferred Phase 1a question:
   `pipeline_slots_max` becomes meaningful for native too.
2. **Mixed deployments share one machine.** A polyglot deployment
   with both native and sidecar handlers gets uniform pipelining;
   slot scheduling is one decision, not two.
3. **`try_shm_dispatch` and `commit_dispatch` collapse.** ~200-350
   LOC of parallel-pipeline state tracking removed (Decision C
   keeps native render zero-copy and introduces an
   `execute_shm_writes` stage helper, so the collapse is smaller
   than the initial sketch's ~600 estimate).
4. **Polyglot expansion is trivial.** Future Python/Ruby sidecars
   are just additional EXECUTION stage fillers — same stage machine.

**Cost analysis (per-request stage overhead):**

- Native today: sync dispatch within one tick (no stage state
  transitions on the fast path).
- Native after: 4 stage transitions per request (route → prefetch →
  handle → render). Each is a state update + slot accounting.
- Estimated overhead: ~1-5 µs per request.

**Pipelining benefit:** up to N× throughput where N = pipeline_slots
(today defaulted to 4). Crossover (overhead repaid) at any
concurrency > ~1.05× single-thread, i.e., essentially always for any
realistic workload.

**Net:** for native deployments at meaningful concurrency, the
overhead is ~5-10% per-request CPU at typical workload shapes; the
pipelining benefit dwarfs it (up to 4× throughput). For
single-request-at-a-time native deployments, overhead is microseconds
in absolute terms (invisible at any human latency budget).

**Burden of proof:** met. The framework's category (one binary, both
runtimes coexist) plus the architectural choice (unified stage
machine) plus the throughput win (native pipelining) all point the
same direction. TB's stage-machine pattern verified at scale (1M+
tx/s). We adopt their primitive.

### Mechanism: comptime per-op transport at EXECUTION stage (TB-1:1)

`runtime_for_op(comptime op: Operation) Runtime` — comptime function
sourced from the manifest, lives in
`src/generated/handlers.generated.zig` (already landed in commit
`d6f1597`).

Stage machine's EXECUTION stage filler:

```zig
inline else => |comptime_op| {
    if (comptime runtime_for_op(comptime_op) == .native) {
        // In-process call to native Zig handler. Returns immediately
        // (or ticks-later if the handler has its own async needs).
        const H = HandlerModuleType(comptime_op);
        const result = H.handle(slot.ctx, slot.db);
        slot.transition_to(.render);
        slot.handle_result = result;
    } else {
        comptime assert(runtime_for_op(comptime_op) == .sidecar);
        // SHM CALL frame written; stage machine waits for RESULT
        // tick before transitioning to .render.
        slot.send_call_frame(comptime_op);
        slot.transition_to(.handle_pending);
    }
}
```

Same stage machine; different EXECUTION mechanism per op. Comptime
branch is dead-stripped per op — ops with `runtime = .native` emit
only the native call, ops with `runtime = .sidecar` emit only the
SHM CALL.

This pattern is verified at TB `state_machine.zig:967` (comptime
branch inside `inline else`) — the `if (comptime ...)` shape is TB-1:1.

### No other divergences

Phases 0a, 0b, 3 implement TB patterns verbatim. Phases 1a, 1b
address problems TB doesn't have (different problem, no analog to
converge or diverge from). Phase 4 is process discipline that's
already TB-shape (four CI gates). Phase 2's mechanism (unified stage
machine + comptime per-op transport) is TB-1:1; only the architectural
commitment (one binary hosting both transports) is the divergence,
justified by framework category.

If during implementation we discover an unplanned divergence, it gets
added to this section with the same three components: what we're
doing, what TB would do, why we diverge.

## Why now

Three concerns converged:

1. **Brand fragmentation.** Today: `focus` CLI binary, `tiger-web` server
   binary, `.focus` config, `focus/` generated dir, `tigerweb-node` package.
   Audit caught the inconsistency — multiple identifiers naming the same
   project.
2. **Duplicated state.** Today: `-Dsidecar` build flag, `--sidecar=path`
   CLI flag, `.focus` start-hook all encode the same runtime choice. Three
   sources of truth, no canonical one.
3. **Polyglot is the framework's value prop.** Confirmed by user: mixing
   Zig native (perf-critical hot routes) + TS sidecar (everything else) +
   future Python/Go is the **expected and idiomatic** deployment shape.
   This is what frameworks like Cloudflare Workers and Deno Deploy ship —
   per-route runtime selection.

The `-Dsidecar=true|false` comptime split actively prevents the polyglot
case (only one runtime is compiled in). It's not just unclean — it's
architecturally wrong for the framework's goals.

## Findings that informed the design

### Microbenchmark: indirect call cost is negligible

`src/dispatch_indirection_benchmark.zig` measured the cost of runtime-
selected dispatch (function pointer or tagged-union) vs comptime-
monomorphized direct calls. Release-mode, 50M iterations, 3 runs:

| Variant | ps/call | ns/call |
|---|---|---|
| Direct (comptime monomorphized) | ~407 | 0.41 |
| Indirect (function pointer, volatile-loaded) | ~918 | 0.92 |
| Tagged union (switch on volatile-loaded enum) | ~305 | 0.30 |
| **Direct → indirect delta** | **~510** | **0.51** |

Per-request impact: 4 dispatch sites × ~0.5 ns = **2 ns per request**.
Tiger-web request budget is 10-50 µs; impact is < 0.04% of budget at any
realistic scale. The cost of runtime polymorphism is **invisible at our
scale**.

This bounds the architectural cost. Path A (one binary, runtime dispatch)
is safe to commit to.

### TB doesn't have an analog

Explored TB's source for runtime-selected dispatch patterns. Finding: TB
does not have our problem. Their architecture is **comptime
parameterization throughout** — `StateMachineType`, `MessageBusType`,
`StorageType` are all comptime generics, and their dual modes (e.g.
`-Dvopr-state-machine=accounting|testing`) ship as separate binaries
from the same source.

TB's function-pointer usage is reserved for:
- Async completion callbacks (Grid, StateMachine.prefetch_callback)
- Platform abstractions (`time.zig` vtable for OS clock vs simulated)

Not for behavior selection in the hot path.

**TB doesn't host polyglot user code.** Frameworks do. The category
difference means TB-discipline ("default toward TB") doesn't apply
verbatim — we're solving a problem TB doesn't have. Our pattern aligns
with framework precedent (Next.js, Rails, Phoenix all ship one CLI;
Cloudflare Workers / Lambda / Deno Deploy do per-handler runtime).

### Per-operation polyglot routing is the value prop

User confirmed: a deployment legitimately mixes
- `auth_check.zig` → native (no IPC, hot path)
- `dashboard.ts` → TS sidecar (developer-friendly UI)
- `score_user.py` → Python sidecar (ML scoring, future)

All in the same `tiger-web` instance. Per-handler routing isn't a
future feature — it's why the framework exists.

This rules out two-binary architectures (Path B). Both runtimes must
coexist in the same process.

### Single table dispatcher (no all-native fast path)

Initial proposal: codegen emits comptime-monomorphic dispatcher for
all-native deployments, table dispatcher for polyglot. User caught this
as speculative optimization — TB-discipline rejects two code paths for
one feature when the cost (0.5 ns) is below measurement noise.

**Decision: single table dispatcher for all deployments.** Same
mechanism for everyone, paid uniformly, justified by the microbench.
If a pure-native TB-scale deployment ever shows up and demonstrates the
cost matters, that's the trigger to revisit. Until then, one shape.

## Architectural commitments

These are the decisions; each phase implements one piece.

1. **One binary: `tiger-web`.** All subcommands (start, trace, schema,
   benchmark, version, new, build, dev) folded into the single binary.
   `focus` build target dropped.

2. **Both code paths always compile.** Native Zig handler dispatch and
   sidecar IPC infrastructure (SHM, message bus, dispatch protocol) are
   always linked. The `-Dsidecar=true|false` user-facing build flag is
   removed.

3. **Per-operation runtime in the dispatch table.** Codegen scans handler
   files and records each operation's runtime (Zig file → native, TS
   file → sidecar, etc.). The framework's dispatch table maps
   operation → (runtime, handler).

4. **One staged pipeline; comptime per-op transport.** All deployments
   use the same stage machine. EXECUTION stage filler is a
   `switch (op) { inline else => |comptime_op| ... }` with a comptime
   branch on `runtime_for_op(comptime_op)` — native ops emit an
   in-process call; sidecar ops emit a SHM CALL frame. Compiler
   dead-strips the unused branch per op. Zero runtime indirection.
   Matches TB's hot-path dispatch verbatim
   (`state_machine.zig:2473-2519`).

5. **`.tigerweb` config file.** Replaces `.focus`. Schema is minimal
   (mostly auto-detection from handler files); used for *overrides* only
   (custom spawn commands, runtime-specific knobs). Single source of
   truth for runtime topology — replaces `--sidecar=path` CLI flag and
   `.focus` start-hook.

6. **Self-binary detection: not needed.** Native handlers are always
   in-process (compiled-in function calls); sidecar handlers always go
   via SHM. No self-spawn detection logic — per-operation routing already
   says where each handler runs.

7. **Single runtime stanza enforced today.** Multi-runtime in
   `.tigerweb` errors out with "polyglot routing not yet implemented;
   configure one runtime." Multi-runtime support is a separate plan.

## What's deferred

Filed in `docs/plans/todo.md` (item 18 absorbed; new items below) with
explicit triggers — implement when concrete demand surfaces:

- **Multi-runtime supervisor.** Spawn N distinct processes from N runtime
  configs. Per-runtime restart policies. Trigger: second concrete adapter
  (Python, Go) lands.
- **Per-handler annotation routing.** Today: routing by file extension.
  Future: handler annotations override defaults (`@runtime: native` on a
  TS file). Trigger: real polyglot deployment exercises the need.
- **Cross-runtime dispatch.** Handler-to-handler calls across runtimes
  (Cloudflare service-bindings shape). Trigger: real demand.
- **Per-runtime resource limits.** Memory caps, CPU shares, cgroups.
  Trigger: production deployment failure mode.
- **Per-runtime version negotiation.** Each adapter handshakes its
  protocol version. Trigger: second adapter (the negotiation pattern is
  a single-runtime non-issue).

## Phase breakdown

### Phase 0a — SQLite bundling discipline [TB-1:1] ✅ landed

**Goal:** establish "framework's bundled storage primitive" — SQLite is
always linked into every artifact, no opt-in flags, no "lite" build
variants. Lays groundwork for plugin storage substrate (plugins target
ONE known SQLite version) and persistent framework internals (replay
state per Phase 2 of roadmap_v1, audit logs, rate-limiting, idempotency).

**Done in commit `b04ab1f`:**

- Dropped `needs_sqlite` flag on bench sources (was the lone outlier
  with conditional linking)
- Bench loop now calls `link_sqlite()` uniformly like every other
  artifact site
- TB-shape pattern verified: per-artifact inline linking matches TB's
  per-site `linkLibC()` pattern (no abstraction layer over C linking,
  per `tigerbeetle/build.zig` survey)

**Mitigations for the version-coupling concern** (filed as future-design
items, not in scope here):

- Plugin storage API will abstract SQLite types (plugins see typed
  framework wrapper, not raw `sqlite3*`). Trigger: plugin system design.
- CHANGELOG documents SQLite version per release. Trigger: first cut.
- Build-from-source escape hatch (`-Dsqlite-source=path`) for users
  needing a specific SQLite. Trigger: real demand.

### Phase 0b — extract per-artifact builder functions [TB-1:1] (~1-2 hrs)

**Goal:** match TB's `build()` orchestration pattern. Today our `build()`
is monolithic (~10+ artifacts created inline in one function). TB's
`build()` is a thin orchestrator that creates shared modules + options
ONCE, then delegates to per-artifact builder functions.

**TB precedent** (verified in `tigerbeetle/build.zig`):

- `build_tigerbeetle_executable(b, .{ vsr_module, vsr_options, target,
  mode })` (lines 690-711)
- `build_vopr(b, .{ stdx_module, vsr_options_test, target, mode, ... })`
  (lines 1094-1135)
- `build_vortex()`, `build_tb_client()`, etc. — same struct-of-deps
  pattern
- Modules created once in `build()`, passed everywhere
- Inline `linkLibC()` per builder (not centralized)

**Work:**

- Extract `build_tiger_web(b, opts)` for the main `tiger-web` exe
- `build_focus(b, opts)` for the `focus` exe (will become CLI subcommand
  in Phase 3, but for now extract as-is)
- `build_replay(b, opts)`, `build_fuzz(b, opts)`, `build_zig_sidecar(b, opts)`
- `build_bench_loop(b, opts)` for the bench source loop
- `build_unit_test_loop(b, opts)` for unit-test sources
- Main `build()` becomes a thin orchestrator: create `stdx_module`,
  `build_options`, etc., then call each builder
- `link_sqlite()` calls stay inline within each builder (TB-shape)
- Each builder takes a struct of shared deps; no global state

**Why this is a prereq, not deferred:**

Phase 2 will add config parsing, runtime dispatcher wiring, codegen
pipeline integration. If `build()` is already 600+ lines, Phase 2's
additions land in a bigger mess. Refactoring first means Phase 2's
new artifact / module wiring can land in clean per-builder functions.

**Done when:** `build()` reads as a thin orchestrator; each artifact
has its own builder function; all four CI gates green; no behavior
change.

### Phase 1a — `pipeline_slots_max` measurement [TB-different problem]: **deferred post-Phase-2**

**Attempted 2026-05-07; not tractable in current architecture.** Two blockers:

1. **Native mode hardcodes `pipeline_slots_max = 1`** (`server.zig:99`):
   `if (App.sidecar_enabled) SidecarBus.connections_max else 1`. Varying
   `-Dpipeline-slots=N` has no effect on native-mode benchmark.
2. **Sidecar-mode measurement requires sidecar process setup** that the
   supervisor doesn't wire generically. `zig-sidecar` expects shm-name
   + socket-path args; supervisor doesn't pass them for arbitrary
   commands. Restart-loops without the args.

**The blocker IS the finding.** Pre-Phase-2 native and sidecar use
different slot semantics. Post-Phase-2 unifies them via the dispatcher
table. A measurement that doesn't transfer to the unified architecture
isn't worth running.

**Decision:** set `pipeline_slots_max = 4` in `framework/constants.zig`
with reasoning comment. Trigger measurement when post-Phase-2
architecture exposes the variable uniformly.

```zig
// 4 = enough for typical web deployments under our throughput shape
// (5k-50k req/s, 10-50 µs per request, ~4 concurrent in-flight at
// peak). Pre-Phase-2 measurement attempted 2026-05-07 and found
// not tractable: native mode locked at 1 slot; sidecar-mode setup
// requires supervisor wiring that isn't generic. Re-measure post-
// Phase-2 with TS sidecar workload across N ∈ {1,2,4,8,16,32}; pick
// the knee. Filed in todo.md.
```

### Phase 1b — codegen records runtime per operation [TB-different problem] (~half day)

**Goal:** scanner output annotates each operation with its runtime, but
nothing yet uses the annotation. Decoupled, independently committable.

- Extend `src/annotation_scanner.zig` to record source file extension
  per handler (`.zig` → `.native`, `.ts` → `.sidecar`)
- Update `manifest.json` schema to include `runtime` per operation
- Update generated dispatch code to include runtime metadata (table
  populated but not consulted)
- Validation: every operation has a recorded runtime
- No behavior change yet — the table is data, not yet wired into dispatch

**Done when:** all four CI gates green; `manifest.json` shows runtime
per operation; existing dispatch behavior unchanged.

### Phase 2 — unify request pipeline (native + sidecar via staged dispatch) [arch divergence; mechanism TB-1:1] (~2-4 days)

**Goal:** unify native and sidecar request handling into ONE stage
machine. Native handlers join the staged dispatch shape that sidecar
already uses; the transport differs per op at the EXECUTION stage,
chosen comptime via `runtime_for_op(comptime_op)`. After this phase,
exactly one pipeline exists; `try_shm_dispatch` and `commit_dispatch`
collapse; the `-Dsidecar` build flag is removed; native deployments
inherit the pipelining behavior they don't have today.

**Why one pipeline (not two with a comptime branch at entry):**

The earlier sketch proposed a comptime branch at the request entry
point with native and sidecar each running their own pipeline.
Sidecar dispatch is async/staged today; native dispatch is sync.
Branching at entry preserves the parallel-pipeline architecture
forever. Unification — native joining the staged shape — removes
the parallel pipelines entirely. See "Documented divergences" §
Phase 2 above for the full burden-of-proof reasoning.

**Mechanism (TB-1:1) at the EXECUTION stage:**

The dispatch implementation matches TB's
`state_machine.zig:2473-2519` pattern verbatim. The stage machine's
EXECUTION stage filler is one `switch (op) { inline else => ... }`
with a comptime runtime branch per arm:

```zig
inline else => |comptime_op| {
    if (comptime runtime_for_op(comptime_op) == .native) {
        const H = HandlerModuleType(comptime_op);
        const result = H.handle(slot.ctx, slot.db);
        slot.handle_result = result;
        slot.transition_to(.render);
    } else {
        comptime assert(runtime_for_op(comptime_op) == .sidecar);
        slot.send_call_frame(comptime_op);
        slot.transition_to(.handle_pending);
    }
}
```

The compiler dead-strips the unused branch per op. Operations with
`runtime = .native` emit only the in-process call; ops with
`runtime = .sidecar` emit only the SHM CALL. Zero runtime
indirection. No vtable, no function-pointer table.

**Free wins from unifying:**

1. Native gets pipelining (up to ~4× peak throughput at concurrency).
2. Mixed deployments share one slot scheduler.
3. ~200-350 LOC removed (Decision C keeps native render zero-copy and adds `execute_shm_writes` stage helper, so collapse is smaller than initially estimated).
4. Polyglot expansion is trivial — future Python/Ruby is just
   another EXECUTION stage filler arm.

**Concrete work** (substepped below — each substep = one commit,
all four CI gates green):

- Substep 2.1 (landed in `d6f1597`): codegen emits
  `runtime_for_op(comptime_op) Runtime` in
  `src/generated/handlers.generated.zig`. No consumers yet.
- Substep 2.2: native dispatch becomes staged. Today's sync
  `commit_dispatch` chain (`server.zig`'s tick path that calls
  handler `prefetch` → `handle` → `render` in one tick) is rewritten
  to advance through the same stage machine sidecar uses. After this
  substep, native ops go through the staged path; sidecar still
  early-returns to `try_shm_dispatch`. Both pipelines coexist
  briefly so each substep compiles + tests green.
- Substep 2.3: sidecar joins the unified stage machine.
  `try_shm_dispatch` early-return removed. The EXECUTION stage
  filler becomes the comptime-branch shown above. After this
  substep, `commit_dispatch` and `try_shm_dispatch` collapse into
  one stage advance function.
- Substep 2.4: drop `-Dsidecar=true|false` build flag and clean
  up. `App.HandlersForType` simplifies (always native-handlers
  type). `App.sidecar_enabled` → comptime-derived
  `App.has_sidecar_handlers`. Server's `wire_sidecar` conditional
  on `App.has_sidecar_handlers`. Remove `sidecar`,
  `sidecar-count`, `pipeline-slots`, `skip_native_routes` user
  flags from `build.zig`.

  **Complexity uncovered during 2026-05-09 exploration**
  (substep 2.4 not started — these notes unblock the next session):
  - `sidecar_enabled` semantics are NOT "any op is sidecar" — three
    binary shapes exist:
    1. `main` (default): native HTTP routes + no SHM (sidecar_enabled=false)
    2. `sidecar-sim`: native HTTP routes + SHM (sidecar_enabled=true,
       skip_native_routes=false — uses 1-RT fast path)
    3. `focus`: empty native HTTP routes + SHM (sidecar_enabled=true,
       skip_native_routes=true — pure 2-RT)
  - Workers (charge_payment, process_image, send_order_email) are
    `is_sidecar_operation(op) == true` even in `main` builds (no Zig
    handler imports), but `main` runs without SHM machinery — workers
    are non-functional in main today. So per-op `is_sidecar_operation`
    isn't equivalent to per-binary `sidecar_enabled`.
  - The right comptime derivation isn't "any sidecar op" — it's "any
    op uses SHM transport," which spans HTTP-routed sidecar ops AND
    background worker ops. Manifest captures runtime per op; deriving
    a single binary-level `has_sidecar_handlers` requires either
    (a) emitting it in `handlers.generated.zig` based on annotation
    scan, OR (b) accepting that workers always make it true (possibly
    making `main` builds pay for SHM region setup unnecessarily).
  - `HandlersForType` returning native handlers in all modes (the
    plan's first goal) requires `examples/ecommerce-ts/focus/` to
    have its own `handlers.generated.zig` with focus-specific
    `handler_imports` — currently `focus` shares
    `src/generated/handlers.generated.zig`, which references
    `src/handlers/*.zig` files that match `main`'s op list, not
    focus's. Today `SidecarHandlersStub` masks this mismatch.
  - Recommended substep ordering: (1) annotation_scanner emits
    `pub const has_sidecar_handlers` in handlers.generated.zig
    derived from the manifest; (2) comptime-validate it matches the
    build flag; (3) once validated across all build configs, swap
    callers to use the constant; (4) drop the build flag.
    `skip_native_routes` and `sidecar-count` are separate axes that
    need their own derivations.

**Done when:** all four CI gates green; one pipeline handles native
+ sidecar + mixed deployments; native runs at `pipeline_slots_max`
in-flight requests (was 1); zero runtime dispatch indirection
(compiler inlines per-op); `try_shm_dispatch` deleted.

### Phase 3 — brand merge: focus → tiger-web subcommands + renames [TB-1:1] (~half day)

**Goal:** one binary, one config file name, one generated dir name.

- Drop `focus` build target from `build.zig`
- `cli.zig` (already renamed from `focus.zig`) dispatched from
  `main.zig` for `new`, `build`, `dev` subcommands
- `.focus` → `.tigerweb` in templates, ecommerce-ts example, parser
- `focus/` generated dir → `tigerweb/` in templates, example, codegen
  output paths
- Update `examples/ecommerce-ts/.focus` → `.tigerweb`, contents updated
  for new schema
- Update `templates/ts/dot-focus` → `dot-tigerweb`
- Update `src/tidy.zig` allowlist
- Update `CLAUDE.md` doc references
- Update `docs/plans/todo.md` item 18 closes out (brand merge done)

**Done when:** all four CI gates green; no references to `focus.zig`,
`.focus`, or `focus/` (except in commit messages/CHANGELOG history);
example projects build + run end-to-end with the new file names.

### Phase 4 — gates, migration, docs [TB-shape (process)] (~half day)

**Goal:** clean landing; sim and integration tests aligned with new
architecture; docs reflect reality.

- `sim_sidecar.zig` — adapt to the new dispatcher shape; still uses Zig
  stub for protocol-pipeline tests (sim primitive in todo.md item 20
  remains a separate future deliverable)
- `sim.zig` — verify native dispatch still works through the new vtable
  path; existing tests should pass without semantic change
- `integration_tests.zig` — verify boot + serve continues to work
- Update CLAUDE.md architecture section: native vs sidecar dichotomy
  removed; replaced with "per-operation routing via dispatcher table"
- Update `docs/internal/decision-package-naming.md` if needed (already
  locks `tigerweb-node`; no change expected)
- Delete this plan file (per docs/plans/ lifecycle)
- Add memory entry: "Runtime topology is config-driven, not build-flag-
  driven; per-operation dispatch via vtable; single table dispatcher
  uniformly applied"

**Done when:** all four CI gates green; CLAUDE.md, todo.md, and
internal docs reflect the new architecture; memory entry saved.

## Phase 2 expanded plan (concrete file/line touches)

Phase 2 is the heavy phase. Detailed plan below grounded in current
code shape. Substeps land as separate commits; each compiles + passes
all four CI gates so the system is functional after every commit.

### Type design

**Reused as-is** (no changes):
- `Operation` enum at `src/generated/operations.generated.zig` —
  comptime-known operation tag
- `Runtime` enum at `src/annotation_scanner.zig:500-510` — already
  declared, already exported

**Codegen extension** in
`src/generated/handlers.generated.zig`:

```zig
/// Comptime function: which runtime hosts each operation? Sourced
/// from the scanner's manifest at codegen time. Used by the
/// dispatch_* functions to comptime-branch on runtime per arm.
fn runtime_for_op(comptime op: Operation) Runtime {
    return switch (op) {
        .auth_check => .native,        // src/handlers/auth_check.zig
        .get_product => .sidecar,      // examples/.../get_product.ts
        // ... one arm per operation, populated from manifest
    };
}
```

Or — equivalently — emit a comptime constant:

```zig
const operation_runtime: [Operation.count]Runtime = .{
    .auth_check = .native,
    .get_product = .sidecar,
    // ...
};
```

Both shapes are TB-shape (TB does both — switch arms in
`state_machine.zig:1115`, comptime constants in `constants.zig`).
Pick the function form for clarity; the call site reads as
`runtime_for_op(comptime_op)`.

**No `Dispatcher` struct.** No vtable. No function-pointer table.

### Open design questions — resolved against TB precedent (2026-05-08)

Four design questions surfaced once the unified-pipeline shape was
locked in. Researched against TigerBeetle's source; each resolves to
a TB-1:1 primitive. Recorded here so substep 2.2/2.3 implementation
doesn't re-litigate them.

**Q1 — Heterogeneous slot state for sidecar ops: stage-encoded validity on a comptime-conditional struct field, NOT an extended `PrefetchCache` union.** *(revised 2026-05-08 after primitive review)*

The original Q1 answer cited TB's `PrefetchContext` as precedent for
extending `PrefetchCache` codegen with a sidecar variant. Re-review
found that's the wrong precedent:

- **`PrefetchContext` is heterogeneous BY DESIGN** — each variant
  is a *different type* (`AccountsGroove.PrefetchContext` vs
  `TransfersGroove.PrefetchContext`) corresponding to genuinely
  different IO shapes. Tiger-web's sidecar state is **homogeneous**:
  every sidecar op has the *same* shape (route_buf, handle_buf,
  parsed status, html range). Emitting N identical variants through
  codegen is union abuse — the op tag in `msg.operation` already
  enumerates them; we'd be wrapping it in a redundant tag.
- **Putting 14KB of buffer in a tagged union variant has three
  pathologies**: pure-native deployments pay union-max-size memory
  for never-used buffers; slices stored inside a union variant
  break on assignment because the storage moves; default-init costs
  14KB of zero-fill per variant transition (1.4GB/s at 100k RPS).
  Each pathology requires a workaround.
- **The right precedent is Decision Q4** in this same plan:
  *"handle_lock ownership is stage-encoded, no boolean field."*
  Stage already discriminates ownership and validity. Sidecar-vs-
  native data validity is the same kind of invariant — encoded in
  `slot.stage`, not in a second tag.

**Decision:** add a `sidecar: SidecarSlot` field to `PipelineSlot`
where `SidecarSlot` is a **comptime-conditional struct** (zero size
when `!App.has_sidecar_handlers`, real fields otherwise). Validity
of `slot.cache` (native) vs `slot.sidecar` (sidecar) is encoded in
`slot.stage`, asserted at use sites via pair assertions per the
existing discipline overlay.

```zig
const PipelineSlot = struct {
    stage: CommitStage = .idle,
    // ... existing fields ...
    cache: ?Handlers.Cache = null,        // native prefetch (existing)
    sidecar: SidecarSlot = .{},            // comptime-conditional
};

const SidecarSlot = if (App.has_sidecar_handlers) struct {
    request_id: u64 = 0,
    operation: Operation = .root,
    // ... scalar metadata ...
    route_buf: [route_result_max]u8 = undefined,
    handle_buf: [handle_result_max]u8 = undefined,
    handle_writes_offset: u16 = 0, handle_writes_len: u16 = 0,
    // ... offset pairs, no stored slices ...

    pub fn handle_writes(self: *const SidecarSlot) []const u8 {
        return self.handle_buf[self.handle_writes_offset..][0..self.handle_writes_len];
    }
    // accessors for handle_dispatches, html
} else struct {};
```

Why this resolves the pathologies:
- **Pure-native:** `SidecarSlot = struct {}` is zero-sized; per-slot
  cost is unchanged from today.
- **Slice safety:** `handle_buf` lives at a stable address inside
  `PipelineSlot` (which lives in the fixed `pipeline_slots`
  array). Offsets+lengths in struct fields, slices computed by
  accessor methods on demand.
- **No init cost:** buffers stay `undefined` between requests; only
  scalar fields are reset; parse paths overwrite. No 14KB
  zero-fill per transition.

**No codegen change.** `PrefetchCache` keeps emitting `void` for
sidecar ops. `SidecarSlot` is hand-written framework code.

**Pair assertions encode mutual exclusion** at use sites (TB pattern):
```zig
fn commit_render_native(slot: *PipelineSlot) bool {
    assert(slot.stage == .render);
    assert(slot.cache != null);
    // use slot.cache
}
fn commit_render_sidecar(slot: *PipelineSlot) bool {
    assert(slot.stage == .render);
    assert(slot.sidecar.handle_len > 0);
    // use slot.sidecar.handle_writes() etc.
}
```

**Q2 — Render output buffer ownership: per-connection `conn.send_buf`, not per-slot.**

TB precedent: `replica.zig:5372` `execute_op` does
`const reply = self.message_bus.get_message(.reply); defer
self.message_bus.unref(reply);` — one reply per execute,
allocated from a pool sized to pipeline depth. Replies are not
shared across concurrent stages; pool guarantees N buffers for N
concurrent ops.

**Decision (refined by Decision C below):** the per-connection
`conn.send_buf` already plays TB's "per-execute reply buffer"
role — N connections, N buffers, pool-sized to concurrent
in-flight requests. **No new `slot.render_buf` field is added.**

- Native arm of `commit_render` continues writing directly into
  `conn.send_buf` (zero-copy, today's behavior).
- Sidecar arm of `commit_render` copies bytes from `entry.html`
  (the SHM-frame payload) into `conn.send_buf` once.

Both arms target the same buffer; the slot/connection mapping is
1:1 while a request is in flight, so concurrency is bounded by
connection count and matches TB's pattern of N-pool replies.

Today's shared `render_buf` in `SidecarDispatch` (one renderer
at a time) collapses into per-connection `send_buf` — the
serialization point disappears because each connection has its
own buffer.

**Q3 — 1-RT vs 2-RT: per-op comptime arm selection in EXECUTION stage.**

TB precedent: `state_machine.zig:2473-2519` routes ops to
*different execute functions* via `inline` switch with comptime
operation capture:

```zig
inline .create_accounts, .create_transfers, ...
=> |op_comptime| self.execute_multi_batch(op_comptime, ...),
inline .get_account_transfers, ...
=> |op_comptime| self.execute_query_multi_batch(op_comptime, ...),
```

Different shapes, comptime-monomorphized per arm, dead-stripped per
op.

**Decision:** the EXECUTION stage filler has three comptime arms
keyed off `(runtime, dynamic_sql)` per op:

| `runtime_for_op(op)` | `dynamic_sql_for_op(op)` | EXECUTION arm |
|---|---|---|
| `.native` | (n/a) | in-process call to `H.handle` |
| `.sidecar` | `false` | combined CALL frame (1-RT) |
| `.sidecar` | `true` | route+prefetch CALL, then handle CALL (2-RT) |

Manifest extends with `dynamic_sql: bool` per op (already known to
the scanner — ops with runtime-declared SQL like `create_order`,
`search_products`). Codegen emits
`dynamic_sql_for_op(comptime op) bool` alongside `runtime_for_op`.
The 2-RT path doesn't return as a separate fallback pipeline — it
becomes one of three comptime arms in the same switch.

**Q4 — `handle_lock` ownership: stage-encoded, no boolean field.**

TB precedent: `grid.zig:398-424` checkpoint flow has no
`lock_held: bool` field. Stage state itself encodes lock
ownership; callbacks assert `grid.callback == .checkpoint` to
verify the lock is still held. Stage transition releases the lock.

**Decision:** lock ownership is implicit in stage. Stages
`handle` and `handle_pending` mean "this slot owns
`handle_lock`"; transition to `.render` releases it. Callbacks
(`on_frame`, `wake_handle_waiters`) assert the slot is in a lock-
holding stage before resuming. No `slot.holds_lock: bool` —
grep-able lock semantics via stage transitions only.

**None of these introduce new divergences from TB.** All four
resolutions adopt TB's primitive directly. The slot type extends
(`PrefetchCache` gains a sidecar variant, `PipelineSlot` gains
`render_buf`), the EXECUTION stage gains a third arm, lock state
stays implicit. Substep boundaries unchanged.

### Pre-implementation decisions (2026-05-08, TB-audited)

Three decisions surfaced from the audit + TB-perspective review.
Recorded here so substep 2.2/2.3 implementation has a single source
of truth.

**Decision A — Re-entrancy: server-level `dispatch_entered` guard, synchronous resume.** [TB-1:1]

TB precedent at `vsr/replica.zig:448, 4371-4372, 4544-4545`:

```zig
commit_dispatch_entered: bool = false,  // on replica, NOT per-stage

fn commit_dispatch(self: *Replica) void {
    assert(!self.commit_dispatch_entered);  // server-level
    self.commit_dispatch_entered = true;
    // loop runs stages until one returns .pending, then exits
}

fn commit_dispatch_resume(self: *Replica) void {
    assert(self.commit_dispatch_entered);
    self.commit_dispatch_entered = false;
    self.commit_dispatch();  // re-enter
}
```

TB's IO callbacks fire synchronously from `io.run_for_ns()` →
`flush_completions()` → `completion.complete()`. No deferred
wake-list. Re-entry prevented by the boolean.

**Decision:** move tiger-web's per-slot `dispatch_entered` to a
single server-level `dispatch_entered: bool`. `on_frame` calls
`commit_dispatch_resume(slot)` synchronously. The outer loop scans
all slots that need advancing; per-slot dispatch is preserved, but
the guard prevents re-entry across slots.

**Boundedness invariant:** main pipeline stays bounded by
construction. Future SSE/broadcast lives in a *separate* mechanism
(future work, not in scope here). If unbounded fan-out ever lands
inside `commit_dispatch`, this decision must be revisited.
Recorded as a structural dependency.

**Decision B — Frame routing identity: widen `request_id` to `u64`.** [TB-shape: fix the limit, don't add a workaround]

The audit raised the slot-reuse race — a stale frame from a
canceled request finding a recycled slot at the same `request_id`.
First instinct (generation counter) is reasonable engineering but
violates TB's boundedness primitive: "put a limit on everything"
means *make the limit big enough that wraparound stops mattering*,
not *add a second discriminator with its own (smaller) wraparound*.

```zig
// TB instinct:
request_id: u64,  // 584 years at 1B req/s — effectively non-wrapping
// Not:
request_id: u32,
generation: u32,  // two fields, two wraparound concerns
```

**Decision:** widen the SHM frame `request_id` field from `u32` to
`u64`. Cost: 4 extra bytes per frame header. Benefit: one source of
truth for request identity; no second field to keep coherent across
reset; no "is generation in the wire format" decision. The
existing `find_entry_by_request_id` lookup + free-entry skip + per-
tick "no duplicate request_ids among active entries" invariant all
stay; they just operate on a non-wrapping space.

**Decision C — `commit_*` comptime branch scope: 2 of 4 helpers, plus one new sidecar-only stage helper.** [TB-1:1 mechanism]

Code-reading (not the audit's "at least 3") established the actual
scope:

| Helper | Native does | Sidecar does | Branch needed? |
|---|---|---|---|
| `commit_route` | parse HTTP, pick handler | bypassed (sidecar enters via different path) | **No** |
| `commit_prefetch` | run SQL via `handler.handler_prefetch` | 1-RT: inline before entry; 2-RT: server-side after route_prefetch RESULT | **No** — sidecar prefetch isn't in a commit_* helper |
| `commit_handle` | acquire lock, `handler_execute`, WAL, release | sidecar: no-op here (writes deferred) | **Yes** |
| `commit_render` | render into `conn.send_buf` (zero-copy) | HTML already in `entry.html`; copy + send | **Yes** |

**Plus a new stage helper, `execute_shm_writes`**, runs between
`handle_pending` and `render` for sidecar ops only. Acquires
`handle_lock`, applies parsed writes from `entry.handle_writes`,
calls `write_committed`. Native runs writes inline in
`commit_handle`; sidecar uses this dedicated helper. Same lock,
two write-execution sites, comptime-selected per op.

**Native render zero-copy preserved.** `commit_render`'s native
arm continues writing directly into `conn.send_buf` (no
`slot.render_buf` round-trip). Sidecar arm copies from
`entry.html` into `conn.send_buf` once. Two paths to one buffer,
comptime-selected, no shared mutation.

### Discipline overlay (TB-required)

The decisions above describe shape. TB's audit insisted on the
following overlay to make the shape provably correct:

**Assertions at every new stage transition.** Every entry into
`handle_pending`, every wake from `on_frame`, every
`dispatch_entered` flip — assert positive AND negative space. 2+
asserts per function, split lines (`assert(a); assert(b);` not
`assert(a and b);`). The audit's findings about FIFO ordering and
slot-reuse race become invariants the assertions check.

**Pair assertions across the new boundary.** `on_frame` asserts
`slot.stage == .handle_pending` (the side that *receives* the
RESULT); `commit_dispatch_resume` asserts the slot was in a
wake-eligible stage (the side that *owns* the wake). Two code
paths checking the same property — TB pattern. Catches corruption
that a single-side check misses.

**Marks on every comptime branch.** `commit_handle`'s native vs
sidecar arms each get a coverage mark; sim tests assert the mark
fires on the corresponding path. Without this, PRNG-driven sim
might consistently pick the same arm and we'd never know.

**Mixed-runtime sim test.** New sim scenario: PRNG-shuffled frame
arrivals across native ops in slots {0,2} and sidecar ops in
slots {1,3}, same tick batch. Determinism per-seed AND
mixed-runtime correctness. This is the test the unification opens
up; `sim.zig` and `sim_sidecar.zig` today don't exercise it.

**Mutation testing for the re-entrancy guard.** Per memory rule
`feedback_mutation_testing_for_assertion_confidence`: deliberately
break `dispatch_entered` (flip the assertion direction, swap the
bool, comment out the set/clear); verify each break crashes a sim
test. If a mutation passes silently, the guard isn't load-bearing
— fix the test, not the code.

**Render-buffer availability invariant.** `commit_render`'s
preamble asserts `conn.send_buf` is owned by the slot (connection
state machine guarantees it today; verify post-unification under
cross-tick stages). One-line invariant; pair-asserted at the
connection's send-completion callback.

### File inventory — touch sites

Files that read `App.sidecar_enabled` or `build_options.sidecar_enabled`
today (~15 sites; `grep` confirmed):

| File | Touch type | Notes |
|---|---|---|
| `build.zig` | drop options | Remove `sidecar`, `sidecar-count`, `pipeline-slots` user flags AND `skip_native_routes` (dual of the same dichotomy). `pipeline_slots = 4` constant. |
| `src/app.zig` | simplify `HandlersForType` | No comptime select; always returns native handlers type. Add `has_sidecar_handlers` comptime bool from manifest. |
| `src/main.zig` | startup branching | `if (App.sidecar_enabled)` → `if (App.has_sidecar_handlers)` for sidecar wiring. |
| `src/framework/server.zig` | comptime types always live | `SidecarBus`, `ShmBus`, `ShmDispatch` always non-void. Conditional spawning becomes runtime check. |
| `src/framework/constants.zig` | rename | `sidecar_enabled` → `has_sidecar_handlers` (comptime). |
| `src/generated/handlers.generated.zig` | extend dispatch arms | Add `runtime_for_op` comptime function. Each `inline else` branch on `comptime runtime_for_op(comptime_op)`. |
| `src/sim_sidecar.zig` | assertion | `assert(App.sidecar_enabled)` → `assert(App.has_sidecar_handlers)`. |
| `src/annotation_scanner.zig` | codegen emit | Emit `runtime_for_op` to `handlers.generated.zig`. |

### Substepped migration (each substep = one commit; gates green)

Reshaped 2026-05-08 to reflect the unified-pipeline architecture.
Native dispatch joins the staged shape sidecar already uses; the two
pipelines collapse into one. The earlier "extend dispatch arms then
drop -Dsidecar" plan was discarded because parameter-threading sidecar
into native's sync HandleResult shape doesn't bridge the
sync-vs-staged impedance — only architectural unification does.

**Substep 2.1 — codegen emits `runtime_for_op`** ✅ landed `d6f1597`
- Extends `handlers.generated.zig` with
  `runtime_for_op(comptime op: Operation) Runtime` — one
  `.X => .native|.sidecar` arm per operation. Free function (matches
  TB's `from_operation` precedent at `state_machine.zig:709`).
- Sourced from `LanguageAdapter.runtime` per annotation, validated
  by the cross-handler-runtime check from Phase 1b.
- No consumers yet. Available for substeps 2.2-2.4 to consult at
  comptime.

**Substep 2.2 — promote dispatch_entered to server-level + raise native concurrency** (~half day)

The framing "rewrite native to be staged" is stale. Native is
*already* staged: `CommitStage` exists at `server.zig:132`,
`commit_dispatch` exists at `server.zig:1580`, `pipeline_reset` at
`server.zig:1887`, `wake_handle_waiters` at `server.zig:1506`.
What 2.2 actually delivers is the structural change Decision A
requires (server-level guard) plus unlocking the concurrency
native was capped at:

- **Promote `dispatch_entered` from per-slot to server-level.**
  Today at `server.zig:160` it's a `bool` field on `PipelineSlot`;
  asserted at `server.zig:1581-1583`. Move to a single
  `server.dispatch_entered` and replace the per-slot assertion at
  the same call sites. Per Decision A, this lets `on_frame` call
  `commit_dispatch_resume(slot)` synchronously across slots
  without cascading re-entry.
- **`commit_dispatch_resume(server, slot)` deferred to substep 2.3.**
  Originally planned to land in 2.2 ahead of its caller, but tidy's
  dead-code detector blocks unused functions. Lands in 2.3 alongside
  the `on_frame` rewiring that calls it.
- **Raise `pipeline_slots_max` from 1 to 4 in native mode.**
  Today hardcoded at `server.zig:99` (`if (App.sidecar_enabled)
  SidecarBus.connections_max else 1`); becomes the
  `framework/constants.zig` value uniformly.
- **Recompute the bounded loop count.** Today loop budget at
  `server.zig:~1575` is "4 stages × 2 = 8." Adding `handle_pending`
  (5 stages) and the sidecar-only `execute_shm_writes` stage (6)
  → new bound: 12. Document the formula in the loop comment.
- **Sim coverage at native concurrency.** Existing native sim runs
  at slots_max=1; a new sim scenario with slots_max=4 + PRNG-
  shuffled prefetch completion order verifies cross-slot dispatch
  remains deterministic.
- Gates: all four green; sidecar still uses `try_shm_dispatch`
  early-return unchanged.

**Substep 2.3 — sidecar joins the unified stage machine** (~1.5-2 days)

The substantial work. Folds sidecar's parallel pipeline into the
unified `commit_dispatch` and deletes the duplicate scaffolding.
Per Decision C: 2 of 4 `commit_*` helpers branch + new
`execute_shm_writes` stage helper.

**Sub-commit ordering** (lessons from in-flight implementation):

1. **2.3a — Scaffolding** ✅ landed (`2a837a6` + `dc204e7` + `6958051`).
   - `SidecarSlot` comptime-conditional struct on `PipelineSlot`
     (per revised Q1: stage-encoded validity, NOT PrefetchCache
     extension)
   - `CommitStage` extended with `handle_pending`,
     `route_prefetch_pending`, `execute_route_prefetch`,
     `execute_writes`
   - Loop bound bumped 8 → 12; `execute_route_prefetch` and
     `execute_writes` arms `unreachable` (no producers yet)
   - TODO(2.4) for `sidecar_enabled` → `has_sidecar_handlers`
2. **2.3b prep** ✅ landed (`bbe12bc` + `2bcbf53`).
   - Server-level state fields: `sidecar_next_request_id` (u32 today,
     u64 in 2.3c), `sidecar_next_sequence`,
     `sidecar_last_committed_mutation_seq`,
     `sidecar_pending_mutation_count`,
     `sidecar_lowest_pending_mutation_seq`. Coexist with
     `sidecar_dispatch.zig`'s copies; migration commit removes
     dispatcher's copies.
   - `commit_dispatch_resume(server, slot)` primitive with TB
     assert-and-resume shape. Comptime self-ref satisfies tidy
     until on_frame's slot-based rewrite calls it.
3. **2.3b migration** (next, atomic Zig-only).
   - Fold sidecar_dispatch Entry state → `PipelineSlot.sidecar`
     (uses field accessors `handle_writes()`, `handle_dispatches()`,
     `html()` per revised Q1's offset+length pattern)
   - Add `commit_execute_writes(server, slot)` and
     `commit_execute_route_prefetch(server, slot)` — translate
     existing `execute_shm_writes` and `process_route_prefetch_complete`
     bodies from entry-based to slot-based
   - Wire those + `commit_dispatch_resume` callers (replaces
     `unreachable` arms; removes 2.3a's comptime self-ref + closes
     round-5 audit F1)
   - Comptime branches in `commit_handle`, `commit_render` — native
     arm unchanged; sidecar arm sends CALL/copies html
   - Pair assertions on `slot.sidecar.*` reads gated by allowed
     stages (`handle_pending`/`execute_writes`/`render` etc) — closes
     audit F2
   - Reground loop bound formula to operational invariant — closes
     audit F3
   - Rewire `shm_on_frame` → parse RESULT into slot.sidecar.* via
     migrated `parse_combined_result`/`parse_route_prefetch_result`,
     then `commit_dispatch_resume(server, slot)`
   - Add `find_slot_by_request_id(server, request_id)` (replaces
     dispatcher's `find_entry_by_request_id`)
   - Replace `slot.* = .{}` reset with explicit `reset()` method
     that doesn't memset 14KB of buffer
   - Delete: `try_shm_dispatch`, `process_shm_completions`,
     `encode_shm_response`, `process_route_prefetch_complete`,
     `execute_shm_writes`, sidecar_dispatch.zig's `Entry`/`Stage`/
     `advance`/`on_frame`/`acquire_entry`/`release_entry`/
     `write_committed`/`cancel_entry`/`reset_all`/`count_active`/
     `any_pending`/`find_entry_by_request_id`/
     `recompute_lowest_pending_mutation`/`invariants`/`render_buf`
   - Keep in sidecar_dispatch.zig: `send_call`,
     `build_handle_render_frame`, the parse functions migrated to
     take `*SidecarSlot`
3. **2.3c — Wire widening** (separate commit, Zig + TS + C).
   - `request_id` u32 → u64 per Decision B. Touches
     `protocol.zig` (signatures + ~10 test fixtures with offsets
     that all shift +4), `sidecar_dispatch.zig`, `server.zig`,
     `packages/ts/src/{sidecar.ts,serde.ts}`,
     `packages/ts/native/shm.c` (rebuilt by zig).
   - Originally planned to bundle into 2.3b. Reverted on first
     attempt — the test-fixture offset shifts make it bigger than
     the scaffolding+migration combined. Splitting honestly: the
     migration is Zig-only and atomic; widening is cross-language
     and atomic on its own axis.

**State migration — Entry → PipelineSlot.** Each
`SidecarDispatch.Entry` field at `sidecar_dispatch.zig:81-148` lands
in one of three places:

| Entry field | Lands in |
|---|---|
| `stage` | absorbed into extended `CommitStage` |
| `connection`, `pending_since` | already on `PipelineSlot` |
| `request_id`, `sequence`, `operation`, `msg`, `is_mutation`, `worker_completes_op`, `body_len` | `PipelineSlot.sidecar` (new comptime-conditional `SidecarSlot` field per revised Q1) |
| `route_buf`, `handle_buf` | `PipelineSlot.sidecar` — buffers at stable addresses |
| parsed handle-result fields (status, session_action, write_count, dispatch_count) | `PipelineSlot.sidecar` |
| slice fields (`handle_writes`, `handle_dispatches`, `html`) | replaced by offset+length pairs in `PipelineSlot.sidecar` + accessor methods (slice safety per revised Q1) |
| `last_committed_mutation_seq`, `pending_mutation_count`, `lowest_pending_mutation_seq` | move to `Server` struct (one global watermark; FIFO ordering for `handle_wait` is a server-wide property, not per-slot) |

**`CommitStage` extension.** Extend the enum with:
- `handle_pending` — sidecar slot awaiting RESULT after CALL sent
  (Decision Q4: stage-encoded `handle_lock` ownership)
- `route_prefetch_pending` — 2-RT slot awaiting route+prefetch
  RESULT
- `execute_route_prefetch` — 2-RT slot has SQL declarations from
  sidecar; framework runs them, builds rows, sends handle_render
  CALL → transitions to `handle_pending`
- `execute_writes` — sidecar slot has parsed RESULT and needs
  framework to apply writes (Decision C's new stage helper)

Stage graph per shape:
- Native: `idle → route → prefetch → handle → render → done`
- 1-RT: `idle → route → prefetch → handle (sends CALL) → handle_pending → execute_writes → render → done`
- 2-RT: `idle → route_prefetch_pending → execute_route_prefetch → handle_pending → execute_writes → render → done`

**Comptime branches per Decision C (revised per A/A/A audit
2026-05-08):**
- `commit_handle`: native arm runs in-process; sidecar arm collapses
  to `unreachable` because sidecar slots enter at `.handle_pending`
  or `.route_prefetch_pending` and skip `.route`/`.prefetch`/`.handle`
  entirely. Same for `commit_route` and `commit_prefetch`.
- `commit_render`: native arm calls `handler_render` into
  `conn.send_buf`; sidecar arm copies `slot.sidecar.html()` bytes
  into `conn.send_buf` (no PipelineResponse materialization). See
  decision-log entry 2026-05-08 (A/A/A audit) for TB precedents.

**New stage helpers (per revised Q1, slot-based):**
- `commit_execute_route_prefetch(server, slot)` — for 2-RT ops.
  Reads SQL declarations from `slot.sidecar.route_buf`, executes
  prefetch queries, builds rows, sends handle_render CALL via
  `start_combined_request(server, slot, ...)`, transitions to
  `.handle_pending`. Replaces today's `process_route_prefetch_complete`.
- `commit_execute_writes(server, slot)` — for sidecar ops post-handle.
  Acquires `handle_lock`, runs parsed writes from
  `slot.sidecar.handle_writes()`, appends WAL, releases lock,
  updates mutation watermark on Server, transitions to `.render`.
  Replaces today's `execute_shm_writes`.

**Wire-protocol change (Decision B): see substep 2.3c.** Widening
`request_id` u32 → u64 was originally bundled here; split out
because protocol.zig's test-fixture offsets cascade and dwarf the
migration commit. 2.3c is its own atomic commit across Zig + TS + C.

**Deletion checklist (executed in 2.3b migration commit):**
- [ ] `SidecarDispatch.Entry` struct (`sidecar_dispatch.zig:81-148`)
- [ ] `SidecarDispatch.Stage` enum (`sidecar_dispatch.zig:66-79`)
- [ ] `advance()` (`sidecar_dispatch.zig:383`) — replaced by `commit_dispatch`'s loop
- [ ] `on_frame()` top-level (`sidecar_dispatch.zig:305`) — server's `shm_on_frame` absorbs
- [ ] `find_entry_by_request_id` (`sidecar_dispatch.zig:919`) — replaced by server's `find_slot_by_request_id` iterating `pipeline_slots`
- [ ] `acquire_entry`, `release_entry`, `write_committed`, `cancel_entry`, `reset_all`, `count_active`, `any_pending`, `recompute_lowest_pending_mutation`, `invariants` (sidecar_dispatch.zig)
- [ ] Mutation watermark fields + `next_request_id` + `next_sequence` on `SidecarDispatch` — replaced by server-level fields (already landed `bbe12bc`)
- [ ] `dispatch_entered` field on `SidecarDispatch` — server has `commit_dispatch_entered`
- [ ] `render_buf` field (`sidecar_dispatch.zig:176`) — Q2 refinement uses per-connection `conn.send_buf`
- [ ] `try_shm_dispatch` (`server.zig:607`) — `commit_dispatch` handles both transports
- [ ] `try_dispatch_1rt` (`server.zig:675`) — body inlines into `commit_handle`'s sidecar arm or absorbs as helper taking slot
- [ ] `process_shm_completions` (`server.zig:1175`) — work moves into stage helpers driven by `commit_dispatch`
- [ ] `process_route_prefetch_complete` — replaced by `commit_execute_route_prefetch`
- [ ] `execute_shm_writes` — replaced by `commit_execute_writes`
- [ ] `encode_shm_response` (`server.zig:1308`) — logic moves into `commit_render`'s sidecar arm
- [ ] `commit_dispatch_resume`'s comptime self-ref (added in `2bcbf53`) — removed when caller lands

**`pipeline_reset` semantics.** Replace `slot.* = .{}` with an
explicit `reset(slot)` method that:
1. Asserts `!server.commit_dispatch_entered`-equivalent only at
   appropriate sites (this is called from inside dispatch by
   completion paths, so the server-level guard IS held; assert
   placement matches today)
2. Asserts the slot does not own `handle_lock` (stage-encoded; per
   Decision Q4, stage must not be `handle`/`handle_pending`/`execute_writes`)
3. Clears scalars; sets `slot.sidecar` to its default `.{}` value
   (zero-cost: scalars reset, buffers stay `undefined` and are
   overwritten on next acquire per
   `Entry.reset` at `sidecar_dispatch.zig:126`)

**Pair assertions across the new boundary** (per discipline overlay):
- `on_frame` asserts `slot.stage == .handle_pending` (or
  `.route_prefetch_pending` for 2-RT) before parsing the RESULT
- `commit_dispatch_resume` asserts the slot was in a wake-eligible
  stage (`.handle_pending`, `.route_prefetch_pending`,
  `.execute_writes` waiting on lock)

**Coverage marks** on each comptime branch in `commit_handle` and
`commit_render` so PRNG-driven sim verifies both arms fire.

- Gates: all four green.

**Substep 2.4 — drop `-Dsidecar` build flag + cleanup** (~half day)
- Drop `sidecar`, `sidecar-count`, `pipeline-slots`,
  `skip_native_routes` user-facing options from `build.zig`.
- `App.HandlersForType` simplifies — always returns native handlers
  type (`SidecarHandlersStub` deleted). `SidecarBus`, `ShmBus`,
  `ShmDispatch` always linked.
- `App.sidecar_enabled` removed; replaced with comptime-derived
  `App.has_sidecar_handlers` (true if any operation has
  `runtime = .sidecar` per the manifest).
- `pipeline_slots_max = 4` becomes constant in
  `framework/constants.zig`. Comment style: terse `///` per TB
  precedent at `tigerbeetle/src/constants.zig:23-28`.
- Server's `wire_sidecar` conditional on
  `App.has_sidecar_handlers` — pure-native deployments don't spawn.
- `sim_sidecar.zig`: replace `comptime assert(App.sidecar_enabled)`
  with `assert_runtime(op, .sidecar)` per resolved-Q4.
- Remove dead `if (App.sidecar_enabled)` branches across codebase.
- Update CLAUDE.md: native vs sidecar dichotomy removed; replaced
  with "one staged pipeline; per-op transport at EXECUTION stage."
- **Land mixed-runtime sim test.** New scenario in `sim.zig` (or a
  new `sim_mixed.zig`): native ops in slots {0,2}, sidecar ops in
  slots {1,3}, PRNG-shuffled frame arrivals across both, same
  tick batch. Asserts per-seed determinism AND mixed-runtime
  correctness. Per-branch coverage marks (Decision C arms) verified
  to fire under fuzz.
- **Register the mixed-runtime fuzzer in CFO** per memory rule
  "When adding a new fuzzer, register it in CFO too." Touch sites:
  - `src/fuzzers.zig` — add the new fuzzer name to the canonical list
  - `src/fuzz_tests.zig` — wire the new entry into the dispatcher
  - `src/scripts/cfo.zig` — add to the `Fuzzer` enum + weights table
  Without all three, CFO silently skips the new fuzzer; smoke alone
  is probabilistic coverage.
- **Mutation-test the re-entrancy guard** per memory rule
  `feedback_mutation_testing_for_assertion_confidence`: deliberately
  break server-level `dispatch_entered` (flip assertion direction,
  swap bool, comment out set/clear); verify each break crashes a
  sim test. Document the mutation-fixture set so it's repeatable.
- **Boundedness assert for `commit_dispatch` loop.** Add
  `comptime assert(pipeline_slots_max <= some_bound)` plus runtime
  assert that the active-slot scan terminates within
  `pipeline_slots_max` iterations. Per Decision A, main pipeline
  bounded-by-construction depends on SSE/broadcast living in a
  separate mechanism — encode this as the assert, not as prose.
- Gates: all four green.

**Substep 2.4-C — slot/channel split via `IOPSType` (TB-1:1)** (~2-3 days)

Replaces the C1/C2/C3 split proposed in the 2026-05-12 plan-update.
That split was workaround-shaped — it parameterized `find_free_slot`
with a `kind` argument and collapsed `slots_max`, but kept the
structural conflation of "in-flight request state" and "sidecar
transport binding" inside `PipelineSlot`. Audit against TB
(`vsr/journal.zig:250-266`, `iops.zig`, `message_pool.zig`) found
the conflation IS the bug; the kind-axis confusion in `find_free_slot`
is downstream of it. TB unambiguously splits distinct resources into
distinct `IOPSType` pools, with per-pool acquisition at call sites.

This substep ports that pattern. The flag-drop (`-Dsidecar` removal,
`wire_shm_machinery` evaporation) falls out as a side effect once
the resource model is right.

**Why this is the right primitive (not a workaround):**

- The conflation: `PipelineSlot` today bundles two resources with
  different cardinalities (`pipeline_slots_max` vs `sidecar_count`),
  different lifetimes (request-scoped vs sidecar-process-scoped),
  and different applicability (native dispatch needs only one of
  them). The `handlers[idx]` array's `idx % sidecar_count` pinning
  at `src/framework/server.zig:1648` is the smoking gun — index-
  space mapping between resources that should be acquired
  independently.
- TB-shape: `vsr/journal.zig:250-266` has two `IOPSType` pools
  (`reads`, `writes`) — distinct types, distinct sizes, no shared
  acquisition function. Callers do `journal.reads.acquire().?` —
  they already know which pool they need because they know what
  work they're doing. Push-ifs-up made into a primitive.
- `wire_shm_machinery` is a build flag asking a runtime question.
  After the split, the compile-time question ("is the sidecar
  dispatch path present?") is answered by the manifest
  (`has_sidecar_handlers = true` everywhere today), and the runtime
  question ("are channels available?") is answered by
  `channels.available() > 0`. No flag bridging the two.

**Primitive port (gates-green prerequisite, landed):**

- `src/framework/iops.zig` — `cp` of `tigerbeetle@HEAD:src/iops.zig`,
  byte-identical (134 lines, `diff -q` silent). Wired into
  `src/tiger_unit_tests.zig` so TB's `test "IOPS"` block runs.
  Dependency `stdx.BitSetType` was already byte-identical. (Commit
  86e25d2.)

**Type design:**

```zig
// src/framework/server.zig — new types
const PipelineSlot = struct {
    stage: CommitStage,
    connection: ?*Connection,
    // Buffers (stage-encoded validity, per substep 2.3b convention):
    route_buf: [route_buf_max]u8,
    route_buf_offset: u32,
    route_buf_len: u32,
    handle_buf: [handle_buf_max]u8,
    handle_buf_offset: u32,
    handle_buf_len: u32,
    // Channel reference held during sidecar dispatch; null for native.
    // Released back to server.sidecar_channels on completion.
    channel: ?*SidecarChannel = null,
    pending_since: u64 = 0,
    // suspended-queue intrusive list pointers, etc.
};

const SidecarChannel = struct {
    // SHM client wired to ONE sidecar Unix-socket connection.
    shm_client: ShmClient,
    // READY handshake state — replaces server.sidecar_connections_ready[i].
    ready: bool = false,
    // Per-channel in-flight tracking (was implicit via slot index pinning).
    inflight_call_id: ?u64 = null,
};

// Server fields:
pipeline_slots:   IOPSType(PipelineSlot,   constants.pipeline_slots_max),
sidecar_channels: IOPSType(SidecarChannel, constants.sidecar_count),
```

Notes:

- `PipelineSlot` becomes uniform. No `SidecarSlot = if (wire_shm_machinery)
  struct ...` conditional. The `channel: ?*SidecarChannel` field
  encodes binding at acquisition time, not at field-declaration time.
- `SidecarChannel` absorbs `sidecar_bus.connections[i].ready`,
  `handlers[i].shm_client`, and the per-channel in-flight bookkeeping
  that today's `Handlers` struct holds implicitly. The `handlers[N]`
  array dissolves.
- `sidecar_count` becomes the channel-pool size. When zero (future
  hypothetical pure-native binary with no workers and no sidecar
  handlers), `sidecar_channels` is a zero-sized `IOPSType` — code
  compiles, `.acquire()` returns null deterministically.

**Dispatch becomes push-ifs-up:**

```zig
fn try_dispatch(server: *Server, conn: *Connection) void {
    // ... readiness/handshake checks, parse HTTP, native_route lookup ...
    const op = parsed_op;
    switch (handlers_gen.runtime_for_op(op)) {
        .native => {
            const slot = server.pipeline_slots.acquire() orelse
                return server.suspend_connection(conn);
            slot.connection = conn;
            slot.stage = .route;
            server.dispatch_native(slot);
        },
        .sidecar => {
            const slot = server.pipeline_slots.acquire() orelse
                return server.suspend_connection(conn);
            const channel = server.acquire_ready_channel() orelse {
                server.pipeline_slots.release(slot);
                return server.suspend_or_503(conn);
            };
            slot.connection = conn;
            slot.channel = channel;
            slot.stage = .route;
            server.dispatch_sidecar(slot, channel);
        },
    }
}
```

`acquire_ready_channel()` is a thin wrapper that iterates
`sidecar_channels` for the first `ready=true` channel and acquires
it. (Future: could be a separate `IOPSType` for ready channels if
ready-state churn becomes a bottleneck — not today.)

**What disappears:**

- `find_free_slot` (mode-switched function at `server.zig:1636`).
- `server.sidecar_connections_ready: [App.sidecar_count]bool` —
  absorbed into `SidecarChannel.ready`.
- `server.handlers: [pipeline_slots_max]Handlers` — SHM-client
  fields move into `SidecarChannel`; pure-Zig fields move into
  `PipelineSlot` or become inline at the dispatch call sites.
- `idx % sidecar_count` pinning everywhere it appears (find_free_slot,
  sidecar_on_close, possibly others — grep).
- `slots_max = if (App.wire_shm_machinery) SidecarBus.connections_max
  else constants.pipeline_slots_max` conditional at `server.zig:135`
  — replaced by unconditional `constants.pipeline_slots_max`.
- All `comptime assert(App.wire_shm_machinery)` guards in the SHM-
  branch helpers (`server.zig` has ~15 of these per substep 2.4
  Commit B's audit). Replaced by `assert(slot.channel != null)` at
  use sites — same invariant, stated against the per-call data
  rather than against a build flag.
- `App.wire_shm_machinery` itself: the build_options field
  `sidecar_enabled` is dropped from `build.zig` (three configs:
  main_options, sidecar_sim_options, focus_options); the
  `constants.zig` re-export is dropped; the `App` re-export is
  dropped.

**What changes structurally outside server.zig:**

- `main.zig:153` — instead of `if (App.wire_shm_machinery)
  wire_sidecar(...)`, gate on `opts.sidecar != null or
  opts.sidecar_argv != null`. The channel pool exists either way;
  what changes is whether the Unix listener is opened.
- `sim.zig` (native) — already constructs Server without
  `wire_sidecar`. Channel pool is allocated (size = sidecar_count
  from main_options = 1) but stays empty (no channels ever
  transition to `ready = true`). Sidecar ops naturally suspend or
  503 in sim. Native dispatch uses only the slot pool.
- `sim_sidecar.zig` — calls `wire_sidecar_test` which now populates
  the channel pool's `ready` flags directly rather than poking
  `server.sidecar_connections_ready[i]`.
- `supervisor.zig` — sidecar lifecycle events
  (process started, READY received, process died) flip the
  corresponding `SidecarChannel.ready` flag instead of indexing
  into `sidecar_connections_ready`.
- `sidecar_bus.zig` (the Unix-socket message bus) — connection
  state transitions still happen here, but the "READY received" hook
  flips `SidecarChannel.ready` rather than the parallel bool array.
  Channel and Unix connection are 1:1 by design — the bus's connection
  index becomes the channel-pool index, but the pool's bitset is the
  authoritative source of "is this channel acquired."

**Sub-commit plan (each gates-green):**

1. **C-a: Land `SidecarChannel` type, allocate channel pool, mirror
   ready state.** Add `SidecarChannel` struct + `sidecar_channels:
   IOPSType(SidecarChannel, sidecar_count)` field on Server. Mirror
   today's `sidecar_connections_ready[i]` writes into
   `sidecar_channels.items[i].ready` — both sources of truth coexist
   for one commit. No dispatch changes yet. Gates green by construction
   (additive). Validates the type design before consumer code depends
   on it.
   **(Originally planned C-b — "migrate SHM-client ownership from
   `handlers[i]` to `sidecar_channels.items[i]`" — struck mid-substep
   after discovering `handlers[i]` doesn't own SHM transport state.
   `HandlersType` in `src/app.zig:81` is a zero-size struct with one
   field, `connection_index: u8`, used as a slot↔sidecar-Unix-connection
   binding by exactly one call site (`sidecar_on_close` recovery loop).
   `send_call` in `sidecar_dispatch.zig:74` already hard-codes 0 for
   the SHM data plane — there's no per-handler SHM client. The
   originally-planned C-b would have been a 20-LOC mirror of a 1-byte
   field whose only consumer dies in the next commit. TB rule: don't
   ship known-throwaway code. Folded the work into the dispatch flip.
   Renumbered C-c→C-b, C-d→C-c, C-e→C-d.)**
2. **C-b: Introduce per-kind dispatch + acquire functions
   (irreducible flip).** Add `slot.channel: ?*SidecarChannel = null`
   field. Add `dispatch_native(slot)`, `dispatch_sidecar(slot, channel)`,
   `acquire_ready_channel()`, `release_channel(channel)`. Rewrite
   `try_dispatch` as the `switch (runtime_for_op(op))` form above.
   `find_free_slot` is replaced by `pipeline_slots.acquire()` at
   native call sites and `pipeline_slots.acquire() + acquire_ready_
   channel()` at sidecar call sites. Delete `find_free_slot`,
   `handlers[N].connection_index` field (and its writes at
   `wire_connections` / `wire_sidecar_test`), `idx % sidecar_count`
   pinning. Switch `sidecar_on_close` to walk `pipeline_slots` for
   matching `slot.channel` references. The
   `sidecar_connections_ready[N]` array stays put for one more commit
   — readers can flip to `sidecar_channels.items[i].ready` in this
   commit (already mirrored since C-a), but the field itself is
   deleted in C-c alongside the build-flag drop to keep this commit
   focused on dispatch shape. Native sim tests pass because they
   never need a channel; sidecar-sim tests pass because
   `wire_sidecar_test` flips `ready=true` on channels.
3. **C-c: Drop `-Dsidecar` + the `wire_shm_machinery` axis.**
   `build.zig` loses the option + the field in three configs.
   `constants.zig` loses `sidecar_enabled`. `app.zig` loses
   `wire_shm_machinery`. All `comptime assert(App.wire_shm_machinery)`
   guards in `server.zig` swap to `assert(slot.channel != null)` at
   their respective call sites. Delete the now-dead
   `sidecar_connections_ready[N]` array (pair-assert mirror from
   C-a was the bridge). `main.zig:153` gates `wire_sidecar` on
   `opts.sidecar != null or opts.sidecar_argv != null`. Pure
   cleanup at this point; behavior is already correct from C-b.
4. **C-d: Audit-pass + memory update.** Grep for stragglers
   (`wire_shm_machinery`, `sidecar_enabled`, `find_free_slot`,
   `sidecar_connections_ready`, `idx % sidecar_count`). Update
   `CLAUDE.md`'s architecture description (the slot/channel pair-
   pool model replaces the "N pipeline slots, handle_lock serializes
   writes" sentence). Verify benchmarks tracking — if `state_machine_
   benchmark` regresses, it's likely the per-channel ready check
   overhead vs the old direct array index; budget-recalibrate per
   `bench_calibrate.zig` if so.

**Test impact:**

- `sim.zig` (~30 tests): native path uses only slot pool. Channel
  pool stays empty; sidecar ops in native sim already weren't tested
  (Commit A introduced the per-op fork but no test exercises the
  sidecar arm in native sim). No test refactor needed.
- `sim_sidecar.zig`: `wire_sidecar_test` writes `ready=true` to all
  channels at startup, replacing the bool-array poke. Per-test
  assertions on `sidecar_connections_ready[i]` (if any) migrate to
  `sidecar_channels.items[i].ready`.
- `worker_integration_test.zig`: worker_dispatch path is per-channel
  in today's model already; should port cleanly.
- Mixed-runtime fuzzer (originally listed under substep 2.4) becomes
  trivial — different ops naturally route to different pool
  acquisitions. Same fuzzer registration discipline (`src/fuzzers.zig`,
  `src/fuzz_tests.zig`, `src/scripts/cfo.zig`).

**Boundedness assertions (TB rule from memory
`feedback_translate_tb_invariants_for_concurrency_model`):**

- `comptime assert(constants.connections_max >=
  constants.pipeline_slots_max + constants.sidecar_count)` —
  cross-pool sum bound matches TB's `messages_max` shape at
  `tigerbeetle/src/message_pool.zig:47-95`.
- Per-tick invariant: `sidecar_channels.executing() <=
  pipeline_slots.executing()` — channels only acquired alongside
  slots, so the channel pool can never have more in-flight than
  the slot pool.
- Per-slot invariant: `if (slot.stage in sidecar-stages) assert(slot.channel
  != null);` — encodes the "sidecar dispatch holds a channel"
  rule at the type-state level.

**Open design questions (deferred to in-substep decision):**

- Q1: should `acquire_ready_channel` round-robin or first-fit?
  Today's `find_free_slot` round-robins for fairness across
  sidecars. TB's `IOPSType.acquire` is first-fit
  (`busy.first_unset()`). First-fit is simpler and TB-shape;
  fairness for sidecars is a runtime-deployment concern, not a
  dispatcher concern. **Default: first-fit, match TB exactly.**
  Revisit if a sidecar-saturation benchmark surfaces unfairness.
- Q2: what happens to a slot whose channel disconnects mid-flight?
  Today: `sidecar_on_close` clears `sidecar_connections_ready[i]`
  and pipeline-resets affected slots. After the split: channel's
  `ready=false`, slot's `.channel` reference becomes stale.
  Resolution: on channel close, scan slots for matching
  `slot.channel == channel`, pipeline-reset them, release channel
  back to pool. Same logic, different shape.
- Q3: should `SidecarChannel` own the Unix-socket connection state,
  absorbing `sidecar_bus.connections[i]` entirely? Possibly cleaner,
  but expands scope. **Default: defer.** Channels reference bus
  connections by index for now; full absorption is a follow-up
  substep if the indirection causes pain.

**Scope estimate:** ~300-400 LOC net change across 6-8 files
(`server.zig` dominant). Net delete likely exceeds add — the
`SidecarSlot = if (wire_shm_machinery) struct...` conditional
alone is ~50 LOC, the 15+ `comptime assert(App.wire_shm_machinery)`
guards collapse, `find_free_slot`'s SHM branch is ~20 LOC, the
`sidecar_connections_ready` field + all its maintenance code is
another ~30 LOC. Net add: `SidecarChannel` struct + per-channel
methods + per-kind dispatch helpers.

**Why this composes with Commits A and B:**

- Commit A (per-op fork in `try_dispatch`) survives — the
  `switch (runtime_for_op(op))` in C-c replaces today's fork but
  preserves the per-op routing decision Commit A introduced. The
  `sim_force_sidecar_dispatch` test flag stays valid: it short-
  circuits to the `.sidecar` arm regardless of `runtime_for_op`.
- Commit B (dropped `SidecarHandlersStub` + unreachable guards)
  survives — the unified `HandlersType` becomes even more
  unified after the per-kind dispatch split (handlers as a struct
  largely dissolves; native logic inlines into `dispatch_native`,
  sidecar logic inlines into `dispatch_sidecar`).

### Open questions — resolved

(See resolved questions below — pipeline_slots_max, spawn condition,
codegen layout, sim assertions all answered.)

### Test impact

- `sim.zig` — unchanged (existing tests use native handlers; Phase 2
  preserves native dispatch path)
- `sim_sidecar.zig` — assertion shape change only; test bodies
  unchanged
- `state_machine_test.zig` — unchanged
- Per-handler unit tests — unchanged
- Integration tests — unchanged
- New: a sim test asserting that per-operation runtime routing
  works (test fixture has both .native and .sidecar operations,
  exercise both, assert correct dispatch path)

### Rollback strategy

Each substep is an independently committable unit. If substep N
breaks something, revert to substep N-1's commit; the system was
green there.

If a deeper architectural problem surfaces mid-Phase 2 (e.g. comptime
branching has Zig-specific issues we hadn't anticipated), fall back
to the older sketch (`Dispatcher` vtable) only as last resort and
re-justify the divergence in writing.

## Open questions — resolved

Resolutions arrived at via TB-perspective review (`docs/plans/todo.md`-
style triggers preserved for items that genuinely defer):

### 1. `pipeline_slots_max` ceiling — **measure, then 4 (default)**

**Approach:** the cost of being wrong is real (comptime constant; change
requires recompile + redeploy of every framework instance). The cost of
measuring is small (~1-2 hours: rebuild with several ceiling values, run
existing `tiger-web benchmark`, find the knee). Value the measurement
gives us: empirical justification instead of reasoning.

**Methodology:**

```
for n in 1 2 4 8 16 32:
  zig build -Drelease -Dpipeline-slots=$n
  ./zig-out/bin/tiger-web benchmark --connections=128 --requests=100000 \
      --ops=create_product:80,list_products:20 > bench-slots-$n.txt
```

Plot throughput + p50/p95/p99 latency vs `n`. Pick the knee — the
smallest `n` where throughput plateau begins. Set
`pipeline_slots_max = <knee>` in `framework/constants.zig` with a
comment citing the measurement date + workload shape.

**Default if measurement is inconclusive:** 4. Reasoning:

```zig
// 4 is enough for typical web deployments under our throughput shape
// (5k-50k req/s, 10-50 µs per request, ~4 concurrent in-flight at peak).
// Bench at 2026-05-07 vs ops=create_product:80,list_products:20 across
// {1,2,4,8,16,32}. Measurement: see commit <SHA> bench-slots-*.txt.
```

**Trigger to re-measure:** pipeline saturation under real load (every
slot busy, requests queue), or polyglot stress where concurrent
dispatch across runtimes saturates differently than single-runtime.
Filed in `docs/plans/todo.md` post-implementation.

### 2. Sidecar process spawn condition — **conditional**

**Decision:** at server startup, walk the dispatcher table; for each
runtime referenced by at least one operation, spawn that runtime's
process. Pure-native deployments spawn no sidecar. Mixed deployments
spawn one sidecar per language.

**Why:** TB-discipline says don't allocate what you don't use. Boundedness
applies to processes, not just memory. Pure-native users seeing an idle
Node process with zero TS handlers would rightly ask "why?". The
condition is structural (consult the dispatcher table) — not a config
flag, not a build option. The data drives the decision.

### 3. Codegen output file structure — **per-concept**

**Decision:** new file `dispatch.generated.zig` for the dispatcher table.
Existing generated files unchanged (`operations.generated.zig`,
`routes.generated.zig`, `manifest.json`).

**Why:** TB's pattern is one generated file per coherent concern.
Smaller diffs when one concept changes, easier to grep, clearer mental
model, less merge conflict surface. Piling concerns into one mega-file
is the anti-pattern.

### 4. `sim_sidecar.zig`'s assertion — **runtime check via `runtime_for_op`**

**Decision:** the current `comptime assert(App.sidecar_enabled)`
asserts an implementation detail (sidecar code is linked) that
becomes universally true after consolidation. Replace with a runtime
assertion expressing the test's actual requirement: the operations
under test are routed to a sidecar runtime per the codegen manifest.

**Shape:**

```zig
fn assert_runtime(op: Operation, expected: Runtime) void {
    // No dispatcher table — runtime_for_op is the comptime function
    // codegen emits in handlers.generated.zig (per the comptime-switch
    // dispatch design, no Dispatcher struct exists).
    switch (op) {
        inline else => |comptime_op| assert(
            runtime_for_op(comptime_op) == expected,
        ),
    }
}

// At sim setup:
assert_runtime(.list_products, .sidecar);
```

The `inline else` is needed because `runtime_for_op` takes a comptime
operation; the helper turns a runtime `Operation` value into a
comptime tag for the lookup. Same pattern as TB at
`state_machine.zig:967`.

Mirror in `sim.zig` for native-runtime tests:
`assert_runtime(.list_products, .native);`. Express what the test
requires; don't restate build-time facts.

## Update log

- **2026-12-04 (Phase 3 is not a rename — blocker found by running a
  scaffolded project)** — Picked the plan back up. State since the last
  log entry: `40217d2` removed `App.wire_shm_machinery` entirely (the
  "70 sites remain" note below is stale) and `ca8b3a8` renamed
  `focus.zig` → `cli.zig`. Nothing else of Phase 3 has landed.

  Two findings block Phase 3 as written:

  1. **`skip_native_routes` is a third build-flag mode switch inside
     dispatch.** `focus` is built with it true, `tiger-web` with it
     false, and `server.zig` forks on `App.populate_native_routes` in
     two per-request paths. Folding `focus` into `tiger-web` means one
     binary has to behave both ways, which is the pattern that broke
     `find_free_slot` and `commit_render`
     (`feedback_find_free_slot_dispatch_kind_is_a_missing_axis`).

  2. **The binary's `Operation` enum is the ecommerce app's, and a
     user project's operations ride on it by ordinal.** Verified by
     scaffolding a project (`focus new --ts`), adding an operation and
     running `focus dev`. The project's registry numbers its operations
     from 1 (`list_items` = 1, `create_item` = 2, `list_todos` = 3); the
     binary reads those bytes as `create_product`, `get_product`,
     `list_products`. Requests are served, because the byte round-trips
     to the sidecar, but everything the server derives from the
     operation is wrong: `create_item` (a write) lands on `get_product`
     (not a mutation), so its write ran with no batch and **no WAL
     entry** (the WAL held only the root entry after a successful
     POST). A worker named anything outside the ecommerce set is
     dropped (`Operation.from_string` returns null). More than 29
     operations are rejected.

  So `skip_native_routes` and the baked-in enum are the same problem:
  the distributable binary is the ecommerce reference app with its
  routes hidden. The generated `operations.generated.zig` and
  `routes.generated.zig` in a user's project are never compiled into
  anything. It also means a scaffolded project always takes the 2-RT
  path; the 1-RT numbers come from routes compiled into the binary.

  **What Phase 3 has to decide first:** where a project's operations
  come from. Either (A) every project compiles its own binary from its
  generated files (comptime everything, 1-RT, needs the Zig toolchain
  on the user's machine), or (B) the framework loads operations,
  routes, mutation flags and prefetch SQL from the project's
  `manifest.json` at startup into fixed-size tables (one downloadable
  binary; native Zig handlers still need a compile). The rename and
  binary merge follow from that choice and should not land before it.

  **The project's own history points at (A).** The owner's stated
  direction, repeatedly, is that the framework is the application's
  compiler: "anything is game, a compilation step" (2026-03-18);
  "scanner generates enum from handle status. zig framework throws a
  compiler error ... this is the only way that things work ... for all
  languages" and "never do we need a runtime error" (03-24);
  "everything should be caught at compile" (03-25); "owning the compile
  step is gold" (04-22); "we sit higher up in the stack and control the
  app's compiler" (04-23). This plan's own mechanism is a comptime
  `inline else` switch over operations. (B) would move operations,
  statuses and routes to runtime data and give all of that up for
  sidecar projects. Under (A) the per-project compile is what was lost
  when the Docker dev layer was replaced by a prebuilt `focus` binary
  in April: `focus build` still writes the generated Zig files, and
  nothing compiles them. Phase 3 is then "the CLI is the compiler
  driver": `tiger-web build` scans, generates and compiles the
  project's binary; `skip_native_routes` disappears because a project
  with no `.zig` handlers simply has no native routes; the ecommerce
  app becomes one project among others. Cost: the CLI must fetch or
  bundle the Zig toolchain, and build time grows with project size.

  Also open from the last session: the scanner's `emit_handlers_zig`
  still produces a different shape from the hand-maintained
  `src/generated/handlers.generated.zig` (see the DIVERGENCE NOTE in
  `annotation_scanner.zig`), so the per-op runtime table cannot yet be
  regenerated.

  Separately landed today: worker completions did not hold a sidecar
  channel after 2.4-C and crashed `invariants()`; fixed with a
  lifecycle sim test. See `docs/plans/worker-sdk.md`.

  Stopgap for finding 2, landed (uncommitted) the same day: READY
  carries a CRC32 of the sidecar's operation registry
  (`protocol_version` 2) and the server refuses a sidecar whose
  registry differs from its compiled-in enum. A scaffolded project is
  now refused at pairing with a log naming both checksums, and its
  requests get 503, instead of being served with misread operations.
  `focus dev` on a new project therefore serves nothing until (A)
  lands; the CI scaffold section still passes only because it stubs
  the sidecar with `sleep`.

- **2026-05-12 (substep 2.4-C complete: slot/channel split + flag drop)** —
  All four sub-commits landed:
  - C-a (7eba93d + 98198d4): `SidecarChannel` struct + channel array
    introduced as a parallel mirror of `sidecar_connections_ready[]`.
    Pair-assertions at the two read sites under `constants.verify`
    enforce the mirror invariant. Sole purpose: validate the type
    design before consumer code depends on it.
  - C-b (57c5b82 + bda8d7f): the irreducible dispatch flip.
    `PipelineSlot.channel: ?*SidecarChannel` records the slot↔channel
    binding for sidecar dispatch. `try_dispatch` becomes a per-kind
    fork (`switch (runtime_for_op(op))` → `dispatch_native(conn)` or
    `dispatch_sidecar(conn)`). `find_free_slot` deleted along with
    its mode-switch on `wire_shm_machinery`; replaced by
    `acquire_idle_slot` + `acquire_ready_channel`. `slots_max`
    collapses to `constants.pipeline_slots_max`. Follow-up (bda8d7f)
    drops `IOPSType` for the channel pool (wrong primitive for
    persistent state — clobbers items on release) in favor of a
    plain array; occupancy derives from `pipeline_slots[*].channel`
    scan, uniqueness encoded in `server.invariants()` under
    `constants.verify`. Doc on `SidecarChannel` records the design
    journey (what we tried, why it didn't stick).
  - C-c (8149ffb): drops `-Dsidecar` from `build.zig`,
    `sidecar_enabled` from `constants.zig`, sets
    `App.wire_shm_machinery = true` (kept as named constant for
    grep-ability and future opt-out). Adds runtime
    `Server.sidecar_bus_wired` flag, set in `wire_sidecar` /
    `wire_sidecar_test`; gates all tick-side SHM ops + readiness
    probes + deinit. `main.zig` gates `wire_sidecar` on user-passed
    `--sidecar` / `--sidecar-argv`. First test run after the flag
    drop failed 18 sim tests on body-content mismatches — traced to
    `commit_render`'s `if (App.wire_shm_machinery) return
    commit_render_sidecar(slot)` (same bug pattern as the original
    `find_free_slot`, just at the render stage). Fixed the same way:
    fork on `slot.channel != null` (per-slot kind indicator), not
    on the build flag.
  - C-d (this entry): audit pass. CLAUDE.md architecture section
    updated to describe the slot/channel-pair-pool model.
    `feedback_find_free_slot_dispatch_kind_is_a_missing_axis` memory
    entry generalized to capture that the bug pattern recurs at
    every dispatch fork site, not just `find_free_slot`. No
    benchmark regressions (`zig build bench`: get_product 9.6μs,
    list_products 63μs, update_product 16μs, route_match 3.9μs —
    same envelope as pre-substep). 70 `if (App.wire_shm_machinery)`
    sites remain in `server.zig` but all evaluate true; left as
    seams for any future binary with no sidecar handlers AND no
    workers (would flip `wire_shm_machinery` to
    `has_sidecar_handlers` and dead-strip the SHM machinery).

  Net diff across substep 2.4-C: ~−15 LOC for net-delete despite
  adding a new type (`SidecarChannel`), runtime gating flag, and
  invariant assertions. The build flag drop and the deletions of
  `find_free_slot`, `sidecar_connections_ready[N]`,
  `handlers[N].connection_index`, `next_slot`, `idx % sidecar_count`
  pinning, and the IOPSType-divergence-rationalization comment
  outweighed the additions.

- **2026-05-10 (substep 2.4 axis-vocabulary work landed)** —
  Three commits implement the three-axes split surfaced in the
  2026-05-09 complexity analysis:
  - `f6a6b33` adds `pub const has_sidecar_handlers: bool` to
    `src/generated/handlers.generated.zig` (comptime-derived from
    manifest via `is_sidecar_operation`). No callsites migrated; the
    constant exists alongside `App.sidecar_enabled` with a doc block
    explaining why they disagree on `main` builds.
  - `4a921be` introduces `App.wire_shm_machinery` and
    `App.populate_native_routes` as comptime constants in `src/app.zig`,
    with a docs block explaining the per-callsite migration buckets.
    Migrates the unambiguous SHM-machinery embedded fields and
    `native_route`'s skip check.
  - `c2af125` completes the `App.sidecar_enabled` →
    `App.wire_shm_machinery` rename across the remaining ~50 callsites
    in `framework/server.zig` + `main.zig`. Drops `pub const
    sidecar_enabled` from `src/app.zig`. `wire_shm_machinery` now
    reads directly from `build_options.sidecar_enabled`.

  **What's done:** callsite vocabulary now distinguishes axes —
  future substep 2.4 work can change ONE axis (e.g. derive
  `wire_shm_machinery` from manifest, drop `-Dsidecar`) without
  touching ~60 callsites.

  **What's still left in substep 2.4:**
  1. Decide if `main` builds tolerate always-wired SHM (cost: mmap
     + idle poll). If yes, derive `wire_shm_machinery` from
     `has_sidecar_handlers OR has_workers` and drop `-Dsidecar` from
     `build.zig`.
  2. Drop `skip_native_routes` build flag — derive from
     `routes.generated.zig.routes.len > 0`.
  3. Drop `sidecar-count` and `pipeline-slots` build flags — both can
     become constants or stay configurable via a config file.
  4. Drop `SidecarHandlersStub` — requires `examples/ecommerce-ts/focus/`
     to have its own focus-specific `handlers.generated.zig` so the
     focus binary's `HandlersForType` can return real native handlers.
  5. Migrate per-op transport-selection sites (commit_dispatch's
     `if (App.wire_shm_machinery) unreachable` guards in
     commit_route/prefetch/handle, the dispatch-fork in try_dispatch)
     to gate on `has_sidecar_handlers` per-op rather than the binary-
     level wire flag.

  Each of those is its own atomic step. Investigation 2026-05-10
  identified specific blockers per step:
  - Step 1 (drop `-Dsidecar`): deployment-policy call. `main` builds
    would gain always-wired SHM (mmap + idle poll cost). Acceptable
    or not is a user decision.
  - Step 2 (drop `skip_native_routes`): requires
    `examples/ecommerce-ts/focus/routes.generated.zig` to be the file
    `focus`'s server reads. Today focus's app.zig consumes
    `src/generated/routes.generated.zig` (populated). Step 2 needs
    per-binary codegen wiring.
  - Step 3: small but blocked by (1) — same flag-source decision.
  - Step 4: blocked by (1) + focus-specific `handlers.generated.zig`.
  - Step 5 (per-op gates): the existing
    `if (App.wire_shm_machinery) unreachable` guards sit at function
    entry where the operation isn't yet known
    (commit_route/commit_prefetch run before the op is bound). To
    gate on `is_sidecar_operation(op)` per-op, the guards must move
    into the per-op `inline else` switches inside the helpers, not
    at function entry. Substantial restructure.
  - **Step 5 has a deeper blocker uncovered 2026-05-10:**
    `sidecar-sim` is a deliberate hybrid — it has native handlers
    available (uses `src/handlers/`) AND routes through sidecar to
    test the SHM transport path. Per-op routing (dispatch native iff
    `is_sidecar_operation(op) == false`) would dispatch native for
    every request in sidecar-sim and never exercise the SHM tests.
    The build flag `-Dsidecar` captures this "test mode" intent that
    is NOT a per-op manifest fact. Resolving Step 5 requires one of:
      (a) Replace `-Dsidecar` with a smaller test-only flag like
          `force_sidecar_dispatch` for sidecar-sim only; main loses
          the build flag entirely.
      (b) Make sidecar-sim use a sidecar-only manifest (no native
          handler imports), so per-op routing naturally selects
          sidecar dispatch. Requires sidecar-sim to have its own
          codegen output.
      (c) Accept that the build flag stays — substep 2.4's "drop the
          flag" goal is unmet, but axis vocabulary is still useful.

  Substep 2.4 axis-vocabulary work is complete; the remaining
  flag-drops and per-op routing each need separate design.
  **Active design question:** which of (a)/(b)/(c) for sidecar-sim?
  Until that's settled, `-Dsidecar` stays.
- **2026-05-12 (substep 2.4 commits A + B landed; commit C attempted
  and reverted)** —
  - Commit A (28672ac): per-op dispatch fork in `try_dispatch` +
    `sim_force_sidecar_dispatch` sim-only flag.
  - Commit B (80ac9fa): dropped `SidecarHandlersStub` + unreachable
    guards in commit_route/prefetch/handle. Native HandlersType gained
    `connection_index` + `on_sidecar_close` no-op for interface parity.
  - Commit C attempt (drop `-Dsidecar` build flag, `wire_shm_machinery`
    becomes `true` always): reverted. Two cascading test breakages
    surfaced that prior analysis had missed:
      1. Native sim tests construct `Server` without calling
         `wire_sidecar`. When `wire_shm_machinery=true` always, the
         tick loop reads `sidecar_bus` which is `undefined` (no
         `init_pool` call). Added a `sidecar_bus_wired: bool` runtime
         flag and gated tick / sidecar_any_connection_in_handshake /
         deinit on it.
      2. The sidecar-readiness gate at the top of `try_dispatch`
         fires on `wire_shm_machinery and !sidecar_any_ready()`,
         which now applies to native sim (no sidecar paired) and
         503s every request. Gated the readiness check on
         `sidecar_bus_wired` too.
      3. Even with both fixes, 26 sim tests timed out
         (`run_until_response` returned null). Root cause not fully
         diagnosed — likely an additional invariant broken by
         always-wire (perhaps the unconditional `worker_dispatch`
         field allocating something, or sidecar_bus tick paths
         changing scheduling). The exact fault wasn't traceable in
         remaining session context.
  - **Lesson recorded:** Commit C's "user said yes, do it now" was
    insufficient design — the implementation revealed that
    `wire_shm_machinery=true` in pure-native binaries is NOT just a
    cost-vs-benefit tradeoff but introduces new state-management
    burden on the SHM/worker_dispatch machinery's "uninitialized"
    case that the existing tests aren't equipped to handle. Either
    (a) sim tests need to call `wire_sidecar` even when they don't
    use it, OR (b) the SHM machinery needs a stronger
    "unconfigured-but-present" mode that all tick-loop callsites
    handle defensively. Both are real work.
  - **Status:** substep 2.4 paused at Commits A + B. The flag-drop
    (Commit C) is genuinely blocked on the design Commit B has not
    yet enabled. Either: (1) sim test harnesses get refactored to
    wire SHM, or (2) Commit C is scoped down to just dropping the
    `-Dsidecar` user-facing flag while keeping `wire_shm_machinery`
    derivation from some other source. Both are out of scope here.
- **2026-05-12 (substep 2.4 Commit C — #3 root cause diagnosed
  analytically; not re-attempted)** — Picked up the Commit C handoff,
  traced #3 without re-running the flip by reading the dispatch path
  end-to-end. The 26 sim-test timeouts come from a structural
  mode-switch in `find_free_slot()` keyed on `App.wire_shm_machinery`,
  not from SHM-region allocation or `worker_dispatch` init:

    ```zig
    // src/framework/server.zig:1638
    if (!App.wire_shm_machinery) {
        const slot = &server.pipeline_slots[0];
        return if (slot.stage == .idle) slot else null;
    }
    // SHM branch — additionally gates on connections_ready[conn_idx]
    while (i < pipeline_slots_max) : (i += 1) {
        const idx = (server.next_slot +% i) % pipeline_slots_max;
        const slot = &server.pipeline_slots[idx];
        const conn_idx = idx % App.sidecar_count;
        if (slot.stage == .idle and
            server.sidecar_connections_ready[conn_idx]) {
            server.next_slot = (idx +% 1) % pipeline_slots_max;
            return slot;
        }
    }
    return null;
    ```

  After Commit C sets `wire_shm_machinery=true` always, native
  dispatch in pure-native binaries (`tiger-web start` without a
  sidecar, native sim tests) enters the SHM branch.
  `sidecar_connections_ready` is `.{false} ** sidecar_count` at init
  and stays false because no sidecar pairs. `find_free_slot` returns
  null for every dispatch; `try_dispatch` suspends; the suspended-
  resume loop hits null on every tick → `run_until_response` returns
  null after max ticks. Matches the symptom exactly (26 tests
  touching dispatch, all timing out with the same shape).

  This is NOT fixable by adding a third runtime flag —
  `find_free_slot` itself doesn't know whether the caller is
  dispatching native or sidecar. The dispatch **kind** is a missing
  axis, separate from the three already named
  (`wire_shm_machinery`, `populate_native_routes`,
  `has_sidecar_handlers`).

  A secondary issue compounds: `slots_max` ALSO mode-switches on
  `wire_shm_machinery`
  (`if (App.wire_shm_machinery) SidecarBus.connections_max else
  constants.pipeline_slots_max`). After Commit C, `main`'s slot
  count collapses 4 → 1 (sidecar_count=1), and `focus` flips 1 → 4
  (constants.pipeline_slots_max=4). Both are concurrency-model
  changes that the flag-drop framing didn't surface.

  A tertiary issue: `main.zig:153` unconditionally calls
  `wire_sidecar` when `wire_shm_machinery=true`. After Commit C this
  opens a Unix listener on every `tiger-web start`, even without
  `--sidecar`. Needs gating on `opts.sidecar != null OR
  opts.sidecar_argv != null`.

  **Recommendation: split Commit C into three commits, each
  gates-green.**
  - **C1 (additive):** Add `kind: enum { native, sidecar }` parameter
    to `find_free_slot`. `.native` checks only `slot.stage == .idle`.
    `.sidecar` retains the connections_ready gate. Two call sites:
    `try_dispatch:679` passes `.native`; `try_dispatch_sidecar:728`
    passes `.sidecar`. Pure refactor — current `wire_shm_machinery=true`
    sites are sidecar deployments, so behavior is identical. ~15 LOC.
  - **C2 (additive):** Collapse `slots_max` to
    `constants.pipeline_slots_max` unconditionally. Verify focus's
    test-sidecar still passes (4 slots multiplexed over 1 sidecar
    connection via `idx % sidecar_count = 0` — needs SHM channel to
    handle N concurrent in-flight requests; if not, separate fix).
    ~5 LOC + test verification.
  - **C3 (the flip):** Drop `-Dsidecar` from `build.zig` and
    `constants.zig`. `App.wire_shm_machinery =
    handlers_gen.has_sidecar_handlers or has_workers` (= true today
    given workers are sidecar-runtime). Gate `main.zig`'s
    `wire_sidecar` call on user-passed `--sidecar` /
    `sidecar_argv`. Add `sidecar_bus_wired: bool` runtime flag on
    Server, gate `tick` SHM steps, `sidecar_any_ready`,
    `sidecar_any_connection_in_handshake`, `try_dispatch` readiness
    check, `deinit`. `wire_sidecar` / `wire_sidecar_test` set
    `sidecar_bus_wired = true`. Comptime SHM fields stay (zero-cost
    when wired but unused for the SHM channel) but tick paths
    structurally skip. ~50 LOC.

  Total ~70 LOC, but the design axis (dispatch kind) and slot-vs-
  connection multiplexing are real decisions worth their own
  substep, not "just drop the flag." This is the same three-axes
  lesson from `feedback_substep_24_three_axes_not_one_flag.md`
  manifesting again at a finer grain.

  **Status:** substep 2.4 still at Commits A + B. Commit C blocked
  on the C1/C2/C3 design surface above. Recording the diagnosis so
  the next session has a concrete path, not a TODO.
- **2026-05-09 (substep 2.3b complete + post-flip TB-shape audit)** —
  Substep 2.3b landed in 7 commits (prep follow-up + 2.3b-1/2/3a/3b/4
  + Q-A revert mid-stream). Net −275 LOC; `sidecar_dispatch.zig`
  shrank 950 → 120. Post-flip audit against TB's code surfaced three
  TB-shape gaps tracked as substep 2.3b-followup-{a,b,c}:
  - **2.3b-followup-a**: tracer's `Stage` enum at
    `trace_event.zig:46` duplicates `CommitStage` from
    `framework/server.zig`. TB imports `CommitStage.Tag` directly
    (`trace/event.zig:9`). Lift CommitStage to file scope, collapse
    the duplicate, wire tracer start/stop in the new sidecar stages.
  - **2.3b-followup-b** (folded into c, was a misread): the
    `connection_index` thread through `SidecarDispatchType.send_call`
    looked like multi-sidecar routing but `SharedMemoryBus.send_message_to`
    ignores it (`_: u8`). The SHM data plane is single-region and
    slot-routed; multi-connection only exists at the Unix-socket
    control plane (`sidecar_bus`, used for READY handshake +
    `terminate_connection`). The vestigial connection_index just gets
    deleted in (c).
  - **2.3b-followup-c**: `SidecarDispatchType` holds only `bus: ?*Bus`
    after (a) and the connection_index drop. Inline `bus` directly
    onto Server (or use `server.shm_bus` it already wraps); convert
    `send_call` to a free function in `sidecar_dispatch.zig`. TB
    precedent: thin wrappers either fully integrate or fully delete.
- **2026-05-08 (A/A/A audit, substep 2.3b)** — Re-audit before
  migration commit settled three structural questions. **Q1**: per
  TB's `commit_start` (vsr/replica.zig:4561), source asymmetry
  consolidates at the boundary — sidecar slots enter at
  `.handle_pending`/`.route_prefetch_pending` and skip
  `.route`/`.prefetch`/`.handle` entirely, so those three helpers
  stay native-only with `if (App.sidecar_enabled) unreachable;`
  guards rather than branching. **Q3**: per `execute_op`
  (vsr/replica.zig:5325), reply bytes write directly into the
  per-connection send buffer — sidecar's `commit_render` arm copies
  `slot.sidecar.html()` straight into `conn.send_buf` without
  materializing a `PipelineResponse`. **Q-A**: tightened
  `commit_dispatch`'s defer to clear `_entered` only for
  non-callback-driven exits (`.handle_pending` and
  `.route_prefetch_pending` keep it set across the async interval,
  matching TB's `_resume` shape). Plan lines 1106-1111 updated to
  reflect the unreachable arms.
- **2026-05-07** — plan written. Phase 1-4 sequence locked in.
  Microbench results integrated. TB-divergence question settled
  (framework concerns; TB doesn't have analog). Single-table-dispatcher
  decision recorded. All-native fast path explicitly rejected as
  speculative optimization (per TB-discipline pushback). `.tigerweb`
  config schema deferred to "minimal overrides only — auto-detect from
  handler files."
- **2026-05-07 (later)** — open questions resolved. Phase 1a inserted
  for `pipeline_slots_max` measurement (TB stance: pick from data, not
  reasoning, when measurement is cheap). Sidecar spawn → conditional on
  dispatcher-table consumption. Codegen → per-concept file
  (`dispatch.generated.zig`). Sim assertions → runtime checks against
  dispatcher table, not comptime build-flag.
- **2026-05-07 (later still)** — Phase 1a measurement attempted; not
  tractable in current architecture (native locked at 1 slot; sidecar
  setup requires supervisor wiring). Deferred post-Phase-2 with trigger.
  Set `pipeline_slots_max = 4` with documented reasoning.
- **2026-05-07 (later still)** — Phase 0a/0b prerequisites added.
  Phase 0a (SQLite bundling discipline) landed in commit `b04ab1f`
  before this plan was finalized; reframed as foundational Phase 0a.
  Phase 0b (build.zig per-artifact builder functions) brought forward
  from todo.md item 21 — Phase 2's wiring needs a clean orchestrator
  to land in. Both prerequisites must complete before Phase 1b begins.
- **2026-05-07 (final)** — TB-alignment audit trail added. Each phase
  labeled [TB-1:1] / [TB-different problem] / [TB-divergence]. Phase 2
  (single table dispatcher, drop comptime split) explicitly marked as
  the only TB-divergence; justification documented inline (polyglot
  value prop, framework category convention, microbench-bounded cost).
  Earlier loose "TB-shape" labels tightened. Honest framing: most
  phases align verbatim; one diverges with explicit burden-of-proof
  reasoning.
- **2026-05-08** — Phase 2 design corrected after Explorer audit. The
  initial sketch proposed a `Dispatcher` vtable struct (modeled on
  `time.zig`). Audit found TB reserves vtables for infrastructure
  abstractions (time, multiversion); operation dispatch is comptime
  switch with `inline else` (verified at
  `state_machine.zig:2473-2519`). Rewritten Phase 2 to use comptime
  switch matching TB's hot-path pattern verbatim. Mechanism is now
  TB-1:1 (not just close-to-TB); architectural divergence reduces to
  "one binary hosting both runtimes" only. Microbench cost (~0.5 ns
  indirect) is no longer paid — comptime switch has zero indirection.
  Saved memory entry
  `feedback_tb_uses_comptime_switch_not_vtable_for_dispatch.md`.
  Expanded Phase 2 plan added with substepped migration (5 commits,
  each gates-green).
- **2026-05-08 (later)** — Plan re-audited; 5 issues found:
  - Substep 2 (extend dispatch arms) and substep 3 (drop -Dsidecar)
    were separable only with all-native manifest. With any mixed
    manifest, substep 2's sidecar arms reference void types.
    **Substeps 2+3 merged** into one atomic commit ("drop -Dsidecar,
    extend dispatch arms"). Total substeps: 4.
  - Plan body and resolved-Q4 contradicted on sim_sidecar assertion
    shape (comptime vs runtime). **Both unified to runtime check via
    `runtime_for_op`** — expresses test intent, more TB-shape.
  - `pipeline_slots_max` constant comment was 6-line story; **trimmed
    to terse `///` per TB precedent** at
    `tigerbeetle/src/constants.zig:23-28`. Rationale lives in todo.md.
  - `skip_native_routes` build flag missed in substep 3's removals.
    **Added.**
  - `runtime_for_op` shape: kept as free function (matches TB's
    `from_operation` precedent at `state_machine.zig:709`); explicitly
    rejected `EnumArray` form since TB doesn't use that for comptime-
    derived enum-keyed data.
- **2026-05-08 (Q1 revised — primitive review before substep 2.3)** —
  Pre-implementation review of substep 2.3 found Q1's original
  answer (extend `PrefetchCache` codegen with sidecar variant) was
  the wrong primitive. PrefetchContext is heterogeneous-by-design
  (per-groove different types); sidecar state is homogeneous (same
  shape every op). Wrapping it in a tagged union variant introduces
  three pathologies (pure-native memory regression, slice
  invalidation in union storage, 14KB zero-fill per transition).
  Each requires a workaround.
  Right precedent is Q4 itself: stage-encoded validity. Sidecar
  state lives in a comptime-conditional `SidecarSlot` field on
  `PipelineSlot` (zero-size in pure-native deployments). Validity
  encoded in `slot.stage`, mutual exclusion via pair assertions at
  use sites. No codegen change. Buffers at stable addresses; slices
  computed via accessor methods from offset+length integer fields.
  Q1 rewritten; substep 2.3 state-migration table updated.
- **2026-05-08 (round-4 audit + fixes)** — TB-perspective re-audit
  surfaced 8 findings; 4 fixed in plan, 4 absorbed into substep
  bodies:
  - **Q2 vs Decision C contradiction resolved.** Q2's "per-slot
    `render_buf`" rewritten to "per-connection `conn.send_buf`" —
    no new buffer added; both arms of `commit_render` target the
    existing per-connection buffer.
  - **Substep 2.2 honestly rewritten.** Native is already staged
    (CommitStage + commit_dispatch + pipeline_reset all exist).
    Substep is now: promote per-slot `dispatch_entered` to server-
    level (`server.zig:160` move), raise `pipeline_slots_max` from
    1 to 4, recompute bounded loop count to 12, add native-
    concurrency sim. Halved from ~1 day to ~half day.
  - **Substep 2.3 deletion checklist added.** Eight concrete
    deletion items (Entry struct, Stage enum, advance,
    find_entry_by_request_id, try_shm_dispatch, etc.). Stage graph
    per shape (native, 1-RT, 2-RT) enumerated explicitly.
    `commit_execute_writes` stage helper placement documented.
    `last_committed_mutation_seq` ownership specified (moves to
    Server, FIFO ordering is server-wide). `pipeline_reset`
    semantics rewritten as explicit `reset()` with named
    pre-conditions.
  - **Mixed-runtime sim test assigned to Substep 2.4.** Plus
    mutation-testing of the re-entrancy guard, plus
    `comptime assert(pipeline_slots_max <= bound)` per Decision A.
  - **`~600 LOC removed` revised to `~200-350 LOC`** at all three
    sites in the plan, given Decision C preserves native zero-copy
    and adds `execute_shm_writes`.
  Round-4 verdict: ready to implement. Per audit-convergence rule
  (`feedback_audit_convergence_stop_when_findings_are_polish`),
  further review past these fixes would be polish, not diligence.
- **2026-05-08 (Decisions A-C + discipline overlay)** — TB-perspective
  audit of the unified-pipeline plan surfaced three pre-implementation
  decisions and a discipline overlay. Recorded in "Pre-implementation
  decisions" section under Phase 2 expanded plan:
  - **A** (re-entrancy): server-level `dispatch_entered` boolean +
    synchronous `commit_dispatch_resume` from `on_frame`. TB-1:1 per
    `replica.zig:448, 4371-4372, 4544-4545`. Boundedness depends on
    SSE/broadcast staying in a separate mechanism (future work).
  - **B** (frame identity): widen `request_id` to `u64` rather than
    add a generation counter. TB's boundedness primitive — fix the
    limit, don't add a workaround that has its own (smaller)
    wraparound.
  - **C** (commit_* scope): code-reading found 2 of 4 helpers branch
    (`commit_handle`, `commit_render`), plus one new sidecar-only
    stage helper `execute_shm_writes`. Audit's "at least 3" was
    overstated. Native render zero-copy into `conn.send_buf`
    preserved.
  - **Discipline overlay**: assertions at every stage transition,
    pair assertions across the on_frame ↔ commit_dispatch_resume
    boundary, coverage marks on every comptime branch,
    mixed-runtime sim test (new), mutation testing of the
    re-entrancy guard, render-buffer availability invariant.
  Decisions A and C are TB-1:1; Decision B revises an earlier idea
  (generation counter) to TB-shape (widen the limit). Substep
  boundaries unchanged.
- **2026-05-08 (Q1-Q4 resolved)** — Four open design questions
  surfaced from the unified-pipeline shape (slot state for sidecar
  ops, render_buf ownership, 1-RT vs 2-RT execution shape, handle_lock
  semantics). Researched against TB source; all four resolve to TB-1:1
  primitives:
  - Q1: extend `PrefetchCache` union with sidecar variant (TB:
    `state_machine.zig:562-590` `PrefetchContext`).
  - Q2: per-slot `render_buf`, not shared (TB: `replica.zig:5372`
    one reply per execute, pool-sized to pipeline depth).
  - Q3: three comptime arms keyed off `(runtime, dynamic_sql)` in
    EXECUTION stage (TB: `state_machine.zig:2473-2519` inline switch
    with op-comptime capture routing to different execute fns).
  - Q4: lock ownership stage-encoded, no boolean field (TB:
    `grid.zig:398-424` callback asserts on stage equality).
  No new divergences introduced; substep breakdown unchanged.
  Decisions recorded in "Phase 2 expanded plan / Open design
  questions resolved" section so substep 2.2/2.3 implementation
  doesn't re-litigate.
- **2026-05-08 (architectural pivot)** — Phase 2 reshaped from
  "comptime branch at request entry, two parallel pipelines" to
  "unify into one staged pipeline; transport differs per op at
  EXECUTION stage." Trigger: parameter-threading audit found
  sync-native ↔ async-staged-sidecar impedance can't be bridged
  by passing sidecar into `dispatch_execute`; the only honest fix
  is architectural unification. Native joins the staged shape
  sidecar already uses. Substeps reshaped from 4 (codegen → drop
  flag + extend arms → conditional spawn → cleanup) to 4
  (codegen → native staged → sidecar joins → drop flag + cleanup).
  Free win: native deployments inherit pipelining (~4× peak
  throughput), closing the deferred Phase 1a question. ~200-350
  LOC parallel-pipeline state tracking removed (revised down from
  initial ~600 estimate after Decision C; see audit log
  2026-05-08 verdict). Burden of proof
  reasoning + cost analysis added to "Documented divergences"
  section. User framing: "we should probably stop and make a new
  phase of the plan, we need to move the native calls to be
  triggered by the dispatcher, it just doesn't call over ipc."
