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
const log = std.log;
const assert = std.debug.assert;

const Shell = @import("shell.zig");
const stdx = @import("stdx");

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
        for (&[_][]const u8{ "", "-wal", "-shm" }) |suffix| {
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
}
