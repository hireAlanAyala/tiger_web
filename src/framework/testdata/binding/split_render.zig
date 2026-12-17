//! The `split` operation's render, in a file of its own.

const std = @import("std");
const split = @import("split_prefetch.zig");

// [render] .split
pub fn page(ctx: split.Context) []const u8 {
    return switch (ctx.status) {
        .ok => doubled_page(ctx.render_buf, ctx.prefetched.doubled),
        .not_found => "<p>split: not found</p>",
    };
}

fn doubled_page(buffer: []u8, doubled: u128) []const u8 {
    return std.fmt.bufPrint(buffer, "<p>split {d}</p>", .{doubled}) catch unreachable;
}
