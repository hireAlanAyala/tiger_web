//! Integration tests for tiger-web. Although the term is not particularly
//! well-defined, here it means a specific thing — borrowing TB's framing
//! (`tigerbeetle/src/integration_tests.zig`):
//!
//!   * the test binary itself doesn't contain any code from tiger-web,
//!   * but it has access to a pre-built `./tiger-web` binary.
//!
//! All testing is done by interacting with a separate tiger-web process.
//!
//! This is the **CLI/binary boundary** test layer. Handler-pipeline coverage
//! belongs in `src/sim.zig` and `src/state_machine_tests.zig` — those run
//! against the native Zig handlers deterministically. The shape here matches
//! TB's: small, scenario-light, asserts only properties that can't be
//! reached through the in-process sim (the binary boots, listens, serves
//! one happy-path request, exits cleanly).

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const Shell = @import("shell.zig");

const tiger_web: []const u8 = @import("test_options").tiger_web_exe;

test "start smoke" {
    if (builtin.os.tag != .linux) {
        return error.SkipZigTest;
    }

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const random_suffix: [8]u8 = std.fmt.bytesToHex(random_bytes, .lower);
    const db_file = try shell.fmt("./.zig-cache/tmp/tiger-web-int-{s}.db", .{&random_suffix});
    defer {
        for (&[_][]const u8{ "", "-wal", "-shm", ".wal" }) |suffix| {
            const path = shell.fmt("{s}{s}", .{ db_file, suffix }) catch continue;
            std.fs.cwd().deleteFile(path) catch {};
        }
    }

    try std.fs.cwd().makePath("./.zig-cache/tmp");

    var port_buffer: [6]u8 = undefined;
    const spawned = try shell.spawn_server_read_port(
        &port_buffer,
        "{tiger_web} start --port=0 --db={db}",
        .{ .tiger_web = tiger_web, .db = db_file },
    );
    var child = spawned.child;
    defer {
        // wait() drains and closes the pipes via cleanupStreams; closing
        // stdin first would BADF inside that path. SIGTERM lets the
        // server's signal handler shut down cleanly.
        _ = std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
        _ = child.wait() catch {};
    }

    const port = try std.fmt.parseInt(u16, spawned.port, 10);
    assert(port != 0);

    // Hit the happy path. /products is the simplest read endpoint.
    var client = std.http.Client{ .allocator = std.testing.allocator };
    defer client.deinit();

    const url = try std.fmt.allocPrint(
        std.testing.allocator,
        "http://127.0.0.1:{d}/products",
        .{port},
    );
    defer std.testing.allocator.free(url);

    var response_body = std.ArrayList(u8).init(std.testing.allocator);
    defer response_body.deinit();

    const response = try client.fetch(.{
        .location = .{ .url = url },
        .response_storage = .{ .dynamic = &response_body },
    });

    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(response_body.items.len > 0);

    // The write-ahead log is this database's, beside it.
    try std.fs.cwd().access(try shell.fmt("{s}.wal", .{db_file}), .{});
}

test "start: a sidecar socket path that is too long is refused, not a crash" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // What an operator typed, not an invariant of the program: an
    // error that says so. It was an assertion failure.
    const path = "/tmp/" ++ "a" ** 120 ++ ".sock";
    const result = try shell.exec_raw(
        "{tiger_web} start --port=0 --db=unused.db --sidecar={path}",
        .{ .tiger_web = tiger_web, .path = path },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "--sidecar") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "107") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);
}

test "start: a sidecar socket that cannot be made stops the server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // The server went on without it and answered 503 to every request
    // for a sidecar, with one warning in its log. And it must leave no
    // shared memory behind: it never got as far as serving.
    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const db_file = "./.zig-cache/tmp/tiger-web-int-no-socket.db";
    defer inline for (.{ "", "-wal", "-shm", ".wal" }) |suffix| {
        std.fs.cwd().deleteFile(db_file ++ suffix) catch {};
    };

    const regions_before = try shared_memory_count();
    const result = try shell.exec_raw(
        "{tiger_web} start --port=0 --db={db} --sidecar=/no-such-directory/sidecar.sock",
        .{ .tiger_web = tiger_web, .db = db_file },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "sidecar socket") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);
    try std.testing.expectEqual(regions_before, try shared_memory_count());
}

/// Every server's regions of shared memory on this machine.
fn shared_memory_count() !u32 {
    var dir = try std.fs.openDirAbsolute("/dev/shm", .{ .iterate = true });
    defer dir.close();

    var count: u32 = 0;
    var entries = dir.iterate();
    while (try entries.next()) |entry| {
        if (std.mem.startsWith(u8, entry.name, "tiger-")) count += 1;
    }
    return count;
}

test "start: a database that is not a file is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const result = try shell.exec_raw(
        "{tiger_web} start --port=0 --db=:memory:",
        .{ .tiger_web = tiger_web },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "write-ahead log") != null);
}
