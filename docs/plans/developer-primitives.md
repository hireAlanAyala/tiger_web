# Developer primitives: building and debugging on Tiger Web

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** Where it is named below, read the engine.

Status: started 2026-12-07 at the owner's request. The goals are the
owner's (below); the shape of each phase is a proposal, and the owner's
calls are listed at the end. The philosophy it serves:
`docs/internal/decision-teapot.md`.

## Why

With the teapot decision the browser no longer tells anyone what went
wrong, so everything a developer learns about a failure has to come
through the framework. The owner's goals, 2026-04-29 (recovered from
the architecture chat):

- "I have full stack simulation testing like tiger beetle has.
  Randomized events can be put on the queue and it will test the
  application like it was in production."
- "If I do have a bug that triggers an assertion I can replay it by a
  hash."
- Load testing "by the same mechanism".
- "I can run each lifecycle function with a cli repl either using my
  own data or generated data."

The owner's own notes of March 2026 (read 2026-12-12) say how the
tools are meant to be used, and they shape the replay command:

- "In dev mode record inputs and outputs and show them to the user for
  them to debug easily." Recorded since `--failures-calls`; shown by
  the `failures` command, and on the failure page under `dev`
  (`--failures-on-page`: the record, what the handler threw, and the
  commands that read and replay it).
- "Use a sandbox to verify purity of functions." The sidecar withholds
  the clock, randomness, the outside and timers while a phase runs
  (`decision-handler-determinism.md`); replay's comparison checks the
  rest.
- "Id all operations", and "the ability to stop at an operation by id
  and replay from there. It's a better debug than debug stop." The
  reference is the id.
- "How Tiger beetle really debugs: find seed; replay which causes
  structured logs; they attach a debugger or use breakpoints; they add
  assertions and logs and use the seed to drive. We should stick to
  this as long as possible." So replay runs the project's code as it is
  now, edited or not, on the recorded input, with its output shown and
  a debugger attachable. It is a debugging tool first; that the answer
  equals the recorded one is its second use.
- "Giving tools for debugging prod will be risky because the db can be
  out of sync with the wal", and "capture prefetch returned data". A
  record holds the rows its queries returned, so replay never reads
  the database.
- "Use the tick to track: failures, time the function took": every
  record says how long its CALL took, in ticks, from the CALL sent to
  its answer or the server giving up. Counts of failures per operation
  are still deferred.
- Not met: "ensure http requests are logged ... to satisfy e2e
  debugging including the http layer" (a record holds the CALL, not the
  request's bytes).
- For the simulator, later: "Seed: you can replay all messages in the
  seed. Message id: stop at a specific message", and recorded worker
  answers played back in simulation ("90% there with 10% effort").
  "Replay it by a hash" is this, a failing sequence found by a seed; a
  single call is replayed by its reference.

These exist today only for the framework's own tests and the Zig
reference shop. What a TypeScript developer has (taken stock on
2026-12-07, from the code):

- The build checks phases, routes, that every status is rendered, and
  the shape of a prefetch. Rows, keys, bodies and statuses are all
  untyped; the type checker never runs; SQL is not checked against the
  schema; `writes:` was never built.
- Nothing keeps handle and render deterministic. An async handle loses
  the writes it makes after its first `await` and the page shows
  success (`todo.md`). Handlers get no time or randomness from the
  framework.
- A failure gives one server log line and one sidecar line, with no
  shared identifier, no timestamp and none of the request's input. A
  two-trip failure is logged under `.root`, not the operation. Sidecar
  requests are not counted per operation.
- The log records committed writes only, by design, so a failed request
  cannot be run again. The replay tool is built only for the Zig shop.
  The SDK has no test support, and the simulation cannot run an
  application's handlers.

## The primitive: the invocation record

A record of one invocation of a lifecycle function: what the framework
handed it (operation, id, body, identity, the rows each declared query
returned, the time and randomness the framework supplied) and what it
produced (status, writes, dispatches, the page's size, or the failure),
under a reference.

Once handlers are deterministic, the same code run on the same record
gives the same result, and the one record serves every purpose:

- the reference on the teapot page and in every log line;
- the diagnostic: operation, phase, inputs, what was applied;
- the reproduction: the handler run again locally, under a debugger,
  with no effects released ("replay it by a hash");
- the regression test: the record kept as a test case;
- the command line's input: any lifecycle function run on recorded,
  supplied or generated data;
- the simulation's unit: random invocations against the developer's
  invariants.

It is not the write-ahead log. The log records committed writes so a
database can be checked and recovered; the record explains and
reproduces. Neither replaces the other.

## Phases

### 1. Deterministic TypeScript handlers

- [x] The handler's context carries the time from the framework: `now`,
  the operation's time in milliseconds, in every phase (e6f3cb0,
  2026-12-10; on the wire since protocol version 10).
- [x] The handler's context carries the identity (visitor and user)
  from the framework, in every CALL (`decision-sessions.md`).
- [x] The handler's context carries a random source seeded per
  operation: `random.id(name)`, `random.int(name, n)`,
  `random.bytes(name, n)` in every phase, drawn by name from a 32-byte
  seed (the HMAC of the operation's reference under the server's key)
  that every CALL carries (protocol 13; `handler_random.zig`,
  `decision-handler-random.md`). Native Zig handlers have it as
  `ctx.fw.random`.
- [x] The build refuses an `async` route, prefetch, handle or render
  (dbdae02, 2026-12-10).
- [x] The build refuses `await`, promises, `Date.now`, `new Date()`
  without an argument, `Math.random`, `fetch` and timers in the body of
  handle and render, as it refuses waiting in a prefetch (2026-12-12,
  `nondeterminism_check` in `src/annotation_body_checks.zig`). It reads the
  code of the annotated function's own body, in route, prefetch, handle
  and render: comments, strings and a template's text are not code, a
  template's `${...}` parts are. Also refused: `new Date` with no
  parentheses, `Date()`, `performance.now(`, `crypto.randomUUID(` and
  `crypto.getRandomValues(`, `setImmediate(`, `queueMicrotask(`. Not
  read: a helper the handler calls, module-level state (both below,
  under "Deferred"), and a global reached another way
  (`globalThis.fetch(`). A worker is exempt.
- [x] The sidecar refuses a promise returned by handle or render (which
  also ends the lost-writes defect): at load (an `async` function) and
  at the call (dbdae02, `packages/ts/src/synchronous.ts`).
- [x] The sidecar withholds the clock, randomness, `fetch` and the
  timers while it calls route, prefetch, handle or render (2026-12-12,
  `packages/ts/src/ambient.ts`, `docs/internal/decision-handler-determinism.md`).
  Wrappers installed before the handler modules load throw when a phase
  is running: a helper in any file, a reference taken at load and a
  global reached another way are refused at the line that reached
  them, in the build's words, and a refusal the handler caught still
  fails the request. Also `process.hrtime` and `node:crypto`'s random
  functions. Still not caught: module-level state, synchronous file
  reads, `process.env`, clocks reached another way (`Intl`,
  `process.uptime`), `process.nextTick` (Node's streams call it from
  `console.log`).

### 2. One reference, one failure record

- [x] A reference per operation, taken with its slot as its time is
  (a worker's run: when its CALL is sent), at the start of every server
  log line about it (668f863 and stop 2;
  `docs/internal/decision-failure-record.md`).
- [ ] The reference carried in the CALL frame, in the sidecar's own log
  lines, and in a mutation's log entry: a wire and log change, in both
  languages.
- [x] Every failure makes one structured record: reference, operation,
  phase, kind (application, infrastructure, limit, protocol), the input
  (the exact CALL and answer, with `--failures-inputs`), and what was
  applied. Requests, stream re-renders, completions, crons and workers'
  runs (`<db>.failures`, `failure_record.zig`).
- [x] `tiger-web failures <db> [<reference>] [--raw]` lists the record
  and shows one in full, its CALL decoded (`failures_command.zig`).
- [x] Why a worker did not return is in that record, not in the
  completion's context (owner, 2026-12-12): whether it threw and with
  what, returned too much, ran out of time or lost its process is a
  developer's detail, as the teapot decision has it, and a handle
  decides on `ctx.outcome` alone. (Since 2026-12-17 a worker has no
  handle: its failure operation is given `ended`, `threw`,
  `no_answer` or `operation_failed`, and the record still holds the
  why; a worker is started once, `docs/guide/workers.md`.) Today the why is one line in the
  server's log and one in the sidecar's output, kept only as long as
  the operator keeps them; the log of writes does not hold it. The
  record should also name the dispatch (its log entry and index) and
  how many times the worker was started.
- [x] The teapot page shows the reference (668f863).
- [x] In `tiger-web dev` the page shows the record (still 200, framed
  for Datastar when the request is): `--failures-on-page`, which `dev`
  passes and nothing implies; production pages unchanged byte for byte
  (`decision-failure-record.md`, "The record on the page, in
  development").
- [x] Every record says how long its CALL took, in the server's ticks
  (`decision-failure-record.md`, "How long a CALL took").
- [x] A two-trip failure names its operation (668f863).
- [ ] Log lines carry timestamps.
- [ ] Sidecar requests are counted per operation and outcome.

### 3. Capture, replay, and running a lifecycle function

- [x] Failures are kept, in a fixed space allocated at startup, under
  the rules the owner set (`decision-failure-record.md`).
- [x] Every invocation kept in development, not only failures, in the
  same file and format (`--failures-calls`, which `dev` passes; a record
  per CALL, both trips of a request; `decision-failure-record.md`,
  "Every call, in development").
- [x] `tiger-web replay <reference>` runs the same lifecycle function on
  the recorded inputs, locally, releasing no effects: the sidecar's own
  dispatch, given the recorded CALLs; the handlers' output, a throw's
  stack, a debugger through `NODE_OPTIONS`; the answer compared byte
  for byte and a difference decoded; `failures --export` keeps a
  record in a file of its own (`decision-failure-record.md`, "Replay").
- [x] Supplied inputs (part of the owner's command line): a recorded
  CALL written as text (`failures --export=<file>.json`), edited, and
  run (`replay <file>.json`): encoded by the server's own builders,
  answered through the shared dispatch, its status, writes, dispatches,
  session and page decoded, a throw's stack shown; exit 0, 1 or 2
  (`decision-failure-record.md`, "A CALL as text").
- [ ] The rest of the owner's command line: generated inputs (body
  types are parked), one phase alone (render on given rows, without
  handle), and a test that asserts on the answer through an API rather
  than replay's printed output and exit code. A whole CALL is run; a
  phase alone is not.
- [x] The replay tool works for a TypeScript project (`tiger-web new`'s
  and examples/ecommerce-ts: the CLI installs the SDK's replay entry).
- [x] `tiger-web replay --all` replays every recorded call, each in a
  fresh process, and fails when any answer differs: the determinism
  check for what the build and the sidecar's guard cannot block
  (module-level state, files, the environment), run at the end of a
  project's test run or a `dev` session; a call not answered in 10 s
  is killed and named. It checks only the calls recorded, against the
  code as it is now
  (`decision-failure-record.md`, "Replay of every record").
- [x] Every record names the code that answered it: the sidecar hashes
  its handlers' source, the lockfile and the SDK at start and says so in
  READY (protocol 14); replay states its own and says whether a
  different answer came with the same code (a handler that depends on
  what it was not given) or changed code (`decision-failure-record.md`,
  "The handlers' fingerprint").

### 4. Simulating the application

**Now `docs/plans/check.md`** (2026-12-26): the design, the owner's
rulings and the order. What follows is what led to it.

**The next big gap (owner, 2026-12-25), under the principle in
`docs/internal/decision-correctness-tools.md`, and the next most
important thing to build (owner, 2026-12-25, later that day), ahead of
what is left of the syntax audit.** To be designed first, by a fresh
Fable session, then both advisers, then the owner, who rules on any
command. The questions for it:

- Where sensible inputs come from. The build knows an operation, its
  route and its statuses, and not the shape of its body; types are
  parked. Random bodies would mostly be refused, and a run of refusals
  proves nothing, so how is that seen and said?
  An idea for it is below, "Where inputs come from".
- How a developer states a rule of their data, and how few rules the
  tool is worth running with. With none it can still find a handler
  that throws, a constraint broken, an answer that replays differently.
- How much of the server is simulated. The simulation's time and faults
  are Zig's and run in one process; an application's handlers run in
  another. What must one seed repeat exactly?
- How a failing sequence is made short, and kept as a test.
- What it is called and what it replaces: `framework-fuzzer.md`
  (`tiger-web fuzz`, 2026-04-30) is an earlier design of part of this.

- [ ] The framework's seeded simulation runs the application's own
  handlers: random requests, worker completions, timeouts and crashes,
  checked against invariants the developer states, reproducible by seed.
- [ ] Load tests from the same scenarios.

#### Where inputs come from: an idea (2026-12-25)

Talked through with the owner, who likes inferring as the start and
expects it to grow into declared inputs. Not designed and not ruled on;
the syntax below only illustrates.

**First, infer; the developer writes nothing.**

| Source | Gives | Lacks |
|---|---|---|
| The page's own call, `action.create_item(genId(), { name })` | the names of the fields | which values make sense |
| Calls recorded in `dev` (`--failures-calls`), then varied | realistic values | what nobody clicked |
| The tables' constraints (1 to 100 characters) | the limits, and so the values at and just past them | a field that is no column |

**The run says what it did not reach.** The build knows each
operation's statuses, so a status never returned is reported
("`create_item` never returned `ok`"), and a run of refusals does not
read as a pass.

**Then, declare where inferring falls short.** Some limits are only the
developer's to know ("a quantity is 1 to 99"). An annotation on the
route, so that every language has it and no language's validation
library is needed:

```ts
// [route] .create_item
// match POST /items/:id
// input name: text 1..100
```

One declaration would serve four things: the values a test makes; a
build error for a page that sends a field the action does not take; a
body of the wrong shape refused before the handler runs; and, later,
the types each adapter gives its language. The report above asks for
one where it would help, and none is required.

Cautions:

- **A wrong shape is not a wrong value.** A missing field is a bug or
  an attack, and the framework may refuse it. A name of 101 characters
  is a person's mistake, and they are told so by the handler's own
  status. So a limit guides the tests and refuses nothing at run time.
- **A rule is not stated twice.** The table may hold the same limit: it
  is taken from there, or the build refuses the two when they differ.
- **It stays small**: text, number, yes or no, lists, plain limits. A
  rule between two fields is the handler's.

Open: types are parked (owner, 2026-12-12), and this takes up a part of
them, what comes into an action. Whether it may is the owner's.

### 5. Types and checks at build time

Parked (owner, 2026-12-12): types are not to be solved now; each
language's adapter is expected to expose them its own way.

- [ ] Types for rows, prefetched keys, bodies and statuses, generated
  from the schema and the annotations.
- [ ] The build runs the TypeScript type checker.
- [ ] SQL checked against the schema: tables, columns, parameters.
- [ ] `writes:` (the owner's, 2026-04-29) enforced, if it is still the
  design.
- [ ] The scanner gaps in `todo.md`: statuses returned through a
  variable, a mistyped phase word, the 16-status assertion.

## The failure record: decided 2026-12-12

The teapot page tells a user nothing, and a worker's completion no
longer sees why its worker did not return; both are sound only if the
why is kept. The architecture chat and a review from TigerBeetle's
principles that read the code advised; the owner agreed to what
follows, with the rule: "we view storage as cheap. Cheaper than
failure and debugging time."

- **Where.** A file of its own beside the database (`<db>.failures`),
  of fixed size, allocated at start, the oldest record overwritten;
  and one line in the server's log per failure. Not a table in the
  project's database (it may be what failed, and a failed transaction
  is rolled back before anything can be written). Not the write-ahead
  log (failures would become permanent history and keep bodies for
  ever). TigerBeetle has no counterpart: its inputs are durable before
  they run, so it never keeps one that did not commit.
- **What.** A header (reference, protocol version and registry
  checksum, operation, phase, kind, what the user was told, what was
  applied) and, when inputs are kept, the exact CALL frame the server
  sent and the answer or failure text that came back. The frame holds
  everything a handler is given (time, visitor, user, id, body, every
  query's rows), so it is the record that makes replay true, with no
  format of its own.
- **The reference.** A random 128-bit value taken when the slot is
  taken, as its time is. On the failure page, in every log line about
  the request, in the record. It says nothing about the application
  and does not open the record to whoever holds it.
- **Production keeps diagnostics by default; exact inputs are an
  opt-in.** Keeping bodies and rows makes a failure replayable and puts
  users' data in a file. This is about whose data it is, not about
  disk. Development keeps everything, of every call, not only failures,
  in the same file and format.
- **Size.** Each slot holds the largest record whole (a CALL and its
  answer, 256 KiB each), so nothing is ever cut and a developer has
  nothing to declare. One setting, for whoever runs the server: how
  many slots, zero for none. The default is generous, set from
  measured record sizes.
- **Writing.** One write per failure, no sync, and it can never keep
  a request from being answered. A slot carries a checksum and a
  sequence; a torn write spoils only its own slot. Records lost or
  not written are counted.
- **Workers.** One record per run that did not return, named by its
  dispatch (log entry and index) and the attempt. A worker is never
  replayed: it talks to the outside. Its record explains.
- **What remains** (built: the reference, the file, the page, the
  log lines, every kind of operation's record, the inspection command;
  `docs/internal/decision-failure-record.md`): the reference in the
  CALL frame and the sidecar's own lines; timestamps on log lines;
  per-operation counts. Since built: every call recorded in
  development, replay, the record on the page in development, and a
  duration in every record.

What replay will and will not be, to be said in the guide as plainly:
it reproduces route, prefetch, handle and render when they depend only
on what they were given. A module-level variable or a read of the
environment breaks it without a word (a helper that reads the clock or
draws randomness no longer does: the sidecar refuses it, `ambient.ts`). A record run against newer code is a regression test,
not a reproduction, and replay says when the code is newer (the
handlers' fingerprint). Zig handlers have no frame, so no replay.

Deferred, with why:

- **An annotation for a developer to bound what is stored**: not
  needed; every size is already the framework's limit, a smaller bound
  would cut records that then cannot be replayed, and disk is the
  operator's concern.
- **"Never keep this operation's inputs"** (a password form). A real
  annotation, but it matters only where production is set to keep
  inputs. Starts when someone turns that on, or if the opt-in proves
  rarely used and full capture should become the default.
- **A hash of the finished record beside the reference** (the chat,
  for the owner's "replay it by a hash"). The reference finds the
  record; a hash adds a second name. Starts with replay, if a record
  must be named apart from the request.
- **Keeping the first failures of a storm** apart from the ring.
  Starts if a storm is seen to overwrite its own cause.
- **Refusing module-level state in a handler at build.** Would close
  the largest hole in replay; reads source, per language. Found after
  the fact, on the calls recorded, by `replay --all`.
- **Reading the helpers a handler calls.** The build's refusals of
  time, randomness, the outside and waiting read the annotated
  function's own body; a helper in the same file or another module is
  not read. The sidecar now refuses these at run time, helpers
  included (`ambient.ts`), so the build's reading of helpers would only
  move the error earlier. Would need the call graph, per language;
  starts with module-level state, which needs the same.

## What the example's bugs ask of the framework (2026-12-12)

A review of the example's handlers found eleven bugs of the shop's own
(fixed in fec005a). None was found by a test. The owner asked what the
framework could have provided so that each was impossible or caught.
Two reviews answered: the architecture chat, and a review from
TigerBeetle's principles that read the code. This is what both agree
on, where they differ, and what the owner decided. The sections after
the next one are the reviews as they were given; where they say
"proposed", the next section says what became of it.

The division both reviews reached: the build prevents mistakes of
structure, the boundary enforces what comes in, SQLite refuses invalid
state, and simulation finds wrong business rules. Four of the eleven
bugs (a product named twice, a timeout written as a failed payment, a
late failure over a paid order, anyone reading an order by its id) are
business rules. No annotation prevents them; only the simulator finds
them.

### Where each suggestion stands (owner, 2026-12-12)

The owner's rule for this round: correctness fixes are welcome; types
are not to be solved now ("that's a hard problem and each adapter will
probably be in charge of exposing types to its own language"); the
change to what a render returns waits.

**Being built**

- **A malformed id is never turned into another id.** A defect of the
  framework's: no padding, no zeros for bad digits. A request whose id
  is malformed is a request no route matches. A request with no id at
  all still gives a handler the zero id (see deferred).
- **`esc` escapes the single quote**, in TypeScript and in `html.zig`.
- **A render that returns anything but a string is refused**, not
  printed as `[object Object]`.
- [x] **A completion says how its worker ended** (owner: "Yes"):
  `ctx.outcome` is `"returned"`, `"failed"` or `"no_answer"`;
  `worker_failed` is removed; `ctx.body` cannot be read unless the
  worker returned; the build requires the handle to name all three.
  Replaces sections 6 and 7 of `decision-worker-api.md`. Done
  2026-12-12.

**Deferred: each with why, and what would start it**

- **A render returns Html, not a string** (an `html` template that
  escapes its values). Why: the thing to solve is one mistake, a
  forgotten escape, and the change is the largest on the list: it
  reverses `decision-handler-owns-response.md` ("render returns a
  string, zero framework API"), puts a tag on every render, and needs a
  context-aware tag, a fuzzer and a change to Zig's helpers. The owner:
  "We need to hang on with the HTML change." Starts if the build check
  below cannot give a real guarantee at a reasonable size.
- **A build check on renders** (every value put into a page is
  `esc(...)`, an id or a number, or an explicit `raw(...)`; a render
  still returns a string). Both reviews prefer it to the Html type: it
  checks that HTML is built safely without owning how it is built, and
  it checks branches that never ran. Why deferred: by text matching it
  is unreliable around helpers, joined arrays and concatenation, so it
  needs the scanner to read TypeScript as syntax, which is the parser
  question below. Not yet tried against the example's renders. Starts
  with that trial, and the owner's word.
- **The scanner reading TypeScript with a real parser.** Why: the
  reviews differ (the chat: TypeScript's own parser, first; the
  TigerBeetle review: no parser written in Zig, and it is not needed
  yet), and TypeScript's parser means the build runs Node, which it
  does not today. Starts when a check that needs it is wanted (the
  render check is the first).
- **Types** (the type checker in the build, generated types for each
  operation, rows typed from the schema). Why: the owner, above; each
  language's adapter is expected to expose types its own way, so it is
  not the framework's to solve first. Phase 5 above is parked with it.
- **A request with no id gives the handler the zero id.** Left as it
  is. Why: an operation with no id (a list page) is legitimate, and
  changing what `ctx.id` holds then changes what every handler sees.
  The example refuses the zero id in its own routes. Starts with a
  decision on what a handler should see when there is none.
- **The build says, per operation, how many round trips it takes and
  why; a prefetch the scanner cannot read fails the build unless its
  SQL is visibly built at run time.** No syntax. Why deferred: not a
  correctness fix; a comment costs a round trip, not a wrong answer.
  Listed in `todo.md`. Starts when the scanner is next worked on.
- **The simulator for a developer's handlers** (phase 4 above), with
  the checks that need nothing from the developer (no request reaches
  the failure page; a marker string never appears raw; unordered rows
  reversed; two identities; completions twice and late). Both reviews:
  the piece that matters most, and the only one that finds the four
  business-rule bugs. Why deferred: the largest piece of work in this
  plan, after phases 1 to 3 that it rests on.
- **A declared body shape on the route.** The reviews differ: the chat
  would build a narrow validator called in route; the TigerBeetle
  review would defer, as a second source of truth beside route's own
  parsing. The check it was meant to give (writes per item against the
  write limit) does not hold: the scanner gives up at a loop. Why
  deferred: without types it has little to give; the example checks
  its body by hand. Starts with types, or with a second project that
  repeats the example's mistakes.
- **A write that must change exactly one row**
  (`db.execute(...).expectRows(1)`). From the chat. Why deferred: new
  API, and no bug found needs it: the example's guarded update is
  right once written. Starts if guarded status changes keep going
  wrong.
- **Naming, in a completion, which dispatch it is for** when two were
  sent for one id (since 2026-12-17: in the operation a worker's run
  submits). From the TigerBeetle review. Why deferred: new API,
  and no bug found needs it.
- **Write ownership (`// writes:`)**: after the MVP, as the owner
  placed it (`todo.md`). It would have prevented none of the eleven.
  When built, the columns come from SQLite's authorizer at prepare,
  not from text.
- **Row ownership as a declared rule** (a table marked as belonging to
  a visitor or user, every query on it bound to who asks). Deferred by
  both reviews. Why: a bound parameter does not prove the query is
  restricted, and organisations, staff and public pages need
  exceptions; authorization stays the application's. The simulator's
  two identities instead.
- **A build warning for `LIMIT` with ties.** Why: the simulator's
  reversed order finds it without reading SQL as text.

**Not done, plainly**

- **The build rewriting plain templates to escape by itself** (as JSX
  and Svelte do). The code would no longer do what it says when run
  outside the build, which a test or a replay of one lifecycle
  function must be able to do.
- **`js()` and `url()` encoders** for values inside scripts, Datastar
  expressions and addresses. They promise a safety they cannot give
  (a JSON literal is not safe in an attribute; an encoded address can
  still be a dangerous scheme). An id or a number is safe there; a
  string is the developer's to keep out.
- **A schema language** beside TypeScript and SQLite.
- **Declared status transitions, or any state-machine language.** A
  trigger in the schema is the database's own tool for it.
- **A ban on two writes to one row in a handle**, at build or at run
  time. Rows are values the build cannot see, and `SET x = x - ?`
  twice is legitimate.
- **A warning when a live page's query ignores who is asking.** Public
  live pages are legitimate, and the build has errors, not warnings.
- **Proving a handle's write count from a list's bound.**
- **Authorization inferred from the text of a query.**
- **Generated types that fall back to `any`**, if types are ever
  generated: what is not known is `unknown`.
- **Calling simulation proof.**
- **A TypeScript parser written in Zig.**

### The bugs and what would have caught each

| Bug | At build | At the boundary | Only by simulation |
|---|---|---|---|
| 1. Same product twice in one order | nothing | the unique key (failure page) | changed requests; no request may reach the failure page |
| 2. A missing id became all zeros | the scanner refuses the zero id | strict ids | two requests collide |
| 3. Body items not checked | types (`unknown` body) | a body check in route | changed requests and an invariant |
| 4. Over 10 items hit the write limit | nothing sound | the write limit (failure page) | sizes at the limits |
| 5. Values in HTML not escaped | types and escaping HTML | escaping HTML | a marker string that must never appear raw |
| 6. A route id inside a Datastar expression | nothing | strict ids | the marker string |
| 7. A timeout written as "failed" | nothing; the outcome removes the ambiguity | | the effect happens, then the timeout |
| 8. A late failure overwrote "paid" | nothing | a trigger in the schema (the shop's) | completions twice and late |
| 9. Any visitor could read an order | nothing sound | | two identities and an invariant |
| 10. `LIMIT` with ties | a check on literal SQL | | results compared with the order of ties reversed |
| 11. Everything `any` | generated types | | |
| A comment in a prefetch cost a round trip | the scanner reads it or refuses | | |

### Proposed, in order

**First: three that ask nothing or little of the developer.**

- [ ] **Strict ids.** A missing or malformed id is refused; nothing is
  zero-filled or padded. Most of the bug is the framework's own code:
  `routedId` in `packages/ts/src/route_request.ts` returns zeros and
  pads, `answer.ts` writes a non-hex digit as zero, `server.zig` and
  `prefetch_params.zig` read a bad id as zero, and the scanner treats
  the zero as legitimate. TigerBeetle has the rule
  (`id_must_not_be_zero`). No new syntax. Open: what a refused id
  gets (the route does not match, or the failure page), and whether a
  project may use `:id` for something that is not a 128-bit id.
- [x] **How a worker ended.** The completion's context says
  `returned`, `threw` or `no answer`, with the result only when it
  returned. The server already sends the outcome on the wire
  (`sidecar_dispatch.zig`); the SDK folds it into `worker_failed`.
  Built 2026-12-12 as `ctx.outcome`: `"returned"`, `"failed"`,
  `"no_answer"` ("Where each suggestion stands").
  Replaces `worker_failed`, so it is a change to what a developer
  writes. Both reviews: no outcome but `returned` says the outside
  effect did not happen, and the guide must say so.
- [ ] **HTML that escapes by default.** A render returns the result of
  an `html` template, whose values are escaped unless marked trusted;
  the sidecar refuses a plain string from a render, as it refuses a
  promise, so no type checker is needed to enforce it. Limits, both
  reviews: escaping HTML is not enough inside a script, a URL or a
  Datastar expression (the browser undoes it before Datastar reads the
  attribute), and today's `esc` does not escape `'`. The smallest
  sound form escapes text and quoted attributes and refuses a value
  placed in an expression. The only item here with no precedent in
  TigerBeetle. A new thing to write on every render.

**Second: the scanner reads it or refuses.** A prefetch the scanner
cannot read takes two round trips only when its SQL is visibly built at
run time; otherwise the build fails. The build prints, per operation,
how many trips it takes and why. No syntax. This ends the silent
fallback, which is the real danger of text matching.

**Third: types (phase 5 above).** The build runs the type checker, and
generates each operation's types: handle's statuses as render's union,
a worker's arguments and result, rows from preparing the literal SQL
in SQLite against the schema. What cannot be known is `unknown`, never
`any`. The reviews differ on the parser:

- The chat: replace text matching with the TypeScript compiler's own
  parser before generating types; types from text matching compound
  its weaknesses.
- The TigerBeetle review: not a parser written in Zig (an unbounded
  grammar), and types are sound without one if unknowns are `unknown`
  and the checker then checks the scanner's reading of the statuses.

Proposed: the checker first, generated types with `unknown`, and the
scanner's parser decided when the generated types show what text
matching gets wrong. Using TypeScript's own parser would mean the
build runs Node, which it does not today: the owner's call.

**Fourth: the simulator (phase 4 above), with checks that need nothing
from the developer.** Beyond the invariants a developer states, the
TigerBeetle review proposed checks the framework can make by itself:

- No generated request may reach the failure page (bugs 1, 2, 4).
- Generated strings carry a marker; a page holding it raw fails
  (bugs 5, 6).
- Each seed runs twice, with the order of unordered rows reversed
  (SQLite's `reverse_unordered_selects`), and the pages must match
  (bug 10; the effect on ties is likely, not verified).
- The developer gives one example request per route; the simulator
  changes it (duplicates, dropped fields, sizes at the limits).
- Worker faults: a completion twice, a late failure, the effect before
  a timeout (bugs 7, 8).
- Two identities, each trying the other's rows (bug 9).

Both reviews call this the piece that matters most; it is also the
largest.

**Smaller, from the chat, each a new thing to write:**

- [ ] A write that must change exactly one row
  (`db.execute(...).expectRows(1)`, checked by the server, the
  transaction refused otherwise). Opt-in. For guarded status changes.
- [x] Lean on SQLite's own `CHECK` and `UNIQUE` in a project's schema,
  and make a refused constraint say which one in the failure record.
  Done 2026-12-13: `docs/internal/decision-application-rules.md`.

### The two that change what a developer writes: second round

The owner asked whether these two are in the direction of the syntax
design (the architecture chat) and sound by TigerBeetle's principles
(a review that read the code). Both say yes to each, with changes.
Still proposals.

**A render returns Html.** The chat: the recorded goal is an ordinary
function that produces the current HTML, with the HTML a region that
tooling in any language can recognise; `html` templates are a step
toward it, and no final spelling was ever decided. Nothing earlier
needs revisiting. The changes asked for:

- The rule is stated across languages first: a render builds HTML from
  parts that distinguish markup from data. `html` is TypeScript's
  spelling. `html.zig` does not meet the rule today: `raw` takes any
  bytes and `escaped` leaves `'`; markup would have to be a
  compile-time literal.
- The tag allows by name and refuses the rest: text, and quoted values
  of ordinary attributes, are escaped; a value in a tag or attribute
  name, an unquoted value, a script, a style, an `on*` or `data-*`
  attribute, or a URL is refused. An unknown context then fails closed.
  No general `js()` or `url()` encoders.
- An id or a number is safe in every context and is accepted where a
  string is refused. Without this the example's own live page is
  refused: `data-init="@get('/orders/${id}')"`.
- `esc` leaves the developer's API; `trusted()` is the one exception a
  reader can search for. `null`, `undefined` and objects are refused,
  not printed (today the sidecar prints `[object Object]`).
- The build also refuses an untagged template in a render: the refusal
  at run time fires only on branches that ran.
- A fuzzer of its own, checked against an HTML parser: hostile values
  never add an element or an attribute.
- It reverses a recorded decision: `decision-handler-owns-response.md`
  ("render returns a string, zero framework API"), and the signature in
  `decision-multi-language-sidecar.md`. It needs a decision that
  replaces them.

**A completion says how the worker ended.** Both: three values,
`"returned" | "failed" | "no_answer"` ("failed" also covers a result
that did not fit), one vocabulary on the wire and in the SDK. Changes:

- `ctx.body` cannot be read unless the outcome is `returned`. Today a
  failed completion has `body = {}`, so `ctx.body.charge_id` writes
  NULL without a word.
- The build's check: all three values named, or a `switch` with no
  `default`; mentioning `ctx.outcome` proves nothing. The type checker
  replaces it later.
- The guide says what the context does not promise: a worker may run
  more than once; after `no_answer` it may still be running and its
  effect may land; a second completion can follow a machine failure;
  neither `failed` nor `no_answer` means nothing happened outside.
- Open: two dispatches for one id share `ctx.id`; whether the context
  should name which dispatch a completion is for.
- It changes `decision-worker-api.md` (sections 6 and 7).

### Deferred or refused, as the reviews gave it

What became of each: "Where each suggestion stands", above.

- **A declared body shape on the route** (the reviews differ). The
  chat: build narrowly, as a validator called in route, not a
  directive. The TigerBeetle review: defer; it is a second source of
  truth beside route's own parsing, and the build cannot count writes
  per item because the scanner gives up at a loop. Proposed: defer
  until types exist; the simulator's changed requests cover the bug.
- **Write ownership (`// writes:`)**: after the MVP, as the owner
  placed it. It prevents none of the eleven. When built, the columns
  come from SQLite's authorizer at prepare, not from text. Declared
  status transitions: refused by both. Triggers are left out as
  hidden control flow (`docs/internal/decision-application-rules.md`).
- **Row ownership as a declared rule**: deferred by both. A required
  `visitor` or `user` parameter proves a parameter is bound, not that
  the query is restricted, and organisations, staff and public pages
  need exceptions. The simulator's two identities instead.
- **Refused by both**: a schema language, a state-machine language, a
  ban on two writes to one row, a warning on live pages whose query
  ignores who asks (public live pages are legitimate), generated types
  that fall back to `any`, and simulation described as proof.

## Application rules: explored, 2026-12-13

How an application's own business rules are kept (constraints,
assertions, an after-write check, commit-time invariants, invariants
only in a simulator, triggers, write primitives, a developer's model,
the application simulator), what each buys and costs, the verdict, and
what would reopen each: `docs/internal/decision-application-rules.md`.
In short: rules go in the data and a violation is refused as an
ordinary result; nothing new is built until a real application shows
the need. Phase 4 above (the simulator) stays as planned, not begun.

## The owner's calls

- From the example's bugs (above, "Where each suggestion stands"):
  decided 2026-12-12 for the correctness fixes and the worker's
  outcome. Open: whether the build check on renders is tried; whether
  the build may run Node for TypeScript's parser. What a handler sees
  when a request has no id is answered: `ctx.id` is `null` (owner,
  2026-12-26).
- Whether production keeps failure records, how many, for how long, and
  what of a request's data may be kept.
- Whether `writes:` is still the design.
- What the development page shows.
- ~~Whether a project can give its own failure page.~~ Answered (owner,
  2026-12-10): the failure page is generic and plain, and a project
  cannot give its own yet. Making it configurable is a to-do
  (`todo.md`), not allowed now.
- Redirects (3xx): deferred (owner, 2026-12-10), to be decided when the
  client side of the framework is built. The shape discussed, not
  decided: a render returns "go to this address" in place of a page,
  and the framework picks a 303 for a navigation and a Datastar script
  event for a Datastar request.
- The order of the phases. Proposed as numbered: determinism first,
  because replay rests on it and it ends a defect that loses writes.
