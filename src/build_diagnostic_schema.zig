//! What the build says when it refuses a project's tables
//! (`annotation_migrations.zig`): the words of every kind about
//! `schema.sql` and `migrations/`, gathered in `build_diagnostic.zig`
//! with the others. The rules and why each exists:
//! `docs/internal/decision-database.md`, and `framework/migrations.zig`
//! for the limits.

const std = @import("std");
const diagnostic = @import("build_diagnostic.zig");
const migrations = @import("framework/migrations.zig");

const Text = diagnostic.Text;

fn error_text(title: []const u8, label: []const u8, why: []const u8, help: []const u8) Text {
    return .{ .title = title, .label = label, .why = why, .help = help, .related = "" };
}

const agreement_why = "`schema.sql` makes a new database, and a database that exists is " ++
    "changed by the migrations only: after all of them it must be what `schema.sql` makes, " ++
    "or a new database and an old one would differ";
const guide = "`docs/guide/where-a-rule-goes.md`, \"Changing the tables\"";

pub const texts = .{
    .schema_not_migrated = error_text(
        "schema.sql has what no migration makes",
        "`{name}` is in schema.sql, and no migration makes it",
        agreement_why,
        "write the change as the next migration too, and leave the ones before it as they " ++
            "are. A new column goes last among its table's columns, where ALTER TABLE puts " ++
            "it. Anything else: " ++ guide,
    ),
    .migration_not_in_schema = error_text(
        "a migration makes what schema.sql does not have",
        "`{name}` is made here, and schema.sql does not have it",
        agreement_why,
        "write it in `schema.sql` too; or, if it is not wanted any more, write a new " ++
            "migration that drops it",
    ),
    .schema_object_differs = error_text(
        "schema.sql and the migrations make two different things of one name",
        "{name}",
        agreement_why ++ ". They are compared word by word: the order of the columns, " ++
            "every default and every constraint; not the comments, the white space or the " ++
            "case of a word",
        "write the change as the next migration, or copy the words from one to the other if " ++
            "they mean the same. A constraint on a table that exists needs the table made " ++
            "again: " ++ guide,
    ),
    .schema_rows_differ = error_text(
        "schema.sql and the migrations put different rows in a table",
        "the rows of `{name}` are not the same",
        agreement_why ++ ", rows included",
        "write the same INSERT, value for value, in `schema.sql` and in a migration; a " ++
            "value that is random is written as a literal",
    ),
    .schema_row_from_clock = error_text(
        "a row takes a value from the clock",
        "a row of `{name}` holds the time it was inserted",
        "the row would hold one time in a new database and another in a migrated one, and the " ++
            "build could not tell a row that was forgotten from one that was late",
        "write the value in the INSERT, as a literal, in `schema.sql` and in the migration",
    ),
    .schema_default_changes = error_text(
        "a column's default is another value each time",
        "{name}",
        "a handler's INSERT that leaves the column out would write a value no replay writes " ++
            "again, so the server refuses the INSERT when it runs",
        "take the default out, in `schema.sql` and in a migration, and give the value in the " ++
            "INSERT: `ctx.now` or `ctx.random`, as a parameter. SQLite changes no default in " ++
            "place: the table is made again, " ++ guide,
    ),
    .schema_missing = error_text(
        "migrations/ without a schema.sql",
        "there is no `schema.sql`",
        "a new database is made from `schema.sql`, which holds the tables as they are after " ++
            "every migration; it is also the one place to read them",
        "write `schema.sql` with the tables the migrations make, beside `migrations/`",
    ),
    .migrations_missing = error_text(
        "schema.sql without a migration",
        "there is no migration",
        "the database records its tables by the migrations applied to it, the first of " ++
            "which makes the first tables; without one, the next change to `schema.sql` " ++
            "would have nothing to follow",
        "copy `schema.sql` to `migrations/0001_initial.sql`",
    ),
    .migration_name = error_text(
        "a file of migrations/ that is not named as a migration",
        "not a number of four digits, `_`, a name and `.sql`",
        "the number is the order the migrations are applied in; a file the build passed over " ++
            "for its name would be a change that never reaches a database",
        std.fmt.comptimePrint(
            "name it `0002_add_weight.sql`: from 0001, lowercase letters, digits and `_`, at " ++
                "most {d} characters between the number and `.sql`. What is not a migration " ++
                "goes beside `migrations/`, not in it",
            .{migrations.label_size_max},
        ),
    ),
    .migration_number_twice = error_text(
        "two migrations have one number",
        "`{name}` has this number too",
        "the number is a migration's place in the order they are applied in, and what the " ++
            "database records; two branches that each add a migration often take the same",
        "give the one that has not been deployed the next free number. A development " ++
            "database that has it already is made again with `tiger-web schema --db=<path> " ++
            "reset`",
    ),
    .migration_number_missing = error_text(
        "a migration's number leaves a gap",
        "{name} is missing before it",
        "a database is behind or ahead by a count, so the numbers run from 0001 with none " ++
            "missing; a gap is most often a file that was deleted or not committed",
        "bring the missing file back, or, if this one was never deployed, give it the " ++
            "missing number",
    ),
    .migration_empty = error_text(
        "a file of the project's tables with no statement in it",
        "nothing but comments and white space",
        "a migration is recorded as applied and never run again: one saved before it was " ++
            "written would be recorded empty",
        "write its SQL, or delete the file until it is written",
    ),
    .migration_refused_sql = error_text(
        "a statement a migration may not hold",
        "SQLite's words: {name}",
        "each migration is one transaction with its record in the database, so it may not " ++
            "begin, commit or roll back one, nor ATTACH a file; it may not run a PRAGMA, " ++
            "which would outlive it, make a temporary table, or touch a name that begins " ++
            "with `tiger_web_`, which are the framework's",
        "take the statement out. The framework begins and commits the transaction, and turns " ++
            "the check of foreign keys off for a migration and on after it",
    ),
    .migration_needs_empty_table = error_text(
        "a column SQLite adds only to an empty table",
        "SQLite's words: {name}",
        "the statement works here, where the tables have no rows, and fails on a database " ++
            "that has some: every row there needs a value for the new column, and SQLite " ++
            "takes only a constant for it",
        "give the column a constant DEFAULT (`DEFAULT 0`, `DEFAULT ''`), leave NOT NULL out, " ++
            "or make the table again with the rows' values written by the migration: " ++ guide,
    ),
    .migration_failed = error_text(
        "SQLite cannot run a statement of the project's tables",
        "SQLite's words: {name}",
        "the build runs `schema.sql`, and the migrations one after the other, on empty " ++
            "databases in memory, as a server does when it starts; this one stopped there",
        "correct the statement. A table that is made again is made under a new name, filled, " ++
            "and renamed last, and a view that reads it is dropped first and made again " ++
            "after: " ++ guide,
    ),
    .foreign_key_no_parent = error_text(
        "a REFERENCES names a table that is not there",
        "schema.sql makes no table `{name}`",
        "the server checks foreign keys: every write to this table would fail",
        "correct the table's name, or make the table",
    ),
    .foreign_key_deferred = error_text(
        "a foreign key checked only at the end of the transaction",
        "checked at the COMMIT, not at the write",
        "a row that breaks it would fail the COMMIT and not its own statement, after the " ++
            "operation is in the server's log, and a COMMIT that fails stops the server: one " ++
            "bad request would take it down",
        "leave `DEFERRABLE INITIALLY DEFERRED` out, and write the parent's row before the " ++
            "child's",
    ),
    .schema_file_too_large = error_text(
        "a file of the project's tables is too large",
        std.fmt.comptimePrint("more than {d} bytes", .{migrations.file_size_max}),
        "the files are compiled into the server, and each migration is one transaction that " ++
            "a start waits for",
        "keep the tables and the changes to their rows here; load data with a worker",
    ),
    .migrations_too_large = error_text(
        "the migrations are too large together",
        std.fmt.comptimePrint(
            "with this one they and schema.sql pass {d} bytes",
            .{migrations.total_size_max},
        ),
        "every one of them is compiled into the server",
        "load data with a worker, not with a migration",
    ),
    .migrations_too_many = error_text(
        "too many files in migrations/",
        std.fmt.comptimePrint(
            "more than {d} migrations, or a directory of something else",
            .{migrations.migrations_max},
        ),
        "every migration is compiled into the server and run by every build, and the build " ++
            "stops at a bound",
        "keep nothing but the migrations in `migrations/`",
    ),
    .migrations_not_directory = error_text(
        "`migrations` cannot be read as a directory",
        "the system refused: {name}",
        "the build reads the project's migrations from it; it follows no link, which may lead " ++
            "outside the project",
        "make `migrations` a directory of the project and put the migrations in it",
    ),
    .schema_file_unreadable = error_text(
        "a file of the project's tables the build cannot read",
        "the system refused: {name}",
        "a migration the build left out would be a change that never reaches a database",
        "let the build read the file (its permissions), or put the file itself where a link " ++
            "leads nowhere",
    ),
};
