//! The `split` operation's prefetch, in a file of its own, and the
//! types its other phases share.

const t = @import("prelude.zig");

/// What `split` reads: the amount its message carries, and twice it.
pub const Prefetch = struct {
    amount: u128,
    doubled: u128,
};

pub const Context = t.HandlerContextType(Prefetch, u128, t.Identity, t.Status);

// [prefetch] .split
pub fn load(storage: anytype, msg: *const t.Message) ?Prefetch {
    _ = storage;
    const amount = msg.body_as(u128).*;
    if (amount == 0) return null;
    return .{ .amount = amount, .doubled = amount * 2 };
}
