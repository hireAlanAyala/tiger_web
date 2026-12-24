const std = @import("std");
const stdx = @import("stdx");
const t = @import("../prelude.zig");

pub const Status = enum { ok, version_conflict };

pub const Prefetch = struct {
    existing: ?t.ProductRow,
};

pub const Context = t.HandlerContextType(
    Prefetch,
    t.Product,
    t.Identity,
    Status,
);

const PRNG = @import("stdx").PRNG;

pub fn gen_fuzz_message(prng: *PRNG, _: t.fuzz.IdPools) ?t.Message {
    const fuzz = t.fuzz;
    return t.Message.init(.create_product, 0, fuzz.gen_product(prng));
}

pub fn input_valid(msg: t.Message) bool {
    const p = msg.body_as(t.Product);
    if (p.id == 0) return false;
    if (msg.id != 0 and msg.id != p.id) return false;
    if (p.name_len == 0 or p.name_len > t.product_name_max) return false;
    if (p.description_len > t.product_description_max) return false;
    if (p.flags.padding != 0) return false;
    if (!std.unicode.utf8ValidateSlice(p.name[0..p.name_len])) return false;
    if (!std.unicode.utf8ValidateSlice(p.description[0..p.description_len])) return false;
    return true;
}

// [route] .create_product
// match POST /products
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = params;
    if (body.len == 0) return null;
    const product = parse_product_json(body) orelse return null;
    if (product.id == 0) return null;
    return t.Message.init(.create_product, product.id, product);
}

// [prefetch] .create_product
pub fn prefetch(storage: anytype, msg: *const t.Message) ?Prefetch {
    // Product ID is always in the body — msg.id may be 0 for creates.
    const product_id = msg.body_as(t.Product).id;
    return .{ .existing = storage.query(
        t.ProductRow,
        "SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1;",
        .{product_id},
    ) };
}

// [handle] .create_product
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    if (ctx.prefetched.existing != null) {
        return .{ .status = .version_conflict };
    }

    const event = ctx.body_val();

    var entity = std.mem.zeroes(t.Product);
    entity.id = event.id;
    stdx.copy_disjoint(.exact, u8, entity.name[0..event.name_len], event.name[0..event.name_len]);
    entity.name_len = event.name_len;
    if (event.description_len > 0) {
        stdx.copy_disjoint(
            .exact,
            u8,
            entity.description[0..event.description_len],
            event.description[0..event.description_len],
        );
    }
    entity.description_len = event.description_len;
    entity.price_cents = event.price_cents;
    entity.inventory = event.inventory;
    entity.version = 1;
    entity.flags = .{ .active = true };

    db.execute(
        t.sql.products.insert,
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

// [render] .create_product
pub fn render(ctx: Context) []const u8 {
    return switch (ctx.status) {
        .ok => "",
        .version_conflict => "<div class=\"error\">Product already exists</div>",
    };
}

pub fn parse_product_json(body: []const u8) ?t.Product {
    var p = std.mem.zeroes(t.Product);

    var id_buffer: [t.id_text_length]u8 = undefined;
    const id_str = t.parse.json_string_field(body, "id", &id_buffer) orelse return null;
    p.id = t.stdx.parse_uuid(id_str) orelse return null;

    // Decoded into the product: a name longer than it holds is none.
    const name = t.parse.json_string_field(body, "name", &p.name) orelse return null;
    if (name.len == 0) return null;
    p.name_len = @intCast(name.len);

    // Present but not a string that fits: no product, as a long one was.
    if (t.parse.json_value_find(body, "description") != null) {
        const desc = t.parse.json_string_field(body, "description", &p.description) orelse
            return null;
        p.description_len = @intCast(desc.len);
    }

    p.price_cents = t.parse.json_u32_field(body, "price_cents") orelse 0;
    p.inventory = t.parse.json_u32_field(body, "inventory") orelse 0;
    p.flags = .{ .active = t.parse.json_bool_field(body, "active") orelse true };

    return p;
}

test "parse_product_json: a name with an escaped quote is the name the client wrote" {
    // Its reader ended the name at the escaped quote and stored `Bob\`.
    const product = parse_product_json(
        \\{"id":"0000000000000000000000000000000a","name":"Bob\"s shop","description":"a\\b"}
    ).?;
    try std.testing.expectEqualStrings("Bob\"s shop", product.name[0..product.name_len]);
    try std.testing.expectEqualStrings("a\\b", product.description[0..product.description_len]);
    try std.testing.expectEqual(@as(u128, 0xa), product.id);
    // A description that is no string the product holds: no product.
    try std.testing.expectEqual(@as(?t.Product, null), parse_product_json(
        "{\"id\":\"0000000000000000000000000000000a\",\"name\":\"x\",\"description\":" ++
            "\"" ++ "d" ** (t.product_description_max + 1) ++ "\"}",
    ));
}
