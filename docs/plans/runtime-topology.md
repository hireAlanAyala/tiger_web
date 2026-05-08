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
| 2 — drop `-Dsidecar`, comptime per-op dispatch | **TB-1:1 mechanism, arch divergence** | Mechanism (comptime switch with `inline else`) matches TB exactly per `state_machine.zig:2473-2519`. Architectural choice (one binary hosting both runtimes vs TB's separate binaries) diverges; justified by polyglot value prop and framework category. See divergence section below. |
| 3 — brand merge, one binary with subcommands | **TB-1:1** | Mirrors `tigerbeetle format/start/version/recover` pattern. Eliminates the second user-facing binary. |
| 4 — gates green + migration | **TB-shape (process)** | All four CI gates is our adoption of TB's `ci -- smoke` discipline. Migration cleanup has no TB-specific shape. |

## Documented divergences from TB

Listed in detail because TB-discipline says burden of proof is on the
divergence, and these need explicit justification when audited later.

### Phase 2: one binary, both runtimes always linked (architectural)

**What we're doing:** drop the `-Dsidecar=true|false` comptime split.
Both native handler code and sidecar IPC code always compile into one
`tiger-web` binary. Per-operation routing comes from the codegen
manifest (Phase 1b) and is consulted via comptime switch.

**What TB would do:** compile separate binaries per configuration. TB's
state-machine variant uses `-Dvopr-state-machine=accounting|testing`
at build time; the variant is a comptime parameter that monomorphizes
the whole codebase. Multiple binaries (`tigerbeetle`, `vopr`,
`vortex`, `fuzz`) ship from the same source.

**Why we diverge:**

1. **TB doesn't have polyglot user code.** Their state-machine variant
   is a dev/test distinction (accounting for prod, testing for fuzz).
   Both modes never coexist in one deployment. *Our* polyglot mix —
   native Zig hot routes + TS sidecar everywhere else, in the same
   `tiger-web` process — *is the framework's value prop*. That can't
   be solved by separate binaries; both runtimes must coexist in the
   same process.
2. **Framework category, not database category.** Frameworks (Next.js,
   Rails, Phoenix, Cloudflare Workers, Deno Deploy) ship one CLI per
   project. Web devs are not primed to install one of N variant
   binaries based on deployment topology. The user-facing convention
   for our category is one binary; ours follows.

**Burden of proof:** met. Two independent justifications (polyglot
value prop, framework category convention).

### Mechanism: comptime switch with `inline else` (TB-1:1)

The dispatch *implementation* matches TB exactly. Per
`feedback_tb_uses_comptime_switch_not_vtable_for_dispatch`, TB's
hot-path operation dispatch is `switch (op) { inline else => |
comptime_op| ... }` — comptime-monomorphized per arm, no vtables, no
function pointers. Verified at
`tigerbeetle/src/state_machine.zig:2473-2519`.

We adopt the same pattern. Our `src/generated/handlers.generated.zig`
already uses `switch (msg.operation) { inline else => |comptime_op|
... }` at line 91, 108, 133. Phase 2 extends each `inline else` arm
with a comptime branch on the operation's runtime:

```zig
return switch (msg.operation) {
    inline else => |comptime_op| {
        if (comptime runtime_for_op(comptime_op) == .native) {
            const H = HandlerModuleType(comptime_op);
            return H.handle(ctx, db);
        } else {
            return sidecar_dispatch(ctx, comptime_op);
        }
    },
};
```

The `if (comptime ...)` makes the runtime branch a compile-time
decision. The compiler eliminates the unused arm per operation —
operations with `runtime = .native` emit only the native call;
operations with `runtime = .sidecar` emit only the sidecar dispatch.
**Zero runtime indirection, zero dispatch overhead.**

**Initial Phase 2 sketch reverted:** an earlier draft proposed a
`Dispatcher` struct with vtable (function pointers, modeled on
`time.zig`). Explorer audit caught that TB reserves vtables for
infrastructure abstractions (time, multiversion); operation dispatch
is comptime switch. Updated to pure comptime switch — simpler, faster
(zero indirection), and TB-1:1 on the mechanism.

The `src/dispatch_indirection_benchmark.zig` microbench remains
useful as a cost ceiling (we know runtime indirection costs ~0.5 ns)
but the actual implementation has zero such cost.

### No other divergences

Phases 0a, 0b, 3 implement TB patterns verbatim. Phases 1a, 1b
address problems TB doesn't have (different problem, no analog to
converge or diverge from). Phase 4 is process discipline that's
already TB-shape (four CI gates). Phase 2's mechanism (comptime
switch) is TB-1:1; only the architectural commitment (one binary
hosting both runtimes) is the divergence, and it's justified by
framework category.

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

### Phase 2 — drop `-Dsidecar` split, comptime per-op dispatch [arch divergence; mechanism TB-1:1] (~1.5 days)

**Goal:** consolidate compile-time variants into one binary; per-
request dispatch is comptime-resolved per (operation, runtime) pair
via `inline else` in the existing `dispatch_*` switches.

**Mechanism (TB-1:1):**

The dispatch implementation matches TB's
`state_machine.zig:2473-2519` pattern verbatim. Our existing
`src/generated/handlers.generated.zig` already uses
`switch (op) { inline else => |comptime_op| ... }` (lines 91, 108,
133). Phase 2 extends each `inline else` arm with a comptime
runtime branch:

```zig
inline else => |comptime_op| {
    if (comptime runtime_for_op(comptime_op) == .native) {
        const H = HandlerModuleType(comptime_op);
        return H.handle(ctx, db);
    } else {
        return sidecar_dispatch(ctx, comptime_op);
    }
}
```

Codegen emits `runtime_for_op(comptime_op) Runtime` as a comptime
function (or inlines the runtime tag directly into the switch arms).
The compiler eliminates the unused branch per operation —
operations with `runtime = .native` emit only the native call,
operations with `runtime = .sidecar` emit only the sidecar dispatch.
Zero runtime indirection.

No `Dispatcher` vtable, no function-pointer table, no per-init table
construction. Pure comptime, matching TB's hot-path discipline.

**Concrete work:**

- Remove `-Dsidecar=true|false` user-facing build option from
  `build.zig` (and from `build_options_for` parameter list)
- `App.HandlersForType()` simplifies — no longer comptime-selected;
  always returns the native-handlers type. The dispatch functions
  handle the runtime branch comptime per arm.
- `App.sidecar_enabled` removed; replaced with a comptime-derived
  `App.has_sidecar_handlers` (true if any operation has
  `runtime = .sidecar` per the manifest)
- Codegen: extend `handlers.generated.zig` to emit
  `runtime_for_op(comptime_op) Runtime` as a comptime function
  (sourced from the manifest)
- `dispatch_prefetch` / `dispatch_execute` / `dispatch_render` extend
  with the comptime runtime branch shown above
- `sidecar_dispatch(ctx, comptime_op)` is the existing SHM dispatch
  path, called directly from the comptime-branch arm
- Server's `wire_sidecar` becomes conditional on
  `App.has_sidecar_handlers` — pure-native deployments don't spawn
- `pipeline_slots_max` stays comptime constant = 4 (per Phase 1a
  decision; re-measure post-Phase-2)
- `sim_sidecar.zig` comptime assertion changes from
  `App.sidecar_enabled` to `App.has_sidecar_handlers`

**Done when:** all four CI gates green; `tiger-web` binary supports
native-only, sidecar-only, and mixed deployments without rebuild;
zero dispatch indirection (compiler inlines per-op).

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

Audit-corrected substep order (2026-05-08): the previous 5-substep
plan separated "extend dispatch arms" (substep 2) from "drop
-Dsidecar" (substep 3). That ordering creates an unbuildable
intermediate state for any manifest with `runtime=.sidecar` entries:
substep 2's new sidecar arms reference `sidecar_dispatch`, which
calls into `ShmDispatch`/`SidecarBus` — types that are `void` when
`-Dsidecar=false`. Compile fails. The substeps are now coupled
honestly into 4 commits.

**Substep 1 — codegen emits `runtime_for_op`** (~1 hr)
- Extend the scanner's manifest-to-Zig codegen to write
  `runtime_for_op(comptime op: Operation) Runtime` with one
  `.X => .native|.sidecar` arm per operation. Free function in
  `handlers.generated.zig` (matches TB's
  `state_machine.zig:709 from_operation` shape; no `EnumArray` since
  TB uses plain comptime functions for enum-keyed comptime data
  derivation, not `EnumArray` for static lookup).
- Sourced from `LanguageAdapter.runtime` per annotation, validated by
  the cross-handler-runtime check from Phase 1b.
- No consumers yet — function exists, unused. Zig drops unused pub
  fns silently; tidy.zig has no dead-code lint that fires.
- Gates: all four green (no behavior change).

**Substep 2 — drop `-Dsidecar`, extend dispatch arms (coupled)** (~3-4 hrs)
- Single atomic commit because the changes are coupled: extending
  dispatch arms with sidecar code requires `ShmDispatch`/`SidecarBus`
  to be non-void, which only happens when `-Dsidecar` is dropped.
- Drop `sidecar`, `sidecar-count`, `pipeline-slots`,
  `skip_native_routes` user-facing options from `build.zig`.
- `pipeline_slots_max = 4` becomes constant in
  `framework/constants.zig`. **Comment style: terse `///` per TB
  precedent at `tigerbeetle/src/constants.zig:23-28`** — single
  line declarative; rationale + re-measurement trigger lives in
  `todo.md`, not the constant comment.
- `App.HandlersForType` simplifies — always returns native handlers
  type. `SidecarBus`, `ShmBus`, `ShmDispatch` always non-void.
- `App.sidecar_enabled` removed; replaced with comptime-derived
  `App.has_sidecar_handlers` (true if any operation has
  `runtime = .sidecar` per the manifest).
- Codegen extension lands: `dispatch_prefetch` / `dispatch_execute`
  / `dispatch_render` in `handlers.generated.zig` extend each
  `inline else` arm with a comptime runtime branch following
  TB's pattern verified at `state_machine.zig:967`:
  ```zig
  inline else => |comptime_op| {
      if (comptime runtime_for_op(comptime_op) == .native) {
          const H = HandlerModuleType(comptime_op);
          return H.handle(ctx, db);
      } else {
          comptime assert(runtime_for_op(comptime_op) == .sidecar);
          return sidecar_dispatch(ctx, comptime_op);
      }
  }
  ```
  The negative-arm comptime assert matches TB's style at
  `state_machine.zig:973`.
- Gates: all four green. The committed `src/generated/manifest.json`
  is all-native; sidecar arms compile but are dead-stripped per-op.

**Substep 3 — conditional sidecar spawn** (~1 hr)
- `src/framework/server.zig`'s `wire_sidecar`: only spawn if
  `App.has_sidecar_handlers` (comptime check). Pure-native
  deployments don't spawn.
- `src/main.zig`'s startup logic same.
- Gates: all four green.

**Substep 4 — sim adaptations + cleanup** (~half day)
- `sim_sidecar.zig`: replace `comptime assert(App.sidecar_enabled)`
  with the runtime check
  `assert_runtime(op, .sidecar)` per resolved-Q4 — expresses test
  intent (the op this test exercises must be sidecar-routed) rather
  than build-flag fact. `assert_runtime` is a small helper that
  consults `runtime_for_op` and asserts equality.
- `sim.zig` builds against `src/generated/manifest.json` which has
  `runtime = .native` for all ops; comptime branch eliminates to
  current behavior. No test changes needed there.
- Remove dead `if (App.sidecar_enabled)` branches across the
  codebase.
- Update CLAUDE.md: native vs sidecar dichotomy removed; replaced
  with per-operation runtime routing.
- Gates: all four green.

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
