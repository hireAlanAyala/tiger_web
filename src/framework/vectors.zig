//! The cross-language vector files (`packages/vectors/`): bytes this
//! repository's Zig writes and every SDK's tests read, so that two
//! languages cannot drift apart on a wire form unseen.
//!
//! One way to check one: a test generates the file's bytes and gives
//! them to `check`, which compares them with the committed file and
//! fails on any difference. The file is written only when asked:
//!
//!     TIGER_WEB_VECTORS_WRITE=1 ./zig/zig build unit-test
//!
//! run from the repository's root. A test run never changes a committed
//! file on its own: a wire form that changed shows as a failure here,
//! until the file is written again on purpose and the other languages'
//! readers pass it. (Tests that wrote their file on every run made the
//! working tree the check, seen only by `git status`.)

const std = @import("std");
const assert = std.debug.assert;

/// What turns a run into the one that writes the files.
pub const write_variable = "TIGER_WEB_VECTORS_WRITE";

/// The most bytes of a vector file. Why 4 MiB: the largest today
/// (`query_param_vectors.json`) is under 1 MiB, and tidy refuses a blob over 256 KiB
/// long before this.
const file_size_max = 4 * 1024 * 1024;

pub const Form = enum { text, binary };

/// The files outside `packages/vectors/` written the same way: an SDK's
/// source generated from the server's declarations, which its tests then
/// compare with the vector files (`rust_constants.zig`).
const generated_sources = [_][]const u8{
    "packages/rust/kissly/src/protocol_generated.rs",
};

/// `generated` is the committed file at `path` (from the repository's
/// root), byte for byte; or, when asked, becomes it.
pub fn check(comptime path: []const u8, form: Form, generated: []const u8) !void {
    comptime assert(std.mem.startsWith(u8, path, "packages/vectors/") or
        for (generated_sources) |source| {
            if (std.mem.eql(u8, path, source)) break true;
        } else false);
    assert(generated.len > 0);
    assert(generated.len <= file_size_max);
    const allocator = std.testing.allocator;
    if (std.posix.getenv(write_variable) != null) {
        // Written only when it differs: a run that writes the files
        // (`zig build vectors`, from `ci -- scan`) may be beside one that
        // reads them, and a file rewritten with the same bytes is, for a
        // moment, empty.
        const read = std.fs.cwd().readFileAlloc(allocator, path, file_size_max);
        const same = if (read) |committed| same: {
            defer allocator.free(committed);

            break :same std.mem.eql(u8, committed, generated);
        } else |_| false;
        if (same) return;
        const file = try std.fs.cwd().createFile(path, .{});
        defer file.close();

        try file.writeAll(generated);
        return;
    }
    const committed = try std.fs.cwd().readFileAlloc(allocator, path, file_size_max);
    defer allocator.free(committed);

    switch (form) {
        .text => try std.testing.expectEqualStrings(committed, generated),
        .binary => try std.testing.expectEqualSlices(u8, committed, generated),
    }
}
