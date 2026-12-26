# Tiger Web

Ecommerce HTTP server built in Zig, following TigerBeetle conventions.

**Philosophy:** Build the foundation correctly, then ship confidently. Every layer trusts the one below it because every layer was built to be trusted. Infrastructure isn't overhead — it's the product. Assertions, comptime checks, and round-trip tests are guarantees that compound. Cut corners in the foundation and every layer above inherits the doubt.

When faced with decisions always take the most correct approach never the simplest approach. We are shooting for safety and reliability.

**Porting from TigerBeetle — cp first, trim second.** When adopting any TB primitive or module (trace, time, bench, constants, checksum, scripts), the default is: `cp` the TB file in its entirety, then each deletion or change from the original is a conscious decision that has to be justified. Do **not** write a new version "in the style of" TB's and later realign — that's the anti-pattern this rule exists to prevent.

The cost of writing fresh isn't visible at port time. It shows up later, quietly: TB makes specific decisions we don't recognize as load-bearing, we skip them, then pay for the loss months later when the missing decision would have helped. Concrete example: `framework/bench.zig` was written "in the style of" `src/testing/bench.zig` and swapped `TimeOS` + `stdx.Duration` for raw `std.time.Timer`. TB's choice presumably encoded something (monotonic-clock handling, determinism, type-safety invariant) — we don't currently feel the loss, but we also never paid the cost of understanding it. Writing fresh means we accumulate silent drift.

The discipline:

- Start from TB's file in its entirety
- Every deletion requires a named justification falling into one of three buckets:
  - **Principled** — TB's answer doesn't fit our domain (e.g., VSR client loop → HTTP client loop)
  - **Flaw fix** — TB has a known weakness we can cheaply improve (e.g., adding `assert_budget` where TB prints without enforcement)
  - **Tracked follow-up** — temporary state with a known end condition
- Every deletion that *can't* be justified reverts to TB's code
- Every surgical addition (new function, new field) gets a comment explaining why it's ours and not TB's

The "80% survival" heuristic is a *signal* that trimming is heavy, not a license to write fresh. If trimming would drop more than 80%, that's usually a sign the port is going in the wrong direction — TB's file is shaped for a concern that doesn't apply — and a fresh file is legitimate. But the default is still to start from the cp and ask "what exactly are we keeping vs trimming" before reaching for a fresh buffer.

From-scratch ports accumulate subtle deviations (wrong field order, missing self-tracing, hardcoded values instead of constants, private vs pub). Each deviation is small, but they compound. Surgical edits on the real file produce an auditable diff where every change from TB's original is intentional and documented. Reference repo: `/home/walker/Documents/personal/tigerbeetle`

## Working Habits — Lessons From Past Mistakes

Rules distilled from concrete incidents. Each one cost hours or a commit to revert. Re-read before starting work in the relevant domain.

- **Never rewrite constant tables from memory — generate, then self-test.** Hand-typed CRC/lookup tables get corrupted byte-by-byte and the bug surfaces at runtime under real traffic. Compute the table in code at init and assert a known-good checksum of it, or `comptime`-generate and assert against a fixture. A self-test on the table is non-negotiable.

- **Prebuilt artifacts drift — CI must rebuild from source.** If the repo ships a compiled artifact (native addons, WASM, codegen output) and its source can change, rebuild it every CI run. A stale addon that silently drops responses (→ 503) hides until production load. An integration test that exercises the artifact is the backstop.

- **Bisect before rearchitecting a performance regression.** When throughput drops, `git bisect` or `git log -p` the suspect subsystem and find the commit that regressed it — *before* designing a new mechanism. A regression from a 4-line tick-loop edit is not a reason to add io_uring FUTEX_WAIT. The simplest explanation is almost always a recent unrelated change.

- **For new platforms, diagnose comprehensively in one commit — not iteratively.** Do not push single-flag diagnostic commits (`errno`, `--log-debug`, `O_RDWR` vs `O_RDONLY`) one at a time against CI. In one commit collect: errno at every syscall, environment dump, flag matrix, strace-equivalent, and the timeline of events. One-by-one guessing on CI wastes the feedback loop and pollutes history with 10 diagnostic commits that all get reverted.

- **Don't delete plan files without checking every phase.** "Phase 1 done" ≠ "plan done." Before `rm docs/plans/*.md`, grep for `- [ ]` or Phase markers in the file. Deferred phases are work — deleting the plan loses the roadmap. If a phase was intentionally dropped, move it to `todo.md` with justification.

- **Audit in one deep pass, not in rounds.** If doing a TB/safety audit, produce the full checklist up front — TB's six principles, assertion anatomy, bounded loops, pair assertions, boundary vs inner trust, mark coverage. Walk every file once against the full criteria. Commit messages like "second audit", "deeper audit", "final audit", "remaining audit items" indicate the first pass had no structure — and each round re-reads the same code.

- **Don't ship known-throwaway code.** If a commit message contains "to be replaced by" or "placeholder until", don't commit it — wait for the real implementation in the same session. Shell scripts, Dockerfiles, or CLIs shipped knowing they'll be deleted in hours are pure churn and confuse history.

- **Check memory/ before acting in a domain with prior guidance.** The `memory/` directory holds lessons from previous sessions. If you're about to delete plans, write a CRC table, diagnose CI, or trigger anything in `memory/MEMORY.md`, re-read the relevant entry first. Repeating a mistake that's already documented is worse than making a new one.

- **Re-read TIGER_STYLE before starting any TB-port phase.** `/home/walker/Documents/personal/tigerbeetle/docs/TIGER_STYLE.md` — end-to-end, ~20 minutes. The single cheapest upstream intervention that reduces the land-then-retrofit round count. The benchmark-tracking plan's Phase C first pass missed multiple TIGER_STYLE rules (written "in the style of" the template, guessed budgets, positive-only pair-assertions) that were all explicit in the doc — details had just faded between phase 0 and phase C. Sections that bite most often: the golden rule of assertions (positive AND negative space), units-last naming (no abbreviations), 70-line function limit, zero technical debt, back-of-the-envelope sketches for budgets. Treat the re-read as a phase prerequisite in the same category as preflight inspection of the TB file being ported.

- **When adding a new fuzzer, register it in CFO too.** Wiring `foo_fuzz.zig` into `src/fuzz_tests.zig` is half the job — the fuzzer also needs an entry in `src/scripts/cfo.zig`'s `Fuzzer` enum and weights table, or it gets zero continuous-fuzzing coverage and rides on smoke-seed luck alone. CFO calls `tiger-fuzz {tag_name}`, so enum tags must match `fuzz_tests.zig` Fuzzers exactly. The 2026-04-30 audit found four boundary fuzzers (`message_bus`, `worker_dispatch`, `codec`, `render`) registered in `fuzz_tests.zig` but missing from CFO entirely, plus a stale `sidecar` entry that referenced a non-existent fuzzer (silently failing every CFO dispatch attempt for an unknown duration). The TB-shape testing-layer model — smoke for sanity, CFO for swarm coverage, VOPR/sim for correctness — only works when each layer is actually running. Verify `cfo.zig`'s roster matches `fuzz_tests.zig` whenever you touch either.

## Design Principles (from TigerBeetle)

TB's design goals, in order: **Safety > Performance > Developer Experience.**

These six principles are the decision framework for every design
choice. When evaluating options, check all six. If an option violates
any principle, it needs a strong justification or it's rejected.

| Principle | TB's words | What it means in practice |
|---|---|---|
| **Safety** | "It is far better to stop operating than to continue operating in an incorrect state." | Crash, don't corrupt. Assertions over error handling. The system must be provably correct, not hopefully correct. |
| **Determinism** | "Same input, same output, same physical path. Supercharges randomized testing." | Any test failure reproducible by seed. No timing-dependent behavior. No kernel-managed non-determinism in the hot path. If sim tests can't exercise it deterministically, redesign it. |
| **Boundedness** | "Put a limit on everything. All loops, all queues must have fixed upper bounds." | Static allocation. Comptime-known sizes. No unbounded waits, no unbounded queues, no dependencies on external timing. If it doesn't have a limit, it's a bug. |
| **Fuzzable** | "Assertions are a force multiplier for discovering bugs by fuzzing." | Every code path reachable by PRNG-driven tests. If adding an option doubles the state space for marginal gain, reject it. Fewer paths tested thoroughly beats more paths tested shallowly. |
| **Right primitive** | "Zero technical debt. Simplicity is the hardest revision." | Use the actual primitive, not an abstraction over it. Don't wrap futex in eventfd. Don't wrap `extern struct` in self-describing wire format. Don't send a network request for data you already have. The simplest correct implementation is usually the primitive itself. |
| **Explicit** | "Be explicit. Minimize dependence on the compiler to do the right thing for you. Always motivate, always say why." | Typed layouts over dynamic discovery. Known schemas encoded in structs, not rediscovered at runtime. Code should state what it does — `futex_wake(&addr)` not an abstraction that hides the mechanism. |

### Applying the principles

When choosing between options:
1. Check each option against all six principles
2. If an option fails one, document why and what it costs
3. If two options both pass, prefer the one with fewer moving parts
4. Never trade safety or determinism for performance — TB's priority order is explicit
5. "The best time to solve performance is in the design phase" — design for performance by choosing the right primitive, not by optimizing the wrong one

## Quick Reference

```bash
sh zig/download.sh          # one-time: download Zig 0.14.1
npm ci                      # one-time: install TS dependencies (exact, from the committed lockfile)

# --- Sidecar development (TypeScript handlers) ---
cd examples/ecommerce-ts && npm ci  # one-time: install example dependencies
npm run build               # tiger-web build: scan, generate dispatch, compile the project's server
npm run dev                 # tiger-web dev: server + sidecar + watch + reload

# --- The CLI (what a user is handed; in this repository it is zig-out/dist/tiger-web) ---
./zig/zig build cli                                    # build it, nothing run
./zig/zig build cli-run -- new --ts /path/to/project   # build it and run it: scaffold a project

# --- Runtime commands (tiger-web binary) ---
#
# start — run the server
./zig/zig build run -- start                                # default port 3000
./zig/zig build run -- start --log-debug                    # enable debug log output
./zig/zig build run -- start --trace --trace-max=50mb       # startup tracing (bounded)
#
# trace — attach to a running server, capture a Chrome Tracing file
./zig/zig build run -- trace --max=50mb :3000               # toggle tracing via admin socket
#
# failures — read the failure record beside a database (only reads);
# --calls lists the call records too (dev keeps them), --call=<n> picks
# one CALL of a reference for --raw
./zig/zig build run -- failures tiger_web.db                # every failure, newest first
./zig/zig build run -- failures tiger_web.db 3f9a0c51       # its records in full, by its reference
./zig/zig build run -- failures --calls tiger_web.db
./zig/zig build run -- failures --export=bug.failures tiger_web.db 3f9a0c51  # a reference's records, a file of their own
./zig/zig build run -- failures --export=bug.json tiger_web.db 3f9a0c51  # one CALL as text (--call=<n> when several)
#
# replay — a record's CALLs given to the project's handlers as they are
# now, from the project's directory, through the CLI (which gives the
# SDK's command as --handlers); compared byte for byte with the recorded
# answers. Exit 0 same, 1 different, 2 refused. Debugger:
# NODE_OPTIONS=--inspect-brk tiger-web replay ...
# --all: every record that can be replayed, each CALL in a fresh
# process, handlers' output held back: the determinism check at the end
# of a test run or a dev session (exit 2 when nothing was replayed)
tiger-web replay tiger_web.db 3f9a0c51
tiger-web replay --call=2 tiger_web.db 3f9a0c51
tiger-web replay bug.failures
tiger-web replay --all tiger_web.db
tiger-web replay bug.json          # a CALL as text, edited or not: its answer decoded, compared with the one it
                                   # carries (0 same, 1 different); with none, 0 answered, 1 threw; 2 refused
tiger-web replay cases/            # every *.json in a folder, by name, each in a process of its own:
                                   # 0 all same, 1 one differs, 2 a text refused or none has an answer

# --- Development commands (zig build targets) ---
#
# test — prove the code is correct
./zig/zig build unit-test    # unit tests (message, state_machine, http, marks, codec)
./zig/zig build test-project # scaffold a project with the CLI, compile its server, run it end to end
./zig/zig build test-client  # the browser engine: its arrival model, then headless Chromium, then headless Firefox, then built pages in parse5
./zig/zig build test-rust    # the Rust SDK on the pinned toolchain: cargo fmt --check, clippy -D warnings, cargo test,
                             # cargo doc -D warnings (offline, locked); refuses another rustc.
                             # Once: (cd packages/rust && rustup toolchain install)
node packages/client/test/browser_test.js --browser=webkit  # the same checks in WebKitGTK (MiniBrowser under a headless sway; not a gate)
node packages/client/test/deployment_measure.js  # a live page through caddy, and seven tabs: measured, not a gate
node packages/client/test/model_test.js 12345 3000  # the arrival model from a seed, 3000 runs
node packages/client/test/pages_test.js zig-out/bin/tiger-fuzz 12345  # the pages test from a seed (after zig build)
./zig/zig build check -Dproject=examples/ecommerce-ts/tigerweb/project.generated.zig  # the server for another project
./zig/zig build test         # simulation tests (27 full-stack scenarios + PRNG fuzz, seeded)
./zig/zig build fuzz -- state_machine              # random seed
./zig/zig build fuzz -- state_machine 12345        # specific seed
./zig/zig build fuzz -- --events-max=1000 state_machine  # with options
./zig/zig build fuzz -- smoke                      # all fuzzers in both fuzz binaries, small event counts
#
# scan — validate handler annotations against the database schema
./zig/zig build scan -- examples/ecommerce-ts/handlers/  # validate annotations
#
# reference — the guide's reference pages, written from the code, and the
# check of the hand-written pages against it
./zig/zig build reference    # docs/guide/reference-cli.md (the argument structs and their help)
                             # and reference-limits.md (framework/limits.zig); ci -- scan
                             # fails when either is stale
./zig/zig build docs-check   # every flag, build error and limit (number with its unit) that
                             # docs/guide and site/docs name exists; run by tidy
python3 site/build.py        # the whole of site/out (kissly.dev) from its sources; needs
                             # site/requirements.txt; not committed, site.yml builds and deploys it
#
# gates — every gate a commit must pass; records the tree when all pass.
# The pre-commit hook refuses a commit whose files are not that tree
# (install: see the top of src/scripts/gates.sh). --docs: tidy only,
# accepted for a commit of Markdown files only. Either mode first
# refuses a changed file over tidy's 256 KiB blob limit. A failing
# gate's output is kept in .git/tiger-gates/failures/, and the run stops
# there (--keep-going runs the rest). Clones on one machine share a
# queue: three full runs at once. The gates: ci -- smoke (fmt,
# check of both projects, tidy with docs-check, scripts --help), ci -- scan (canonical
# scan + freshness of generated/, of the build errors' page, of the reference pages and
# of packages/vectors/ with the Rust SDK's protocol_generated.rs),
# example (the TypeScript example's production build and the freshness of
# its tigerweb/, as CI's clients job; needs `npm ci` in examples/ecommerce-ts
# and says so), unit-test, bench, ledger, test, test-sidecar, fuzz -- smoke,
# test-adapter, test-rust, test-integration, test-project, test-client. What CI runs
# beyond them (npm ci, the native addon, the seeded fuzz run): the top of
# gates.sh.
bash src/scripts/gates.sh
bash src/scripts/gates.sh --keep-going
bash src/scripts/gates.sh --docs
#
# ledger — every write of a fixed size over 4096 bytes in the example's
# production server, against src/write_ledger.txt, where each has a
# reason. -Dledger-update writes the list again and keeps the reasons of
# the lines that did not change (docs/internal/decision-bounded-work.md)
./zig/zig build ledger
./zig/zig build ledger -Dledger-update
#
# compare — the throughput of the working tree against the last commit
# measured (docs/internal/throughput-log.md), on a quiet machine: under
# 0.93 fails, and no verdict when the base differs from itself by over
# 3%. Before pushing a change to a request's path
./zig/zig build scripts -- compare
./zig/zig build scripts -- compare --base=main
#
# bench — measure how fast the internals are (per-operation ns/µs, budget assertions)
./zig/zig build bench           # all tiers: primitive (5 files) + pipeline (state_machine)
```

(SLA-tier HTTP throughput benchmarking and `perf`-based profiling are
being rebuilt under `docs/plans/benchmark-tracking.md` — Quick
Reference entries return once phase D lands `tiger-web benchmark`.)

**Benchmarking safety:** Always verify zero orphaned processes before
AND after each benchmark run. `npx tsx` spawns process trees that
survive `pkill` (a sidecar is started as `node --import tsx` itself). Use: `ps aux | grep -E "tiger-web|call_runtime" | grep -v grep | wc -l`
and kill by PID if non-zero. Orphaned processes inflate throughput
measurements by up to 8×. The supervisor uses process groups
(`pgid=0`) to kill entire trees on shutdown.

## Documentation Structure

Three directories, two audiences:

| Directory | Audience | What goes here | Lifespan |
|---|---|---|---|
| `docs/internal/` | Framework developers | Architecture, decisions, findings, checklists, TB patterns. Everything needed to understand, maintain, and improve the framework itself. Decisions prefixed with `decision-`. | Permanent |
| `docs/guide/` | Framework users | How to build apps on the framework. Recipes, patterns, tutorials. Written from the user's perspective, not the implementor's. | Permanent |
| `docs/plans/` | Framework developers | What we're going to build. Checklists, design proposals, roadmap. **Deleted after implementation.** | Temporary |

**Rule:** If you learned it or decided it, put it in `internal/`. If it teaches a user how to do something, put it in `guide/`. If it's work to be done, put it in `plans/`. Plans are disposable. Knowledge is not.

**Before adding a rule to the build, a command or a tool**, read
`docs/internal/decision-build-rules.md`: the build owns what crosses a
line between two languages, a language's own tools own the rest, and
each rule goes in the file of its group (universal, language, database,
browser).

**Correctness tools are built for the framework, then given to its
users** (owner, 2026-12-25). When a tool of ours finds bugs, say in
`docs/internal/decision-correctness-tools.md` how an application gets
it, or why it does not.

## Architecture

Single-threaded event loop on TigerBeetle's IO (io_uring on Linux, kqueue on macOS). No allocations after startup. Request pipeline with prefetch/execute split:

```
http.zig → codec.zig → message.zig → state_machine.zig → storage
(parse HTTP)  (route + JSON → typed)  (types)  (prefetch + execute)  (SQLite or in-memory)
                                                     ↓
                                                render.zig
                                          (HTML page or SSE fragments)
```

With `--sidecar`, the TypeScript sidecar handles routing/handle/render
and the framework owns the prefetch+commit+WAL phases. Data plane is
shared memory (SHM) with busy-poll signalling; the Unix socket is the
control plane for the READY handshake + lifecycle detection only.
Per-slot pipeline state machine drives both transports through
`framework/server.zig`'s `commit_dispatch`:

```
1-RT (handler has native route+prefetch via the manifest):
  HTTP → server.commit_route + commit_prefetch + send combined CALL
       → slot.stage = .handle_pending → sidecar runs handle+render
       → RESULT → .execute_writes (server applies SQL+WAL) → .render
       → HTML → response

2-RT (no native route — sidecar owns route):
  HTTP → send route_prefetch CALL → slot.stage = .route_prefetch_pending
       → sidecar declares queries → .execute_route_prefetch (server runs SQL)
       → send handle_render CALL → .handle_pending
       → ... same tail as 1-RT
```

Native commit handles storage, auth, WAL. Sidecar provides HTML.

**Slot/channel pools (substep 2.4-C).** Two independent fixed-size pools
back the dispatcher:

- `pipeline_slots: []PipelineSlot` — request state machines,
  `pipeline_slots_max` of them in a slice allocated once at startup
  (a slot is about 1 KB and is written whole when it is let go; the
  message, the declarations and the handle answer, about 400 KB, are
  its `Memory`, its own for the server's life and never written whole:
  `docs/internal/decision-slot-buffers.md`). `acquire_idle_slot`
  picks the first `.idle` slot; release is implicit when
  `pipeline_reset` sets the slot back to `.idle`. A slot runs one of
  four kinds (`PipelineSlot.kind`): a request (it has a connection),
  an operation a worker's run submitted (`.submitted`: the operation
  it named or its failure operation, for the dispatch in
  `sidecar.worker_completes_op`), a cron's run
  (`cron_index`; one at a time, `cron.Schedule.running`), or a
  stream's re-render (`stream`, its connection the stream's; one at a
  time); only a request has a client to answer. A slot holds its
  operation's time (`now_ms`), the server's clock when the slot was
  taken: every CALL, handler phase and log entry of the operation uses
  it (`docs/internal/decision-operation-time.md`). A request's slot
  also holds who is asking (`identity`: the visitor and user of the
  `__Host-tiger_id` cookie), resolved once per request onto its connection
  and kept across a wait for the mutation turn; every CALL carries
  both after the time, and a handle's sign-in or sign-out is set in
  the cookie after the commit; a revoke is written in its transaction
  and told to the revocations' cache and the streams after it
  (`docs/internal/decision-sessions.md`). Every slot takes, with its
  reference, its operation's random seed (`random`: the HMAC of the
  reference under the server's secret key), carried by every CALL
  after the user; the handlers' `random` draws from it by name
  (`docs/internal/decision-handler-random.md`).
  A request's slot also holds its order of dispatch (`dispatch`: the
  page and order its `Kissly-Request` header states, copied from its
  connection), carried by every CALL after the seed and given to the
  handlers as `ctx.dispatch`; none for a submitted operation, a cron's
  run and a stream's re-render (protocol 20).
- `sidecar_channels: [sidecar_count]SidecarChannel` — per-Unix-socket
  transport state, one channel per sidecar process the supervisor
  spawned. Each carries a `ready` flag (READY-handshake state),
  the `process` id that sidecar gave in READY, and the fingerprint of
  its code it gave there (`handlers_fingerprint`, protocol 14), copied
  into the failure record of each CALL it answers; a request process
  whose fingerprint differs from the one that refused a held failure
  operation releases it (`Workers.held_release`). The build's digest
  READY states (`build_digest`, protocol 15) is compared with the
  server's own and not kept. READY also states the process's role
  (protocol 16): `requests`, or `worker`, a process that runs one
  worker's run at a time and no requests. A CALL, of a request
  or of a worker, names the one process it is for in its slot header;
  a process runs no other. The server decides what happens to work
  whose process ended (`decision-worker-architecture.md`).
  Occupancy is derived by scanning `pipeline_slots` for matching
  `slot.channel` pointers — no parallel busy bitset.

**One mutation at a time.** `Server.mutation_turn` names the slot whose
mutation is between reading its rows and committing its writes; a
second mutation waits (a connection in `mutation_waiting`, or its slot
in `.execute_route_prefetch`). Reads take no turn. Without it two
requests in flight overwrite each other's writes. See
`docs/internal/decision-mutation-turn.md`.

**Live updates.** A read whose route has `// live` is a live page. A
GET to it by the page's engine with `Kissly-Stream`, over HTTP/1.1, is a
stream: it takes a place before
any handler runs (64 in all, 4 for one visitor, `Server.live`,
`server_streams.zig`) or is refused with `retry: N`, its answer is the
page as the first event of a chunked response, and its connection stays
open (`.streaming`). The storage keeps, per table, the commit that last
wrote it (`Commits`), and each statement's read and write sets from
SQLite's authorizer; a stream keeps the tables its last render read. A
stream that read a table written since is due, and `live.zig` picks
which is rendered again: one at a time, 500 ms apart for a stream,
round robin, after submitted operations and crons. Its request, kept in the
receive buffer, runs through the pipeline again as a `.stream` slot; an
unchanged page is not sent. Streams end after about ten minutes, when
their client goes, when their visitor's session changes and when
their user is revoked, each with the terminating chunk (`.ending`, held
200 ms, then cut), and the engine opens them again. See
`docs/internal/decision-live-updates.md`.

`try_dispatch` forks by per-op kind (`switch (runtime_for_op(op))`):

- `.native` → `dispatch_native(conn)` acquires only a slot; channel
  stays null.
- `.sidecar` → `dispatch_sidecar(conn)` acquires a slot **and** a
  ready channel, stores the channel on `slot.channel`. On channel
  close (`sidecar_on_close`), slots whose `slot.channel` matches the
  closing channel get cancelled.

The build flag `-Dsidecar` is gone. `App.wire_shm_machinery` is
`true` in every binary because the manifest declares sidecar-runtime
ops (workers) everywhere. Whether a sidecar is actually paired is a
**runtime** fact: `Server.sidecar_bus_wired`, set when `main.zig`
calls `wire_sidecar` (gated on user-passed `--sidecar`). Tick-side
SHM operations short-circuit on `!sidecar_bus_wired`, so pure
`tiger-web start` runs without ever opening a SHM region.

**Every project compiles its own server**
(`docs/internal/decision-project-compile.md`; for users,
`docs/guide/build-dev-deploy.md`). What a running server keeps:

- The write-ahead log is `<db>.wal`, beside its database. A database
  that is not a file is refused.
- One row of the server's own in the database (table `tiger_web_log`):
  the lineage the database shares with its log, and the marker, the
  last log entry that dispatched a worker, or committed the operation
  a worker's run submitted (entry kinds 1 and 4), and whose
  transaction committed. The marker is written in worker transactions
  only. At every start the log is read against it before the server
  accepts work: a worker entry past the marker did not commit and is
  moved, with what follows it, to `<db>.wal.aside-...`; a log of
  another lineage is refused
  (`docs/internal/decision-wal-dispatch-crash.md`).
- The cutoffs of revoked sessions (table `tiger_web_revoked`: a user,
  and the time at or before which its cookies name nobody), written in
  the transaction of the handle that revokes and recorded at the end of
  its log entry (WAL format 3); the newest 256 and a floor are cached
  in memory (`revocations.zig`). A signed-in cookie also ends 30 days
  after the stamp it carries (`docs/internal/decision-sessions.md`).
  The prefix
  `tiger_web_` is reserved for the framework's tables: SQLite's
  authorizer (`authorize` in `storage.zig`, installed on every
  connection; what it refuses is `authorizer.zig`'s, which the build asks
  too) denies a handler's SQL any action on such a name, and
  ATTACH, any CREATE, ALTER or DROP, and every PRAGMA; only the framework's own
  statements (`framework_statement`) are let through. A migration has an
  authorizer of its own (`migrations.zig`); the scanner stops at SQL
  literals that name one.
- The record of its migrations, in the database
  (`tiger_web_migrations`, and `tiger_web_schema`, the tables as the
  last one left them). `schema.sql` makes a new database and
  `migrations/NNNN_name.sql` bring an older one to the same; the build
  proves the two agree, both are compiled in, and `start` applies what
  is missing, each in one transaction with its record, or refuses. It
  holds a lock on the log: one server per database. Foreign keys are
  checked on every write, and all rows at every start
  (`docs/internal/decision-database.md`).
- The failure record, `<db>.failures` (`failure_record.zig`,
  `docs/internal/decision-failure-record.md`): a ring of fixed slots,
  the newest failures, each under the reference its page and log lines
  show. Made at its full size and, without `--failures-calls`, reserved
  on the disk at start (`fallocate`; one warning and the server runs on
  when it cannot be); sparse in development. `--failures=<N>` slots (256, at most 16,384; 0 none);
  `--failures-inputs` keeps each failure's CALL and answer;
  `--failures-calls` keeps every CALL the sidecar answered too, with its
  answer, a record per CALL (both trips of a request, under its one
  reference), written when the server is done with the CALL and nothing
  failed it (`dev` passes it, with `--failures=4096`). Every record
  says how long its CALL took, in ticks, from the CALL sent to its
  answer or the server giving up (format 4). `--failures-on-page`
  (`dev` passes it, nothing implies it; never on a server users reach)
  makes the failure page show the record: the cause, what the handler
  threw, and the `failures` and `replay` commands. A file of another
  shape is moved aside, never deleted; a path that cannot be opened
  stops the start, a full disk does not. `tiger-web failures <db>
  [<reference>] [--calls] [--call=<n>] [--raw | --export=<file>]`
  reads it; `tiger-web replay [--call=<n>] <db or file> [<reference>]`
  gives its CALLs to the handlers again and compares the answers, and
  `--all` does so for every record, each CALL in a process of its own
  (`decision-failure-record.md`, "Replay" and "Replay of every record").
- Shared memory is named by port: `/dev/shm/tiger-<port>` and
  `tiger-<port>-workers`. One pair per port; the next server on the
  port replaces it.
- The sidecars' socket, when a command is given and no `--sidecar`,
  is named by port too: `/tmp/tiger_web_sidecar_<port>.sock`.
- `start ... -- <command>` runs and supervises the sidecar, which is
  given `SHM`, `SOCK`, `TIGERWEB_ROLE` and `TIGERWEB_PROCESS` (the id
  the supervisor started it with, which it says in READY: protocol 22)
  in its environment (it refuses to start without the role, and a
  worker process without its id) and exits when its control socket
  closes.
  In a project with workers it also runs the worker processes, the same
  command with `TIGERWEB_ROLE=worker` (4 by
  default, `--workers`, 1 to 16; 2 under `dev`). `tiger-web dev` starts
  the server so too, its `.tigerweb` start hook after `--` (`sh -c`,
  which the hook's `exec` replaces: a TypeScript project's is `exec node
  --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts
  $SHM $SOCK`, no npx): only a process's parent kills it with no risk of
  a reused pid: the server pairs a process only if it started it, the
  kernel puts the connection's peer in that process's group, and the
  peer is that process itself, the server's child (contract clause P9:
  otherwise the server stops, `Server.stop`), asks a kill by its id
  alone, and the supervisor signals only the group of a child it has
  not reaped, killing the group before each reap. A request slot or a
  worker's entry whose process closed or whose kill was asked is held
  until that child is reaped (`ShmBus.process_gone`,
  `WorkerDispatch.end_lost`, both freed by `supervised_reaped`), and
  every close asks the kill; a server that supervises nothing
  quarantines such a request slot, and stops when none is left
  (`docs/internal/decision-sidecar-fault-model.md`, "Killing a sidecar:
  only its parent signals it"). A server started with `--sidecar` and
  no `--` kills nothing and pairs no worker process. A
  process that exits before it paired, unasked, is started again after
  a backoff that doubles up to 5 s. The admin socket's
  `sidecars-restart` (`dev`'s reload of a handler) has the server give
  up on every connection and the supervisor replace every process
  (`Server.Processes.sidecars_restart`, `Supervisor.restart`). The server
  has no shutdown procedure: it is killed; at SIGTERM or SIGINT it first
  kills the groups it started (`Supervisor.shutdown`).

Why one pipeline serves both runtimes, and where that leaves
TigerBeetle's shape: `docs/internal/decision-runtime-topology.md`.

### Sidecar files

| File | Role |
|---|---|
| `src/annotation_scanner.zig` | Scans annotations (`[route]`, `[prefetch]`, `[handle]`, `[render]`, `[worker]`, `[cron]`), reads the function under each annotation once (`file_scan`, `annotation_binding.zig`), checks each operation's phases (a request: route, prefetch, handle, render; a worker: `[worker]` alone, with its `// timeout` and `// failed .operation`; an operation a worker submits and that has no route: prefetch and handle; a cron: `[cron]`, prefetch and handle: `phases_check`; a cron's file and language, `cron_check`), validates status exhaustiveness + SQL read/write, reads a worker's `// timeout`, a cron's `// every` and a route's `// live` (`live_check`: a GET match and a render); that a GET only reads is `annotation_get_writes.zig`'s |
| `src/framework/sidecar_dispatch.zig` | Wire-format helpers — `HandleRenderType(body_max)` (`build_args`, `build_frame`, given an `Args`), `build_route_prefetch_frame`, `build_submitted_prefetch_frame`: each writes its CALL where it is sent, in the slot's request area of the shared memory. State machine moved to `framework/server.zig` (`PipelineSlot.sidecar` + `commit_dispatch`) in substep 2.3b. |
| `src/framework/protocol.zig` | Self-describing binary row format, frame IO, type tags, the operation's context that begins a CALL's args (its time, visitor, user, random seed and order of dispatch: `operation_context_size`, 92 bytes, protocol 20), READY (version, registry checksum, process (the id its supervisor started it with, protocol 22), the handlers' fingerprint, the build's digest and the role: `ready_frame_size`, 48 bytes, protocol 16), the session byte of a handle answer (`SessionByte`: none, sign in, sign out, revoke, revoke and sign in), the items a render's list ends the handle answer with (`ItemKind`: html, js, signals, protocol 19; append, prepend, before, after, remove, protocol 23; `items_max`, 16; `selector_max`, 256), and the limits a sidecar's answers are held to (`docs/plans/limits.md`) |
| `packages/ts/src/codegen.ts` | Reads manifest, generates handler dispatch + workerFunctions: the `phases` table imports exactly the function under each annotation, with exactly the phases of the operation's kind (`phasesRequired`, a skipped handle `handle: null`), the `statuses` of each operation's handle, every operation-keyed table with no prototype |
| `packages/ts/src/sidecar.ts` | SHM sidecar runtime for requests — the transport (SHM client, READY with role `requests`, polling), worker proxy; answers each CALL with `dispatch.ts` |
| `packages/ts/src/worker_host.ts` | A worker process (`TIGERWEB_ROLE=worker`): opens the workers' region, READY with role `worker`, runs one worker's run at a time with its `ctx.signal`, finishes it with the operation the run named, its failure with its class (protocol 26), or with nothing for a run the server stopped (`cancel = g`); a run that failed, of any class, costs the process nothing and it takes the next run; after a run the server stopped it runs nothing more and exits once the server has taken its slot back, so the next run starts in a fresh process. It reaches the region only through `worker_slot.ts`, the native addon's worker calls (take, cancelled, a query's turn and its reply, finish, finish with nothing): TypeScript has one reader, in C |
| `packages/ts/src/action.ts` | `action.<name>(id, data)`: the one action a worker's run names, checked against the build's table and `worker_result_max`, recorded and submitted when the function returns (`runWorker`, `RunScope`) |
| `packages/ts/src/dispatch.ts` | The function that turns a CALL into a RESULT (`sidecarDispatch`): 1-RT/2-RT, route, prefetch, handle, render, a submitted operation's prefetch (`submitted_prefetch`), under the run-time guard. A handle that returns no status fails (`statusRead`, `answer.ts`), and one whose status is not in the `statuses` table has its status sent alone, with no render, for the server to refuse. The live sidecar and replay both answer with it; a failure goes to the report each gives. Loads the generated module (`generatedLoad`: not found, a handler file gone, a function no longer exported) and checks the whole registry once (`registryCheck`) |
| `packages/ts/src/failure.ts` | A failure's class (protocol 26: threw, assertion, limit, call_unreadable), the first byte of a failure's data: `limitError` and `unreadableError` mark the SDK's own errors where it throws them, `assert` (assert.ts) marks its own (`assertionError`); anything else a phase or a run throws is `threw` (`failureClassOf`); `failureDataWrite` writes `[class][text]`, the text cut on a character. A failure of any class costs the process nothing |
| `packages/ts/src/fingerprint.ts` | The handlers' fingerprint the sidecar and replay state in READY: SHA-256 (first 16 bytes) of the registry and the project files its relative imports reach, the lockfiles and the SDK's own source, framed and sorted; bounded (`fingerprint_files_max`, `fingerprint_bytes_max`); `test/fingerprint_test.ts` |
| `packages/ts/src/load_failure.ts` | Why the handlers did not load, in the build's words: the developer's file and line for a syntax error, an import that finds nothing, a throw at load (`loadFailureText`); left with the server, which says it once (`startFailureSay`); `test/load_failure_test.ts` |
| `packages/ts/src/replay.ts` | Replay's side in node: a CALL frame read, the READY, the loop that answers frames from a pipe (`[len: u32 LE][frame]`, answers on `TIGER_WEB_REPLAY_FD`), a failure's whole stack printed |
| `packages/ts/src/bin/tigerweb-sidecar.ts` | Sidecar entry point — invoked by `.tigerweb` start hook, as `exec node --import tsx node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts $SHM $SOCK`: the process the server started, nothing around it (contract clause P9) |
| `packages/ts/src/bin/tigerweb-replay.ts` | Replay's entry: installs the guard, loads the project's handlers, answers the CALLs the server's `replay` sends. Run by `node --import tsx`, so `NODE_OPTIONS` reaches it |
| `packages/ts/src/prefetch_capture.ts` | What a `prefetch` declares, learned by running it (two round trips): queries matched to their names by identity; promises and anything that is not a query refused |
| `packages/ts/src/synchronous.ts` | route, prefetch, handle and render are synchronous: the checks the sidecar makes at load (`async`) and at the call (a returned promise) |
| `packages/ts/src/ambient.ts` | What a phase is not given: wrappers (`Proxy`) over the clock, randomness (`Math`, Web Crypto, `node:crypto`), `fetch` and the timers, installed before the handler modules load (`ambientInstall`), that throw in the build's words while a phase runs (`phaseRun`), from a helper or a reference taken at load too, and even when the handler catches it; sets the process to UTC; `docs/internal/decision-handler-determinism.md` |
| `packages/ts/src/assert.ts` | `assert(condition: boolean)`, with no message: a failure names its line, and fails its phase (`phaseFail`, `ambient.ts`) or its worker's run (`runFail`, `action.ts`) even when caught; marked class `assertion` (`failure.ts`); `test/assert_test.ts` |
| `packages/ts/src/rows.ts` | What a handler and a worker read rows from: a row, and `ctx.prefetched`, throw for a name they do not have (their prototype is a Proxy, which the language asks only for that); `test/rows_test.ts` |
| `packages/ts/src/serde.ts` | TS binary row reader and the one parameter and text writer (`writeParams`, `writeText16`) |
| `packages/ts/src/random.ts` | The handlers' `random` (`id`, `int`, `bytes` by name, `node:crypto` HMAC): the derivation of `handler_random.zig`, one object given each CALL's seed; passes `packages/vectors/random_vectors.json` (`test/random_test.ts`) |
| `packages/ts/src/items.ts` | What a render writes on: `page` (`pageMake`, `pageSeal`), whose `html(markup)`, `html(markup, { append | prepend | before | after: selector })`, `remove(selector)`, `run(code, values)` and `sig(values)` each push one piece onto one ordered list, sealed when the render returns (a later call throws, an empty page fails); each piece checked at its call as the server will check it: markup with no control character but tab, line feed and carriage return; js and signals as one line of JSON, `<`, U+2028, U+2029 and DEL escaped, at most `json_depth_max` deep, no lone surrogate; at most `items_max` pieces and `page_max` bytes of markup, the call that passes one throwing; a whole document the only markup of its page, never placed; a selector a string of 1 to `selector_max` bytes with no control character. `test/items_test.ts` |
| `packages/ts/src/answer.ts` | Encodes what the sidecar answers (route result, declarations, handle answer with its items) and reads the context (time, visitor, user, seed, order of dispatch) and rows of a CALL; asserts the limits the calls checked, refuses a page or answer that does not fit. Limits from the generated vectors |
| `examples/ecommerce-ts/handlers/*.ts` | Developer's annotated handler functions |

### Browser engine (`packages/client/`)

Plain JavaScript a browser runs as written; no npm dependency, no
bundler. Its design: `docs/plans/client-travel.md` and
`client-light-state.md`. The build (step 2 of that plan) generates a
project's table and embeds the single file; until then the tests use
the stand-in's.

| File | Role |
|---|---|
| `packages/client/src/engine.js` | The engine: signals and `{{ }}` from the build's markers and compiled functions (the table's shape at its top), handlers, `action.<name>(id, data)` with `Kissly-Request` and `Kissly-Build`, NoReply, live streams (instances, reopening, the back/forward cache), the failure notice's place, and each answer applied in one step as `arrival.js` decides |
| `packages/client/src/arrival.js` | The arrival rules as one pure function (`arrive`, with `opened` and `closed`): rule 1 (a replaced or closed instance's events ignored), rule 2 (what a stream drew, nothing else touches), rule 3 (an older read's answer ignored, by operation), rule 4, the order within an answer, the check of each top-level element, the sum-skip, another build |
| `packages/client/src/wire.js` | Server-sent events (bounded by `eventSizeMax`), the `kissly` event's lines, the document's answer script |
| `packages/client/src/vendor/morph.js` | Datastar 1.0.5's morph, copied (licence: `LICENSE.txt` beside it) |
| `packages/client/bundle.js` | The engine and a project's table as one classic script, deterministic; prints its size raw and gzipped |
| `packages/client/test/model_test.js` | `arrive` against a model with random interleavings from a seed (`[seed] [runs]`) |
| `packages/client/test/browser_test.js` | The engine in a headless browser (`--browser=chromium`, the default, `firefox` or `webkit`; no npm), against `test/stand_in/` (the server's answers of sections 3, 5 and 6 in node, its pages and table); fails where the browser asked for is not found. Where the browsers differ in what the design names (`differs`: resends of a request with no reply, the back/forward cache with a stream open), each one's behaviour is checked |
| `packages/client/test/chromium.js`, `firefox.js`, `webkit.js` | The launchers, one small interface (`js`, `navigate`, `back`, `type`, `preload`, `logs`, `newPage`, `close`): Chromium over the DevTools protocol, Firefox over WebDriver BiDi, WebKitGTK's MiniBrowser over its inspector's socket under a headless sway of its own. Each in a new profile, stopped and removed at `close`. A browser that does not say where it listens within 60 s (`KISSLY_BROWSER_START_MS`) is stopped and started again, 3 times in all; the failure names the binary and gives each attempt's stderr. Chrome is looked for before Chromium |
| `packages/client/test/deployment_measure.js` | A person's measurement, not a gate: a live page through caddy (defaults, `flush_interval`, `encode gzip`, `response_buffers`, HTTP/2 with its own certificate), the time from the server's write to the engine's apply; seven tabs of one profile on one live page. Findings: `docs/plans/client-travel.md`, "Open" 5 and 6 |
| `packages/client/test/pages_test.js` | The pages the client's build accepts, read by parse5 (a pinned devDependency, this test's alone): `src/client_page_fuzz.zig` (fuzzer `client_page`) writes pages as bytes, cut into literals among regular expressions, and writes out each the build accepted; the test fills every server value with one that would be an attribute in a tag and fails when an element carries it, when it is a script's text, when the tree holds a marker the build did not write, or when a marker the build wrote is text (`<tiger-fuzz> [seed]`) |

### The Rust SDK (`packages/rust/kissly/`)

The crate a Rust project's handlers are compiled with: `kissly`, version
0.0.0, not published (the CLI is to carry it into each project), edition
2024, std only, no dependency. What is here is the Rust adapter's first
five pieces: the constants, the primitives, their vectors; JSON, read
and written by the server's rules for each place it goes; the data of
the wire: values, rows, every CALL decoded, every answer encoded, routes,
items and `html!`, each limit a developer's call can pass refused at that
call; what a developer writes against: a typed context per phase, the
three `db` types, `Routed`, `Outcome`, `Submitted`, `Worker<D>`,
`Action<D>`, `Named`, a phase's `Draws`, the prelude, and the SDK's half
of the glue the build writes (`__kissly_glue`); and the loop that runs
the phases (R4b): a request process's CALLs answered from frames in
memory (`Process`: the capture and its check, the one-trip check, handle
and render, through the table the build writes, `Table`), a worker's
runs (`WorkerProcess`, its queries through `Turns`), replay's loop, each
phase inside the failure boundary. The transport that hands them frames
is R6.

Owed by the PRs after R4b, each where it lands:

- R5: the rest of the table's start checks (4.7, check 4: the registry,
  a worker's actions, the self-tests and the overflow probes) beside
  `table_check`'s (each entry's function hands over the action the table
  names, of its kind); the worker table's `registry` and each worker's
  actions from the build.
- R6: `Turns` over a worker slot (rule H's turns), and the request loop
  that hands `Process::answer` each CALL taken from a slot.
- R8b: `main` opens the descriptor `TIGER_WEB_REPLAY_FD` names and calls
  `replay` with standard input, its READY naming `process: 1` as
  `replay.ts`'s does (`replay` asserts the role, not the number); the
  build writes the tables' `assertions` (every `assert!` outside
  `#[cfg(test)]`, by the file as rustc names it in a panic's place) and
  the request table's `dependencies`. The worker table has no
  `dependencies`: the workers crate has none of pass 1's lints, so its
  boundary probes the hook after every run (`Boundary::worker`).
- R8b, considered and not done in R4b: a panic of a payload other than
  `Refused` placed in the SDK's own source (an SDK `assert!` or
  `expect` in a phase) is the SDK not vouching for itself, which 4.9
  says aborts, where R4b classes it `threw`. A panic's place names a
  file only as rustc was given it, and the SDK's `src/db.rs` and a
  project's `src/db.rs` read the same when both are workspace members,
  so the SDK cannot tell its own files from `file!()`. Once the build
  fixes how the SDK is compiled (its path known to the generated
  table), the boundary can abort on them.
- R12: the one log line when a one-trip CALL falls back to two (the
  loop keeps no state between CALLs, so it says nothing yet).
- R7b/R8b: a request action on a GET route is refused writes,
  dispatches and session changes by the server (`get_refusal`,
  `sidecar_answer.zig`) and by TypeScript's build (`get_writes`), but
  the glue's `request` is not told the method, so its handle still gets
  a `WriteDb` and may return an `Outcome`. Either the scanner refuses it
  as `get_writes` does, or the emitter hands a `// match GET` action to
  an entry of its own whose handle has no `db` and returns `S`, as
  `live` does.
- R7a/R8a: pass 1 refuses a project crate of an edition below 2021, or
  compiles it with `-F non_fmt_panics`: in edition 2018 `panic!(value)`
  with one non-literal argument panics with that value as its payload,
  a typed payload the lint list's `panic_any` rule does not see.
- A gap, named: the record and `armed` are the boundary's thread's. A
  request process is one thread by contract (4.10), and the project's
  crate cannot spawn one, but a listed dependency can: a panic on a
  thread it spawns during a phase is that thread's, not the phase's,
  and the phase sees it only as the dependency reports it. Making the
  record process-wide would class it; left until a dependency needs
  threads.
- R8a: `disallowed-methods` lists `String::leak` and `Vec::leak` beside
  `Box::leak`: a `&'static str` of SQL can be leaked from a `String`
  (`db.rs`), and only the build's literal rule and this list keep SQL
  the build's.
- The TypeScript SDK owes piece 8.3's two rules of a phase's draws (a
  name once, `DRAWS_MAX`), which `Draws` holds: its `random` keeps no
  state.
- Open naming question: `ctx.dispatch` (which call of which page
  started the action) beside `db.dispatch(worker::name, ..)` (a worker
  to run). Left as they are until the owner names one. (The workspace of
three crates that `docs/plans/multi-language-adapters.md`'s phase 5
names is not the shape taken: the adapter is this one crate.)

| File | Role |
|---|---|
| `packages/rust/rust-toolchain.toml` | The one toolchain (1.97.0, clippy and rustfmt), read by rustup in the crate; `test_rust.sh` refuses any other rustc and CI installs exactly it |
| `packages/rust/kissly/Cargo.toml`, `Cargo.lock`, `clippy.toml` | The crate; its lockfile, which names the crate alone (builds offline, `--locked`); clippy's `too_many_lines` at tidy's 70 |
| `packages/rust/kissly/src/lib.rs` | The root: `deny(unsafe_code)` (lifted only in the files tidy's `rust_unsafe_files` names, none yet), `undocumented_unsafe_blocks`, `too_many_lines`; `protocol_generated` under `rustfmt::skip`; `compile_error!` under `cfg(panic = "abort")` (the boundary needs unwinding: an aborting build would end at the start probe) |
| `packages/rust/kissly/src/protocol_generated.rs` | Written by `src/framework/rust_constants.zig`, never by hand: the tags (`TypeTag`, `CallTag`, `ResultFlag`, `FailureClass`, `QueryMode`, `WorkerEnded`, `ProcessRole`, `ItemKind`, `RandomKind`, each with `ALL`, `from_value`, `name`), the constants of `primitives.json` (`PROTOCOL_VERSION`, `FRAME_MAX`, ...), the randomness' limits and label, the region's header and rule H's slot header (`region_header`, `handoff`: each word's `Field`) |
| `packages/rust/kissly/src/crc.rs` | CRC-32 ISO-HDLC, its table computed by a `const fn` and checked at compile time against the catalogue's check value; `frame` is the shared memory's (the length, u32 LE, then the bytes) |
| `packages/rust/kissly/src/sha256.rs` | SHA-256 and HMAC-SHA256, `const fn`; the round constants and initial words computed from the primes as FIPS 180-4 defines them, and the digest of "abc" checked at compile time |
| `packages/rust/kissly/src/random.rs` | `Draws` (`ctx.random`): a phase's own, made by the SDK from the CALL's seed (neither `Copy` nor `Clone`); `id`, `int` (`u32`), `bytes::<N>` (N from 1 to 256 by a `const` assertion, an error at the developer's line under `--emit=obj`); a name once a phase and at most `DRAWS_MAX` (64) draws (piece 8.3, the adapter's alone), each limit refused at the draw as `limit`; `Random`, the crate's own, the math underneath, drawn by name as `handler_random.zig` and `random.ts` draw, checked against every draw of `random_vectors.json` and the seed |
| `packages/rust/kissly/src/id.rs` | `Id`: 128 bits, never zero (`NonZeroU128`), written as 32 lowercase hex digits |
| `packages/rust/kissly/tests/vectors.rs` | Against `packages/vectors/`: every constant and tag against `primitives.json`, `shm_layout.json`, `random_vectors.json`; the CRC of every frame (`frames.json`), every area of rule H's steps (`transport_vectors.json`, the bad-CRC fault the one that differs), `crc_vectors.json`, the registry's checksum; SHA-256 (FIPS 180-4, a million "a") and HMAC (RFC 4231) |
| `packages/rust/kissly/src/json.rs` | JSON (`kissly::json`): `Place` (a render's `js` or `signals` item of its `Shape`; a request's body; a dispatch's body, a worker's named data, a route's data) and its rules, the server's for that place: an item as `item_check` and `json_validate.zig` read it (no control byte, DEL or `<` anywhere, so no TAB, LF or CR between tokens; paired surrogates; `JSON_DEPTH_MAX`), data as `json_check.zig` (a lone surrogate's escape taken; `DATA_DEPTH_MAX`, 4,096), a body as data but `JSON_DEPTH_MAX` deep; a BOM refused everywhere; input at most a frame. `Document`, flat (no recursion: read, compared, written and dropped in loops), and `Value` (`get` the last of a repeated name, as `JSON.parse`; `str` nothing for a string with a lone surrogate); `Number` kept as written (`i64`, `u64` exact on integer syntax, `-0` neither; `f64` correctly rounded, `1e400` an infinity) |
| `packages/rust/kissly/src/json/read.rs` | `read(bytes, place)`: one pass, `json_check.zig`'s states, `json_validate.zig`'s strings, numbers and shapes; a refusal says why (`Refused`) and at which byte |
| `packages/rust/kissly/src/json/write.rs` | `Writer::new(place)`: no white space; strings as the vectors' canonical group (`JSON.stringify`'s escapes, then `<`, DEL, U+2028, U+2029 as `\uXXXX`); `f64` the shortest that reads back, never of integer syntax (`1.0`, `1e16`), NaN and infinities refused; the place's depth; `value` writes a read `Value` back (numbers as written, a lone surrogate as its escape, refused in an item), checked before a byte is written. A misuse panics |
| `packages/rust/kissly/src/failure.rs` | `Refusal` (`class`, `text`): `limit` (a limit of the wire's, its text naming the constant), `threw`, `unreadable` (`call_unreadable`); `within` puts the phase before the text; `text_cut` on a character |
| `packages/rust/kissly/src/value.rs` | A statement's parameters: `Value` (`Null`, `Integer` i64, `Float`, `Text`, `Blob`; borrowed, `into_owned` for a recorded one), encoded as `write_value`; `ToValue`, sealed, the SDK's types alone (i64 and narrower, f64, str, String, bytes, `Id` as 32 lowercase hex, `Option`, `&T`; no `bool`, `u64`, `usize`: E0277 with the list); `params![..]`; `list` (one JSON text for `json_each`); `statement_check` (SQL 1 to 4,096 bytes, 255 parameters, 65,535 bytes a value: `limit`; NaN: `threw`) |
| `packages/rust/kissly/src/rows.rs` | `RowSet::read` as `read_row_set_header` and `read_value` read (32 columns, names of at most 128 bytes of UTF-8, a row count the bytes left can hold, no row with no column); `Cell` borrowed; `Cells`, a row read by column name, each column once and every one (`finish`); `one` refuses a second row; `CellType`, sealed (`i64`, `i32`, `u32`, `u16`, `u8` exact; `f64` a float alone; `String` UTF-8; `Vec<u8>` a blob; `Id` 32 lowercase hex, not zero; `Option` for NULL) |
| `packages/rust/kissly/src/call.rs` | `Method` (`method_vectors.json`); `call_read` (`route_prefetch`, `handle_render`, `submitted_prefetch`), `worker_call_read`, `query_result_read`: every byte accounted for, or `Unreadable` (`call_unreadable`, with the request id when the header has one); `Context` with every refusal of `operation_context_read`; a target ASCII from `/`, a body UTF-8 (a BOM kept); a route section with parameters, walked; root refused; a route_prefetch has a visitor, a submitted_prefetch none |
| `packages/rust/kissly/src/answer.rs` | Every answer of `frames.json`, byte for byte: a route result (`success` or `rerouted`), `route_declined`, the declarations alone, a handle answer, a failure (`[class][text]`, cut on a character to 1,024 bytes; a worker's to 4,096), a worker's none and named, a worker's QUERY, READY. Refused at the call: `Declarations::push` (16 queries, the statement, a name of 1 to 255 bytes, 131,072 bytes), `Writes::push` (21), `Dispatches::push` (4, or 1 in a submitted action; a name of 64; data of 4,080); at the encode, a frame over `FRAME_MAX` and route data over the project's `body_max` |
| `packages/rust/kissly/src/route.rs` | `Route` (method, pattern, the `// query` names) gives a `Request` (method, target, path, body, `param`, `json`: a `Body` read as `Place::Body`); `route_match` as `parse.zig`'s (a segment as sent, not decoded); `query_value` as `URLSearchParams` after `TextDecoder` |
| `packages/rust/kissly/src/items.rs` | `Page`: `html`, `html_at(Place, selector, ..)`, `remove`, `signals(Signals)`, `run(Js)`, each item as `item_check` takes it (markup with no control byte but TAB, LF, CR; a selector of 1 to 256 bytes, no control byte; JSON by `kissly::json`'s writer for the item's place); 16 items and `PAGE_MAX` bytes of markup refused at the call (`limit`) and the page refused after it; a whole document its page's only markup; a page with nothing refused |
| `packages/rust/kissly/src/html.rs` | `Html` (`trusted`) and `html![..]`: a string literal is markup, an `Html` markup, anything else text escaped (`& < > " '`). The build's context rule (`rust_html_context`) held as it runs too, over the markup so far, an `Html`'s included: text only in text content or a double-quoted value, not in a `style`, `on..`, `srcdoc` or a `meta`'s `content`, in a URL attribute only after a prefix that fixes where it points (not `javascript:` or `vbscript:`); otherwise a panic at the `html!`'s line. A guardrail, as the build's |
| `packages/rust/kissly/tests/json/mod.rs` | The vector files read with `kissly::json` (`Place::Data`), with accessors that fail the test on a missing value or another kind |
| `packages/rust/kissly/tests/json_vectors.rs` | Against `json_vectors.json`: every document, and the 512 the server's PRNG made near its readers' edges, read in each field with the server's verdict (items as `Place::Item` of their shape, the dispatch body, worker data and `json_check` as `Place::Data`); a body as data within 16; the depths at 16, 17, 4,096 and 4,097; the canonical strings byte for byte in every place; every document taken written, read as the same, and written the same again |
| `packages/rust/kissly/tests/json_fuzz.rs` | Seeded (`KISSLY_JSON_FUZZ_SEED`, `KISSLY_JSON_FUZZ_RUNS`, 1,000 by default): model trees written for every place and read back as the model (or refused for depth, or as not of an item's shape, where the model says so); documents changed a few bytes at a time, each place's verdict against a reference reader of the test's own (recursive descent), an item taking nothing data refuses, and every document taken round-tripping |
| `packages/rust/kissly/tests/frame_vectors.rs` | Every frame of `frames.json`: the server's decoded with each field the vector's and built again to the same bytes; the process's encoded from the vector's fields byte for byte (a `js` item, written in the SDK's one canonical form, equal as JSON) and read back by the server's rules; every cell of `row_sets.bin`, and read into fields of each type |
| `packages/rust/kissly/tests/value_vectors.rs` | `param_vectors.json`: every value's bytes, each source taken from the request as a prefetch takes it, every list; `method_vectors.json`; `route_match_vectors.json`; all 1,088 of `query_param_vectors.json` (the 195 not ASCII refused as a CALL's target) |
| `packages/rust/kissly/src/context.rs` | What each phase is given beside its `db` (piece 8, design 4.5), each `non_exhaustive` so only the SDK makes one: `PrefetchCtx<D>`, `HandleCtx<D, P>` (`prefetched`, behind `&`: rows are not changed), `RenderCtx<D, P, S>` (`status`), each with `action`, `id`, `data`, `now`, `visitor`, `user`, `random` (a `Draws` of the phase's own), `dispatch`, the same in every phase; a live action's `LivePrefetchCtx`, `LiveHandleCtx` (its handle has no `db`), `LiveRenderCtx`, with no `now` and no `random` (piece 12.2); `NoData` (`{}`). A route has none: `&Request` alone |
| `packages/rust/kissly/src/db.rs` | `PrefetchDb` (`query` gives `None`, `query_all` an empty `Vec`, each `must_use` and `track_caller`; each checked at its call against the build's plan for its position, the capture's check: the mode, the SQL, the parameter count and the line of the call, a difference `threw` at that line; then declared, so a 17th query, a statement and the 131,072 bytes of the declarations are refused at the call as `limit`; `finish` refuses a plan not made whole; no `execute`, no `dispatch`), `WriteDb` (`execute` gives an `Execute` with `.expect_rows(n)` and `.expect_any_rows()`; `dispatch(worker::name, id, &data)`; no `query`), neither with a constructor a project can call. SQL is `&'static str`, which a leaked `String` also is: the build's literal rule and R8a's list hold it. A limit passed at a call panics at the developer's line with the refusal as payload (`Refused`, crate-private, the one payload the boundary takes) |
| `packages/rust/kissly/src/outcome.rs` | `Routed<D>` (`Routed::new(d).id(id)`), `Outcome<S>` (`.keep()`, `.sign_in`, `.sign_out`, `.revoke`, a second change refused but `revoke` and `sign_in` of one user), `Submitted<S>` (a cron's or a submitted action's: `.keep()` and `.revoke` alone, no browser to sign in), what each phase may return as sealed traits with their own errors (`RouteReturn<D>`: `D` or `Routed<D>`; `HandleReturn<S>`: `S` or `Outcome<S>`; `SubmittedReturn<S>`: `S` or `Submitted<S>`), `Worker<D>`, a worker's name that carries its data's type, made only by the build |
| `packages/rust/kissly/src/worker.rs` | A worker's: `WorkerCtx<D>` (`id`, `data`, `signal`, `timeout_ms`; no `now`, no `random`), `Signal` (`Send` and `Sync`), `WorkerDb` (`query::<R>` and `query_all::<R>` for `R: Row`, which the build implements; each a trip through the loop's `Queries`, which refuses at the query's line what it cannot send or read (`Unanswered`); at most `worker_queries_max`; rows that are not `R`'s, or a second row for `query`, fail the run at the call as `threw`), `QueryError` (`Stopped`, `Failed`: the server refused the query), `Named` (`none`, `action(action::name, id, data)`, at most `worker_result_max`), `Action<D>`. Its glue (`WorkerGlue`, `worker`, `action_name`) is `__kissly_glue`'s alone |
| `packages/rust/kissly/src/data.rs` | An action's data as JSON, read into and written from the developer's structs by the functions the build composes (`field`, `field_with`, `object`, `option`, `vec`, `map` and their writers, into `Out`): each field once by name, an unknown, missing or repeated one refused with its path, an integer of integer syntax only, an `Option` `null` and never absent; `Field`, sealed, on the SDK's types (`i64` and narrower, `f64`, `bool`, `String`, `Id`, `Option`, `Vec`, `BTreeMap<String, _>`; not `HashMap`, nor an `Option` of an `Option`). Bytes that are not JSON are `call_unreadable`, JSON that is not the struct `threw` |
| `packages/rust/kissly/src/glue.rs` | The SDK's half of the glue (`kissly::__kissly_glue`, not for a project's own source): `Glue<D, P, S>` (the action, data reader and writer, `Key`s of the plan, row reader, statuses; the assertions' lines are the table's, by file), `Row` (a row's struct read by column, which the build implements beside the struct, for a prefetch's rows and a worker's), `cell`, `one`, `many` over `Sets`, `Rendered` (`Html` or `Page`), `worker_name`, `action_name`, and `request`, `live`, `submitted`, `worker` (with `WorkerGlue`), which take the phases at their own types (one `D`, `P`, `S`; a render with a `db`, an `async` handle, another action's types do not build; a live handle has no `db` and returns `S`; a cron's or a submitted action's returns `S` or `Submitted<S>`) and hand them to the loop with their types put away (`RequestPhases`, through a `Call`'s `Runner`). Right after the handle, before the render: `keep()` beside `ok`, a status that is not `ok` after writes and not kept, and a sign-in or sign-out with no browser are refused (`threw`); `handle_answer` asserts them |
| `packages/rust/kissly/src/boundary.rs` | The failure boundary (4.9): each phase in `catch_unwind`, the SDK's panic hook (installed once, the hook before it told of any panic outside a phase) recording a phase's first failure when the panic starts, so a phase that catches its own still fails: a payload of the crate-private `Refused` its refusal's class (never the public `Refusal`), a place in the table's `Assertions` (file and line) `assertion` with no message, any other `threw` with its message and place; `[phase] .action` before the text, a render's named as one (`phase_now`). The record is one fixed buffer of `WORKER_RESULT_MAX` bytes on the phases' thread, written by the hook with no allocation, cut on a character to the boundary's limit (`FAILURE_TEXT_MAX` for requests, `WORKER_RESULT_MAX` for a worker), the message cut so that its place fits; the CALL's `Refusal` is then a `String` made from it, as every refusal of the SDK is (4.9's "1,024 bytes" is the request's limit; a worker's text may be 4,096, and a whole failure path with no allocation would change `Refusal` crate-wide). A caught payload dropped under a guard that aborts; an unwind with no record probed (a panic only the SDK's hook sees): the hook the SDK's, `threw` (`resume_unwind`), else the process aborts. The hook put back before every phase; probed after every phase too where code the lints do not reach runs (`Boundary::requests` with `dependencies`, `Boundary::worker` always): one that replaces it and puts it back within a phase is the known gap |
| `packages/rust/kissly/src/dispatch.rs` | `Process` (`new`: the table checked, the boundary made; `answer(frame)`: every CALL answered, a failure when not, the next as if it had not been: what a CALL uses is made at its start) over `Table` (`Operation`: name, number, `Kind`, `named` by a worker, the function that hands its phases over; `TableRoute`s in order; `body_max`; `assertions`; `dependencies`): `route_prefetch` (the table's routes in order, the first that accepts captured), `handle_render` on one trip (its own routes, its capture, the parameters it calls for compared byte for byte with the server's: equal, handle and render on its rows; else `rerouted`, or the other routes) and on two, `submitted_prefetch`; the CALLs its table says cannot be (a cron with a visitor, a request with none) `call_unreadable` |
| `packages/rust/kissly/src/worker_host.rs` | `WorkerProcess` over `WorkerTable` (its workers, the registry an action a run names is sent by, `assertions`): a run in the boundary (`Boundary::worker`: the hook probed after every run, the workers crate having no lints), its queries over `Turns` (the transport's: the signal, and a QUERY handed over for its QUERY_RESULT, its ids checked; no row set the server's `Failed`), its RESULT (none, named, failure); a run the server stopped `Ended::Stopped`, nothing sent and the process to exit, `run` asserting no run after it (`spent`, as `worker_host.ts`); a failed run fails that run alone |
| `packages/rust/kissly/src/replay.rs` | `replay`: READY first, then each `[len: u32 LE][frame]` from the input answered by `Process::answer` on the output, as `replay.ts`, the output flushed after the READY and after each answer (the server is lockstep: a buffered output would deadlock); a frame past `FRAME_MAX` or input ending inside one is an error; a failed CALL's reason to standard error, a closed one ignored |
| `packages/rust/kissly/tests/project/mod.rs` | A project as the build writes it, for the loop's tests: `place_order`, the action of `frames.json`'s request (its route result and declarations the vector's), its handle failing in each way a phase can by the first line's quantity (`case`), a route that declines, a cron, an action a worker names, an action whose plan is off by a line, `charge_payment` (the vectors' worker run), and the tables; each plan's line and each `assert!`'s taken by `line!()` beside them |
| `packages/rust/kissly/tests/dispatch.rs` | `Process` on the server's CALLs: `frames.json`'s request answered as its route result, rerouted and declined vectors byte for byte; two trips and one alike, one trip of other parameters or another count of queries rerouted; a failed CALL of each class and way (threw, assertion, limit, call_unreadable, unkept, caught, caught then a panic again (still assertion), forged, a panicking drop, the render's, a long message, `resume_unwind`, the capture's line) each followed by a second trip, a one-trip CALL, a route_prefetch and a submitted_prefetch each answered byte for byte as in a fresh process, in this process and in a child against a fresh child; a panic on a line another file asserts on is threw; a long message cut on a character with its place kept; keep rules, crons and submitted actions, `body_max`, the table's checks; replay's loop, and its flushes against a lockstep server over a `BufWriter`; in children (this binary again, `child_process`), the aborts: a payload's drop, a drop while unwinding, a hook replaced in a phase that panics, the hook probed with dependencies, a hook replaced quietly or outside a phase put back before the next, the start probe |
| `packages/rust/kissly/tests/worker_host.rs` | `WorkerProcess` against a server of the test's own: `frames.json`'s worker CALL, QUERY and RESULTs byte for byte; 64 queries and the 65th refused; a failed run of each class then one answered as the first; the server's failed query and an answer not the query's; a run stopped, and no run after it; a long message cut before its place; in children (`worker_child`), a run that replaces the hook (with a caught panic, or alone before an assertion) ending the process, and an assertion in a fresh one |
| `packages/rust/kissly/tests/compile_fail.rs`, `tests/compile/` | What each phase may not touch, held by rustc: the SDK compiled as an rlib by the pinned `rustc`, and each fixture to an object file (`--emit=obj`, so a constant's assertion that fails only as code is generated is found, placed at the fixture's line by rustc's instantiation note) fails with the errors its `// expect:` lines name at their lines, and no other, in its file or any other (a write or a dispatch from a prefetch, a query from a handle, a db in a route or a render, `now` and `random` in a route, a live phase and a worker, a live handle with a `db` or a session change, a cron's sign-in or sign-out, any context, db, `Signal`, `Draws`, `Worker`, `Outcome`, `Submitted`, `Routed`, `Named` or `Action` made by hand, the glue's makers named from `kissly::worker`, another worker's data, SQL made at run time, a dropped query, a `HashMap` or `Option<Option<_>>` field, a `bool` cell, `Field`, `CellType` or `ToValue` implemented outside, a worker's row the build has no reader for, a wrong route or handle return type, `bytes::<0>` and `::<257>`); `project.rs`, a crate root as the build writes it (4.3's file and the glue of 4.7, a live page, a cron, a worker and the action it names), builds to an object with every warning an error |
| `packages/rust/kissly/tests/html.rs` | `html!`: escaping, the places allowed and refused, an `Html`'s markup moving the reader |
| `packages/rust/kissly/tests/boundary_fuzz.rs` | Seeded (`KISSLY_BOUNDARY_FUZZ_SEED`, `KISSLY_BOUNDARY_FUZZ_RUNS`, 1,000 by default): the server's CALLs and the model's, changed a few bytes at a time, refused without a panic (unreadable, the header's request id) or read as a CALL the server builds (the same bytes again, a valid context); answers of every kind from a model read back by the server's rules as the model; an item the SDK refuses is one the server refuses or reads otherwise |
| `packages/rust/kissly/tests/wire/mod.rs` | The server's side, apart from the SDK: CALLs built from what was decoded, answers read by `parse_route_result`'s, `parse_handle_answer`'s, `item_check`'s, `parse_worker_result`'s and `parse_failure`'s rules |

### Framework (`src/framework/`) — domain-free, parameterized on App

No framework file imports from the app root except via comptime generics (e.g. `ServerType(App, IO, Storage)`) or `../trace.zig` (the tracer names the project's operations and statuses, as TB's `trace/event.zig` imports `tigerbeetle.zig`, so it sits beside the binding in `src/`). `zig build tidy` enforces it (`tidy_framework_imports`); the two exceptions are named there.

| File | Role |
|---|---|
| `src/framework/server.zig` | `ServerType(App, IO, Storage)` — tick loop, connection pool, accepts, prefetch→execute orchestration |
| `src/framework/server_workers.zig` | `ServerWorkersType(App, Server)` — the server's workers and crons, as functions that take the server (`Server.Workers`). It checks that a handle's dispatches can be taken and recorded, adds them to the pending index, sends their CALLs to idle worker processes, ends each run (`run_end`), records the end (entry 5), submits the operation it named or its failure operation (`submitted_start`), and decides by the cause what a submission let go without its commit comes to (`submitted_let_go`: sent again after a loss, at most `submitted_lost_max`; a named operation refused ends `operation_failed`; a failure operation refused is held until a request process with other code pairs, `held_release`, or a restart); nothing while the log is off (`log_off`), stops a run past its deadline and asks for its process's kill after the grace (`stop_overdue`), and ends a worker that is dead. It also starts and ends the crons' runs. A worker's run takes its own reference when its CALL is sent, and one that did not return is logged and recorded once. Its own file because `server.zig` is near the blob limit |
| `src/framework/server_prefetch.zig` | `ServerPrefetchType(App, Server)` — a sidecar operation's prefetch, run by the server (`Server.Prefetch`): the build's queries on one trip (`execute_prefetch_queries`), the sidecar's declarations on two, one at a time (`execute_prefetch_query`), and what a failed one is told as (`Failure`): `query_failed`, or, when a query for one row (`db.query`) found a second, `query_several_rows` with a text naming the query's key and its SQL. When they run, and what a failure ends, is `server.zig`'s. Its own file because `server.zig` is near the blob limit |
| `src/framework/server_failures.zig` | `ServerFailuresType(App, Server)` — the server's side of the failure record (`Server.Failures`): the reference a slot takes with its time, and the random seed derived from it (`slot_reference_take`), the one line every failure gets (`slot_failed`), a failure the sidecar answered read by its class (`answered_failure`, protocol 26), an assertion's stop of a development server once its record is written and its page sent (`AssertionStop`, `assertion_stop_check`, piece 9.5), and the record it leaves: a request, a stream's re-render, an operation a worker's run submitted and a cron's run given up on (not one refused for room, `record_wanted`), a cron whose CALL never went out (`cron_unsent`), a worker's run that did not return (`worker_run_failed`). With `--failures-calls`, a record of every CALL answered (`call_sent` numbers each CALL; `call_done` records it just before the next CALL is written over it, or at the commit; `call_abandoned` when its client goes). How long each CALL took (`call_answered`, `time_limit_pass`). The failure page, with the record under its message when `Server.failure_development` is set (`page_write`). Its own file because `server.zig` is near the blob limit |
| `src/framework/server_processes.zig` | `ServerProcessesType(Server)` — the server's side of its sidecar processes, as functions that take the server (`Server.Processes`): who may pair and whose kill it asks. Its owner tells it of each process its supervisor starts and reaps (`supervised_started`, `supervised_reaped`: an id, a role and a process group, `SupervisedTableType`); a READY pairs only if its id is one of those, in its role, from a connection whose peer the kernel puts in that group (`sidecar_ready_attested`), and the peer is that child itself (`sidecar_ready_child`, P9; otherwise the server stops: `stop_ask`); a server that supervises none pairs no worker process and kills none. A request process gone (closed, or its kill asked) has its request slots held until its reap (`sidecar_process_gone`, `supervised_reaped`), and so has the slot of a RESULT that broke the protocol (`sidecar_answer_violated`); a server that supervises none quarantines them, and stops when every slot is. A connection given up on (`terminate_sidecar_connection`), a worker process that did not stop its run within the grace (`sidecar_kill_ask`), one whose run's answer broke the protocol (`worker_process_replace`; a run that failed, of any class, keeps its process) and any process whose connection closed with no word of the server's (`sidecar_process_closed`) have their kill recorded, by the process's id, once a connection (`sidecar_kill_record`); so has every one at a restart of them all (`sidecars_restart`, the admin socket's `sidecars-restart`: each given up on at once, what it held ending as at any process's end); the server makes no kill syscall and names no pid, and its owner takes each kill (`Server.sidecar_kill_take`, in `server.zig`). Its own file because `server.zig` is near the blob limit |
| `src/framework/failure_record.zig` | The failure record, `<db>.failures`: a file header and a ring of slots (a 4 KiB header, room for a CALL and its answer), its size reserved on the disk at start without call records (`space_reserve`, TigerBeetle's `fs_allocate`), sparse with them; one positioned write per record with no sync, at most 8 a tick (measured), the rest counted; a checksum per header and per frames, so a torn write spoils only its slot; the newest found by one scan at start; a file of another shape moved aside. `Cause` and `kind_of` (application, infrastructure, limit, protocol); a failure the sidecar answered has the cause of its class (`Cause.of_class`, protocol 26: `sidecar_failed` or `worker_failed`, `sidecar_assertion`, `sidecar_limit`, `sidecar_call_unreadable`), and an older record's protocol version says it had none; `assertion_stop_exit_code`, a development server's exit at an assertion (piece 9.5). Call records (`Options.calls`, `Outcome.answered`, no cause, `call_number`; format 2). The fingerprint of the handlers that answered the CALL (`handlers_fingerprint`, 0 unknown; format 3). How long the CALL took (`Duration`: `call_ticks`, `call_tick_ms`; format 4). Readers for tools and tests (`slot_header_read`, `slot_frames_read`, `find`, `find_all`, `newest_of_cause`) |
| `src/framework/server_stream_renders.zig` | `ServerStreamRendersType(App, Server)` — the server's side of a live page's renders, as functions that take the server (`Server.StreamRenders`): a stream's place taken at a request's first dispatch or the request refused with a retry (`stream_open`), its render started when its CALL is sent (`stream_render_start`), its page checked against a stream's event (`stream_page_refused`), and its end sent, unchanged, or told to ask again (`stream_first_render_end`, `stream_rerender_end`, `stream_release`, `stream_first_render_failed`); a stream due again dispatched from its connection (`stream_rerender_try`). Its own file because `server.zig` is near the blob limit |
| `src/framework/server_answers.zig` | `ServerAnswersType(App, Server)` — the engine's answers (`Server.Answers`, `docs/plans/client-travel.md` sections 3 to 5): which form a request is answered in (`form`: a page, the engine's call event or the engine's document), whether its list is kept whole (`items_kept`), its size measured and refused before any write (`refused`, `stream_refused`, `fits_connection`), the answer written (`write`, `stream_event_write`), a native handler's page as an event of one item (`native_write`), and the notices that answer before a route (`notice_respond`: another build, no route). Which client a request is is decided in one place, `client_of`: `Kissly-Request` with the server's build is the engine's, whatever else it says; any other request is a navigation. Its own file because `server.zig` is near the blob limit |
| `src/framework/server_streams.zig` | `ServerStreamsType(Connection)` — the server's side of live updates (`Server.live`): the streams' bookkeeping bound to the connections that carry them. It opens or refuses a stream, ends its first render and its re-renders (`rerender_end`), and ends a stream when its client goes, its visitor's session changes or it has lived its time. A stream is keyed by its visitor and page: a request of the same key replaces it when its first page is sent (`replaced_end`), the old one drawing until then, and it is ended with the terminating chunk (`ending_hold`). Each tick it sends heartbeats. The glue that needs the pipeline is `server_stream_renders.zig`'s: a re-render is a slot of kind `.stream`, its stream's request dispatched again from the connection's receive buffer (`stream_rerender_try`, after workers and crons) |
| `src/framework/live.zig` | `Streams` — the streams of live updates as a pure state machine, as `cron.zig`'s schedule is. It decides which places are taken, which stream is re-rendered next and when, which needs a heartbeat, which has lived its time, and the retry a refused request is told. Whether an open would be taken beside a stream of the same key (`open_admits`): an engine stream's request replaces the one of its key only then, else the old is kept. Taken, the two are a pair (`replaces`, `replaced_by`): the old keeps its place, uncounted for its visitor, until the new one's first page (`replace_take`), and is left as it was when the new one ends without it (`pair_release`). The server gives it its tick, the storage's commit counters and a random value; `docs/internal/decision-live-updates.md` |
| `src/framework/connection.zig` | `ConnectionType(IO, request_body_max)` — per-connection state machine (receiving → ready → sending, or → streaming → closing for a stream); its receive buffer is sized by the project's body limit, and it holds a large response buffer while sending one. A stream (`stream_open`, `stream_event`, `stream_heartbeat`, `stream_end`, `stream_refuse`) keeps its request in the receive buffer, a receive armed into a byte of its own, and one send at a time from its own send buffer; it ends by a shutdown and is free when the kernel has given back its receive and send. A stream ends cleanly: `stream_finish` sends the terminating chunk after the send in progress (`.ending`, held by the server, cut when its hold ends), and its refusal carries the retry and the terminating chunk at once |
| `src/framework/files.zig` | The files a server serves, the ones compiled into it and no others (`docs/plans/client-travel.md`, section 4): the browser engine's one file at `/kissly-<digest>.js` and a project's `assets/` files at `/assets/<path>.<digest>.<extension>`. The table's type (`File`) and its limits, each with its reasoning (`file_size_max` 4 MiB, `files_size_max` 16 MiB, `files_max` 1,024, `path_size_max`), the content types by extension, the comptime check of a project's table (`check`), the lookup of a request's whole path (`find`), the response's headers (`header_write`: exact length, `Cache-Control: public, max-age=31536000, immutable`, no cookie), and `verify`, which `main.zig` runs at start: every file's bytes are the ones its address was made from. Pure |
| `src/framework/connection_files.zig` | `Connection.file` — the send of a file (`.sending_file`): the headers from the connection's send buffer, then the body from the binary's own memory, never copied, in pieces of at most 64 KiB (`piece_max`), each continued where a partial send stopped; then what any response's end does (`send_complete`: closed, or receiving again). As for any response the server is never called back from inside its own call: a file all sent within `respond` is that call's result (`Responded`). A failed send closes the connection |
| `src/framework/server_files.zig` | `ServerFilesType(App, Server)` — the server's side of the files (`Server.Files.respond`, asked first of every request by `Server.request_take`, where the request is read and before it is admitted): a GET or HEAD whose whole path is a file's address is answered from the binary before the request is anyone's (no cross-site check, no visitor, no cookie, no slot, no CALL, never queued), and the requests written behind it in the same buffer are taken in the same loop, at most `http.requests_per_buffer_max` passes, none of them the drain's; any other HEAD gets the unmapped answer's headers; a plain `/assets/...` path is left to the routes (unmapped) and said in the log in development |
| `src/framework/sse.zig` | Server-sent events' parts (a call's headers, the lines a page is cut into, `Lines`) and a stream's: its headers (chunked, `X-Accel-Buffering: no`), an event or heartbeat as one chunk, the refusal with `retry: N`, the terminating chunk that ends each. `http_response.stream_page_max` (65,041 bytes) is the page of one line one event holds |
| `src/framework/kissly.zig` | The browser engine's answers on the wire (`docs/plans/client-travel.md`, section 3), pure: a render's items (`items_of`), their sum (`sum`, the checksum of the list as the sidecar encoded it), a call's or a live event's one `event: kissly` (`event_write`), a navigation's document and its appended answer script (`document_write`, `script_write`; a fragment put inside a document that loads the engine), the policy header, and the size of each before it is written. Its test compares the cross-language vectors (`packages/vectors/answer_vectors.json`: each answer's event, script, document and HTTP head, a stream's chunks and end, the notices) with the committed file, and writes them only with `TIGER_WEB_VECTORS_WRITE` set; the engine's reader and the stand-in pass them (`packages/client/test/vectors_test.js`) |
| `src/framework/http.zig` | HTTP/1.0+1.1 request parser, given the project's `request_body_max`; the order of dispatch a call states in its `Kissly-Request` header (`Dispatch`, `dispatch_parse`: `<page> <order>` exactly, or the request is invalid; order `0`, the engine's stream, is none), and the engine's request (`EngineRequest`: its page, order, `Kissly-Build` and `Kissly-Stream`; either sent twice is invalid) (pure parser, no response encoding — see decisions/always-200.md); the send and large response buffer sizes. Reads the identity cookie by its exact name (`cookie_pairs_scan`: our name twice is none) and keeps `Sec-Fetch-Site`, `Origin` and `Host`, a repeat as repeated (`HeaderValue`, `CrossSiteHeaders`) |
| `src/framework/cross_site.zig` | The cross-site refusal: `decide` (method and the three headers to pass or why refused; pure, unit-tested row by row and checked in the codec fuzzer), the bounds of `Origin` and `Host`, and `Refusals` (one warning a refusal, at most 8 a tick). The server refuses before a request is anyone's: `Failures.cross_site_refuse`, the failure page, outcome `failed`, no cookie, no slot, no record |
| `src/framework/io.zig` | The IO layer: wraps TigerBeetle's IO (`io/linux.zig` io_uring, `io/darwin.zig` kqueue), `try_accept` for synchronous non-blocking accept, `peer_group` (the process group of the process on the other end of a Unix socket: the pid the kernel recorded at its connect, and that pid's group, read at accept), `run_once_for_ns` (ours) |
| `src/framework/wal.zig` | `WalType(Operation)` — SQL-write WAL: entries, the order of a transaction (`commit_prepared`), and the start that reads the log against the database's lineage and marker (`open`, `recover`, `set_aside`) and rebuilds the pending index, with each run's end the log holds (entry 5, `run_ended`, `RunEnded`; format 5; entry 2 `dead_dispatch` is read, never written). A worker entry the log cannot take is refused, its transaction rolled back (`CommitPrepared.log_off`). An entry whose handle revoked ends with the revoke's record (`EntryHeader.revoke`, `revocation`, `body_sections`; format 3). Each entry says the last migration of its tables (`EntryHeader.migration`; format 6), where `tiger-replay` stops |
| `src/framework/protocol.zig` | Sidecar wire protocol — self-describing binary rows, frame IO, type tags, registry checksum, and the limits (`sql_max`, `writes_max`, `queries_max`, `declarations_max`, `cell_value_max`, …), each with its reasoning. Also the time limits the build names: a request CALL's (`sidecar_response_timeout_ms`, 5 s), a worker's timeout range (`worker_timeout_min_ms`, `worker_timeout_max_ms`; every worker says its own), `in_flight_workers_max`, `worker_processes_max`, `worker_stop_grace_ms`, the failure operation's body (`worker_failure_body_max`), and the crons' (`cron_interval_min_ms`, `cron_interval_max_ms`, `crons_max`, `cron_backoff_max_ms`); `constants.zig` gives them on. Knows no project: its limits are framework limits, and a project asserts its own needs fit (`examples/ecommerce-zig/project.zig`) |
| `src/framework/sidecar_dispatch.zig` | handle_render CALL layout — `HandleRenderType(body_max)` (`build_args`, `build_frame`): the operation's context (time, visitor, user, seed, order of dispatch) first, then the operation as its wire value; the room for rows shrinks as the project's body limit grows. The submitted_prefetch CALL (`build_submitted_prefetch_frame`): a submitted operation's first trip |
| `src/framework/json_validate.zig` | Whether bytes are one JSON document of a shape (`any`, `signals`, `js`): the check of a render's js and signals items. One pass, no allocation, no recursion; strict RFC 8259 as `std.json`'s scanner reads it, stricter only in its depth (`depth_max`, 16) and the shapes |
| `src/framework/sidecar_answer.zig` | `SidecarAnswerType(App)` — reads what a sidecar answered (the handle answer, a two-trip route result and its declarations) from bytes into a slot's sidecar state (`Slot`), refusing an answer whole; owns `handle_answer_max`. A status the build did not read in the handle (`status_read`, `App.operation_statuses`) and a GET that writes, dispatches or changes the session (`get_refusal`) fail, each with a cause and a text of its own (`refusal_told`). The render's items (`items_read`, `item_check`): count, kinds, lengths, nothing after the last; UTF-8; no control byte but tab, line feed and carriage return in html, none and no `<` in js and signals, which are JSON of their shape (`json_validate.zig`); the html items together held to the SDK's `page_max` (`http_response.answer_page_max`, 130,320: over it a violation, whatever the form), joined in place as the page, and the list's checksum the one a stream compares. A list with a js or signals item to a request the engine did not send (a navigation of a page that is not the engine's) fails before the commit, nothing applied (`items_undeliverable`); a navigation's page says it needs its script (`failure_page.Words`). What needs the server (stages, the pending index, the large response buffers) stays in `server.zig` |
| `src/framework/prefetch_params.zig` | Builds the parameters of a native prefetch's queries from the request (id, path parameters, `// query` parameters, JSON body fields, the operation's time, visitor and user) in the wire format, with the small bounded JSON readers it uses. Running the queries is `server_prefetch.zig`'s |
| `src/framework/query_string.zig` | A `// query` parameter read from the request's query as the sidecar's `route` is given it (`URLSearchParams`: `+`, `%XX`, a `%` that is none, the first of a name, UTF-8 with U+FFFD), for a one-trip prefetch whose `route` passes it on as `req.params.name`, or with `??` or `||` and a string (`param_read`). A query that is not ASCII, or a value too long, is not read: two trips. No allocation. Tested against `packages/vectors/query_param_vectors.json`, which `packages/ts/test/query_param_vectors_test.ts` writes with the sidecar's own `queryValues` |
| `src/framework/failure_page.zig` | The framework's own page for a request it could not carry out — HTTP 200, a whole document for a navigation, saying only what is known (`Outcome`: nothing applied, failed, saved but not shown) and, when the request held a slot, its reference (the record's and the log's), with the cookie the server gives it (a new visitor's; the session change only when saved but not shown); `outcome_of` reads the marker back for tests and tools. In development (`--failures-on-page`, `Development`), `write_development` puts the failure's record under the message, escaped onto one line, with the commands that read and replay it; bounded by `development_response_size_max`. The engine's notices (`Notice`: failed, saved but not shown, out of date, "This could not be done"), one `kissly` event of the element `kissly-failure` (`write_engine`, `notice_of`), the record in it in development |
| `src/framework/response_pool.zig` | `ResponsePool` — the large (128 KiB) response buffers a sidecar's page over a connection's 64 KiB borrows, allocated at startup; one holder at a time: slot → connection → free |
| `src/framework/scratch_memory.zig` | `ScratchMemory`: one working buffer for components that run one at a time; `acquire` asserts nobody else holds it. TigerBeetle's file, and ours the fill at `release` in a build that checks. The server's is `call_rows`: the rows of the CALL being built |
| `src/framework/worker_dispatch.zig` | `WorkerDispatchType(max_entries)` — concurrent CALL/RESULT over separate SHM region for workers; each in-flight entry carries its worker's timeout in ticks, given by the server with the CALL (`expire_past_deadline`), its run's reference, and why a failed run failed (`RunFailure`); the worker region under rule H, the hand-off (`shm_layout.zig`): a run published under `assignment = g` (`dispatch`), its queries answered on the server's turn (`turn = g + k`, then `reply = g + k`: `query_take`), read when its process stores `done = g` and the slot reclaimed (`poll_completions`); an entry past its deadline, or cut short (a query past the most, or a turn with no QUERY), is `stopping`: `cancel = g`, one store, and the slot is the process's until its `done` (`settled`) or its kill (`stop_overdue`); one whose process closed before its `done` is `gone`, held until that process is reaped (`end_lost`, `process_reaped`) |
| `src/framework/shm_process.zig` | The process side of the shared-memory protocol, the one Zig copy. The request region under rule H, the hand-off: an assignment taken (`call_take`: `assignment`, `owner` and `assignment` again, then the CALL copied and checked, a guard against running one request twice, and the `cancel` check), taken again for a later answer (`call_again`), finished with an answer or with nothing (`call_answer`, `call_finish_nothing`: `done` last), and the region mapped with its request areas read-only (`RequestsMap`). The worker region under the same rule, taken and finished the same way, with a run's turns: its k-th QUERY handed over (`worker_query`: `cancel`, then the QUERY, `turn = g + k` last), and its answer looked for (`worker_reply`: `cancel` first, then `reply = g + k`, the QUERY_RESULT copied and checked), a RESULT finished (`worker_finish`). The benchmark's sidecar, the simulator's and the fuzzers call it and write no header word themselves; a fault a test writes on purpose stays in the test. No file of the server's imports it. The TypeScript process takes the same steps, in both regions (`shm_handoff.h` through `shm.c`; `shm_client.ts`, `worker_slot.ts`). Rule H's models and checks: `docs/internal/models/handoff/`, `src/scripts/handoff_checks.sh`, and the real server and process sides of both regions on threads under ThreadSanitizer, `src/handoff_tsan_test.zig` |
| `src/framework/cron.zig` | `Schedule` — the crons' schedule, a pure state machine in ticks: which cron runs next (due longest, ties by table order, one at a time), the wait after a run (the interval from its end; backoff after failures; a refusal for room is not one). The server asks and tells it (`cron_try_start`, `cron_run_end`); `docs/internal/decision-cron.md` |
| `src/framework/worker.zig` | `WorkerType(Operation)` — `worker.<name>(id, body)` in a native handle: records the dispatch, in the bytes the log entry holds, in the scope of the handle that is running. The server commits it as it commits a sidecar's |
| `src/framework/pending_dispatch.zig` | `PendingIndexType(max)` — in-memory pending dispatch index, rebuilt from WAL on recovery: each dispatch's state, end (`End`: none, named, failed with what was named), losses and held; sized for the dispatches in flight and the held (`pending_dispatches_max`). An operation submitted for a dispatch takes its place and dispatches at most one (`submitted_dispatches_max`), so none waits for room; runs start oldest first (`DispatchId.older`). The failure operation's body (`failure_body_build`) |
| `src/framework/json_check.zig` | `valid(bytes)`: RFC 8259 JSON and UTF-8, nesting bounded, no allocation. Where JSON enters the server and is copied into a body later: a worker's named data, a handle's dispatched body |
| `src/framework/message_bus.zig` | `MessageBusType(IO, options)` — sidecar Unix socket transport, connection pool, direct `accept()` per tick |
| `src/framework/auth.zig` | The `__Host-tiger_id` cookie (`Secure`, `HttpOnly`, `SameSite=Lax`): a visitor, a user and the time it was issued, 147 bytes, signed with HMAC-SHA256 (`sign_cookie`, `verify_cookie`, `format_set_cookie_header`); no session is kept on the server (`docs/internal/decision-sessions.md`) |
| `src/framework/revocations.zig` | `Revocations` — the revoked users' cutoffs as the server keeps them: the newest `revocations_cache_max` and a floor, exact because the server is the table's one writer (`check`: valid, revoked, or unknown and read); the cutoff a revoke writes and the stamp a sign-in gets, both kept monotone across a clock that steps back; the log record (`record_write`, `record_read`) and the prune bound (`prune_below_ms`) |
| `src/framework/marks.zig` | Coverage marks — links log sites to test assertions |
| `src/framework/stdx.zig` | Ported from TB's stdx — `no_padding`, `equal_bytes`, `maybe`, `format_u32`, `parse_uuid` |
| `src/framework/checksum.zig` | Aegis128L checksum — zero-key MAC, matches TB's vsr/checksum.zig |
| `src/framework/vectors.zig` | The cross-language vector files (`packages/vectors/`), and the SDK sources generated the same way (`generated_sources`: the Rust SDK's `protocol_generated.rs`): one `check` that compares a test's generated bytes with the committed file and fails on a difference; the file is written only when asked (`TIGER_WEB_VECTORS_WRITE=1`). Tidy refuses the variable's name elsewhere |
| `src/framework/rust_constants.zig` | Writes `packages/rust/kissly/src/protocol_generated.rs` from the declarations themselves (`protocol.zig`'s tags, version and limits, `shm_layout.zig`'s headers, `handler_random.zig`'s limits, label and kinds), as TigerBeetle's Rust client gets its bindings; `zig build vectors` writes it, `ci -- scan` fails on a stale one, and the crate's tests compare it with the JSON vectors |
| `src/framework/testing/paths.zig` | Where tests, fuzzers and scripts put what they make outside the repository, and where they look for a server's shared memory: `temporary` and `temporary_seeded` (the process's id in the name), `shared_memory` (one port's region). The one file that names `/tmp` and `/dev/shm` (`tidy_shared_paths`), so two checkouts' gates on one machine do not meet |
| `src/framework/prng.zig` | Xoshiro256++ PRNG with Ratio, Combination, Reservoir — matches TigerBeetle's stdx.PRNG |
| `src/framework/time.zig` | Wall-clock time (real + simulated) |
| `src/framework/constants.zig` | Cross-module constants — pipeline_slots_max, max_connections, frame limits, timeouts (the worker timeouts' range in ms and ticks, from `protocol.zig`), the worker processes (`worker_processes_default`, 4; `worker_processes_max`; `worker_stop_grace_ticks`), and the streams' limits (`live_*`: places, the gap between renders, backoff, lifetime, heartbeat, the refusal's retry), and `request_deadline_ms` (10 s: the most a request waits for a slot, a handshake or the mutation turn before its last CALL; past it nothing applied, cause `request_deadline`, `Server.request_deadline_check`), each with its reasoning |
| `src/framework/limits.zig` | The limits a developer can meet, as one table: each takes its value from its constant and says what it bounds and why in a sentence. The reference page of the limits is this table printed. The files' limits (`files.zig`) are a section of it. A public number of `protocol.zig`, `constants.zig` or `http.zig` that is in neither it nor its list of the rest (`not_met`) does not compile |
| `src/framework/flags.zig` | CLI argument parser — struct-driven `--key=value` parsing, ported from TigerBeetle's stdx/flags.zig |
| `src/framework/message.zig` | `MessageType(Operation, body_max, handlers)` — the request as the pipeline carries it; a body's type is the one its native handler declares (the `BodyType` of the Context its bound render takes). Also `SessionChange` (none, sign in as a user, sign out), `Identity` (visitor, user, whether the visitor is new), `PipelineResponseType` |
| `src/framework/handler.zig` | `HandlerContextType` (what a native handler's phases receive: `ctx.fw` holds identity, `now` and `random`), what an entry of the `handlers` table gives (`PrefetchType` from the bound prefetch's return type, `ContextType` from the bound render's first parameter, `handle_skipped`), and `ValidateHandlerType` (comptime check of an entry's four phases, each "the function under [phase] .op", run by dispatch for every native handler) |
| `src/framework/handler_random.zig` | The handlers' randomness, and its specification: the operation's seed (`seed_derive`: HMAC-SHA256 of the reference under the server's key) and `HandlerRandom` (`id`, `int`, `bytes`, drawn by name: `block(kind, name, counter)`), with the limits (`name_max`, `bytes_max`, `int_bound_max`) and their reasoning. Writes the cross-language vectors (`packages/vectors/random_vectors.json`) that every SDK passes; `docs/internal/decision-handler-random.md` |
| `src/framework/handler_dispatch.zig` | `HandlerDispatchType(Operation, Message, Status, HandleResult, handlers)` — PrefetchCache and comptime dispatch to a project's native handlers, derived from the scanner's table of them (`handlers` in the project file: per native operation, its four phases, each the function under its annotation in any file and under any name, a skipped `[handle]` `null`); `examples/ecommerce-zig/project.zig` binds it for the reference app |
| `src/framework/handler_dispatch_test.zig` | `HandlerDispatchType` over a `handlers` table as the scanner writes it (`testdata/binding/`): functions named otherwise than their phases, one operation across four files, two in one file, a skipped `[handle]`; what runs is what the table binds |
| `src/framework/testdata/binding/` | The fixture those tests and the scanner's test of the table read: handler files written as a developer writes them (`split_*.zig`, `pair.zig`), their project (`prelude.zig`), and the table the scanner writes over them (`handlers.zig`) |
| `src/framework/project.zig` | The types of a project's generated tables: `RouteType(Operation)`, `PrefetchSpec`/`QuerySpec`/`ParamSpec`, `routes_check`, `worker_timeouts_check` (each worker's timeout, `worker_timeouts_ms`, in range and whole ticks), `worker_failures_check` and `worker_operations_check` (each worker's failure operation and the operations its body names: operations of the project, mutations, not a worker, not a cron) and `cron_intervals_check` (each cron's interval, `cron_intervals_ms`: in range, whole ticks, at most `crons_max`, no route, a prefetch the server runs), and `operation_statuses_check` (each operation's statuses, `operation_statuses`: `ok` once, none twice, none for a worker). The project file imports nothing from the framework; its tables are functions that take these types |
| `src/framework/bench.zig` | Micro benchmarking harness — smoke/benchmark dual mode, matches TB's testing/bench.zig |
| `src/framework/migrations.zig` | The project's tables against the database's record: the limits, `Schema` (what the project file gives), what a database is to this server (`state_read`, `check`), every refusal in words (`refusal_write`), a migration as one transaction with its record (`transact`), its authorizer, and `script_apply`, which the build runs too (`Purpose.build` also refuses what SQLite does only on an empty table). Given a connection: does not know the storage |
| `src/framework/database_lock.zig` | One server per database: `flock` on `<db>.wal`, close-on-exec, tried for a second |
| `src/framework/panic.zig` | A panic or a fault stops the program within 5 s (`write_max_s`): a trace of the frame pointers, bounded, and alarm(2) behind it. In place of Zig 0.14.1's handler, whose trace on aarch64 Linux may never end. A root file takes it with `pub const panic` and `faults_install`: the server, the CLI, the fuzzers, `tiger-replay`; test binaries have Zig's. `docs/internal/decision-panic-stops.md` |
| `src/framework/panic_test.zig` | It, in child processes: a panic, a fault, a panic in a panic, a broken stack, a full pipe, a lock held; on aarch64 the first fails with Zig's own handler |
| `src/framework/sqlite.zig` | The one import of SQLite's header, and its error message |
| `src/framework/authorizer.zig` | What a handler's SQL may not do: `denied`, one function for the server's authorizer (`authorize` in `storage.zig`) and the build's (`annotation_queries.zig`), and what shows only when it runs, that it asked for the time or for randomness (`open`: the connection's watched clock; `functions_replace`; `refused`). A worker's SQL may ask |
| `src/framework/authorizer_test.zig` | Its tests on the server's storage: every form of `'now'`, each function by name, defaults and triggers, and SQLite's own list of functions that are not deterministic |
| `src/framework/storage.zig` | `SqliteStorageType(schema)` — SQLite backend with ReadView (prefetch) and WriteView (handle), prepared statements, WAL mode. Holds no tables of a project: a project's schema is a parameter (`examples/ecommerce-zig/project.zig` gives the shop's; null, for tests, makes no table and refuses nothing). A start opens it in steps (`open`, `check`, `settings_begin`, `migrate`, `ready`; `init` does all), with the log opened between them. Its tables of its own are the log's row (`LogIdentity`: lineage and marker) and `tiger_web_revoked` (`revoke_write`, `revoked_read`, `revoked_load`). For live updates: the tables each statement reads and writes, from SQLite's authorizer (`TableSet`, `TableNames`, 63 names and a shared bit), the commit that last wrote each table (`Commits`, moved after COMMIT returns), and `changes_check` once a tick (writes outside a transaction, and `PRAGMA data_version` for writes from another program) |
| `src/framework/html.zig` | HTML rendering primitives — `raw`, `escaped`, `uuid` building blocks used by handler render functions |
| `src/framework/supervisor.zig` | Sidecar process supervisor — spawn, monitor, restart. Each command is the server's child itself, its group's leader, so that its reap proves the death of the process that maps the shared memory; beside it the server forks a watcher, its second child, which joins the group, and only then lets the command execute (a byte on a pipe), and kills the group when its socket to the server closes (the server's death, however it dies) or the command exits (`OS.spawn`); the server reaps both, so a server that is PID 1 is left no zombie, and kills the group when the watcher ends alone (`reap_try`); the reap tells how the command ended (`Exit`: a start that failed is logged with its command, and its exec's errno). Each process is started with an id of its own (`TIGERWEB_PROCESS`, random); `kill_process(id)` kills the group of the process the server gave up on, and its leader by its pid, while that leader, the supervisor's child, is not reaped, and signals nothing for one reaped; the reap looks at an exit without reaping it (`OS.exit_peek`, waitid `WNOWAIT`), kills the group while the zombie pins its number, then reaps. `restart` replaces every process (`sidecars-restart`: kills each not killed yet, starts each at the tick after its reap, no backoff); `shutdown` kills each group and reaps it (SIGKILL, as Vortex's `LoggedProcess.terminate`). A process that exits before it paired (`notify_paired(id)`, from main.zig) and was not killed failed to start: the next start backs off, doubling up to 5 s. `SupervisorType(OS)`: its process calls (spawn, exit_peek, watcher_exit_peek, reap, signal_group, id_draw, SIGCHLD to its default) are the OS's, `OS` in a server, a table of processes in a test (`OSTest`; the simulation's `sim_os.zig`) |
| `src/framework/supervision.zig` | `SupervisionType(Server, Supervisor)` — the wiring between a server and its supervisor, run by main.zig and by the sidecar simulation's harness: the server told of each process started and reaped before it runs again, the pairings told to the supervisor, the server's kills carried out by id (`kills_carry_out`), `sidecars-restart` (`restart`) |
| `src/framework/admin.zig` | The admin socket, `/tmp/tiger_web_admin_<port>.sock`: its commands (`start_trace <bytes>`, `stop_trace`, `sidecars-restart`, `sidecars-status`, by which `dev` learns that a page can be served; `command_parse`), the server's side (`Socket`: up to 4 clients at once, each answered on its own, polled by main.zig's loop) and a client's (`request`, as `tiger-web dev` asks for `sidecars-restart`) |
| `src/framework/start_failure.zig` | The file a sidecar process that cannot start says why in (`TIGERWEB_START_FAILURE`, beside the socket): made at each start, read at its reap; the supervisor says one reason once (`failure_say`), and in one line a minute |
| `src/framework/trace_writer.zig` | Size-limited trace writer — wraps a file writer, stops at byte budget |

### Application: the binding (`src/`) and the shop (`examples/ecommerce-zig/`)

The shop (`examples/ecommerce-zig/`) is the **native Zig reference implementation**. `examples/ecommerce-zig/handlers/*.zig` is its handler set, scanned into `examples/ecommerce-zig/generated/manifest.json` + `examples/ecommerce-zig/generated/project.generated.zig` (operations, statuses, routes, server-side queries, native handler table) by the canonical CI scan. `examples/ecommerce-zig/project.zig` is the shop's root file; `src/app.zig` gives its generated names the framework's types. The shop is compiled as a module of its own, `project` (`project_add` in `build.zig`). Its files name the framework only as `@import("host").tiger_web` (the root file of whichever binary it is compiled into, which declares `tiger_web`), and everything else names the shop only as `@import("project")`. No file of one side imports a file of the other by path: a file cannot be in two modules. The shop's own tests run in a binary of their own (`shop-test`, part of `zig build unit-test`), where the shop is the root module and the server (`src/main.zig`) is the module it is compiled against. It doubles as the reference for benchmarks and simulation tests.

`examples/first-app/` is the app `docs/guide/your-first-app.md` and `pagination.md` build from the scaffold (`templates/ts`): the code in those guides is taken from it, which `docs_check.zig` checks, and `test-project` runs it. The scaffold and it are what people copy: keep them small.

`examples/ecommerce-ts/` is **the example**: the shop as a user of the framework writes it, in TypeScript over the sidecar. It grows with each feature (every lifecycle lands in the TypeScript SDK first; its three workers exist only there), and it is the end-to-end test of the SDK: `zig build test-project` runs it with the real sidecar, and the sidecar simulation (`test-sidecar`) is compiled from its generated project file. It scans via `tiger-web build` into its own `tigerweb/` directory — it does not touch `examples/ecommerce-zig/generated/` — and `tiger-web build` compiles its own server there (`tigerweb/bin/tiger-web`, not committed).

The two shops are not kept in sync (owner, 2026-12-10). Each owns its schema, handlers, routes and HTML; the Zig shop holds only what its tests and benchmarks use, so a feature added to the example is not written again in Zig. What must be the same between native and sidecar is the framework's behaviour, and framework tests prove it. See `docs/internal/decision-two-shops.md`.

A user of the framework sees "action" (`action.<name>(id, data)`, `ctx.action`, build errors, the guide); the source, the wire, the log, the manifest and the failure record say "operation", the same thing: `docs/internal/decision-action-at-the-edge.md`.

An application's own business rules go in its schema (CHECK, UNIQUE: a write that breaks one rolls its operation back, recorded with the constraint's name) and in `assert`s in its handlers; commit-time invariants, triggers and the rest were explored and not built. See `docs/internal/decision-application-rules.md`; for users, `docs/guide/where-a-rule-goes.md`.

**Entry & module roots**

| File | Role |
|---|---|
| `src/main.zig` | Entry point, GPA for init, CLI subcommands (start/trace/benchmark/schema/failures/replay), RunState event loop, the admin socket's commands (`framework/admin.zig`: the trace toggle, `sidecars-restart`), the supervisor's wiring (`framework/supervision.zig`: starts and reaps told to the server, kills by id, pairings; SIGTERM and SIGINT), runtime log level filtering |
| `src/server_arguments.zig` | The server's commands and flags: the structs `stdx.flags` parses, and the hand-written `--help`. Apart from `main.zig` so the reference page is written from them |
| `src/cli_arguments.zig` | The same for the CLI (`cli.zig`): `new`, `build`, `dev`, their help, and the names of the server's commands it passes on |
| `src/tiger_web.zig` | tiger-web public module root — re-export hub, vsr-style |
| `src/app.zig` | The binding for any project: derives `Operation`, `Status`, `Message`, `Storage`, the route table, the workers' timeouts (`worker_timeout_ticks`), their failure operations and named operations (`worker_failures`, `worker_operations`, `is_submitted`, `has_workers`; the project's limit is `route_body_max`, and a project with a worker's `body_max` is sized for its failure operation's data, `worker_failure_body_max`), the crons (`crons`, `cron_intervals_ticks`, `is_cron`), the live operations (`is_live`; one with a Zig handler is refused at compile time), the browser engine's build and pages (`engine_build`, `engine_page`: the seam the build fills, from the project file; a page of the engine is a sidecar's GET) and handler dispatch from the project's generated names, and wires them to the framework's comptime interface. Knows no particular project |
| `examples/ecommerce-zig/project.zig` | The shop: root of the reference app's project. Passes the scanner's generated names on, gives the shop's body limit and schema, and exports what the reference tests name (`message`, `sql`, `fuzz_messages`) |
| `examples/ecommerce-zig/prelude.zig` | Handler prelude — single import for everything a handler needs |

**Domain types & data**

| File | Role |
|---|---|
| `examples/ecommerce-zig/message.zig` | The shop's types: Product, ProductCollection, OrderRequest, …; binds the framework's `Message` to the app's operations and body limit; MessageResponse |
| `src/state_machine.zig` | `StateMachineType(Storage, Handlers)` — prefetch/commit pipeline, HandleResult, transaction boundaries; `resolve_identity` (a request's cookie to its visitor and user, or a new visitor; a session past 30 days, stamped ahead of the clock or revoked names nobody), the revocations' cache and the revoke's write, commit and sign-in stamp (`revoke_cutoff`, `revoke_write`, `revoke_committed`, `sign_in_stamp`); `now_ms`, the server's clock as of the last tick (an operation's time is its slot's, not this) |
| `examples/ecommerce-zig/sql.zig` | Shared SQL constants — single source of truth for write statements (INSERT/UPDATE per table) |
| `examples/ecommerce-zig/handlers/*.zig` | Per-operation handlers (23 of them) — `route`, `prefetch`, `handle`, `render` annotations scanned into `examples/ecommerce-zig/generated/project.generated.zig`, whose `handlers` table binds each phase to the function under its annotation |

**Sidecar & process lifecycle**

| File | Role |
|---|---|
| `src/zig_sidecar.zig` | Zig sidecar benchmark — measures pure IPC overhead (separate build target) |
| `src/schema_command.zig` | `tiger-web schema --db=<path> reset`: under the lock, the log cut to nothing (the file kept), the database and SQLite's two files deleted |
| `src/annotation_scanner.zig` | Annotation scanner — emits `project.generated.zig` (with `worker_timeouts_ms`, `worker_failures`, `worker_operations`, `cron_intervals_ms`, `live_operations`, `prefetch_keys`: each operation's prefetch keys in order, the names of a CALL's row sets, `operation_statuses`: the statuses of each handle) + `manifest.json` (with a worker's `timeout_ms`, `failed` and `operations`, a cron's `every_ms`, a route's `live`) from handler annotations |
| `src/annotation_binding.zig` | The function under an annotation, read once by the scanner's walk (`declaration_parse`): its name and its header and body as spans of the file (`Binding`), which every check of a phase's code reads; why a declaration is refused (`Refusal`: not a function, not exported, type parameters, no body, a value not a function, an arrow with no `;`, an arrow that returns one, a return type in braces), the one comment rule (`comment_refused`: under an annotation only its directives, `phase_directives`), and the phases each kind of operation has (`operation_kind`, `phase_need`, `phases_check`). Its own file because the scanner is near the blob limit |
| `src/annotation_body_checks.zig` | The scanner's checks that read a handler's body as code (the body and header spans of its binding), and the token reader they share (`CodeTokenIterator`): every use of `worker` (`worker_uses_check`) and of `action` (`operation_uses_check`: only `action.<name>(` in a worker's body; the old name `operation` imported from the SDK is `operation_renamed`), a worker's SQL one literal and a SELECT (`worker_reads_check`), `handle_may_write`, what a sidecar handler may not be or call (`declaration_async`, `nondeterminism_check`), what a sidecar's `prefetch` may be (`prefetch_declared`). Its own file because the scanner was near the blob limit |
| `src/annotation_handle_checks.zig` | A sidecar's `[handle]` read as statements, in one walk (`handle_read`): its own returns and the literal status of each, no refusal after a write, each write's rows, and that it ends by returning (`return_missing_check`). A render is read by the same walk (`render_read`): its own tests of `ctx.status` |
| `src/annotation_render_checks.zig` | A render held to its handle's statuses both ways: it covers each one returned (`render_status_missing`) and tests for no other (`render_status_unreturned`). A Zig render's arms are read by patterns, for the first alone |
| `src/annotation_handle_end.zig` | Whether a handle's body returns on every path (`body_ends`), read from its own words with a stack of open statements, no recursion: `if` needs its `else`, `switch` its `default`, `try` its `catch`; a loop never counts |
| `src/annotation_get_writes.zig` | A GET only reads: a route matched as a GET whose handle writes, dispatches or returns a `session` is refused where it does, the `// match` beside (`get_writes`); live routes too |
| `src/annotation_statuses.zig` | The project file's table of each operation's statuses (`operation_statuses`) |
| `src/client_engine.zig` | The engine's file, the one file a browser loads: the engine's modules (`packages/client/src/`, compiled into the build tool through `packages/client/kissly_engine_sources.zig`) joined with a project's table into one classic script, with no node, in the form and order of `packages/client/bundle.js`, byte for byte (`test-project` compares the two); an import is read from its module's own directory (`name_from`). `Joined.table_start` is where the table's text is in the file. Its digest is the build's stamp |
| `src/client_selector.zig` | A selector written as a literal in a render (`page.remove("...")`, `page.html(m, { append: "..." })`, read by `client_literals.zig`), checked at the build (`client_selector_invalid`): conservative, it refuses only what Chromium, Firefox and WebKit all refuse (empty, over `selector_max`, a control byte, a `)` or `]` that closes nothing, a string outside brackets, a character no selector holds, a combinator first, last or twice, an empty selector in a list, `#`, `.` or `:` with no name), and nothing inside brackets and parentheses, which CSS Syntax closes at the end; its cases written to `packages/vectors/selector_vectors.json`, which the browser tests run in all three |
| `src/client_engine_check.zig` | The engine's file parsed as a browser parses it, in the build, before it is served: the joined bytes, whole, given to node on its standard input twice at once: as the classic script it is served as, and as a module, whose grammar has no HTML comment and reserves `await` as the build's reader does; refused when either refuses. Node's words read into a line, a column and a message (`refusal_read`). The one check of client code by a real parser: `client_build.module_check` places a refusal at the piece it is in (`client_code_refused_by_browser`) or, outside every piece, against `tigerweb/kissly.generated.js` (`engine_file_refused`) |
| `src/client_assets.zig` | A project's own files (`assets/`), pure: each file's address (`/assets/<path>.<digest>.<extension>`), what a URL names as a browser resolves it (`target_of`), the paths of every literal of a handler file that name a file (`literal_read`: an attribute's value or each URL of a `srcset`, the CSS of a `<style>` or a `style` attribute, a string that is a whole path), and a stylesheet's references. Each is rewritten or refused: none that names `/assets/` at a path's root is left (`asset_path_built`, `asset_path_in_code`, `asset_path_left`, `asset_path_escaped`); an element's text and comments are exempt. Digests leaves first, a circle refused; the size in all is of the bytes served |
| `src/client_assets_css.zig` | Where CSS names a file, pure: every `<url>` and the string of `@import`, `image-set()` and `src()` (a reference), every other place that names `/assets/` (left), and the comments; names compared as CSS compares them |
| `src/css_tokenizer.zig` | The tokenizer of CSS Syntax Level 3, written from the standard's state machine: tokens with their places in the text and their values with escapes decoded. Held to css-parsing-tests' `component_value_list.json` (`src/testdata/css_component_value_list.json`, pinned by commit and SHA-256), any bytes read to the end |
| `src/annotation_migrations.zig` | The build's side of the project's tables: `schema.sql` and `migrations/` read, each run in a database in memory by the function a start runs (`migrations.script_apply`), the two compared by the tokens of each object's SQL and by every row's values, the REFERENCES checked for a parent, the one migration the build writes for the developer (a new column, only when it ran, its default passes its own CHECK and the two then agreed), what differs shown from both sides (`words_differ`, `rows_shown`, both bounded), the copies under `tigerweb/schema/` and the project file's text for them. Its words: `src/build_diagnostic_schema.zig` |
| `src/annotation_files.zig` | The build's side of the files a server serves: the project's `assets/` read without following a link (`assets_read`; an `assets` that is not a directory and a file that cannot be read are refusals, not errors), what is refused of them said against each file (`assets_report`), their served copies written under `tigerweb/assets/`, the engine's file written beside the project file (`tigerweb/kissly.generated.js`), and the project file's text for them: `engine_build` (the digest of that file), `engine_pages` (every operation with a GET route that a sidecar renders) and `files` (the table, each file embedded) |
| `src/annotation_queries.zig` | Every handler's SQL prepared by SQLite, never run, on the tables `schema.sql` makes (`annotation_migrations.Tables`), with foreign keys on and the server's refusals (`authorizer.zig`): `sql_column_unknown` and `sql_table_unknown` (a near name only when SQLite prepares the statement with it, the columns the table has and the migration that last changed it, the place in the newest migration that took a name away), `sql_not_prepared` (SQLite's words; a view or a trigger that is itself wrong is said), `sql_values_count` (a sidecar's call, when its text says how many values it gives: `annotation_sql.values_count`). A Zig handler's SQL is read where it is written at the call, not where a constant names it |
| `src/annotation_sql.zig` | A sidecar's SQL as the run time runs it: the literal at each call of `db.query`, `db.queryAll` and `db.execute` read in any quote, escapes and a template's line breaks decoded (`literal_read`, `CallIterator`), checked against its phase (`calls_check`: `sql_not_literal`, `sql_too_long`, `write_replace`, a read or a write), and a statement by its words (`statement_read`: the verb past `WITH`, an INSERT's conflict clause and rows). Every check that needs a sidecar's SQL reads it here: the one-trip queries, the rows a write says, a worker's reads |

**Tracing & observability**

| File | Role |
|---|---|
| `src/trace.zig` | Trace engine — start/stop/cancel spans, gauge/count metrics, Chrome Tracing JSON output. Copied from TB's `src/trace.zig` with surgical edits |
| `src/trace_event.zig` | Trace event definitions — 7 boundary events, EventTracing/EventTiming/EventMetric. Imports domain types directly |

**Tests, sim, fuzz**

| File | Role |
|---|---|
| `src/sim.zig` | Simulation tests (addTest) — `SimIO` + `SqliteStorage(:memory:)` with PRNG-driven fault injection, seeded via `from_seed_testing()` |
| `src/sim_io.zig` | Simulated IO — deterministic replacement for the real IO, shared with sim_sidecar |
| `src/sim_connection_streams.zig` | The connection's side of a stream, driven with `SimIO` and no server: its chunked events and heartbeats, the receive it keeps armed, its end from either side, and a refusal. After every stream the connection is free, told closed once, and holds no completion |
| `src/sim_sidecar.zig` | Sidecar simulation's test root — imports the subject files below. Its project is the TypeScript example's (`examples/ecommerce-ts/tigerweb/project.generated.zig`), not the shop: every request goes to the simulated sidecar, but for one operation |
| `src/sim_sidecar_harness.zig` | The simulated sidecar (builds CALL/RESULT frames in Zig), `TestHarness`, and the helpers more than one subject's tests use. The request and worker processes are the children of a real supervisor (`SupervisorType(SimOS)`), wired to the server as main.zig wires it (`supervision.zig`): the server's kills are carried out against the simulated OS, a process killed ends and its socket closes, a place started again is a new process with a new id (`actors_follow`); `supervised = false` for a server whose sidecars someone else runs |
| `src/sim_os.zig` | `SimOS` — a simulated OS for the supervisor: a table of processes that gives a freed pid to the next process at once (lowest first), reaps what is not the supervisor's child as it exits, and keeps a pid and a group's number while POSIX does; every signal checked as sent (the leader an unreaped child of the supervisor, nothing reached outside its instance); descendants, strangers, exits and a process that leaves its group, for the tests and the fuzzer |
| `src/sim_sidecar_lifecycle.zig` | Sidecar sim tests: the sidecar's connection and processes — READY, disconnects, restarts, timeouts, pacing |
| `src/sim_sidecar_round_trips.zig` | Sidecar sim tests: 1-RT predictions and reroutes, 2-RT declarations, body limits, prefetch queries that fail |
| `src/sim_sidecar_concurrency.zig` | Sidecar sim tests: requests in flight at once — slots, the mutation turn, the queue's deadline, requests written together on one connection answered in order |
| `src/sim_sidecar_answers.zig` | Sidecar sim tests: the handle answer — writes, its limits, pages and the large-response pool |
| `src/sim_sidecar_workers.zig` | Sidecar sim tests: workers a sidecar's handle dispatches — lifecycle, recovery from the log, timeouts (each worker's own), processes |
| `src/sim_sidecar_cron.zig` | Sidecar sim tests: crons — when a run starts and what it is given, what it commits, the mutation turn and slots, the order after submitted operations, failures and backoff, refusals for room |
| `src/sim_sidecar_sessions.zig` | Sidecar sim tests: sessions — the visitor and user each CALL names, new visitors and forged cookies, sign-in and sign-out set after the commit and not on failure, refusals (user zero, a submitted operation's or cron's), the identity kept across a wait for the mutation turn |
| `src/sim_sidecar_native.zig` | Sidecar sim tests: the one operation with a Zig handle — its worker dispatches and writes, held to a sidecar's rules |
| `src/memory_snapshot_test.zig` | What a slot, a connection and the example's production server hold in memory, in bytes, each with the limits it follows from, and the total at 4, 8 and 32 slots. A test binary of its own under `test-sidecar`; `SNAP_UPDATE=1 ./zig/zig build test-sidecar` writes it again; `docs/internal/decision-bounded-work.md` |
| `src/sim_sidecar_sql_values.zig` | Sidecar sim tests: SQL a sidecar sends that cannot be run as given, values over the row format's limits |
| `src/sim_sidecar_random.zig` | Sidecar sim tests: the handlers' randomness — every CALL of an operation (one trip, two, a reroute) carries one seed and two operations two; the seed is the HMAC of the failure page's reference under the key; a native handle and render draw from it; a completion and a cron's run have their own; a request that waits for the mutation turn before its slot takes a new seed, one that waits in its slot keeps it |
| `src/sim_sidecar_failures.zig` | Sidecar sim tests: the failure record — the reference on the page, in the log lines and in the record; a record per failed request with its cause, stage and outcome, and its frames with inputs kept; a success, and a failure answered before a slot is taken, leave none; a worker's run that threw, returned too much, asked too many queries, passed its deadline or lost its process (one record per run), and an operation a worker's run submitted that does not commit |
| `src/sim_sidecar_calls.zig` | Sidecar sim tests: call records (`--failures-calls`) — one per CALL answered, its frames byte for byte: one trip, two trips and a reroute (two records under one reference), a submitted operation, a cron's run, a stream's re-render; none without the flag; a failed CALL in its failure's record only; the per-tick bound; each record names the fingerprint of the process that answered it |
| `src/sim_sidecar_engine.zig` | Sidecar sim tests: the browser engine's answers. A call is one `kissly` event, its items apart and in order, its js and signals delivered (the same list to a navigation without the engine refused); a navigation of an engine's page is its document with the answer script (`live` for a live page) and the policy; an answer too large is refused before any write; the notices (another build or none, no route, a failure); an engine stream's events, its unchanged render sending nothing, its end with the terminating chunk, its key's replacement, the refusal for room with retry and terminating chunk; a replacement that fails (a throw, no sidecar, the time limit, a second request of the key) leaving the old stream drawing; a live call (an order) that fails answered with the notice and the terminating chunk, the page's own stream still told to ask again |
| `src/sim_sidecar_streams.zig` | Sidecar sim tests: streams of live updates. The engine's stream request to a live operation takes a place or is refused with a retry, and its request is the first render. The stream is kept with heartbeats until it lives its time, its client goes away or its visitor's session changes. A write to a table its page read renders it again (one and two trips; an unchanged page is not sent; a failure sends nothing and backs off; round robin, the gap, waiting behind a connection unless overdue, never during a send; a write during a re-render). Its clients are `SimIO`'s small ones |
| `src/sim_sidecar_files.zig` | Sidecar sim tests: the files the server serves from its binary (the simulation's project declares eight, from no bytes to 4 MiB, three at one send's size and a byte to either side). Each whole, byte for byte, at every split the socket makes; a slow reader; a client that leaves in the middle; requests pipelined behind a file and behind a handler's page; HEAD; a request that closes; with no sidecar and with requests waiting for one; what is not a file (another digest, a query, the plain path, a POST); a turn of the loop sends a file's pieces, never the file |
| `src/sim_sidecar_project.zig` | That project's root: the example's generated names, with one operation (`cancel_order`) given a native handler that dispatches a worker, for the "native worker" tests, a second cron (`list_items`, every 2 minutes) beside the example's, for the cron tests, a read-modify-write mode of the native handler for `mutation_turn_fuzz.zig`, and three reads made live (`get_order`, `get_collection` for the stream tests, `get_product_inventory` for that fuzzer's streams) |
| `src/annotation_scanner_test.zig` | The annotation scanner's tests (and its body checks'), apart from the scanner (`state_machine_test.zig`'s shape): together they passed the 256 KiB blob limit |
| `src/annotation_binding_test.zig` | The binding's tests: what each declaration under an annotation is bound as (its spans) or why it is refused, what the walk refuses between an annotation and its function, and the phases each kind of operation must have |
| `src/project_tests_binding.zig` | End to end, in `test-project`'s binary: under `dev` with the real sidecar, phases named otherwise than `route`, `prefetch`, `handle`, `render`, two operations in one file and one across two files each answer with their own page and write; `build` refuses, saying why, what it cannot bind |
| `src/project_tests_build_digest.zig` | End to end, in `test-project`'s binary: a built server refuses a sidecar whose `handlers.generated.ts` is from another build of the same operations (the log says `sidecar: build mismatch`, requests are answered that nothing was applied), and pairs once the table of its own build is back |
| `src/state_machine_test.zig` | Hand-written state-machine scenario tests (TB-shape, ~34 tests) |
| `src/wal_test.zig` | WAL integration tests — instantiates WalType with domain types |
| `src/wal_recovery_test.zig` | What a start does with a log and the database's word about it: lineage, marker, entries set aside (stopped after each step), refusals. Real files, and SQLite for `Wal.open` |
| `src/wal_testing.zig` | For tests, fuzzers and benchmarks that write a log without a database: the marker held in memory, appends in a server's order |
| `src/worker_integration_test.zig` | Worker integration — exercises the full lifecycle: dispatch, run, the submitted operation's commit |
| `src/project_tests_call_text.zig` | End to end, in `test-project`'s binary: a recorded CALL exported as text, run unchanged (the decoded answer the recorded one), its body edited (another status), a row edited (another page), told to throw (exit 1, the stack), each refusal, and every CALL of the session exported |
| `src/project_tests_accounts.zig` | End to end, in `test-project`'s binary: two emails sign up on one browser, each an account with an id of its own, and each signs in again as itself |
| `src/project_tests_assert.zig` | End to end, in `test-project`'s binary: a failed `assert`, caught by the handler and by a worker, names its line on the page, in the log and in the record, and replays the same; the server started with another `TZ`, dates are UTC's in a handler, a worker and replay |
| `src/project_tests_handle_answers.zig` | End to end, in `test-project`'s binary: the build refuses a handle that can end without a status and a GET that dispatches; behind it, under `dev`, an answer with no status, one the build did not read, and a GET that signs out each fail, nothing saved, the page saying why |
| `src/framework/migrations_test.zig` | The migrations' tests: every refusal word for word with the database's bytes unchanged, what a migration may not run, tables made again, a start stopped at each step (`Stop`), the disk full, the settings a migration runs under |
| `src/annotation_queries_test.zig` | The build's check of handlers' SQL: a project with each mistake and the exact place and words, SQL the server runs that must not be refused, what another check refuses said once, several mistakes in one build |
| `src/annotation_migrations_test.zig` | The build's side: a case for every refusal of `schema.sql` and `migrations/`, the statement offered only when it was run and the two then agreed, what is shown of two that differ, the token comparison's pairs, both shops |
| `src/project_tests_migrations.zig` | End to end, in `test-project`'s binary: a column added under `dev` as the guide says (the build's refusal, the migration applied when saved, a changed one refused while `dev` waits); a second server on a database refused, and a killed one leaves it free; a server killed in a migration; a worker pending across one; the Dockerfile's command |
| `src/project_tests_dev_refusal.zig` | End to end, in `test-project`'s binary: a build refused during `dev` is said, the server `dev` started still answers, the next edit is built, and when `dev` ends no process of the project is left; a file renamed into `assets/`, a directory made after `dev` started, is built for. The scanner returns `error.BuildRefused`; nothing below a program's entry file ends the process (`tidy_process_exit`) |
| `src/project_tests_assets.zig` | End to end, in `test-project`'s binary: a scaffolded project with a stylesheet that names a font and a page with none of the client's syntax. The page names the stylesheet at its address and the stylesheet the font at its, each address the digest of the bytes served, the plain paths unmapped; a byte of the font changed gives all three new addresses; a file of an unknown extension stops the build by name, and so do an `assets` that is a link and a file that cannot be read, with no stack trace; every file answer says `nosniff` and `Content-Security-Policy: sandbox`; a server whose embedded file was changed does not start |
| `src/project_tests_client.zig` | End to end, in `test-project`'s binary: a page that writes the client's syntax runs from the rewritten copy and replays; and one page with a signals script, a handler, bindings and a call of a write operation, on the built server with the real sidecar, by plain HTTP (the document, the engine's file at the address the page names, the engine's call and its event) and then in a real browser (`packages/client/test/project_page.js`, headless Chromium; no browser is a failure) |
| `src/project_tests_first_app.zig` | A developer's first hour, in `test-project`'s binary: what `tiger-web new` writes, untouched, then `examples/first-app` on the same database, each in a browser (`packages/client/test/first_app_page.js`); and that `dev` says it runs, or that a file was reloaded, only when a page can be served, and says when the handlers failed to start or are slow |
| `src/project_tests_items.zig` | The two actions and the table the tests' project (`project_scaffold`) has in place of the scaffold's, which only a browser can use |
| `src/project_tests_sql_effects.zig` | End to end, in `test-project`'s binary: a TypeScript handler that gives a request's text to SQLite's `date` and `unixepoch`; the text `now` fails the action in its query and in its write, nothing changed, and the failure page says what to write |
| `src/project_tests_query_param.zig` | End to end, in `test-project`'s binary: a `// query` parameter `route` passes on (as it is, `??`, `||`) takes one trip (one CALL a request, in the call records), and its page is byte for byte the one a copy taking two trips gives, for `+`, escapes, a bare `%`, a repeated name, a value not UTF-8; the example's `list_products` the same; a query not ASCII or too long takes two |
| `src/integration_tests.zig` | TB-shape binary smoke — spawns `./tiger-web`, asserts boots/listens/serves. Wired as `zig build test-integration` |
| `src/tiger_unit_tests.zig` | Aggregated unit-test binary — single executable with every test block, kcov-attachable. Run by `zig build unit-test`: it is where every file that reaches a project is tested |
| `src/fuzz_tests.zig` | Fuzz test dispatcher, matches TB's fuzz_tests.zig. Built twice: `tiger-fuzz` with the shop, `tiger-fuzz-sidecar` with the sidecar simulation's project; `zig build fuzz -- <fuzzer>` runs the binary that holds it |
| `src/fuzz_lib.zig` | Shared fuzz utilities — `FuzzArgs` struct, `random_enum_weights`, matches TB's testing/fuzz.zig |
| `src/fuzz_io.zig` | FuzzIO — synthetic IO for deterministic fuzzing |
| `src/fuzzers.zig` | Single source of truth for the real fuzzer set, comptime-validated against `fuzz_tests.zig` and `cfo.zig` |
| `examples/ecommerce-zig/fuzz_messages.zig` | The shop's message generators for fuzzing — random and invalid bodies of its request types, id pools — and `fuzz_hooks`: per native operation, its handler's `gen_fuzz_message` (`gen`) and, for a struct body, its `input_valid`, which `fuzz.zig` and `state_machine.input_valid` read (`fuzz.zig` refuses at compile time a native operation without an entry) |
| `src/fuzz.zig` | State machine fuzzer — bypasses HTTP, calls prefetch/commit directly |
| `src/codec_fuzz.zig` | HTTP parser + route translator boundary fuzzer — random/mostly-valid/boundary input modes |
| `src/render_fuzz.zig` | `encode_response` boundary fuzzer, a navigation's answers — wire-layout invariants, header injection check |
| `src/json_validate_fuzz.zig` | JSON check fuzzer — `json_validate.zig` against `std.json` on random bytes, built documents (damaged or not) and documents at the depth limit and one past it: `any` agrees with `std.json.validate` within the depth, a shape it takes `std.json` parses to that shape, and an undamaged built document's verdict is exact |
| `src/row_format_fuzz.zig` | Row format fuzzer — random row sets through serialize/deserialize round-trip |
| `src/message_bus_fuzz.zig` | Message bus transport fuzzer |
| `src/cron_fuzz.zig` | Cron schedule fuzzer — `cron.zig`'s schedule against a model in absolute 64-bit time, random ticks and outcomes, starting near the tick counter's wrap |
| `src/migrations_fuzz.zig` | Migrations fuzzer — a project's history of random migrations and starts of its builds on one database (newer, older, edited, renamed; migrations that fail; tables, rows and the record changed by hand; a process death at every step, by a copy of the files), against a second database that is given the same SQL and nothing else |
| `src/failure_record_fuzz.zig` | Failure record fuzzer — random records written (with and without frames, round the ring, past a tick's most), the file damaged (torn writes, slot headers zeroed, random or copied, cut short, its header damaged), then read and opened: nothing crashes, no record the writer did not write is returned, every undamaged record is returned exactly with its frames when they are whole, and `open` finds the newest (or moves a damaged file aside) |
| `src/call_text_fuzz.zig` | CALL text fuzzer (in `tiger-fuzz`, on `call_text.TestProject`: the shop sends no CALL) — random CALLs of every kind and cell type written as text and read back to the same bytes; damaged frames refused or written exactly; damaged texts refused or encoded to a frame that is written exactly |
| `src/live_fuzz.zig` | Live streams fuzzer — `live.zig`'s bookkeeping against a model of its rules in absolute 64-bit time, starting near the tick counter's wrap. Each step opens, closes, commits, renders, sends or ends streams, and the machine's state must equal the model's after it |
| `src/files_fuzz.zig` | Files fuzzer (in `tiger-fuzz-sidecar`) — a few clients ask for files, HEADs, addresses that name no file and a handler's page, pipelined or one by one, while sends are partial or fail and clients stall or leave. Every byte a client reads is the next byte of the answers it is owed; the server closes only after an answer that says so or a failed send; at the end no answer on a kept connection is missing. Its expected headers are written out in the fuzzer, not taken from the server's; requests carry queries and bodies, files sit at one send's size and a byte to either side, and tables of no file and one file are checked |
| `src/prefetch_params_fuzz.zig` | Fuzzer of the parameters a native prefetch's queries are given (`framework/prefetch_params.zig`): bodies, query strings and path parameters made of JSON's pieces, cut anywhere; nothing panics, a result is within the buffer and well formed, a text read from the body is a slice of it, a string field written is read back exactly |
| `src/worker_dispatch_fuzz.zig` | Worker dispatch boundary fuzzer — malformed RESULTs, bad CRC, wrong request_ids |
| `src/replay.zig` | WAL replay tool — verify, inspect, query, replay operations |
| `src/failures_command.zig` | `tiger-web failures <db> [<reference>] [--calls] [--call=<n>] [--raw]` — the failures listed newest first (`--calls`: the call records too), or every record of a reference in full by it or a prefix of 8 or more digits, its CALL and answer decoded, the handlers' fingerprint short; `--raw` writes one record's frames (`--call` picks it when there are several); `--export=<file>` copies a reference's records to a new file of the same format (`export_records`); `--export=<file>.json` writes one record's CALL as text (`call_text.zig`). The answers' decoding and comparison replay uses (`answer_decode`, `answers_compare`). Only reads; needs no project (an operation's name when the registry is the binary's) |
| `src/call_text.zig` | A CALL as text: one CALL frame as JSON a developer reads, edits and runs (`CallTextType(Project)`, `ProjectType(App)`). `call_decode` (frame to `Call`, every byte accounted for), `call_check` (the server's limits on its own CALLs, and the kinds each operation's role is given), `text_write` / `text_read` (strict: unknown, missing or repeated fields refused, naming the field), `call_encode` (the server's builders: `HandleRenderType.build_frame`, `build_submitted_prefetch_args`, `build_route_prefetch_args`). `export_text` asserts the text encodes back to the frame; `import_frame` reads outside input, at most `text_size_max`. Row sets named by `App.prefetch_keys` |
| `src/replay_command.zig` | `tiger-web replay [--call=<n>] <db or file> [<reference>]` — checks each record (refusals: worker run, protocol, registry, native Zig, no frames, damaged), starts the handlers' command (`--handlers`, `sh -c`) with two pipes, checks its READY, sends each CALL, and compares the answer with the recorded one: same, or the difference decoded, said with whether the handlers are the ones recorded (`Code`: the record's fingerprint against the READY's). Exit 0 same, 1 different, 2 refused. Opens no database. `replay <file>.json` (`run_text`): a CALL as text, encoded by `call_text.zig`, given to the handlers and its answer decoded, nothing compared (0 answered, 1 refused by the handlers, 2 the file refused). `--all` (`run_all`): every record, oldest first, each CALL in a process of its own (`all_processes_max` started at once), output held back, given `all_call_timeout_ms` (10 s) to answer or its process group is killed and it is said as a difference; each process's group is killed at its end and waited for whole, replay the reaper of its orphans (`group_reap`, Linux); a record that cannot be replayed is skipped and counted by reason (`Unreplayable`); a line and the decoded difference for each of the first `all_differences_shown_max` that differ, then the counts, the differences split by the same code and changed code |
| `src/sidecar_answer_fuzz.zig` | A sidecar's answers, any bytes, through the whole server (in `tiger-fuzz-sidecar`): each is refused whole, changing nothing, or applied exactly, a render's items too (a page split into html items, their limits, kinds, bytes and JSON; a valid js or signals item fails, nothing applied; now and then a request's RESULT sent on the process's control socket instead, which ends its connection, nothing applied); each request sends a valid, forged or no cookie, and the CALLs' visitor and user and the response's cookie are checked |
| `src/mutation_turn_fuzz.zig` | The mutation turn (in `tiger-fuzz-sidecar`): many read-modify-write mutations in flight on one trip, two trips and the native path, beside reads, answered in random order, with faults; the log's entries replayed in order into a serial model and compared with the database after each commit; exactly once for requests told they applied, never for those told nothing changed. Watchers keep streams open on one account each, with a visitor of their own: every event is that account's page in a state the model had, for that visitor, never older than the last nor equal to it, and when nothing more commits each watcher's last event is the last state's page |
| `src/worker_lifecycle_fuzz.zig` | Workers' lives through the whole server (in `tiger-fuzz-sidecar`, on the sidecar simulation's harness, which calls it after every tick): requests that dispatch workers, worker processes that query, name an operation or none, throw, answer bytes no host writes, fall silent past their deadline or die, and answer a stop; submitted operations that commit or fail; request-process deaths, deploys (a request process with other code), restarts from the log, deaths at a COMMIT and right after an entry 5, and a log that stops taking writes. A model of every dispatch, checked after every tick: one terminal entry each, of the kind its end calls for (I1), one run (I2), its end as answered and as the log holds it (I3), one slot at a time and a cause behind every submission let go (I4), its failure recorded in the database exactly once, by entry 4 (I5), the failure operation's body byte for byte with what was named (I6), one run per process and none freed while its function may run (I7, I8) |
| `src/supervisor_fuzz.zig` | The sidecar processes' lives against a machine that reuses pids at once (in `tiger-fuzz-sidecar`, on the harness): worker processes that connect from the supervisor's child or what it started, lie in READY (another's id, one reaped, one never given, the other role, from outside their group), exit with a stranger taking their pid before the close is read, leaders that exit while what they started runs on, broken sockets, request process deaths, `sidecars-restart`, failed spawns, restarts. Checked: no signal reaches a group whose leader is not the supervisor's unreaped child nor a process outside it (K1, in `SimOS`); each kill asked is one signal, or none for a process reaped (K2); no worker slot freed while a process of its instance runs (K3); no process pairs outside its group, no lie pairs (K4); no member outlives its leader's reap (K5) |
| `src/json_check_fuzz.zig` | JSON check fuzzer — random JSON (deep nesting, escapes, numbers, UTF-8) and damaged copies of it, `json_check.valid` against `std.json` as the oracle |
| `src/replay_fuzz.zig` | Replay round-trip fuzzer — WAL serialization boundary verification |
| `src/wal_recovery_fuzz.zig` | Recovery fuzzer — transactions on SQLite and the log file under process deaths, a log that stops (a worker entry it cannot take is not committed), machine failures, restored copies, foreign logs and interrupted recovery, with runs' ends (entry 5) read back; the database is the oracle |

**Benchmarks**

| File | Role |
|---|---|
| `src/state_machine_benchmark.zig` | Pipeline-tier — per-operation prefetch/commit throughput, regression detector |
| `src/aegis_checksum_benchmark.zig` | Primitive-tier — Aegis-128L MAC (WAL hash chain) throughput |
| `src/crc_frame_benchmark.zig` | Primitive-tier — SHM frame CRC32 across canonical payload sizes, cross-language pair-assertion |
| `src/hmac_session_benchmark.zig` | Primitive-tier — session cookie HMAC-SHA256 verify throughput |
| `src/wal_parse_benchmark.zig` | Primitive-tier — WAL body parse (skip_writes_section + parse_one_dispatch) throughput |
| `src/route_match_benchmark.zig` | Primitive-tier — full route-table iteration + `parse.match_route` throughput |
| `src/benchmark_driver.zig` | `tiger-web benchmark` CLI — closed-loop HTTP load generator (SLA-tier) |
| `examples/ecommerce-zig/benchmark_load.zig` | SLA-tier HTTP load generator (closed-loop) for the shop's requests — part of the shop's project; `benchmark_driver.zig` takes it from the project |

**Tooling**

| File | Role |
|---|---|
| `src/shell.zig` | In-process sh+coreutils combo — exec, exec_stdout, spawn_server_read_port |
| `cli.zig` | The `tiger-web` CLI, the program that is handed out (repository root, because it embeds packages/ and templates/): `new`, `build` (scan, generate, compile the project's server to `tigerweb/bin/tiger-web`), `dev` (Debug server as a child process, started as `start ... -- sh -c <start hook>` so that it starts and kills the sidecar and the worker processes; watch; reload: `sidecars-restart` on its admin socket for a handler's body, the server rebuilt and started again otherwise, a save of `schema.sql` or a migration included; a server that refuses to start is waited out until the next save; what the server and its processes write to stdout forwarded). Holds no server of its own: `start`, `trace`, `schema`, `failures`, `replay`, `benchmark` are passed on (`exec`) to the server the project built (`replay` with the SDK's command as `--handlers`). Installed as `zig-out/dist/tiger-web`; `zig-out/bin/tiger-web` is the reference app's server |
| `build_project.zig` | Builds one project's server. Imported by `build.zig` for every server build, and run as the build file on a user's machine by the CLI |
| `src/toolchain.zig` | What the CLI needs on a user's machine: the pinned compiler (downloaded, hash-checked) and the framework source, in the user's cache directory; runs the server build |
| `src/dev_machine.zig` | Whether `dev` can work here, asked before it builds: a project in a folder shared with Windows or macOS (the file system's name in mountinfo), WSL 1, a kernel with no io_uring, io_uring turned off or blocked. The words of each refusal |
| `src/source_archive.zig` | Build-time tool: packs the files the server imports into the archive the CLI carries. No list to maintain |
| `src/reference.zig` | `zig build reference`: writes `docs/guide/reference-cli.md` (every command and flag, from the argument structs and the help as printed) and `docs/guide/reference-limits.md` (`framework/limits.zig`). When compiled it checks every flag is named in its program's help and the help names no flag that is not parsed. `ci -- scan` fails when a page is stale; `site/build.py` includes both in the website |
| `src/docs_check.zig` | `zig build docs-check`, run by `tidy`: every `--flag`, `error[name]` and number with a unit in `docs/guide` and `site/docs` exists in the code (flags, `build_diagnostic.Kind`, the limits' table), or an error names the file and line. What is not the framework's (another program's flag, a measurement) is listed there with what it is, and a list entry no page meets is an error too |
| `src/copyhound.zig` | TigerBeetle's reader of LLVM IR: large copies, and the size of functions. Ours: `writes`, the fills (`memset`) and moves too. `zig build -Demit-llvm-ir` installs a server's IR |
| `src/write_ledger.zig` | The write ledger's gate (`zig build ledger`): what `copyhound writes` found in the example's production server against `src/write_ledger.txt`, each line with a reason that begins with when it runs (`startup`, `command`, `failure`, `crash`, `worker`, `request`); `docs/internal/decision-bounded-work.md` |
| `src/scripts.zig` | Automation scripts dispatcher root — invoked via `zig build scripts` |
| `src/tidy.zig` | Sole mechanical-discipline checker — banned patterns, line length, dead code, defer newlines, benchmark discipline. For `.rs`: 100 columns, no trailing whitespace, the reminders (and `dbg!`, `todo!`, `unimplemented!`), and `deny(unsafe_code)` lifted only by a file in `rust_unsafe_files` (rustc and clippy hold the rest: `unsafe` itself, its `// SAFETY:`, rustfmt, 70 lines). Wired to `zig build tidy`, run from `ci -- smoke` |

### Scripts (`src/scripts/`) — CI gates, devhub uploader, perf

| File | Role |
|---|---|
| `src/scripts/cfo.zig` | Continuous Fuzzing Orchestrator — picks fuzzers from `Fuzzer` enum (cross-checked against `src/fuzzers.zig` at comptime), runs continuously, reports seeds |
| `src/scripts/devhub.zig` | Per-commit metrics + coverage uploader to `tiger-web-devhubdb` Pages site; iterates over `src/fuzzers.zig` for kcov coverage |
| `src/scripts/seeds.zig` | The seeded tests (`test`, `test-sidecar`, `unit-test`) from many seeds: `zig build scripts -- seeds [--budget=30m] [--runs=<n>] [--only=sim]`. Prints each seed that failed with the command that runs it again. Run every night by `.github/workflows/seeds.yml`, which is what finds a failure one seed in a thousand meets; a gate run draws one seed |
| `src/scripts/ci.zig` | CI driver — orchestrates `zig build ci -- {smoke,test,fuzz,clients}` modes |
| `src/scripts/bench_calibrate.zig` | Recalibrate budgets in `*_benchmark.zig` from a fresh measurement |
| `src/scripts/compare.zig` | `zig build scripts -- compare`: the example's server at the last commit measured and in the working tree, run in turn through the real sidecar on pinned cores, medians of five; the verdict and the line in `docs/internal/throughput-log.md` |
| `src/scripts/perf.zig` | `perf record` driver for hot-path profiling |
| `src/scripts/test_rust.sh` | `zig build test-rust` and CI's rust job (x86-64 and arm64): the pinned rustc or a failure, then `cargo fmt --check`, `cargo clippy --all-targets -D warnings` and `cargo test`, offline and locked, with RUSTFLAGS and compiler wrappers shut out, output under `.zig-cache/kissly-target` |

### Source-level discipline files (`src/`) — TB-style mechanical lints

| File | Role |
|---|---|
| `src/tidy.zig` | Sole mechanical-discipline checker (subsumes prior style_check/bench_check/metrics/coverage scripts). Run via `zig build tidy`. Includes benchmark discipline (every `*_benchmark.zig` references budgets doc + calls `assert_budget`) |
| `src/fuzzers.zig` | Single source of truth for the real-fuzzer name list. Comptime-validated against `fuzz_tests.zig:Fuzzers` and `cfo.zig:Fuzzer` |

## Conventions

Follow TigerBeetle style. Reference repo: `/home/walker/Documents/personal/tigerbeetle`

- **Assertions over error handling** — use `assert` for invariants, not `if/else` error paths
- **No allocations in hot paths** — all buffers are fixed-size, allocated at init
- **GPA for init, page_allocator only for thread-safe contexts** — `page_allocator` wastes 4KB per small alloc (`dupeZ` on "node" = full page). Use `GeneralPurposeAllocator` for all init-time allocations (Server, Tracer, Supervisor, wire_sidecar). `page_allocator` is only correct when thread safety is required and alloc sizes are page-aligned. One GPA in `main.zig`, passed to everything that allocates at startup
- **No `std.fmt` in hot paths** — use hand-rolled formatters (see `format_u32`, `crc32_hex`)
- **IO callbacks only update state** — they never call into the application; the server tick drives transitions
- **PRNG-driven fuzz tests** — use `splitmix64`, not `std.testing.fuzz`; deterministic seeds for reproducibility
- **Sim tests exercise the full stack** — `sim.zig` uses `SimIO` to inject faults (partial sends, disconnects) through the real connection/server code
- **`comptime` over runtime** — prefer compile-time computation where possible
- **Flat module structure** — no subdirectories, each `.zig` file is a self-contained module

## Assertion Anatomy (TigerBeetle Style)

Three primitives:
- **`assert()`** — programming invariant; if this fails, our code has a bug
- **`@panic(msg)`** — unrecoverable corruption; crash immediately (checksum failures, data corruption)
- **`unreachable`** — code path the type system or control flow guarantees is dead (exhaustive switches, infallible syscalls)

`maybe()` is the dual of `assert`: documents that a condition is non-deterministic (sometimes true, sometimes false) and that's fine. Pure documentation, compiles to a tautology.

### Assertion Placement — Validate at the Boundary, Trust Inside

Three layers, each with a different trust model:

1. **Boundary (public entry)** — assert/validate all inputs. This is the gate. `execute()` asserts `key.len > 0`, `value.len <= value_max`, `prefetched.slot < capacity`.
2. **Inner (private)** — trust the boundary. Only assert **stored data integrity** from a different code path (pair assertions that catch corruption). `execute_get` asserts `entry.key_len > 0` because that checks data written by `execute_put`, not the input it just received.
3. **IO layer** — pure mechanics. No input validation. Trusts the caller owns the fd/buffer. Asserts only completion lifecycle (`operation == .none` before submit).

**Never re-check what the caller or callee just proved.** If `encode_response` asserts `buf.len >= send_buf_max`, the caller doesn't re-assert `send_len <= send_buf.len`. If `execute()` proved `value.len > 0`, `execute_put` doesn't re-assert `entry.value_len > 0` after writing it.

**Pair assertions are the exception** — they check the same property from a *different data path*. `on_accept` asserts `fd > 0` (where fds are born), `close_dead` asserts `fd > 0` (where fds die). `execute_put` writes entries, `execute_get` asserts they're valid. These catch corruption that flows between code paths.

### Practices

- **2+ assertions per function** on average
- **Split compound assertions** — `assert(a); assert(b);` not `assert(a and b);`
- **Assert both positive and negative space** — what should hold AND what shouldn't
- **Single-line implication assertions** — `if (a) assert(b);`
- **Pair assertions** — enforce the same property from two different code paths
- **`comptime { assert(...) }` blocks** for config/constant validation
- **`defer self.invariants()`** in tick loops to cross-check structural invariants after every tick
- **IO callbacks assert expected state** before updating it

### Cost discipline (TB pattern, formalized 2026-05-05)

Assertions divide into two cost classes. Production performance hangs on respecting the split.

**Cheap, unconditional asserts** — scalar comparisons, struct-field reads, enum equality. These run in every build mode. TB's `vsr/replica.zig` (12K lines, 1586 asserts, 1M+ tx/s) is entirely this shape:

```zig
assert(header.command == .prepare);
assert(header.op <= self.op_prepare_max());
assert(self.view > self.log_view);
```

Tiger-web's hot-path asserts must follow the same pattern. **No `std.mem.eql`, `std.mem.indexOf`, `list.contains`, or function calls inside an unconditional `assert()`.** If the check needs O(N) work, it's not cheap-by-construction.

**Expensive paranoia, gated by `constants.verify`** — invariants that walk state, copy bytes, or call non-trivial functions. These run only when explicitly enabled:

```zig
if (constants.verify) assert(!list.contains(node));
if (constants.verify) pipeline.verify();
defer if (constants.verify) self.invariants();
```

`constants.verify` is build-time:
- Default OFF in ReleaseSafe, ReleaseFast.
- Default ON in Debug.
- `-Dconfig_verify=true` opts in for fuzz, sim, integration tests.

This is the discipline that lets TB ship ReleaseSafe in production at 1M+ tx/s. Cheap asserts catch programming bugs; expensive paranoia catches structural corruption only when CI is paying for it. Earlier tiger-web tied `verify` to `std.debug.runtime_safety`, which made ReleaseSafe pay 73% throughput cost vs ReleaseFast — that was a port-discipline gap, not a TB pattern.

**`defer self.invariants()` belongs gated.** Even if the body looks cheap, the defer call site doesn't free in optimized builds without effort. TB's `replica.zig` has *one* such site in the entire 12K-line file. If your file has more than a few, audit each — either the body is invariant-shaped (then gate it, since walks must be conditional) or it's defensive-code-shaped (then the asserts inside should move to the actual mutation point, not a centralized walker).

**Per-request budget.** A handler that fires 50 asserts per request at 20K rps evaluates 1M conditions per second. At 5ns per assert, that's 5% of CPU just on asserts. Audit hot paths: if the same invariant is checked at the boundary, by the type system, and again later in the call chain, drop the redundant ones.

## Logging (TigerBeetle Style)

Use `std.log.scoped(.module_name)` per file. Log at **boundaries** (init, shutdown, state transitions, errors), never in hot paths. If a hot path needs visibility, batch and aggregate — log the count after the loop.

Format: `"{}: context: message"` — prefix with an identifier, then function name, then human-readable detail. Free-form strings, not structured key=value.

Levels: ~70% debug (invisible by default), ~20% warn (recoverable operational issues), ~5% info (state transitions), ~5% err (unrecoverable). Compiled at `.debug` so nothing is stripped; filtered at runtime via `log_level_runtime` + custom `logFn` in `main.zig` (TB pattern). `--log-debug` enables debug output, `--log-trace` enables per-request trace logs (requires `--log-debug`).

**Assertions and logs never overlap.** If something is wrong enough to assert, crash — don't log. If it's expected-but-noteworthy, log — don't assert.

**Marks** (`marks.wrap_log`) link production code paths to tests. `log.mark.warn("message", ...)` records a hit; tests call `marks.check("message")` then `mark.expect_hit()`. Compiled away in non-test builds. See Marks section below.

### Scopes

| File | Scope | Notes |
|------|-------|-------|
| `main.zig` | `.main` | Startup, shutdown, signal handling |
| `server.zig` | `.server` | Accept/close/timeout lifecycle |
| `connection.zig` | `.connection` | State transitions, errors |
| `io.zig` | `.io` | Listener bind, IO errors |
| `tracer.zig` | `.tracer` | Gauges, counters, timing metrics, per-request trace logs |
| `state_machine.zig` | `.state_machine` | Storage fault marks |
| `storage.zig` | `.storage` | SQLite init/errors |
| `http.zig` | — | No logging (pure parser, no side effects) |
| `message.zig` | — | No logging (types only) |
| `marks.zig` | — | No logging (test infrastructure) |
| `sim.zig` | — | No logging (test infrastructure, log_level set to .err) |

### Where to log

**`main.zig`** — `log.info` / `log.err`:
- Server config and listen port (startup)
- Log level and trace flag when `--log-debug` active (startup)
- `--log-trace` without `--log-debug` (err, then exit)

**`server.zig`** — `log.debug` / `log.info`:
- `maybe_accept`: new connection accepted (debug)
- `close_dead`: connection closed with fd (debug)
- `timeout_idle`: connection timed out (mark.debug)
- `log_metrics`: pushes connection pool gauges into tracer, calls `tracer.emit()`

**`tracer.zig`** — `log.debug` / `log.info`:
- `emit`: gauges, counters, per-span per-operation timing (info)
- `trace_log`: per-request prefetch/execute/total duration, status, fd (debug, guarded by `log_trace`)

**`connection.zig`** — `log.debug` / `log.warn`:
- `on_accept`: connection fd assigned (debug)
- `recv_callback`: peer closed / recv error (mark.debug)
- `send_callback`: send error (mark.debug)
- `try_parse_request`: invalid HTTP → closing (mark.warn)
- `try_parse_request`: unmapped request → closing (mark.warn)

**`io.zig`** — `log.info`:
- `open_listener`: bound to address (info)

**`state_machine.zig`** — marks only (test infrastructure):
- `MemoryStorage.fault`: busy/err fault injected (mark.debug)

### Never log (hot paths)

These run every tick or every byte boundary — no logging:
- `tick`, `flush_outbox`, `continue_receives`, `update_activity`
- `process_inbox` (delegates trace logging to tracer, guarded by `log_trace` bool)
- `submit_recv`, `submit_send`, `continue_recv`
- `try_parse_request` (except the error/closing branches)
- `invariants` (both server and connection)
- `recv_callback` / `send_callback` (except error branches)
- All `http.zig` functions (pure parsing)

## Marks (Coverage Marks)

`marks.zig` follows TigerBeetle's `src/testing/marks.zig`. Every file wraps its logger:

```zig
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.module_name));
```

This gives two calling conventions:
- **`log.warn(...)`** — plain log, no mark tracking
- **`log.mark.warn(...)`** — records a hit when a mark is active, then logs normally

In non-test builds, `log.mark` aliases the base logger directly — zero overhead.

### When to use `log.mark.*`

Use `log.mark.*` for **testable decision boundaries** — code paths the sim fuzzer exercises. These are error/edge-case branches where a test should prove the path fires:

| File | Log site | Mark substring |
|------|----------|----------------|
| `connection.zig` | `recv_callback` peer closed | `"recv: peer closed"` |
| `connection.zig` | `send_callback` error | `"send: error"` |
| `connection.zig` | `try_parse_request` invalid HTTP | `"invalid HTTP"` |
| `server.zig` | `process_inbox` unmapped request | `"unmapped request"` |
| `app.zig` | prefetch fault injection busy | `"storage: busy fault injected"` |

### When NOT to use `log.mark.*`

Keep plain `log.*` for one-time events that aren't testable decision boundaries:
- Startup/shutdown messages (`main.zig`)
- Listener bound (`io.zig`)
- Connection accepted/closed (happy path in `server.zig`)

### Test side

```zig
const marks = @import("marks.zig");

// Activate a mark, run the code, assert it fired.
const mark = marks.check("recv: peer closed");
// ... trigger the code path ...
try mark.expect_hit();

// Or assert a path was NOT taken.
const mark2 = marks.check("something");
// ... run code that should NOT hit this path ...
try mark2.expect_not_hit();
```

Rules:
- Only one mark active at a time (`check` asserts no mark is already active)
- Always call `expect_hit()` or `expect_not_hit()` — they reset the global state
- Match is substring: `check("recv: peer closed")` matches `"recv: peer closed or error fd=5 result=-1"`
