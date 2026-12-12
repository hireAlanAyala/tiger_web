//! Coverage marks: link production log sites to test assertions.
//!
//! In production code, `log.mark.warn(...)` records a hit when a mark is active.
//! In test code, `marks.check("substring")` activates a mark, and
//! `mark.expect_hit()` / `mark.expect_not_hit()` assert coverage.
//!
//! Zero overhead in non-test builds — `mark` aliases the base logger directly.
//! Follows TigerBeetle's `src/testing/marks.zig` exactly, with one principled
//! addition documented inline.
//!
//! **Tiger-web divergence vs TB:**
//!   - `Mark.message`: the last line that hit the mark, formatted. TB's
//!     marks prove a log site was reached; a failure's reference
//!     (`failure_record.zig`) has to be shown to be the value the line
//!     printed, which the format string alone does not say.
//!   - `enabled` predicate adds an `enable_marks` opt-in for executables
//!     (line 16-20 below). TB's marks are gated only on `builtin.is_test`
//!     because TB's only mark consumers are unit tests. Tiger-web also runs
//!     marks-coverage in `sim.zig` (a test executable, not an in-process
//!     test binary), so the executable's root file declares
//!     `pub const enable_marks = true;` to opt in. Removing this addition
//!     would silently drop sim-test coverage assertions to no-ops.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

/// Marks are active in test builds and in executables that opt in via
/// `pub const enable_marks = true;` in their root source file (e.g. sim.zig).
pub const enabled = builtin.is_test or
    (if (@hasDecl(@import("root"), "enable_marks"))
        @import("root").enable_marks
    else
        false);

const GlobalStateType = if (enabled) struct {
    mark_name: ?[]const u8 = null,
    mark_hit_count: u32 = 0,
    /// The last hit's line, formatted, cut at `message_max` (ours).
    message_buffer: [message_max]u8 = undefined,
    message_len: u32 = 0,
} else void;

/// The most of a hit's line `Mark.message` keeps: a log line of the
/// server's, whose longest are a few hundred bytes.
const message_max = 1024;

var global_state: GlobalStateType = .{};

pub const Mark = struct {
    name: []const u8,

    pub fn expect_hit(mark: Mark) !void {
        comptime assert(enabled);
        assert(global_state.mark_name.?.ptr == mark.name.ptr);
        defer global_state = .{};

        if (global_state.mark_hit_count == 0) {
            std.debug.print("mark '{s}' not hit", .{mark.name});
            return error.MarkNotHit;
        }
    }

    /// The line of the last hit, formatted (cut at `message_max`), or
    /// the empty string before one. Read it before `expect_hit`, which
    /// clears it.
    pub fn message(mark: Mark) []const u8 {
        comptime assert(enabled);
        assert(global_state.mark_name.?.ptr == mark.name.ptr);
        return global_state.message_buffer[0..global_state.message_len];
    }

    pub fn expect_not_hit(mark: Mark) !void {
        comptime assert(enabled);
        assert(global_state.mark_name.?.ptr == mark.name.ptr);
        defer global_state = .{};

        if (global_state.mark_hit_count != 0) {
            std.debug.print("mark '{s}' hit", .{mark.name});
            return error.MarkHit;
        }
    }
};

pub fn check(name: []const u8) Mark {
    comptime assert(enabled);
    assert(global_state.mark_name == null);
    assert(global_state.mark_hit_count == 0);

    global_state.mark_name = name;
    return Mark{ .name = name };
}

pub fn wrap_log(comptime base: type) type {
    return struct {
        pub const mark = if (enabled) struct {
            pub fn err(comptime fmt: []const u8, args: anytype) void {
                record(fmt, args);
                base.err(fmt, args);
            }

            pub fn warn(comptime fmt: []const u8, args: anytype) void {
                record(fmt, args);
                base.warn(fmt, args);
            }

            pub fn info(comptime fmt: []const u8, args: anytype) void {
                record(fmt, args);
                base.info(fmt, args);
            }

            pub fn debug(comptime fmt: []const u8, args: anytype) void {
                record(fmt, args);
                base.debug(fmt, args);
            }
        } else base;

        pub const err = base.err;
        pub const warn = base.warn;
        pub const info = base.info;
        pub const debug = base.debug;
    };
}

fn record(comptime fmt: []const u8, args: anytype) void {
    comptime assert(enabled);
    if (global_state.mark_name) |mark_active| {
        if (std.mem.indexOf(u8, fmt, mark_active) != null) {
            global_state.mark_hit_count += 1;
            const buffer = &global_state.message_buffer;
            const line = std.fmt.bufPrint(buffer, fmt, args) catch buffer;
            global_state.message_len = @intCast(line.len);
        }
    }
}

test "mark hit" {
    const log = wrap_log(std.log.scoped(.test_marks));

    const mark = check("something happened");
    try std.testing.expectEqualStrings("", mark.message());
    log.mark.warn("something happened fd={d}", .{42});
    try std.testing.expectEqualStrings("something happened fd=42", mark.message());
    try mark.expect_hit();
}

test "mark not hit" {
    const log = wrap_log(std.log.scoped(.test_marks));

    const mark = check("something happened");
    log.warn("different message fd={d}", .{42});
    try mark.expect_not_hit();
}

test "mark — non-test global state is void" {
    comptime {
        // In test builds GlobalStateType is a struct; in non-test it would be void.
        // We can only verify the test-build size is non-zero here.
        assert(@sizeOf(GlobalStateType) > 0);
    }
}
