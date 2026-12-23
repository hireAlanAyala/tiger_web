const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const t = @import("../prelude.zig");
const get_product = @import("get_product.zig");
const PRNG = @import("stdx").PRNG;

pub const Status = enum { ok };

pub const Prefetch = struct {
    products: ?t.BoundedListType(t.ProductRow, t.list_max),
    /// The request was a search (`?q=`): render is not given the body,
    /// so prefetch tells it which page to write.
    search: bool,
};

pub const Context = t.HandlerContextType(Prefetch, t.ListParams, t.Identity, Status);

pub fn gen_fuzz_message(prng: *PRNG, _: t.fuzz.IdPools) ?t.Message {
    const fuzz = t.fuzz;
    // Half listings, half searches: one operation serves both.
    if (prng.boolean()) {
        return t.Message.init(.list_products, 0, fuzz.gen_search_params(prng));
    }
    return t.Message.init(.list_products, 0, fuzz.gen_list_params(prng));
}

pub fn input_valid(msg: t.Message) bool {
    const lp = msg.body_as(t.ListParams);
    if (lp.name_prefix_len > t.product_name_max) return false;
    const prefix = lp.name_prefix[0..lp.name_prefix_len];
    for (prefix) |b| {
        if (b == 0) return false;
    }
    if (!std.unicode.utf8ValidateSlice(prefix)) return false;
    // A search's query: 1 to search_query_max bytes of UTF-8, no zero.
    // A listing has none (query_len 0).
    if (lp.query_len > t.message.search_query_max) return false;
    const query = lp.query_slice();
    if (!std.unicode.utf8ValidateSlice(query)) return false;
    for (query) |b| {
        if (b == 0) return false;
    }
    return true;
}

// [route] .list_products
// match GET /products
// query q
// query cursor
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    _ = body;
    var lp = std.mem.zeroes(t.ListParams);
    // With ?q= the request is a search: the cursor is not read.
    if (params.get("q")) |q| {
        if (q.len == 0 or q.len > t.message.search_query_max) return null;
        stdx.copy_disjoint(.exact, u8, lp.query[0..q.len], q);
        lp.query_len = @intCast(q.len);
        return t.Message.init(.list_products, 0, lp);
    }
    if (params.get("cursor")) |c| {
        lp.cursor = t.stdx.parse_uuid(c) orelse return null;
    }
    return t.Message.init(.list_products, 0, lp);
}

// [prefetch] .list_products
pub fn prefetch(storage: anytype, msg: *const t.Message) ?Prefetch {
    const params = msg.body_as(t.ListParams);
    if (params.query_len > 0) {
        // A search: the active products, first page. The query does not
        // filter the rows in SQL today.
        return .{
            .products = storage.query_all(
                t.ProductRow,
                t.list_max,
                "SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE active = 1 ORDER BY id LIMIT ?1;",
                .{@as(u32, t.list_max)},
            ),
            .search = true,
        };
    }
    if (params.cursor != 0) {
        return .{ .products = storage.query_all(
            t.ProductRow,
            t.list_max,
            "SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id > ?1 ORDER BY id LIMIT ?2;",
            .{ params.cursor, @as(u32, t.list_max) },
        ), .search = false };
    }
    return .{ .products = storage.query_all(
        t.ProductRow,
        t.list_max,
        "SELECT id, name, description, price_cents, inventory, version, active FROM products ORDER BY id LIMIT ?1;",
        .{@as(u32, t.list_max)},
    ), .search = false };
}

// [handle] .list_products
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    _ = ctx;
    _ = db;
    return .{};
}

// [render] .list_products
pub fn render(ctx: Context) []const u8 {
    if (ctx.prefetched.search) return render_search(ctx);
    const products_list = ctx.prefetched.products orelse
        return "<div class=\"meta\">No products</div>";
    const items = products_list.slice();
    var pos: usize = 0;
    var visible: usize = 0;
    for (items) |*p| {
        if (!p.active) continue;
        const card = get_product.render_product_card(ctx.render_buf[pos..], p);
        pos += card.len;
        visible += 1;
    }
    if (pos == 0) return "<div class=\"meta\">No products</div>";

    // Cursor pagination: if we got a full page, append a sentinel that
    // triggers the next fetch when the user scrolls to it (Datastar
    // data-on-intersect). See docs/guide/pagination.md.
    if (items.len == t.list_max) {
        const last_id = items[items.len - 1].id;
        pos += t.html.raw(
            ctx.render_buf[pos..],
            "<div data-on-intersect=\"@get('/products?cursor=",
        );
        pos += t.html.uuid(ctx.render_buf[pos..], last_id);
        pos += t.html.raw(ctx.render_buf[pos..], "')\"></div>");
    }

    return ctx.render_buf[0..pos];
}

/// A search's page: its matches' cards, "No results" when none, and no
/// pagination.
fn render_search(ctx: Context) []const u8 {
    assert(ctx.prefetched.search);
    const products_list = ctx.prefetched.products orelse
        return "<div class=\"meta\">No results</div>";
    var pos: usize = 0;
    for (products_list.slice()) |*p| {
        if (!p.active) continue;
        const card = get_product.render_product_card(ctx.render_buf[pos..], p);
        pos += card.len;
    }
    if (pos == 0) return "<div class=\"meta\">No results</div>";
    return ctx.render_buf[0..pos];
}
