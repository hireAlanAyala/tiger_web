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
- [x] The handler's context carries the identity (visitor and user)
  from the framework, in every CALL (`decision-sessions.md`).
- [ ] The handler's context carries a random source seeded per request.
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

## What the example's bugs ask of the framework (2026-12-12)

A review of the example's handlers found eleven bugs of the shop's own
(fixed in fec005a). None was found by a test. The owner asked what the
framework could have provided so that each was impossible or caught.
Two reviews answered: the architecture chat, and a review from
TigerBeetle's principles that read the code. This is what both agree
on, where they differ, and what is proposed. **Nothing here is built
or decided: every item that changes what a developer writes is the
owner's call.**

The division both reviews reached: the build prevents mistakes of
structure, the boundary enforces what comes in, SQLite refuses invalid
state, and simulation finds wrong business rules. Four of the eleven
bugs (a product named twice, a timeout written as a failed payment, a
late failure over a paid order, anyone reading an order by its id) are
business rules. No annotation prevents them; only the simulator finds
them.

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
- [ ] **How a worker ended.** The completion's context says
  `returned`, `threw` or `no answer`, with the result only when it
  returned. The server already sends the outcome on the wire
  (`sidecar_dispatch.zig`); the SDK folds it into `worker_failed`.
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
- [ ] Lean on SQLite's own `CHECK` and `UNIQUE` in a project's schema,
  and make a refused constraint say which one in the failure record.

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

### Deferred or refused, with why

- **A declared body shape on the route** (the reviews differ). The
  chat: build narrowly, as a validator called in route, not a
  directive. The TigerBeetle review: defer; it is a second source of
  truth beside route's own parsing, and the build cannot count writes
  per item because the scanner gives up at a loop. Proposed: defer
  until types exist; the simulator's changed requests cover the bug.
- **Write ownership (`// writes:`)**: after the MVP, as the owner
  placed it. It prevents none of the eleven. When built, the columns
  come from SQLite's authorizer at prepare, not from text. Declared
  status transitions: refused by both; a trigger is the database's
  tool.
- **Row ownership as a declared rule**: deferred by both. A required
  `visitor` or `user` parameter proves a parameter is bound, not that
  the query is restricted, and organisations, staff and public pages
  need exceptions. The simulator's two identities instead.
- **Refused by both**: a schema language, a state-machine language, a
  ban on two writes to one row, a warning on live pages whose query
  ignores who asks (public live pages are legitimate), generated types
  that fall back to `any`, and simulation described as proof.

## The owner's calls

- From the example's bugs (above): whether strict ids, the worker's
  outcome and escaping HTML are built, and when (before or after the
  MVP); what replaces `worker_failed`; whether the build may run Node
  for TypeScript's parser.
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
