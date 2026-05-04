const t = @import("../prelude.zig");
const fuzz_lib = @import("../fuzz_lib.zig");
const PRNG = @import("stdx").PRNG;

pub const Status = enum { ok, not_found };

pub const Prefetch = struct { existing: ?t.ProductRow };

pub const Context = t.HandlerContextType(
    Prefetch,
    t.EventType(.delete_product),
    t.Identity,
    Status,
);

pub fn gen_fuzz_message(prng: *PRNG, pools: fuzz_lib.IdPools) ?t.Message {
    const fuzz = @import("../fuzz.zig");
    return t.Message.init(
        .delete_product,
        fuzz.pick_or_random_id(prng, pools.product_ids),
        prng.int(u128) | 1,
        {},
    );
}

// [route] .delete_product
// match DELETE /products/:id
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = body;
    const id = t.stdx.parse_uuid(params.get("id") orelse return null) orelse return null;
    return t.Message.init(.delete_product, id, 0, {});
}

// [prefetch] .delete_product
pub fn prefetch(storage: anytype, msg: *const t.Message) ?Prefetch {
    return .{ .existing = storage.query(
        t.ProductRow,
        "SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1;",
        .{msg.id},
    ) };
}

// [handle] .delete_product
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    const row = ctx.prefetched.existing orelse
        return .{ .status = .not_found };
    if (!row.active)
        return .{ .status = .not_found };

    var entity = t.productFromRow(row);
    entity.version += 1;
    entity.flags = .{ .active = false };

    db.execute(
        t.sql.products.update,
        .{
            entity.id,
            entity.name[0..entity.name_len],
            entity.description[0..entity.description_len],
            entity.price_cents,
            entity.inventory,
            entity.version,
            entity.flags.active,
        },
    );
    return .{};
}

// [render] .delete_product
pub fn render(ctx: Context) []const u8 {
    return switch (ctx.status) {
        .ok => "",
        .not_found => "<div class=\"error\">Product not found</div>",
    };
}
