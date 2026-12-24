//! Where tests, fuzzers and scripts put what they make outside the
//! repository, and where they look for a server's shared memory. The
//! one file of the tests that names the machine's shared directories
//! (`zig build tidy` holds the others to it, `tidy_shared_paths`): a
//! path made here is the caller's own, so two test binaries, or the
//! gates of two checkouts on one machine, run at once without meeting.
//!
//! - `temporary`: "/tmp/tiger_<name>.<pid><suffix>", the process's id
//!   in it.
//! - `temporary_seeded`: with a fuzzer's seed after the id, for seeds
//!   run side by side, and in turn by one process.
//! - `shared_memory`: the region of the server on one port. A test
//!   looks at its own server's port, never at the directory: other
//!   servers on the machine have regions there too.
//!
//! Why the temporary directory and not the build's cache: a Unix
//! socket's path has 107 bytes, and a checkout's own path may be most
//! of them.

const std = @import("std");
const assert = std.debug.assert;

/// Room for the longest path made here: a name of 48 bytes at most.
pub const path_max = 128;

const name_max = 48;
const suffix_max = 24;

comptime {
    const pid_digits_max = 10;
    const seed_digits_max = 16;
    assert("/tmp/tiger_".len + name_max + 1 + pid_digits_max + 1 + seed_digits_max +
        suffix_max + 1 <= path_max);
}

pub fn temporary(
    buf: *[path_max]u8,
    comptime name: []const u8,
    comptime suffix: []const u8,
) [:0]const u8 {
    comptime assert(name.len > 0);
    comptime assert(name.len <= name_max);
    comptime assert(suffix.len <= suffix_max);
    return std.fmt.bufPrintZ(buf, "/tmp/tiger_" ++ name ++ ".{d}" ++ suffix, .{
        std.os.linux.getpid(),
    }) catch unreachable;
}

pub fn temporary_seeded(
    buf: *[path_max]u8,
    comptime name: []const u8,
    seed: u64,
    comptime suffix: []const u8,
) [:0]const u8 {
    comptime assert(name.len > 0);
    comptime assert(name.len <= name_max);
    comptime assert(suffix.len <= suffix_max);
    return std.fmt.bufPrintZ(buf, "/tmp/tiger_" ++ name ++ ".{d}.{x}" ++ suffix, .{
        std.os.linux.getpid(),
        seed,
    }) catch unreachable;
}

/// The two regions of a server's shared memory: its requests', and its
/// workers' (`shm_bus.zig`, `worker_dispatch.zig`: named by port).
pub const SharedMemory = enum { requests, workers };

pub fn shared_memory(buf: *[path_max]u8, port: u16, region: SharedMemory) [:0]const u8 {
    assert(port > 0);
    return std.fmt.bufPrintZ(buf, "/dev/shm/tiger-{d}{s}", .{
        port,
        switch (region) {
            .requests => "",
            .workers => "-workers",
        },
    }) catch unreachable;
}

/// How many of the two regions of the server on `port` are there.
pub fn shared_memory_count(port: u16) !u32 {
    var count: u32 = 0;
    for ([_]SharedMemory{ .requests, .workers }) |region| {
        var buf: [path_max]u8 = undefined;
        if (std.fs.cwd().access(shared_memory(&buf, port, region), .{})) |_| {
            count += 1;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return count;
}

pub fn shared_memory_remove(port: u16) void {
    for ([_]SharedMemory{ .requests, .workers }) |region| {
        var buf: [path_max]u8 = undefined;
        std.fs.cwd().deleteFile(shared_memory(&buf, port, region)) catch {};
    }
}

test "paths: each is the caller's own, by process and by seed" {
    var a_buf: [path_max]u8 = undefined;
    var b_buf: [path_max]u8 = undefined;
    const plain = temporary(&a_buf, "paths_test", ".wal");
    try std.testing.expect(std.mem.startsWith(u8, plain, "/tmp/tiger_paths_test."));
    try std.testing.expect(std.mem.endsWith(u8, plain, ".wal"));
    const seeded = temporary_seeded(&b_buf, "paths_test", 0xabc, "");
    try std.testing.expect(std.mem.startsWith(u8, seeded, plain[0 .. plain.len - ".wal".len]));
    try std.testing.expect(std.mem.endsWith(u8, seeded, ".abc"));
    try std.testing.expectEqualStrings(
        "/dev/shm/tiger-3000-workers",
        shared_memory(&a_buf, 3000, .workers),
    );
    const requests = shared_memory(&b_buf, 3000, .requests);
    try std.testing.expectEqualStrings("/dev/shm/tiger-3000", requests);
}
