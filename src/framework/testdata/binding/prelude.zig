//! The binding fixture's project: one operation the sidecar handles
//! (`root`) and three with native handlers, written as a developer
//! writes them, each function under its annotation and named as the
//! developer likes: `split`, one operation across four files
//! (`split_*.zig`); `pair_a` and `pair_b`, two operations in one file
//! (`pair.zig`), `pair_b`'s `[handle]` with no function under it. The
//! table the scanner writes over them is `handlers.zig`.
//!
//! `handler_dispatch_test.zig` dispatches through the table; the
//! scanner's test of the table reads the same handler files.

const handler = @import("../../handler.zig");
const message = @import("../../message.zig");
const parse = @import("../../parse.zig");

pub const Operation = enum(u16) {
    root = 0,
    split = 1,
    pair_a = 2,
    pair_b = 3,
};

pub const Status = enum { ok, not_found };

pub const Message = message.MessageType(Operation, 32, @import("handlers.zig").handlers);

/// What a handle decides, and what it read of the prefetch, so that a
/// test can tell which function ran, and with what.
pub const HandleResult = struct {
    status: Status = .ok,
    seen: u128 = 0,
};

pub const Identity = message.Identity;
pub const RouteParams = parse.RouteParams;
pub const HandlerContextType = handler.HandlerContextType;
