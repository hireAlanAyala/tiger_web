//! What a handler's SQL may not do, in two halves:
//!
//! - what SQLite's authorizer is told of while it prepares a statement
//!   (`denied`). One function for the two that ask: the server, for
//!   every statement it runs (`authorize` in `storage.zig`), and the
//!   build, for every statement it reads in a handler file
//!   (`annotation_queries.zig`), so that what the build lets through is
//!   what the server prepares;
//! - what only shows when a statement runs: that it asked for the time
//!   or for randomness (`refused`). A side effect of SQL would make a
//!   handler run again on the same action (a live page, a replay, the
//!   log's writes run again) give another answer.
//!
//! A migration is held to refusals of its own (`migrations.authorize`).

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const c = @import("sqlite.zig").c;

/// Whose statement it is: a handler's; a script's of the process's own
/// that makes its tables (`Storage.script_execute`: a test, a benchmark
/// or a simulation), which may make and drop tables and is otherwise
/// held to the same; or a worker's, whose run is not run again and may
/// read the clock and draw randomness, in SQL as in its own language,
/// and is otherwise held to the same.
pub const By = enum { handler, script, worker };

/// What a handler's SQL may not ask for.
pub const SideEffect = enum {
    clock,
    randomness,

    /// Why the statement was refused and what to write, for the failure's
    /// record and the server's log.
    pub fn words(effect: SideEffect) []const u8 {
        return switch (effect) {
            .clock => "the SQL asks for the current time ('now', a date function given no " ++
                "time, or a column's default): pass the action's time, ctx.now, as a parameter",
            .randomness => "the SQL draws randomness: draw it with ctx.random and pass it as " ++
                "a parameter",
        };
    }
};

/// The functions of SQLite's that are nothing but a side effect, refused
/// by name. `date`, `time`, `datetime`, `julianday`, `unixepoch`,
/// `strftime` and `timediff` are not here: they read the clock only when
/// a value they are given says so, which may be a parameter's or a
/// column's, and are refused when they do (`clock_read`). The test
/// "every function SQLite does not call deterministic" asks SQLite for
/// its list, so that a version with a new one fails it.
const functions_refused = [_]struct { name: []const u8, effect: SideEffect }{
    .{ .name = "current_date", .effect = .clock },
    .{ .name = "current_time", .effect = .clock },
    .{ .name = "current_timestamp", .effect = .clock },
    .{ .name = "random", .effect = .randomness },
    .{ .name = "randomblob", .effect = .randomness },
};

/// Whether the action is denied, so that the statement is not prepared:
///
/// - any action on a table, index, trigger or view whose name begins
///   with `protocol.table_name_reserved_prefix`: reading or writing it,
///   creating, dropping or altering it, a trigger on it, an index of it.
///   A trigger or view of the project's that reads or writes it is
///   denied too: SQLite asks about the actions of the trigger and view
///   bodies a statement runs, when it prepares that statement;
/// - ATTACH and DETACH: another connection's file, or this one's under
///   another name, would reach the table as a table of another schema;
/// - a table, index, trigger or view made, changed or dropped: tables
///   change in a migration only, which the record knows of
///   (`migrations.zig`). A server whose tables a handler had changed
///   would not start again;
/// - every PRAGMA. One that sets something sets it for every statement
///   after it, on the server's one connection: a check of the rows off
///   (`foreign_keys`), a violation that fails the COMMIT, which stops
///   the server, and not its statement (`defer_foreign_keys`), a commit
///   no longer safe (`journal_mode`, `synchronous`), a table of the
///   framework's redefined (`writable_schema`). SQLite tells the
///   authorizer the name and the argument, not whether it only reads,
///   and has more of them in a new version, so none is let through
///   rather than a list refused;
/// - one read as a table (`SELECT * FROM pragma_table_info(?1)`).
///   SQLite prepares the PRAGMA behind it at the first step, which the
///   server would refuse and the build, which steps nothing, would not
///   see: the read of such a table is refused, so both refuse the
///   prepare;
/// - a function that reads the clock or draws randomness
///   (`functions_refused`), but for a worker. `refused` then says which.
///
/// Everything else is allowed: the authorizer adds refusals, it gives no
/// statement anything SQLite would not.
pub fn denied(
    by: By,
    action: c_int,
    argument_first: [*c]const u8,
    argument_second: [*c]const u8,
) bool {
    return switch (action) {
        c.SQLITE_ATTACH, c.SQLITE_DETACH, c.SQLITE_PRAGMA => true,
        // An object's name, and for an index or a trigger its table's.
        c.SQLITE_CREATE_INDEX,
        c.SQLITE_CREATE_TABLE,
        c.SQLITE_CREATE_TEMP_INDEX,
        c.SQLITE_CREATE_TEMP_TABLE,
        c.SQLITE_CREATE_TEMP_TRIGGER,
        c.SQLITE_CREATE_TEMP_VIEW,
        c.SQLITE_CREATE_TRIGGER,
        c.SQLITE_CREATE_VIEW,
        c.SQLITE_DROP_INDEX,
        c.SQLITE_DROP_TABLE,
        c.SQLITE_DROP_TEMP_INDEX,
        c.SQLITE_DROP_TEMP_TABLE,
        c.SQLITE_DROP_TEMP_TRIGGER,
        c.SQLITE_DROP_TEMP_VIEW,
        c.SQLITE_DROP_TRIGGER,
        c.SQLITE_DROP_VIEW,
        => by != .script or name_reserved(argument_first) or name_reserved(argument_second),
        // The table (or index) first; for READ and UPDATE a column next.
        c.SQLITE_READ => name_reserved(argument_first) or name_pragma(argument_first),
        c.SQLITE_INSERT,
        c.SQLITE_DELETE,
        c.SQLITE_UPDATE,
        c.SQLITE_ANALYZE,
        c.SQLITE_REINDEX,
        => name_reserved(argument_first),
        c.SQLITE_CREATE_VTABLE,
        c.SQLITE_DROP_VTABLE,
        => by != .script or name_reserved(argument_first),
        // The database's name first, the table's next.
        c.SQLITE_ALTER_TABLE => by != .script or name_reserved(argument_second),
        // The function's name is the second; the first is none.
        c.SQLITE_FUNCTION => by != .worker and function_denied(argument_second),
        else => false,
    };
}

fn function_denied(name: [*c]const u8) bool {
    assert(name != null);
    for (functions_refused) |function| {
        if (!std.ascii.eqlIgnoreCase(std.mem.span(name), function.name)) continue;
        asked = function.effect;
        return true;
    }
    return false;
}

/// The name begins with the reserved prefix, in any case. Null (an
/// argument the action does not have) is no name.
fn name_reserved(name: [*c]const u8) bool {
    if (name == null) return false;
    return std.ascii.startsWithIgnoreCase(
        std.mem.span(name),
        protocol.table_name_reserved_prefix,
    );
}

/// The name of one of SQLite's tables over a PRAGMA
/// (`pragma_table_info`), or of a table of the project's named as one:
/// SQLite says the same of both.
fn name_pragma(name: [*c]const u8) bool {
    if (name == null) return false;
    return std.ascii.startsWithIgnoreCase(std.mem.span(name), "pragma_");
}

// =====================================================================
// What a statement asked for while it ran
// =====================================================================
//
// The authorizer is told a function's name and never its arguments, and
// is not told of the functions in a column's default at all. So the two
// sources themselves are watched on a connection of the server's:
//
// - the clock is the VFS's (`open`). Every date function reads it there
//   and nowhere else, whatever made it: `'now'` written, bound or read
//   from a column, 'subsec', no argument, CURRENT_TIMESTAMP in a
//   default. SQLite makes NULL of a clock that fails, and no error, so
//   failing it is not enough: that it was asked is kept (`asked`), and
//   whoever steps the statement fails it (`step_result` in
//   `storage.zig`), whatever SQLite said of the step. SQLite itself
//   reads that clock only for a profile's times, which nothing here
//   asks it for;
// - `random` and `randomblob` are the connection's own
//   (`functions_replace`), and fail when a handler's statement calls
//   them. SQLite's cannot be watched: they draw from the generator that
//   SQLite also takes salts and temporary names from.
//
// Per thread, as `framework_statement` in `storage.zig`, for the same
// reasons: neither the authorizer nor a VFS is given a `Storage`, and
// SQLite calls both on the thread that prepares or steps.

/// Whose statement is being prepared or run; null for the framework's
/// own, a migration's, or none. The clock then tells the time.
threadlocal var running: ?By = null;

/// What the last statement prepared or run asked for and may not.
threadlocal var asked: ?SideEffect = null;

/// A statement is about to be prepared, or stepped for the first time.
pub inline fn statement_begin(by: By) void {
    assert(running == null);
    running = by;
    asked = null;
}

/// It was prepared, or took its last step. `refused` is kept.
pub inline fn statement_end() void {
    assert(running != null);
    running = null;
}

/// Whose statement it is, for the server's authorizer.
pub fn statement_by() ?By {
    return running;
}

/// What the statement being prepared or run, or the last one that was,
/// asked for and is refused. Its rows, its writes and SQLite's result
/// are not to be used: the clock it was given was none.
pub inline fn refused() ?SideEffect {
    return asked;
}

/// SQLite's name for the file system the server opens a database on.
pub const vfs_name = "kissly";
var vfs: c.sqlite3_vfs = undefined;
var vfs_system: *c.sqlite3_vfs = undefined;
var vfs_once = std.once(vfs_register);

/// Open a connection whose clock is watched: `sqlite3_open`, on SQLite's
/// own file system with `clock_read` for its clock.
pub fn open(path: [*:0]const u8, db: *?*c.sqlite3) c_int {
    vfs_once.call();
    const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE;
    return c.sqlite3_open_v2(path, db, flags, vfs_name);
}

fn vfs_register() void {
    vfs_system = c.sqlite3_vfs_find(null).?;
    // From version 2 it has the clock in milliseconds, the one SQLite asks.
    assert(vfs_system.iVersion >= 2);
    assert(vfs_system.xCurrentTimeInt64 != null);
    vfs = vfs_system.*;
    vfs.zName = vfs_name;
    vfs.pNext = null;
    vfs.xCurrentTimeInt64 = clock_read;
    const code = c.sqlite3_vfs_register(&vfs, 0);
    assert(code == c.SQLITE_OK);
}

/// The time, in milliseconds since the Julian epoch; refused to a
/// handler's statement. SQLite keeps a time it was given until the
/// statement is run again, so the first step that asks is the one told
/// of; a failure it does not keep.
fn clock_read(_: [*c]c.sqlite3_vfs, out: [*c]c.sqlite3_int64) callconv(.c) c_int {
    if (side_effect_refused(.clock)) {
        out.* = 0;
        return c.SQLITE_ERROR;
    }
    return vfs_system.xCurrentTimeInt64.?(vfs_system, out);
}

fn side_effect_refused(effect: SideEffect) bool {
    const by = running orelse return false;
    if (by == .worker) return false;
    asked = effect;
    return true;
}

/// Put `random` and `randomblob` of the connection in the place of
/// SQLite's. Before any statement is prepared on it: a new function
/// expires them all.
pub fn functions_replace(db: *c.sqlite3) void {
    // As SQLite's own are: allowed in a view and a trigger, and not
    // deterministic.
    const flags = c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS;
    inline for (.{ .{ "random", 0, random }, .{ "randomblob", 1, randomblob } }) |function| {
        const code = c.sqlite3_create_function_v2(
            db,
            function[0],
            function[1],
            flags,
            null,
            function[2],
            null,
            null,
            null,
        );
        assert(code == c.SQLITE_OK);
    }
}

/// SQLite's `random()`: any integer but the least, which has no
/// absolute value.
fn random(
    context: ?*c.sqlite3_context,
    count: c_int,
    _: [*c]?*c.sqlite3_value,
) callconv(.c) void {
    assert(count == 0);
    if (side_effect_refused(.randomness)) return randomness_error(context);
    var value: i64 = undefined;
    c.sqlite3_randomness(@sizeOf(i64), &value);
    if (value < 0) value = -(value & std.math.maxInt(i64));
    c.sqlite3_result_int64(context, value);
}

/// SQLite's `randomblob(N)`: N random bytes, one when N is less.
fn randomblob(
    context: ?*c.sqlite3_context,
    count: c_int,
    values: [*c]?*c.sqlite3_value,
) callconv(.c) void {
    assert(count == 1);
    if (side_effect_refused(.randomness)) return randomness_error(context);
    const size = @max(1, c.sqlite3_value_int64(values[0]));
    const db = c.sqlite3_context_db_handle(context);
    if (size > c.sqlite3_limit(db, c.SQLITE_LIMIT_LENGTH, -1)) {
        return c.sqlite3_result_error_toobig(context);
    }
    const bytes = c.sqlite3_malloc64(@intCast(size)) orelse
        return c.sqlite3_result_error_nomem(context);
    c.sqlite3_randomness(@intCast(size), bytes);
    c.sqlite3_result_blob64(context, bytes, @intCast(size), c.sqlite3_free);
}

fn randomness_error(context: ?*c.sqlite3_context) void {
    const words = SideEffect.words(.randomness);
    c.sqlite3_result_error(context, words.ptr, @intCast(words.len));
}

/// What a column's default asks for, or null, for the build: `select` is
/// a SELECT of the text SQLite keeps for it. A default holds no column's
/// value, so running it once is what every insert that leaves the column
/// out does. One SQLite cannot read alone (a word that is a text there
/// and a name here) asks for nothing.
pub fn default_refused(db: *c.sqlite3, select: []const u8) ?SideEffect {
    const Hold = struct {
        fn authorize(
            _: ?*anyopaque,
            action: c_int,
            first: [*c]const u8,
            second: [*c]const u8,
            _: [*c]const u8,
            _: [*c]const u8,
        ) callconv(.c) c_int {
            return if (denied(.handler, action, first, second)) c.SQLITE_DENY else c.SQLITE_OK;
        }
    };
    assert(select.len > 0);
    const code = c.sqlite3_set_authorizer(db, Hold.authorize, null);
    assert(code == c.SQLITE_OK);
    statement_begin(.handler);
    defer statement_end();

    var stmt: ?*c.sqlite3_stmt = null;
    _ = c.sqlite3_prepare_v2(db, select.ptr, @intCast(select.len), &stmt, null);
    defer _ = c.sqlite3_finalize(stmt);

    if (stmt != null) _ = c.sqlite3_step(stmt);
    return refused();
}
