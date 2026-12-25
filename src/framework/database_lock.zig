//! One server per database: the lock a server holds on its write-ahead
//! log for as long as it runs, and `tiger-web schema reset` while it
//! deletes.
//!
//! Two servers on one database would each append to the one log, which
//! names every entry by its place, and a new one would change the tables
//! under an old one that still serves (`migrations.zig`). TigerBeetle
//! holds its data file the same way; the loop below is its
//! (`open_data_file` in `io/linux.zig`), with more attempts and a
//! returned error where it stops the process.
//!
//! The log is locked and not the database: SQLite takes its own locks on
//! the database file, and closing any descriptor of a file drops them.
//! The log is made, empty, when there is none: an empty log is no log to
//! `Wal.open`. It is never deleted or replaced while a server may hold
//! it, only cut, or the lock would be on a file nobody else can open.

const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix;

const log = std.log.scoped(.database_lock);

/// The tries for a lock another process holds, 50 ms apart. What it
/// bounds: the wait of a start beside a server that is running, one
/// second. Why there is one: io_uring keeps a killed process's
/// descriptors open until its last operations have ended, so `dev`, or
/// a supervisor, that starts the next server at once meets the lock of
/// one that is gone. TigerBeetle tries three times. What the last
/// failure gets: `error.DatabaseInUse`, and the start is refused.
const attempts_max = 20;
const attempt_interval_ns = 50 * std.time.ns_per_ms;

pub const Error = error{ DatabaseInUse, LogUnopenable };

/// Take the lock on the log at `path`. The descriptor holds it until it
/// is closed, which the kernel does when the process ends; it is closed
/// in a child that runs another program (a sidecar), which would keep
/// the lock after the server's death.
pub fn acquire(path: [:0]const u8) Error!posix.fd_t {
    return acquire_waiting(path, {}, struct {
        fn wait(_: void) void {
            std.time.sleep(attempt_interval_ns);
        }
    }.wait);
}

/// `acquire`, given what it does between two tries: a test counts the
/// waits, so that it does not depend on how fast the machine is.
fn acquire_waiting(
    path: [:0]const u8,
    context: anytype,
    comptime wait: fn (@TypeOf(context)) void,
) Error!posix.fd_t {
    assert(path.len > 0);
    const fd = posix.open(
        path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true },
        0o644,
    ) catch |err| {
        log.err("{s}: cannot be opened: {}", .{ path, err });
        return error.LogUnopenable;
    };
    errdefer posix.close(fd);

    for (0..attempts_max) |attempt| {
        if (attempt > 0) wait(context);
        // An advisory lock: it works only between processes that take it.
        posix.flock(fd, posix.LOCK.EX | posix.LOCK.NB) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => {
                log.err("{s}: cannot be locked: {}", .{ path, err });
                return error.LogUnopenable;
            },
        };
        return fd;
    }
    return error.DatabaseInUse;
}

test "database lock: held until its descriptor is closed, and not inherited" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buffer, "{s}/app.db.wal", .{dir});

    const first = try acquire(path);
    // A lock belongs to the open file, not to the process: a second
    // descriptor stands for a second server.
    try std.testing.expectError(error.DatabaseInUse, acquire(path));
    const flags = try posix.fcntl(first, posix.F.GETFD, 0);
    try std.testing.expect(flags & posix.FD_CLOEXEC != 0);

    posix.close(first);
    posix.close(try acquire(path));

    // An empty file, made for the lock.
    try std.testing.expectEqual(@as(u64, 0), (try tmp.dir.statFile("app.db.wal")).size);
}

test "database lock: a start waits for the lock of a server that is ending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &dir_buffer);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buffer, "{s}/app.db.wal", .{dir});

    // The server that is ending lets go during the wait `ends_at`, or
    // does not.
    const Ending = struct {
        fd: posix.fd_t,
        ends_at: ?u32,
        waits: u32 = 0,

        fn wait(ending: *@This()) void {
            ending.waits += 1;
            if (ending.waits == ending.ends_at) posix.close(ending.fd);
        }
    };

    // The last wait is still in time.
    for ([_]u32{ 1, 3, attempts_max - 1 }) |ends_at| {
        var ending: Ending = .{ .fd = try acquire(path), .ends_at = ends_at };
        posix.close(try acquire_waiting(path, &ending, Ending.wait));
        try std.testing.expectEqual(ends_at, ending.waits);
    }

    // One that does not end is waited for only so long.
    var running: Ending = .{ .fd = try acquire(path), .ends_at = null };
    defer posix.close(running.fd);

    try std.testing.expectError(
        error.DatabaseInUse,
        acquire_waiting(path, &running, Ending.wait),
    );
    try std.testing.expectEqual(@as(u32, attempts_max - 1), running.waits);
}
