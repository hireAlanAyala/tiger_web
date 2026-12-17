//! The `split` operation's route, in a file of its own.

const t = @import("prelude.zig");

// [route] .split
// match POST /split
pub fn accept(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = params;
    if (body.len != 1) return null;
    return t.Message.init(.split, 1, @as(u128, body[0]));
}
