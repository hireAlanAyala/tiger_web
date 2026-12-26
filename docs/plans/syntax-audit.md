# Syntax audit

The owner is reviewing what a developer writes, one piece at a time
(started 2026-12-13). Each piece is looked at on the surface: how it has
to be written today. The architecture chat is asked whether it is
correct, and the owner gives the verdict. Nothing is built during the
audit unless the owner says so for a piece; what a verdict asks of the
code is listed under "Owed" and worked after.

What comes after the audit, in the owner's order: the poly-language
adapters (which "will expose the correct adapter primitives for all
languages. Including the typescript"), an agent building a small project
in an isolated machine with its issues documented, then a real
application.

## The pieces

1. The annotations and the file. **Reviewed 2026-12-13.**
2. Route: `// match`, `// query`, what `route` is given and returns.
   **Reviewed and closed 2026-12-13.**
3. Prefetch: named `db.query` and `db.queryAll`, parameters, one trip
   and two. **Reviewed 2026-12-13.**
4. Handle: `ctx`, `db.execute`, the status it returns.
   **Reviewed 2026-12-13.**
5. Statuses: plain strings, and the render that must cover each.
   **Reviewed 2026-12-13.**
6. Render: a string, `esc` and the helpers, Datastar pages.
   **Reviewed 2026-12-13.**
7. Identity and sessions: visitor, user, sign in, sign out, revoke.
   **Reviewed 2026-12-13.**
8. Time and randomness: `now`, `random.id`, `.int`, `.bytes`.
   **Reviewed 2026-12-16.**
9. Assertions and helpers: `assert`, `unreachable`, `price`, `shortId`.
   **Reviewed 2026-12-16.**
10. Workers: `// [worker]`, `// timeout`, `worker.name(id, body)`, the
    completion and `ctx.outcome`.
    **Reviewed 2026-12-16. Built 2026-12-17** (the named operation,
    `// failed`, worker processes; protocol 16).
11. Crons: `// [cron]`, `// every`.
    **Reviewed 2026-12-16.**
12. Live pages: `// live`.
    **Reviewed 2026-12-16.**
13. Schema and rules: `schema.sql`, migrations, `schema apply`.
    **Reviewed 2026-12-17.**
14. Project files: `.tigerweb`, `package.json`, the generated
    `tigerweb/` directory.
    **Reviewed 2026-12-17.**
15. The CLI and its flags.
    **Reviewed 2026-12-17.**
16. The text form of a CALL (`failures --export`, `replay`).
    **Reviewed 2026-12-17.** Every piece is now reviewed; the work owed
    is listed under each.

## 1. The annotations and the file

As written today (the scaffold's handler):

```ts
// [route] .create_item
// match POST /
export function route(req: RouteRequest): RouteResult | null { ... }

// [prefetch] .create_item
export function prefetch() { return {}; }

// [handle] .create_item
export function handle(ctx: HandleContext, db: WriteDb): string { ... }

// [render] .create_item
export function render(_ctx: RenderContext): string { ... }
```

A comment above each function: the phase in brackets, a dot, the
operation's name. Directives are further comment lines under it
(`// match`, `// query`, `// live`, `// timeout`, `// every`). Nothing
is registered in code; `tiger-web build` scans the comments.

### The owner's verdict, 2026-12-13

- **The function's name is not checked against its phase.** "We don't
  care to validate the function names with their phase."
- **Phases may be anywhere.** "We don't care if the operations are
  scattered between files or all in one file for the phases."
- **A skipped phase is still written.** "Skipped phases must still be
  documented. This makes it obvious so that we can see that they were
  explicitly skipped." So the annotation with no function under it
  stays, and a phase is never left out silently.

What follows from it (the session's reading, not the owner's words): the
annotation is the declaration, and it binds the function under it. That
is why the operation's name is on every phase: each annotation stands
alone, wherever its function is. The chat's proposal to declare the
operation once per file (`// [operation] .name`) does not fit this and
is not taken up. The leading dot was not ruled on; it stays as it is.

### The chat's view (2026-12-13)

Keep the comment annotations, generated registration and the operation
as the unit. It found no decision in its history that required the
repeated name, the dot or the fixed function names. Against the
alternatives: decorators differ per language; an exported object imposes
a structure; registration calls make a declaration executable; a file
name as the operation's name means a rename renames the operation. It
would let an absent handle be absent (the owner decided the opposite)
and would declare the operation once per file (not taken up).

Framework, the same in every language: the operation's name, the
phases, the annotation's words, route matching, which phases are
required. The adapter's own: how a function is declared and exported,
the comment mark, types, how a phase maps to a function.

### Owed (the code does not yet do what the verdict says)

Nothing is owed now. Read from the code on 2026-12-13, and recorded as
mission critical at the top of `todo.md`: a handle under another name
never ran and its writes were never made, and two operations in one
file ran the first one's functions, both without a word from the
build. Done on 2026-12-17 (branch `fix-phase-binding`), in two rounds.

- ~~**The TypeScript adapter finds a phase by a fixed name in one module
  per operation**, not by its annotation.~~ **Done.** The scanner reads
  the function under each annotation once, in its one walk over a file
  (`declaration_parse`, `src/annotation_binding.zig`): its name, and
  where its header and body are, which every check of the phase's code
  reads. The manifest carries the name (`"function"`); `codegen.ts`
  imports exactly that function for that phase of that operation into
  a `phases` table that holds exactly the phases of the operation's
  kind (a skipped handle as `handle: null`), and the sidecar checks the
  table when it loads and calls it.
- ~~**Zig handlers are called by fixed names in one file per
  operation.**~~ **Done.** The scanner writes the project's native
  handlers as a table (`handlers` in the project file): each phase is
  the function under its annotation, in any file and under any name.
  The framework reads each operation's types from those functions'
  signatures. What a Zig handler file exported only for the fuzzer is
  named in a table of the project's (`fuzz_hooks`, below).
- ~~What the build says for two operations in one file was not checked;
  under the verdict it must simply work.~~ **Done**, in TypeScript and
  in Zig, tested end to end.
- **Only a handle may be skipped**, and only a request's (below); a
  route, prefetch or render annotation with no function is an error.
  Whether any other phase may be skipped is for the piece that owns it
  (2, 3, 6).

Tests: `packages/ts/test/binding_test.ts`,
`src/project_tests_binding.zig`, `src/annotation_binding_test.zig`,
`src/framework/handler_dispatch_test.zig`.

### The owner's rulings, 2026-12-17

- On the three gaps the first round left (the function under an
  annotation found again by each check, a TypeScript table that was not
  exact, Zig not bound by annotation at all): "Do it in the most
  fundamentally correct way." Each was fixed at its root, not checked
  around.
- What a Zig handler gives the fuzzer (its message generator, and its
  `input_valid`): "A table in fuzz_messages.zig". So `fuzz_hooks` in
  `examples/ecommerce-zig/fuzz_messages.zig`, one entry per native
  operation; `src/fuzz.zig` refuses at compile time a native operation
  without one.
- Stricter rules for what is written, shown to the owner and in:
  - **One comment rule.** Under an annotation come only its directives
    (`// match`, `// query`, `// live`, `// @param`, `// timeout`,
    `// every`, each under its own phase) and then its function. Any
    other comment there is refused, Zig's `///` and a mistyped
    directive included: a comment goes above the annotation.
  - **An arrow whose body is an expression ends with `;`**: the build
    reads the body to that `;`, and refuses an arrow without one.
  - **A phase function takes no type parameters**: the framework calls
    it with one type.
  - **Only a request may skip its handle.** A worker's `[handle]`
    commits what the worker returned and a cron's is what the cron
    does: each needs a function.
  - **`[worker]` is TypeScript only**, as `[cron]` already was.

## 2. Route

As written today:

```ts
// [route] .create_product
// match POST /products
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const name = String(parsed.name || "");
  if (name.length === 0) return null;
  const id = String(parsed.id || "");
  if (!/^[0-9a-f]{32}$/.test(id)) return null;
  return { id, body: { id, name } };
}
```

`// match METHOD /path/:name`, one per operation; `:id` is a 128-bit id
and a malformed one does not match; `// query q` puts a query-string
value in `req.params.q`. `route` is given the method, path, the body as
a raw string, the params, and the operation's time, visitor, user and
randomness. It returns `null` or `{ id?, body? }`; the returned `body`
is what the later phases are given, not the request's.

### The owner's verdict, 2026-12-13

**One primitive: a route passes the operation's data on, or it refuses,
and a refusal has no reason.**

- A route checks shape: can this request be made into the operation's
  data at all. What a person can get wrong and should be told ("that
  name is taken", "a name is required") is a status a handle returns
  and a render explains, as it is today.
- No `reject` and no `decline`. The owner: two primitives were
  "confusing. Maybe we just need one primitive instead of two", and of
  a bad form explaining itself, "Why would a bad form need to express
  itself?"
- The owner, on the result: "I think this matches our teapot philosophy
  and we provide more tools to deduce what happened from the real
  inputs." So a refused request is explained to the developer by the
  tools (its real input, which route refused it), not to the browser.

What follows from it (the session's reading, to be confirmed where it
adds anything):

- A refusal means "malformed", never "not mine". The address decides
  which operation owns a request: the annotations alone, checked by the
  build, so that no two operations can match one request. A route's
  code no longer chooses among operations, and the server's reroute
  (guess an operation, let its route decline, try another) goes away.
- Nothing defaults in silence: not the all-zero id for a missing one,
  not the request's raw body passed on when a route gives none, not an
  id that does not parse turned into a refusal without a word.
- Under `dev`, a refused request is visible: which route refused it,
  and what it was sent.

### What was explored on the way, and why it was left

- **A reason a route can give** (`reject`), going straight to render.
  Proposed by the chat, supported by the TigerBeetle review. Left: an
  honest visitor's form is stopped by the page's own rules before it is
  sent; a malformed request is a bug in the developer's page or a
  hand-made request, and neither needs a designed answer. TigerBeetle
  itself refuses a malformed message at its boundary with no reason and
  gives reason codes later, in the function that decides, after the
  reads (`state_machine.zig` `input_valid`, then `execute`); it runs the
  reads even for events that turn out invalid.
- **Decline** ("not mine, try the next operation"), which is what
  `null` means today. Left: in the example one address in 24 is shared
  (`GET /products`, list and search), and 22 `return null` are bad
  input passed off as "not mine".
- **Shapes for three outcomes**, each dropped with the outcomes: verb
  functions (`accept(...)`, `reject(...)`, `decline()`); one key naming
  the variant (`{ reject: { reason, body } }`); a flat record with
  `decision`; a uniform `{ status, reason, data }` (the owner's, for
  "things that all languages have so it looks the same or closely").
  What stays from them: a result is plain data, the same record in
  every language, checked by the adapter when the route returns and not
  by a rule about how it is written (the TigerBeetle review refused
  "written in place"); a literal word the build must know is collected
  as statuses are.

### The id: the owner's verdict, 2026-12-13

**The id is the developer's business. The framework never requires one
and never makes one up.** The owner, of a rule about which operations
must have an id: "Is this really something that the framework should
concern itself about. Or should we leave this to the user?"

- A route may pass an id on or leave it out. Left out, it is absent:
  not the all-zero id.
- A `:id` in an address stays strict (32 hex digits; a malformed one
  does not match): that is the framework parsing its own input.
- Logout has no id; it uses the user every phase is given.
- Making a repeated request harmless is the developer's SQL (a primary
  key, `INSERT OR IGNORE`). The guide says so, and gives as a recipe
  the browser making up a create's id, and `PUT /things/:id` for a
  create whose id is in its address.

Why (read from the code by a TigerBeetle review, 2026-12-13): the
framework uses a request's id for one thing, a parameter of the queries
it runs. The log entry holds no request id, and a worker is dispatched
with whatever id the handle passes. Whether an operation "names a
record" changes nothing the framework does.

Explored and left:

- **"An operation that writes must name its id; a read may have none"**
  (the owner's first rule, from the example: 17 of 25 operations carry
  an id and every one that writes a record does). The review rejected
  it: TigerBeetle asks whether a request names one object, not whether
  it writes; a read of one record needs its id; a cron writes with
  nothing to name; "writes" is decided by the build reading source
  text.
- **Logout given the user's id as its id**: the user is already given
  to every phase; two fields would mean one thing.
- **Each operation declaring whether it names a record** (the review's
  own rule), with a `// id` line for an id taken from the body, or
  every record-naming operation required to have `:id` in its address:
  rules with nothing of the framework's behind them.
- **The id as an ordinary field inside the data**, found by name: the
  review refused it (TigerBeetle's id is a fixed first field).
- **The id removed as a special field altogether**: would touch the
  wire and every handler; nothing asks for it.

### The record a route passes on

`{ id?, data }`: the object the later phases are given is `data`, not
`body` (the owner's word, in the uniform shape they proposed; `req.body`
stays the request's own). The id is not repeated inside it.

### A route's returned `params`: ruled 2026-12-22

A route may today return `{ params }`, spread into a two-trip
prefetch only; no handler of the example does. Deleted, by the
owner's "Do what tiger beetle wants for these": a route passes on
`{ id?, data }` and nothing else (`audit-build-1.md`, "Ruled by the
owner").

### Carried, with the review's recommendation, not ruled on

- **`// query q`**: the parameter is required for the route to match,
  and an empty value counts as present (treating `?q=` as absent would
  be a silent coercion); a second spelling for "must be absent" so that
  a list and a search can share an address; the build proves that no
  two operations can match one request (today a clash is a warning and
  the first match wins).
- **Reading a body**: the adapter gives a parse that never throws (a
  body that is not JSON is a refusal) and small typed readers that
  refuse a wrong type and never coerce or fill in a default. Plain
  functions, no schema language. Their names are not chosen.
- Path and query parameters share `req.params`: refuse a clash of names
  at build (the chat). One `match` per operation: kept (the chat).

### Owed

- The server and the SDK still treat `null` as "not mine" and reroute;
  the build allows two operations on one address.
- The three silent defaults above (`route_request.ts`).
- The example: routes refuse what a person can get wrong (an empty
  product name) where a handle's status should say it; routes check
  `:id` by a regular expression though the framework already refuses a
  malformed one; `String(parsed.name || "")` coerces, so an object sent
  as a name is accepted as the text `[object Object]`; search writes a
  zero id by hand. **Built 2026-12-25:** the coerced names of a product
  and a collection, and the check of `:id` in `get_order`. Left: a
  description, an email, a login code, an image's address and the
  template's item name are still coerced, and an empty name is still
  refused by the route.
- A refused request is not visible to the developer.
- The two runtimes read a query string differently: the TypeScript side
  decodes percent escapes and `+`, the Zig side passes the raw bytes
  (`parse.zig`). A repeated parameter takes the first value in both,
  without a word.
- A body that is not JSON makes the route throw, so the request fails
  as the sidecar's error and not as a refusal.
- **Built 2026-12-25:** the example filled in a price and a stock of 0
  when none was sent (`?? 0`); it refuses the request now. Still owed:
  the server's own parameters copy that defaulting
  (`prefetch_params.zig`, `.empty` and `.zeros`).
- The example's plain list declares `q` and refuses it in its route's
  code: ownership decided by code.
- Corrections to what this session said during the review: a route that
  returns nothing is read as a refusal, not as accepting; a request's
  id is not written into the log entry.
- `body` to `data` ("The record a route passes on"): every phase still
  reads `ctx.body` (and `msg.body`). A worker's own `ctx` came first: it
  has `ctx.data` since the worker change of 2026-12-17, built as
  recommended and not ruled (`worker-operations.md`, "Decided in
  building, not ruled"), while the operations a worker names and its
  failure operation read `ctx.body` until this rename.

## 3. Prefetch

As written today:

```ts
// [prefetch] .get_product
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  return {
    product: db.query("SELECT id, name FROM products WHERE id = ?1", msg.id),
  };
}
```

A prefetch declares named queries and reads nothing; the server runs
them and the rows are `ctx.prefetched.<name>` in handle and render.
`db.query` is one row or null, `db.queryAll` an array. One `return` of
an object written out, `SELECT` only, at most 16 queries, none that
uses another's rows. Whether the server runs the queries before calling
the sidecar (one trip) or asks the prefetch for them (two) is read from
how the function is written, and the build reports it.

### The owner's verdict, 2026-12-13

**A list's limit is said in the SQL, and it may not be left out.** The
owner: "I'd lean towards letting sql establish the limit instead of
inventing a new thing. As long as this is an invariant of most sql
languages. And let the future db adapters expose setting these rules.
So users don't get to skip setting the limit."

- No new call (`db.many(50, ...)`, the TigerBeetle review's proposal,
  is not taken up). A `db.queryAll` without a limit is refused by the
  build.
- How a limit is spelled belongs to the database's adapter: `LIMIT n`
  in SQLite, Postgres and MySQL; the standard's `FETCH FIRST n ROWS
  ONLY` and SQL Server's `TOP n` are the same thing. Every SQL dialect
  has one, so the rule holds for all of them.

The other points the owner left to the TigerBeetle review ("Let tiger
beetle decide the other points"). Its answers, which stand as the
verdict:

- **Keep the primitive**: named, declared reads the server runs.
  TigerBeetle's own prefetch has this shape.
- **Keep one trip or two inferred**, reported by the build. But the two
  are two implementations of one meaning: under `dev` and in simulation
  the server also runs the function on a one-trip request and compares
  what it declares with what the server ran.
- **`db.query` that finds a second row fails the request**, naming the
  SQL. Wanting the first of several is `ORDER BY ... LIMIT 1`.
- **An empty prefetch may be the annotation with no function** (piece
  1's rule); `return {}` stays legal.
- **The names are fixed**: the build refuses a prefetch whose
  parameters do not have the expected names instead of silently finding
  no queries. (The review would have kept `msg`; the owner took the
  chat's rename, below.)
- **SQL is a literal.** SQL built at run time in a prefetch is refused:
  each list length is another statement, which nothing bounds and the
  build cannot check. A list of ids is one parameter
  (`WHERE id IN (SELECT value FROM json_each(?1))`). A parameter
  computed in the function is still allowed, at the price of the second
  trip.
- **Every language declares.** The Zig handlers' prefetch, which reads
  rows itself and may loop, is to be held to the same contract; this is
  worked in the poly-language step.

**The owner, of the chat's changes, 2026-12-13: "Yes I like these
changes."** They are:

- `msg` becomes `ctx` in prefetch (`PrefetchMessage` becomes
  `PrefetchContext`), so `req` is the route's and `ctx` every later
  phase's. The fixed names the build enforces in a prefetch are then
  `ctx` and `db`.
- `db.query` finding more than one row is a failure.
- An empty prefetch is the annotation alone.
- The guide says "fixed named queries".
- Zig handlers declare their reads.

Where the chat and the review differed and the owner's approval does
not reach, the review's answer stands: SQL built at run time is
refused (the chat would have kept it).

The session's reading, to be confirmed: the required limit is a number
written in the SQL, not a parameter; and a list that reaches its limit
is what the developer asked for, not a failure.

### The chat's view (2026-12-13)

Keep the primitive, the two names and the inferred trips; refuse a
query builder, a trip directive and a special list call. It would keep
SQL built at run time (not taken up) and rename `msg` to `ctx`
(taken). It
asks for two guarantees stated as the framework's: an operation's rows
come from one consistent state, and one trip never behaves differently
from two.

### A route that only passes the address on: the owner, 2026-12-13

"Routes that just pass the input are fine and normal." So the 13 of the
example's 25 routes that are `return { id: req.params.id };` stay
written as they are. No annotation-only route is added, and no rule
for what an absent route would pass on.

### Workers and crons: the owner's direction, for pieces 10 and 11

The owner, 2026-12-13: "Workers and cron don't need the other parts of
the lifecycles they should be isolated but can call back to other
starts of a life cycle. Gpt session has more details on this."

What the chat recovered (substance, not verbatim): on 2026-04-15 the
owner's constraint that a worker may be ephemeral or trigger another
operation through the inbox, never affecting the pipeline that
dispatched it except as a new, explicit input. It recovered nothing
earlier that says the same of crons, and no settled syntax.

What is built differs at the declaration: a worker owns a `[handle]`
that is given `ctx.outcome`, and a cron owns a `[prefetch]` and a
`[handle]` (`decision-worker-api.md`, `decision-cron.md`). The
direction is that a worker or cron is only its own function, and what
changes the application's state is an ordinary operation it names,
which runs through its own phases. The chat's illustration, not
approved syntax:

```ts
// [worker] .charge_payment
export async function chargePayment(ctx: WorkerContext) {
  const payment = await provider.charge(ctx.data);
  operation.payment_completed(ctx.id, { charge_id: payment.id });
}

// [cron] .purge_login_codes
// every 1h
export function purgeLoginCodes() {
  operation.delete_expired_codes();
}
```

Not settled, and the owner's to rule in pieces 10 and 11, since it
reverses recorded decisions:

- Who tells the application when a worker throws, times out or loses
  its process: it cannot name an operation then. Today the server
  runs the completion with the failure as its outcome.
- Where a named operation enters (its route, or its prefetch with the
  data given), and whether it may also have an address.
- Whether one run may name several operations; what it is delivered
  with (exactly once, as today's completion is) and whose identity it
  carries.

The owner's argument, 2026-12-13: "a worker is already a side effect
not [a] deterministic escape hatch", so it needs no lifecycle of its
own. The chat agreed with the separation (its reasons, by weight: the
operation that takes the result can prefetch the order as it is now;
every change of state goes through one kind of operation) and not with
the call inside the worker: a worker that dies names nothing, and a
call made at a line is made again when the worker is run again. Its
proposal, new and not approved: the worker returns its result, and
declares the ordinary operation the server submits however it ended.

```ts
// [worker] .charge_payment
// outcome .payment_completed
export async function charge_payment(ctx) {
  const charge = await provider.charge(ctx.id, ctx.data.amount);
  return { charge_id: charge.id };
}

// [prefetch] .payment_completed
// [handle] .payment_completed     (given ctx.outcome, as today)
```

For a cron it would put `// [cron]` and `// every` on an ordinary
operation with no function of the cron's own, which is what is built.
The session's reading: measured against that proposal, what is built
lacks two things, a prefetch for the operation that takes a worker's
result, and that operation having a name of its own.

The owner's original design, searched for on 2026-12-13. The chat
holds the direction (2026-04-15: a worker is the non-deterministic
boundary and comes back in through the inbox; 2026-04-30: worker
functions return results) and no syntax for how a worker names an
operation, nor whether the call is made at a line or at the end. The
owner's own notes hold one line that settles who chooses (2026-03-19,
"proxy pattern"): "The worker decides then which operation to trigger
based on the data." So the operation is chosen by the worker's code as
it runs, not fixed by a declaration; the chat's `// outcome .name`
gives that up.

**The owner, 2026-12-13, of the shape that follows: "Ok I like this."**
Of the gap itself: "this seems like a major problem and a miss. If we
do anything we should fix this next. But not yet."

```ts
// [worker] .charge_payment
export async function charge_payment(ctx) {
  const charge = await provider.charge(ctx.id, ctx.data.amount);
  if (charge.status === "succeeded") operation.payment_charged(ctx.id, { charge_id: charge.id });
  else operation.payment_declined(ctx.id, { reason: charge.reason });
}
```

How the two fit: the worker
writes the call (the owner's syntax) and the server treats it as it
treats `worker.name(id, body)` and `db.execute` in a handle today, a
record of what was asked, taken when the function ends and submitted
once. The call's place in the code then decides nothing about when it
happens, a second run of the worker submits nothing twice, and what is
built underneath stays: the dispatch in the log entry, the pending
index, the timeout, the marker, one committed completion per dispatch.
Still open under it: what is submitted for a worker that threw, timed
out or lost its process.

What the history holds about a worker that fails (searched 2026-12-13
at the owner's recollection that it was written down):

- The owner's notes, 2026-03-19, "how do we rewind a partial failure?":
  "Example multi step processing. Part 1,2,3. Failure happened at 3 but
  partial data is risky we need to clean up 1 and 2 and retry from
  scratch. Invariant client connected to server is ALWAYS in charge of
  retries. Render will receive a ctx.status of error, it's then in
  charge of sending js to the browser that will retry. We accept a full
  roundtrip on retry even when the server could retry by itself so that
  we have one consistent place that owns retries. Server should
  probably own the cleanup in case the client never retries."
- The chat, 2026-03-29 (the owner's, substance only): a worker starts
  another pipeline at prefetch. That answers where a named operation
  enters: at its prefetch, with the id and data it was given, no route.
- The chat found no worker-written catch naming a failure operation, no
  compensation or dead-letter design. What it holds of failure is
  December's, as built: the server detects it and tells the
  application (`returned`, `failed`, `no_answer`); it runs a worker
  again only when its process died (three runs), never after a throw
  or a timeout; a worker's calls must be safe to repeat.

Where the note and what is built differ: the note gives retries to the
client alone and cleanup to the server; what is built has the server
run a worker again after a process death, and leaves cleanup to the
developer's handle.

The owner, 2026-12-13, when the session said a worker often has no
connected client left: "there is a connected client in the sense of
there's likely still a browser session that can manually retry. We
favor manual retries." So a retry is a person's: the failure is
written into the application's state by the operation that takes it,
the person's page shows it (a live page without a reload) with a way
to try again, and trying again is a new request and a new dispatch.
What that asks of what is built, to be ruled with the worker fix:
whether the server still runs a worker again by itself after its
process died (three runs today), or that too becomes a failure the
person retries.

**The owner's ruling, 2026-12-13: "We will remove the automatic
retries."** The server no longer runs a worker again after its process
died; a dead process is one more failure the person retries. With it
goes the rule that a worker can run more than once for one dispatch.

**The owner, 2026-12-13, of the proposal below: "I like your idea I
think this is what I had original planned." And of `// failed none`:
"Is a worker that doesn't communicate it failed an actual common case?
That's seems wrong.. the invariant seems like all workers must handle
failure and also all failures must communicate back." So: every worker
names its failure operation, and every failed run runs it. There is no
`// failed none`.**

**When a worker fails** (the session's
and the chat's, drawn from the rulings above, the owner's note of
2026-03-19 and, from the chat, the owner's position of 2026-04-20 in
substance: retries explicit, visible and bounded, compensation the
application developer's).

A directive on the worker names the ordinary operation the server
submits when a run threw, passed its timeout or lost its process:

```ts
// [worker] .charge_payment
// failed .payment_failed
export async function charge_payment(ctx) {
  const charge = await provider.charge(ctx.id, ctx.data.amount);
  if (charge.status === "succeeded") operation.payment_charged(ctx.id, { charge_id: charge.id });
  else operation.payment_declined(ctx.id, { reason: charge.reason });
}

// [prefetch] .payment_failed
export function prefetch(ctx, db) {
  return { order: db.query("SELECT id, payment_status FROM orders WHERE id = ?1", ctx.id) };
}

// [handle] .payment_failed
export function handle(ctx, db) {
  if (ctx.prefetched.order.payment_status !== "charging") return "ignored";
  db.execute("UPDATE orders SET payment_status = 'unknown' WHERE id = ?1", ctx.id);
  return "ok";
}
```

- The directive is required: a worker without `// failed .operation`
  is refused by the build. A worker cannot opt out (the chat's
  `// failed none` was refused by the owner). A worker that truly has
  nothing to undo still records that it failed, in the application's
  own state, where a person or a cron can find it.
- Several workers may name the same failure operation (the owner,
  2026-12-13: "I like this"); the alternatives weighed and left are in
  `worker-operations.md`, rule 4.
- A run that returns having named no operation runs nothing: a worker
  may be ephemeral.
- A decline is the worker's own answer (`payment_declined`), not a
  failure: failure means the worker did not get to answer.
- The failure operation is given the id and data that were dispatched,
  and whether the worker threw or did not answer. Neither means the
  outside effect did not happen.
- Cleanup of a job's earlier steps needs nothing more: the failure
  operation is an ordinary one, so it writes and may dispatch a
  cleanup worker.
- The page: the order's ordinary page shows the state the failure
  operation wrote, with a button; pressing it is a new request and a
  new dispatch, with the same outside idempotency key.

Left: the dispatching handle naming the failure operation at the call
(the policy would be spread over call sites); the worker's own
`try`/`catch` alone (silent on a timeout or a dead process); one
operation after every run beside the named one (two paths for one
run).

Open in it: how the failure operation is told "threw" or "did not
answer" (a field such as `ctx.outcome` exists on no other ordinary
operation); whether an operation named by a worker may also have an
address.

**Built 2026-12-17** (`worker-operations.md`, "What was built"): the
worker is one function that names an ordinary operation with
`operation.x(id, data)`; `// failed .operation` is required; the named
operation enters at its prefetch with no route, no visitor, no user and
no render, and may also have an address; one run names at most one
operation and its end is submitted once; the failure operation is told
`{ worker, ended, data }`. The questions this section left open are
answered there and in piece 10.

Ideas from that history worth keeping that are not in what is built:
one way in for every source (a worker's result runs an ordinary
operation, with its prefetch); and worker answers recorded and played
back in simulation (the owner's note of 2026-03-21: "record responses
in prod and play them at simulation. This gets you 90% there with 10%
effort"), for which the call records are the raw material.

### What other frameworks check at the build (surveyed 2026-12-13)

Split by ecosystem: the default in Rust, the typed functional languages
and the type-generating TypeScript tools; an optional add-on in Rails,
Django and Laravel. Common: routes and links, request types, SQL
against the schema (sqlx, sqlc, jOOQ), template fields. Found nowhere
at the build: a render covering every status, a ban on the clock and
randomness in handlers (Convex, Temporal and Restate enforce it at run
time), a handler's writes against what it declared. The common check
this framework lacks is SQL against the schema, which would also catch
a misspelt column read from a prefetched row without any types. The
survey's sources were not opened by the session.

### Owed

- The build requires a limit on every `db.queryAll`; today nothing in
  the TypeScript path does, and the Zig path looks only for the text
  `LIMIT`.
- **Built 2026-12-25:** a `db.query` that finds a second row fails, on
  one trip and on two, in a cron's prefetch and a live page's render,
  cause `query_several_rows`, naming the query's key and its SQL
  (`storage.zig` `query_raw_rows`, `server_prefetch.zig`). A one-trip
  request that fails so does not fall back to two.
- The build finds a query only by the text `db.query(`: a parameter of
  another name gives no queries and no error.
- A route parameter named `id`, `body` or `operation` overwrites that
  field of what prefetch is given (`dispatch.ts`, the spread).
- SQL built at run time is accepted; the example's order builds its
  `IN` list (to become one `json_each` parameter: check that the
  index on the id is still used), and its search builds `%q%` in code
  where `'%' || ?1 || '%'` in the SQL keeps one trip.
- Nothing compares a one-trip request's queries with what its prefetch
  would declare. A one-trip query that fails falls back to two trips,
  so the path depends on data as well as source (read, not traced).
- An operation's queries are not in one read transaction: the server
  commits nothing between them, but another program writing to the
  database can land between two.
- Read by the review on the Zig side, not checked by the session: a
  list query asserts on a table that outgrew the caller's maximum, and
  a busy or failed read comes back as "not found" or a shortened list;
  a comment in `server.zig` says a null prefetch means "row doesn't
  exist" where the code retries it as busy.
- `msg` to `ctx` in prefetch: the SDK's types, the scanner (which
  reads `msg.id`, `msg.body.<field>` and the rest to keep one trip),
  the template, the example and the guide; best done with piece 2's
  `body` to `data`.
- The guide: "the same queries on every request" becomes "fixed named
  queries"; it still says a missing id is the id of all zeros (piece
  2 ruled otherwise); it does not say that 4 queries is the one-trip
  threshold and 16 the limit as two different things.

## 4. Handle

As written today:

```ts
// [handle] .transfer_inventory
export function handle(ctx: HandleContext, db: WriteDb): string {
  const source = ctx.prefetched.source;          // a row, or null
  const target = ctx.prefetched.target;
  if (!source || !target) return "not_found";
  const qty = ctx.body.quantity as number;
  if (source.inventory < qty) return "insufficient_inventory";
  db.execute("UPDATE products SET inventory = inventory - ?2 WHERE id = ?1", ctx.id, qty);
  db.execute("UPDATE products SET inventory = inventory + ?2 WHERE id = ?1", ctx.body.target_id, qty);
  worker.notify_warehouse(ctx.id, { qty });
  return "ok";
}
```

A handle decides from the prefetched rows and cannot read the
database. `db.execute` records a write and does not run at its line:
after the handle returns the server runs the writes in order in one
transaction with the log entry, then render runs. At most 21 writes
and 4 dispatches. A handle never sees a write's result; a write that
breaks a CHECK or UNIQUE rolls the operation back and the person gets
the framework's failure page. It returns a status, a string or
`{ status, session }`. A handle with nothing to do is the annotation
alone. Whether an operation is a mutation or a read is inferred by the
build from the handle's text.

### The owner's verdict, 2026-12-13

The owner, of the review's and the session's recommendations as put to
them: "Yes document these." Recorded as the verdict:

- **The primitive and the surface stay**: a synchronous function that
  decides from prefetched rows, records writes and dispatches, and
  returns a status. Not seeing a write's result stays (the chat: "a
  strength, not a missing feature").
- **A write's SQL is a literal**, as prefetch's is (piece 3).
  Parameters computed in the function and writes made under a
  condition stay.
- **A write may say how many rows it expects.** The server checks it
  inside the transaction and a mismatch rolls the operation back;
  the handle still sees no result. Optional: a purge that deletes
  nothing is legitimate. The chat's spelling, not chosen by the owner
  in so many words:

  ```ts
  db.execute("DELETE FROM orders WHERE id = ?1", ctx.id).expectRows(1);
  ```

- **Write ownership is owed** (`// writes: orders.payment_status` on a
  handle, `draft_handle-write-ownership.md`), as its own piece of work
  after the mission-critical fixes; its rules for inserts, deletes and
  shared columns are settled there.
- **Kept as they are**: `db` declaring reads in prefetch and recording
  writes in handle; the two return shapes; the null check written by
  hand (`if (!source) return "not_found"` is a decision of the
  application's); read-or-mutation inferred and reported by the build;
  limits enforced with no directive in the source; an expected refusal
  ("that name is taken") prefetched and returned as a status, with the
  UNIQUE index the backstop behind it.

**Ruled, 2026-12-22** (the owner, of the three open points put to
the chat and a TigerBeetle-minded review: "Do what tiger beetle wants
for these"): a write's row expectation is **required** on every
`UPDATE`, `DELETE` and upsert, spelled `.expectRows(n)`, which
reverses "optional" above; and the build refuses a status that is not
`ok` after a write unless that return is marked. The exact rules:
`audit-build-1.md`, "Ruled by the owner".

As it stood before that ruling: **writes recorded before a refusing status.** A status
is not a rollback: `db.execute(...)` followed by `return "invalid"`
still commits the write (the session's understanding of the code, not
re-checked). Either the guide says so plainly, or a status can discard
the writes; today the only way to refuse and write nothing is to
return before recording any.

### The chat's view (2026-12-13)

Keep the handle almost unchanged; literal SQL, optional affected-row
expectations and the ownership mechanism. Its history: the owner
(2026-03-25, substance) explicit SQL, the handle owns the decision and
the writes, the framework the transaction; column ownership discussed
2026-05-01; `.expectRows(1)` its own suggestion of 2026-12-12. Traps
for a first user: the status that is not a rollback; an assertion used
where a status belongs; `return "ok"` after a dispatch means the
operation succeeded, not that the worker's job is done.

### Owed

- **Built:** SQL built at run time is refused (`sql_not_literal`); an
  `UPDATE`, `DELETE` or upsert says its rows (`write_rows_unstated`,
  `.expectRows(n)`); `ctx.body` is `ctx.data`.
- Write ownership is not built.
- The guide says that a refusal saves nothing, and since 2026-12-25 what
  `"ok"` means after a dispatch (`where-a-rule-goes.md`).

## 5. Statuses

As written today:

```ts
// [handle] .transfer_inventory
export function handle(ctx, db) {
  if (!ctx.prefetched.source) return "not_found";
  db.execute("UPDATE ...", ctx.id, ctx.data.quantity);
  return "ok";
}

// [render] .transfer_inventory
export function render(ctx) {
  switch (ctx.status) {
    case "ok": return "<div>Transferred</div>";
    case "not_found": return "<div>Product not found</div>";
  }
  throw new Error("unreachable: " + ctx.status);
}
```

A status is a plain string a handle returns (a-z, 0-9, `_`). Nothing
declares it: the build collects them from the handle's text (`return
"x"`, `status: "x"`) and refuses a render that has no `case "x":` or
`=== "x"` for one. `ok` always exists. All statuses of a project form
one list, at most 255. A status carries no data and is not an HTTP
status.

### The owner's verdict, 2026-12-13

The chat proposed a declaration line (`// outcomes ok sold_out`), the
word `outcome`, and one list per operation. The owner: "I'm not
convinced on these suggestions." A TigerBeetle review, asked without a
hint, came down against the declaration too, and found what the owner
then ruled ("Yes document the new verdicts"):

- **The returns are the declaration; there is no declaration line.**
  A separate list would be another copy of one fact, kept in step by
  hand. To make the build's reading exact, **every return in a handle
  is a literal**: a string, or `{ status: "literal", ... }`. Anything
  else is a build error, as SQL that is not a literal is.

  ```ts
  return "not_found";
  return full ? "sold_out" : "ok";
  const s = pick(); return s;        // refused by the build
  ```

- **A missing or empty return is an error, not `ok`.** Today a handle
  that forgets to return, or returns the empty string, is taken as
  `ok` and its writes commit as a success.
- **A status the build never collected fails the whole operation.**
  Today the server logs a warning and relabels it `storage_error`
  after the render has already run with it.
- **The render is checked both ways**: it covers every status its
  handle returns (today), and it names none its handle does not
  return (a typo or a dead case passes today). What counts as covering
  is tightened to a test of `ctx.status` itself: today any `=== "x"`
  in a render counts, and comments are read too.

Not ruled on:

- **Writes under a status that is not `ok`.** Ruled 2026-12-22, the
  review's way: the build refuses it unless the return is marked
  (piece 4, above). As it stood: the chat: they commit,
  and that is intended (a failed login counts its attempt and returns
  `invalid_password`). The TigerBeetle review: a refusal commits
  nothing, writes and dispatches alike, as TigerBeetle returns every
  error before it changes anything; a write on a refusal is the
  explicit exception. The session leans to the review. It would need
  the framework to know which statuses refuse (the simplest rule:
  every one but `ok`) and a way for the login counter to say "keep
  these". This also holds piece 4's open question.
- **The word**: `status` stays unless the owner changes it. The chat
  offered `outcome`, the review noted TigerBeetle's own word is
  `result`.
- **One list per operation** (TigerBeetle has an enum per operation):
  it would make the checks exact where today an operation returning
  another operation's status goes unseen; no new syntax, a change to
  the generated tables.

A correction to what the session told the chat: a status crosses the
wire as its name, not a number.

### Owed

- Of the four rulings above, the literal returns are built (2026-12-22),
  and the missing return and the unknown status 2026-12-25: build error
  `handle_return_missing`, and behind it a handle that answers no
  status, or one the build did not read in it, fails with nothing saved
  (cause `status_unknown`). Each operation has its own list now, in the
  project file and the sidecar's table (`operation_statuses`,
  `statuses`). The render is checked both ways, 2026-12-25
  (`annotation_render_checks.zig`): `render_status_missing` and
  `render_status_unreturned`, by the render's own tests of
  `ctx.status`. All four are built.
- `storage_error`, in every project's list from an earlier design though
  no render was given it, is gone (2026-12-25). A status is written
  everywhere by its name, so no log, failure record or database holds
  the number it had.
- The guide says what a status is not, an HTTP status, and what `"ok"`
  means after a dispatch (`where-a-rule-goes.md`, 2026-12-25).

Nothing of this piece is owed.

## 6. Render

As written today:

```ts
// [render] .get_product
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": {
      const p = ctx.prefetched.product;
      return `<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)}</div>`;
    }
    case "not_found":
      return '<div class="error">Product not found</div>';
  }
  throw new Error("unreachable: " + ctx.status);
}
```

A render returns the page as a string, from the status, the prefetched
rows and the operation's data; synchronous and deterministic. Escaping
is by hand (`esc`), and nothing checks it. The framework does not look
at the string: a navigation is sent it as the document, a Datastar
request the same string as one event. No layouts, components, headers
or redirects. In the TypeScript path handle and render run in one call
to the sidecar, before the writes are applied, so a render's rows are
those read before the writes (the session told the chat "after the
commit", which is true only of the Zig path).

### The owner's verdict, 2026-12-13

- **Escaping belongs to the language adapter.** The owner: "Should we
  let the language adapter handle the escaping so all languages can
  handle their own string interop automatically?" Yes. The framework's
  rule, the same in every language: what a render interpolates into
  its page is escaped unless the developer marked it as trusted
  markup. How that is met is the adapter's, in its language's own
  string handling, and the aim is that it happens without the
  developer writing it. For TypeScript the roads are: the build
  refusing a `${...}` in a render that is not `esc(...)`, a known
  helper or `raw(...)` (a check, possible with what exists); the build
  inserting the escape itself (automatic; needs the source rewriting
  the owner expects, piece 10's decision 3); a tagged template
  (automatic at run time, but a fragment inside a fragment would be
  escaped twice without a wrapper type, and the Html type is parked).
  Which of these the TypeScript adapter takes is not chosen.
- **No second read phase for render.** The chat proposed declared
  reads after the commit (`// [render_reads]`). The owner: "I don't
  think we need a secondary read phase. This is about as close to the
  commit as you can get."
- **Datastar is not to be polished.** The owner: "Data star needs to
  be swapped out for our own custom client engine, so let's not focus
  on this." (First dictated as "data storage" and recorded so by the
  session; the owner corrected it.) So how a page reaches the browser
  through Datastar, a document against a fragment and the element ids
  its morphing needs, is left as it is until the client engine is the
  project's own.
- The render stays a plain function that returns a string (the chat
  and the session agreed; the owner changed nothing in it).

Left by that: one document for a navigation and a Datastar request
(the chat: write one document with stable element ids, never branch on
the transport).

Why no read phase is needed (the session's, at the owner's question):
one mutation runs at a time between its reads and its commit, so the
rows a render is given and what its handle decided determine the state
after the commit exactly; ids are the developer's and known. What is
missing is narrower: a handle cannot hand its render a value it
computed (a status carries no data), so a render works it out again
from the same rows. Not ruled on.

The owner, 2026-12-13, of what a Zig render can do and a TypeScript one
cannot (read a value the database assigned, such as an auto-increment
order number, after the commit): "I thought the sidecar could do those
example it would just run an unoptimized code path." Checked: it could,
in the design of 2026-03-25 (commit 8b5f59f, "Two pipelines, shared
building blocks"): after the writes committed the server ran the
render's own declared SQL and made a third exchange for the page
(`execute_render_sql`, `exchange_render`, "RT3"). That road was removed
when the protocol was folded to one trip, and nothing replaced it:
today no sidecar road runs a render after the commit, optimized or not.
The Zig road still does (`render(ctx, db)`, `handler.zig`; used by
`complete_order.zig`).

**Ruled by the owner, 2026-12-13: a render does not read the
database.** "I think we decided that there's no realistic reason why
render should read from the db. You can read from handle and render
happens right after." The slower road does not come back. A render
works from the rows prefetched and what its handle decided; a value
the page must show is one the developer supplied (an order number
drawn or counted in the handler), not one the database assigned, as
with ids (piece 2). The Zig `render(ctx, db)` is the outlier and is
removed in the poly-language step, with `complete_order.zig`'s read
after the commit. `decision-render-db-access.md` is overruled.

How the new state is shown, in the owner's words (2026-12-13): "If you
want to commit then read the commit would communicate back to the
client and then fire a read operation." A mutation answers what
happened; the state after it is a read operation's to show, asked for
by the client (a live page does so by itself). It is TigerBeetle's
split: a create replies with result codes, and balances are a lookup.
Written for users, with examples: `docs/guide/after-a-write.md` (say
what happened from the handler's values; show the new state with a
read, live or asked for after the answer; a number the page shows is
made by the handler, the database assigns nothing; "did it exist" is
prefetched). Its examples use today's names (`msg`, `ctx.body`) and
are renamed with the rest. They were written from the rules and not
run.

### Owed

- **Done (2026-12-24): `esc` is out of the developer's source.** The
  owner deferred escaping past the alpha (`docs/plans/todo.md`,
  "Escaping in a render: after the alpha"): the example, the scaffold,
  the client's stand-in pages and the guides write holes as plain
  `${x}`, the SDK no longer exports `esc` (the function and its test are
  deleted), and the guide says once, in "What a render writes", that the
  alpha escapes nothing. What follows is the history of the road, for
  when escaping is built.
- Nothing enforces escaping today. **Not to be built now.** The owner,
  2026-12-22, asked which road the TypeScript adapter takes (a build
  check, the build inserting the escape, a tagged template): "I think
  we should skip the templates as the entire client render will be
  rewritten." The rule stands (what a render interpolates is escaped
  unless marked trusted); how TypeScript meets it is decided with the
  render's rewrite. Both reviews asked that day chose the tagged
  template, and both noted that HTML escaping does not make a value
  safe inside a URL or a Datastar expression
  (`examples/ecommerce-ts/handlers/get_order.ts`): for whoever takes
  it up.
- The closing `throw` after the `switch` is written by hand; removing
  it is for the source rewriting, later.
- The guide says a render "runs after the commit"; for the TypeScript
  path it runs before the writes are applied and its page is sent
  after.

## 7. Identity and sessions

As written today:

```ts
// every phase is given visitor (the browser's id) and user (or null)

// [handle] .verify_login_code
export function handle(ctx, db) {
  const user = ctx.prefetched.user;
  if (user) return { status: "ok", session: { signIn: user.user_id } };
  db.execute("INSERT INTO users (user_id, email) VALUES (?1, ?2)", ctx.visitor, ctx.body.email);
  return { status: "ok", session: { signIn: ctx.visitor } };
}

// [handle] .logout
export function handle(ctx) { return { status: "ok", session: "signOut" }; }

return { status: "ok", session: { revoke: userId } };                  // out on every browser
return { status: "ok", session: { signIn: ctx.user, revoke: true } };  // out everywhere else
```

The framework owns identity (a visitor and a user in a signed cookie,
no session table); the project owns accounts. A session change applies
only if the handle's writes commit. A sign-in lasts a fixed 30 days.
Authorization is by hand in each handler. The cookie is HttpOnly and
SameSite=Lax with no Secure attribute; the server checks no Origin.

### The owner's verdict, 2026-12-13

The owner approved these six ("Yes"), put after the chat's review and a
TigerBeetle review asked without a hint:

1. **The server refuses a cross-site write.** On a request that is not
   a GET or HEAD: refused when `Sec-Fetch-Site` is present and is not
   `same-origin` or `none`, or when `Origin` is present and its host
   is not the request's `Host`; answered with the failure page. No
   handler syntax, no token. SameSite=Lax alone is not enough: a form
   on another site posted to a sign-in address is sent with no cookie,
   so the server makes a new visitor and signs that browser into the
   attacker's account. A project that takes cross-origin writes on
   purpose would need a flag; none is planned.
2. **The build refuses a GET route that writes or changes a session.**
   Lax still sends the cookie on a top-level GET, and today only a
   live route's method is checked.
3. **The cookie is always `Secure`, and named with the `__Host-`
   prefix.** Today its safety depends on a proxy the developer has to
   configure. Browsers accept a Secure cookie on `http://localhost`
   (the review's inference: to be checked when built).
4. **The example and the guide give an account an id of its own**
   (`ctx.random.id("user")`), not the browser's visitor id. As
   written it is a bug: `users.user_id` is the primary key, so a
   browser that signs out and signs up a second email collides and
   can never make the second account.
5. **Authorization stays in the handler.** The chat's
   `// authenticated` directive is not taken up: what a signed-out
   person sees is the project's page, which a status and its render
   already give; a refusal by the framework would need a page the
   project does not own, and it would cover only half of
   authorization (whose record this is stays a query).
6. **The rest stays**: the four shapes of `session` (the SDK refuses a
   malformed one whole), the fixed 30 days (a stated bound), a copied
   cookie outliving a sign-out (bounded by the 30 days, closed by a
   revoke; the price of no session table, which the owner chose on
   2026-12-12), the session change carried on the handle's return.

### What the reviews read in the code

- No road applies a session change whose writes did not commit (both
  the sidecar's and the native one read by the review).
- A sign-in can be lost after it committed when the client goes before
  the cookie reaches it; the login code is spent, so the person asks
  for another (the review's inference, not traced).
- A sign-in or sign-out from an operation that is a read runs with no
  transaction and no log entry: harmless, the cookie being the only
  state, and owed one line in `decision-sessions.md`.
- A worker's operation and a cron have no visitor and no user; they
  may revoke, not sign in.

### Owed

- **Rulings 1 and 3 built 2026-12-22** (`cross_site.zig`).
- **Ruling 2 built 2026-12-25**: a GET that writes, dispatches or
  changes the session is the build error `get_writes`, and the server
  refuses such an answer behind it.
- **Ruling 4 built 2026-12-25**: an account takes its own id
  (`verify_login_code.ts`, `docs/guide/sessions.md`;
  `src/project_tests_accounts.zig` signs two emails up on one browser).
- Tests and scripts that post will need an `Origin` or a
  `Sec-Fetch-Site` that passes, or none at all.

## 8. Time and randomness

As written today:

```ts
// [handle] .request_login_code
export function handle(ctx, db) {
  const code = String(ctx.random.int("login_code", 1000000)).padStart(6, "0");
  const expires_at = ctx.now + 600_000;            // milliseconds, as ctx.now is
  db.execute("INSERT INTO login_codes (email, code, expires_at) VALUES (?1, ?2, ?3)",
    ctx.data.email, code, expires_at);
  return "ok";
}

ctx.random.id("order")              // 32 lowercase hex digits, never all zeros
ctx.random.int("login_code", n)     // a whole number in [0, n), 1 <= n <= 2^32
ctx.random.bytes("token", 32)       // 1 to 256 bytes (a Uint8Array)

// [prefetch] .purge_login_codes
db.queryAll("... WHERE expires_at <= ?1 LIMIT 100", msg.now)   // one round trip
```

`now` is the wall clock in milliseconds, read by the server every tick
(10 ms) and taken by an operation when it takes its slot: every phase
of the operation gets the same value (`req.now`, `msg.now`, `ctx.now`).
It is not clamped and not an ordering (until ruling 2 below was built,
2026-12-25: a mutation's never goes back, and `now_us` beside it is the
order): two operations may
share one,
and a clock set back gives a later operation an earlier time
(`decision-operation-time.md`, decision 4). The log entry is stamped
with it in seconds. A native Zig handler has `ctx.fw.now` in seconds.

`random` draws a value by name from a seed the server derives per
operation from its secret key and the operation's reference
(`handler_random.zig`, `decision-handler-random.md`). No state is kept:
the same call gives the same value in every phase, and when a recorded
CALL is replayed. Drawing the same name twice in one phase is allowed
today and gives the same value twice.

A phase cannot reach the machine's clock or randomness: the build
refuses `Date.now()`, `new Date()`, `performance.now()`,
`Math.random()` and the `crypto` draws in a handler's body
(`annotation_body_checks.zig`), and the sidecar withholds them while a
phase runs (`ambient.ts`). A `[worker]` function is given neither and
may use the platform's.

What is not closed today, read from the code:

- **SQL.** Nothing refuses `random()`, `randomblob()`,
  `CURRENT_TIMESTAMP`, `date('now')` and the like in a project's SQL.
  The authorizer (`storage.zig`, `authorize`) refuses only the
  framework's reserved tables, ATTACH and `writable_schema`; the build
  does not read SQL for them. A schema default such as
  `DEFAULT CURRENT_TIMESTAMP` runs on insert unseen. The example
  schemas use none.
- **The sidecar's time zone and locale** are whatever the machine has.
  Nothing sets `TZ`, and `new Date(ctx.now).toLocaleString()` gives
  another answer on another machine.
- **The development key.** With `SECRET_KEY` unset the server warns and
  uses its development key (`main.zig`), with which every drawn value
  follows from a failure's reference. **Nothing refuses it:**
  `tiger-web start` is the same command for development and
  production, and there is no production mode for a check to hang on.

### The owner's verdict, 2026-12-16

On SQL, in the owner's words: "We need to refuse side effects at the
right boundary for the db make the adapter provider in charge of
removing side effect capabilities from the db." The other points the
owner left to the session's judgment, reviewed as TigerBeetle's authors
would. The owner accepted that review: "I like your verdict for eight".
Recorded as the verdict:

1. **The adapter strips SQL's side effects from the database handle it
   gives a phase.** The SQLite authorizer denies by name `random`,
   `randomblob`, `current_timestamp`, `current_date` and
   `current_time`. `'now'` is an argument (`date('now')`), which the
   authorizer cannot see, so the adapter's VFS supplies SQLite's clock
   and fails it. A schema default such as `DEFAULT CURRENT_TIMESTAMP`
   runs through the same handle on insert and is refused the same way.
   No build check is added as a second copy of the rule. One test per
   refused function, in Zig and in TypeScript, and a test must prove
   that `'now'` is an error.
2. **`ctx.now` and `ctx.random` stay.** A mutation's `now` becomes
   `max(wall clock, the last mutation's now + 1)`, so the times
   mutations record only go forward. One mutation runs at a time (the
   mutation turn), and `now` is carried in the CALL and the log, so a
   replay stays exact. A read keeps the wall clock as it is. This
   overrules decision 4 of `decision-operation-time.md` ("Not
   clamped") for mutations.

   **Changed by the owner on 2026-12-25**, on the review of a
   TigerBeetle adviser ("Do what tiger beetle would recommend"), before
   it was released. The ruling now reads: "Every action has one time,
   fixed before any of its code runs. Writes commit in the order of
   their times, which are strictly increasing in microseconds. `now` in
   milliseconds never goes back from one write to the next, and may
   repeat." What changed, and why:

   - **A microsecond, not a millisecond, after the last.** A
     millisecond made `now` outrun the clock above 1,000 mutations a
     second, and a refused `create_order` counts as one: at 38,000 a
     second it gained 37 seconds on the clock every second.
   - **After the last time given, not the last committed.** The time is
     fixed before the first CALL and the order it gives is kept to the
     commit, so writes of two trips overlap on their first trips again.
     Taking the time with the mutation turn had held the turn over
     both trips: 60,000 a second became 38,000.
   - **`ctx.now_us` is new**: the exact value, for "newest" and "changed
     since", since `now` may repeat.
3. **The same name drawn in two phases stays the same value; the same
   name drawn twice within one phase is an error.** A second draw is a
   copy-paste that silently gives two things one value. A loop builds
   its names (`"line_" + i`).
4. **The sidecar runs in UTC with a fixed locale.** No ban on
   `toLocale*`: with the zone and locale fixed, it gives the same
   answer everywhere.
5. **Secrets drawn from `ctx.random` stay.** The guide says that the
   record file is as sensitive as the database (a recorded CALL holds
   the seed). Production refuses to start with the development key.
6. **Left as they are:** `now` in milliseconds as a plain number (with
   `now_us` beside it since 2026-12-25, ruling 2), the
   three draws (`id`, `int`, `bytes`), and workers given neither.

### The chat's view

The architecture chat agreed on keeping both primitives and on secrets
from `ctx.random`. It wanted SQL refused at the build and at run time
(the owner put the rule at one boundary, the adapter's), same-name
draws left as they are, and a `toLocale*` ban at the build (ruling 4
fixes the zone and locale instead). It did not raise a `now` that only
goes forward, nor the development key.

### Not settled by the verdict, read from the code

- **A failed clock gives NULL, not an error.** In the vendored SQLite
  (3.53.0), `sqlite3StmtCurrentTime` turns a failure of the VFS's
  `xCurrentTimeInt64` into time 0, and `setDateTimeToCurrent` then
  makes `date('now')`, `datetime('now')`, `julianday('now')`,
  `strftime(..., 'now')` and `unixepoch('now')` return NULL with no
  error. So ruling 1's test, as ruled, would fail. How `'now'` is made
  an error is to be chosen when this is built; one road is for the
  adapter to register its own `date`, `time`, `datetime`, `julianday`,
  `strftime`, `unixepoch` and `timediff` over SQLite's (an
  application-defined function of the same name takes the built-in's
  place) and fail on `'now'`, `'subsec'` and no argument. Not decided
  here.
- **The last mutation's `now` after a restart.** Settled when ruling 2
  was built (2026-12-25): the server starts from the end of the last
  second it logged. The log is unchanged.
- **Ruling 3 needs state in a phase.** Today `random` keeps none. An
  error on a second draw needs the names drawn so far in the phase,
  and a stated limit on how many (with its reason and what an excess
  gets, as `name_max` has).

### Owed

- Rulings 1, 3 and 5; and of ruling 4 the locale, which is not
  decided. **Ruling 2 built 2026-12-25** (`decision-operation-time.md`,
  "How a mutation's time is taken"). **UTC built 2026-12-25**
  (`ambientInstall`, `ambient.ts`): the sidecar, the worker processes
  and replay.
- No production mode exists for the development key's refusal to hang
  on: `start` serves both. What marks production (a flag, the release
  build, the absence of `--failures-on-page`) is to be named when it is
  built.
- `decision-handler-random.md` says what ruling 3 changes; it is not yet
  rewritten.
- The guide does not say that a recorded CALL is as sensitive as the
  database.

## 9. Assertions and helpers

As written today:

```ts
import { assert, unreachable, price, shortId } from "tigerweb-node";

assert(products.length <= items.length, "at most one row per product asked for");
throw new Error("unreachable: " + ctx.status);   // closes every render's switch
price(p.price_cents)                             // "$12.50"
shortId(o.id)                                    // the first 8 characters
```

The four are plain functions in `packages/ts/src/types.ts`:

- `assert(condition: unknown, msg: string)` throws
  `Error("assertion failed: " + msg)` when the condition is falsy. The
  example uses it three times, on rows a handler relies on
  (`create_order.ts`, `verify_login_code.ts`). A thrown assertion
  fails the request: nothing applied, recorded with its text, replayed
  with its stack (`decision-application-rules.md`).
- `unreachable(x: never)` throws. It is meant to close a `switch`, but
  `RenderContext.status` is a `string`, so `unreachable(ctx.status)`
  does not type-check. Every render in the example writes the throw by
  hand instead.
- `price(cents)` returns `"$" + (cents / 100).toFixed(2)`.
- `shortId(id)` returns `id.slice(0, 8)`. The example never calls it;
  it writes `o.id.slice(0, 8)`.

What the review found, read from the code and run on 2026-12-16:

- **A failed assertion can be caught.** It is a plain `Error`, so a
  handler that wraps its code in `try { } catch { }` swallows it and
  goes on. `phaseRun` (`ambient.ts`) throws again at the end of a
  phase only a reach for the clock, randomness, the outside or a wait.
- **`assert` takes anything.** It tests truthiness: `assert([], ...)`
  and `assert(somePromise, ...)` pass.
- **`price` gives a page a wrong value in silence**, and knows only
  dollars: `price(null)` is `"$0.00"`, `price(undefined)` `"$NaN"`,
  `price(-5)` `"$-0.05"`, `price(1.5)` `"$0.01"`, `price("199")`
  `"$1.99"`.
- **`shortId` checks nothing**: any string is cut to 8 characters.
- **The two languages differ.** A failed `assert` in a native Zig
  handler (`std.debug.assert`) stops the server; in TypeScript it
  fails the one request. `decision-application-rules.md` says "never a
  crash over a broken business rule".

### The owner's verdict, 2026-12-16

Given by voice; the transcription read "have Noah sort message", which
is "no assert message". The owner: "For number two, have no assert
message and write down why Tiger Beetle has no assert message as well.
We will adopt this. For number five, in development, crash the server.
In production, fail the request. And I agree with the rest." Recorded
as the verdict:

1. **A failed assertion fails its phase even when the handler catches
   it**, as a reach for the clock already does: the first failure of a
   phase is thrown again when the phase ends, whatever the handler
   returned. **`assert` takes only a boolean**
   (`condition: boolean`), so `assert(rows.length)` and
   `assert(promise)` are type errors.
2. **An assertion has no message.** `assert(products.length <=
   items.length)`. Adopted from TigerBeetle, for the reasons below.
3. **`unreachable` is removed from the SDK.** The hand-written throw
   that closes a render stays until the source rewriting removes it
   (piece 6, Owed); the build's check that a render covers its
   handle's statuses both ways (piece 5) is what holds the switch.
4. **`price` and `shortId` move out of the framework into the
   example**, as the shop's own helpers. The SDK ships no helper that
   knows a shop's domain.
5. **In development a failed assertion crashes the server; in
   production it fails the request.** Asked of the Zig handler's
   assertion, and put as one rule for every language's adapter; the
   session records it as applying to every language.

### Why TigerBeetle has no assertion message

TigerBeetle writes Zig, whose `std.debug.assert` takes one argument,
a `bool`: there is no place for a message, and `docs/TIGER_STYLE.md`
gives no rule about one because it needs none. What the style guide
does say shows where the information goes instead:

- **The line is the message.** A failed assertion stops the program
  with a stack trace that names the file and the line, and the
  condition written there says what was expected.
- **Split assertions give the precision.** "Split compound
  assertions: prefer `assert(a); assert(b);` over `assert(a and
  b);`. The former is simpler to read, and provides more precise
  information if the condition fails."
- **The why is a comment.** "Don't forget to say why. Code alone is
  not documentation. Use comments to explain why you wrote the code
  the way you did." And "On occasion, you may use a blatantly true assertion instead of
  a comment as stronger documentation".
- **An assertion is for the programmer.** "Assertions detect
  programmer errors. Unlike operating errors, which are expected and
  which must be handled, assertion failures are unexpected." The one
  who reads a failure has the source, and its line says more than a
  string beside it, which can drift from the condition it describes.

For Tiger Web the same holds: the failure record keeps the stack, and
`tiger-web replay` stops at the line. The three asserts in the example
lose their strings; what the strings said becomes a comment above them
where it is not already there.

The first and third reasons are read from the style guide's text; the
second and fourth are the session's reading of what follows from it,
not words of TigerBeetle's.

### Owed

Rulings 1 to 4 were built 2026-12-25:

- `assert(condition: boolean): asserts condition`, with no message
  (`packages/ts/src/assert.ts`); a failure is the phase's or the worker
  run's, caught or not. What the record, the log and the page say of it
  is `assertion failed (at handle (<file>:<line>:<column>))`. A value
  that is not true or false (one of type `any`) fails it too.
- `unreachable`, `price` and `shortId` are out of the SDK. `price` is
  the example's (`handlers/money.ts`), and asserts a safe integer that
  is not negative. `shortId` had no caller and is gone.
- `decision-application-rules.md` and `where-a-rule-goes.md` follow.

Owed:

- The SDK's own checks of itself still have messages (`assert` in
  `types.ts`, not exported).
- Ruling 5 needs development and production told apart, which the
  server cannot do today (piece 8, Owed). What a crash means for the
  TypeScript sidecar in development (the sidecar stops, and the server
  with it) is to be designed with it. Not settled (2026-12-25).

## 10. Workers

Most of the worker surface was ruled on 2026-12-13 (piece 3, "Workers
and crons", and `docs/plans/worker-operations.md`): a worker hands its
result to an ordinary operation by calling `operation.x(...)`, each
worker declares `// failed .op`, and there are no automatic retries.
This review looked only at what those rulings leave open.

As written today:

```ts
// [handle] .create_order
worker.charge_payment(ctx.id, { amount: total });

// [worker] .charge_payment
// timeout 2m
export async function charge_payment(ctx, db) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  return payments.charge(order.total_cents, { idempotencyKey: ctx.id });
}
```

What the review found, read from the code on 2026-12-16:

- **`// timeout` can be left out.** A worker that declares none is given
  30 seconds (`worker_timeout_ms`, `annotation_scanner.zig`), the one
  resource limit a developer sets that has a silent default.
- **The failure operation is not told which worker failed.** It is told
  how the worker ended, so one `// failed .job_failed` shared by
  several workers cannot tell them apart, and the worker's data and the
  framework's keys share one object.
- **One operation per run is not confirmed** (the plan's rule 6), and
  what a throw after the call means is not written down.
- **A worker that passes its timeout keeps running.** The server ends
  the run as `no_answer` and drops an answer that comes later, but the
  function in the sidecar is not told and nothing stops it. Its `ctx`
  holds only `id` and `body`.
- **A worker's reads are looser than prefetch's.** `db.query` keeps
  the first of several rows and takes SQL built at run time; nothing
  stops `operation[name]`.

### The owner's verdict, 2026-12-16

Checked against ChatGPT first (below). The owner: "Yes", to all five
with the two changes the review suggested after that check. Recorded
as the verdict:

1. **`// timeout` is required.** A worker without one is refused by the
   build; the 30-second default goes.
2. **The failure operation is given `{ worker, ended, data }`**, with
   `ended` one of `"threw"` and `"no_answer"` and the worker's own data
   under `data`, so a failure operation shared by several workers knows
   which one failed and why.
3. **One `operation.x` call per run.** A second call fails the run, and
   so does a throw after the call: the recorded call is dropped and the
   failure operation is submitted instead. A run has one outcome.
4. **Workers get `ctx.signal`, and the framework stops a worker at its
   timeout.** The signal, a standard `AbortSignal` that fires at the
   timeout, lets a worker that cooperates stop cleanly; it is not
   enough alone, because a worker can ignore it. The framework ends the
   run itself, and its late answer stays refused.
5. **A worker's reads and operation names follow prefetch's rules**:
   SQL written out, a second row fails the read, operation names
   written out. A worker keeps its reads one after another; it is not
   prefetch.
6. **The idempotency key of a charge outlives a person's retry.** A
   retry after an `"unknown"` outcome is a new dispatch, and must reach
   the payment service with the key of the attempt it repeats, or the
   customer can be charged twice. The guide's rule that the key differs
   for every dispatch changes with it.

### The chat's view

Asked on 2026-12-16 with the five recommendations. It agreed with 1,
2, 3 and 5, adding to 5 that workers keep sequential, dependent reads.
On 4 it asked for a change: an `AbortSignal` is advisory, so the
framework must enforce termination and reject late results. It listed
what the five miss and ranked them: one terminal outcome per dispatch,
crash recovery without running the worker again, and enforced
termination as critical; failure-operation delivery, idempotency
across manual retries and bounded admission as high; worker read
consistency as medium. It proposed no new syntax beyond the five.

### What the chat's list comes to, read from the code

- **Late answers** are already handled: a run past its timeout ends as
  `no_answer` (`expire_past_deadline`, `worker_dispatch.zig`), and an
  answer that comes later finds nothing waiting.
- **A restart, and a failure operation that does not commit**, were
  ruled on 2026-12-13 (`worker-operations.md`, decisions 1 and 2) and
  are not built: a restart still runs the worker again, up to
  `worker_runs_max` (3) times in one server process, and a completion
  is still delivered up to three times.
- **Full worker slots** work and are not written down: a handle is
  refused when the pending index has no room, a dispatch waits for a
  free slot, and its timeout counts from when its worker is sent.
- **Stopping a worker** and **the key across a retry** are new; they
  are rulings 4 and 6.
- **A worker's reads do not see one moment of the database**: each
  read sees what is committed when it runs. Worth a line in the guide.

### Owed

All eight were built by the worker change of 2026-12-17 (sidecar
protocol 16), with `worker-operations.md`'s decisions 1 to 6. Where
each is:

- ~~The build refuses a `// [worker]` with no `// timeout`;
  `worker_timeout_default_ms` and its uses go.~~ **Done.** The scanner's
  walk refuses it ("has no timeout: say how long it may run"),
  `worker_timeout_ms` returns the annotation's own, and
  `worker_timeout_default_ms` is deleted from `protocol.zig`.
- ~~The failure operation's data as `{ worker, ended, data }`, in the
  SDK's types, the guide and `worker-operations.md` (rule 4).~~ **Done.**
  `pending_dispatch.failure_body_build`; `WorkerFailure` and
  `WorkerEnded` in `types.ts`; the guide's "The failure operation";
  rule 4. `ended` has a third value, `"operation_failed"`, for a worker
  that returned and whose named operation did not commit: built as
  recommended, waiting on the owner's word (`worker-operations.md`,
  "Decided in building, not ruled").
- ~~Rule 6 of `worker-operations.md` confirmed, with a throw after the
  call ending the run as a failure.~~ **Done.** `operation.ts`
  (`RunScope.refused`, `runWorker`); rule 6 says it is confirmed.
- ~~`ctx.signal` in the worker's `ctx` (`sidecar.ts`), aborted at the
  timeout; and a way for the server to end a run that ignores it,
  which today means ending the sidecar process the worker runs in.
  What that does to the other handlers in that process is to be
  designed with it.~~ **Done.** Workers run in processes of their own,
  one run per process and no request handler (`worker_host.ts`,
  `supervisor.zig`, `--workers`); at the timeout the server withdraws
  the slot, the process aborts `ctx.signal`, and after
  `worker_stop_grace_ms` the server kills that process alone
  (`worker_dispatch.stop`, `stop_overdue`). So no other handler is in
  the process that is killed (`decision-worker-architecture.md`).
- ~~A worker's `db.query` holds to piece 3's rules; `operation[name]` is
  refused by the build.~~ **Done.** `worker_reads_check` (the SQL one
  string literal) and `operation_uses_check` in
  `annotation_body_checks.zig`; a second row fails a worker's
  `db.query` in `worker_dispatch.zig`'s `query_run`, as it fails a
  prefetch's.
- ~~How a person's retry carries the key of the attempt it repeats, in
  the example and in the guide's "Naming what the worker does".~~
  **Done.** The example's `orders.charge_key` and `retry_payment.ts` (the
  same key after `unknown`, a new one after `declined`); the guide's
  "Naming what the worker does" says the key belongs to the attempt,
  not the dispatch.
- ~~`worker-operations.md` decisions 1 and 2 built: `worker_runs_max`
  and its code go, one delivery of a completion.~~ **Done.** A restart
  ends an unresolved dispatch `no_answer` (`recovered_end`); a process
  that ends under a run ends it `no_answer`; `worker_runs_max`,
  `run_again`, `worker_completion_deliveries_max` and the completion
  are gone; a named operation is submitted once, then the failure
  operation once, then the dispatch ends (`dead_dispatch`).
- ~~The guide says what happens when worker slots are full, and that a
  worker's reads are not one snapshot.~~ **Done.** The guide's "Worker
  processes, and what waits when they are busy" and "A worker's
  reads".

## 11. Crons

As written today (`docs/guide/cron.md`, `decision-cron.md`):

```ts
// [cron] .purge_login_codes
// every 1m

// [prefetch] .purge_login_codes
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  return {
    expired: db.queryAll(
      "SELECT email FROM login_codes WHERE expires_at < ?1 ORDER BY expires_at, email LIMIT 16",
      msg.now,
    ),
  };
}

// [handle] .purge_login_codes
export function handle(ctx: HandleContext, db: WriteDb): string { ... }
```

- `// [cron] .name` and `// every <N><unit>` (`s`, `m`, `h`; 1 second
  to 24 hours) sit on an ordinary operation with its own `[prefetch]`
  and `[handle]`: no route, no render, no function of the cron's own.
  At most 16. TypeScript only; a `[cron]` in a Zig file is refused.
- The server runs a cron's prefetch itself, always: a parameter may
  only be `msg.now` or a number, and arithmetic on the time goes in
  the SQL. A request's prefetch with a computed parameter takes a
  second trip to the sidecar instead.
- One run at a time for the whole server, the one due longest first.
  The interval counts from the end of a run, in the server's ticks,
  not from `now`. A failure backs off, up to five minutes; a run
  refused for want of room for its workers saves nothing and is not a
  failure. A failed run is kept in the failure record.
- Nothing of the schedule is saved: every cron runs shortly after
  every start, and missed runs are not made up.
- The status the handle returns is only logged. A cron that neither
  writes nor dispatches is allowed.

### The review's questions, and the chat's answer

The review asked four things, and ChatGPT was asked them on
2026-12-16 before the owner ruled:

1. A cron stays an ordinary operation on a schedule, with no function
   of its own and no `operation.x` call (left open on 2026-12-13,
   "Workers and crons"). The chat agreed: a schedule is one more
   source of input, and a function that only calls `operation.x`
   adds a step and no capability.
2. A cron's handle returns nothing. The chat disagreed: it would give
   crons a handle unlike every other, and `"nothing_due"` against
   `"processed"` is useful in the log and in the simulator.
3. The build refuses a cron that can neither write nor dispatch. The
   chat disagreed: a cron that only reads can run assertions and
   checks of consistency, and there is no hole to close.
4. `every` stops at 1 hour. The chat disagreed: a lower limit does not
   change what a restart does; the guide should say that `every` is
   how often a cron looks, not a schedule it keeps.

The session took the chat's side on 2, 3 and 4. Of the gaps the chat
listed, one is new: a cron's prefetch is stricter than a request's
for no reason a developer can see. The rest are already built or
already owed: due-longest-first order, nothing saved on a refusal for
room, ticks apart from `now`, batches bounded by `LIMIT`, the
scheduler's fuzzer and simulator tests; per-cron statistics are an
open entry in `docs/plans/todo.md`.

### The owner's verdict, 2026-12-16

The owner: "Yes", to the session's account after the chat's answer.
Recorded as the verdict:

1. **A cron stays an ordinary operation triggered by a schedule**
   instead of a route: `// [cron]` and `// every` on the operation,
   with no function of its own and no `operation.x` call. This closes
   the open point of 2026-12-13 for crons.
2. **The handle returns a status, as every handle does**; for a cron
   it is logged.
3. **A cron that only reads stays allowed.**
4. **`every` keeps its range, 1 second to 24 hours.** The guide says
   that it sets how often a cron looks, not a schedule kept across a
   restart.
5. **A cron's prefetch follows a request's rules.** A parameter the
   server cannot compute takes the sidecar's trip, as a request's
   does, instead of being refused by the build.

### Owed

- Ruling 5: a cron's prefetch run by the sidecar when a parameter is
  computed, with the second kind of CALL `decision-cron.md` chose not
  to add; the build's refusal and the guide's "What a cron's prefetch
  may read" go.
- The guide's "What it promises" says `every` is how often a cron
  looks, not a schedule it keeps.
- Per-cron statistics for the developer (last run, failures in a row,
  next run, refusals for room, how long a run took), already open in
  `docs/plans/todo.md`.
- Native Zig crons, already deferred, under piece 9's one rule for
  every language.

## 12. Live pages

As written today (`docs/guide/live-partial-updates.md`,
`docs/internal/decision-live-updates.md`):

```ts
// [route] .get_order
// match GET /orders/:id
// live
```

```html
<script type="module" src="https://cdn.jsdelivr.net/gh/starfederation/datastar@1.0.0-RC.7/bundles/datastar.js"></script>
<div id="order" data-init="@get('/orders/${id}', {retry: 'error'})">
```

- `// live` under `// match GET` makes a page live. The build refuses
  it on a route with no `// match GET`, with no render, or whose
  handle may write or dispatch a worker. TypeScript only.
- After a commit, a page is rendered again when a table it read was
  written, the whole table at once, through the whole pipeline with a
  fresh operation time. A page equal to the last one sent is not sent.
- Every phase is given `now` and `random`, and each re-render is a new
  operation with new values, so a page that shows either is sent
  again on every write to a table it reads. Only the guide warns.
- The page opens its stream by hand: the pinned Datastar script, and
  an element with a stable `id` whose `data-init` asks for the same
  route with `{retry: 'error'}`. If that element changes, Datastar
  opens the stream again on every update: measured, about 5,000
  requests in 4 seconds.

### The review's questions, and the chat's answer

The review asked three things, and ChatGPT was asked them on
2026-12-16 before the owner ruled:

1. `// live` stays as it is. The chat agreed: one line says the whole
   intent, with no subscription, dependency or invalidation to
   declare.
2. The build refuses `now` and `random` in a live page's handle and
   render. The chat asked for more: every phase of a live operation,
   route and prefetch too, or the values come in through another
   phase. The session took the chat's side: a live page is rendered
   again only when a table it read is written, so anything computed
   from the time goes stale as time passes, whatever phase computed it.
3. The future client engine opens the stream itself, so `// live` is
   all a page says. The chat agreed, and added what the engine owes.

Of the gaps the chat listed, most are already built: a live
operation's handle that answers a session change is refused as a
violation; SQLite's authorizer reports the tables read through views,
trigger bodies and foreign key actions; a slow browser holds no queue
(one event in flight, changes within 500 ms sent as one, only the
latest page); and the streams have simulator tests
(`src/sim_sidecar_streams.zig`) and a fuzzer (`src/live_fuzz.zig`).
Two are real, and `decision-live-updates.md` already lists them under
"What it does not cover": a session that expires keeps its stream
until the stream's lifetime ends, at most 12 minutes, and a change to
a row that decides access, when the page's queries do not read it,
neither ends the stream nor sends it again.

### The owner's verdict, 2026-12-16

The owner: "Record it", to the session's account after the chat's
answer. Recorded as the verdict:

1. **`// live` stays as it is**: one line under `// match GET`.
2. **The build refuses `now` and `random` in every phase of a live
   operation**: route, prefetch, handle and render, and what they
   call.
3. **The future client engine opens the stream itself.** `// live` is
   all a page says: no script tag, no `data-init`, no element id.
   Datastar is left as it is, by piece 6's ruling.

### Owed

- Ruling 2: the build's refusal, with tests, and the guide's warning
  turned into the rule.
- Ruling 3, for the client engine: a stream belongs to the page's
  lifetime, not to an element; navigating away closes it; an older
  page never replaces a newer one; a page that arrives keeps unsaved
  form input, focus, the cursor and the client's own signals.
- A session that expires ends its streams when it expires, not when
  the stream's lifetime ends.
- A change to a row that decides access ends or re-renders the streams
  that depend on it, even when the page's queries do not read it.

## 13. Schema and rules

As written today (`docs/guide/where-a-rule-goes.md`,
`docs/guide/build-dev-deploy.md`, `decision-database.md`,
`decision-application-rules.md`):

```sql
CREATE TABLE products (
    ...
    inventory INTEGER NOT NULL DEFAULT 0
        CONSTRAINT product_inventory_not_negative CHECK (inventory >= 0),
    ...
);
CREATE UNIQUE INDEX order_charge_once ON orders (charge_id) WHERE charge_id != '';
```

```
tiger-web schema --db=tiger_web.db apply migrations/2026-12-13-constraints.sql
```

- A rule about one row, or about what must be unique, is a named
  `CHECK` or `UNIQUE` in `schema.sql`. A write that breaks one is
  refused, the operation is rolled back whole, and the failure record
  names the constraint, the write and its SQL.
- A TypeScript project has no schema version. `dev` applies
  `schema.sql` at every start, and the image at every container start;
  the guide says to write it with `CREATE TABLE IF NOT EXISTS`, so a
  change to a table that exists is skipped without a word. The shop's
  own `schema.sql` uses plain `CREATE TABLE`, and `dev` exits when the
  apply fails, so, from reading `cli.zig`, its second start stops.
- A migration is a file of SQL run by hand with `schema apply`, the
  server stopped. Nothing records that it ran. `schema apply` runs the
  file a statement at a time: the statements before a failure stay
  applied unless the file has its own `BEGIN`.
- A Zig project keeps `PRAGMA user_version`. At start the server makes
  a new database from `schema.sql`, runs the one pending migration on
  a database that is behind, and refuses one newer than the server.
  The migration and the new version are two calls, not one
  transaction. Migrations are additive only (`decision-database.md`),
  yet the shop's TypeScript migration rebuilds tables.
- Foreign keys: the server's connection never turns them on, so
  `REFERENCES` refuses nothing. The guide says so.
- `schema reset` deletes the database file and leaves its logs
  (already in `docs/plans/todo.md`).

### The review's questions, and the chat's answer

The review asked three things, and ChatGPT was asked them on
2026-12-17 before the owner ruled:

1. One kind of migration for both languages: numbered files, the
   database records the last one applied, and the server refuses to
   start on a database that is behind. The chat asked for a change:
   read with 2, the server migrates an older database and refuses only
   a newer one; and the record should keep each migration's number and
   a hash of its file, so that an applied migration edited since is
   refused.
2. The server applies the missing migrations itself at start, each in
   one transaction, and stops if one fails; `schema.sql` only makes a
   new database; `schema apply` goes. The chat agreed, and added that
   the migration and its record commit together, and that a check
   should show a new database and a migrated one have the same schema.
3. Foreign keys checked. The chat agreed, and added that turning them
   on does not check the rows already there: `PRAGMA
   foreign_key_check` should, and the server should not start while a
   violation remains.

The session took the chat's side on all three. Of the gaps the chat
listed, one is new and became a question of its own: whether
migrations stay additive only (4 below). The Zig server's migration
and its version being two calls is the gap the chat's point on one
transaction closes. Two are already answered: the failure record
already names the constraint, the write and its SQL, and a handler's
status already stands apart from a refusal by the database; rules
across rows are `decision-application-rules.md`'s option 4, not built
until what reopens it happens.

### The owner's verdict, 2026-12-17

The owner: "Record it", to the session's account after the chat's
answer. Recorded as the verdict:

1. **One kind of migration for both languages**: numbered files in
   `migrations/`. The database records each migration applied, with a
   hash of its file. The server migrates an older database, and
   refuses one newer than itself or one whose applied migration has
   changed or is missing.
2. **The server applies the missing migrations at start**, each with
   its record in one transaction, and stops if one fails. `schema.sql`
   only makes a new database. `schema apply` goes. A test shows that a
   new database and a migrated one have the same schema.
3. **Foreign keys are checked.** The migration that turns them on runs
   `PRAGMA foreign_key_check`, and the server does not start while a
   violation remains. Nothing deletes or repairs a row by itself.
4. **A migration may rebuild or drop.** Additive only goes: a table
   made again with its rows copied, a column dropped or renamed, in an
   explicit migration. SQLite cannot add a `CHECK` any other way.

### Owed

All of it built on the branch `migrations`, 2026-12-25
(`docs/internal/decision-database.md`). Seven points it had to settle
and the rulings do not cover wait for the owner's word: they are listed
there, "For the owner".

- Rulings 1 and 2 in the server, for both languages; the record of
  migrations applied; the guide's "Adding a constraint", the
  Dockerfile and `dev` changed to match; `decision-database.md`
  rewritten.
- The test that a new database and a migrated one match: tables,
  columns, constraints, indexes, triggers and views.
- A migration interrupted by a crash, a failing one, and a start on a
  newer database, in the simulator or the tests.
- Ruling 3: foreign keys on in every connection the server opens, the
  check at the migration that turns them on.
- The shop's `schema.sql` and its migration written as the first
  numbered migrations.
- `schema reset`, if it stays, removes the database's logs too
  (already in `docs/plans/todo.md`).

## 14. Project files

As written today (`docs/guide/build-dev-deploy.md`, `templates/ts/`,
`cli.zig`). The template's `.tigerweb`:

```
build = npx tigerweb-codegen tigerweb/manifest.json tigerweb/handlers.generated.ts tigerweb/operations.json tigerweb/operations.ts
start = npx tigerweb-sidecar $SHM $SOCK
```

```
tiger-web dev src/
tiger-web start --port=3000 --db=app.db -- sh -c 'exec npx tigerweb-sidecar "$SHM" "$SOCK"'
```

- The framework's TypeScript package, `tigerweb-node`, is not in
  `package.json`. Every build copies it out of the `tiger-web` binary
  into `node_modules/tigerweb-node` (`ensure_package`), so it always
  matches the server. npm does not know it is there.
- `.tigerweb` holds a `build` hook, the framework's own code
  generation naming four files in `tigerweb/`, and a `start` hook that
  runs the sidecar, beside `db` and `body_max`. The sidecar command is
  written again after `--` in `start` and in the Dockerfile.
- `tigerweb/` is generated and ignored by git, except
  `tigerweb/operations.json`, which is committed: it gives each
  operation its number in the write-ahead log. It only grows, a number
  is never reused, a renamed operation is a new one, and `build
  --check` fails in CI if a build would add to it.
- Handlers are in `src/` in the template and `handlers/` in the shop;
  every command takes the folder.
- Nothing says which version of `tiger-web` a project expects.

### The review's questions, and the chat's answer

The review asked four things, and ChatGPT was asked them on
2026-12-17 before the owner ruled:

1. The binary stays the package's only source, but the package is
   copied into `tigerweb/` and named in `package.json` as a local
   file, so that npm keeps it. The chat agreed, and pointed out that a
   fresh clone has no copy yet, so `npm install` alone would fail: the
   framework should own the order of the first steps.
2. Both hooks go: the framework runs its own code generation and
   sidecar, and `start` takes no command after `--`. The chat agreed;
   the Dockerfile then needs no sidecar, shared memory or socket.
3. `operations.json` moves to the project's root, so that everything
   in `tigerweb/` is generated. The chat agreed.
4. Handlers always live in `src/`, and commands take no path. The chat
   agreed.

Of the gaps the chat listed, one is new: a project names the version
of `tiger-web` it expects (5 below). The rest are already built: every
build copies the package out of the binary afresh and makes the
generated files again, and operation numbers are guarded as above.

### The owner's verdict, 2026-12-17

The owner: "Record it", to the session's account after the chat's
answer. Recorded as the verdict:

1. **The binary stays the package's only source.** The package is
   copied into `tigerweb/` and named in `package.json` as a local
   file. `tiger-web dev` and `build` copy it out first and then run
   `npm install` themselves, so a fresh clone needs only `tiger-web
   dev`.
2. **`.tigerweb` has no hooks.** The framework runs its own code
   generation and its sidecar; `start` takes no command after `--`,
   and the Dockerfile starts the server alone.
3. **`operations.json` lives at the project's root.** Everything in
   `tigerweb/` is generated, and all of it is ignored by git.
4. **Handlers live in `src/`.** Commands take no path.
5. **`.tigerweb` names the version of `tiger-web` the project
   expects**, and the build refuses another.

### Owed

- Rulings 1 to 5 in `cli.zig`, the template, the shop (its
  `handlers/` becomes `src/`), the Dockerfile and the guide's tables.
- A test that a fresh clone of the template runs with `tiger-web dev`
  alone.
- How npm's lock file records a local package, checked before ruling
  1's mechanism is settled.

## 15. The CLI and its flags

As written today (`cli.zig`, the argument structs in `src/main.zig`,
parsed by `stdx/flags.zig`, TigerBeetle's parser):

```
tiger-web start --port=3000 --db=app.db --log-debug --failures=4096 --failures-calls --failures-on-page -- <sidecar>
tiger-web benchmark --port=3000 --connections=128 --requests=100000 --ops=create_product:80,list_products:20
tiger-web failures --db=app.db --calls
tiger-web schema apply --db=app.db schema.sql
```

- `cli.zig` runs `new`, `build` and `dev` itself and passes `start`,
  `trace`, `schema`, `failures`, `replay` and `benchmark` on to the
  project's own server binary in `tigerweb/bin/`, which is compiled
  for each project.
- The database is named three ways: `db` in `.tigerweb`, `--db` on
  `start` with its own default of `tiger_web.db`, and a required
  `--db` on `failures` and `schema`.
- Logging takes three booleans, `--log-debug`, `--log-trace` and
  `--log-quiet`, beside `--trace`, which captures a Chrome trace and
  is not logging.
- `benchmark --ops` defaults to the shop's own operations,
  `create_product:80,list_products:20`, which a new project does not
  have.
- Failure recording takes four flags: `--failures=<slots>`,
  `--failures-inputs`, `--failures-calls` and `--failures-on-page`.
  Inputs are off unless asked for; `dev` passes the other three.
- The parser already refuses an unknown flag, a flag given twice, a
  flag missing its value and a stray argument.
- Commands look for `.tigerweb` in the current directory only.

### The review's questions, and the chat's answer

The review asked three things, and ChatGPT was asked them on
2026-12-17 before the owner ruled:

1. Every command reads the database from `.tigerweb`, and `--db` is
   the one override. The chat agreed.
2. One `--log=warn|info|debug|trace` flag replaces the three
   booleans. The chat agreed.
3. `benchmark --ops` is required. The chat agreed.

Of the gaps the chat listed, two are new and are recorded below as 4
and 5. The rest:

- Strict flags and a replay that opens no database are already built.
- `schema apply`, the sidecar after `--` and the handler path already
  go by pieces 13 and 14.
- One public executable is not adopted: the server is compiled for
  each project, and the CLI already passes commands through.
- `trace` stays, since it is a trace capture and not a log level.
- `benchmark` drives HTTP against a running server, so it writes to
  whatever database that server uses. That is listed under Owed.

### The owner's verdict, 2026-12-17

The owner: "Record it", to the session's account after the chat's
answer. Recorded as the verdict:

1. **The database comes from `.tigerweb` in every command.** `--db`
   is the one override, and no command has a default of its own.
2. **One `--log=warn|info|debug|trace` flag.** `--log-debug`,
   `--log-trace` and `--log-quiet` go.
3. **`benchmark --ops` is required.** It has no default.
4. **One flag says what failure recording keeps:**
   `--failures=failures|inputs|calls`, each level keeping what the one
   before it keeps. The slot count moves to `.tigerweb`. Failure
   details show on the failure page only in development.
5. **Commands find `.tigerweb` by searching up from the current
   directory**, and every path counts from the project's root.

### Owed

- Rulings 1 to 5 in `cli.zig`, `src/main.zig`, `dev`'s flags, the
  Dockerfile and the guide's tables.
- A way for `benchmark` to run against a database it can throw away,
  so it never writes to a project's real one.

## 16. The text form of a CALL

As written today (`docs/guide/failures.md`, `failures` and `replay` in
`src/main.zig`):

```
tiger-web failures --export=bug.failures tiger_web.db 3f9a0c51
tiger-web failures --export=lamp.json tiger_web.db b629f562
tiger-web failures --raw tiger_web.db 3f9a0c51
tiger-web replay bug.failures
tiger-web replay lamp.json
```

- `--export` writes the failure record's own format, with checksums,
  holding one reference's records; replay reads it as it reads the
  database's file.
- The same flag writes one trip as editable JSON when the file's name
  ends in `.json`: a version key `tiger_web_call: 1`, a `kind`
  (`route_prefetch`, `handle_render`, `worker_completion`), the
  context, the route, one of `body`, `body_text` or `body_hex`, and
  the prefetch's row sets. Written and read back, it is the same
  bytes the server sent.
- The text is checked as the server checks its own requests: every
  field in its place and none other, and every limit. A refusal names
  the field and the limit.
- Replay of a record compares the answer with the recorded one, shows
  a difference decoded ("page differs from line 1, column 9"), passes
  a failure that fails with the same text, and says from the handlers'
  fingerprint whether the code changed since.
- Replay of a text compares nothing: it exits 1 when a handler threw,
  where replay of a record exits 1 on a difference.
- `--raw` prints one trip's bare bytes to stdout, and nothing in the
  framework reads them.

### The review's questions, and the chat's answer

The review asked three things, and ChatGPT was asked them on
2026-12-17 before the owner ruled:

1. The file's name stops choosing the format: `--export` always writes
   the record, `--export-text` writes the text, and replay tells them
   apart by their contents. The chat agreed.
2. `--raw` goes. The chat agreed.
3. The text carries the recorded answer, and replay compares it when
   present, so that an edited text can be kept as a test. The chat
   agreed: without an answer a text is an experiment, with one it is a
   test.

Of the gaps the chat listed, three are new and are recorded below as 4
to 6. The rest are already built for a record and carry over to a
text: strict checking of every field, a decoded difference, and a
failure compared by its text, not its stack or its timing. The chat
also drew the line this piece keeps: replaying a text checks the
handlers alone, not that today's SQL returns those rows or that the
writes would be accepted. That is the simulator's work, and replay does
not grow into a second one.

### The owner's verdict, 2026-12-17

The owner: "Record it", to the session's account after the chat's
answer. Recorded as the verdict:

1. **`--export` writes the record, `--export-text` writes the text.**
   Replay tells them apart by their contents and refuses a version it
   does not know.
2. **`--raw` goes.**
3. **The text carries the recorded answer.** Replay compares it when
   it is there, with a record's verdicts and exit codes; a text with
   no answer is run and shown, as today.
4. **The text carries the fingerprint of the handlers that answered**,
   so that a difference says whether the code changed since, as a
   record's does.
5. **`tiger-web replay <folder>` runs every text in it**, in the order
   of their names, and exits 1 if any differs. No test language of its
   own.
6. **Exporting a text says that the file holds the request's data**,
   its users' data in production. Nothing is removed from it: whoever
   commits it as a test cleans it first.

### Owed

- Rulings 1 to 6 in `failures`, `replay` and the guide.
- A test that a text exported, run and compared gives `same`, and that
  an edited one gives `different`.
