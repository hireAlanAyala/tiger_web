# Developer primitives: building and debugging on Tiger Web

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
- [ ] The handler's context carries a random source seeded per request,
  and the identity, from the framework (Zig handlers get the identity
  today; the CALL frames do not carry it, so this is a wire change).
- [x] The build refuses an `async` route, prefetch, handle or render
  (dbdae02, 2026-12-10).
- [ ] The build refuses `await`, promises, `Date.now`, `new Date()`
  without an argument, `Math.random`, `fetch` and timers in the body of
  handle and render, as it refuses waiting in a prefetch.
- [x] The sidecar refuses a promise returned by handle or render (which
  also ends the lost-writes defect): at load (an `async` function) and
  at the call (dbdae02, `packages/ts/src/synchronous.ts`).

### 2. One reference, one failure record

- [ ] A reference per request, given when the request is dispatched,
  carried in the CALL frame, in every server and sidecar log line about
  the request, and in a mutation's log entry.
- [ ] Every failure makes one structured record: reference, operation,
  phase, kind (application, infrastructure, limit, protocol), the input
  (the body, a failing query's parameters), and what was applied.
- [ ] The teapot page shows the reference; in `tiger-web dev` it shows
  the record (still 200, framed for Datastar when the request is). The
  page itself exists since da17a4c (`src/framework/failure_page.zig`),
  with no reference.
- [ ] Log lines carry timestamps; a two-trip failure names its
  operation; sidecar requests are counted per operation and outcome.

### 3. Capture, replay, and running a lifecycle function

- [ ] Records are kept: every invocation in development; in production
  failures only, in a fixed space allocated at startup, under rules the
  owner sets.
- [ ] `tiger-web replay <reference>` runs the same lifecycle function on
  the recorded inputs, locally, releasing no effects.
- [ ] The SDK runs any lifecycle function on a record or on supplied or
  generated inputs, and a test can assert on its status, writes,
  dispatches and page (the owner's command line).
- [ ] The replay tool works for a TypeScript project.

### 4. Simulating the application

- [ ] The framework's seeded simulation runs the application's own
  handlers: random requests, worker completions, timeouts and crashes,
  checked against invariants the developer states, reproducible by seed.
- [ ] Load tests from the same scenarios.

### 5. Types and checks at build time

- [ ] Types for rows, prefetched keys, bodies and statuses, generated
  from the schema and the annotations.
- [ ] The build runs the TypeScript type checker.
- [ ] SQL checked against the schema: tables, columns, parameters.
- [ ] `writes:` (the owner's, 2026-04-29) enforced, if it is still the
  design.
- [ ] The scanner gaps in `todo.md`: statuses returned through a
  variable, a mistyped phase word, the 16-status assertion.

## The owner's calls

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
