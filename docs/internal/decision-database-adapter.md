# What a database's adapter must guarantee

Begun 2026-12-27, asked for by the owner. An inventory, not yet the
contract: the contract is written before a second database is, and nothing
is built for one now (`decision-build-rules.md`, "What may change under
us"). Add to it whenever a rule is found to rest on SQLite.

## Ruled

- **SQLite is the default and the strong one. Another database is the
  application's own choice and risk** (owner, 2026-12-27). This replaces
  the rule of 2026-12-25 that an adapter gives every guarantee or is
  refused: no two databases can give the same ones. "The three kinds",
  below.
- **This server is the only writer**, whichever database it is. Others may
  read (owner, 2026-12-27).
- **Tests and fuzzing use a local one of the same database** (owner,
  2027-01-01): with PostgreSQL on another server, its adapter starts a local
  PostgreSQL for them, so that what is tested is as near as can be to what runs.
  Not built.
- **The SQL is the application's.** Another database may mean writing some
  of it again. The framework translates none.
- **What it costs in speed is told in numbers**, and is the choice of
  whoever takes it (owner, 2026-12-27).
- **It is SQL** (2026-12-25).
- **A database's own versions, its planner and its speed are the work of who
  maintains its adapter**, not of the framework (owner, 2027-01-01, after an
  evening spent on which SQLite to run). The framework owns what an adapter
  must guarantee and the tests that hold it. Until SQLite's adapter has a
  maintainer, we do the least: a known way that data is damaged is mended by
  the nearest release that mends it and makes nothing slower.
- **Databases whose job is to save data, and no others** (owner, 2027-01-02: "more of a thin db").
  One database for a project. SpacetimeDB and Convex run an application's rules inside them, and
  would conflict with the server: [which databases fit](which-databases-fit.md).

What holds today with SQLite, and what proves it, is not written here: it is
in `src/database_guarantees.zig`, and in the page written from it,
`database-guarantees.md`. A column of this page said it until 2026-12-27, and
was wrong in four places a day after it was written.

## Work that waits for the adapter

Upgrades of the database, and what they bring, are planned here and not in the framework's
to-dos (owner, 2027-01-01: "db upgrades should go in the db adapter plan").

- [ ] **A new version of the database**: when to take it, what it changes in an answer, a
  plan or a speed, and how it is proved on a copy of live data. SQLite is at 3.53.4.
- [ ] **A value is held to its column's type.** An adapter says whether its database refuses
  a wrong one. SQLite keeps the text `abc` in an INTEGER column, in silence, unless the
  table is marked `STRICT` (tried, 2027-01-01). For SQLite: `kissly new` writes `STRICT`
  tables, the guide says why, and then, if it is wanted, the build asks for it of a new
  table. A table that is there already is not changed. Both advisers agreed on 2027-01-02; the
  steps are in `../plans/tools-missed.md`. An adapter also says whether its database can tell
  a query's columns and types when the project is built, so that a wrong one is a build error.

## The three kinds

The owner: "we should have a standardized way to make the adapter show
what guarantees were added and skipped", and a space for extra rules.

**The floor: no adapter may skip these.** Without one of them the
framework itself says what is not true, and no warning helps, because
nobody can write a correct application on it:

- 1: one server for one database
- 3: a save goes in whole
- 4: "saved" and "nothing was changed" are true
- 5: what was saved is there after a kill
- 8: a handler's rows are of one moment
- 10: a read cannot write
- 18: what was written is what is read
- 20: a value is never pasted into SQL
- 25: a handler cannot end the transaction or touch the framework's tables

Numbers 6, 9, 12, 19 and 21 the framework holds itself, over any database.

**The rest are said, one by one.** An adapter holds it, or skips it and
says what that means for the application. That this server is the only
writer (2) is law for all; what an adapter says is whether another writer
is refused or only told not to.

**Extra.** What this database can do and SQLite cannot, or a hazard of
its own: rules the adapter adds to the build and to a start, in the form
of every other error. They only add. None takes away a guarantee or
changes what one of the framework's means.

Said in one file of the adapter's, the same for all, a line for each. As
proposed, for a database that commits each change of a table by itself:

```
held     row-order-same-everywhere
skipped  migration-whole      a migration that stops half way stays half done: put back the backup
skipped  tables-read-known    every live page is rendered again after every save
extra    statement-time-limit a query that runs longer than 2 s is stopped
```

1. **All of them are named.** One that is missing is an error, so that a
   guarantee added to the framework later is not skipped in silence.
2. **"Held" is proved and not claimed.** Each guarantee has its test, a
   mistake planted and correct code beside it; an adapter's "held" that
   fails its test is refused. An extra brings its own test.
3. **The application accepts what is skipped by name**, once, where it
   chooses its database (`decision-opt-out.md`).
   An adapter that skips one more in a new version then fails the build
   until somebody has read it.
4. **What rests on a skipped one says so.** It is refused at the build or
   does the safe, slow thing. It never goes on as if it were held.

## Who reads SQL

The database's adapter, and nobody else (owner, 2026-12-27). Three parts,
and each knows one thing:

| | Knows | Asked by the build |
|---|---|---|
| The language's adapter | where a handler's SQL is written, and its exact bytes | "Which SQL does this call send, and from which line?" |
| The database's adapter | what a statement is and does | "Does it write? Which tables? How many values? Is there a limit, an order? May it replace a row?" |
| The framework | what must be true | "A prefetch may not write", and the error |

So a rule never looks for a word of SQL, and an adapter never decides
which phase may do what. A new language brings no reader of SQL, and a new
database none of TypeScript.

**The adapter asks its database before it reads by itself.** SQLite says
whether a statement writes, which tables it touches and how many values it
takes. Words are read only for what it does not tell: a list's limit and
order, a conflict clause, the rows an INSERT gives. **The build and the
server ask the same reader**, so that what one passes the other does not
refuse.

Not so yet: `annotation_sql.zig` reads TypeScript's strings and SQL's
words in one file; the scanner has a reader of its own beside it
(`sql_starts_with_select`), and `check` a third for a test's `expect`; the
server runs a `REPLACE` that the build refuses. It is parted when the
branches that change these files are in (`../plans/database-guarantees.md`).

## 1. Saves

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 1 | One server for one database, by any name | A lock over a network can be lost while its holder goes on. Each save must prove that it still holds it |
| 2 | No other program writes | Permissions: only the server's login may write |
| 3 | A handler's writes are saved together or not at all, with the framework's own rows (a worker asked for, a session revoked, the bound of time) | One transaction in one database |
| 4 | "Saved" is said only when it is, and "nothing was changed" only when nothing was | A connection lost during COMMIT leaves it unknown. The adapter must be able to ask afterwards |
| 5 | What was saved is there after the server is killed; what a power cut may take is stated | The database's settings, set and read back, never assumed |
| 6 | Saves commit in the order of their times, one at a time | Nothing |
| 7 | A failure is given its true cause: full, not reachable, not writable, damaged, or the application's rule | Not reachable is a cause that SQLite does not have |

## 2. Reads

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 8 | All the rows given to one handler are of one moment | Many databases give each statement a moment of its own unless told otherwise |
| 9 | What a mutation read is still true when it saves | Rests on 2 |
| 10 | A prefetch and a worker cannot write | A function called in a SELECT may write |
| 11 | A list has a limit, a fixed number in the SQL | Its spelling is the adapter's: `LIMIT 50`, `FETCH FIRST 50 ROWS ONLY`, `TOP 50` |
| 12 | `db.query` that finds a second row fails | Nothing |
| 13 | One statement cannot hold up the server without bound | Most have a time limit for a statement |

## 3. The same input, the same output

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 14 | A handler's SQL reads no clock and draws no randomness, in a view, trigger or default either | Some databases label the functions whose answers vary |
| 15 | Nor the machine's time zone or language | Zone and language are settings of the connection |
| 16 | The same rows sort and compare the same on every machine | Text is often sorted by a language's rules, which change with a version |
| 17 | Rows without ORDER BY come in no promised order | It shows sooner elsewhere |

## 4. Values

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 18 | What was written is what is read: whole numbers of 64 bits, text, bytes, null | Some refuse a zero byte in text; there are many more types (decimal, boolean, time), each needing one answer |
| 19 | A number the language cannot hold is refused, never rounded | The same for decimals |
| 20 | A value is always a parameter and never pasted into SQL | How a parameter is written (`?1`, `$1`) |
| 21 | The limits: the SQL of a statement, a value, a row, the rows of an answer | They are the framework's and stay the same |

## 5. Writes

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 22 | A write's `{ rows: n }` counts the rows the statement matched | MySQL counts by default only those whose value changed |
| 23 | A write that replaces a row in silence is refused | Each dialect has its own |
| 24 | `UNIQUE`, `CHECK`, `NOT NULL` and `REFERENCES` are enforced, and the one broken is named | Checked at each statement and not put off to COMMIT |
| 25 | A handler cannot end the transaction, change a table or a setting, or touch the framework's tables | Permissions, and the build |

## 6. The build

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 26 | Every statement is good on the tables as they will be, and is given all its values | A real one of that version at build time, on any machine and offline |
| 27 | Migrations make exactly what `schema.sql` makes | The tables read back and compared |
| 28 | An error names the developer's line and shows the tables | The adapter's own words, in the framework's form |

## 7. The tables

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 29 | A migration happens whole, with its record, or not at all | **MySQL commits at each change of a table, so it cannot give this as we do** |
| 30 | A start refuses a database that is newer, changed by hand, or not ours | Read from the database's own catalogue |
| 31 | A start never makes a database by itself | The same |
| 32 | `backup` and `restore`: one moment, checked, never over a live one | May be the database's own means, behind the same two commands |

## 8. Live pages and tests

| # | Guarantee | Take care elsewhere |
|---|---|---|
| 33 | For each statement, the tables it reads and writes, through views and triggers too. More may be said, never less | The hardest to have elsewhere. "Every table" is a true answer and a slow one |
| 34 | `check` runs an application's tests in seconds, each on a database of its own | A server to start, and tables to make anew for each test |
| 35 | Every failure above can be made to happen in a test | A lost connection at every step |

## What this shows already

1. **PostgreSQL can probably give all of these. MySQL would skip 29.**
   That is from their documents as remembered, and nothing was tried.
2. **Some are open with SQLite itself**, among them another program's write
   (2), a query that never ends (13), and the order of rows without ORDER BY
   (17). All of them: `database-guarantees.md`. They are worth closing for
   their own sake.
3. **What is hardest elsewhere is not the SQL**: a COMMIT whose answer was
   lost (4), a lock that was lost (1), the tables a statement reads (33),
   and a fast `check` (34).

## Accepting an adapter

It passes the floor, and every guarantee it calls held passes its test.
SQLite's is held to the same tests, and to all of the list: it is what
the rest are compared with.
