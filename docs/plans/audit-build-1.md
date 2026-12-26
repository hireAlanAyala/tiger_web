# Building the audit, part 1: the build's errors, silent mistakes, cross-site writes

A design, not yet built. It covers the first work after the syntax
audit (`syntax-audit.md`): one format for what the build says when it
refuses a project, then the owed items where a developer's mistake
passes without a word, then the owed items of piece 7. Every rule here
is a ruling already recorded in `syntax-audit.md`, except where a
section says "to rule". The design is how each is built and what the
developer reads.

The owner, 2026-12-22: "when a mistake is done by the user during
development and caught on the build compiler the error messages need
to be rust inspired. clear and actionable."

## 1. One format for the build's errors

### Today

The scanner has about 70 places that print an error, each with its own
`writer.print("error: ...")`. An error is a string: a path and a line,
no column, no source text. Three shapes are in use (one line with
`file:line:`, a line with no place at all, and two with `-->` rows).
Tests compare whole messages as text, so a change of wording breaks
tests that were checking a rule, not its wording.

### The diagnostic

One type, in a file of its own (`src/build_diagnostic.zig`; the scanner
is near the blob limit):

```zig
pub const Diagnostic = struct {
    kind: Kind,          // which rule; an enum, one tag per rule
    file: u16,           // index into the scan's files
    span: Span,          // u32 byte offsets in that file: start, end
    annotation: ?u32,    // index of the annotation it is under: its phase and operation
    name: Name,          // at most one name the kind's label is filled with, bounded
    related: ?Related,   // one other place (file, span): a duplicate, the return a render misses
};
```

It holds indexes and offsets, never slices of the source, so a
diagnostic cannot outlive or misname its file. The label under the
caret comes from the kind's table, with at most that one name put in.

Every check returns diagnostics into one bounded list
(`diagnostics_max`, 64 errors; past it the build says how many more it
did not show; warnings have a list and a count of their own, so they
never push an error out). Nothing prints while checking. At the end the list is sorted by
path, then offset, and one function writes it. The same list and
writer serve warnings.

What each `Kind` says is one comptime table beside the enum: its
title, its reason and its help. A kind without all three does not
compile. Wording is changed in that one table.

### What the developer reads

```
error[status_not_literal]: a handle returns a status the build cannot read
  --> src/orders.ts:41:10
   |
40 |   const status = pick(rows);
41 |   return status;
   |          ^^^^^^ a variable
   |
   = in: [handle] .place_order
   = why: an operation's statuses are collected from its returns, so each is written out
   = help: return the status itself: `return "sold_out";` or `return full ? "sold_out" : "ok";`
```

The parts, and why each is there:

- **`error[kind]: title`**. The title states the fault as a fact about
  the code, in the developer's words, never the build's internals. The
  kind is the rule's name: a developer or an agent searches the guide
  for it, and tests assert on it.
- **`--> path:line:column`**, the form editors and terminals open. The
  column counts characters, as editors do, not bytes.
- **The source**, the offending line with the line above it, and a
  caret under the exact text with a label of a few words.
- **`in`**: the phase and operation, as the annotation writes them.
- **`why`**: one clause, the reason the rule exists. A rule a
  developer understands is a rule they stop breaking.
- **`help`**: what to write instead, as code where it can be. Every
  kind has one. If a rule cannot say what to write instead, the rule
  is not ready.

A second place is shown as a second `-->` block with its own label
("first written here"). After the last error:

```
error: the build stopped: 3 errors in 2 files
```

Bounds: a source line is shown to 160 columns and cut with `...`; tabs
are written as one space so the caret lines up; bytes that are not
printable are written as `?`. No colour: one output, the same in a
terminal, a log and a test.

### What changes around it

- **All existing errors move to it** in one change, before any new
  rule, so the build never speaks in two formats. An
  annotation-level error, which has only a line today, gets the span of
  its annotation's text.
- **Tests assert on the diagnostic** (kind, path, line, column,
  operation), not on rendered text. One test renders one diagnostic of
  every kind and compares it with a file kept beside it
  (`src/testdata/build_diagnostics.txt`), so the wording of every rule
  is reviewed in one place and a missing help is seen.
- **The guide** has one page listing every kind with its example,
  generated from the same table and checked fresh by the gate, as the
  generated project files are.
- **Codegen's errors are not the developer's**: they are faults in the
  manifest the scanner wrote. They stay plain, without the stack, and
  say "this is a fault in the framework, not in your code".
- The exit code stays 1.

### Decided here

- **The kind is a name** (`status_not_literal`), not a number. It
  needs no table of numbers and reads without a lookup; TigerBeetle
  names its results and its fatal reasons the same way.
- **No machine-readable form now.** `error[kind]:` and `-->` are
  already read by tools and agents. A JSON form would be a new flag
  and is the owner's to ask for.

## 2. Mistakes that pass without a word

Each is a ruling of pieces 3, 4 and 5. The table says where the rule
is enforced; the build is first wherever the build can know.

| Mistake | Today | Built as |
|---|---|---|
| A handle returns something that is not a literal status | accepted; the build guesses | build error `status_not_literal` |
| A handle with a path that returns nothing | taken as `ok`, writes commit | build error `handle_return_missing` when the function has no `return` at all or ends without one; at run time a missing or empty status fails the operation and commits nothing (built 2026-12-25) |
| A handle returns a status the build never collected | logged, relabelled `storage_error`, render already ran | the operation fails before its render; nothing commits; the failure record's cause is `status_unknown` (built 2026-12-25) |
| A render names a status its handle never returns | passes | build error `render_status_unreturned`, pointing at the case (built 2026-12-25) |
| A render "covers" a status by any `=== "x"` or a comment | passes | covering is a comparison with `ctx.status` (a `case` of a `switch (ctx.status)` or `ctx.status === "x"`), comments not read; `render_status_missing` points at the render and shows the return it does not cover as the second place (built 2026-12-25) |
| `db.query` matches several rows | keeps the first | the server asks for two rows; a second fails the request, cause `query_several_rows`, the SQL in the record (built 2026-12-25) |
| `db.queryAll` without a limit | accepted | build error `list_without_limit`; the limit is a number written in the SQL |
| SQL built at run time, in prefetch or handle | accepted | build error `sql_not_literal`: the first argument of `db.query`, `db.queryAll` and `db.execute` is a string literal, or a template with no `${}` |
| A prefetch whose parameters have other names | finds no queries, no error | build error `prefetch_parameters` naming the two expected |
| A route returns `params`, spread into a two-trip prefetch only | a second channel beside `{ id?, data }`, different on one trip and two; a name like `id` or `now` overwrites or is lost | deleted: build error `route_params_returned`; `RouteOutcome.params` and the spread go |
| A handle returns a status that is not `ok` after recording a write or a dispatch | the write commits under the refusal | build error `write_before_refusal`, unless that return says the writes are kept |
| An `UPDATE`, `DELETE` or upsert that matches no row, or more than meant | silent | build error `write_rows_unstated`: every such write says how many rows it expects; the server checks it in the transaction |

The rules, exactly. The reviews found that each of these, written
loosely, refuses correct code or passes a mistake; the cases they gave
are the tests.

- **Which returns are a handle's.** Only those of the handle function
  itself. A `return` inside a function or arrow nested in it
  (`items.filter(function (i) { return i.qty > 5; })`) is not read.
- **A literal status** is a string literal that is wholly
  `[a-z0-9_]+`, or an object literal whose own `status:` is one, or a
  conditional (`a ? "x" : "y"`) of those; `as const` after it is
  allowed. `return "sold-out"` and `return ""` are refused
  (`status_spelling`), where today the first is read as `sold`. A
  `status:` inside a nested object or a call's argument
  (`worker.notify(id, { status: "pending" })`) is not a status.
- **An arrow whose body is an expression** returns that expression:
  `(ctx) => ctx.prefetched.p ? "ok" : "not_found"` passes.
- **A handle ends by returning.** Its last statement is a `return`, a
  `throw`, or an `if`/`else`, a `switch` or a `try`/`catch` whose
  every branch ends so. A `switch` needs a `default` to count; an
  `if` needs an `else`. This is control flow read from tokens, which
  the body checks already do; it is stricter than "some path is
  missing" on purpose. An annotation with no function under it still
  answers `ok`.
- **At run time**, behind the build: a handle that returns nothing, an
  empty string, or anything that is not a string or an object with a
  string `status`, fails the operation and commits nothing. A status
  the registry does not hold for that operation is refused in the
  sidecar before the render runs, and by the server when the answer
  arrives (a second check, from the other side of the wire); either
  way nothing commits and the page is discarded.
- **A render covers a status** by a `case "x":` of a
  `switch (ctx.status)` or by `ctx.status === "x"` / `"x" === ctx.status`,
  in the render function itself, comments not read. A `switch` on
  anything else (`switch (ctx.prefetched.kind)`) is not read, at any
  depth. Whether the covered branch produces a page is not checked:
  that is the render's business.
- **The second row.** The server steps the statement once more after
  the first row; it does not rewrite the SQL. A second row fails the
  request with the framework's page; the record names the query's key
  and its SQL. To check when built: that a one-trip query failing this
  way does not fall back to two trips and run again. (Built 2026-12-25:
  it does not; `one_trip_failed` in `server.zig`. A cron's run fails and
  backs off. A live page's re-render sends nothing, keeps the page it
  showed and is tried again; its first render tells the client to ask
  again.)
- **The limit.** `LIMIT <integer>` at the end of the outer statement:
  outside every bracket, not in a comment or a string, followed only
  by `OFFSET` or the end. A limit in a subquery does not count. A
  limit above the rows a CALL can carry is refused
  (`list_limit_too_large`), saying the most. A parameter is not a
  limit: the build must read the number. (The number, not a parameter,
  is the session's reading in piece 3, marked there "to be
  confirmed".) A list that reaches its limit is not a failure.
- **Literal SQL.** The first argument is one string literal or one
  template literal with no `${}`. A constant (`const SQL = "..."`),
  strings joined with `+` and a tagged template are refused; the help
  says to write the SQL at the call, in backticks when it spans
  lines.
- **A route passes on `{ id?, data }` and nothing else** (ruled,
  below). Path and query parameters reach only `route`, as
  `req.params`; a route that wants one later passes it as the id or
  in `data`. The returned `params` key, its spread into a two-trip
  prefetch and the reserved names it would have needed are gone. No
  handler of the example returns one.
- **No refusal after a write** (ruled, below). In the handle function
  itself, a `return` of a status that is not `"ok"` that can be
  reached after a `db.execute` or a `worker.` call is refused: a
  return later in the same block or in a block that follows, and any
  such return inside a loop that writes. The developer decides before
  writing, as every handle of the example already does. A return that
  means it says so: `return { status: "invalid_password", keep: true }`.
  Behind the build, the server fails an operation whose answer has a
  status that is not `ok`, writes or dispatches, and no `keep`:
  nothing commits. `keep` is not allowed with `ok`, nor on a return
  no write can reach (`keep_without_write`): it would say nothing.
- **Every write that can miss says its rows** (ruled, below). An
  `UPDATE`, a `DELETE` and an `INSERT ... ON CONFLICT` end with
  `.expectRows(n)`, `n` a whole number written out, or
  `.expectRows("any")` for a write that may rightly touch none or
  many (the example has one: removing a collection's member that may
  already be removed). A plain `INSERT` needs none: it makes its row
  or fails on a constraint. The server compares SQLite's count of
  rows changed by that statement, inside the transaction; a mismatch
  rolls the operation back and fails it, the record naming the
  statement, the count expected and the count found. The handle
  still sees no result. To check when built: what SQLite counts for a
  row a trigger changes, and for an upsert that updates.
- **Literal SQL in the example.** The order's `IN` list becomes one
  parameter (`WHERE id IN (SELECT value FROM json_each(?1))`, after
  checking the index on the id is still used) and the search's `%q%`
  moves into the SQL (`'%' || ?1 || '%'`).

Not in this part: **route's silent defaults** (piece 2), built with
piece 2's other owed items, after the renames.

## 3. The renames, before the rules that name them

`msg` becomes `ctx` in prefetch, and `body` becomes `data` in every
phase (pieces 2 and 3). The new errors name these (`ctx`, `db`,
`ctx.data`), so the rename lands first, as one change across the SDK's
types, the scanner (which reads `msg.id` and `msg.body.<field>` to
keep one trip), the template, the example and the guide. No old name
is kept as an alias: a project that still writes `msg` gets
`prefetch_parameters`, whose help says the new names.

## 4. Cross-site writes and the cookie (piece 7)

- **The cookie is read by its exact name.** Today the parser looks
  for `tiger_id=` anywhere in the `Cookie` header, so a cookie named
  `x__Host-tiger_id`, which a sibling subdomain can set, would be read
  as ours and the `__Host-` prefix would protect nothing. The header
  is split on `;`, each name trimmed and compared whole; a request
  that carries our name twice is treated as carrying none. This lands
  with the rename, not after it.
- **The server refuses a cross-site write.** The parser keeps three
  more header values, each bounded: `Sec-Fetch-Site`, `Origin` and
  `Host`. A request that repeats `Sec-Fetch-Site` or `Origin` is
  refused. For a request that is not a GET (the parser accepts no
  HEAD or OPTIONS), before any slot is taken or handler runs:
  - `Sec-Fetch-Site` present: it decides alone. `same-origin` and
    `none` pass; anything else is refused.
  - Absent, `Origin` present: `Origin: null` is refused. Otherwise its
    host and port must be the request's `Host`: both lowercased, a
    missing port taken as the scheme's default, an IPv6 host compared
    in its brackets. No `Host` to compare with is refused.
  - Neither present: passes. A script, `curl`, or a browser older
    than both headers, which `SameSite=Lax` still covers for
    everything but the sign-in case.
  `X-Forwarded-Host` is never read. A proxy in front must pass `Host`
  on (nginx does not by default); the guide's deploy page says so, and
  it only matters for a browser that sends no `Sec-Fetch-Site`.
  The answer is the failure page with outcome "failed" (asking again
  cannot work), one warning per refusal, bounded per tick, and with
  `--failures-on-page` the page names the cause and the header values.
  No failure record: no slot was taken.
  Not taken: comparing with a configured origin (the chat's proposal).
  It is exact behind any proxy, at the price of a setting every
  deployment must get right; it is the owner's if wanted.
- **The build refuses a GET that writes**: a route whose match is GET
  and whose handle calls `db.execute`, dispatches a worker, or returns
  a `session`. The server holds the same rule at run time for what the
  build cannot see. Error `get_writes`, pointing at the write, the route's
  `// match` as the second place; help: "match POST". (Built
  2026-12-25, `annotation_get_writes.zig`; it took the place of
  `live_route_writes`, which said the same of live routes only. At run
  time: cause `get_writes`, `get_refusal` in `sidecar_answer.zig`.)
- **The cookie is `__Host-tiger_id`, always `Secure`**, `Path=/`, no
  `Domain`. A cookie under the old name is not read: every browser is
  a new visitor once, acceptable before anyone outside runs it.
  `HttpOnly` and `SameSite=Lax` stay. Checked when built: Chromium and
  Firefox accept it on `http://localhost`; if WebKit does not, the
  guide says so. A browser drops a `Secure` cookie on plain HTTP to
  any other host (a phone on the local network), so every request
  would be a new visitor with no word: the server warns once when a
  plain-HTTP request's `Host` is not localhost.
- **The example gives an account its own id**
  (`ctx.random.id("user")`), and the guide with it. (Built
  2026-12-25.)

Not in this part, and not to be built now: **escaping in render**
(piece 6). The owner, 2026-12-22: "I think we should skip the
templates as the entire client render will be rewritten."

## Order of building

Each step is one pull request through the full gates.

1. The two failing sidecar simulation tests on `main`, found
   2026-12-22 behind a compile error: understood and fixed first,
   since no gate run passes until they are.
2. The server's side of section 4: the cookie read by its exact name
   and renamed, the cross-site refusal. Security fixes that depend on
   nothing else here. Built 2026-12-22 (`cross_site.zig`, `http.zig`,
   `auth.zig`), but for the warning when a plain-HTTP request's `Host`
   is not localhost: the server has no TLS and reads no forwarded
   header, so every request it receives is plain HTTP to it, and
   behind a TLS proxy it would warn on every request. Open: how the
   server learns the scheme (a setting, or the proxy's word), or drop
   the warning. Read as built: a repeated `Sec-Fetch-Site` or `Origin`
   refuses a GET too; a repeated `Host` is no `Host` to compare with.
3. The diagnostic: the type, the writer, the table, every existing
   error moved, the tests moved to assert on kinds.
4. The renames.
5. Section 2's rules. The literal status first, since both render
   checks need exact status sets; then the rest of the build's; then
   the three at run time (missing status, unknown status, second
   row). Each with the reviews' cases as tests and a mutation check
   that the test fails without the rule.
6. `get_writes` and the example's account id.

## The reviews (2026-12-22)

A TigerBeetle-minded review (told to read TIGER_STYLE first and given
no hint) and the owner's architecture chat both read the first draft.
Both: agree with changes. What changed is above; in short:

- Both found the cross-site rule incomplete (`Origin: null`, repeated
  headers, ports, proxies) and several text rules inexact, each with
  code that was wrongly refused or wrongly passed.
- The review found the cookie's substring match, which would have
  made `__Host-` worthless, and that "nothing applied" was the wrong
  outcome for a refusal that can never succeed.
- The review asked for a tighter diagnostic (indexes not slices,
  labels from the table, warnings counted apart, no colour) and no
  JSON form; TigerBeetle names its errors, which settled the kind's
  spelling.

Where a reviewer was not followed:

- The chat would let a prefetch name its parameters anything. The
  owner ruled the names fixed (piece 3).
- The chat would require a configured origin, and refuse a write with
  neither header. Not taken, for the reasons under section 4.
- The chat would have the build check that a covered status renders
  something. A render's content is the application's.

## Ruled by the owner, 2026-12-22

Each was put to the architecture chat and to a TigerBeetle-minded
review, briefed with the framework's purpose and responsibilities and
no hint of an answer. Where the two differed the owner: "Do what tiger
beetle wants for these". So:

- **Route's returned `params` is deleted.** The review found the
  brief wrong: parameters are not spread into `ctx`; a route may
  return a `params` object, spread only into a two-trip prefetch, and
  no handler does. (The chat, answering the brief as written, chose
  `ctx.params`.)
- **The build refuses a status that is not `ok` after a write, unless
  the return is marked.** TigerBeetle returns every error before it
  changes anything; none of the example's 22 writing handles does
  otherwise. (The chat would have kept today's commit, a status being
  a label.) The mark's spelling, `keep: true` on the returned object,
  is the review's example and the session's choice: the owner's to
  change.
- **A write's row expectation is required** on every `UPDATE`,
  `DELETE` and upsert, spelled `.expectRows(n)`. This reverses
  "optional" in piece 4's verdict. Of the example's 22 such writes,
  21 expect exactly one row. (The chat: the same spelling, optional.)
  The spelling of "any", `.expectRows("any")`, is the session's
  choice: the owner's to change.
- **Escaping in render is not built now**: "I think we should skip the
  templates as the entire client render will be rewritten."

These three join step 5 of the order of building.

### No warnings (2026-12-22, later)

Asked whether the build's two warnings should each become an error,
the owner: "Yes to all". So the build has errors only, as Zig has:

- `sql_not_written_out` becomes the error section 2 already rules
  (`sql_not_literal`).
- `route_shared` becomes an error: two operations may not match the
  same method and path. Each example's `GET /products` (list and
  search, told apart by `?q=`) becomes one operation. The run-time
  assertion that caught two routes both taking a request has then
  nothing left to catch.
- With no warning left, the warning's half of `build_diagnostic.zig`
  (the severity, the second list, its limit) is removed.

Built with section 2's rules (step 5 of the order).

