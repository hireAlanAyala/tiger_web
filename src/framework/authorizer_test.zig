//! What a handler's SQL may not ask for (`authorizer.zig`), on the
//! server's own storage: the clock in every form SQLite has for it, and
//! randomness, refused whatever SQLite says of the statement; what is
//! left allowed; and SQLite asked for its list of functions, so that one
//! a new version adds is looked at. Through a server and a sidecar:
//! `sim_sidecar_sql_values.zig`. At the build: `annotation_queries_test.zig`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const authorizer = @import("authorizer.zig");
const marks = @import("marks.zig");
const proto = @import("protocol.zig");
const c = @import("sqlite.zig").c;

const Storage = @import("storage.zig").SqliteStorageType(null);
const SideEffect = authorizer.SideEffect;

const tables: [:0]const u8 =
    \\CREATE TABLE words (word);
    \\INSERT INTO words VALUES ('now');
    \\CREATE TABLE log (id INTEGER PRIMARY KEY, at NOT NULL);
    \\CREATE TABLE loose (id INTEGER PRIMARY KEY, at);
    \\CREATE TABLE stamped (id INTEGER PRIMARY KEY, at TEXT DEFAULT CURRENT_TIMESTAMP);
    \\CREATE TABLE dated (id INTEGER PRIMARY KEY, at TEXT DEFAULT CURRENT_DATE);
    \\CREATE TABLE timed (id INTEGER PRIMARY KEY, at TEXT DEFAULT CURRENT_TIME);
    \\CREATE TABLE computed (id INTEGER PRIMARY KEY, at DEFAULT (unixepoch('now', 'subsec')));
    \\CREATE TABLE drawn (id INTEGER PRIMARY KEY, code DEFAULT (random()));
    \\CREATE TABLE keyed (id INTEGER PRIMARY KEY, code DEFAULT (hex(randomblob(16))));
    \\CREATE TABLE parents (id TEXT PRIMARY KEY);
    \\INSERT INTO parents VALUES ('a');
    \\CREATE TABLE children (id INTEGER PRIMARY KEY, parent TEXT DEFAULT CURRENT_DATE
    \\    REFERENCES parents (id) ON DELETE SET DEFAULT);
    \\INSERT INTO children VALUES (1, 'a');
    \\CREATE TABLE seen (id INTEGER PRIMARY KEY, at);
    \\CREATE TABLE watched (id INTEGER PRIMARY KEY);
    \\CREATE TRIGGER watched_seen AFTER INSERT ON watched
    \\    BEGIN INSERT INTO seen (at) VALUES (datetime('now')); END;
    \\CREATE TABLE checked (at, CHECK (at < datetime('now')));
    \\CREATE VIEW today AS SELECT date('now') AS day;
    \\CREATE VIEW lucky AS SELECT random() AS n;
;

fn storage_open() !Storage {
    var storage = try Storage.init(":memory:");
    storage.script_execute(tables);
    return storage;
}

/// The texts as a sidecar sends a statement's parameters.
fn params_write(buffer: []u8, texts: []const []const u8) []const u8 {
    var pos: usize = 0;
    for (texts) |text| pos = proto.write_value(buffer, pos, .{ .text = text }).?;
    return buffer[0..pos];
}

fn query_expect(
    storage: *Storage,
    sql: []const u8,
    texts: []const []const u8,
    effect: ?SideEffect,
) !void {
    errdefer std.debug.print("{s}\n", .{sql});
    var params: [256]u8 = undefined;
    var out: [4096]u8 = undefined;
    const given = params_write(&params, texts);
    const number: u8 = @intCast(texts.len);
    // Twice: prepared, then found prepared, when it was.
    for (0..2) |_| {
        const rows = storage.query_raw(sql, given, number, .query_all, &out);
        try testing.expectEqual(effect == null, rows != null);
        try testing.expectEqual(effect, storage.raw_refused);
    }
    // A worker's own SQL may ask, before and after a handler's was refused.
    const mark = marks.check("refused");
    try testing.expect(storage.query_raw_worker(sql, given, number, .query_all, &out) != null);
    try mark.expect_not_hit();
    try testing.expectEqual(effect == null, storage.query_raw(
        sql,
        given,
        number,
        .query_all,
        &out,
    ) != null);
}

fn write_expect(
    storage: *Storage,
    sql: []const u8,
    texts: []const []const u8,
    effect: ?SideEffect,
) !void {
    errdefer std.debug.print("{s}\n", .{sql});
    var params: [256]u8 = undefined;
    const given = params_write(&params, texts);
    const before = c.sqlite3_total_changes64(storage.db);
    var view = Storage.WriteView.init(storage);
    storage.begin();
    const ran = view.execute_raw(sql, given, @intCast(texts.len), null);
    defer storage.rollback();

    try testing.expectEqual(effect == null, ran);
    if (effect) |asked| {
        // Its words, whatever SQLite said, or that it said nothing.
        try testing.expect(std.mem.startsWith(u8, storage.write_failure(), asked.words()));
    } else {
        try testing.expect(c.sqlite3_total_changes64(storage.db) > before);
    }
}

const functions_named = [_]struct { []const u8, SideEffect }{
    .{ "current_date", .clock },
    .{ "current_time", .clock },
    .{ "current_timestamp", .clock },
    .{ "random()", .randomness },
    .{ "randomblob(16)", .randomness },
};

test "side effects: each function refused by name, in a query and in a write" {
    var storage = try storage_open();
    defer storage.deinit();

    inline for (functions_named) |function| {
        const call, const effect = function;
        const queries = [_][]const u8{
            "SELECT " ++ call,
            "SELECT \t" ++ call ++ " AS a, 1",
            // No row to call it for: refused by its name all the same, also
            // after a worker's was prepared from this text.
            "SELECT " ++ call ++ " FROM log",
            "SELECT word FROM words ORDER BY " ++ call,
            "SELECT word FROM words WHERE word != hex(" ++ call ++ ")",
            "WITH a AS (SELECT " ++ call ++ " AS b) SELECT b FROM a",
        };
        for (queries) |sql| try query_expect(&storage, sql, &.{}, effect);
        const writes = [_][]const u8{
            "INSERT INTO log (at) VALUES (" ++ call ++ ")",
            "INSERT INTO log (at) SELECT " ++ call,
            "UPDATE words SET word = " ++ call,
            "DELETE FROM words WHERE word != hex(" ++ call ++ ")",
            "INSERT INTO log (id, at) VALUES (1, 1) ON CONFLICT (id) DO UPDATE SET at = " ++ call,
        };
        for (writes) |sql| try write_expect(&storage, sql, &.{}, effect);
    }
    try query_expect(&storage, "SELECT RANDOM()", &.{}, .randomness);
    try query_expect(&storage, "SELECT Current_Timestamp", &.{}, .clock);
    try query_expect(&storage, "SELECT n FROM lucky", &.{}, .randomness);
}

/// The date functions, with a place for the value that names the time.
const functions_date = [_][]const u8{
    "date(@)",                   "time(@)",                   "datetime(@)",
    "julianday(@)",              "unixepoch(@)",              "strftime('%s', @)",
    "timediff(@, '2020-01-01')", "timediff('2020-01-01', @)",
};

test "side effects: 'now' is an error in every date function, however it arrives" {
    var storage = try storage_open();
    defer storage.deinit();

    var sql_buf: [256]u8 = undefined;
    for (functions_date) |function| {
        const at = std.mem.indexOfScalar(u8, function, '@').?;
        const Form = struct { []const u8, []const u8, []const []const u8 };
        const forms = [_]Form{
            .{ "'now'", "", &.{} },
            .{ "'NOW'", "", &.{} },
            .{ "'subsec'", "", &.{} },
            .{ "'SubSecond'", "", &.{} },
            .{ "'no' || 'w'", "", &.{} },
            .{ "CAST('now' AS BLOB)", "", &.{} },
            .{ "?1", "", &.{"now"} },
            .{ "?1", "", &.{"subsec"} },
            .{ "word", " FROM words", &.{} },
            .{ "(SELECT word FROM words)", "", &.{} },
        };
        for (forms) |form| {
            const value, const from, const texts = form;
            const call = try std.fmt.bufPrint(sql_buf[0..128], "{s}{s}{s}", .{
                function[0..at], value, function[at + 1 ..],
            });
            inline for (.{ "SELECT {s}{s}", "SELECT coalesce({s}, 'none'){s}" }) |format| {
                const sql = try std.fmt.bufPrint(sql_buf[128..], format, .{ call, from });
                try query_expect(&storage, sql, texts, .clock);
            }
            // The column that takes no NULL, and the one that would keep it.
            inline for (.{ "log", "loose" }) |table| {
                const format = "INSERT INTO " ++ table ++ " (at) SELECT {s}{s}";
                const sql = try std.fmt.bufPrint(sql_buf[128..], format, .{ call, from });
                try write_expect(&storage, sql, texts, .clock);
            }
        }
        // A time that is given.
        inline for (.{ "'2026-12-25 10:00:00'", "2460000.5", "NULL" }) |value| {
            const sql = try std.fmt.bufPrint(&sql_buf, "SELECT {s}{s}{s}", .{
                function[0..at], value, function[at + 1 ..],
            });
            try query_expect(&storage, sql, &.{}, null);
        }
    }
    // Given no time at all.
    const none = [_][]const u8{
        "date()", "time()", "datetime()", "julianday()", "unixepoch()", "strftime('%Y')",
    };
    for (none) |call| {
        const sql = try std.fmt.bufPrint(&sql_buf, "SELECT {s}", .{call});
        try query_expect(&storage, sql, &.{}, .clock);
    }
    try testing.expectEqual(@as(i64, 0), count(&storage, "SELECT count(*) FROM log"));
    try testing.expectEqual(@as(i64, 0), count(&storage, "SELECT count(*) FROM loose"));
}

fn count(storage: *Storage, sql: []const u8) i64 {
    var out: [256]u8 = undefined;
    const rows = storage.query_raw(sql, "", 0, .query, &out).?;
    const header = proto.read_row_set_header(rows, 0).?;
    const row_count = proto.read_row_count(rows, header.pos).?;
    return proto.read_value(rows, row_count.pos).?.value.integer;
}

test "side effects: a query that finds nothing by the time is refused, not answered empty" {
    var storage = try storage_open();
    defer storage.deinit();

    // SQLite asks for the time at the first row it compares: a table with
    // none answers without it.
    const later = "SELECT id FROM stamped WHERE at > datetime('now')";
    try query_expect(&storage, later, &.{}, null);
    storage.script_execute("INSERT INTO stamped VALUES (1, '2020-01-01');");

    // No row, a row of zero, and a row before the one that asks.
    try query_expect(&storage, "SELECT id FROM stamped WHERE at > datetime('now')", &.{}, .clock);
    try query_expect(&storage, "SELECT count(*) FROM words WHERE word > date('now')", &.{}, .clock);
    try query_expect(
        &storage,
        "SELECT date(d) FROM (SELECT '2020-01-01' AS d UNION ALL SELECT 'now')",
        &.{},
        .clock,
    );
    try query_expect(&storage, "SELECT day FROM today", &.{}, .clock);
}

test "side effects: a default, a trigger and a foreign key's action are the statement's" {
    var storage = try storage_open();
    defer storage.deinit();

    inline for (.{ "stamped", "dated", "timed", "computed" }) |table| {
        try write_expect(&storage, "INSERT INTO " ++ table ++ " (id) VALUES (1)", &.{}, .clock);
        try write_expect(&storage, "INSERT INTO " ++ table ++ " VALUES (1, ?1)", &.{"t"}, null);
    }
    // SQLite's authorizer is not told of a default's functions.
    inline for (.{ "drawn", "keyed" }) |table| {
        const mark = marks.check("prepare_raw: refused");
        try write_expect(&storage, "INSERT INTO " ++ table ++ " DEFAULT VALUES", &.{}, .randomness);
        try mark.expect_not_hit();
        try write_expect(&storage, "INSERT INTO " ++ table ++ " VALUES (1, 2)", &.{}, null);
    }
    try write_expect(&storage, "INSERT INTO watched VALUES (1)", &.{}, .clock);
    try write_expect(&storage, "DELETE FROM parents", &.{}, .clock);
}

test "side effects: a conflict clause hides no refusal, and one that rolls back is told of" {
    var storage = try storage_open();
    defer storage.deinit();

    // The time that was not told is NULL, which the column refuses: the
    // row is left out, or the transaction ended, and SQLite says so.
    const insert = " INTO log (at) VALUES (datetime('now'))";
    try write_expect(&storage, "INSERT OR IGNORE" ++ insert, &.{}, .clock);
    try write_expect(&storage, "INSERT OR FAIL" ++ insert, &.{}, .clock);

    var view = Storage.WriteView.init(&storage);
    storage.begin();
    try testing.expect(view.execute_raw("DELETE FROM words", "", 0, null));
    try testing.expect(!view.execute_raw("INSERT OR ROLLBACK" ++ insert, "", 0, null));
    try testing.expect(!storage.in_transaction());
    try testing.expect(std.mem.startsWith(u8, storage.write_failure(), SideEffect.words(.clock)));
    storage.rollback();
    try testing.expectEqual(@as(i64, 1), count(&storage, "SELECT count(*) FROM words"));

    // SQLite's own refusal of a clock in a CHECK.
    storage.begin();
    defer storage.rollback();

    try testing.expect(!view.execute_raw("INSERT INTO checked VALUES ('2020')", "", 0, null));
    const said = "non-deterministic use of datetime() in a CHECK constraint";
    try testing.expect(std.mem.startsWith(u8, storage.write_failure(), said));
}

test "side effects: what gives one answer each time is allowed" {
    var storage = try storage_open();
    defer storage.deinit();

    const allowed = [_][]const u8{
        "SELECT datetime(1790000000, 'unixepoch')",
        "SELECT datetime('2026-12-25', '+1 day', 'start of month')",
        "SELECT strftime('%J %f', '2026-12-25')",
        "SELECT unixepoch('2026-12-25', 'subsec')",
        "SELECT date(' now'), date('nowhere'), 'now', 'random()'",
        "SELECT word AS random FROM words",
        "SELECT CASE WHEN 0 THEN date('now') END",
        "SELECT abs(-1), hex(zeroblob(4)), row_number() OVER (ORDER BY word) FROM words",
    };
    for (allowed) |sql| try query_expect(&storage, sql, &.{}, null);
}

/// The scalar functions SQLite does not mark deterministic and that are
/// allowed, each looked at.
const functions_other = [_][]const u8{
    // What the connection's last write did.
    "changes",
    "last_insert_rowid",
    // What it did since it was opened: the one that a run again changes.
    "total_changes",
    // Off: nothing turns extensions on, and SQLite answers "not authorized".
    "load_extension",
    // The operator MATCH, of a table that has none: always an error.
    "match",
    // Constants of the SQLite that is compiled in.
    "sqlite_compileoption_get",
    "sqlite_compileoption_used",
    "sqlite_source_id",
    "sqlite_version",
};

test "side effects: every function SQLite does not call deterministic has been looked at" {
    var db: ?*c.sqlite3 = null;
    try testing.expectEqual(c.SQLITE_OK, authorizer.open(":memory:", &db));
    defer _ = c.sqlite3_close(db);

    var stmt: ?*c.sqlite3_stmt = null;
    const sql = std.fmt.comptimePrint("SELECT DISTINCT name FROM pragma_function_list " ++
        "WHERE type = 's' AND (flags & {d}) = 0", .{c.SQLITE_DETERMINISTIC});
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, sql, -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt);

    var known: u32 = 0;
    while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
        const name: [*c]const u8 = c.sqlite3_column_text(stmt, 0);
        errdefer std.debug.print("SQLite's `{s}` is not known here\n", .{name});
        const refused = authorizer.denied(.handler, c.SQLITE_FUNCTION, null, name);
        const allowed = for (functions_other) |other| {
            if (std.mem.eql(u8, other, std.mem.span(name))) break true;
        } else false;
        try testing.expect(refused != allowed);
        try testing.expect(!authorizer.denied(.worker, c.SQLITE_FUNCTION, null, name));
        known += 1;
    }
    try testing.expectEqual(functions_named.len + functions_other.len, known);
}

test "side effects: the connection's random and randomblob are SQLite's for a worker" {
    var storage = try storage_open();
    defer storage.deinit();

    var out: [512]u8 = undefined;
    const sql = "SELECT count(DISTINCT random()) + count(DISTINCT randomblob(16)) AS n, " ++
        "min(typeof(random())), min(length(randomblob(16))), min(length(randomblob(-1))) " ++
        "FROM (VALUES (1), (2), (3), (4), (5), (6), (7), (8))";
    const rows = storage.query_raw_worker(sql, "", 0, .query_all, &out).?;
    const header = proto.read_row_set_header(rows, 0).?;
    var pos = proto.read_row_count(rows, header.pos).?.pos;
    const expected = [_]proto.Value{
        .{ .integer = 16 }, .{ .text = "integer" }, .{ .integer = 16 }, .{ .integer = 1 },
    };
    for (expected) |value| {
        const read = proto.read_value(rows, pos).?;
        try testing.expectEqualDeep(value, read.value);
        pos = read.pos;
    }
    // Over what a value may be, as SQLite's own.
    const huge = "SELECT randomblob(1 << 40)";
    try testing.expect(storage.query_raw_worker(huge, "", 0, .query_all, &out) == null);
    // The time is the machine's.
    const late = "SELECT unixepoch('now') > unixepoch('2026-01-01') AS n";
    const told = storage.query_raw_worker(late, "", 0, .query_all, &out).?;
    const told_header = proto.read_row_set_header(told, 0).?;
    const told_pos = proto.read_row_count(told, told_header.pos).?.pos;
    try testing.expectEqual(@as(i64, 1), proto.read_value(told, told_pos).?.value.integer);
}

/// How long a child that is to stop is given: it does a millisecond's
/// work. The longest a busy machine should ever make of that.
const child_stop_max_ms = 30 * std.time.ms_per_s;

/// The status a child stopped with. One that does not stop is killed
/// and fails its test with what it was doing, where waiting for it held
/// CI for hours: on aarch64 Linux a panic can write its trace without
/// end, since Zig 0.14.1's unwinder leaves where a frame starts out of
/// what `DW_CFA_restore_state` restores (std/debug/SelfInfo.zig).
fn child_stopped(child: std.posix.pid_t) !u32 {
    assert(child > 0);
    var timer = try std.time.Timer.start();
    while (timer.read() < child_stop_max_ms * std.time.ns_per_ms) {
        const result = std.posix.waitpid(child, std.posix.W.NOHANG);
        if (result.pid == child) return result.status;
        assert(result.pid == 0);
        std.time.sleep(std.time.ns_per_ms);
    }
    for ([_][]const u8{ "status", "wchan", "syscall" }) |name| {
        var path_buf: [64]u8 = undefined;
        var state_buf: [4096]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/{s}", .{ child, name });
        const state = std.fs.cwd().readFile(path, &state_buf) catch |err| @errorName(err);
        std.debug.print("the child's {s}:\n{s}\n", .{ name, state });
    }
    try std.posix.kill(child, std.posix.SIG.KILL);
    _ = std.posix.waitpid(child, 0);
    return error.ChildDidNotStop;
}

test "side effects: a Zig handler's SQL stops the server, and never reads as no row" {
    const Row = struct { at: i64 };
    const Asks = enum { query, query_all, execute, named };
    for (std.enums.values(Asks)) |asks| {
        var storage = try storage_open();
        defer storage.deinit();

        storage.script_execute("INSERT INTO stamped VALUES (1, '2020-01-01');");

        const child = try std.posix.fork();
        if (child == 0) {
            // Its panic's words are not this test's. Opened to be read:
            // a panic that cannot write its first line aborts there,
            // without the trace of its stack, which on aarch64 Linux
            // Zig 0.14.1 may write without end (`child_stopped`).
            const nowhere = std.posix.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch
                std.posix.exit(1);
            std.posix.dup2(nowhere, std.posix.STDERR_FILENO) catch std.posix.exit(1);
            std.posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch std.posix.exit(1);
            switch (asks) {
                .query => _ = storage.query(Row, "SELECT unixepoch(?1) AS at;", .{"now"}),
                .query_all => _ = storage.query_all(
                    Row,
                    2,
                    "SELECT id AS at FROM stamped WHERE at > unixepoch('now') LIMIT 2;",
                    .{},
                ),
                .execute => {
                    storage.begin();
                    _ = storage.execute("INSERT INTO loose (at) VALUES (unixepoch());", .{});
                },
                .named => _ = storage.query(Row, "SELECT random() AS at;", .{}),
            }
            std.posix.exit(0);
        }
        const status = try child_stopped(child);
        errdefer std.debug.print("{s}: status {d}\n", .{ @tagName(asks), status });
        try testing.expect(std.posix.W.IFSIGNALED(status));
        try testing.expectEqual(@as(u32, std.posix.SIG.ABRT), std.posix.W.TERMSIG(status));
    }
}
