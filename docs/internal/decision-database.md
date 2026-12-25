# The database's tables: numbered migrations

Owner, 2026-12-17 (`docs/plans/syntax-audit.md`, section 13), and the
design of 2026-12-25. It replaces the single `next_migration` function
and `tiger-web schema apply`.

A project says its tables twice, on purpose:

- `migrations/0001_initial.sql` onwards: how a database gets from
  nothing to what it is now. Each file runs once per database.
- `schema.sql`: what the tables are now. It makes a new database, and is
  the one place to read them.

The build proves that the two make the same database. The server is
compiled with both, runs on exactly that schema, and brings an older
database to it when it starts. The code: `src/framework/migrations.zig`
(the record, the refusals, one transaction per migration),
`src/annotation_migrations.zig` (the build's checks).

## What is held, and by whom

| | Who | When |
|---|---|---|
| All migrations on an empty database make what `schema.sql` makes: every table, index, trigger and view by the tokens of its SQL, every row by its value | the build, in two databases in memory | every build, and every save under `dev` |
| Numbers run from 0001, none missing, none twice; nothing else is in `migrations/` | the build | as above |
| A migration holds no BEGIN, COMMIT, SAVEPOINT, ATTACH, PRAGMA (but `quick_check`, which SQLite runs itself for some `ADD COLUMN`), temporary object or `tiger_web_` name | SQLite's authorizer | the build, and again at the start |
| No column that SQLite adds only to an empty table | the build, from SQLite's own program for the statement (`EXPLAIN`) | the build |
| Every handler's SQL can be prepared on the tables `schema.sql` makes, and is given a value for each parameter where the call's text says how many it gives | the build: SQLite, never running it, with foreign keys on and the server's own refusals (`framework/authorizer.zig`) | the build (`src/annotation_queries.zig`) |
| The files compiled into the server are the ones the build checked | their SHA-256 (`digests_verify`) | every start |
| The database's migrations are the first of the server's, unchanged | the record, `tiger_web_migrations` | every start |
| The tables are as the last migration left them | the copy of them, `tiger_web_schema` | every start |
| Each foreign key names a row | `PRAGMA foreign_key_check` | in each migration's transaction, and at every start |
| Each write's foreign keys | `PRAGMA foreign_keys` on the server's one connection | every write |
| One server per database | a lock on `<db>.wal` | for as long as the server runs |

A migration that a real row refuses (a new `CHECK`, a new `UNIQUE`) can
only be found on the real database: it is rolled back whole and the
server does not start.

## The record

`tiger_web_migrations` has a row per migration: number, name, the
SHA-256 of the file (what `sha256sum` prints), the time. The number and
the bytes are what a migration is. Its name is only shown.

`tiger_web_schema` is the project's part of `sqlite_master`, copied in
the transaction of each migration. A digest would find the same
differences; the copy can also say which table was changed. It is a copy
of SQLite's own words and not a second statement of the schema: nothing
reads it but the comparison.

`PRAGMA user_version` is not used.

Each entry of the write-ahead log names the last migration too. Its SQL
is for the tables of that migration, so `tiger-replay` stops before the
first entry of another one than the database's.

## A start

The order in `server_run` (`src/main.zig`), and what a crash at each
step leaves:

1. **The lock**, on the log file, made empty when absent (an empty log
   is no log). Close-on-exec, or a sidecar would keep it after the
   server's death; tried for a second, because io_uring keeps a killed
   process's files open for a moment.
2. **The database is opened and checked**: the record, the tables, and
   the foreign keys when no migration is pending. Reads only. Every
   refusal here changes nothing, which is why the connection is told not
   to move SQLite's `-wal` into the database when it closes.
3. **The port.** A taken one stops here, with nothing changed.
4. **SQLite's settings** (`settings` in `migrations.zig`:
   `synchronous`, `foreign_keys`, `ignore_check_constraints`, and
   `journal_mode` last, the only one that writes to the file), each set
   and then read back: SQLite answers a `journal_mode` it does not take
   with the mode it kept, and says nothing of the others. A database
   that does not take one is refused, unchanged. One in memory answers
   `memory`, which the tests use. **Then the write-ahead log** against the database's
   lineage and marker (`decision-wal-dispatch-crash.md`). Before the
   migrations: a log and a database that do not belong together are
   refused with the database as it was.
5. **The migrations**, each in one transaction with its record: foreign
   keys off (before BEGIN: inside a transaction the PRAGMA does
   nothing, and with them on the DROP of a table made again deletes or
   refuses its children), the file, the foreign keys checked, the
   record, COMMIT with `synchronous=FULL`, then the `-wal` given back. A
   crash leaves the database before or after one of them, never
   between, and the next start goes on from the record.
6. **Foreign keys on**, read back, and the handlers' statements allowed.
7. **The workers** that were unresolved end `no_answer`, and their
   failure actions run on the new tables, whose SQL they are.

When the second of two pending migrations fails, the first stays: each
is a transaction of its own. The old server then refuses the database as
newer than itself. Ship a risky one alone.

## Refused, and why

- **A database with tables and no record.** The server cannot tell what
  they are, and never guesses (TigerBeetle: a file that is not ours is
  not opened). No database of before 2026-12-25 was kept (owner), so
  there is no way in but `schema reset`.
- **A newer database.** Down migrations are not written: they are code
  that runs once, on the day everything else has gone wrong. Going back
  is putting back the copy made before (`decision-production.md`).
- **`DEFERRABLE INITIALLY DEFERRED`.** A deferred violation fails the
  COMMIT and not its statement, after the operation is in the log, and a
  COMMIT that fails stops the server by design: one bad request would
  bring it down.
- **A file system or a file SQLite's write-ahead log does not work on**
  (a network's, one the server may not write): the start would have gone
  on in another mode, and said nothing (until 2026-12-25).
- **DDL in a handler, and every PRAGMA**, also one that only reads, and
  one read as a table (`pragma_table_info`): one that sets something
  acts on every later statement of the one connection, and the
  authorizer is not told which do. The framework's own statements are
  let through (`authorize` in `storage.zig`).
- **`schema apply`.** A file run by hand is what the record exists to
  prevent.

## Costs

- **Foreign keys on each write**: nothing for a table without
  `REFERENCES`; about 0.2 µs per reference written (SQLite alone, in
  memory: 4 inserts in a transaction 7.70 µs off, 7.72 µs on; with 6
  references 7.78 µs and 8.94 µs).
- **Foreign keys at each start**: it reads every row that has a
  `REFERENCES`. 3 million order lines naming a million orders, 384 MiB
  on a SATA SSD: a start takes 1.4 s, and 2.5 to 3.4 s with nothing of
  the file in memory; with no rows, 6 ms (2026-12-25).
- **A table made again** needs about twice its size on the disk until
  the migration ends (3 million rows, 213 MiB: 215 MiB of `-wal`, 1.9 s).
- The CLI carries SQLite, for the build's two databases (about 1 MB).

## Not done

- SQL that a Zig handler names by a constant (`sql.orders.insert`) is not
  prepared by the build, nor are a Zig call's values counted: the scanner
  reads a handler's text and does not evaluate Zig. SQL written at the
  call is prepared.
- No copy of the database is made before a migration: the developer's
  backup is the way back, and the guide says so. An automatic one would
  cost the database's size and a pause at every deploy.

## The owner's rulings, 2026-12-25

Yes to all seven of these; each is one place in the code.

1. **The command**: `tiger-web schema --db=<path> reset`, and no other
   (`src/schema_command.zig`).
2. **The file name**: `0001_name.sql`, and the first migration is the
   first schema, so `tiger-web new` writes it (`name_valid`).
3. **`dev` applies a migration when it is saved** and agrees with
   `schema.sql`. Its cost: a change to the file afterwards is refused.
4. **SQL refused in a migration**: every PRAGMA, temporary objects, a
   new column SQLite takes only on an empty table, `DEFERRABLE INITIALLY
   DEFERRED` (`authorize`, `empty_table_needed`, `references_check`).
5. **Column order is part of the agreement**, so a new column goes last
   in `schema.sql` (`objects_compare`).
6. **One server per database**, by a lock: a deploy that starts the new
   server before it stops the old one is refused (`database_lock.zig`).
7. **No copy is made before a migration.**

And on the tools for migrations:

- **Few primitives**: `schema.sql`, `migrations/`, `reset`. SQL files,
  the same for a project in any language.
- **No `migrate down`.** The way back is a copy, or the next migration.
- **No `migrate generate`.** The developer, or their AI, writes the SQL,
  and the build proves it. An error may show the statement it asks for.
- **The build runs the whole of it**: it finds what is missing, checks
  what is written and refuses what does not agree. Only applying a
  migration to a real database is the start's, because only the server
  has that database. A wish for a new command is first answered with a
  better build error.
- **An error gives what is needed to write the fix, and not the fix**:
  what differs, where, both sides, and the table as it is, for a reader
  who is often an AI. SQL is offered only where it is one small
  statement that was proved right: the `ADD COLUMN` of a forgotten
  column, run first, and its default given to a row
  (`migration_written`). Never a guess, never a query rewritten.
