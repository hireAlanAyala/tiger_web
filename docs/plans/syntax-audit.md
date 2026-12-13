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
   **Reviewed 2026-12-13.**
3. Prefetch: named `db.query` and `db.queryAll`, parameters, one trip
   and two.
4. Handle: `ctx`, `db.execute`, the status it returns.
5. Statuses: plain strings, and the render that must cover each.
6. Render: a string, `esc` and the helpers, Datastar pages.
7. Identity and sessions: visitor, user, sign in, sign out, revoke.
8. Time and randomness: `now`, `random.id`, `.int`, `.bytes`.
9. Assertions and helpers: `assert`, `unreachable`, `price`, `shortId`.
10. Workers: `// [worker]`, `// timeout`, `worker.name(id, body)`, the
    completion and `ctx.outcome`.
11. Crons: `// [cron]`, `// every`.
12. Live pages: `// live`.
13. Schema and rules: `schema.sql`, migrations, `schema apply`.
14. Project files: `.tigerweb`, `package.json`, the generated
    `tigerweb/` directory.
15. The CLI and its flags.
16. The text form of a CALL (`failures --export`, `replay`).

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

Read from the code on 2026-12-13, not yet reproduced in a test. The
first is recorded as mission critical at the top of `todo.md`: a handle
under another name never runs and its writes are never made, and two
operations in one file run the first one's functions, both without a
word from the build.

- **The TypeScript adapter finds a phase by a fixed name in one module
  per operation**, not by its annotation. `codegen.ts` keeps one file
  per operation and the sidecar calls `mod.route`, `mod.prefetch`,
  `mod.handle`, `mod.render` (`dispatch.ts`). So today a `[handle]`
  above a function of another name, or a phase in a second file, is not
  the function that runs; a phase the module does not export under its
  fixed name is treated as absent. The verdict needs the scanner to
  record the function each annotation is above (its name and file) and
  the adapter to call exactly that. This is also the adapter primitive
  every language needs: an annotation bound to a callable.
- **Only a handle may be skipped today**; a route, prefetch or render
  annotation with no function is an error. Whether any other phase may
  be skipped is for the piece that owns it (2, 3, 6).
- What the build says for two operations in one file was not checked;
  under the verdict it must simply work.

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

### Not ruled on yet

- The record a route passes on: today `{ id, body }`. Raised: `data`
  for `body` (it is not the request's body), and the id inside the data
  or beside it.
- An operation with no entity (a search): how it says it has no id. The
  TigerBeetle review: each operation declares whether it has one.
- What `// query q` means exactly, now that it decides ownership (the
  session proposed: matches only when `q` is present and not empty).
- A safe way to parse a body in the adapter (every route repeats
  `JSON.parse(req.body || "{}")`); what a body that is not JSON does
  today was not checked.
- Path and query parameters share `req.params`: refuse a clash of names
  at build (the chat).
- One `match` per operation: kept until someone needs two (the chat).

### Owed

- The server and the SDK still treat `null` as "not mine" and reroute;
  the build allows two operations on one address.
- The three silent defaults above (`route_request.ts`).
- The example: routes refuse what a person can get wrong (an empty
  product name) where a handle's status should say it; routes check
  `:id` by a regular expression though the framework already refuses a
  malformed one; `String(parsed.name || "")` coerces, so an object sent
  as a name is accepted as the text `[object Object]`; search writes a
  zero id by hand.
- A refused request is not visible to the developer.
- Correction to what this session said during the review: a route that
  returns nothing is read as a refusal, not as accepting.
