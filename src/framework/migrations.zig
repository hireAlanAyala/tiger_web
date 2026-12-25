//! The database's tables and the server's: the project's numbered
//! migrations, compiled into the server, against the record of them the
//! database keeps (`docs/internal/decision-database.md`).
//!
//! A server runs on exactly one schema, the one its migrations make.
//! Before it serves anything it reads the record and does one of three
//! things: goes on (every migration is applied), applies what is
//! missing (each migration and its row in the record in one
//! transaction), or refuses with nothing changed (`Refusal`). It never
//! guesses what a database it has no record of is.
//!
//! The model is TigerBeetle's data file: the version is in the file, a
//! file of another version is refused as it is
//! (`src/vsr/superblock.zig`), and only an explicit step changes it.
//!
//! Two tables, both the framework's own (`protocol.
//! table_name_reserved_prefix`, denied to every statement of a project):
//!
//! - `tiger_web_migrations`: a row per migration applied, 1 to n with
//!   none missing, with the SHA-256 of the file that was applied.
//! - `tiger_web_schema`: the project's rows of `sqlite_master` as the
//!   last migration left them. A copy and not a digest of it: it finds
//!   the same, and it can say which table was changed since.
//!
//! The build runs the same functions on databases in memory
//! (`annotation_migrations.zig`), so what a migration may not hold is a
//! build error first (`Purpose.build`).
//!
//! Knows no project, prints nothing by itself but to the writer it is
//! given, and does not know the storage: it is given a connection.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");

const protocol = @import("protocol.zig");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;

const log = std.log.scoped(.migrations);

// =====================================================================
// Limits
// =====================================================================

/// The migrations a project may have. What it bounds: the rows of the
/// record and the files the build runs one after the other at every
/// save under `dev`. Why this number: one a week for 19 years, and the
/// file name has four digits. What the next one gets: the build refuses
/// the project. Who checks: `annotation_migrations.zig`; `Schema.check`
/// asserts it.
pub const migrations_max = 1_000;

/// The bytes of one migration, and of `schema.sql`. What it bounds: the
/// text SQLite is given for one transaction. Why this number: what
/// `schema apply` read before there were migrations; the largest schema
/// of this repository is 6 KiB. A larger one is loading data, which is a
/// worker's work and not a step of every start. What an excess gets: the
/// build refuses the project. Who checks: `annotation_migrations.zig`;
/// `Schema.check` asserts it.
pub const file_size_max = 1024 * 1024;

/// The bytes of all of them, `schema.sql` included. What it bounds: what
/// they add to the server's binary, and what a start hashes
/// (`digests_verify`, about 2 ms). Why this number: a quarter of what a
/// project's assets may take (`files.zig`). What an excess gets: the
/// build refuses the project. Who checks: as `file_size_max`.
pub const total_size_max = 4 * 1024 * 1024;

/// The part of a file's name between its number and `.sql`: enough for a
/// phrase, short enough for a line of a refusal.
pub const label_size_max = 64;
pub const name_size_max = "0001_".len + label_size_max + ".sql".len;

/// The objects, or the kinds of missing rows, a refusal names before it
/// counts the rest. What it bounds: the refusal's size, which is on the
/// stack. A person reads it: more than ten lines are not read.
const listed_max = 10;

/// The rowids a refusal names per kind of missing row: enough to look at
/// one, not enough to need scrolling.
const rowids_max = 3;

pub const digest_size = std.crypto.hash.sha2.Sha256.digest_length;
/// The digest as one number, its first byte the highest: printed in
/// hexadecimal it is what `sha256sum` prints of the file.
pub const Digest = u256;

comptime {
    assert(migrations_max < 10_000);
    assert(file_size_max < total_size_max);
    assert(digest_size == 32);
}

pub fn digest_of(sql: []const u8) Digest {
    var bytes: [digest_size]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sql, &bytes, .{});
    return std.mem.readInt(Digest, &bytes, .big);
}

// =====================================================================
// What the server was built with
// =====================================================================

pub const Migration = struct {
    /// 1 to n: its place in `Schema.migrations`, plus one.
    number: u16,
    /// The file's name, `0002_add_weight.sql`. Only shown: the number
    /// and the bytes are what a migration is.
    name: []const u8,
    sql: []const u8,
    digest: Digest,
};

/// A project's tables, as the scanner writes them into the project file
/// (`annotation_migrations.zig`). A project with none has an empty `sql`
/// and no migrations, and its server refuses a database that has tables.
pub const Schema = struct {
    /// `schema.sql`: makes a new database. The build proved that it makes
    /// what the migrations make, one after the other.
    sql: []const u8,
    digest: Digest,
    migrations: []const Migration,

    pub const empty: Schema = .{
        .sql = "",
        .digest = empty_digest,
        .migrations = &.{},
    };

    const empty_digest: Digest = blk: {
        @setEvalBranchQuota(100_000);
        break :blk digest_of("");
    };

    pub fn check(schema: *const Schema) void {
        assert(schema.migrations.len <= migrations_max);
        assert(schema.sql.len <= file_size_max);
        assert((schema.sql.len == 0) == (schema.migrations.len == 0));
        for (schema.migrations, 1..) |migration, number| {
            assert(migration.number == number);
            assert(name_valid(migration.name));
            assert(migration.sql.len > 0);
            assert(migration.sql.len <= file_size_max);
        }
    }
};

/// For tests that bring their own tables: a schema of one migration,
/// which is `schema.sql` itself.
pub fn test_schema(comptime sql: []const u8) Schema {
    comptime {
        @setEvalBranchQuota(10_000 + 1_000 * sql.len);
        const digest = digest_of(sql);
        const list = [_]Migration{
            .{ .number = 1, .name = "0001_initial.sql", .sql = sql, .digest = digest },
        };
        return .{ .sql = sql, .digest = digest, .migrations = &list };
    }
}

/// The first file whose bytes are not the ones the build read and
/// checked, or null. As `files.verify`: a copy beside the project file
/// was edited, or replaced between the scan and the compile, and would
/// be applied unchecked.
pub fn digests_verify(schema: *const Schema) ?[]const u8 {
    if (digest_of(schema.sql) != schema.digest) return "schema.sql";
    for (schema.migrations) |*migration| {
        if (digest_of(migration.sql) != migration.digest) return migration.name;
    }
    return null;
}

/// A migration's file name: four digits, `_`, 1 to `label_size_max` of
/// lower case letters, digits and `_`, `.sql`.
pub fn name_valid(name: []const u8) bool {
    if (name.len > name_size_max) return false;
    if (!std.mem.endsWith(u8, name, ".sql")) return false;
    const stem = name[0 .. name.len - ".sql".len];
    if (stem.len < "0001_a".len) return false;
    for (stem[0..4]) |byte| if (!std.ascii.isDigit(byte)) return false;
    if (stem[4] != '_') return false;
    for (stem[5..]) |byte| {
        if (byte == '_' or std.ascii.isDigit(byte) or std.ascii.isLower(byte)) continue;
        return false;
    }
    return true;
}

/// The number a valid name begins with. Zero for `0000_x.sql`, which is
/// no migration.
pub fn name_number(name: []const u8) u16 {
    assert(name_valid(name));
    return std.fmt.parseInt(u16, name[0..4], 10) catch unreachable;
}

// =====================================================================
// Refusals
// =====================================================================

/// A text kept by value, cut to its room: what SQLite said, a table's
/// name. A refusal outlives the statement it was read from.
pub fn TextType(comptime size_max: u16) type {
    return struct {
        const Text = @This();

        buffer: [size_max]u8 = undefined,
        len: u16 = 0,

        pub fn init(text: []const u8) Text {
            var result: Text = .{};
            const len = @min(text.len, size_max);
            stdx.copy_disjoint(.exact, u8, result.buffer[0..len], text[0..len]);
            result.len = @intCast(len);
            return result;
        }

        pub fn slice(text: *const Text) []const u8 {
            return text.buffer[0..text.len];
        }
    };
}

pub const Message = TextType(256);
const ObjectName = TextType(128);

/// A row of the record.
pub const Applied = struct {
    number: u16,
    name: TextType(name_size_max),
    digest: Digest,
    recorded_at_ms: i64,
};

/// Why a script was not run to its end.
pub const ScriptFailure = struct {
    reason: Reason,
    /// The line of the script it is about, from 1.
    line: u32,
    /// The byte of the script, for the build's span.
    offset: u32,
    message: Message,

    pub const Reason = enum {
        /// The rows break a constraint of the script.
        constraint,
        /// No room on the disk.
        disk_full,
        /// SQLite could not run the statement.
        statement,
        /// The authorizer denied it (`authorize`).
        denied,
        /// It made an object whose name is the framework's, by a rename:
        /// SQLite does not show the authorizer the new name.
        reserved_name,
        /// The build only: it works on an empty table and not on one
        /// with rows.
        needs_empty_table,
    };
};

/// Rows whose foreign key names no row, by child and parent table.
pub const Violations = struct {
    groups: [listed_max]Group = undefined,
    groups_count: u32 = 0,
    /// Rows of the tables that did not fit in `groups`.
    rows_unlisted: u64 = 0,

    const Group = struct {
        table: ObjectName,
        parent: ObjectName,
        rows: u64,
        /// Null for a table WITHOUT ROWID, which has none.
        rowids: [rowids_max]?i64,
    };
};

pub const ObjectChange = struct {
    type: ObjectName,
    name: ObjectName,
    change: enum { added, changed, gone },
};

/// Why the server does not start on a database.
pub const Refusal = struct {
    reason: Reason,
    /// The migration being applied, rolled back whole; 1 while a new
    /// database was being made; null when nothing had been changed.
    applying: ?u16 = null,

    pub const Reason = union(enum) {
        newer: Applied,
        changed: Applied,
        replaced: Applied,
        failed: ScriptFailure,
        foreign_keys: Violations,
        unrecorded: struct { first: ObjectName, count: u64 },
        locked,
        record_unreadable: Message,
        schema_differs: struct {
            applied: u16,
            objects: [listed_max]ObjectChange,
            objects_count: u32,
            unlisted: u64,
        },
        /// The file is not an SQLite database, or is a damaged one.
        unreadable: Message,
        /// SQLite did not take a setting the server's safety rests on.
        setting: struct {
            setting: *const Setting,
            /// What it answers for the setting instead.
            kept: Message,
            /// Its error, empty when it gave none.
            message: Message,
        },
    };
};

/// Write a refusal as a person reads it: what is wrong, where, why, and
/// what to do. Always the last thing a start says.
pub fn refusal_write(
    w: anytype,
    refusal: *const Refusal,
    schema: *const Schema,
    db: []const u8,
) !void {
    const server_count = schema.migrations.len;
    switch (refusal.reason) {
        .newer => |*row| {
            try w.print("error: {s} is newer than this server\n", .{db});
            try w.print(arrow ++ "migration {d} ({s}), applied {}\n", .{
                row.number, row.name.slice(), Time{ .ms = row.recorded_at_ms },
            });
            if (server_count == 0) {
                try w.writeAll(why ++ "this server was built with no migrations");
            } else {
                try w.print(why ++ "this server was built with migrations 1 to {d}", .{
                    server_count,
                });
            }
            try w.writeAll(", and runs only on the schema it was built with\n");
            try w.print(help ++ "start the build that has migration {d}, or a newer one. " ++
                "To run this one, ", .{row.number});
            try restore_write(w, db);
            try w.print(" The copies must have been made before migration {d}.", .{row.number});
            try reset_write(w, db);
        },
        .changed => |*row| {
            try w.print("error: migration {d} has changed since it was applied to {s}\n", .{
                row.number, db,
            });
            try w.print(arrow ++ "{s}, applied {}: SHA-256 {x:0>8}..., this server's is " ++
                "{x:0>8}...\n", .{
                row.name.slice(),
                Time{ .ms = row.recorded_at_ms },
                row.digest >> (256 - 32),
                schema.migrations[row.number - 1].digest >> (256 - 32),
            });
            try w.writeAll(why ++ "a migration runs once, so what was changed in the file " ++
                "never reached this database\n" ++ help ++ "put the file back as it was and " ++
                "write the change as a new migration, then build.");
            try reset_write(w, db);
        },
        .replaced => |*row| {
            const other = schema.migrations[row.number - 1].name;
            try w.print("error: migration {d} of {s} is not this server's migration {d}\n", .{
                row.number, db, row.number,
            });
            try w.print(arrow ++ "applied: {s}; this server's: {s}\n", .{
                row.name.slice(), other,
            });
            try w.writeAll(why ++ "two branches gave two migrations one number, or a file was " ++
                "replaced\n");
            try w.print(help ++ "keep {s} as {d}, give {s} the next free number, then build.", .{
                row.name.slice(), row.number, other,
            });
            try reset_write(w, db);
        },
        .unrecorded => |*tables| {
            try w.print("error: {s} has tables and no record of migrations\n", .{db});
            try w.print(arrow ++ "`{s}`", .{tables.first.slice()});
            if (tables.count > 1) try w.print(" and {d} more", .{tables.count - 1});
            try w.writeAll("\n" ++ why ++ "this server did not make them, so it cannot tell " ++
                "what they are\n");
            try w.print(help ++ "if this is the wrong file, correct --db. If it is the right " ++
                "one and every row in it can be lost, `tiger-web schema --db={s} reset` " ++
                "deletes the database, and the next start makes a new one.", .{db});
        },
        .record_unreadable => |*message| {
            try w.print("error: {s}'s record of migrations cannot be read\n", .{db});
            try w.print(arrow ++ "tiger_web_migrations: {s}\n", .{message.slice()});
            try w.writeAll(why ++ "the table is the server's own, and it did not write it so: " ++
                "it cannot tell what was applied\n" ++ help);
            try restore_write(w, db);
        },
        .schema_differs => |*differs| {
            try w.print("error: the tables of {s} are not as migration {d} left them\n", .{
                db, differs.applied,
            });
            try w.writeAll(arrow);
            for (differs.objects[0..differs.objects_count], 0..) |*object, index| {
                if (index > 0) try w.writeAll("; ");
                try w.print("{s} `{s}` {s}", .{
                    object.type.slice(), object.name.slice(), switch (object.change) {
                        .added => "was added",
                        .changed => "was changed",
                        .gone => "is gone",
                    },
                });
            }
            if (differs.unlisted > 0) try w.print("; and {d} more", .{differs.unlisted});
            try w.writeAll("\n" ++ why ++ "something other than a migration changed them, and " ++
                "the server and its next migration were written for the tables as they were\n" ++
                help ++ "undo it with the sqlite3 tool (the table tiger_web_schema has each as " ++
                "it was), and write the change as a migration.");
        },
        .locked => {
            try w.print("error: {s} is locked by another program\n", .{db});
            try w.writeAll(why ++ "something other than a server holds it: the sqlite3 tool " ++
                "with a transaction open, or a copy being made\n" ++
                help ++ "end it, then start again.");
        },
        .unreadable => |*message| {
            try w.print("error: {s} cannot be read as a database\n", .{db});
            try w.print(arrow ++ "{s}\n", .{message.slice()});
            try w.writeAll(why ++ "the file is not an SQLite database, or is a damaged one\n" ++
                help ++ "if this is the wrong file, correct --db. If it is the right one, ");
            try restore_write(w, db);
        },
        .setting => |*refused| {
            const setting = refused.setting;
            try w.print("error: {s} does not take the setting {s} = {s}\n", .{
                db, setting.name, setting.value,
            });
            try w.print(arrow ++ "{s} stayed {s}", .{ setting.name, refused.kept.slice() });
            if (refused.message.slice().len > 0) {
                try w.print(": {s}", .{refused.message.slice()});
            }
            try w.print("\n" ++ why ++ "{s}\n" ++ help ++ "{s}, then start again.", .{
                setting.why, setting.help,
            });
        },
        .failed => |*failure| try failure_write(w, failure, refusal.applying, schema, db),
        .foreign_keys => |*violations| try violations_write(w, violations, db),
    }
    try outcome_write(w, refusal, db);
}

const arrow = "  --> ";
const why = "  = why: ";
const help = "  = help: ";

/// The files of a database are one set. SQLite's own two, left from the
/// database that was there, would be read into the copy put back.
fn restore_write(w: anytype, db: []const u8) !void {
    try w.print("stop the server, delete {s}-wal and {s}-shm, then put back the whole set " ++
        "copied together: {s}, {s}.wal and, if they were copied, their own -wal and -shm.", .{
        db, db, db, db,
    });
}

fn reset_write(w: anytype, db: []const u8) !void {
    try w.print(" If every row can be lost (a development database): " ++
        "`tiger-web schema --db={s} reset`.", .{db});
}

/// What the database holds now: every refusal ends with it.
fn outcome_write(w: anytype, refusal: *const Refusal, db: []const u8) !void {
    const number = refusal.applying orelse
        return w.writeAll(" Nothing was changed\n");
    assert(number >= 1);
    if (number == 1) return w.print(" It was rolled back whole: {s} has no tables yet\n", .{db});
    try w.print(" Migration {d} was rolled back whole: the database is as migration {d} left " ++
        "it\n", .{ number, number - 1 });
}

fn failure_write(
    w: anytype,
    failure: *const ScriptFailure,
    applying: ?u16,
    schema: *const Schema,
    db: []const u8,
) !void {
    if (applying) |number| {
        if (number == 1) {
            try w.print("error: schema.sql failed on {s}\n" ++ arrow ++ "schema.sql", .{db});
        } else {
            try w.print("error: migration {d} failed on {s}\n" ++ arrow ++ "migrations/{s}", .{
                number, db, schema.migrations[number - 1].name,
            });
        }
        if (failure.line > 0) try w.print(":{d}", .{failure.line});
        try w.print(": {s}\n", .{failure.message.slice()});
    } else {
        try w.print("error: the foreign keys of {s} cannot be checked\n" ++ arrow ++ "{s}\n", .{
            db, failure.message.slice(),
        });
    }
    switch (failure.reason) {
        .constraint => try w.writeAll(why ++ "a row the database holds breaks a constraint the " ++
            "migration adds\n" ++ help ++ "correct the rows with the sqlite3 tool, or in the " ++
            "migration above that line, then start again."),
        .disk_full => try w.writeAll(why ++ "the disk is full: a table made again is there " ++
            "twice until the migration ends\n" ++ help ++ "make room for about twice the size " ++
            "of the table, then start again."),
        .statement => try w.writeAll(why ++ "SQLite could not run the statement on this " ++
            "database\n" ++ help ++ "correct the migration, or the rows it meets, then build " ++
            "and start again."),
        // The build refuses the three.
        .denied, .reserved_name, .needs_empty_table => try w.writeAll(why ++ "a migration may " ++
            "not hold this statement\n" ++ help ++ "take it out of the migration, then build."),
    }
}

fn violations_write(w: anytype, violations: *const Violations, db: []const u8) !void {
    assert(violations.groups_count > 0);
    try w.print("error: {s} has rows whose foreign keys name no row\n", .{db});
    for (violations.groups[0..violations.groups_count]) |*group| {
        try w.print(arrow ++ "{s}: {d} row{s} name{s} no row of {s}", .{
            group.table.slice(),
            group.rows,
            if (group.rows == 1) "" else "s",
            if (group.rows == 1) "s" else "",
            group.parent.slice(),
        });
        const shown = @min(group.rows, rowids_max);
        if (group.rowids[0] != null) {
            try w.writeAll(". First: rowid ");
            for (group.rowids[0..@intCast(shown)], 0..) |rowid, index| {
                if (index > 0) try w.writeAll(", ");
                try w.print("{d}", .{rowid.?});
            }
        }
        try w.writeAll("\n");
    }
    if (violations.rows_unlisted > 0) {
        try w.print(arrow ++ "and {d} rows of other tables\n", .{violations.rows_unlisted});
    }
    try w.writeAll(why ++ "a REFERENCES is checked on every write, and a start checks the rows " ++
        "that are there\n" ++ help ++ "delete or correct them with the sqlite3 tool, or in the " ++
        "migration, then start again. Nothing repairs a row by itself.");
}

/// A time as `2026-12-24T10:12:03Z`. One no server wrote (before 1970,
/// past the year 9999) is shown as its number.
const Time = struct {
    ms: i64,

    const ms_max = 253_402_300_799_999;

    pub fn format(time: Time, comptime _: []const u8, _: std.fmt.FormatOptions, w: anytype) !void {
        if (time.ms < 0 or time.ms > ms_max) return w.print("at {d} ms", .{time.ms});
        const epoch: std.time.epoch.EpochSeconds = .{
            .secs = @intCast(@divFloor(time.ms, std.time.ms_per_s)),
        };
        const year_day = epoch.getEpochDay().calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const day = epoch.getDaySeconds();
        try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
            year_day.year,
            month_day.month.numeric(),
            @as(u8, month_day.day_index) + 1,
            day.getHoursIntoDay(),
            day.getMinutesIntoHour(),
            day.getSecondsIntoMinute(),
        });
    }
};

// =====================================================================
// The connection's statements
// =====================================================================

/// Set while this file runs a statement of its own, which the
/// authorizer lets through. Per thread, for the reasons `storage.zig`
/// gives for its own (`framework_statement`).
threadlocal var own_statement: bool = false;

/// The table of the last ALTER TABLE the authorizer allowed: what the
/// build looks at after it (`Purpose.build`).
threadlocal var altered_table: ObjectName = .{};

/// SQLite's authorizer while a script of the project's runs. The project
/// owns its tables and nothing else: a script may make, change and drop
/// tables, and may not
///
/// - end or nest the transaction it runs in (BEGIN, COMMIT, ROLLBACK,
///   SAVEPOINT): it commits with its record or not at all;
/// - run a PRAGMA, which would outlive it on the server's connection
///   (`foreign_keys`, `synchronous`), except `quick_check`: SQLite runs
///   that one itself for ADD COLUMN with a CHECK and on a STRICT table,
///   and it only reads;
/// - ATTACH another file, which no transaction here covers;
/// - make a temporary object, gone with the connection;
/// - name anything whose name is the framework's.
pub fn authorize(
    user_data: ?*anyopaque,
    action: c_int,
    first: [*c]const u8,
    second: [*c]const u8,
    database: [*c]const u8,
    trigger_or_view: [*c]const u8,
) callconv(.c) c_int {
    assert(user_data == null);
    _ = database;
    _ = trigger_or_view;
    if (own_statement) return c.SQLITE_OK;
    const denied = switch (action) {
        c.SQLITE_TRANSACTION,
        c.SQLITE_SAVEPOINT,
        c.SQLITE_ATTACH,
        c.SQLITE_DETACH,
        c.SQLITE_CREATE_TEMP_INDEX,
        c.SQLITE_CREATE_TEMP_TABLE,
        c.SQLITE_CREATE_TEMP_TRIGGER,
        c.SQLITE_CREATE_TEMP_VIEW,
        c.SQLITE_DROP_TEMP_INDEX,
        c.SQLITE_DROP_TEMP_TABLE,
        c.SQLITE_DROP_TEMP_TRIGGER,
        c.SQLITE_DROP_TEMP_VIEW,
        => true,
        c.SQLITE_PRAGMA => first == null or
            !std.ascii.eqlIgnoreCase(std.mem.span(first), "quick_check") or
            name_reserved(second),
        // A function's name is no table's.
        c.SQLITE_FUNCTION => false,
        else => name_reserved(first) or name_reserved(second),
    };
    if (denied) return c.SQLITE_DENY;
    if (action == c.SQLITE_ALTER_TABLE and second != null) {
        altered_table = ObjectName.init(std.mem.span(second));
    }
    return c.SQLITE_OK;
}

fn name_reserved(name: [*c]const u8) bool {
    if (name == null) return false;
    const prefix = protocol.table_name_reserved_prefix;
    return std.ascii.startsWithIgnoreCase(std.mem.span(name), prefix);
}

/// Run statements of this file's own, which return no row that matters.
fn run(db: *c.sqlite3, sql: [*:0]const u8) c_int {
    assert(!own_statement);
    own_statement = true;
    defer own_statement = false;

    return c.sqlite3_exec(db, sql, null, null, null);
}

/// A statement of this file's own, prepared, stepped and finalized.
const Statement = struct {
    db: *c.sqlite3,
    stmt: ?*c.sqlite3_stmt = null,
    /// SQLite's code of the last call that failed; `SQLITE_OK` when none.
    code: c_int = c.SQLITE_OK,

    fn init(db: *c.sqlite3, sql: []const u8) Statement {
        assert(!own_statement);
        own_statement = true;
        defer own_statement = false;

        var statement: Statement = .{ .db = db };
        statement.code = c.sqlite3_prepare_v2(
            db,
            sql.ptr,
            @intCast(sql.len),
            &statement.stmt,
            null,
        );
        return statement;
    }

    fn deinit(statement: *Statement) void {
        _ = c.sqlite3_finalize(statement.stmt);
        statement.stmt = null;
    }

    /// True for a row. False at the end, and when a call has failed
    /// (`code`).
    fn step(statement: *Statement) bool {
        if (statement.code != c.SQLITE_OK) return false;
        assert(!own_statement);
        own_statement = true;
        defer own_statement = false;

        const code = c.sqlite3_step(statement.stmt);
        if (code == c.SQLITE_ROW) return true;
        if (code != c.SQLITE_DONE) statement.code = code;
        return false;
    }

    fn bind_text(statement: *Statement, index: c_int, text: []const u8) void {
        if (statement.code != c.SQLITE_OK) return;
        statement.code =
            c.sqlite3_bind_text(statement.stmt, index, text.ptr, @intCast(text.len), null);
    }

    fn integer(statement: *Statement, column: c_int) i64 {
        return c.sqlite3_column_int64(statement.stmt, column);
    }

    fn is(statement: *Statement, column: c_int, value_type: c_int) bool {
        return c.sqlite3_column_type(statement.stmt, column) == value_type;
    }

    /// The column's bytes, until the next step.
    fn bytes(statement: *Statement, column: c_int) []const u8 {
        const pointer: ?[*]const u8 =
            @ptrCast(c.sqlite3_column_blob(statement.stmt, column));
        const len: usize = @intCast(c.sqlite3_column_bytes(statement.stmt, column));
        return (pointer orelse return "")[0..len];
    }
};

/// The rows of `sqlite_master` that are the project's: not SQLite's own
/// (`sqlite_sequence`, the index of a primary key), not the framework's.
/// LIKE takes both cases of a letter for one, as SQLite's names do.
fn project_objects(comptime name: []const u8) []const u8 {
    return name ++ " NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND " ++
        name ++ " NOT LIKE 'tiger\\_web\\_%' ESCAPE '\\'";
}

comptime {
    assert(std.mem.eql(u8, protocol.table_name_reserved_prefix, "tiger_web_"));
}

const objects_unrecorded_sql = "SELECT name, count(*) OVER () FROM sqlite_master WHERE " ++
    project_objects("name") ++ " ORDER BY type = 'table' DESC, rowid LIMIT 1;";
const record_exists_sql =
    "SELECT count(*) FROM sqlite_master WHERE name = 'tiger_web_migrations';";
const record_read_sql =
    "SELECT number, name, digest, recorded_at_ms FROM tiger_web_migrations ORDER BY number;";
const objects_changed_sql =
    "SELECT m.type, m.name, CASE WHEN s.sql IS NULL THEN 0 ELSE 1 END " ++
    "FROM sqlite_master m LEFT JOIN tiger_web_schema s ON s.type = m.type AND s.name = m.name " ++
    "WHERE " ++ project_objects("m.name") ++ " AND s.sql IS NOT m.sql " ++
    "UNION ALL SELECT s.type, s.name, 2 FROM tiger_web_schema s WHERE NOT EXISTS " ++
    "(SELECT 1 FROM sqlite_master m WHERE m.type = s.type AND m.name = s.name) ORDER BY 1, 2;";

const record_create_sql =
    "CREATE TABLE tiger_web_migrations (" ++
    "number INTEGER PRIMARY KEY, name TEXT NOT NULL, " ++
    "digest BLOB NOT NULL CHECK (length(digest) = 32), " ++
    "recorded_at_ms INTEGER NOT NULL) STRICT; " ++
    "CREATE TABLE tiger_web_schema (" ++
    "type TEXT NOT NULL, name TEXT NOT NULL, sql TEXT NOT NULL, " ++
    "PRIMARY KEY (type, name)) STRICT, WITHOUT ROWID;";
const record_insert_sql = "INSERT INTO tiger_web_migrations VALUES (?1, ?2, ?3, ?4);";
const schema_copy_sql = "DELETE FROM tiger_web_schema; " ++
    "INSERT INTO tiger_web_schema SELECT type, name, sql FROM sqlite_master WHERE " ++
    project_objects("name") ++ ";";

// =====================================================================
// Reading the database
// =====================================================================

/// What a database is to the server that opens it.
pub const State = union(enum) {
    /// No table but the framework's own, and no record.
    new,
    /// Migrations 1 to this one are applied, as this server has them,
    /// and the tables are as the last left them.
    applied: u16,
    refused: Refusal.Reason,
};

/// Read what the database is. Changes nothing.
pub fn state_read(db: *c.sqlite3, schema: *const Schema) State {
    var exists = Statement.init(db, record_exists_sql);
    defer exists.deinit();

    if (!exists.step()) return .{ .refused = unreadable_reason(db, exists.code) };
    if (exists.integer(0) == 0) return state_unrecorded(db);
    const state = record_read(db, schema);
    if (state != .applied) return state;
    return .{ .refused = objects_changed(db, state.applied) orelse return state };
}

fn state_unrecorded(db: *c.sqlite3) State {
    var objects = Statement.init(db, objects_unrecorded_sql);
    defer objects.deinit();

    if (!objects.step()) {
        if (objects.code == c.SQLITE_OK) return .new;
        return .{ .refused = unreadable_reason(db, objects.code) };
    }
    const count = objects.integer(1);
    assert(count > 0);
    return .{ .refused = .{ .unrecorded = .{
        .first = ObjectName.init(objects.bytes(0)),
        .count = @intCast(count),
    } } };
}

/// Why a statement that only reads failed, when it is not for what the
/// record holds.
fn unreadable_reason(db: *c.sqlite3, code: c_int) Refusal.Reason {
    assert(code != c.SQLITE_OK);
    return switch (code & 0xff) {
        c.SQLITE_BUSY, c.SQLITE_LOCKED => .locked,
        else => .{ .unreadable = Message.init(sqlite.error_message(db)) },
    };
}

fn record_unreadable(comptime format: []const u8, arguments: anytype) State {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, arguments) catch &buffer;
    return .{ .refused = .{ .record_unreadable = Message.init(text) } };
}

/// The record's rows against the server's migrations, in order: the
/// first that differs is the answer. Anyone who can open the file can
/// change the rows, so what they hold is checked and not asserted.
fn record_read(db: *c.sqlite3, schema: *const Schema) State {
    var rows = Statement.init(db, record_read_sql);
    defer rows.deinit();

    var applied: u16 = 0;
    while (rows.step()) {
        const row = applied_read(&rows) orelse return record_unreadable(
            "row {d} does not hold what the server writes",
            .{applied + 1},
        );
        if (row.number != applied + 1) return record_unreadable(
            "migration {d} is absent and migration {d} is there",
            .{ applied + 1, row.number },
        );
        if (row.number > schema.migrations.len) return .{ .refused = .{ .newer = row } };
        const migration = &schema.migrations[applied];
        if (migration.digest != row.digest) {
            if (std.mem.eql(u8, migration.name, row.name.slice())) {
                return .{ .refused = .{ .changed = row } };
            }
            return .{ .refused = .{ .replaced = row } };
        }
        applied = row.number;
    }
    if (rows.code != c.SQLITE_OK) {
        const reason = unreadable_reason(db, rows.code);
        if (reason == .locked) return .{ .refused = reason };
        return record_unreadable("{s}", .{sqlite.error_message(db)});
    }
    if (applied == 0) return record_unreadable("the table is there and has no row", .{});
    return .{ .applied = applied };
}

/// The row the statement is on, or null when it is not one this server
/// writes.
fn applied_read(rows: *Statement) ?Applied {
    if (!rows.is(0, c.SQLITE_INTEGER)) return null;
    if (!rows.is(1, c.SQLITE_TEXT)) return null;
    if (!rows.is(2, c.SQLITE_BLOB)) return null;
    if (!rows.is(3, c.SQLITE_INTEGER)) return null;
    const number = std.math.cast(u16, rows.integer(0)) orelse return null;
    if (number == 0 or number > migrations_max) return null;
    const name = rows.bytes(1);
    if (!name_valid(name)) return null;
    const digest = rows.bytes(2);
    if (digest.len != digest_size) return null;
    return .{
        .number = number,
        .name = TextType(name_size_max).init(name),
        .digest = std.mem.readInt(Digest, digest[0..digest_size], .big),
        .recorded_at_ms = rows.integer(3),
    };
}

/// The number of the last migration applied, zero for none: for a tool
/// that reads a database of any server's (`replay.zig`).
pub fn number_read(db: *c.sqlite3) error{RecordUnreadable}!u16 {
    var exists = Statement.init(db, record_exists_sql);
    defer exists.deinit();

    if (!exists.step()) return error.RecordUnreadable;
    if (exists.integer(0) == 0) return 0;

    var last = Statement.init(db, "SELECT max(number) FROM tiger_web_migrations;");
    defer last.deinit();

    if (!last.step()) return error.RecordUnreadable;
    const number = std.math.cast(u16, last.integer(0)) orelse return error.RecordUnreadable;
    if (number == 0 or number > migrations_max) return error.RecordUnreadable;
    return number;
}

/// The tables as the last migration left them against the tables as
/// they are; null when they are the same.
fn objects_changed(db: *c.sqlite3, applied: u16) ?Refusal.Reason {
    assert(applied > 0);
    var rows = Statement.init(db, objects_changed_sql);
    defer rows.deinit();

    var reason: Refusal.Reason = .{ .schema_differs = .{
        .applied = applied,
        .objects = undefined,
        .objects_count = 0,
        .unlisted = 0,
    } };
    const differs = &reason.schema_differs;
    while (rows.step()) {
        if (differs.objects_count == listed_max) {
            differs.unlisted += 1;
            continue;
        }
        differs.objects[differs.objects_count] = .{
            .type = ObjectName.init(rows.bytes(0)),
            .name = ObjectName.init(rows.bytes(1)),
            .change = switch (rows.integer(2)) {
                0 => .added,
                1 => .changed,
                2 => .gone,
                else => unreachable,
            },
        };
        differs.objects_count += 1;
    }
    if (rows.code != c.SQLITE_OK) {
        const reading = unreadable_reason(db, rows.code);
        if (reading == .locked) return reading;
        return .{ .record_unreadable = Message.init(sqlite.error_message(db)) };
    }
    return if (differs.objects_count == 0) null else reason;
}

/// Every row whose foreign key names no row, or null when there is none.
/// Reads every row of every table with a REFERENCES.
fn foreign_keys_check(db: *c.sqlite3) ?Refusal.Reason {
    var rows = Statement.init(db, "PRAGMA foreign_key_check;");
    defer rows.deinit();

    var violations: Violations = .{};
    while (rows.step()) {
        const table = ObjectName.init(rows.bytes(0));
        const parent = ObjectName.init(rows.bytes(2));
        const rowid: ?i64 = if (rows.is(1, c.SQLITE_NULL)) null else rows.integer(1);
        const group = for (violations.groups[0..violations.groups_count]) |*group| {
            if (std.mem.eql(u8, group.table.slice(), table.slice()) and
                std.mem.eql(u8, group.parent.slice(), parent.slice())) break group;
        } else blk: {
            if (violations.groups_count == listed_max) {
                violations.rows_unlisted += 1;
                continue;
            }
            const group = &violations.groups[violations.groups_count];
            group.* = .{
                .table = table,
                .parent = parent,
                .rows = 0,
                .rowids = .{null} ** rowids_max,
            };
            violations.groups_count += 1;
            break :blk group;
        };
        if (group.rows < rowids_max) group.rowids[@intCast(group.rows)] = rowid;
        group.rows += 1;
    }
    if (rows.code != c.SQLITE_OK) {
        // A REFERENCES to columns that are not unique, which the build
        // refuses: SQLite cannot check it, here or at a write.
        const reading = unreadable_reason(db, rows.code);
        if (reading == .locked) return reading;
        return .{ .failed = .{
            .reason = .statement,
            .line = 0,
            .offset = 0,
            .message = Message.init(sqlite.error_message(db)),
        } };
    }
    return if (violations.groups_count == 0) null else .{ .foreign_keys = violations };
}

/// What a start checks before it changes anything: the record, the
/// tables and, when no migration is missing, the rows' foreign keys (a
/// migration checks them in its own transaction, and may be the one
/// that corrects them). Null when the server may go on to `migrate`.
pub fn check(db: *c.sqlite3, schema: *const Schema) ?Refusal {
    schema.check();
    switch (state_read(db, schema)) {
        .new => return null,
        .refused => |reason| return .{ .reason = reason },
        .applied => |applied| {
            assert(applied <= schema.migrations.len);
            if (applied < schema.migrations.len) return null;
            const reason = foreign_keys_check(db) orelse return null;
            return .{ .reason = reason };
        },
    }
}

// =====================================================================
// Changing the database
// =====================================================================

/// Who a start tells what it does, and what time it is.
pub const Report = struct {
    /// Null: nothing is said (tests, tools).
    writer: ?std.io.AnyWriter = null,
    /// The database as the command line named it.
    db_path: []const u8 = "",
    /// Written in the record.
    now_ms: i64 = 0,

    fn print(report: *const Report, comptime format: []const u8, arguments: anytype) void {
        const writer = report.writer orelse return;
        writer.print("{s}: " ++ format ++ "\n", .{report.db_path} ++ arguments) catch |err| {
            // The migration's outcome does not depend on who reads it.
            log.warn("a line on the migrations could not be written: {}", .{err});
        };
    }
};

/// Test only: called at each step of a transaction, so that a test can
/// copy the files as a process that died there leaves them.
pub threadlocal var test_stop: if (sqlite.test_hooks) ?*const fn (Stop) void else void =
    if (sqlite.test_hooks) null else {};

pub const Stop = enum {
    begun,
    statement_run,
    script_run,
    recorded,
    committed,
    checkpointed,
};

fn stop(point: Stop) void {
    if (!sqlite.test_hooks) return;
    if (test_stop) |hook| hook(point);
}

/// Bring the database to the server's schema: made from `schema.sql`
/// when it is new, each missing migration applied when it is behind.
/// Each is one transaction with its record. Null when the database is
/// the server's now. The connection keeps foreign keys unchecked:
/// `Storage.ready` turns them on.
pub fn migrate(db: *c.sqlite3, schema: *const Schema, report: *const Report) ?Refusal {
    schema.check();
    const count: u16 = @intCast(schema.migrations.len);
    const state = state_read(db, schema);
    if (state == .refused) return .{ .reason = state.refused };
    // No migration, no table, no record: the project's first migration
    // finds a new database.
    if (count == 0) return null;
    switch (state) {
        .refused => unreachable,
        .new => {
            if (transact(db, schema, .create, report.now_ms)) |refusal| return refusal;
            report.print("new database, made from schema.sql (migrations 1 to {d})", .{count});
        },
        .applied => |applied| {
            for (schema.migrations[applied..]) |*migration| {
                if (migration_apply(db, schema, migration, report)) |refusal| return refusal;
            }
        },
    }
    // Pair: what the transactions wrote, read back as the next start
    // will read it.
    const after = state_read(db, schema);
    assert(after == .applied);
    assert(after.applied == count);
    return null;
}

fn migration_apply(
    db: *c.sqlite3,
    schema: *const Schema,
    migration: *const Migration,
    report: *const Report,
) ?Refusal {
    // Said before it begins: a table made again can take minutes, and
    // whoever waits for the server should know for what.
    report.print("applying migration {d} ({s})", .{ migration.number, migration.name });
    var timer = std.time.Timer.start() catch unreachable;
    if (transact(db, schema, .{ .apply = migration }, report.now_ms)) |refusal| return refusal;
    report.print("migration {d} applied in {d} ms", .{
        migration.number,
        timer.read() / std.time.ns_per_ms,
    });
    return null;
}

const Unit = union(enum) {
    create,
    apply: *const Migration,

    fn number(unit: Unit) u16 {
        return switch (unit) {
            .create => 1,
            .apply => |migration| migration.number,
        };
    }
};

/// One transaction: the script, the checks after it, the record.
fn transact(db: *c.sqlite3, schema: *const Schema, unit: Unit, now_ms: i64) ?Refusal {
    // Before BEGIN: inside a transaction it does nothing. With foreign
    // keys on, the DROP of a table made again would delete its children
    // or be refused because of them.
    foreign_keys_set(db, false);
    // On the disk before the server goes on: the log's entries after
    // this one are the new schema's.
    synchronous_set(db, .full);
    defer synchronous_set(db, .normal);

    const begun = run(db, "BEGIN IMMEDIATE;");
    if (begun != c.SQLITE_OK) return .{
        .reason = unreadable_reason(db, begun),
        .applying = unit.number(),
    };
    stop(.begun);

    if (transact_body(db, schema, unit, now_ms)) |reason| {
        rollback(db);
        return .{ .reason = reason, .applying = unit.number() };
    }
    stop(.recorded);
    if (run(db, "COMMIT;") != c.SQLITE_OK) {
        const reason: Refusal.Reason = .{ .failed = failure_of(db, 0, 0) };
        rollback(db);
        return .{ .reason = reason, .applying = unit.number() };
    }
    assert(c.sqlite3_get_autocommit(db) != 0);
    stop(.committed);
    // A table made again is in the -wal file whole: give the room back
    // before the next one. Another reader of the file can hold it back,
    // which costs the room and nothing else.
    _ = run(db, "PRAGMA wal_checkpoint(TRUNCATE);");
    stop(.checkpointed);
    return null;
}

/// After a failed statement the transaction may be gone already: a
/// ROLLBACK conflict clause or a full disk ends it.
fn rollback(db: *c.sqlite3) void {
    if (c.sqlite3_get_autocommit(db) != 0) return;
    const code = run(db, "ROLLBACK;");
    assert(code == c.SQLITE_OK);
    assert(c.sqlite3_get_autocommit(db) != 0);
}

fn transact_body(
    db: *c.sqlite3,
    schema: *const Schema,
    unit: Unit,
    now_ms: i64,
) ?Refusal.Reason {
    // Read again now that no one else can write.
    switch (state_read(db, schema)) {
        .refused => |reason| return reason,
        .new => if (unit != .create) return .locked,
        .applied => |applied| {
            if (unit == .create or applied + 1 != unit.number()) return .locked;
        },
    }
    if (unit == .create) {
        if (run(db, record_create_sql) != c.SQLITE_OK) return .{ .failed = failure_of(db, 0, 0) };
    }
    const sql = switch (unit) {
        .create => schema.sql,
        .apply => |migration| migration.sql,
    };
    if (script_apply(db, sql, .start)) |reason| return reason;
    stop(.script_run);

    const recorded = switch (unit) {
        .create => schema.migrations,
        .apply => |migration| schema.migrations[migration.number - 1 ..][0..1],
    };
    for (recorded) |*migration| {
        if (!record_insert(db, migration, now_ms)) return .{ .failed = failure_of(db, 0, 0) };
    }
    if (run(db, schema_copy_sql) != c.SQLITE_OK) return .{ .failed = failure_of(db, 0, 0) };
    return null;
}

fn record_insert(db: *c.sqlite3, migration: *const Migration, now_ms: i64) bool {
    var insert = Statement.init(db, record_insert_sql);
    defer insert.deinit();

    if (insert.code != c.SQLITE_OK) return false;
    var code = c.sqlite3_bind_int64(insert.stmt, 1, migration.number);
    assert(code == c.SQLITE_OK);
    insert.bind_text(2, migration.name);
    var digest: [digest_size]u8 = undefined;
    std.mem.writeInt(Digest, &digest, migration.digest, .big);
    code = c.sqlite3_bind_blob(insert.stmt, 3, &digest, digest_size, null);
    assert(code == c.SQLITE_OK);
    code = c.sqlite3_bind_int64(insert.stmt, 4, now_ms);
    assert(code == c.SQLITE_OK);
    const row = insert.step();
    assert(!row);
    return insert.code == c.SQLITE_OK;
}

// =====================================================================
// Settings
// =====================================================================

/// A setting of SQLite's the server's safety rests on.
pub const Setting = struct {
    name: [:0]const u8,
    /// As it is set.
    value: [:0]const u8,
    /// As SQLite answers when asked for it.
    answer: []const u8,
    /// For the refusal: what goes wrong without it, and what to do.
    why: []const u8,
    help: []const u8,
};

/// Every setting the adapter depends on, set at each start and read
/// back: SQLite says nothing of one it does not take (a PRAGMA it does
/// not know, `foreign_keys` inside a transaction), and answers a
/// refused `journal_mode` with the mode it kept, as a row.
///
/// The others it depends on are set by a call that says so
/// (`Storage.open`: the busy timeout, no checkpoint on close), or by
/// where they matter (`synchronous=FULL` around a migration).
///
/// `journal_mode` last: it is the one that writes to the file, so a
/// refusal of any of them leaves the database as it was.
pub const settings = [_]Setting{
    .{
        // No write to the disk at each commit: safe against a process
        // killed, not against a machine that loses power, on storage
        // that does not keep what it was given (a cloud's block
        // storage does). Measured: 30,574 to 37,099 requests a second
        // (+21%) at 128 connections.
        .name = "synchronous",
        .value = "NORMAL",
        .answer = "1",
        .why = "it says when a commit is on the disk, which a database is recovered by",
        .help = connection_help,
    },
    .{
        .name = "foreign_keys",
        .value = "ON",
        .answer = "1",
        .why = "without it a REFERENCES in schema.sql refuses nothing",
        .help = connection_help,
    },
    .{
        .name = "ignore_check_constraints",
        .value = "OFF",
        .answer = "0",
        .why = "with it a CHECK in schema.sql refuses nothing",
        .help = connection_help,
    },
    .{
        .name = "journal_mode",
        .value = "WAL",
        .answer = "wal",
        .why = "in any other mode a program that reads the database stops the server's " ++
            "writes, and a machine that loses power can leave the file damaged",
        .help = "the database and its directory must be the server's to write, on a disk of " ++
            "this machine: SQLite's write-ahead log does not work on a network file system. " ++
            "Move it there with every file beside it",
    },
};

/// Of the settings of a connection, which do not depend on the file.
const connection_help = "this server was built with an SQLite that cannot do it: build it with " ++
    "the one the framework carries";

/// Set every one of `settings` and read it back: null, or the first
/// SQLite did not take, with nothing in the file changed.
pub fn settings_set(db: *c.sqlite3) ?Refusal {
    // Inside one, SQLite takes none of them.
    assert(c.sqlite3_get_autocommit(db) != 0);
    inline for (&settings) |*setting| {
        const code = run(db, "PRAGMA " ++ setting.name ++ "=" ++ setting.value ++ ";");
        const message = Message.init(if (code == c.SQLITE_OK) "" else sqlite.error_message(db));
        if (code & 0xff == c.SQLITE_BUSY) return .{ .reason = .locked };

        const kept = setting_read(db, setting);
        if (code != c.SQLITE_OK or !setting_holds(db, setting, kept.slice())) return .{
            .reason = .{ .setting = .{ .setting = setting, .kept = kept, .message = message } },
        };
    }
    settings_assert(db);
    return null;
}

/// Pair of `settings_set`: they still hold.
pub fn settings_assert(db: *c.sqlite3) void {
    inline for (&settings) |*setting| {
        const kept = setting_read(db, setting);
        assert(setting_holds(db, setting, kept.slice()));
    }
}

/// What SQLite answers for a setting; empty when it answers nothing.
fn setting_read(db: *c.sqlite3, comptime setting: *const Setting) Message {
    var read = Statement.init(db, "PRAGMA " ++ setting.name ++ ";");
    defer read.deinit();

    return Message.init(if (read.step()) read.bytes(0) else "");
}

fn setting_holds(db: *c.sqlite3, setting: *const Setting, kept: []const u8) bool {
    if (std.mem.eql(u8, kept, setting.answer)) return true;
    // A database in memory (the tests') has no file to log for. SQLite
    // names its file as empty.
    const file = c.sqlite3_db_filename(db, "main");
    const in_memory = file == null or file[0] == 0;
    return in_memory and std.mem.eql(u8, setting.name, "journal_mode") and
        std.mem.eql(u8, kept, "memory");
}

/// When a commit is on the disk (`settings`), and read it back.
fn synchronous_set(db: *c.sqlite3, comptime level: enum { normal, full }) void {
    assert(c.sqlite3_get_autocommit(db) != 0);
    const code = run(db, "PRAGMA synchronous=" ++ @tagName(level) ++ ";");
    assert(code == c.SQLITE_OK);

    var read = Statement.init(db, "PRAGMA synchronous;");
    defer read.deinit();

    const row = read.step();
    assert(row);
    assert(read.integer(0) == switch (level) {
        .normal => 1,
        .full => 2,
    });
}

/// Turn the check of foreign keys on or off, and read it back: the
/// statement says nothing when it does nothing, inside a transaction or
/// in an SQLite built without it.
pub fn foreign_keys_set(db: *c.sqlite3, on: bool) void {
    assert(c.sqlite3_get_autocommit(db) != 0);
    const code = run(db, if (on) "PRAGMA foreign_keys=ON;" else "PRAGMA foreign_keys=OFF;");
    assert(code == c.SQLITE_OK);
    assert(foreign_keys_read(db) == on);
}

pub fn foreign_keys_read(db: *c.sqlite3) bool {
    var read = Statement.init(db, "PRAGMA foreign_keys;");
    defer read.deinit();

    const row = read.step();
    assert(row);
    return read.integer(0) == 1;
}

// =====================================================================
// Running a script
// =====================================================================

/// `build`: on databases in memory, where a statement that works only on
/// an empty table is looked for. `start`: on the database.
pub const Purpose = enum { build, start };

/// Run a script of the project's in the transaction that is open, and
/// check what it left: the transaction, the framework's names, the
/// foreign keys. Null when all of it holds.
pub fn script_apply(db: *c.sqlite3, sql: []const u8, purpose: Purpose) ?Refusal.Reason {
    assert(c.sqlite3_get_autocommit(db) == 0);
    assert(!own_statement);
    // Installed for the script only. `Storage.ready` installs the
    // server's own after the last migration.
    var code = c.sqlite3_set_authorizer(db, authorize, null);
    assert(code == c.SQLITE_OK);
    defer {
        code = c.sqlite3_set_authorizer(db, null, null);
        assert(code == c.SQLITE_OK);
    }

    const reserved_before = reserved_count(db);
    if (script_run(db, sql, purpose)) |failure| return .{ .failed = failure };
    assert(c.sqlite3_get_autocommit(db) == 0);
    if (reserved_count(db) != reserved_before) return .{ .failed = .{
        .reason = .reserved_name,
        .line = 0,
        .offset = 0,
        .message = Message.init("a table was renamed to a name that begins with " ++
            protocol.table_name_reserved_prefix),
    } };
    return foreign_keys_check(db);
}

/// The objects whose name is the framework's.
fn reserved_count(db: *c.sqlite3) i64 {
    var count = Statement.init(db, "SELECT count(*) FROM sqlite_master " ++
        "WHERE name LIKE 'tiger\\_web\\_%' ESCAPE '\\';");
    defer count.deinit();

    const row = count.step();
    assert(row);
    return count.integer(0);
}

/// The script's statements, one after the other, so that a failure has a
/// line. The first that fails ends it.
fn script_run(db: *c.sqlite3, sql: []const u8, purpose: Purpose) ?ScriptFailure {
    assert(sql.len <= file_size_max);
    var offset: usize = 0;
    // Each pass goes on by a byte or more.
    while (offset < sql.len) {
        var stmt: ?*c.sqlite3_stmt = null;
        var tail: [*c]const u8 = null;
        altered_table = .{};
        const prepared = c.sqlite3_prepare_v2(
            db,
            sql.ptr + offset,
            @intCast(sql.len - offset),
            &stmt,
            &tail,
        );
        const begin = offset + blank_size(sql[offset..]);
        if (prepared != c.SQLITE_OK) {
            const within = c.sqlite3_error_offset(db);
            const at = if (within < 0) begin else offset + @as(usize, @intCast(within));
            return failure_of(db, line_of(sql, at), at);
        }
        const next = @intFromPtr(tail) - @intFromPtr(sql.ptr);
        if (next <= offset) return .{
            .reason = .statement,
            .line = line_of(sql, offset),
            .offset = @intCast(offset),
            .message = Message.init("the file holds a zero byte"),
        };
        assert(next <= sql.len);
        defer offset = next;

        const statement = stmt orelse continue; // Only a comment, or nothing.
        if (statement_run(db, statement, sql[offset..next], purpose)) |failure| {
            var result = failure;
            result.line = line_of(sql, begin);
            result.offset = @intCast(begin);
            return result;
        }
        stop(.statement_run);
    }
    return null;
}

/// Step one statement to its end and finalize it.
fn statement_run(
    db: *c.sqlite3,
    stmt: *c.sqlite3_stmt,
    text: []const u8,
    purpose: Purpose,
) ?ScriptFailure {
    const altered = altered_table;
    var columns_before: i64 = 0;
    if (purpose == .build and altered.len > 0) {
        if (empty_table_needed(db, text)) |message| {
            _ = c.sqlite3_finalize(stmt);
            return .{ .reason = .needs_empty_table, .line = 0, .offset = 0, .message = message };
        }
        columns_before = columns_count(db, altered.slice());
    }
    while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {}
    // The step's own code and message.
    if (c.sqlite3_finalize(stmt) != c.SQLITE_OK) {
        return failure_of(db, 0, 0);
    }
    // The authorizer denies every statement that ends it.
    assert(c.sqlite3_get_autocommit(db) == 0);
    if (purpose == .build and altered.len > 0) {
        if (columns_count(db, altered.slice()) > columns_before and
            reference_defaulted(db, altered.slice()))
        {
            return .{
                .reason = .needs_empty_table,
                .line = 0,
                .offset = 0,
                .message = Message.init("Cannot add a REFERENCES column with non-NULL default " ++
                    "value"),
            };
        }
    }
    return null;
}

/// What SQLite would refuse the ALTER TABLE for if the table had a row,
/// or null. SQLite compiles that refusal into the statement's program,
/// to be raised at the first row, so the program is asked and none of
/// its rules is written here: a NOT NULL column with no default, a
/// default that is no constant (the clock, an expression), a STORED
/// generated column.
fn empty_table_needed(db: *c.sqlite3, alter: []const u8) ?Message {
    const explain = "EXPLAIN ";
    // The statement is a developer's ALTER TABLE; one longer than this
    // is not looked at here and is the database's to refuse.
    var buffer: [16 * 1024]u8 = undefined;
    if (explain.len + alter.len > buffer.len) return null;
    stdx.copy_disjoint(.exact, u8, buffer[0..explain.len], explain);
    stdx.copy_disjoint(.exact, u8, buffer[explain.len..][0..alter.len], alter);

    var program = Statement.init(db, buffer[0 .. explain.len + alter.len]);
    defer program.deinit();

    // addr, opcode, p1, p2, p3, p4, p5, comment.
    const p4 = 5;
    while (program.step()) {
        const text = program.bytes(p4);
        if (std.ascii.startsWithIgnoreCase(text, "cannot add a")) return Message.init(text);
    }
    return null;
}

fn columns_count(db: *c.sqlite3, table: []const u8) i64 {
    var count = Statement.init(db, "SELECT count(*) FROM pragma_table_xinfo(?1);");
    defer count.deinit();

    count.bind_text(1, table);
    const row = count.step();
    assert(row);
    return count.integer(0);
}

/// The table's last column has a REFERENCES and a default that is not
/// NULL: given to every row there is, it names a row that may not be.
/// SQLite refuses it only while foreign keys are checked, and a
/// migration runs with them off.
fn reference_defaulted(db: *c.sqlite3, table: []const u8) bool {
    var found = Statement.init(db, "SELECT count(*) FROM pragma_table_xinfo(?1) x " ++
        "JOIN pragma_foreign_key_list(?1) f ON f.\"from\" = x.name COLLATE NOCASE " ++
        "WHERE x.cid = (SELECT max(cid) FROM pragma_table_xinfo(?1)) " ++
        "AND upper(x.dflt_value) != 'NULL';");
    defer found.deinit();

    found.bind_text(1, table);
    const row = found.step();
    assert(row);
    return found.integer(0) > 0;
}

/// The connection's last error as a failure. Called before anything else
/// is asked of the connection.
fn failure_of(db: *c.sqlite3, line: u32, offset: usize) ScriptFailure {
    const code = c.sqlite3_errcode(db);
    assert(code != c.SQLITE_OK);
    return .{
        .reason = switch (code & 0xff) {
            c.SQLITE_CONSTRAINT => .constraint,
            c.SQLITE_FULL => .disk_full,
            c.SQLITE_AUTH => .denied,
            else => .statement,
        },
        .line = line,
        .offset = @intCast(offset),
        .message = Message.init(sqlite.error_message(db)),
    };
}

/// The white space and comments the text begins with.
pub fn blank_size(sql: []const u8) usize {
    var position: usize = 0;
    while (position < sql.len) {
        const rest = sql[position..];
        if (std.ascii.isWhitespace(rest[0])) {
            position += 1;
        } else if (std.mem.startsWith(u8, rest, "--")) {
            position += std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const end = std.mem.indexOfPos(u8, rest, 2, "*/") orelse return sql.len;
            position += end + 2;
        } else break;
    }
    assert(position <= sql.len);
    return position;
}

fn line_of(sql: []const u8, offset: usize) u32 {
    assert(offset <= sql.len);
    return @intCast(1 + std.mem.count(u8, sql[0..offset], "\n"));
}
