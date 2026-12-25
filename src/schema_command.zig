//! `tiger-web schema --db=<path> reset`: delete a development database,
//! so that the next start makes a new one from `schema.sql`.
//!
//! The one command on a database's tables. Bringing them to the
//! project's migrations is `start`'s, and only its
//! (`framework/migrations.zig`).
//!
//! What goes, in this order: the entries of the write-ahead log, the
//! database, SQLite's own two files beside it. The log is cut to nothing
//! and not deleted, because its lock is what keeps servers off
//! (`framework/database_lock.zig`): a server that waited for it would
//! come to hold a file no later server can find. Stopped after any of
//! the steps, what is left is a database a server starts on (it warns
//! that the log lost its entries), or none; SQLite drops a -wal beside a
//! database that is not there.
//!
//! What stays: the failure record and logs a start set aside. They are
//! evidence of what went wrong, and do not say what a database holds.

const std = @import("std");
const assert = std.debug.assert;

const database_lock = @import("framework/database_lock.zig");
const wal_suffix = @import("framework/wal.zig").file_suffix;

pub const Error = error{ Refused, OutOfMemory } || std.io.AnyWriter.Error;

/// Reset the database at `db`, and say what was done, or why nothing
/// was, on `w`.
pub fn reset(arena: std.mem.Allocator, w: std.io.AnyWriter, db: []const u8) Error!void {
    assert(db.len > 0);
    const wal_path = try std.fmt.allocPrintZ(arena, "{s}" ++ wal_suffix, .{db});
    const lock = database_lock.acquire(wal_path) catch |err| {
        switch (err) {
            error.DatabaseInUse => try in_use_write(w, db),
            error.LogUnopenable => try w.print("error: {s} cannot be opened or locked\n", .{
                wal_path,
            }),
        }
        return error.Refused;
    };
    defer std.posix.close(lock);

    std.posix.ftruncate(lock, 0) catch |err| {
        try w.print("error: {s} could not be cut: {}. Nothing was deleted\n", .{ wal_path, err });
        return error.Refused;
    };
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const path = try std.mem.concat(arena, u8, &.{ db, suffix });
        std.fs.cwd().deleteFile(path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => {
                try w.print("error: {s} could not be deleted: {}\n", .{ path, err });
                return error.Refused;
            },
        };
        try w.print("deleted {s}\n", .{path});
    }
    try w.print("{s} is empty. The next start makes a new database. " ++
        "The failure record ({s}.failures) and logs set aside are kept\n", .{ wal_path, db });
}

/// Why a start, or a reset, is refused while a server runs.
pub fn in_use_write(w: anytype, db: []const u8) !void {
    try w.print(
        "error: {s} is in use by another server\n" ++
            "  = why: two servers would write one database and one log\n" ++
            "  = help: stop the other one first. Nothing was changed\n",
        .{db},
    );
}

test "schema reset: refused while a server holds the lock, then deletes and keeps the log's file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try tmp.dir.realpathAlloc(arena, ".");
    const db = try std.fs.path.join(arena, &.{ dir, "app.db" });
    const kept = [_][]const u8{ "app.db.failures", "app.db.wal.aside-1" };
    const files = [_][]const u8{ "app.db", "app.db-wal", "app.db-shm", "app.db.wal" };
    for (files ++ kept) |name| try tmp.dir.writeFile(.{ .sub_path = name, .data = "bytes" });
    const inode = (try tmp.dir.statFile("app.db.wal")).inode;

    var said = std.ArrayList(u8).init(arena);
    const wal_path = try arena.dupeZ(u8, try std.mem.concat(arena, u8, &.{ db, wal_suffix }));
    const server = try database_lock.acquire(wal_path);
    try std.testing.expectError(error.Refused, reset(arena, said.writer().any(), db));
    try std.testing.expect(std.mem.indexOf(u8, said.items, "is in use by another server") != null);
    for (files ++ kept) |name| {
        try std.testing.expectEqualStrings("bytes", try tmp.dir.readFileAlloc(arena, name, 64));
    }
    std.posix.close(server);

    try reset(arena, said.writer().any(), db);
    for (files[0..3]) |name| {
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(name));
    }
    const log_after = try tmp.dir.statFile("app.db.wal");
    try std.testing.expectEqual(@as(u64, 0), log_after.size);
    try std.testing.expectEqual(inode, log_after.inode);
    for (kept) |name| _ = try tmp.dir.statFile(name);

    // Again, with nothing there.
    try reset(arena, said.writer().any(), db);
}
