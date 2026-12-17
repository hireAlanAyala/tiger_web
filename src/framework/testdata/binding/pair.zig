//! Two operations in one file, each function named for its operation:
//! `pair_a`, its four phases, and `pair_b`, whose `[handle]` has no
//! function under it. Each reads a type of its own, so the prefetch
//! cache holds two.

const t = @import("prelude.zig");

/// What `pair_a` reads.
pub const PairAPrefetch = struct {
    key: u128,
};

/// What `pair_b` reads: not `pair_a`'s type.
pub const PairBPrefetch = struct {
    key: u128,
    flag: bool,
};

pub const PairAContext = t.HandlerContextType(PairAPrefetch, void, t.Identity, t.Status);
pub const PairBContext = t.HandlerContextType(PairBPrefetch, void, t.Identity, t.Status);

// [route] .pair_a
// match GET /pair/a
pub fn pair_a_accept(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = params;
    _ = body;
    return t.Message.init(.pair_a, 0xa, {});
}

// [prefetch] .pair_a
pub fn pair_a_load(storage: anytype, msg: *const t.Message) ?PairAPrefetch {
    _ = storage;
    return .{ .key = msg.id };
}

// [handle] .pair_a
pub fn pair_a_commit(ctx: PairAContext, db: anytype) t.HandleResult {
    _ = db;
    return .{ .seen = ctx.prefetched.key };
}

// [render] .pair_a
pub fn pair_a_page(ctx: PairAContext) []const u8 {
    return switch (ctx.status) {
        .ok => "<p>pair a</p>",
        .not_found => "<p>pair a: not found</p>",
    };
}

// [route] .pair_b
// match GET /pair/b
pub fn pair_b_accept(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = params;
    _ = body;
    return t.Message.init(.pair_b, 0xb, {});
}

// [prefetch] .pair_b
pub fn pair_b_load(storage: anytype, msg: *const t.Message) ?PairBPrefetch {
    _ = storage;
    return .{ .key = msg.id, .flag = true };
}

// [handle] .pair_b
// [render] .pair_b
pub fn pair_b_page(ctx: PairBContext, db: anytype) []const u8 {
    _ = db;
    if (!ctx.prefetched.flag) return "<p>pair b: no flag</p>";
    return switch (ctx.status) {
        .ok => "<p>pair b</p>",
        .not_found => "<p>pair b: not found</p>",
    };
}

/// A decoy: named as the phase, and under no annotation. `pair_b`'s
/// `[handle]` has no function under it, so a framework that read a
/// phase by its name would call this; the table binds `null`.
pub fn handle(ctx: PairBContext, db: anytype) t.HandleResult {
    _ = ctx;
    _ = db;
    @panic("pair.zig's handle is under no annotation, and was called");
}
