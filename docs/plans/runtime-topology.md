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
| 2 — drop `-Dsidecar`, single table dispatcher | **TB-divergence (justified)** | TB compiles separate binaries for comptime variants. We choose one binary with runtime function-pointer dispatch. See divergence section below. |
| 3 — brand merge, one binary with subcommands | **TB-1:1** | Mirrors `tigerbeetle format/start/version/recover` pattern. Eliminates the second user-facing binary. |
| 4 — gates green + migration | **TB-shape (process)** | All four CI gates is our adoption of TB's `ci -- smoke` discipline. Migration cleanup has no TB-specific shape. |

## Documented divergences from TB

Listed in detail because TB-discipline says burden of proof is on the
divergence, and these need explicit justification when audited later.

### Phase 2: runtime function-pointer dispatch instead of comptime monomorphization

**What we're doing:** at server init, populate a per-operation
dispatcher table from the codegen output. Each request looks up the
operation in the table and dispatches via vtable (function-pointer
struct, modeled on `tigerbeetle/src/time.zig:15-23`).

**What TB would do:** compile separate binaries per configuration. TB's
state-machine variant uses `-Dvopr-state-machine=accounting|testing` at
build time; the variant is a comptime parameter that monomorphizes the
whole codebase. Multiple binaries (`tigerbeetle`, `vopr`, `vortex`,
`fuzz`) ship from the same source.

**Why we diverge:**

1. **TB doesn't have polyglot user code.** Their state-machine variant
   is a dev/test distinction (accounting for prod, testing for fuzz).
   Both modes never coexist in one deployment. *Our* polyglot mix —
   native Zig hot routes + TS sidecar everywhere else, in the same
   `tiger-web` process — *is the framework's value prop*. That can't be
   solved by separate binaries; both runtimes must coexist in the same
   process.
2. **Framework category, not database category.** Frameworks (Next.js,
   Rails, Phoenix, Cloudflare Workers, Deno Deploy) ship one CLI per
   project. Web devs are not primed to install one of N variant
   binaries based on deployment topology. The user-facing convention
   for our category is one binary; ours follows.
3. **Microbench bounded the cost.** Direct vs indirect call delta is
   ~510 ps (~0.51 ns) per dispatch (commit `2dc3987`,
   `src/dispatch_indirection_benchmark.zig`). Per-request impact: 4
   dispatches × 0.5 ns = 2 ns. Tiger-web request budget 10-50 µs.
   Impact <0.04% at our scale. Cost is invisible at any realistic
   throughput; measurable only at TB-scale (1M+ rps), which we're not
   targeting.

**TB-shape mechanism within the divergence:** the function-pointer
struct itself is TB-shape — `tigerbeetle/src/time.zig`'s vtable pattern
applied to handler dispatch. The architectural choice (one binary,
runtime select) diverges; the implementation pattern (struct of
function pointers as the dispatch primitive) is TB-aligned.

**Burden of proof:** met. Three independent justifications (polyglot
value prop, framework category convention, measured cost). Documented
here for audit; revisit if any justification weakens.

### No other divergences

Phases 0a, 0b, 3 implement TB patterns verbatim. Phases 1a, 1b address
problems TB doesn't have (different problem, no analog to converge or
diverge from). Phase 4 is process discipline that's already TB-shape
(four CI gates).

If during implementation we discover an unplanned divergence, it gets
added to this section with the same three components: what we're doing,
what TB would do, why we diverge.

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

4. **Single table dispatcher.** All deployments use the same mechanism:
   `dispatchers[op].handle(slot)`. Function-pointer struct in TB-shape
   (mirrors `tigerbeetle/src/time.zig`'s vtable pattern). 0.5 ns per
   dispatch, accepted by measurement.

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

### Phase 2 — drop `-Dsidecar` split, table dispatcher [**TB-divergence (justified)**] (~1.5 days)

**Goal:** consolidate compile-time variants into one binary; per-request
dispatch consults the runtime table.

- Remove `-Dsidecar=true|false` user-facing build option from `build.zig`
- `App.HandlersForType()` no longer returns a comptime-selected type;
  instead returns a struct with native handler functions always present
- Add `Dispatcher` vtable struct (modeled on `tigerbeetle/src/time.zig`):
  ```zig
  pub const Dispatcher = struct {
      context: *anyopaque,
      vtable: *const VTable,
      pub const VTable = struct {
          prefetch: *const fn(*anyopaque, *Slot) void,
          handle: *const fn(*anyopaque, *Slot) void,
          render: *const fn(*anyopaque, *Slot) void,
      };
  };
  ```
- `NativeDispatcher` and `SidecarDispatcher` implement the vtable
- Server holds `dispatchers: [Operation.count]Dispatcher`, populated at
  startup from the codegen output + config
- Per-request dispatch: `server.dispatchers[op].vtable.handle(...)`
- `pipeline_slots_max` stays comptime — fixed ceiling (8?) sized for
  worst-case sidecar count
- Sidecar process spawn is conditional on at least one operation routing
  to a sidecar runtime (otherwise no spawn — pure native deployment)

**Done when:** all four CI gates green; `tiger-web` binary supports
native-only, sidecar-only, and mixed deployments without rebuild;
microbench-measured cost (~0.5 ns/dispatch) is the only overhead.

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

## File inventory (Phase 2 — the heavy phase)

Files that read `App.sidecar_enabled` or `build_options.sidecar_enabled`
today (will need adaptation):

- `src/app.zig` — `HandlersForType`, `sidecar_enabled` re-export
- `src/main.zig` — startup branching on `App.sidecar_enabled`
- `src/framework/server.zig` — `SidecarBus`, `ShmBus`, `ShmDispatch`
  comptime selection (lines 64-99)
- `src/framework/constants.zig` — `sidecar_enabled` reads
- `src/sim_sidecar.zig` — comptime sidecar mode assertion
- `build.zig` — option declaration, `sidecar_count` derivation, build
  options addOption sites

Estimated touch sites: ~15-20.

Files that change shape (not just adaptation):

- `src/app.zig` — `Handlers` becomes a runtime struct with both
  implementations linked, dispatcher constructed at server init
- `src/framework/server.zig` — dispatcher table field, per-request
  dispatch through vtable
- New: `src/runtime_dispatcher.zig` — vtable definition, native and
  sidecar implementations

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

### 4. `sim_sidecar.zig`'s assertion — **runtime, against the dispatcher table**

**Decision:** the current `comptime assert(App.sidecar_enabled)` asserts
an implementation detail (sidecar code is linked) that becomes
universally true after consolidation. Replace with a runtime assertion
expressing the test's actual requirement: the operations under test
are routed to a sidecar runtime per the codegen output.

**Shape:**

```zig
fn assert_runtime(op: Operation, expected: Runtime) void {
    const entry = generated.dispatchers[@intFromEnum(op)];
    assert(entry.runtime == expected);
}

// At sim setup:
assert_runtime(.list_products, .sidecar);
```

Mirror in `sim.zig` for native-runtime tests:
`assert_runtime(.list_products, .native);`. Express what the test
requires; don't restate build-time facts.

## Update log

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
