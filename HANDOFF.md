# Handoff: Kissly (formerly Tiger Web), 2026-12-25

For whoever picks this work up from the repository. It covers
2026-12-12 to 2026-12-22: the debugging tools, the syntax audit, the
three fixes that followed it, and the site. Read `CLAUDE.md` first;
this page assumes it. The project is now named Kissly; the code, the
binary and most documents still say Tiger Web.

## Where things stand

- **Every lifecycle of the MVP is built** in the TypeScript SDK:
  request, worker, cron, live page, handler time limits.
- **The syntax audit is finished**: all 16 pieces are ruled
  (`docs/plans/syntax-audit.md`). What is not built yet is listed under
  "Left for the MVP".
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

## The browser client and render: 2026-12-24, end of day

The project's own client engine is on `main` and the example shop runs
on it; Datastar, which it replaced, was deleted 2026-12-25. Design and
its history, with every adviser round and the owner's rulings: `docs/plans/client-light-state.md` and
`docs/plans/client-light-state-history.md`.

### On `main` (newest first)

| Commit | What |
|---|---|
| #81 `7b7e1ced` | A developer's silent mistakes are refused: a handle that returns no status, a status the build did not read, a `db.query` that finds a second row, a GET that writes. The example's accounts have their own ids. The gates accept an intended change to the example's generated files. |
| #78 `d110dfab` | Datastar deleted. The engine is the only client. |
| #74, #76, #77 | The process side of shared memory in one Zig file; the supervisor's and the timer's tests hold under the coverage tool. |
| #75 `1e5942f3` | `page.set` is `page.sig`; `esc` is gone from the SDK, the example, the scaffold and the guides; the gates build the example and refuse stale generated files. |
| #73 `82713544` | A render writes its answer on `page`, in order, and returns nothing (below). Sidecar protocol 23. |
| #66 `f5749247` | The engine: no event reaches an element before its handler is wired. |
| #65 `f428ae92` | The example's order page and retry on the framework's own client. Only those two used Datastar. |
| #64 `2a3d93e0` | "action" at the edge, "operation" inside (`docs/internal/decision-action-at-the-edge.md`). |
| #57 to #61 | The engine's files served by the server, the fixes from the server's review (#58), the try-out's fixes, the answer copy over shared memory, ARM in CI. |
| `62a002ee` | Two essays on the site (hidden control flow, two copies of the truth). |

One branch is open: **#38**, workers through a machine failure (about
10,700 lines added, in conflict with `main`). Whether it is still
wanted, and in that shape, is the owner's to say, with a design session
first.

### Render, as ruled (owner, 2026-12-24)

```ts
// [render] .send_message
export function render(ctx, page) {
  switch (ctx.status) {
    case "ok":
      page.html(`<li id="m-${ctx.id}">${ctx.data.text}</li>`, { append: "#log" });
      page.sig({ draft: "" });
      page.run("toBottom()");
      break;
    case "empty":
      page.html(`<p id="error">Type a message first.</p>`);
      break;
  }
}
```

- The pieces are applied in the order written; any number of them (16
  today, `items_max`, likely too low for the style the owner wants).
- `page.html(markup)` replaces by its elements' ids; with
  `{ append | prepend | before | after: selector }` it places new
  markup; `page.remove(selector)`; `page.sig` sets signals;
  `page.run(code, values)` runs literal code, values beside it.
- A selector must match exactly one element. A piece that fails stops
  the rest. A render that wrote nothing fails its request.
- Decision, with what the agent chose and the owner may change:
  `docs/internal/decision-render-writes-to-page.md`.
- The owner on the syntax: "I don't mind the page syntax we can clean
  it up more later." Held for that cleanup: `page.html` does two jobs,
  `page.run` is code in a string, the 16-piece limit, the build's
  selector check (`docs/plans/todo.md`, "Two places built ahead of
  need").

### Escaping: out of the alpha (owner, 2026-12-24)

The alpha escapes nothing and its source holds no `esc`. The end state
the owner wants: escaping the developer never sees or writes, "like
jsx". The shape proposed for it, the reviewers' findings and the note
to borrow from other frameworks: `docs/plans/todo.md`, "Escaping in a
render: after the alpha". The position on injected markup (escape at
the door, the engine refuses its own markers, nothing else):
`docs/internal/decision-injected-markup.md`.

### Next

1. **Live pages**, when the owner picks them up ("ignore live for
   now"; they may be switched off): the three problems the shop's move
   found are in `docs/plans/todo.md`, "Two places built ahead of need",
   with a fourth: a live page in a project that uses nothing of the
   client never updates, and the build does not say so.
2. Then the order under "Left for the MVP". Suggested to the owner and
   not ruled: let an agent build a small project in isolation before
   the rest of the audit's owed refusals, and let what it trips over
   pick which get built. What a first user would have hit soonest is
   built (#81), so nothing known stands before it.

Also open: a decision record and guide page for "the server is the
truth" (private preview first); changes to the docs' story (the owner
has not answered); one concrete story per essay (`docs/plans/todo.md`).
Never edit `site/` for accuracy: it states the owner's target.

### Standing rulings from this stretch

- **Client state is the page's `sig` variables and nothing more**: "we
  don't need to manage the data store primitives." Markup the server
  draws is the truth.
- **Calls that cross are designed out by the developer**, not ordered
  by the framework (`docs/guide/where-a-rule-goes.md`).
- **One clear, powerful primitive** over many ways to do a thing; order
  is never given up for flexibility.
- **Ask what a thing should feel like before asking whether it is
  sound.** The escaping design went to three reviewers before that
  question, and the owner threw the result out as too confusing.

### Questions kept for the owner

- The `"\x3c"` escape hatch in scripts was removed: wanted back?
- Asset paths must be whole literals (`/assets/icons/${status}.svg` is
  a build error): keep?
- Nested live regions: the first to draw keeps its element.
- The engine is about 124 KB unminified (36 KB gzipped): minify at
  build?
- #66 changed one rule: an image's or frame's `load` or `error` raised
  while an answer is applied is kept and run after, not dropped.
  Treated as accepted.

### Working rules this stretch added

- Agents: never kill by pattern (`pkill -f`), only their own PIDs; never
  `git stash` (shared across worktrees); ports above 20000; no
  `rm -rf` (the session's permissions refuse it; give the owner the
  command).
- A usage limit or an interrupt stops agents mid-task: resume each with
  a message, do not start a new one. Weekly Fable use was near its
  limit on 2026-12-24, reset Wednesday 2026-12-30 13:00:
  implementation on Opus, Fable for design and review.
- A change to `packages/client` or the SDK changes the example's
  generated files: run `npm run build` in `examples/ecommerce-ts` and
  commit them. The gates now refuse a stale copy.
- Worktrees `tiger_web-audit-5` to `-17`, `-13a`, `-13s`,
  `-audit-12-item*`, `tiger_web-bench-*` and `tiger_web-try*` under
  `/mnt/ssd/replaceable` are merged or spent and can be deleted by the
  owner. `tiger_web-audit-2` is the repository the worktrees hang
  from; `tiger_web-site-clone` is a clone of `main` for documents.

## Left for the MVP

The owner's definition (2026-12-07): every lifecycle in the TypeScript
SDK, done as designed; Zig handlers need not match. And (2026-12-13):
"Part of the mvp is getting someone else to run this on their
machine." The order the owner set, with where each is written down:

1. **Build what the audit ruled.** Each piece of
   `docs/plans/syntax-audit.md` ends with an "Owed" list: what the code
   does not yet do. Pieces 1, 7, 10 and 13 are done; the rest are open:

   | Piece | Owed, in short |
   |---|---|
   | 2 Route | the piece's list; of it, two routes on one address are refused (`route_shared`) and `body` is `data`. The rest was not checked again on 2026-12-25 |
   | 3 Prefetch | a required limit on lists |
   | 4 Handle | write ownership (literal SQL and `.expectRows` are built) |
   | 5 Statuses | render checked both ways (the other three rulings are built) |
   | 6 Render | the render is rewritten (`page`); escaping is deferred past the alpha (owner, 2026-12-24) |
   | 8 Time and randomness | rulings 1 to 5 (of 4, UTC is built; the locale is not decided); a way to tell production from development |
   | 9 Assertions and helpers | rulings 1 to 4 are built (2026-12-25); ruling 5, a crash in development, is not settled |
   | 11 Crons | a computed prefetch parameter; per-cron statistics |
   | 12 Live pages | the build's refusal (ruling 2); streams ending with their session or access |
   | 14 Project files | rulings 1 to 5: the CLI, the template, `handlers/` to `src/` |
   | 15 CLI | rulings 1 to 5; `benchmark` on a database it can throw away |
   | 16 A CALL as text | rulings 1 to 6 in `failures` and `replay` |
2. **The adapters for other languages**
   (`docs/plans/multi-language-adapters.md`), to prove the adapter's
   primitives are right for every language, TypeScript included.
3. **An agent builds a small project in an isolated machine**, its
   issues written down and worked.
4. **A real application**, only after those.

**Ruled 2026-12-25 (owner), for the version someone else runs:**

- It has the correctness tools for an application
  (`docs/plans/developer-primitives.md`, phase 4), which come before
  the work of releasing. They are "the next most important thing": ahead
  of what is left of item 1 above, but for the four pieces being built
  that day (assertions, SQL's clock and randomness, the render's
  statuses, a mutation's time).
- No database without SQL, for now, as the database of record
  (`docs/internal/decision-build-rules.md`).
- "Multi languages are important": the adapters for other languages
  keep their place in the order above, before someone else runs it. A
  suggestion to move them after the first person was not taken.
- Linux only. The macOS code stays as it is and gets no new work.
  A person on Windows uses WSL 2, and one on a Mac a Linux virtual
  machine (OrbStack, Lima). Expected to work from the code and not
  tried on either. Approved for the alpha:
  - [x] The guide says so, with the five rules: keep the project in
    Linux's own file system (`~/myapp`), not in a folder shared with
    Windows or macOS, where a saved file may not be noticed (inotify)
    and SQLite may misbehave; WSL 2 and not 1; not in Docker with its
    defaults, which often block io_uring; open `localhost` and not the
    machine's address, where the `Secure` cookie is not kept; Ubuntu or
    Debian and not Alpine (no glibc).
  - [x] `tiger-web dev` stops with a clear message when the project is
    in a shared folder, or when io_uring is not there or is blocked
    (`src/dev_machine.zig`; tried in a QEMU machine with a 9p folder, as
    WSL 2 shares one, and with the system call refused).
  - [ ] Tried from `tiger-web new` to a saved change on a page, on a
    Windows machine with WSL 2.
  - [ ] The same on a Mac with Apple Silicon.
- No license for now.
- Deferred, not dropped: the first release and its install, a rewrite
  of the README, and running the fuzzers around the clock again (the
  last result recorded is of 2026-06-20, though the README says they
  run 24/7).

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
| 6 Render | A plain function returning a string. **It reads nothing, in any language.** Escaping belongs to each language's adapter. The browser's side is the project's own client engine. |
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
