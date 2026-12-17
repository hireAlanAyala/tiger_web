//! The `split` operation's handle, in a file of its own.

const t = @import("prelude.zig");
const split = @import("split_prefetch.zig");

// [handle] .split
pub fn commit(ctx: split.Context, db: anytype) t.HandleResult {
    _ = db;
    if (ctx.body_val().* != ctx.prefetched.amount) return .{ .status = .not_found };
    return .{ .seen = ctx.prefetched.doubled };
}
