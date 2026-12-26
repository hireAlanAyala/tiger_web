//! Tests of `annotation_migrations.zig`: a project's `schema.sql` and
//! `migrations/` on disk, read and checked as `tiger-web build` does,
//! with each mistake the build refuses; and both shops of this
//! repository, whose two ways of making a database agree.

const std = @import("std");
const testing = std.testing;

const annotation_migrations = @import("annotation_migrations.zig");
const diagnostic = @import("build_diagnostic.zig");
const examples = @import("build_diagnostic_examples.zig");
const migrations = @import("framework/migrations.zig");

const Kind = diagnostic.Kind;
const File = struct { []const u8, []const u8 };

const items = "CREATE TABLE items (\n  id TEXT PRIMARY KEY,\n  name TEXT NOT NULL\n);\n";
const items_weight = "CREATE TABLE items (\n  id TEXT PRIMARY KEY,\n  name TEXT NOT NULL,\n" ++
    "  weight INTEGER NOT NULL DEFAULT 0\n);\n";
const first = "migrations/0001_initial.sql";
const second = "migrations/0002_add_weight.sql";
const add_weight = "ALTER TABLE items ADD COLUMN weight INTEGER NOT NULL DEFAULT 0;\n";

const defaults_two = "CREATE TABLE a (x, y DEFAULT CURRENT_TIMESTAMP);\n" ++
    "CREATE TABLE b (x DEFAULT 1, z DEFAULT (random() % 6));\n";
const defaults_same = "CREATE TABLE a (t DEFAULT 'now', b DEFAULT (date('2026-12-25')), " ++
    "c DEFAULT \"current_time\", d DEFAULT (abs(-1)), e DEFAULT -1, f DEFAULT TRUE, " ++
    "g DEFAULT NULL, h DEFAULT x'00', i DEFAULT word);\n";

/// A project whose one column has this default, and what is said of it.
fn default_refused(comptime default: []const u8, comptime says: []const u8) Case {
    const schema = "CREATE TABLE t (x, at DEFAULT " ++ default ++ ");\n";
    return .{
        .kinds = &.{.schema_default_changes},
        .files = &.{ .{ "schema.sql", schema }, .{ first, schema } },
        .says = "the default of `t.at` " ++ says,
    };
}

const Built = struct {
    diagnostics: diagnostic.List = .{},
    files: std.ArrayList(diagnostic.File),
    input: annotation_migrations.Input = .none,

    fn text(built: *Built, arena: std.mem.Allocator) ![]const u8 {
        var out = std.ArrayList(u8).init(arena);
        try diagnostic.write(out.writer(), built.files.items, &built.diagnostics, 0);
        return out.items;
    }
};

/// The build of a project with these files, as `annotation_scanner.scan`
/// has it done.
fn build(arena: std.mem.Allocator, project: std.fs.Dir) !Built {
    var built: Built = .{ .files = std.ArrayList(diagnostic.File).init(arena) };
    built.input = try annotation_migrations.read(
        arena,
        &built.diagnostics,
        &built.files,
        project,
        "",
    );
    if (built.diagnostics.errors_total > 0) return built;
    const tables = try annotation_migrations.check(
        arena,
        &built.diagnostics,
        &built.files,
        built.input,
        "",
    );
    if (tables) |made| made.made.close();
    return built;
}

fn files_build(arena: std.mem.Allocator, files: []const File) !Built {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |parent| try tmp.dir.makePath(parent);
        try tmp.dir.writeFile(.{ .sub_path = file[0], .data = file[1] });
    }
    return build(arena, tmp.dir);
}

const Case = struct {
    kinds: []const Kind,
    files: []const File,
    /// What the refusal says of this project, when the kind alone does
    /// not show that the right thing was found.
    says: []const u8 = "",
};

const cases = [_]Case{
    // Nothing wrong.
    .{ .kinds = &.{}, .files = &.{} },
    .{ .kinds = &.{}, .files = &.{ .{ "schema.sql", items }, .{ first, items } } },
    .{ .kinds = &.{}, .files = &.{
        .{ "schema.sql", items_weight }, .{ first, items }, .{ second, add_weight },
    } },
    .{ .kinds = &.{}, .files = &.{
        .{ "schema.sql", items },
        .{ first, "create table \"items\" (id text primary key, -- the id\n NAME text not null)" },
        .{ "migrations/.0002_add_weight.sql.swp", "an editor's" },
    } },
    // The agreement.
    .{
        .kinds = &.{.schema_not_migrated},
        .files = &.{ .{ "schema.sql", items_weight }, .{ first, items } },
        .says = "          -- migrations/0002_add_items_weight.sql\n" ++
            "          ALTER TABLE items ADD COLUMN weight INTEGER NOT NULL DEFAULT 0;\n",
    },
    .{
        .kinds = &.{.migration_not_in_schema},
        .files = &.{ .{ "schema.sql", items }, .{ first, items }, .{ second, add_weight } },
        .says = " --> migrations/0002_add_weight.sql:1:30\n",
    },
    .{
        .kinds = &.{.schema_object_differs},
        .files = &.{
            .{ "schema.sql", items },
            .{ first, "CREATE TABLE items (id TEXT PRIMARY KEY, name TEXT NOT NULL " ++
                "CHECK (name != ''));" },
        },
        .says = " --> schema.sql:4:1\n  |\n3 |   name TEXT NOT NULL\n4 | );\n" ++
            "  | ^ `)` here, `CHECK` after the migrations\n",
    },
    // The same columns, one after the other the other way.
    .{
        .kinds = &.{.schema_object_differs},
        .files = &.{
            .{ "schema.sql", "CREATE TABLE items (id TEXT PRIMARY KEY, " ++
                "weight INTEGER NOT NULL DEFAULT 0, name TEXT NOT NULL);" },
            .{ first, items },
            .{ second, add_weight },
        },
        .says = "`weight` here, `name` after the migrations",
    },
    .{
        .kinds = &.{ .schema_not_migrated, .migration_not_in_schema },
        .files = &.{
            .{ "schema.sql", items ++ "CREATE INDEX by_name ON items (name);" },
            .{ first, items ++ "CREATE INDEX by_names ON items (name);" },
        },
    },
    .{
        .kinds = &.{.schema_rows_differ},
        .files = &.{
            .{ "schema.sql", items ++ "INSERT INTO items VALUES ('a', 'one');" },
            .{ first, items ++ "INSERT INTO items VALUES ('a', 'two');" },
        },
    },
    // One value of two types.
    .{
        .kinds = &.{.schema_rows_differ},
        .files = &.{
            .{ "schema.sql", "CREATE TABLE t (x); INSERT INTO t VALUES (1);" },
            .{ first, "CREATE TABLE t (x); INSERT INTO t VALUES ('1');" },
        },
    },
    .{
        .kinds = &.{.schema_row_from_clock},
        .files = &.{
            .{ "schema.sql", "CREATE TABLE t (at TEXT, x);\n" ++
                "INSERT INTO t VALUES (CURRENT_TIMESTAMP, 1);" },
            .{ first, "CREATE TABLE t (at TEXT, x);\n" ++
                "INSERT INTO t VALUES (CURRENT_TIMESTAMP, 1);" },
        },
    },
    // A default, by each of its functions, named or given the time.
    default_refused("CURRENT_TIMESTAMP", "reads the clock"),
    default_refused("current_date", "reads the clock"),
    default_refused("CURRENT_TIME", "reads the clock"),
    default_refused("(datetime('now'))", "reads the clock"),
    default_refused("(unixepoch() * 1000)", "reads the clock"),
    default_refused("(strftime('%s', 'no' || 'w') -- the time\n)", "reads the clock"),
    default_refused("(random())", "draws randomness"),
    default_refused("(lower(hex(randomblob(16))))", "draws randomness"),
    // Every column of every table is read.
    .{
        .kinds = &.{ .schema_default_changes, .schema_default_changes },
        .files = &.{
            .{ "schema.sql", defaults_two }, .{ first, defaults_two },
        },
        .says = "the default of `b.z` draws randomness",
    },
    // One that is the same each time, or a text.
    .{ .kinds = &.{}, .files = &.{
        .{ "schema.sql", defaults_same }, .{ first, defaults_same },
    } },
    // The files.
    .{ .kinds = &.{.schema_missing}, .files = &.{.{ first, items }} },
    .{ .kinds = &.{.migrations_missing}, .files = &.{.{ "schema.sql", items }} },
    .{ .kinds = &.{.migration_name}, .files = &.{
        .{ "schema.sql", items }, .{ first, items }, .{ "migrations/add.sql", add_weight },
    } },
    .{ .kinds = &.{.migration_name}, .files = &.{
        .{ "schema.sql", items }, .{ first, items }, .{ "migrations/0000_a.sql", add_weight },
    } },
    .{
        .kinds = &.{.migration_number_twice},
        .files = &.{
            .{ "schema.sql", items_weight },
            .{ first, items },
            .{ "migrations/0002_add_color.sql", add_weight },
            .{ second, add_weight },
        },
        .says = "`0002_add_color.sql` has this number too",
    },
    .{
        .kinds = &.{.migration_number_missing},
        .files = &.{
            .{ "schema.sql", items_weight },
            .{ first, items },
            .{ "migrations/0003_add_weight.sql", add_weight },
        },
        .says = "0002 is missing before it",
    },
    .{ .kinds = &.{.migration_empty}, .files = &.{
        .{ "schema.sql", items }, .{ first, items }, .{ second, "-- later\n" },
    } },
    .{ .kinds = &.{.schema_file_too_large}, .files = &.{
        .{ "schema.sql", items },
        .{ first, items },
        .{ second, "-" ** (migrations.file_size_max + 1) },
    } },
    .{ .kinds = &.{.migrations_too_large}, .files = &.{
        .{ "schema.sql", items },
        .{ first, items ++ large },
        .{ "migrations/0002_a.sql", items ++ large },
        .{ "migrations/0003_a.sql", items ++ large },
        .{ "migrations/0004_a.sql", items ++ large },
        .{ "migrations/0005_a.sql", items ++ large },
    } },
    .{ .kinds = &.{.migrations_not_directory}, .files = &.{
        .{ "schema.sql", items }, .{ "migrations", items },
    } },
    // The SQL.
    .{
        .kinds = &.{.migration_refused_sql},
        .files = &.{
            .{ "schema.sql", items_weight },
            .{ first, items },
            .{ second, "BEGIN;\n" ++ add_weight ++ "COMMIT;\n" },
        },
        .says = " --> migrations/0002_add_weight.sql:1:1\n",
    },
    .{
        .kinds = &.{.migration_needs_empty_table},
        .files = &.{
            .{ "schema.sql", items_weight },
            .{ first, items },
            .{ second, "\nALTER TABLE items ADD COLUMN weight INTEGER NOT NULL;\n" },
        },
        .says = " --> migrations/0002_add_weight.sql:2:1\n",
    },
    .{
        .kinds = &.{.migration_failed},
        .files = &.{
            .{ "schema.sql", items },
            .{ first, items },
            .{ second, "ALTER TABLE itens ADD COLUMN weight INTEGER;\n" },
        },
        .says = "no such table: itens",
    },
    // Two databases, each with a mistake: both are said.
    .{ .kinds = &.{ .migration_refused_sql, .migration_failed }, .files = &.{
        .{ "schema.sql", "PRAGMA foreign_keys = ON;" }, .{ first, "SELEC 1;" },
    } },
    .{
        .kinds = &.{.foreign_key_no_parent},
        .files = &.{
            .{ "schema.sql", "CREATE TABLE lines (item TEXT REFERENCES itens (id));" },
            .{ first, "CREATE TABLE lines (item TEXT REFERENCES itens (id));" },
        },
        .says = " --> schema.sql:1:42\n",
    },
    // A column of the parent's that is not unique.
    .{
        .kinds = &.{ .migration_failed, .migration_failed },
        .files = &.{
            .{ "schema.sql", items ++ "CREATE TABLE l (n TEXT REFERENCES items (name));" },
            .{ first, items ++ "CREATE TABLE l (n TEXT REFERENCES items (name));" },
        },
        .says = "foreign key mismatch",
    },
    .{
        .kinds = &.{.foreign_key_deferred},
        .files = &.{ .{ "schema.sql", items ++ deferred }, .{ first, items ++ deferred } },
    },
};

const large = "--" ++ "x" ** (900 * 1024);
const deferred = "CREATE TABLE lines (item TEXT REFERENCES items (id) " ++
    "DEFERRABLE INITIALLY DEFERRED);";

test "a project's tables: what the build refuses, and what it does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    for (&cases, 0..) |*case, index| {
        var built = try files_build(arena, case.files);
        const text = try built.text(arena);
        errdefer std.debug.print("case {d}:\n{s}", .{ index, text });
        const errors = built.diagnostics.errors_slice();
        try testing.expectEqual(case.kinds.len, errors.len);
        // Sorted by place in the text: compared as a set.
        for (case.kinds) |kind| {
            for (errors) |*said| {
                if (said.kind == kind) break;
            } else return error.TestUnexpectedResult;
        }
        try testing.expect(std.mem.indexOf(u8, text, case.says) != null);
    }
}

test "a project's tables: every kind has a project above, or a test of its own" {
    // The two a count or the system refuses.
    const elsewhere = [_]Kind{ .migrations_too_many, .schema_file_unreadable };
    for (std.enums.values(Kind)) |kind| {
        if (@import("build_diagnostic_examples_schema.zig").example(kind) == null) continue;
        const covered = for (&cases) |*case| {
            if (std.mem.indexOfScalar(Kind, case.kinds, kind) != null) break true;
        } else std.mem.indexOfScalar(Kind, &elsewhere, kind) != null;
        errdefer std.debug.print("{s}\n", .{@tagName(kind)});
        try testing.expect(covered);
    }
}

test "a project's tables: the words of the guide are the build's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const since = "CREATE TABLE plans (\n  name TEXT PRIMARY KEY,\n" ++
        "  since TEXT DEFAULT CURRENT_TIMESTAMP\n);\n";
    const plans = "CREATE TABLE plans (name TEXT PRIMARY KEY, seats INTEGER);\n";
    const projects = [_]struct { Kind, []const File }{
        .{ .schema_not_migrated, &.{ .{ "schema.sql", items_weight }, .{ first, items } } },
        .{ .schema_object_differs, &.{
            .{ "schema.sql", "CREATE TABLE items (\n  id TEXT PRIMARY KEY,\n" ++
                "  name TEXT NOT NULL CHECK (name != '')\n);\n" },
            .{ first, items },
        } },
        .{ .schema_rows_differ, &.{
            .{ "schema.sql", plans ++ "INSERT INTO plans VALUES ('free', 3);\n" },
            .{ first, plans ++ "INSERT INTO plans VALUES ('free', 2);\n" },
        } },
        .{ .schema_default_changes, &.{ .{ "schema.sql", since }, .{ first, since } } },
    };
    const arena = arena_state.allocator();
    for (projects) |project| {
        var built = try files_build(arena, project[1]);
        const text = try built.text(arena);
        var example = std.ArrayList(u8).init(arena);
        try examples.example_write(example.writer(), project[0]);
        errdefer std.debug.print("{s}\n{s}\n", .{ text, example.items });
        try testing.expect(std.mem.startsWith(u8, text, example.items));
    }
}

/// What a build says of a table, or an index, or a row, that differs.
const Difference = struct {
    kind: Kind = .schema_object_differs,
    schema: []const u8,
    initial: []const u8,
    second: []const u8 = "SELECT 1;",
    says: []const []const u8,
    never: []const u8 = "never said",
};

const long = "x" ** 200;
const wide = "CREATE TABLE w (k, a, b, c, d, e, f, g, h);\n";
const differences = [_]Difference{
    // A word in the middle of a line, and the migration that wrote it.
    .{
        .schema = "-- The items.\nCREATE TABLE items (id TEXT, n INTEGER DEFAULT 1);",
        .initial = "CREATE TABLE items (id TEXT);",
        .second = "ALTER TABLE items ADD COLUMN n INTEGER DEFAULT 2;",
        .says = &.{
            " --> schema.sql:2:48\n",
            "^ `1` here, `2` after the migrations\n",
            "`items` as the migrations leave it, last changed by 0002_add_weight.sql:\n" ++
                "          CREATE TABLE items (id TEXT, n INTEGER DEFAULT 2)\n" ++
                "                                                         ^\n",
        },
    },
    // One that ends before the other, each way.
    .{
        .schema = "CREATE TABLE a (b TEXT) STRICT;",
        .initial = "CREATE TABLE a (b TEXT);",
        .says = &.{
            ":1:25\n",
            "`STRICT` here, the end after the migrations",
            "last changed by 0001_initial.sql:\n          CREATE TABLE a (b TEXT)\n" ++
                "                                 ^\n",
        },
    },
    .{
        .schema = "CREATE TABLE a (b TEXT);",
        .initial = "CREATE TABLE a (b TEXT) STRICT;",
        .says = &.{ ":1:23\n", "the end here, `STRICT` after the migrations" },
    },
    // Before the name: SQLite keeps no other word there.
    .{
        .schema = "CREATE TABLE a (b);\nCREATE UNIQUE INDEX by_b ON a (b);",
        .initial = "CREATE TABLE a (b);\nCREATE INDEX by_b ON a (b);",
        .says = &.{ ":2:21\n", "`UNIQUE` here, `INDEX` after the migrations" },
    },
    // A table of one, a view of the other.
    .{
        .schema = "CREATE TABLE a (b); CREATE TABLE v (b);",
        .initial = "CREATE TABLE a (b); CREATE VIEW v AS SELECT b FROM a;",
        .says = &.{"`TABLE` here, `VIEW` after the migrations"},
    },
    // Two long texts that differ far from where they start.
    .{
        .schema = "CREATE TABLE a (b DEFAULT '" ++ long ++ "one');",
        .initial = "CREATE TABLE a (b DEFAULT '" ++ long ++ "two');",
        .says = &.{"xone'` here, `..."},
        .never = "x" ** 161,
    },
    // SQL of many lines: those around the word.
    .{
        .schema = "CREATE TABLE a (" ++ checks ++ " z DEFAULT 1\n);",
        .initial = "CREATE TABLE a (" ++ checks ++ " z DEFAULT 2\n);",
        .says = &.{
            "last changed by 0001_initial.sql:\n           ...\n",
            "            z DEFAULT 2\n                      ^\n           )\n",
        },
        .never = "(1)",
    },
    // A row of one key, both sides of it, and how many more there are.
    .{
        .kind = .schema_rows_differ,
        .schema = wide ++ "INSERT INTO w (k, a, h) VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3);",
        .initial = wide ++ "INSERT INTO w (k, a, h) VALUES (1, 1, 1), (2, 2, 7), (4, 4, 4);",
        .says = &.{
            "          schema.sql makes:     k = 2, h = 2\n" ++
                "          the migrations make: k = 2, h = 7\n" ++
                "          rows only schema.sql makes: 2; only the migrations: 2\n",
        },
    },
    // A row that one side does not have.
    .{
        .kind = .schema_rows_differ,
        .schema = "CREATE TABLE t (id, n); INSERT INTO t VALUES ('a', NULL);",
        .initial = "CREATE TABLE t (id, n);",
        .says = &.{"schema.sql makes:     id = 'a', n = NULL\n" ++
            "          the migrations make: no such row\n" ++
            "          rows only schema.sql makes: 1; only the migrations: 0\n"},
    },
    .{
        .kind = .schema_rows_differ,
        .schema = "CREATE TABLE t (id, n); INSERT INTO t VALUES ('a', 1);",
        .initial = "CREATE TABLE t (id, n); INSERT INTO t VALUES ('a', 1), ('a', 1);",
        .says = &.{"schema.sql makes:     no such row\n" ++
            "          the migrations make: id = 'a', n = 1\n"},
    },
    // Long values: the part that differs.
    .{
        .kind = .schema_rows_differ,
        .schema = "CREATE TABLE t (id, n);\n\nINSERT INTO t VALUES (1, '" ++ long ++ "one');",
        .initial = "CREATE TABLE t (id, n);\n\nINSERT INTO t VALUES (1, '" ++ long ++ "two');",
        .says = &.{ "id = 1, n = ...x", "xone'\n", "xtwo'\n" },
        .never = "x" ** 41,
    },
    // Not cut within a character.
    .{
        .kind = .schema_rows_differ,
        .schema = "CREATE TABLE t (id); INSERT INTO t VALUES ('" ++ "\u{e9}" ** 60 ++ "');",
        .initial = "CREATE TABLE t (id);",
        .says = &.{"schema.sql makes:     id = '" ++ "\u{e9}" ** 19 ++ "...\n"},
    },
    // On one line.
    .{
        .kind = .schema_rows_differ,
        .schema = "CREATE TABLE t (id); INSERT INTO t VALUES ('a\nb');",
        .initial = "CREATE TABLE t (id);",
        .says = &.{"schema.sql makes:     id = 'a\\nb'\n"},
    },
    // Many columns.
    .{
        .kind = .schema_rows_differ,
        .schema = wide ++ "INSERT INTO w VALUES (1, 2, 3, 4, 5, 6, 7, 8, 9);",
        .initial = wide,
        .says = &.{"k = 1, a = 2, b = 3, c = 4, d = 5, e = 6, and 3 more columns\n"},
    },
};
const checks = "\n b CHECK (1),\n" ++ " -- a line\n" ** 20;

test "a project's tables: what differs is shown, from both sides, and bounded" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    for (&differences, 0..) |*case, index| {
        var built = try files_build(arena, &.{
            .{ "schema.sql", case.schema }, .{ first, case.initial }, .{ second, case.second },
        });
        const text = try built.text(arena);
        errdefer std.debug.print("case {d}:\n{s}", .{ index, text });
        const errors = built.diagnostics.errors_slice();
        try testing.expectEqual(@as(usize, 1), errors.len);
        try testing.expectEqual(case.kind, errors[0].kind);
        for (case.says) |says| {
            errdefer std.debug.print("not said: {s}\n", .{says});
            try testing.expect(std.mem.indexOf(u8, text, says) != null);
        }
        try testing.expect(std.mem.indexOf(u8, text, case.never) == null);
    }
}

test "a project's tables: a statement is written only when it was run and brought agreement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const note = "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT ";
    const columns = [_]struct { []const u8, bool }{
        // The column, and whether its ALTER TABLE is offered.
        .{ note, true },
        .{
            "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT CHECK (note != ','), CHECK (1)",
            false,
        },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT DEFAULT ('a' || 'b')", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT NOT NULL", false },
        // What SQLite adds to no table, or only to one without rows.
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT DEFAULT CURRENT_TIMESTAMP", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT DEFAULT (datetime('now'))", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT NOT NULL DEFAULT NULL", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT UNIQUE", false },
        .{ "id TEXT, name TEXT NOT NULL, note TEXT PRIMARY KEY", false },
        .{ note ++ "DEFAULT 'a' REFERENCES items (id)", false },
        .{ note ++ "DEFAULT 'a' CHECK (note != 'a')", false },
        .{ note ++ "NOT NULL DEFAULT '' CHECK (name != note)", false },
        .{ note ++ "REFERENCES items (id)", true },
        .{ note ++ "NOT NULL DEFAULT 'a' CHECK (note != '')", true },
        .{ "id TEXT PRIMARY KEY, note TEXT, name TEXT NOT NULL", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT, more TEXT", false },
    };
    for (columns) |case| {
        const schema = try std.fmt.allocPrint(arena, "CREATE TABLE items ({s});", .{case[0]});
        var built = try files_build(arena, &.{ .{ "schema.sql", schema }, .{ first, items } });
        const text = try built.text(arena);
        errdefer std.debug.print("{s}\n{s}", .{ case[0], text });
        try testing.expectEqual(.schema_not_migrated, built.diagnostics.errors_slice()[0].kind);
        const offered = std.mem.indexOf(u8, text, "ALTER TABLE items ADD COLUMN note") != null;
        try testing.expectEqual(case[1], offered);
        const any = std.mem.indexOf(u8, text, "-- migrations/0002") != null;
        try testing.expectEqual(case[1], any);
    }
}

test "a project's tables: a column with a parent by default is not written for a developer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    // The row its default names is there, in this database: in one that
    // exists it may have been deleted.
    const arena = arena_state.allocator();
    const row = "INSERT INTO items (id, name) VALUES ('a', 'one');\n";
    var built = try files_build(arena, &.{
        .{ "schema.sql", "CREATE TABLE items (id TEXT PRIMARY KEY, name TEXT NOT NULL, " ++
            "note TEXT DEFAULT 'a' REFERENCES items (id));\n" ++ row },
        .{ first, items ++ row },
    });
    const text = try built.text(arena);
    errdefer std.debug.print("{s}\n", .{text});
    try testing.expectEqual(.schema_not_migrated, built.diagnostics.errors_slice()[0].kind);
    try testing.expect(std.mem.indexOf(u8, text, "ADD COLUMN") == null);
}

test "a project's tables: too many files, and one that cannot be read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(.{ .sub_path = "schema.sql", .data = items });
    try tmp.dir.makeDir("migrations");
    // A link that leads nowhere.
    try tmp.dir.symLink("absent.sql", first, .{});
    var unreadable = try build(arena, tmp.dir);
    const errors = unreadable.diagnostics.errors_slice();
    try testing.expectEqual(@as(usize, 1), errors.len);
    try testing.expectEqual(.schema_file_unreadable, errors[0].kind);

    try tmp.dir.deleteFile(first);
    for (1..migrations.migrations_max + 2) |number| {
        const path = try std.fmt.allocPrint(arena, "migrations/{d:0>4}_a.sql", .{number});
        try tmp.dir.writeFile(.{ .sub_path = path, .data = "SELECT 1;" });
    }
    var many = try build(arena, tmp.dir);
    try testing.expectEqual(@as(u32, 1), many.diagnostics.errors_total);
    try testing.expectEqual(.migrations_too_many, many.diagnostics.errors_slice()[0].kind);

    // One fewer is a project's right.
    try tmp.dir.writeFile(.{ .sub_path = "schema.sql", .data = "SELECT 1;" });
    try tmp.dir.deleteFile(try std.fmt.allocPrint(arena, "migrations/{d:0>4}_a.sql", .{
        migrations.migrations_max + 1,
    }));
    const most = try build(arena, tmp.dir);
    try testing.expectEqual(@as(u32, 0), most.diagnostics.errors_total);
    try testing.expectEqual(@as(usize, migrations.migrations_max), most.input.migrations.?.len);
}

test "SQL by its tokens: what is one, and what is two" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const same = [_][2][]const u8{
        .{ "CREATE TABLE a (b TEXT)", "create  table\n\"a\" ( [b] text )" },
        .{ "CREATE TABLE a (b TEXT)", "CREATE TABLE a (b /* one */ TEXT -- two\n)" },
        .{ "CREATE TABLE a (`b` TEXT)", "CREATE TABLE A (B TEXT)" },
    };
    const different = [_][2][]const u8{
        .{ "CREATE TABLE a (b TEXT)", "CREATE TABLE a (b TEXT, c TEXT)" },
        .{ "CREATE TABLE a (b, c)", "CREATE TABLE a (c, b)" },
        .{ "CREATE TABLE a (b DEFAULT 'X')", "CREATE TABLE a (b DEFAULT 'x')" },
        .{ "CREATE TABLE a (b DEFAULT 'x y')", "CREATE TABLE a (b DEFAULT 'x  y')" },
        .{ "CREATE TABLE a (b DEFAULT 'it''s')", "CREATE TABLE a (b DEFAULT 'it')" },
        .{ "CREATE TABLE a (b DEFAULT '-- c')", "CREATE TABLE a (b DEFAULT '')" },
        .{ "CREATE TABLE a (b DEFAULT 1)", "CREATE TABLE a (b DEFAULT 10)" },
        .{ "CREATE TABLE a (b DEFAULT 1.5)", "CREATE TABLE a (b DEFAULT 1.50)" },
        .{ "CREATE TABLE a (b CHECK (b > 0))", "CREATE TABLE a (b CHECK (b >= 0))" },
        .{ "CREATE TABLE a (b TEXT)", "CREATE TABLE a (b 'TEXT')" },
        // A word SQLite gives a meaning, and the same in quotes.
        .{
            "CREATE TABLE a (b DEFAULT current_time)",
            "CREATE TABLE a (b DEFAULT \"current_time\")",
        },
        .{ "CREATE TABLE a (b DEFAULT TRUE)", "CREATE TABLE a (b DEFAULT \"TRUE\")" },
    };
    for (same) |pair| {
        errdefer std.debug.print("{s}\n{s}\n", .{ pair[0], pair[1] });
        try testing.expect(try annotation_migrations.tokens_same(arena, pair[0], pair[1]));
    }
    for (different) |pair| {
        errdefer std.debug.print("{s}\n{s}\n", .{ pair[0], pair[1] });
        try testing.expect(!try annotation_migrations.tokens_same(arena, pair[0], pair[1]));
        try testing.expect(!try annotation_migrations.tokens_same(arena, pair[1], pair[0]));
    }
}

test "a project's tables: the files beside the project file are this build's only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_dir = try tmp.dir.realpathAlloc(arena, ".");
    try tmp.dir.makeDir("schema");
    try tmp.dir.writeFile(.{ .sub_path = "schema/0009_gone.sql", .data = "SELECT 1;" });
    const built = try files_build(arena, &.{ .{ "schema.sql", items }, .{ first, items } });
    try annotation_migrations.write(arena, out_dir, built.input);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile("schema/0009_gone.sql"));
    for ([_][]const u8{ "schema/schema.sql", "schema/0001_initial.sql" }) |path| {
        try testing.expectEqualStrings(items, try tmp.dir.readFileAlloc(arena, path, 1024));
    }
    // A project that has no tables any more.
    try annotation_migrations.write(arena, out_dir, .none);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile("schema"));
    try testing.expectEqualStrings("", try annotation_migrations.project_text(arena, .none));
}

test "a project's tables: both shops of this repository agree with their migrations" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    for ([_][]const u8{ "examples/ecommerce-zig/storage", "examples/ecommerce-ts" }) |path| {
        var project = try std.fs.cwd().openDir(path, .{});
        defer project.close();

        var built = try build(arena, project);
        errdefer std.debug.print("{s}\n", .{built.text(arena) catch ""});
        try testing.expectEqual(@as(u32, 0), built.diagnostics.errors_total);
        try testing.expect(built.input.migrations.?.len > 0);
    }
}
