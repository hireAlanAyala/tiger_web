//! Migrations fuzzer: a project's history of random migrations, and
//! starts of its builds on one database, by the functions a server
//! calls (`framework/migrations.zig`), against an oracle.
//!
//! The oracle is a second database in memory, given each script and
//! each row by SQLite alone: no record, no transaction, no checks. After
//! every start that is let through, the two must hold the same tables
//! and the same rows. The model beside it is one number, the last
//! migration applied, and the rules of the design:
//!
//! - an older database is brought to the build, one migration at a time;
//! - a newer one, one whose migration was changed since, one whose
//!   tables or record were changed by hand and one with a row whose
//!   reference names nothing are refused, with the files' bytes as they
//!   were;
//! - a migration that fails leaves the ones before it, and nothing of
//!   itself;
//! - a process that dies at any step of a migration (`migrations.Stop`)
//!   leaves the database before that migration or after it. The files
//!   are copied at the step, as the death would leave them, and the next
//!   start is on the copy.

const std = @import("std");
const assert = std.debug.assert;
const paths = @import("framework/testing/paths.zig");
const migrations = @import("framework/migrations.zig");
const sqlite = @import("framework/sqlite.zig");
const c = sqlite.c;
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const PRNG = @import("stdx").PRNG;

/// No schema of its own: each start is given one.
const Storage = @import("framework/storage.zig").SqliteStorageType(null);

const log = std.log.scoped(.fuzz);

/// A history long enough for a build several migrations ahead, and
/// short enough that a project ends and another begins.
const history_max = 10;
const tables_max = 5;
const columns_max = 6;

const Stats = struct {
    projects: u64 = 0,
    starts: u64 = 0,
    created: u64 = 0,
    applied: u64 = 0,
    nothing: u64 = 0,
    newer: u64 = 0,
    changed: u64 = 0,
    renamed: u64 = 0,
    failed: u64 = 0,
    tampered: u64 = 0,
    orphans: u64 = 0,
    record_damaged: u64 = 0,
    rebuilt: u64 = 0,
    deaths: std.enums.EnumArray(migrations.Stop, u64) = .initFill(0),
};

/// A table as the migrations so far leave it: what a later one may do to
/// it, and the text a rebuild needs.
const Table = struct {
    number: u32,
    columns: [columns_max]Column,
    columns_count: u8,
    parent: ?u32,

    const Column = struct { number: u32, default: u32, checked: bool };
};

const Tables = struct {
    list: [tables_max]Table = undefined,
    count: u8 = 0,

    fn slice(tables: *Tables) []Table {
        return tables.list[0..tables.count];
    }

    fn parent_of_any(tables: *Tables, number: u32) bool {
        for (tables.slice()) |*table| if (table.parent == number) return true;
        return false;
    }
};

const Project = struct {
    arena: std.mem.Allocator,
    prng: *PRNG,
    stats: *Stats,
    db_path: [:0]const u8,
    wal_path: [:0]const u8,
    oracle: *c.sqlite3,

    history: [history_max]migrations.Migration = undefined,
    history_count: u16 = 0,
    /// The tables after the last migration of `history`.
    tables: Tables = .{},
    /// Names are never used twice.
    names: u32 = 0,

    /// The last migration the database holds, 0 for a new one.
    applied: u16 = 0,

    fn schema(project: *Project, count: u16) !migrations.Schema {
        assert(count <= project.history_count);
        if (count == 0) return migrations.Schema.empty;
        // What the build proves of schema.sql, that it makes what the
        // migrations make, holds of their texts one after the other.
        var sql = std.ArrayList(u8).init(project.arena);
        for (project.history[0..count]) |*migration| try sql.appendSlice(migration.sql);
        return .{
            .sql = sql.items,
            .digest = migrations.digest_of(sql.items),
            .migrations = try project.arena.dupe(migrations.Migration, project.history[0..count]),
        };
    }
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    comptime assert(sqlite.test_hooks);
    const events_max = args.events_max orelse 5_000;
    var prng = PRNG.from_seed(args.seed);

    var dir_buf: [paths.path_max]u8 = undefined;
    const dir = paths.temporary_seeded(&dir_buf, "migrations_fuzz", args.seed, "");
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    defer std.fs.cwd().deleteTree(dir) catch {};

    var stats: Stats = .{};
    var events: usize = 0;
    while (events < events_max) {
        const events_project = @min(events_max - events, prng.range_inclusive(usize, 1, 80));
        try project_run(allocator, &prng, dir, events_project, &stats);
        events += events_project;
    }
    log.info("migrations fuzz: projects={d} starts={d} created={d} applied={d} nothing={d} " ++
        "newer={d} changed={d} renamed={d} failed={d} tampered={d} orphans={d} " ++
        "record_damaged={d} rebuilt={d}", .{
        stats.projects, stats.starts,   stats.created, stats.applied,
        stats.nothing,  stats.newer,    stats.changed, stats.renamed,
        stats.failed,   stats.tampered, stats.orphans, stats.record_damaged,
        stats.rebuilt,
    });
    for (std.enums.values(migrations.Stop)) |point| {
        log.info("migrations fuzz: deaths at {s}: {d}", .{
            @tagName(point), stats.deaths.get(point),
        });
    }
    if (events_max >= 2_000) coverage_check(&stats);
}

/// The run reached what it is for.
fn coverage_check(stats: *const Stats) void {
    assert(stats.created > 0);
    assert(stats.applied > 0);
    assert(stats.nothing > 0);
    assert(stats.newer > 0);
    assert(stats.changed > 0);
    assert(stats.renamed > 0);
    assert(stats.failed > 0);
    assert(stats.tampered > 0);
    assert(stats.orphans > 0);
    assert(stats.record_damaged > 0);
    assert(stats.rebuilt > 0);
    for (std.enums.values(migrations.Stop)) |point| assert(stats.deaths.get(point) > 0);
}

fn project_run(
    allocator: std.mem.Allocator,
    prng: *PRNG,
    dir: []const u8,
    events: usize,
    stats: *Stats,
) !void {
    stats.projects += 1;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var oracle: ?*c.sqlite3 = null;
    assert(c.sqlite3_open(":memory:", &oracle) == c.SQLITE_OK);
    defer _ = c.sqlite3_close(oracle);

    var project: Project = .{
        .arena = arena,
        .prng = prng,
        .stats = stats,
        .db_path = try std.fmt.allocPrintZ(arena, "{s}/app.db", .{dir}),
        .wal_path = try std.fmt.allocPrintZ(arena, "{s}/app.db-wal", .{dir}),
        .oracle = oracle.?,
    };
    try files_delete(&project);
    try migration_add(&project);
    for (0..events) |_| {
        switch (prng.chances(.{
            .migration = 3,
            .rows = 4,
            .start = 6,
            .death = 5,
            .failing = 1,
            .other_build = 2,
            .by_hand = 2,
        })) {
            .migration => if (project.history_count < history_max) try migration_add(&project),
            .rows => try rows_add(&project),
            .start => try start_any(&project, null),
            .death => try start_any(&project, prng.range_inclusive(u32, 1, 12)),
            .failing => try start_failing(&project),
            .other_build => try start_other_build(&project),
            .by_hand => try start_by_hand(&project),
        }
    }
    try files_delete(&project);
}

// =====================================================================
// Migrations
// =====================================================================

/// One to three changes to the tables, each valid whatever the rows are.
fn migration_add(project: *Project) !void {
    assert(project.history_count < history_max);
    var sql = std.ArrayList(u8).init(project.arena);
    for (0..project.prng.range_inclusive(usize, 1, 3)) |_| {
        try change_write(project, sql.writer());
    }
    // A change that has no room writes nothing, and the build refuses a
    // migration with nothing in it.
    if (sql.items.len == 0) try table_rebuild(project, &project.tables.list[0], sql.writer());
    const number = project.history_count + 1;
    const name = try std.fmt.allocPrint(project.arena, "{d:0>4}_change.sql", .{number});
    assert(migrations.name_valid(name));
    project.history[number - 1] = .{
        .number = number,
        .name = name,
        .sql = sql.items,
        .digest = migrations.digest_of(sql.items),
    };
    project.history_count = number;
}

fn change_write(project: *Project, w: anytype) !void {
    const prng = project.prng;
    const tables = &project.tables;
    if (tables.count == 0) return table_create(project, w);
    const index = prng.int_inclusive(u8, tables.count - 1);
    const table = &tables.list[index];
    switch (prng.chances(.{
        .create = 2,
        .column = 3,
        .rebuild = 3,
        .index = 1,
        .update = 2,
        .seed = 2,
        .drop = 1,
    })) {
        .create => if (tables.count < tables_max) try table_create(project, w),
        .column => if (table.columns_count < columns_max) {
            const column = column_random(project);
            table.columns[table.columns_count] = column;
            table.columns_count += 1;
            try w.print("ALTER TABLE t{d} ADD COLUMN ", .{table.number});
            try column_write(&column, w);
            try w.writeAll(";\n");
        },
        .rebuild => try table_rebuild(project, table, w),
        .index => {
            project.names += 1;
            try w.print("CREATE INDEX i{d} ON t{d} (c{d});\n", .{
                project.names, table.number, table.columns[0].number,
            });
        },
        .update => try w.print("UPDATE t{d} SET c{d} = c{d} + id % 7 + {d};\n", .{
            table.number,            table.columns[0].number,
            table.columns[0].number, prng.int_inclusive(u32, 9),
        }),
        .seed => try w.print(
            "INSERT INTO t{d} (id) SELECT coalesce(max(id), 0) + 1 FROM t{d};\n",
            .{ table.number, table.number },
        ),
        .drop => if (!tables.parent_of_any(table.number)) {
            try w.print("DROP TABLE t{d};\n", .{table.number});
            tables.count -= 1;
            table.* = tables.list[tables.count];
        },
    }
}

fn column_random(project: *Project) Table.Column {
    project.names += 1;
    return .{
        .number = project.names,
        .default = project.prng.int_inclusive(u32, 99),
        .checked = project.prng.boolean(),
    };
}

fn column_write(column: *const Table.Column, w: anytype) !void {
    try w.print("c{d} INTEGER NOT NULL DEFAULT {d}", .{ column.number, column.default });
    if (column.checked) try w.print(" CHECK (c{d} >= 0)", .{column.number});
}

fn table_create(project: *Project, w: anytype) !void {
    const tables = &project.tables;
    assert(tables.count < tables_max);
    project.names += 1;
    var table: Table = .{
        .number = project.names,
        .columns = undefined,
        .columns_count = project.prng.range_inclusive(u8, 1, 3),
        .parent = null,
    };
    for (table.columns[0..table.columns_count]) |*column| column.* = column_random(project);
    if (tables.count > 0 and project.prng.boolean()) {
        table.parent = tables.list[project.prng.int_inclusive(u8, tables.count - 1)].number;
    }
    try table_write(&table, "", w);
    tables.list[tables.count] = table;
    tables.count += 1;
}

fn table_write(table: *const Table, prefix: []const u8, w: anytype) !void {
    try w.print("CREATE TABLE {s}t{d} (id INTEGER PRIMARY KEY", .{ prefix, table.number });
    if (table.parent) |parent| try w.print(", p INTEGER REFERENCES t{d} (id)", .{parent});
    for (table.columns[0..table.columns_count]) |*column| {
        try w.writeAll(", ");
        try column_write(column, w);
    }
    try w.writeAll(");\n");
}

/// The table made again as the guide says, now and then a column fewer:
/// its rows copied, the old one dropped, the new one given its name.
/// Tables that name it by a REFERENCES go on naming it.
fn table_rebuild(project: *Project, table: *Table, w: anytype) !void {
    project.stats.rebuilt += 1;
    if (table.columns_count > 1 and project.prng.boolean()) table.columns_count -= 1;
    try table_write(table, "new_", w);
    for ([_][]const u8{ "INSERT INTO new_t", "SELECT " }, 0..) |head, part| {
        try w.writeAll(head);
        if (part == 0) try w.print("{d} (", .{table.number});
        try w.writeAll("id");
        if (table.parent != null) try w.writeAll(", p");
        for (table.columns[0..table.columns_count]) |*column| {
            try w.print(", c{d}", .{column.number});
        }
        if (part == 0) try w.writeAll(") ");
    }
    try w.print(" FROM t{d};\nDROP TABLE t{d};\nALTER TABLE new_t{d} RENAME TO t{d};\n", .{
        table.number, table.number, table.number, table.number,
    });
}

// =====================================================================
// Rows and changes by hand
// =====================================================================

/// The tables the database has now, by the oracle.
fn table_any(project: *Project) !?[]const u8 {
    const names = try query(project, project.oracle, "SELECT name FROM sqlite_master " ++
        "WHERE type = 'table' ORDER BY name;");
    var count: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, names, '\n');
    while (lines.next()) |_| count += 1;
    if (count == 0) return null;
    var skip = project.prng.int_inclusive(usize, count - 1);
    lines.reset();
    while (lines.next()) |name| : (skip -= 1) if (skip == 0) return name;
    unreachable;
}

/// A table with a REFERENCES, or null.
fn table_child_any(project: *Project) !?[]const u8 {
    const name = try query(project, project.oracle, "SELECT name FROM sqlite_master " ++
        "WHERE type = 'table' AND sql LIKE '%REFERENCES%' ORDER BY name LIMIT 1;");
    return if (name.len == 0) null else std.mem.trim(u8, name, "\n");
}

/// The table's parent, or null.
fn parent_of(project: *Project, table: []const u8) !?[]const u8 {
    const parent = try query(project, project.oracle, try std.fmt.allocPrintZ(
        project.arena,
        "SELECT \"table\" FROM pragma_foreign_key_list('{s}');",
        .{table},
    ));
    return if (parent.len == 0) null else std.mem.trim(u8, parent, "\n");
}

/// Rows a server's handlers would have written, in both databases.
fn rows_add(project: *Project) !void {
    if (project.applied == 0) return;
    const table = try table_any(project) orelse return;
    const parent = try parent_of(project, table);
    var sql = std.ArrayList(u8).init(project.arena);
    const w = sql.writer();
    for (0..project.prng.range_inclusive(usize, 1, 4)) |_| {
        if (parent) |name| {
            try w.print("INSERT INTO {s} (id, p) SELECT (SELECT coalesce(max(id), 0) + 1 " ++
                "FROM {s}), (SELECT max(id) FROM {s});\n", .{ table, table, name });
        } else {
            try w.print("INSERT INTO {s} (id) SELECT coalesce(max(id), 0) + 1 FROM {s};\n", .{
                table, table,
            });
        }
    }
    try execute(project.oracle, try project.arena.dupeZ(u8, sql.items));
    try by_hand(project, sql.items);
    try same_check(project);
}

/// What the `sqlite3` tool does: a connection of its own.
fn by_hand(project: *Project, sql: []const u8) !void {
    const db = connection_open(project);
    defer _ = c.sqlite3_close(db);

    try execute(db, try project.arena.dupeZ(u8, sql));
}

/// A change of the database outside the server, which a start finds and
/// refuses, and then the change undone.
fn start_by_hand(project: *Project) !void {
    if (project.applied == 0) return;
    const before = try files_read(project);
    const table = try table_any(project);
    const wanted: std.meta.Tag(migrations.Refusal.Reason) = switch (project.prng.chances(.{
        .table = 1,
        .gone = 1,
        .record = 1,
        .orphan = 2,
    })) {
        .table => wanted: {
            try by_hand(project, "CREATE TABLE by_hand (a);");
            break :wanted .schema_differs;
        },
        .gone => wanted: {
            const name = table orelse return;
            const sql = try std.fmt.allocPrint(project.arena, "DROP TABLE {s};", .{name});
            try by_hand(project, sql);
            break :wanted .schema_differs;
        },
        .record => wanted: {
            try by_hand(project, switch (project.prng.int_inclusive(u8, 2)) {
                0 => "DELETE FROM tiger_web_migrations;",
                1 => "UPDATE tiger_web_migrations SET number = number + 1 " ++
                    "WHERE number = (SELECT max(number) FROM tiger_web_migrations);",
                else => "PRAGMA ignore_check_constraints = ON; " ++
                    "UPDATE tiger_web_migrations SET digest = x'00' WHERE number = 1;",
            });
            break :wanted .record_unreadable;
        },
        .orphan => wanted: {
            const name = try table_child_any(project) orelse return;
            const sql = try std.fmt.allocPrint(project.arena, "INSERT INTO {s} (id, p) " ++
                "VALUES (-1, -7);", .{name});
            try by_hand(project, sql);
            break :wanted .foreign_keys;
        },
    };
    switch (wanted) {
        .schema_differs => project.stats.tampered += 1,
        .record_unreadable => project.stats.record_damaged += 1,
        .foreign_keys => project.stats.orphans += 1,
        else => unreachable,
    }
    // By the build of the database's own number: an older one has its
    // own refusal, and a newer one may drop the table with the row.
    const schema = try project.schema(project.applied);
    const changed = try files_read(project);
    const refusal = try start(project, &schema) orelse
        @panic("a database changed by hand was served");
    refusal_expect(&refusal, wanted, null);
    files_expect(project, changed) catch @panic("a refused start changed the files");
    try files_write(project, before);
}

// =====================================================================
// Starts
// =====================================================================

/// Start any build of the history, and hold it to the model. With
/// `death_at`, the process dies at that call of the migrations' steps,
/// when there are so many.
fn start_any(project: *Project, death_at: ?u32) !void {
    const prng = project.prng;
    const count = if (prng.chance(PRNG.ratio(1, 6)))
        prng.range_inclusive(u16, 1, project.history_count)
    else
        prng.range_inclusive(u16, @max(1, project.applied), project.history_count);
    const schema = try project.schema(count);

    if (project.applied > count) {
        const before = try files_read(project);
        const refusal = try start(project, &schema) orelse @panic("a newer database was served");
        refusal_expect(&refusal, .newer, null);
        assert(refusal.reason.newer.number == count + 1);
        files_expect(project, before) catch @panic("a refused start changed the files");
        project.stats.newer += 1;
        return;
    }

    Death.begin(project, death_at);
    const refusal = try start(project, &schema);
    migrations.test_stop = null;
    if (refusal) |*value| {
        log.err("refused: {s}", .{@tagName(value.reason)});
        @panic("a start that the build's own migrations allow was refused");
    }
    if (Death.files) |files| {
        // The process died there: the files are what it had written.
        try files_write(project, files);
        project.stats.deaths.getPtr(Death.point).* += 1;
        try oracle_advance(project, if (Death.committed == 0)
            project.applied
        else if (project.applied == 0)
            count
        else
            project.applied + Death.committed);
        try same_check(project);
        return;
    }
    if (project.applied == 0) project.stats.created += 1;
    if (project.applied == count) project.stats.nothing += 1 else project.stats.applied += 1;
    try oracle_advance(project, count);
    try same_check(project);
}

/// A build whose last migration cannot be applied: it leaves the ones
/// before it, and the developer corrects it.
fn start_failing(project: *Project) !void {
    if (project.history_count == history_max) return;
    // The table is there for the migration to fail on.
    try start_any(project, null);
    const table = try table_any(project) orelse return;
    if (project.applied == 0 or project.applied != project.history_count) return;

    const number = project.history_count + 1;
    const sql = try std.fmt.allocPrint(project.arena, "CREATE TABLE half (a);\n" ++
        "INSERT INTO {s} (id) SELECT coalesce(max(id), 0) + 1 FROM {s};\n{s}\n", .{
        table, table, switch (project.prng.int_inclusive(u8, 3)) {
            0 => "INSERT INTO absent VALUES (1);",
            1 => "CREATE TABLE half (a);",
            2 => "CREATE UNIQUE INDEX once ON half (a); INSERT INTO half VALUES (1); " ++
                "INSERT OR ROLLBACK INTO half VALUES (1);",
            else => "CREATE TABLE child (p INTEGER REFERENCES half (a));",
        },
    });
    project.history[number - 1] = .{
        .number = number,
        .name = try std.fmt.allocPrint(project.arena, "{d:0>4}_change.sql", .{number}),
        .sql = sql,
        .digest = migrations.digest_of(sql),
    };
    project.history_count = number;
    const schema = try project.schema(number);
    project.history_count = number - 1;

    const refusal = try start(project, &schema) orelse
        @panic("a migration that fails was applied");
    refusal_expect(&refusal, .failed, number);
    try same_check(project);
    project.stats.failed += 1;
}

/// A build of the database's number or later in which an applied
/// migration is another text (refused), or has another name only.
fn start_other_build(project: *Project) !void {
    if (project.applied == 0) return;
    const count = project.prng.range_inclusive(u16, project.applied, project.history_count);
    const number = project.prng.range_inclusive(u16, 1, project.applied);
    const schema = try project.schema(count);
    const list = try project.arena.dupe(migrations.Migration, schema.migrations);
    const migration = &list[number - 1];
    const text = project.prng.boolean();
    const name = !text or project.prng.boolean();
    if (text) {
        migration.sql = try std.fmt.allocPrint(project.arena, "{s} ", .{migration.sql});
        migration.digest = migrations.digest_of(migration.sql);
    }
    if (name) migration.name = try std.fmt.allocPrint(project.arena, "{d:0>4}_other.sql", .{
        number,
    });
    const other: migrations.Schema = .{
        .sql = schema.sql,
        .digest = schema.digest,
        .migrations = list,
    };
    if (!text) {
        assert(try start(project, &other) == null);
        project.stats.renamed += 1;
        try oracle_advance(project, count);
        return same_check(project);
    }
    const before = try files_read(project);
    const refusal = try start(project, &other) orelse @panic("a changed migration was passed over");
    refusal_expect(&refusal, if (name) .replaced else .changed, null);
    files_expect(project, before) catch @panic("a refused start changed the files");
    project.stats.changed += 1;
}

/// The start of `server_run` (`main.zig`), without the log and the port.
fn start(project: *Project, schema: *const migrations.Schema) !?migrations.Refusal {
    project.stats.starts += 1;
    assert(migrations.digests_verify(schema) == null);
    var storage = try Storage.open(project.db_path);
    defer storage.deinit();

    if (migrations.check(storage.db, schema)) |refusal| {
        assert(refusal.applying == null);
        return refusal;
    }
    if (storage.settings_begin()) |_| @panic("the settings were refused");
    if (migrations.migrate(storage.db, schema, &.{})) |refusal| return refusal;
    storage.ready();
    return null;
}

fn refusal_expect(
    refusal: *const migrations.Refusal,
    reason: std.meta.Tag(migrations.Refusal.Reason),
    applying: ?u16,
) void {
    if (refusal.reason != reason) {
        log.err("refused for {s}, and not for {s}", .{
            @tagName(refusal.reason), @tagName(reason),
        });
        @panic("refused for another reason");
    }
    assert(std.meta.eql(refusal.applying, applying));
}

/// The files as a process that dies at one step leaves them.
const Death = struct {
    threadlocal var project: *Project = undefined;
    threadlocal var steps_left: ?u32 = null;
    threadlocal var files: ?Files = null;
    threadlocal var point: migrations.Stop = undefined;
    /// The transactions that committed before the death.
    threadlocal var committed: u16 = 0;

    fn begin(of: *Project, death_at: ?u32) void {
        project = of;
        steps_left = death_at;
        files = null;
        committed = 0;
        migrations.test_stop = step;
    }

    fn step(at: migrations.Stop) void {
        const left = steps_left orelse return;
        if (left == 0) return;
        if (at == .committed) committed += 1;
        steps_left = left - 1;
        if (left > 1) return;
        point = at;
        files = files_read(project) catch @panic("the files cannot be read");
    }
};

// =====================================================================
// The oracle and the files
// =====================================================================

/// The oracle given the migrations up to `count`, by SQLite alone.
fn oracle_advance(project: *Project, count: u16) !void {
    assert(count >= project.applied);
    assert(count <= project.history_count);
    for (project.history[project.applied..count]) |*migration| {
        try execute(project.oracle, try project.arena.dupeZ(u8, migration.sql));
    }
    project.applied = count;
}

/// The database holds the oracle's tables and rows, and the record says
/// how many migrations made them.
fn same_check(project: *Project) !void {
    const db = connection_open(project);
    defer _ = c.sqlite3_close(db);

    assert(try migrations.number_read(db) == project.applied);
    const objects = "SELECT type || ' ' || name || ' ' || tbl_name || ' ' || " ++
        "coalesce(sql, '') FROM sqlite_master WHERE name NOT LIKE 'tiger\\_web\\_%' " ++
        "ESCAPE '\\' ORDER BY type, name;";
    try same(project, db, objects);
    const names = try query(project, project.oracle, "SELECT name FROM sqlite_master " ++
        "WHERE type = 'table' ORDER BY name;");
    var lines = std.mem.tokenizeScalar(u8, names, '\n');
    while (lines.next()) |name| {
        try same(project, db, try std.fmt.allocPrintZ(
            project.arena,
            "SELECT * FROM {s} ORDER BY id;",
            .{name},
        ));
    }
}

fn same(project: *Project, db: *c.sqlite3, sql: [:0]const u8) !void {
    const wanted = try query(project, project.oracle, sql);
    const found = try query(project, db, sql);
    if (std.mem.eql(u8, wanted, found)) return;
    log.err("{s}\nwanted:\n{s}\nfound:\n{s}", .{ sql, wanted, found });
    @panic("the database is not what its migrations make");
}

/// Every row, a line each.
fn query(project: *Project, db: *c.sqlite3, sql: [:0]const u8) ![]const u8 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK) {
        log.err("{s}: {s}", .{ sql, sqlite.error_message(db) });
        @panic("the database does not have what the oracle has");
    }
    defer _ = c.sqlite3_finalize(stmt);

    var out = std.ArrayList(u8).init(project.arena);
    while (true) {
        const code = c.sqlite3_step(stmt);
        if (code == c.SQLITE_DONE) return out.items;
        assert(code == c.SQLITE_ROW);
        for (0..@intCast(c.sqlite3_column_count(stmt))) |column| {
            if (column > 0) try out.append('\t');
            const cell: ?[*:0]const u8 = c.sqlite3_column_text(stmt, @intCast(column));
            try out.appendSlice(if (cell) |value| std.mem.span(value) else "NULL");
        }
        try out.append('\n');
    }
}

fn execute(db: *c.sqlite3, sql: [:0]const u8) !void {
    if (c.sqlite3_exec(db, sql, null, null, null) == c.SQLITE_OK) return;
    log.err("{s}\n{s}", .{ sql, sqlite.error_message(db) });
    @panic("SQLite alone cannot run it: the fuzzer made it wrong");
}

fn connection_open(project: *Project) *c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    assert(c.sqlite3_open(project.db_path, &db) == c.SQLITE_OK);
    return db.?;
}

/// The database's bytes and its -wal's; null for no file.
const Files = [2]?[]const u8;

fn files_paths(project: *Project) [2][:0]const u8 {
    return .{ project.db_path, project.wal_path };
}

fn files_read(project: *Project) !Files {
    var files: Files = undefined;
    for (files_paths(project), &files) |path, *bytes| {
        bytes.* = std.fs.cwd().readFileAlloc(project.arena, path, 1 << 26) catch |err|
            switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
    }
    return files;
}

fn files_expect(project: *Project, wanted: Files) !void {
    for (wanted, try files_read(project)) |a, b| {
        // SQLite makes an empty -wal when it reads.
        if (!std.mem.eql(u8, a orelse "", b orelse "")) return error.Changed;
    }
}

/// Put files back, or there as a death left them. SQLite's -shm is not
/// one of them: it is memory, made again from the -wal.
fn files_write(project: *Project, files: Files) !void {
    try files_delete(project);
    for (files_paths(project), files) |path, bytes| {
        const content = bytes orelse continue;
        try std.fs.cwd().writeFile(.{ .sub_path = path, .data = content });
    }
}

fn files_delete(project: *Project) !void {
    const shm = try std.fmt.allocPrint(project.arena, "{s}-shm", .{project.db_path});
    for ([_][]const u8{ project.db_path, project.wal_path, shm }) |path| {
        std.fs.cwd().deleteFile(path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}
