//! The build's side of a project's tables (`framework/migrations.zig`,
//! `docs/internal/decision-database.md`): `schema.sql` and
//! `migrations/` are read, proved to make the same database, written
//! beside the project file and named in it, for the server's compile to
//! embed.
//!
//! The proof is made by SQLite and not by reading the SQL: `schema.sql`
//! makes one database in memory, the migrations one after the other
//! make a second, each through the function a server's start runs
//! (`migrations.script_apply`), and what the two hold is compared:
//!
//! - every table, index, trigger and view, by the tokens of the SQL
//!   SQLite keeps for it. Comments, white space, the case of words and
//!   the quotes of a name say nothing and are not compared. Everything
//!   else is: the order of columns, defaults, every constraint. Two
//!   ways of writing one meaning count as different, which copying the
//!   text settles; nothing different is taken for the same.
//! - every table's rows, by value. The two databases are given clocks
//!   that differ, so that a row that takes a value from the clock
//!   differs at every build and not at one in a thousand.
//!
//! So a migration that was forgotten is an error of the build, before
//! any database is touched, and a new database and a migrated one are
//! the same. Only a row that a real database holds and breaks a new
//! constraint is left for the start to find.
//!
//! What is refused is said in the build's words
//! (`build_diagnostic_schema.zig`), each at its place in the file.

const std = @import("std");
const assert = std.debug.assert;

const authorizer = @import("framework/authorizer.zig");
const diagnostic = @import("build_diagnostic.zig");
const migrations = @import("framework/migrations.zig");
const sqlite = @import("framework/sqlite.zig");
const c = sqlite.c;

const Span = diagnostic.Span;
const Kind = diagnostic.Kind;

pub const schema_name = "schema.sql";
pub const migrations_dir = "migrations";
/// Where the copies are written, beside the project file.
const embed_dir = "schema";

/// The entries of `migrations/` the build is given before it stops: the
/// migrations a project may have, and as many again of hidden files,
/// which it passes over. A directory with more is not one of migrations.
const entries_max = 2 * migrations.migrations_max;

/// A file as it was read. Its place among the scan's files, for the
/// diagnostics, is given when it is said something of.
pub const Source = struct { name: []const u8, bytes: []const u8 };

pub const Input = struct {
    /// Null when the project has no `schema.sql`.
    schema: ?[]const u8,
    /// Null when it has no `migrations/`. Sorted by name.
    migrations: ?[]const Source,

    pub const none: Input = .{ .schema = null, .migrations = null };
};

// =====================================================================
// Reading
// =====================================================================

/// What is refused before a file's text is read: said of its path, with
/// nothing shown.
const Reader = struct {
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    files: *std.ArrayList(diagnostic.File),
    /// The project's directory as the messages name it: empty for the
    /// working directory.
    prefix: []const u8,

    fn refuse(reader: *Reader, kind: Kind, path: []const u8, name: []const u8) !void {
        try reader.files.append(.{
            .path = try reader.path_of(path),
            .content = "",
        });
        reader.diagnostics.add(diagnostic.make(
            kind,
            @intCast(reader.files.items.len - 1),
            .{ .start = 0, .end = 0 },
            .{ .annotation = null, .name = name },
        ));
    }

    fn path_of(reader: *const Reader, path: []const u8) ![]const u8 {
        if (reader.prefix.len == 0) return path;
        return std.fs.path.join(reader.arena, &.{ reader.prefix, path });
    }

    /// The file's text, or null when it is refused.
    fn read(reader: *Reader, dir: std.fs.Dir, name: []const u8, path: []const u8) !?[]const u8 {
        const size_max = migrations.file_size_max;
        const bytes = dir.readFileAlloc(reader.arena, name, size_max) catch |err| {
            switch (err) {
                error.OutOfMemory => return err,
                error.FileTooBig => try reader.refuse(.schema_file_too_large, path, ""),
                else => try reader.refuse(.schema_file_unreadable, path, @errorName(err)),
            }
            return null;
        };
        return bytes;
    }
};

/// Read `schema.sql` and `migrations/` of the project in `project`. What
/// cannot be read, or is named as no migration is, joins the diagnostics.
pub fn read(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    files: *std.ArrayList(diagnostic.File),
    project: std.fs.Dir,
    prefix: []const u8,
) !Input {
    var reader: Reader = .{
        .arena = arena,
        .diagnostics = diagnostics,
        .files = files,
        .prefix = prefix,
    };
    const has_schema = if (project.access(schema_name, .{})) true else |err| switch (err) {
        error.FileNotFound => false,
        else => true, // Read, to say why it cannot be.
    };
    var input: Input = .none;
    if (has_schema) input.schema = try reader.read(project, schema_name, schema_name);

    var dir = project.openDir(migrations_dir, .{ .iterate = true, .no_follow = true }) catch |err| {
        switch (err) {
            error.FileNotFound => return input,
            else => try reader.refuse(.migrations_not_directory, migrations_dir, @errorName(err)),
        }
        return input;
    };
    defer dir.close();

    input.migrations = try directory_read(&reader, dir);
    return input;
}

fn directory_read(reader: *Reader, dir: std.fs.Dir) ![]const Source {
    var names = std.ArrayList([]const u8).init(reader.arena);
    var entries: u32 = 0;
    var iterator = dir.iterate();
    while (try iterator.next()) |entry| {
        entries += 1;
        if (entries > entries_max) {
            try reader.refuse(.migrations_too_many, migrations_dir, "");
            return &.{};
        }
        if (entry.name[0] == '.') continue;
        try names.append(try reader.arena.dupe(u8, entry.name));
    }
    // The order of the system's listing is nobody's.
    std.mem.sort([]const u8, names.items, {}, name_less);

    var sources = std.ArrayList(Source).init(reader.arena);
    for (names.items) |name| {
        const path = try std.fs.path.join(reader.arena, &.{ migrations_dir, name });
        if (!migrations.name_valid(name) or migrations.name_number(name) == 0) {
            try reader.refuse(.migration_name, path, "");
            continue;
        }
        const bytes = try reader.read(dir, name, path) orelse continue;
        try sources.append(.{ .name = name, .bytes = bytes });
    }
    if (sources.items.len > migrations.migrations_max) {
        try reader.refuse(.migrations_too_many, migrations_dir, "");
        return &.{};
    }
    return sources.items;
}

fn name_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

// =====================================================================
// Checking
// =====================================================================

/// The checks' state: one build's.
const Checker = struct {
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    files: *std.ArrayList(diagnostic.File),
    schema: []const u8,
    /// The places among `files` of `schema.sql` and of each migration.
    schema_file: u16,
    sources: []const Source,
    sources_file: []const u16,

    fn say(
        checker: *Checker,
        kind: Kind,
        file: u16,
        span: Span,
        name: []const u8,
    ) void {
        checker.diagnostics.add(diagnostic.make(kind, file, span, .{
            .annotation = null,
            .name = name,
        }));
    }

    /// The line's text from the offset on: what a failed statement's
    /// caret is under.
    fn say_statement(checker: *Checker, kind: Kind, file: u16, at: u32, name: []const u8) void {
        const content = checker.files.items[file].content;
        const start = @min(at, content.len);
        const end = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse content.len;
        const line = std.mem.trimRight(u8, content[start..end], " \t\r;");
        checker.say(kind, file, .{
            .start = @intCast(start),
            .end = @intCast(start + line.len),
        }, name);
    }
};

/// The tables `schema.sql` makes, for what is checked against them
/// (`annotation_queries.zig`). The caller closes the database.
pub const Tables = struct {
    made: Database,
    input: Input,
    /// The newest migration's place among the scan's files; null in a
    /// project that has none.
    migration_newest: ?u16,
};

/// Hold the project's tables to everything the module comment says.
/// Every file joins `files`, so that a diagnostic can show it. What is
/// wrong is in `diagnostics`. Returned are the tables `schema.sql` makes,
/// also when the migrations do not make the same; a project with neither
/// has none, as its server refuses a database that has any. Null when
/// `schema.sql` does not make tables a statement can be held to.
pub fn check(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    files: *std.ArrayList(diagnostic.File),
    input: Input,
    prefix: []const u8,
) !?Tables {
    const errors_before = diagnostics.errors_total;
    var reader: Reader = .{
        .arena = arena,
        .diagnostics = diagnostics,
        .files = files,
        .prefix = prefix,
    };
    if (input.schema == null and input.migrations == null) {
        return .{ .made = try Database.open(.early), .input = input, .migration_newest = null };
    }
    if (input.schema == null) {
        try reader.refuse(.schema_missing, schema_name, "");
        return null;
    }
    const sources = input.migrations orelse &.{};
    if (sources.len == 0) {
        try reader.refuse(.migrations_missing, migrations_dir, "");
        return null;
    }

    const schema = input.schema.?;
    try files.append(.{ .path = try reader.path_of(schema_name), .content = schema });
    const schema_file: u16 = @intCast(files.items.len - 1);
    const sources_file = try arena.alloc(u16, sources.len);
    for (sources, sources_file) |source, *file| {
        try files.append(.{
            .path = try reader.path_of(
                try std.fs.path.join(arena, &.{ migrations_dir, source.name }),
            ),
            .content = source.bytes,
        });
        file.* = @intCast(files.items.len - 1);
    }
    var checker: Checker = .{
        .arena = arena,
        .diagnostics = diagnostics,
        .files = files,
        .schema = schema,
        .schema_file = schema_file,
        .sources = sources,
        .sources_file = sources_file,
    };
    try numbers_check(&reader, sources);
    try sizes_check(&reader, schema, sources);
    if (diagnostics.errors_total > errors_before) return null;
    return .{
        .made = try databases_check(&checker) orelse return null,
        .input = input,
        .migration_newest = sources_file[sources_file.len - 1],
    };
}

/// 1 to n, none missing and none twice.
fn numbers_check(reader: *Reader, sources: []const Source) !void {
    var expected: u16 = 1;
    for (sources, 0..) |source, index| {
        const number = migrations.name_number(source.name);
        const path = try std.fs.path.join(reader.arena, &.{ migrations_dir, source.name });
        if (number == expected) {
            expected += 1;
        } else if (number < expected) {
            assert(index > 0);
            try reader.refuse(.migration_number_twice, path, sources[index - 1].name);
        } else {
            const missing = try std.fmt.allocPrint(reader.arena, "{d:0>4}", .{expected});
            try reader.refuse(.migration_number_missing, path, missing);
            expected = number + 1;
        }
    }
}

fn sizes_check(reader: *Reader, schema: []const u8, sources: []const Source) !void {
    if (migrations.blank_size(schema) == schema.len) {
        try reader.refuse(.migration_empty, schema_name, "");
    }
    var total: usize = schema.len;
    for (sources) |source| {
        const path = try std.fs.path.join(reader.arena, &.{ migrations_dir, source.name });
        if (migrations.blank_size(source.bytes) == source.bytes.len) {
            try reader.refuse(.migration_empty, path, "");
        }
        const before = total;
        total += source.bytes.len;
        const max = migrations.total_size_max;
        if (total > max and before <= max) try reader.refuse(.migrations_too_large, path, "");
    }
}

/// The database `schema.sql` made, or null when it could not be run, or
/// a foreign key of it is wrong (every write to its table would be
/// refused for the one mistake).
fn databases_check(checker: *Checker) !?Database {
    const made = try Database.open(.early);
    errdefer made.close();

    const errors_before = checker.diagnostics.errors_total;
    const failure_schema = made.script_run(checker.schema);
    if (failure_schema) |*reason| {
        failure_say(checker, checker.schema_file, reason);
    } else {
        try references_check(checker, made);
    }
    const whole = checker.diagnostics.errors_total == errors_before;
    try migrations_check(checker, made, failure_schema == null);
    if (failure_schema == null) try defaults_check(checker, made);
    if (whole) return made;
    made.close();
    return null;
}

/// Every column whose default reads the clock or draws randomness: the
/// server refuses a handler's INSERT that takes it, and SQLite's
/// authorizer, which the check of the handlers' SQL asks, is not told of
/// a default's functions. The refusal's own function runs each.
fn defaults_check(checker: *Checker, made: Database) !void {
    const arena = checker.arena;
    var watched: ?*c.sqlite3 = null;
    const code = authorizer.open(":memory:", &watched);
    defer _ = c.sqlite3_close(watched);

    if (code != c.SQLITE_OK) return error.SqliteOpenFailed;

    for (try objects_read(arena, made)) |object| {
        if (!std.mem.eql(u8, object.type, "table")) continue;
        const columns = try query(arena, made, "SELECT name, dflt_value FROM " ++
            "pragma_table_xinfo(?1) WHERE dflt_value IS NOT NULL ORDER BY cid;", &.{object.name});
        for (columns) |column| {
            const select = try std.fmt.allocPrint(arena, "SELECT ({s}\n);", .{column[1]});
            const effect = authorizer.default_refused(watched.?, select) orelse continue;
            const name = try std.fmt.allocPrint(arena, "the default of `{s}.{s}` {s}", .{
                object.name,
                column[0],
                switch (effect) {
                    .clock => "reads the clock",
                    .randomness => "draws randomness",
                },
            });
            checker.diagnostics.add(diagnostic.make(
                .schema_default_changes,
                checker.schema_file,
                schema_span(checker, object.name, column[0]),
                .{ .annotation = null, .name = name },
            ));
        }
    }
}

/// The migrations, one after the other, and what they made against
/// `made`, unless `schema.sql` was not run to its end.
fn migrations_check(checker: *Checker, made: Database, made_whole: bool) !void {
    const migrated = try Database.open(.late);
    defer migrated.close();

    for (checker.sources, checker.sources_file) |source, file| {
        const reason = migrated.script_run(source.bytes) orelse continue;
        // The next ones were written for the tables this one makes.
        return failure_say(checker, file, &reason);
    }
    if (!made_whole) return;

    const compared = try objects_compare(checker, made, migrated);
    // Rows of tables that differ are not worth a word.
    if (compared) try rows_compare(checker, made, migrated);
}

/// What SQLite, or the framework, refused of a script.
fn failure_say(checker: *Checker, file: u16, reason: *const migrations.Refusal.Reason) void {
    switch (reason.*) {
        .failed => |*failure| checker.say_statement(switch (failure.reason) {
            .denied, .reserved_name => .migration_refused_sql,
            .needs_empty_table => .migration_needs_empty_table,
            .constraint, .disk_full, .statement => .migration_failed,
        }, file, failure.offset, failure.message.slice()),
        .foreign_keys => |*violations| {
            var buffer: [diagnostic.name_size_max]u8 = undefined;
            const group = &violations.groups[0];
            const said = std.fmt.bufPrint(&buffer, "a row of {s} names no row of {s}", .{
                group.table.slice(), group.parent.slice(),
            }) catch &buffer;
            checker.say_statement(.migration_failed, file, 0, said);
        },
        // In memory, made a moment ago, and only read by this process.
        .newer,
        .changed,
        .replaced,
        .unrecorded,
        .locked,
        .record_unreadable,
        .schema_differs,
        .unreadable,
        .setting,
        => unreachable,
    }
}

// =====================================================================
// A database in memory
// =====================================================================

/// Which of the two clocks a database is given.
pub const Clock = enum { early, late };

/// Milliseconds since the Julian epoch, as SQLite asks for them:
/// 2001-02-03 04:05:06 and 2002-03-04 05:06:07, which share no field.
fn clock_ms(comptime clock: Clock) i64 {
    const unix_ms: i64 = switch (clock) {
        .early => 981_173_106_000,
        .late => 1_015_218_367_000,
    };
    const julian_1970_ms = 210_866_760_000_000;
    return julian_1970_ms + unix_ms;
}

fn ClockType(comptime clock: Clock) type {
    return struct {
        const vfs_name = "kissly-build-" ++ @tagName(clock);
        var vfs: c.sqlite3_vfs = undefined;

        fn time_ms(_: [*c]c.sqlite3_vfs, out: [*c]c.sqlite3_int64) callconv(.c) c_int {
            out.* = clock_ms(clock);
            return c.SQLITE_OK;
        }

        fn time_days(_: [*c]c.sqlite3_vfs, out: [*c]f64) callconv(.c) c_int {
            out.* = @as(f64, @floatFromInt(clock_ms(clock))) / std.time.ms_per_day;
            return c.SQLITE_OK;
        }

        /// SQLite's own file system with another clock.
        fn register() void {
            if (c.sqlite3_vfs_find(vfs_name) != null) return;
            vfs = c.sqlite3_vfs_find(null).*;
            vfs.zName = vfs_name;
            vfs.pNext = null;
            vfs.xCurrentTime = time_days;
            vfs.xCurrentTimeInt64 = time_ms;
            const code = c.sqlite3_vfs_register(&vfs, 0);
            assert(code == c.SQLITE_OK);
        }
    };
}

pub const Database = struct {
    db: *c.sqlite3,

    pub fn open(clock: Clock) !Database {
        const name: [*:0]const u8 = switch (clock) {
            inline else => |which| blk: {
                ClockType(which).register();
                break :blk ClockType(which).vfs_name;
            },
        };
        var db: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_MEMORY;
        if (c.sqlite3_open_v2(":memory:", &db, flags, name) != c.SQLITE_OK) {
            _ = c.sqlite3_close(db);
            return error.SqliteOpenFailed;
        }
        migrations.foreign_keys_set(db.?, false);
        return .{ .db = db.? };
    }

    pub fn close(database: Database) void {
        const code = c.sqlite3_close(database.db);
        assert(code == c.SQLITE_OK);
    }

    pub fn exec(database: Database, sql: [*:0]const u8) void {
        const code = c.sqlite3_exec(database.db, sql, null, null, null);
        assert(code == c.SQLITE_OK);
    }

    /// The script in a transaction of its own, as at a start. Null when
    /// it was committed.
    pub fn script_run(database: Database, sql: []const u8) ?migrations.Refusal.Reason {
        database.exec("BEGIN;");
        const reason = migrations.script_apply(database.db, sql, .build) orelse {
            database.exec("COMMIT;");
            return null;
        };
        // A conflict clause of ROLLBACK has ended it already.
        if (c.sqlite3_get_autocommit(database.db) == 0) database.exec("ROLLBACK;");
        return reason;
    }
};

/// The rows of a query, each a list of texts kept in the arena.
pub fn query(
    arena: std.mem.Allocator,
    database: Database,
    sql: []const u8,
    arguments: []const []const u8,
) ![]const []const []const u8 {
    var stmt: ?*c.sqlite3_stmt = null;
    const prepared =
        c.sqlite3_prepare_v2(database.db, sql.ptr, @intCast(sql.len), &stmt, null);
    if (prepared != c.SQLITE_OK) return error.SqliteQueryFailed;
    defer _ = c.sqlite3_finalize(stmt);

    for (arguments, 1..) |argument, index| {
        const code = c.sqlite3_bind_text(
            stmt,
            @intCast(index),
            argument.ptr,
            @intCast(argument.len),
            null,
        );
        assert(code == c.SQLITE_OK);
    }
    var rows = std.ArrayList([]const []const u8).init(arena);
    const columns: usize = @intCast(c.sqlite3_column_count(stmt));
    while (true) {
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return rows.items,
            else => return error.SqliteQueryFailed,
        }
        const row = try arena.alloc([]const u8, columns);
        for (row, 0..) |*cell, column| {
            const text: ?[*]const u8 = c.sqlite3_column_text(stmt, @intCast(column));
            const len: usize = @intCast(c.sqlite3_column_bytes(stmt, @intCast(column)));
            cell.* = if (text) |pointer| try arena.dupe(u8, pointer[0..len]) else "";
        }
        try rows.append(row);
    }
}

/// The last migration that changed the object of this name, by the SQL
/// SQLite keeps for it: its place among `sources`. Null when none makes
/// it, and when one of them does not run.
pub fn last_changed(
    arena: std.mem.Allocator,
    sources: []const Source,
    name: []const u8,
) !?usize {
    const database = try Database.open(.early);
    defer database.close();

    var changed: ?usize = null;
    var before: []const []const []const u8 = &.{};
    for (sources, 0..) |source, index| {
        if (database.script_run(source.bytes) != null) return null;
        const now = try query(arena, database, "SELECT sql FROM sqlite_master " ++
            "WHERE name = ?1 COLLATE NOCASE;", &.{name});
        if (!rows_same(before, now)) changed = index;
        before = now;
    }
    return changed;
}

// =====================================================================
// SQL, by its tokens
// =====================================================================

pub const Token = struct {
    kind: enum {
        /// A keyword, a name or a number, not in quotes.
        word,
        /// A name in `"`, `` ` `` or `[]`.
        name,
        /// A text or a blob, in `'`.
        text,
        symbol,
    },
    span: Span,

    pub fn slice(token: Token, sql: []const u8) []const u8 {
        return token.span.text(sql);
    }

    /// The name it is, without its quotes; empty when it is none.
    pub fn named(token: Token, sql: []const u8) []const u8 {
        const bytes = token.slice(sql);
        return switch (token.kind) {
            .word => bytes,
            // A quote alone, at the end: nothing closes it.
            .name => if (bytes.len < 2) "" else bytes[1 .. bytes.len - 1],
            .text, .symbol => "",
        };
    }

    pub fn is(token: Token, sql: []const u8, word: []const u8) bool {
        return std.ascii.eqlIgnoreCase(token.named(sql), word);
    }

    /// The same thing said: names and words in any case, everything else
    /// as it is written. A name in quotes is the one without, but for a
    /// word SQLite gives a meaning: `DEFAULT "current_timestamp"` is a
    /// text, and without the quotes the clock.
    fn same(a: Token, a_sql: []const u8, b: Token, b_sql: []const u8) bool {
        const a_named = a.named(a_sql);
        const b_named = b.named(b_sql);
        if (a_named.len > 0 and b_named.len > 0) {
            if (!std.ascii.eqlIgnoreCase(a_named, b_named)) return false;
            return a.kind == b.kind or !word_has_meaning(a_named);
        }
        return a.kind == b.kind and std.mem.eql(u8, a.slice(a_sql), b.slice(b_sql));
    }
};

/// SQLite's keywords, and the two words it reads as numbers.
fn word_has_meaning(word: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(word, "true")) return true;
    if (std.ascii.eqlIgnoreCase(word, "false")) return true;
    return c.sqlite3_keyword_check(word.ptr, @intCast(word.len)) != 0;
}

/// The tokens of SQL. White space and comments are none; a quote that
/// nothing closes runs to the end.
pub fn tokens_of(arena: std.mem.Allocator, sql: []const u8) ![]const Token {
    var tokens = std.ArrayList(Token).init(arena);
    var position: usize = 0;
    while (true) {
        position += migrations.blank_size(sql[position..]);
        if (position == sql.len) return tokens.items;
        const start = position;
        const kind: @FieldType(Token, "kind") = switch (sql[start]) {
            '\'' => .text,
            '"', '`', '[' => .name,
            'a'...'z', 'A'...'Z', '0'...'9', '_', '$', 0x80...0xff => .word,
            else => .symbol,
        };
        position = switch (kind) {
            .text, .name => quoted_end(sql, start),
            .word => word_end(sql, start),
            .symbol => start + 1,
        };
        assert(position > start);
        const span: Span = .{ .start = @intCast(start), .end = @intCast(position) };
        try tokens.append(.{ .kind = kind, .span = span });
    }
}

/// Past the closing quote. A quote written twice is one within.
fn quoted_end(sql: []const u8, start: usize) usize {
    const quote: u8 = if (sql[start] == '[') ']' else sql[start];
    var position = start + 1;
    while (position < sql.len) : (position += 1) {
        if (sql[position] != quote) continue;
        if (quote == ']' or position + 1 == sql.len or sql[position + 1] != quote) {
            return position + 1;
        }
        position += 1;
    }
    return sql.len;
}

fn word_end(sql: []const u8, start: usize) usize {
    var position = start;
    const number = std.ascii.isDigit(sql[start]);
    while (position < sql.len) : (position += 1) {
        const byte = sql[position];
        if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80) continue;
        if (number and byte == '.') continue;
        break;
    }
    return position;
}

pub fn tokens_same(arena: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
    const a_tokens = try tokens_of(arena, a);
    const b_tokens = try tokens_of(arena, b);
    if (a_tokens.len != b_tokens.len) return false;
    for (a_tokens, b_tokens) |a_token, b_token| {
        if (!a_token.same(a, b_token, b)) return false;
    }
    return true;
}

/// Where a script makes the object, and the tokens of its statement.
const Place = struct { name: Token, statement: []const Token };

/// `CREATE [UNIQUE] TABLE|INDEX|TRIGGER|VIEW [IF NOT EXISTS] <name>`,
/// the last one of this name; null when the script has none.
fn object_place(tokens: []const Token, sql: []const u8, name: []const u8) ?Place {
    var place: ?Place = null;
    for (tokens, 0..) |token, index| {
        if (token.kind != .word or !token.is(sql, "CREATE")) continue;
        if (index > 0 and !std.mem.eql(u8, tokens[index - 1].slice(sql), ";")) continue;
        // The longest way to the name is seven words after CREATE.
        const head = tokens[index + 1 .. @min(tokens.len, index + 1 + 7)];
        for (head) |candidate| {
            if (candidate.kind == .symbol) {
                // `main.items`: the name is after the point.
                if (std.mem.eql(u8, candidate.slice(sql), ".")) continue;
                break;
            }
            if (!candidate.is(sql, name)) continue;
            place = .{ .name = candidate, .statement = statement_tokens(tokens[index..], sql) };
            break;
        }
    }
    return place;
}

/// To the `;` outside every bracket, or the end. A trigger's body holds
/// `;`: its statement is cut short, which only a table's is read for.
fn statement_tokens(tokens: []const Token, sql: []const u8) []const Token {
    for (tokens, 0..) |token, index| {
        if (std.mem.eql(u8, token.slice(sql), ";")) return tokens[0..index];
    }
    return tokens;
}

/// The definition of a column in a CREATE TABLE: its tokens, the name
/// first, to the `,` or `)` that ends it.
fn column_tokens(statement: []const Token, sql: []const u8, column: []const u8) ?[]const Token {
    var depth: u32 = 0;
    var start: ?usize = null;
    var begins = false;
    for (statement, 0..) |token, index| {
        const byte = if (token.kind == .symbol) token.slice(sql)[0] else 0;
        if (start) |first| {
            if (depth == 1 and (byte == ',' or byte == ')')) return statement[first..index];
        } else if (begins and depth == 1 and token.is(sql, column)) {
            start = index;
        }
        begins = (byte == '(' and depth == 0) or (byte == ',' and depth == 1);
        if (byte == '(') depth += 1;
        if (byte == ')') depth -|= 1;
    }
    return null;
}

// =====================================================================
// Comparing
// =====================================================================

const Object = struct { type: []const u8, name: []const u8, sql: []const u8 };

fn objects_read(arena: std.mem.Allocator, database: Database) ![]const Object {
    const rows = try query(arena, database, "SELECT type, name, sql FROM sqlite_master " ++
        "WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY type = 'table' DESC, name;", &.{});
    const objects = try arena.alloc(Object, rows.len);
    for (rows, objects) |row, *object| {
        object.* = .{ .type = row[0], .name = row[1], .sql = row[2] };
    }
    return objects;
}

fn object_find(objects: []const Object, name: []const u8) ?Object {
    for (objects) |object| {
        if (std.ascii.eqlIgnoreCase(object.name, name)) return object;
    }
    return null;
}

fn objects_same(checker: *Checker, a: Object, b: Object) !bool {
    if (!std.mem.eql(u8, a.type, b.type)) return false;
    return tokens_same(checker.arena, a.sql, b.sql);
}

/// True when the two hold the same tables, indexes, triggers and views.
fn objects_compare(checker: *Checker, made: Database, migrated: Database) !bool {
    const made_objects = try objects_read(checker.arena, made);
    const migrated_objects = try objects_read(checker.arena, migrated);
    const errors_before = checker.diagnostics.errors_total;
    for (made_objects) |object| {
        const other = object_find(migrated_objects, object.name) orelse {
            const span = schema_span(checker, object.name, null);
            checker.say(.schema_not_migrated, checker.schema_file, span, object.name);
            continue;
        };
        if (try objects_same(checker, object, other)) continue;
        try object_differs(checker, made, migrated, object, other);
    }
    for (migrated_objects) |object| {
        if (object_find(made_objects, object.name) != null) continue;
        const at = try migration_place(checker, object.name, null);
        checker.say(.migration_not_in_schema, at.file, at.span, object.name);
    }
    return checker.diagnostics.errors_total == errors_before;
}

/// One object in both and not the same: a table's columns one by one,
/// and when they are the same, or it is no table, the object.
fn object_differs(
    checker: *Checker,
    made: Database,
    migrated: Database,
    object: Object,
    other: Object,
) !void {
    const arena = checker.arena;
    var said = false;
    if (std.mem.eql(u8, object.type, "table")) {
        const made_columns = try query(arena, made, columns_sql, &.{object.name});
        const migrated_columns = try query(arena, migrated, columns_sql, &.{object.name});
        var missing: u32 = 0;
        for (made_columns) |column| {
            if (!column_in(migrated_columns, column[0])) missing += 1;
        }
        for (made_columns) |column| {
            if (column_in(migrated_columns, column[0])) continue;
            said = true;
            const span = schema_span(checker, object.name, column[0]);
            const name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ object.name, column[0] });
            var said_column = diagnostic.make(
                .schema_not_migrated,
                checker.schema_file,
                span,
                .{ .annotation = null, .name = name },
            );
            if (missing == 1) {
                said_column.help_code =
                    try migration_written(checker, made, migrated, object.name, column[0]);
            }
            checker.diagnostics.add(said_column);
        }
        for (migrated_columns) |column| {
            if (column_in(made_columns, column[0])) continue;
            said = true;
            const at = try migration_place(checker, object.name, column[0]);
            const name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ object.name, column[0] });
            checker.say(.migration_not_in_schema, at.file, at.span, name);
        }
    }
    if (!said) try words_differ(checker, object, other);
}

/// The first word in which the two differ: under it in `schema.sql`, what
/// each has there, and the object as the migrations leave it.
fn words_differ(checker: *Checker, object: Object, other: Object) !void {
    const arena = checker.arena;
    const tokens = try tokens_of(arena, object.sql);
    const other_tokens = try tokens_of(arena, other.sql);
    const both = @min(tokens.len, other_tokens.len);
    const index = for (tokens[0..both], other_tokens[0..both], 0..) |token, other_token, index| {
        if (!token.same(object.sql, other_token, other.sql)) break index;
    } else both;
    assert(index < tokens.len or index < other_tokens.len);

    const word = if (index < tokens.len) tokens[index].slice(object.sql) else null;
    const other_word =
        if (index < other_tokens.len) other_tokens[index].slice(other.sql) else null;
    const name = try std.fmt.allocPrint(arena, "{s} here, {s} after the migrations", .{
        try word_shown(arena, word, other_word),
        try word_shown(arena, other_word, word),
    });
    var said = diagnostic.make(
        .schema_object_differs,
        checker.schema_file,
        try schema_word_span(checker, object, tokens, index),
        .{ .annotation = null, .name = name },
    );
    const at: Span = if (index < other_tokens.len) other_tokens[index].span else .{
        .start = @intCast(other.sql.len),
        .end = @intCast(other.sql.len),
    };
    // Null for a migration that runs under one clock and not the other.
    const changed = try last_changed(arena, checker.sources, object.name);
    said.help_code = try std.fmt.allocPrint(
        arena,
        "`{s}` as the migrations leave it{s}{s}:\n{s}",
        .{
            object.name,
            if (changed != null) ", last changed by " else "",
            if (changed) |index_changed| checker.sources[index_changed].name else "",
            try sql_shown(arena, other.sql, at),
        },
    );
    checker.diagnostics.add(said);
}

/// The most bytes of a word, or of a row's value, that are shown: enough
/// to know it by. More is cut, with `...`.
const shown_size_max = 40;
/// The lines shown of an object's SQL, the word that differs among them,
/// and the columns of a row.
const shown_lines_max = 12;
const shown_columns_max = 6;

/// `text` on one line, or the part of a long one in which it differs
/// from `other`.
fn cut(arena: std.mem.Allocator, text: []const u8, other: []const u8) ![]const u8 {
    const part = try cut_part(arena, text, other);
    return std.mem.replaceOwned(u8, arena, part, "\n", "\\n");
}

fn cut_part(arena: std.mem.Allocator, text: []const u8, other: []const u8) ![]const u8 {
    if (text.len <= shown_size_max) return text;
    const common = std.mem.indexOfDiff(u8, text, other) orelse 0;
    // A few words before the difference, to know the place by.
    const start = character_start(text, if (common < shown_size_max / 2)
        0
    else
        @min(common - shown_size_max / 4, text.len - shown_size_max));
    const end = character_start(text, start + shown_size_max);
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{
        if (start > 0) "..." else "",
        text[start..end],
        if (end < text.len) "..." else "",
    });
}

/// Not within a character: where the one at `at` starts.
fn character_start(text: []const u8, at: usize) usize {
    var start = @min(at, text.len);
    while (start > 0 and start < text.len and text[start] & 0xC0 == 0x80) start -= 1;
    return start;
}

fn word_shown(arena: std.mem.Allocator, word: ?[]const u8, other: ?[]const u8) ![]const u8 {
    const text = word orelse return "the end";
    return std.fmt.allocPrint(arena, "`{s}`", .{try cut(arena, text, other orelse "")});
}

/// Where `schema.sql` has the word at `index` of the object's SQL as
/// SQLite keeps it, which is the statement from the name on: the last
/// word when the SQL ends before `index`, and the name when the word is
/// before it (`UNIQUE`), or is not found there (an ALTER TABLE follows).
fn schema_word_span(
    checker: *Checker,
    object: Object,
    kept: []const Token,
    index: usize,
) !Span {
    const sql = checker.schema;
    const tokens = try tokens_of(checker.arena, sql);
    const place = object_place(tokens, sql, object.name) orelse
        return .{ .start = 0, .end = 1 };
    const name = for (tokens, 0..) |token, position| {
        if (token.span.start == place.name.span.start) break position;
    } else unreachable;
    const kept_name = for (kept, 0..) |token, position| {
        if (position > 0 and token.is(object.sql, object.name)) break position;
    } else return place.name.span;
    const word = @min(index, kept.len - 1);
    if (word <= kept_name) return place.name.span;
    const at = name + (word - kept_name);
    if (at >= tokens.len) return place.name.span;
    if (!tokens[at].same(sql, kept[word], object.sql)) return place.name.span;
    return tokens[at].span;
}

/// The lines around `at`, with a caret under it.
fn sql_shown(arena: std.mem.Allocator, sql: []const u8, at: Span) ![]const u8 {
    assert(at.end <= sql.len);
    const line_at = std.mem.count(u8, sql[0..at.start], "\n");
    const lines_count = std.mem.count(u8, sql, "\n") + 1;
    const last_first = lines_count -| shown_lines_max;
    const first = @min(line_at -| shown_lines_max / 2, last_first);
    var out = std.ArrayList(u8).init(arena);
    if (first > 0) try out.appendSlice("...\n");
    var start: usize = 0;
    var lines = std.mem.splitScalar(u8, sql, '\n');
    var number: usize = 0;
    while (lines.next()) |line| : (number += 1) {
        defer start += line.len + 1;

        if (number < first) continue;
        if (number == first + shown_lines_max) {
            try out.appendSlice("...\n");
            break;
        }
        try out.writer().print("{s}\n", .{std.mem.trimRight(u8, line, "\r")});
        if (number != line_at) continue;
        const before = characters(line[0 .. at.start - start]);
        // Past the end of what is shown of a line.
        if (before >= diagnostic.line_columns_max) continue;
        const end = @min(at.end - start, line.len);
        const under = @max(1, characters(line[at.start - start .. end]));
        try out.appendNTimes(' ', before);
        try out.appendNTimes('^', @min(under, diagnostic.line_columns_max - before));
        try out.append('\n');
    }
    return std.mem.trimRight(u8, out.items, "\n");
}

fn characters(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

fn column_in(columns: []const []const []const u8, name: []const u8) bool {
    for (columns) |column| {
        if (std.ascii.eqlIgnoreCase(column[0], name)) return true;
    }
    return false;
}

/// Where `schema.sql` makes the object, or its column. The file's first
/// character when it is not found by its words (a table SQLite makes for
/// a virtual one).
fn schema_span(checker: *Checker, object: []const u8, column: ?[]const u8) Span {
    const start: Span = .{ .start = 0, .end = 1 };
    const tokens = tokens_of(checker.arena, checker.schema) catch return start;
    const place = object_place(tokens, checker.schema, object) orelse return start;
    const name = column orelse return place.name.span;
    const definition = column_tokens(place.statement, checker.schema, name) orelse
        return place.name.span;
    return definition[0].span;
}

/// The last migration that names the object (and the column), and where
/// it first does: the migration a developer looks for.
fn migration_place(
    checker: *Checker,
    object: []const u8,
    column: ?[]const u8,
) !struct { file: u16, span: Span } {
    var index = checker.sources.len;
    while (index > 0) {
        index -= 1;
        const sql = checker.sources[index].bytes;
        const tokens = try tokens_of(checker.arena, sql);
        const named = column orelse object;
        const found = for (tokens) |token| {
            if (token.is(sql, named)) break token;
        } else continue;
        if (column != null) {
            for (tokens) |token| {
                if (token.is(sql, object)) break;
            } else continue;
        }
        return .{ .file = checker.sources_file[index], .span = found.span };
    }
    return .{ .file = checker.sources_file[0], .span = .{ .start = 0, .end = 1 } };
}

/// The one migration the build writes for a developer: a new column.
/// Null unless it ran, SQLite would run it on a table with rows, and the
/// table is then what `schema.sql` makes: the words are `schema.sql`'s
/// own, so a column written in the middle, or a default SQLite does not
/// take, is not offered. Nor is one whose CHECK names another column:
/// whether the rows pass it is not known here.
fn migration_written(
    checker: *Checker,
    made: Database,
    migrated: Database,
    table: []const u8,
    column: []const u8,
) !?[]const u8 {
    const arena = checker.arena;
    const tokens = try tokens_of(arena, checker.schema);
    const place = object_place(tokens, checker.schema, table) orelse return null;
    const definition = column_tokens(place.statement, checker.schema, column) orelse return null;
    const text = checker.schema[definition[0].span.start..definition[definition.len - 1].span.end];
    const statement = try std.fmt.allocPrint(arena, "ALTER TABLE {s} ADD COLUMN {s};", .{
        place.name.slice(checker.schema), text,
    });

    migrated.exec("BEGIN;");
    defer migrated.exec("ROLLBACK;");

    // A row that is there gets the default, which has to pass the column's
    // own CHECK: SQLite looks only at the rows there are, and here are none.
    const probe = try std.fmt.allocPrint(arena, "CREATE TABLE kissly_probe ({s}); " ++
        "INSERT INTO kissly_probe DEFAULT VALUES;", .{text});
    if (migrations.script_apply(migrated.db, probe, .build) != null) return null;
    if (migrations.script_apply(migrated.db, statement, .build) != null) return null;
    const wanted = object_find(try objects_read(arena, made), table).?;
    const got = object_find(try objects_read(arena, migrated), table).?;
    if (!try objects_same(checker, wanted, got)) return null;

    return try std.fmt.allocPrint(arena, "-- {s}/{d:0>4}_{s}.sql\n{s}", .{
        migrations_dir,
        checker.sources.len + 1,
        try label_of(arena, table, column),
        statement,
    });
}

/// `add_items_weight`, held to what a migration's name may hold.
fn label_of(arena: std.mem.Allocator, table: []const u8, column: []const u8) ![]const u8 {
    const label = try std.fmt.allocPrint(arena, "add_{s}_{s}", .{ table, column });
    for (label) |*byte| {
        byte.* = std.ascii.toLower(byte.*);
        if (!std.ascii.isLower(byte.*) and !std.ascii.isDigit(byte.*)) byte.* = '_';
    }
    return label[0..@min(label.len, migrations.label_size_max)];
}

/// Every table's rows, by value, in both. `quote` writes a value so that
/// two different ones are never one text; the rows are sorted by it, as
/// nothing says which was inserted first.
fn rows_compare(checker: *Checker, made: Database, migrated: Database) !void {
    const arena = checker.arena;
    for (try objects_read(arena, made)) |object| {
        if (!std.mem.eql(u8, object.type, "table")) continue;
        const made_rows = try rows_read(arena, made, object.name);
        const migrated_rows = try rows_read(arena, migrated, object.name);
        if (rows_same(made_rows, migrated_rows)) continue;

        // The same table once more under the other clock: what agrees
        // then took a value from the clock.
        const again = try Database.open(.late);
        defer again.close();

        const kind: Kind = if (again.script_run(checker.schema) == null and
            rows_same(try rows_read(arena, again, object.name), migrated_rows))
            .schema_row_from_clock
        else
            .schema_rows_differ;
        const span = schema_span(checker, object.name, null);
        var said = diagnostic.make(
            kind,
            checker.schema_file,
            span,
            .{ .annotation = null, .name = object.name },
        );
        if (kind == .schema_rows_differ) {
            const columns = try query(arena, made, columns_sql, &.{object.name});
            said.help_code = try rows_shown(arena, columns, made_rows, migrated_rows);
        }
        checker.diagnostics.add(said);
    }
}

/// The first row that differs, from both sides: the two that share the
/// value of the first column, the key most often; or the first that only
/// one side has. The rows are sorted.
fn rows_shown(
    arena: std.mem.Allocator,
    columns: []const []const []const u8,
    made: []const []const []const u8,
    migrated: []const []const []const u8,
) ![]const u8 {
    const made_only = try rows_only(arena, made, migrated);
    const migrated_only = try rows_only(arena, migrated, made);
    assert(made_only.len + migrated_only.len > 0);

    var pair: [2]?[]const []const u8 = .{
        if (made_only.len > 0) made_only[0] else null,
        if (migrated_only.len > 0) migrated_only[0] else null,
    };
    var made_index: usize = 0;
    var migrated_index: usize = 0;
    while (made_index < made_only.len and migrated_index < migrated_only.len) {
        const row = made_only[made_index];
        const other = migrated_only[migrated_index];
        switch (std.mem.order(u8, row[0], other[0])) {
            .lt => made_index += 1,
            .gt => migrated_index += 1,
            .eq => {
                pair = .{ row, other };
                break;
            },
        }
    } else if (made_only.len > 0) {
        // No two of one key: the row of one side, and that the other
        // has none of it.
        pair[1] = null;
    }
    var out = std.ArrayList(u8).init(arena);
    try out.appendSlice("schema.sql makes:     ");
    try row_write(arena, &out, columns, pair[0], pair[1]);
    try out.appendSlice("\nthe migrations make: ");
    try row_write(arena, &out, columns, pair[1], pair[0]);
    if (@max(made_only.len, migrated_only.len) > 1 or pair[0] == null or pair[1] == null) {
        try out.writer().print("\nrows only schema.sql makes: {d}; only the migrations: {d}", .{
            made_only.len, migrated_only.len,
        });
    }
    return out.items;
}

/// The rows of `rows` that `others` does not have, or has fewer times.
fn rows_only(
    arena: std.mem.Allocator,
    rows: []const []const []const u8,
    others: []const []const []const u8,
) ![]const []const []const u8 {
    var only = std.ArrayList([]const []const u8).init(arena);
    var index: usize = 0;
    for (rows) |row| {
        while (index < others.len and row_less({}, others[index], row)) index += 1;
        if (index < others.len and !row_less({}, row, others[index])) {
            index += 1;
        } else {
            try only.append(row);
        }
    }
    return only.items;
}

/// `name = 'free', seats = 3`: the first column, and those in which the
/// row differs from `other`; every column when there is no other.
fn row_write(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    columns: []const []const []const u8,
    row_shown: ?[]const []const u8,
    other: ?[]const []const u8,
) !void {
    const row = row_shown orelse return out.appendSlice("no such row");
    assert(row.len == columns.len);
    var written: u32 = 0;
    var left: u32 = 0;
    for (row, columns, 0..) |cell, column, index| {
        const other_cell = if (other) |cells| cells[index] else "";
        if (index > 0 and std.mem.eql(u8, cell, other_cell)) continue;
        if (written == shown_columns_max) {
            left += 1;
            continue;
        }
        if (written > 0) try out.appendSlice(", ");
        try out.writer().print("{s} = {s}", .{
            try cut(arena, column[0], ""), try cut(arena, cell, other_cell),
        });
        written += 1;
    }
    if (left > 0) try out.writer().print(", and {d} more columns", .{left});
}

const columns_sql = "SELECT name FROM pragma_table_xinfo(?1) ORDER BY cid;";

fn rows_read(
    arena: std.mem.Allocator,
    database: Database,
    table: []const u8,
) ![]const []const []const u8 {
    const columns = try query(arena, database, columns_sql, &.{table});
    var sql = std.ArrayList(u8).init(arena);
    try sql.appendSlice("SELECT ");
    for (columns, 0..) |column, index| {
        if (index > 0) try sql.appendSlice(", ");
        try sql.writer().print("quote({s})", .{try identifier(arena, column[0])});
    }
    try sql.writer().print(" FROM {s};", .{try identifier(arena, table)});
    const rows = try arena.dupe([]const []const u8, try query(arena, database, sql.items, &.{}));
    std.mem.sort([]const []const u8, rows, {}, row_less);
    return rows;
}

pub fn identifier(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const doubled = try std.mem.replaceOwned(u8, arena, name, "\"", "\"\"");
    return std.fmt.allocPrint(arena, "\"{s}\"", .{doubled});
}

fn row_less(_: void, a: []const []const u8, b: []const []const u8) bool {
    assert(a.len == b.len);
    for (a, b) |a_cell, b_cell| {
        const order = std.mem.order(u8, a_cell, b_cell);
        if (order != .eq) return order == .lt;
    }
    return false;
}

fn rows_same(a: []const []const []const u8, b: []const []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |a_row, b_row| {
        if (a_row.len != b_row.len) return false;
        for (a_row, b_row) |a_cell, b_cell| {
            if (!std.mem.eql(u8, a_cell, b_cell)) return false;
        }
    }
    return true;
}

// =====================================================================
// Foreign keys
// =====================================================================

/// What SQLite does not say when a table is made: a REFERENCES to a
/// table that is not there, and one that is checked only at the COMMIT.
fn references_check(checker: *Checker, made: Database) !void {
    const sql = checker.schema;
    const tokens = try tokens_of(checker.arena, sql);
    const orphans = try query(checker.arena, made, "SELECT DISTINCT m.name, f.\"table\" " ++
        "FROM sqlite_master m, pragma_foreign_key_list(m.name) f WHERE m.type = 'table' " ++
        "AND NOT EXISTS (SELECT 1 FROM sqlite_master p WHERE p.type = 'table' " ++
        "AND p.name = f.\"table\" COLLATE NOCASE) ORDER BY 1, 2;", &.{});
    for (orphans) |orphan| {
        var span = schema_span(checker, orphan[0], null);
        if (object_place(tokens, sql, orphan[0])) |place| {
            for (place.statement, 0..) |token, index| {
                if (index == 0 or !token.is(sql, orphan[1])) continue;
                if (!place.statement[index - 1].is(sql, "REFERENCES")) continue;
                span = token.span;
                break;
            }
        }
        checker.say(.foreign_key_no_parent, checker.schema_file, span, orphan[1]);
    }

    for (tokens, 0..) |token, index| {
        if (index + 3 > tokens.len or token.kind != .word) continue;
        if (!token.is(sql, "DEFERRABLE")) continue;
        if (!tokens[index + 1].is(sql, "INITIALLY")) continue;
        if (!tokens[index + 2].is(sql, "DEFERRED")) continue;
        if (index > 0 and tokens[index - 1].is(sql, "NOT")) continue;
        checker.say(.foreign_key_deferred, checker.schema_file, .{
            .start = token.span.start,
            .end = tokens[index + 2].span.end,
        }, "");
    }
}

// =====================================================================
// The project file, and what is written beside it
// =====================================================================

/// Write the files the project file embeds into `out_dir`, the project
/// file's directory, and remove those of an earlier build.
pub fn write(arena: std.mem.Allocator, out_dir: []const u8, input: Input) !void {
    var dir = try std.fs.cwd().openDir(out_dir, .{});
    defer dir.close();

    try dir.deleteTree(embed_dir);
    const schema = input.schema orelse return;
    try dir.makePath(embed_dir);
    try dir.writeFile(.{ .sub_path = embed_dir ++ "/" ++ schema_name, .data = schema });
    for (input.migrations.?) |source| {
        const path = try std.fs.path.join(arena, &.{ embed_dir, source.name });
        try dir.writeFile(.{ .sub_path = path, .data = source.bytes });
    }
}

/// The project file's text for the tables: empty for a project that has
/// none. As `zig fmt` writes it.
pub fn project_text(arena: std.mem.Allocator, input: Input) ![]const u8 {
    const schema = input.schema orelse return "";
    var out = std.ArrayList(u8).init(arena);
    const w = out.writer();
    try w.writeAll(
        \\
        \\/// The project's tables: schema.sql makes a new database, and the
        \\/// migrations bring an older one to the same (the build proved it).
        \\/// Each with the SHA-256 of its bytes, which the server checks when it
        \\/// starts and keeps in the database with each migration it applies.
        \\pub fn schema(comptime Schema: type, comptime Migration: type) Schema {
        \\    const migrations: []const Migration = &.{
        \\
    );
    for (input.migrations.?, 1..) |source, number| {
        assert(migrations.name_number(source.name) == number);
        try w.print("        .{{\n            .number = {d},\n            .name = \"{s}\",\n", .{
            number, source.name,
        });
        try w.print("            .sql = @embedFile(\"{s}/{s}\"),\n", .{ embed_dir, source.name });
        try w.print("            .digest = 0x{x:0>64},\n        }},\n", .{
            migrations.digest_of(source.bytes),
        });
    }
    try w.writeAll("    };\n    return .{\n");
    try w.print("        .sql = @embedFile(\"{s}/{s}\"),\n", .{ embed_dir, schema_name });
    try w.print("        .digest = 0x{x:0>64},\n", .{migrations.digest_of(schema)});
    try w.writeAll("        .migrations = migrations,\n    };\n}\n");
    return out.items;
}
