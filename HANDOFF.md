# Handoff: Kissly (formerly Tiger Web), 2026-12-22

For whoever picks this work up from the repository. It covers
2026-12-12 to 2026-12-22: the debugging tools, the syntax audit, the
three fixes that followed it, and the site. Read `CLAUDE.md` first;
this page assumes it. The project is now named Kissly; the code, the
binary and most documents still say Tiger Web.

## Where things stand

- **Every lifecycle of the MVP is built** in the TypeScript SDK:
  request, worker, cron, live page, handler time limits.
- **The syntax audit is finished**: all 16 pieces are ruled
  (`docs/plans/syntax-audit.md`). Most rulings are not built yet.
- **The three mission-critical fixes are built** (2026-12-17, sidecar
  protocol 16): an annotation binds the function under it, a sidecar
  with another build's table is refused, and a worker names an
  ordinary operation.
- **The next work is building what the audit ruled**, then the order
  under "Left for the MVP" below.
- **The design for the first of that work is written and reviewed**:
  `docs/plans/audit-build-1.md` (the build's errors, silent mistakes,
  cross-site writes).
- The one file to leave alone: `src/scripts/cfo_supervisor.sh` shows as
  modified in the owner's checkout. It is the owner's own uncommitted
  change. Never commit it and never stash the whole tree.

## The browser client: in flight, 2026-12-24 04:45

The project's own client engine (replacing Datastar) is being built to a
first end-to-end run. Design and its history, with every adviser round and
the owner's rulings: `docs/plans/client-light-state.md` and
`docs/plans/client-light-state-history.md`. Read the history's last two
sections ("patch or primitive", "The advisers' seventh round") first.

### On `main`

| Commit | What |
|---|---|
| `84c870dc` (#43) | The server's side: engine answers, a request admitted once with its identity, the bounded drain of buffered requests, `respond`, a strict HTTP parser, own fork/exec spawn. |
| `65209f70` (#53) | The engine after its review: every DOM read through `packages/client/src/dom.js` (a lint enforces it), one path for every call, stream silence and backoff, `genId()`. |
| `afd5709f` (#42) | The build: the client's pieces read with tree-sitter, the import closure decides what is read, the signals script leaves the page for the generated table, each marker checked against the tag, event and kind the build recorded. |
| `70119c60` | Gates stop at the first failure and queue machine-wide (three at once). |

### Not on `main` yet

1. **`client-files`** (worktree `/mnt/ssd/replaceable/tiger_web-audit-4`,
   not pushed): the engine file and assets served by the server, the
   joiner (`src/client_engine.zig`), eleven asset build errors,
   `docs/guide/assets.md`, and the end-to-end page (`/tally`). It has
   merged main (through #42) locally and fitted file answers into #43's
   structure. Its gates failed twice in `test-project` only: first on
   its own stale expectations (fixed), then once on "`dev` rebuilding
   after an edit", which passed three of three alone. Gates were running
   again when this was written. Next: commit, merge `github/main`, push,
   open the PR, CI, merge, then **rerun the end-to-end page** over plain
   HTTP and in Chromium and Firefox, and tell the owner it is ready to
   try.
2. **`server-review-fixes`** (worktree
   `/mnt/ssd/replaceable/tiger_web-audit-11`, started 04:30): fixes for
   the review of #43. In order: a guard process per started command (a
   pipe from the server; the guard kills the command's whole group when
   the pipe closes, so descendants die with the server however it
   dies); a command that cannot be executed is named in the log; one
   JSON string reader (`parse.zig`'s `json_string_field` stops at an
   escaped quote); `Connection` read as a token list, header names and
   values held to RFC 9110; the default sidecar socket named by port;
   tests for three mutations that survived and the answer fuzzer's
   asserts that never run; tidy's path rule's whole-file exemption.
   The two review reports are summarized in the history document's next
   section when this lands; until then they exist only in the session.

### Then

- A controlled benchmark on a quiet machine: main before the client work
  against main now, the native shop and the TypeScript sidecar path,
  repeats, no orphaned processes, rows read back. The review's first
  comparison (native shop, busy machine) showed no difference beyond
  noise: about 39,000 to 42,000 requests a second on both.
- Two tests in `test-project` have each failed once under load and
  passed alone: "the built server runs and restarts its sidecar and its
  worker processes" (the test notes worker pids before they have
  paired) and "`dev` rebuilding after an edit". If either fails again,
  trace it; do not rerun.
- **Rename at the edge: "operation" becomes "action"** (owner,
  2026-12-24: "I like action"; "Lets do edge and itll keep use flexible
  to see if this name sticks"). Only what a user of the framework sees:
  the client's global (`operation.add_note` to `action.add_note`), build
  errors and CLI output, the guide, the scaffold template, the
  TypeScript SDK's exported names, the example's handlers. The Zig
  source, the manifest, the vectors, the log and the failure record keep
  "operation" (TigerBeetle's word); the mapping gets one line in
  `docs/internal/`. `SessionAction` is renamed in the same change so
  "action" means one thing. `site/` is the owner's to change. Queued
  behind `server-review-fixes` and `demo-fixes` (worktree
  `/mnt/ssd/replaceable/tiger_web-audit-12`: the try-out's findings),
  which touch the same errors, engine and guide.
- **Client state is the page's `sig` variables and nothing more**
  (owner, 2026-12-24: "we don't need to manage the data store
  primitives. We're just going to lean back on the fact that the little
  variables that we have are going to be enough"). So markup the server
  draws is the truth, and a value that must stay current is drawn, not
  held in a signal.
- **Live updates may be switched off** if the shop's move shows them
  too implicit (owner, 2026-12-24: "In a pickle, we can disable the
  live update feature until we figure it out. It might be too much
  implicitness for our liking"). Move the live pages last and list
  every implicit behaviour they show.
- **Calls that cross are designed out, not ordered by the framework**
  (owner, 2026-12-24: "it might actually just be an exposure of a bad
  design where the developer needs to do a better design so that this
  is impossible"): `docs/guide/where-a-rule-goes.md`, "Two calls from
  one page that may cross". The older draft
  `docs/plans/draft_per-client-ordered-execution.md` stays shelved.
- `server-review-fixes` is merged (#58). Its review's reports are still
  only in the session that ran them.
- Step 5: move the example's live pages off Datastar. Step 6: delete
  Datastar, write the guides. Never edit `site/` for accuracy: it
  states the owner's target.

### Questions kept for the owner

- The `"\x3c"` escape hatch in scripts was removed: wanted back?
- Should `esc` refuse `javascript:` addresses?
- Asset paths must be whole literals (`/assets/icons/${status}.svg` is
  a build error): keep?
- Foreign markup can still copy a handler onto the same tag and event
  the project used; an inert container would close it.
- Nested live regions: the first to draw keeps its element.
- The engine is about 124 KB unminified (36 KB gzipped): minify at
  build?
- ChatGPT's preference for an explicit `html(...)` mark over the import
  closure (two of three advisers chose the closure).

### Working rules this stretch added

- Agents: never kill by pattern (`pkill -f`), only their own PIDs; never
  `git stash` (shared across worktrees); ports above 20000; no
  `rm -rf` (the session's permissions refuse it; give the owner the
  command).
- A usage limit stops agents mid-task: resume each with a message, do
  not start a new one. Weekly Fable use was 76% on 2026-12-24 with the
  reset on Wednesday 2026-12-30 13:00: implementation on Opus, Fable
  for design and reviews.
- The owner's demo of the client runs on port 3400 from
  `/mnt/ssd/replaceable/tiger_web-try-project` (see its `TRY.md`):
  leave it running.
- Worktrees `tiger_web-audit-5` to `-10` under `/mnt/ssd/replaceable`
  are merged and can be deleted by the owner.

## Left for the MVP

The owner's definition (2026-12-07): every lifecycle in the TypeScript
SDK, done as designed; Zig handlers need not match. And (2026-12-13):
"Part of the mvp is getting someone else to run this on their
machine." The order the owner set, with where each is written down:

1. **Build what the audit ruled.** Each piece of
   `docs/plans/syntax-audit.md` ends with an "Owed" list: what the code
   does not yet do. Pieces 1 and 10 are done; the rest are open:

   | Piece | Owed, in short |
   |---|---|
   | 2 Route | `null` still reroutes; two operations may share an address; silent defaults; `body` to `data` |
   | 3 Prefetch | a required limit on lists; a second row failing `db.query`; SQL as a literal; `msg` to `ctx` |
   | 4 Handle | SQL as a literal; a write's row expectation; write ownership |
   | 5 Statuses | the four rulings (literal returns, a missing return and an unknown status as errors, render checked both ways) |
   | 6 Render | escaping is not enforced; waits for the render's rewrite (owner, 2026-12-22) |
   | 7 Sessions | cross-site writes refused, a GET that writes refused, the cookie `Secure` |
   | 8 Time and randomness | rulings 1 to 5; a way to tell production from development |
   | 9 Assertions and helpers | `assert` with no message; `unreachable`, `price`, `shortId` out of the SDK |
   | 11 Crons | a computed prefetch parameter; per-cron statistics |
   | 12 Live pages | the build's refusal (ruling 2); streams ending with their session or access |
   | 13 Schema | numbered migrations and their record; foreign keys on |
   | 14 Project files | rulings 1 to 5: the CLI, the template, `handlers/` to `src/` |
   | 15 CLI | rulings 1 to 5; `benchmark` on a database it can throw away |
   | 16 A CALL as text | rulings 1 to 6 in `failures` and `replay` |

   The ones a first user would hit soonest: a second sign-up from the
   same browser fails for good in the example, a handle that forgets to
   return commits as `ok`, nothing refuses a cross-site POST, and
   `db.query` keeps the first of several rows without a word.
2. **The adapters for other languages**
   (`docs/plans/multi-language-adapters.md`), to prove the adapter's
   primitives are right for every language, TypeScript included.
3. **An agent builds a small project in an isolated machine**, its
   issues written down and worked.
4. **A real application**, only after those.

Also approved by the owner and not built (`docs/plans/todo.md`,
"Approved, not built"): a conditional prefetch over two trips, and
protection against a restored copy of the database or its log.

What waits until after the MVP is in `docs/plans/todo.md`, "Deferred
until after the MVP". `docs/plans/roadmap.md` and its two versions are
older plans; where they differ from this order, this order holds.

## What was built (2026-12-17 to 22, all on `main`)

| Built | Commit | Where to read |
|---|---|---|
| An annotation binds the function under it, in TypeScript and in Zig | `cb539a6` | `src/annotation_binding.zig`, `packages/ts/test/binding_test.ts` |
| A sidecar whose generated table is from another build is refused (protocol 15) | `381c2bf` | `build_digest` in `src/annotation_scanner.zig` |
| A worker is one function that names the operation taking its result; a failed run runs its failure operation once; nothing reruns (protocol 16) | `49b399e` | `docs/guide/workers.md`, `docs/plans/worker-operations.md` |
| The site: a home page and the docs, served at kissly.dev | `efaa680`, `9c969aa` | `site/` |
| The site's deploy: a push to `main` that changes a source of the site builds and publishes it | `b54b212`, changed 2026-12-23 | `.github/workflows/site.yml` |
| CI skips the heavy jobs for a change under `site/` only | `289537a` | `.github/workflows/ci.yml` |

The site is the folder `site/out`, built by `python3 site/build.py` and
not committed (since 2026-12-23): the deploy builds it. `site/landing/`
and `site/docs/` hold the sources, with the reference pages in
`docs/guide/` that `./zig/zig build reference` writes from the code.

## What was built (2026-12-12, all on `main`)

The theme was debugging: a failed request should explain itself, and
any recorded call should be runnable again.

| Built | Commit | Where to read |
|---|---|---|
| Handlers cannot reach the clock, randomness, `fetch` or timers: refused by the build and again when the code runs | `ae0f376`, `fb99185` | `packages/ts/src/ambient.ts`, `docs/internal/decision-handler-determinism.md` |
| Randomness given by the framework, `ctx.random` (protocol 13) | `f1a5e0a` | `src/framework/handler_random.zig`, `decision-handler-random.md` |
| The failure record: a reference on every failure page and log line, a record per failed request, worker run, cron run and stream render | `668f863`, `bdd2da9` | `src/framework/failure_record.zig`, `decision-failure-record.md` |
| Every answered call recorded in development (`--failures-calls`) | `7f045c2` | `src/sim_sidecar_calls.zig` |
| `tiger-web replay`: a recorded call given to today's handlers and the answers compared; `--all` for every record | `16ee6c4`, `18936c1`, `a651934` | `src/replay_command.zig`, `packages/ts/src/replay.ts`, `dispatch.ts` |
| A fingerprint of the handlers' code in every record (protocol 14), so a difference is labelled "same code" or "changed" | `4663f32` | `packages/ts/src/fingerprint.ts` |
| A call exported as text a developer can edit and run | `b2bc2e0` | `src/call_text.zig`, `src/call_text_fuzz.zig` |
| The development failure page shows the record; every record has a duration (format 4) | `c761eb6` | `src/framework/failure_page.zig` |
| Production reserves the record file's space at start | `30be21e` | `failure_record.zig` `space_reserve` |
| npm dependencies pinned, lockfiles committed, `npm ci` everywhere | `f38eb55` | `src/scripts/gates.sh` |
| The scanner's body checks moved to their own file (the scanner was near the 256 KiB blob limit) | `9ef06b2` | `src/annotation_body_checks.zig` |
| Application rules: go in the schema (CHECK, UNIQUE) and in `assert`; nothing new built | `f0758a6` | `decision-application-rules.md`, `docs/guide/where-a-rule-goes.md` |

For users: `docs/guide/failures.md`.

## What was decided (2026-12-13, documents only)

The owner is reviewing what a developer writes, one piece at a time.
The procedure: show the surface as it is today, ask the owner's
architecture chat and a TigerBeetle-minded review whether it is right,
the owner rules, the ruling is recorded, nothing is built.

The table is the rulings of 2026-12-13. Pieces 8, 9 and 11 to 16 were
ruled on 2026-12-16 and 17 and are not summarised here.

**The record is `docs/plans/syntax-audit.md`.** Each piece has the
syntax as written, the owner's verdict in their words, what was left
and why, and an "Owed" list of what the code does not yet do.

| Piece | Ruling, in short |
|---|---|
| 1 Annotations | An annotation binds the function under it. Function names are not checked, phases may be in any file, a skipped phase is still written. |
| 2 Route | A route passes on `{ id?, data }` or refuses with no reason. The address alone decides which operation owns a request. The id is the developer's: never required, never made up. |
| 3 Prefetch | Declared, named reads the server runs. A list's limit is written in the SQL and required. SQL is a literal. `db.query` finding a second row fails. `msg` becomes `ctx`. |
| 4 Handle | The surface stays. A write's SQL is a literal. A write may state how many rows it expects. Write ownership (`// writes:`) is owed as its own work. |
| 5 Statuses | The returns are the declaration and must be literals; no declaration line. A missing return and an unknown status are errors. Render is checked both ways. |
| 6 Render | A plain function returning a string. **It reads nothing, in any language.** Escaping belongs to each language's adapter. Datastar is to be replaced by the project's own client engine, so its specifics are not polished. |
| 7 Sessions | The server refuses cross-site writes. The build refuses a GET that writes. The cookie is always `Secure`. Authorization stays in the handler. |
| 10 Workers | Settled ahead of its turn; see below. |

Two pages were written to hold the reasoning:

- `docs/internal/lifecycles.md`: the request, the worker, the cron and
  the live page, why each has its shape, and the older records it
  overrules. Read this before trusting any `decision-*.md`.
- `docs/guide/after-a-write.md`: why a render that reads nothing is
  enough, with four worked cases.

### Why the big decisions went the way they did

- **A worker names an ordinary operation.** The owner's design from
  March and April 2026 had a worker re-enter the application as a new
  input; December's build gave each worker a special `handle` of its
  own that cannot prefetch. The owner: "a major problem and a miss."
  Now: a worker is one async function; its code calls
  `operation.payment_charged(id, data)`; the call is a record the
  server submits once when the worker ends; the operation enters at its
  prefetch and skips its route. `operation` exists only in a worker.
- **Every worker has `// failed .operation`**, required, with no opting
  out. A worker that times out or dies runs no code, so the failure's
  destination must be known outside it (the same reason a cloud
  function's on-failure destination is configuration).
- **No automatic retries**, including after a process death or a
  restart. The owner: "We favor manual retries." The failure is written
  into the application's state, the person's page shows it, and trying
  again is a new request.
- **A render reads nothing.** One mutation runs at a time, so the rows
  read plus what the handle decided give the state after the commit;
  the state after a write is shown by a read operation the client asks
  for. TigerBeetle does the same: a create answers with result codes
  and a balance is a lookup.
- **Literals where the build must read**: SQL in prefetch and handle,
  and a handle's returned status. The build reads source text, so
  anything it must know has to be written out.
- **No declarations that repeat the code.** A proposed `// outcomes`
  line was refused: it would be a second copy of the returns.
- **The framework is a compile step.** The owner accepts the build
  rewriting source for cleaner syntax and expects source maps
  eventually. Do not count "the running code differs from the written
  code" against a syntax.

## What is open or unfinished

**Owed from the audit:** see "Left for the MVP" above.

**Not ruled as of 2026-12-14; ask the owner, do not decide.** Not
checked against the rulings of 2026-12-16 and 17: read the piece
first.

- What `// query q` means, and the names of the body-reading helpers
  (piece 2).

Ruled on 2026-12-22 (`docs/plans/audit-build-1.md`, "Ruled by the
owner"): a route's returned `params` goes; the build refuses a status
that is not `ok` after a write unless marked; a write's row
expectation is required, `.expectRows(n)`.

**Parked: a write's reference made by the server** when it renders
the form, one commit per reference (ruled), so a write sent twice by
a browser is caught and "did this commit" can be answered.
`docs/plans/draft_client-engine.md`. The owner, 2026-12-22: "park the
full design for this new decision". Its cost is not measured and its
design is not written.

**Known caveats in what was written:**

- The examples in `docs/guide/after-a-write.md` were written from the
  rules and not run. They use today's names (`msg`, `ctx.body`), not
  the ruled ones (`ctx`, `ctx.data`).
- `lifecycles.md` draws its reasons from an agent's reading of about
  twenty decision records; eight quotes were checked against their
  files, not all.
- Several older `decision-*.md` files now contradict the rulings. They
  are listed at the end of `lifecycles.md` and have not been rewritten.

## How to run and test

One-time setup:

```
sh zig/download.sh
npm ci
cd examples/ecommerce-ts && npm ci
```

The gates every commit must pass (over ten minutes; a pre-commit hook
refuses a tree that did not pass):

```
bash src/scripts/gates.sh
```

For a commit of Markdown only (seconds):

```
bash src/scripts/gates.sh --docs
```

The pieces, when working on one area:

```
./zig/zig build unit-test
./zig/zig build test
./zig/zig build test-sidecar
./zig/zig build test-project
./zig/zig build fuzz -- smoke
./zig/zig build bench
```

Running the example and the debugging tools, from
`examples/ecommerce-ts`:

```
npm run dev
tiger-web failures tiger_web.db
tiger-web replay tiger_web.db <reference>
tiger-web replay --all tiger_web.db
```

In this repository the CLI is `zig-out/dist/tiger-web` (built by
`./zig/zig build cli`); `zig-out/bin/tiger-web` is the reference shop's
server.

## Working rules that are easy to break

- Run the gates, then commit in a separate command, then read
  `git show --stat`. Commit with explicit paths.
- The docs gate wants exactly one top-level `# Title` per Markdown
  file.
- No blob over 256 KiB may enter history. `src/framework/server.zig` is
  about 20 KB under: additions there are call sites, and new logic goes
  in `server_workers.zig` or a file of its own.
- A wire change lands in Zig, TypeScript and the simulated sidecar in
  one commit, and the other language is then mutated to prove a test
  catches it.
- Developer-facing syntax, new primitives and reversals of a recorded
  decision are the owner's to rule. Present the surface, the options
  and a recommendation; record the verdict in the owner's words.
- When a reviewer proposes new syntax, check it against the owner's
  standing tastes before recommending it: no second copy of a fact, no
  extra phases, no triggers, no configurable failure page, nothing that
  defaults in silence, the smallest rule that closes a real hole.
- A review handed a hypothesis tends to confirm it. Brief reviewers
  with the code and the question, not the answer, and check what comes
  back against the source before recording it.
