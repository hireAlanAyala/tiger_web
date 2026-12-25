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
            .{ "schema.sql", "CREATE TABLE t (at TEXT DEFAULT CURRENT_TIMESTAMP, x);\n" ++
                "INSERT INTO t (x) VALUES (1);" },
            .{ first, "CREATE TABLE t (at TEXT DEFAULT CURRENT_TIMESTAMP, x);\n" ++
                "INSERT INTO t (x) VALUES (1);" },
        },
    },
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

    const arena = arena_state.allocator();
    var built = try files_build(arena, &.{ .{ "schema.sql", items_weight }, .{ first, items } });
    var example = std.ArrayList(u8).init(arena);
    try examples.example_write(example.writer(), .schema_not_migrated);
    try testing.expect(std.mem.startsWith(u8, try built.text(arena), example.items));
}

test "a project's tables: a statement is written only when it was run and brought agreement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const columns = [_]struct { []const u8, bool }{
        // The column, and whether its ALTER TABLE is offered.
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT", true },
        .{
            "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT CHECK (note != ','), CHECK (1)",
            false,
        },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT DEFAULT ('a' || 'b')", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT NOT NULL", false },
        .{ "id TEXT PRIMARY KEY, note TEXT, name TEXT NOT NULL", false },
        .{ "id TEXT PRIMARY KEY, name TEXT NOT NULL, note TEXT, more TEXT", false },
    };
    for (columns) |case| {
        const schema = try std.fmt.allocPrint(arena, "CREATE TABLE items ({s});", .{case[0]});
        var built = try files_build(arena, &.{ .{ "schema.sql", schema }, .{ first, items } });
        const text = try built.text(arena);
        errdefer std.debug.print("{s}\n{s}", .{ case[0], text });
        try testing.expectEqual(.schema_not_migrated, built.diagnostics.errors_slice()[0].kind);
        const offered = std.mem.indexOf(u8, text, "ADD COLUMN note TEXT;") != null;
        try testing.expectEqual(case[1], offered);
        const any = std.mem.indexOf(u8, text, "-- migrations/0002") != null;
        try testing.expectEqual(case[1], any);
    }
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
