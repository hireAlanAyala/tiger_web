# What the build owns, and where its rules go

Asked for by the owner, 2026-12-25. Read it before adding a rule to the
build, a command, or a tool. It says what the framework checks itself,
what it leaves to others, and in which file a rule belongs. The errors'
format is `src/build_diagnostic.zig`'s, and every error is shown in
`docs/guide/build-errors.md`.

## The principle

An application here is written in several languages at once: a sidecar's
language, SQL, HTML, the page's JavaScript, and the annotations that
tie them together. Each has tools that read it well. None of them sees
across to the next.

**The build owns the rules that cross a line between two of them, or
between a developer's code and the framework. A rule inside one
language belongs to that language's tools.**

| The build owns | Why no other tool can |
|---|---|
| Migrations make what `schema.sql` makes | it is a rule between files, about databases that are elsewhere |
| A render shows every status its handle returns | two functions, tied by an annotation |
| A page calls an action that exists | markup, and a file on the server |
| A prefetch reads, a handle writes, a GET changes nothing | the phases are the framework's |
| A handler reads no clock and draws no unseeded random number, in its language or in its SQL | replay is the framework's promise |
| A `{{ }}` stands where a browser will read it as meant | a template's text is only a string to its language |

| Left to others | Whose |
|---|---|
| Types, unused names, nullability | the language's compiler or checker |
| Style and formatting | the language's formatter and linter |
| Whether the SQL means what was wanted | the developer, or their AI |
| Business rules | the schema's constraints and the handlers (`decision-application-rules.md`) |

What this buys: a project in any language gets the same guarantees, and
gets them without that language having a strong type system. What it
costs: the framework maintains these rules itself (268 kinds of error
on 2026-12-25), so a new one has to earn its place.

## Before a rule is added

1. **Does it cross a line?** If the language's own tools can find it,
   it is theirs. We do not write it again.
2. **Can it be made impossible?** An API in which the mistake cannot be
   written is better than an error about it.
3. **Is it certain?** Every rule is an error, and there are no
   warnings (owner, 2026-12-22: "Yes to all", of turning each of the two
   there were into an error). So a
   rule that would refuse correct code is not added. What the build
   cannot know is checked at run time, where the value is.
4. **Would a better error do?** A wish for a command, a flag or a
   generator is answered first with an error that says more (owner,
   2026-12-25, `decision-database.md`).
5. **Was it turned down before?** `decision-rejected-checks.md` has those
   that did not meet the bar, and why.

## How a rule finds out

**Ask the tool that will run it.** A second reading of another tool's
rules drifts from it. So the build asks SQLite whether SQL and
migrations are good, by giving them to it; asks node's own parser
whether a browser can load the client file (`client_engine_check.zig`);
and reads the page's JavaScript with tree-sitter. We write a reader
ourselves only where the reading is our rule, or where a tool cannot be
asked. Then we port a known one and name it, as `client_html.zig` does
the HTML standard's tokenizer.

**What it says.** The errors are Rust's in spirit (owner, 2026-12-22):
the place, what is wrong, why, and what to do. For SQL they give the
context to write the fix and not the fix: what differs, both sides, the
table as it is. A statement is offered only when it is one small line
that was proved right (owner, 2026-12-25). An AI reads these errors as
often as a person does.

**The build and the run time agree.** A rule whose breach would do harm
is held in both places: the build says it early and in the developer's
words, the server or the SDK refuses it whatever the build missed. Both
use one function or one table where they can (`dte/migrations.zig`
runs a migration in both, and the statuses are in the project file). Neither is an excuse to drop the
other.

**The form, and what was not taken for it** (2026-12-22). An error is
named by its rule (`status_not_literal`), not by a number: a name needs no
table, and TigerBeetle names its results the same way. Its words, reason
and help are in one table, and a rule that cannot say what to write
instead is not ready. At most 64 are shown, with the number left out said.
It has no colours of its own: a terminal lays them over the same text
(`decision-plain-text.md`, "At a terminal"), and a log and a test read it as it
is. No form for
machines: tools and AIs read `error[...]` and `-->` already, and a flag
for it would be the owner's to ask for.

### Rules on a handler, and the choices behind them

Ruled by the owner, 2026-12-22, each put to the two advisers first. Where
they differed: "Do what tiger beetle wants for these."

- **A status is written out at each `return`**, and a handle ends by
  returning on every branch. Stricter than "some path returns nothing", on
  purpose. Before, `return "sold-out"` was read as `sold`.
- **No refusal after a write.** A status that is not `ok` after a write is
  refused, unless that `return` says `keep: true`. TigerBeetle gives every
  error before it changes anything; none of the example's 22 writing
  handles did otherwise. Not taken: that a status is a label and the
  writes stay. The spelling of `keep` was the session's.
- **Every write that can miss says how many rows it changes.** Required,
  where the earlier verdict had it optional: of the example's 22 such
  writes, 21 expect one. Since 2026-12-31 it is an option of the write,
  `{ rows: n }`.
- **`REPLACE` is refused.** SQLite counts the row it wrote and not the rows
  it deleted: two deleted, and it says one.
- **A list has a limit, a number in the SQL.** A limit in a parameter is
  not read, so it does not count. A list that reaches its limit is no
  failure.
- **SQL is written at the call, in one literal.** Not joined, and no value
  put into the text. Which quotes does not matter: one reader reads all.
- **A route passes on its id and its data, and nothing else.** It could
  return `params` too, which was a second way in, different on one trip and
  on two. Nothing used it.
- **Two actions may not answer one method and address.** Before, it was a
  warning, and a check while running.
- **A render covers a status by comparing `ctx.status` with it.** Whether
  that branch draws anything is the application's: an adviser would have
  checked it, and it was not taken.

### How a page is found in the source (2026-12-23)

The build rewrites the literals that hold a page, in a copy. Which
literals those are is read from the files that a render imports, and a
literal is markup when it holds a tag. Not taken: a mark the developer
writes, `html(`...`)`, which is one more thing to learn; it is the next step
if ordinary strings are refused too often. A model of the browser's own
tree was patched four times and given up: the check is now true whichever
way the browser reads the text.

## Where a rule goes

Every rule depends on one of four things, and that decides its place. A
rule that depends on two is split, or goes with the one more likely to
change.

| Group | Depends on | Today |
|---|---|---|
| **Universal** | the lifecycle: actions, phases, routes, statuses, workers, crons, live pages | `annotation_scanner.zig`, `compile_emit.zig`, `annotation_get_writes.zig` |
| **Language** | how a sidecar's language is written: a function, a literal, a `return`, an import, the clock | `LanguageAdapter` in `annotation_scanner.zig`; `annotation_binding.zig`, `annotation_body_checks.zig`, `annotation_handle_checks.zig`, `annotation_handle_end.zig`, `annotation_render_checks.zig`, `client_literals.zig` |
| **Database** | the SQL dialect, and what the database can prove | `annotation_sql.zig`, `annotation_queries.zig`, `annotation_migrations.zig`, `dte/authorizer.zig`, `dte/migrations.zig` |
| **Browser** | HTML, JavaScript in a page, assets, the engine | `client_*.zig`, `annotation_client.zig`, `annotation_files.zig` |

Everywhere: a check returns a `Diagnostic` and prints nothing; its
words are in the one table of its `Kind`; it has an example, so it is
in the guide; and a test plants the mistake.

The rules' groups in `Kind` map so:

| Section of `Kind` | Group |
|---|---|
| a route's directives; a live page; the phases; a worker's and a cron's directives; dispatching a worker | universal |
| statuses | universal; finding the `return`s and the render's tests is the language's, and `write_rows_unstated` reads SQL |
| an annotation and its function; the SDK's names; what a phase may be and call | language, for a rule that is universal |
| what a worker reads; SQL | database, found by the language |
| the project's tables | database |
| a page's pieces, attributes, `{{ }}`, signals script and calls; a project's files; the engine's file | browser |

## Who writes the rules: the framework expects, an adapter answers

The owner's direction, 2026-12-25, for the future: **an adapter writes
the rules of its group, and the framework gives clear guidelines for
what it expects of them.** Not built; today the framework's own files
hold every rule.

| The framework owns | An adapter owns |
|---|---|
| The expectations: each guarantee an application may rely on, in words that name no language and no database | The rules that keep it for its language or its database, and how they find out |
| The universal rules, which no adapter changes | What its own tools can prove, and asking them |
| The form of an error: place, what, why, what to do | The words that are true of its language or its SQL |

This page is the framework's, and so are the expectations: an adapter
is written to them and does not amend them. How they are to be written,
proposed here and to be settled with the adapter contract:

- An expectation says what must be refused, and when (at the build, at
  the start, at run time). "A handler's query that names a column the
  tables do not have is refused at the build" is one. How SQLite is
  asked is not part of it.
- Each has mistakes planted for it, and correct code beside them that
  must pass. An adapter is accepted when it refuses every mistake and
  passes all the correct code: guidelines alone would drift from what
  adapters do.
- A language's adapter that cannot meet one is refused, not listed with
  an exception. A database's may skip some, by name
  (`decision-database-adapter.md`).
- An adapter may refuse more than is expected, when its language or
  database has a hazard of its own.

## What may change under us

**Another language.** The seam is there: `LanguageAdapter`, and one
wire format (`decision-multi-language-sidecar.md`,
`docs/plans/multi-language-adapters.md`). Only TypeScript has gone
through all of it as a sidecar, so parts that read TypeScript are still
outside the adapter (the table above).

**Another SQL database.** There is no seam yet. The build calls SQLite
directly, and what it proves rests on things SQLite has: a database in
memory at build time, table changes inside a transaction, an
authorizer. The adapter will be a contract of guarantees, not of
functions. A few no adapter may skip; of the rest each says which it
holds, proved by its test, and which it skips, and what that means; it
may add its own (owner, 2026-12-27, in place of "every one or refused").
SQLite is the default and is held to them all; another database is the
application's risk. One server per database stays a rule, and that server is the
only one that writes to it, whichever database it is (owner,
2026-12-27): the mutation turn, live pages and the time of a save rest on
it. Other programs may read. An adapter keeps the rule by the means its
database has, so that a second writer is refused and not only advised
against. The SQL is the application's: moving to another database may
mean writing some of it again, and the framework translates none. What a
database over a network costs in speed is the application's to accept,
knowing the numbers. The inventory of what an adapter owes:
`decision-database-adapter.md`. The contract is written before a second
database is; no code moves for it until there is one, because a seam
drawn from one example is a guess.

**A database without tables or SQL.** Ruled out for now, as the
database of record (owner, 2026-12-25): the checks of queries against
tables, of foreign keys and of migrations would have nothing to stand
on. So the adapter's contract may assume SQL. A cache or a search index
is reached from a worker, and SQL keeps the truth.

**A tool we ask** (SQLite, tree-sitter, node, the Zig compiler).
Brought up to date on purpose. A rule that quotes such a tool must have
a test that asks the tool itself, so that an update which changes the
answer fails a test and not a project.

**The browser's engine** is ours, and its rules are in the browser
group so that it can change without touching the others.

## Known gaps

- The SQL verb rules (`prefetch_sql_not_select`, `handle_sql_not_write`,
  `write_replace`) read words and assume SQLite's dialect.
- `annotation_scanner.zig` holds universal rules, the adapters and some
  SQL reading in one file, near the size limit. A rule that is added
  goes in its group's file and not there.
- SQL that a Zig handler names by a constant is not checked against the
  tables (`decision-database.md`, "Not done").
