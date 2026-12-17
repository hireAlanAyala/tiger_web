//! The shop's message generators for fuzzing: random and
//! deliberately invalid bodies of its request types, and the id pools
//! its handlers pick existing entities from.
//!
//! Each native handler's `gen_fuzz_message` builds its message from
//! these; the state machine fuzzer (`fuzz.zig`) reads them, and each
//! handler's `input_valid`, from `fuzz_hooks`.
//! Moved out of `fuzz.zig` and `fuzz_lib.zig`, which are the harness
//! for any project's handlers; these are about the shop's types.

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const message = @import("message.zig");
const PRNG = @import("stdx").PRNG;

/// What the fuzzer asks of each native operation: how to make its message,
/// and, when its handler checks one, whether a message is valid. One
/// entry per native operation, in registry order. The handlers table
/// binds each phase to the function under its annotation, so it names
/// no other function of a handler's file; these are named here.
pub const fuzz_hooks = struct {
    pub const create_product = struct {
        pub const gen = @import("handlers/create_product.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/create_product.zig").input_valid;
    };
    pub const get_product = struct {
        pub const gen = @import("handlers/get_product.zig").gen_fuzz_message;
    };
    pub const list_products = struct {
        pub const gen = @import("handlers/list_products.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/list_products.zig").input_valid;
    };
    pub const update_product = struct {
        pub const gen = @import("handlers/update_product.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/update_product.zig").input_valid;
    };
    pub const delete_product = struct {
        pub const gen = @import("handlers/delete_product.zig").gen_fuzz_message;
    };
    pub const get_product_inventory = struct {
        pub const gen = @import("handlers/get_product_inventory.zig").gen_fuzz_message;
    };
    pub const create_collection = struct {
        pub const gen = @import("handlers/create_collection.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/create_collection.zig").input_valid;
    };
    pub const get_collection = struct {
        pub const gen = @import("handlers/get_collection.zig").gen_fuzz_message;
    };
    pub const list_collections = struct {
        pub const gen = @import("handlers/list_collections.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/list_collections.zig").input_valid;
    };
    pub const delete_collection = struct {
        pub const gen = @import("handlers/delete_collection.zig").gen_fuzz_message;
    };
    pub const add_collection_member = struct {
        pub const gen = @import("handlers/add_collection_member.zig").gen_fuzz_message;
    };
    pub const remove_collection_member = struct {
        pub const gen = @import("handlers/remove_collection_member.zig").gen_fuzz_message;
    };
    pub const transfer_inventory = struct {
        pub const gen = @import("handlers/transfer_inventory.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/transfer_inventory.zig").input_valid;
    };
    pub const create_order = struct {
        pub const gen = @import("handlers/create_order.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/create_order.zig").input_valid;
    };
    pub const get_order = struct {
        pub const gen = @import("handlers/get_order.zig").gen_fuzz_message;
    };
    pub const list_orders = struct {
        pub const gen = @import("handlers/list_orders.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/list_orders.zig").input_valid;
    };
    pub const complete_order = struct {
        pub const gen = @import("handlers/complete_order.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/complete_order.zig").input_valid;
    };
    pub const cancel_order = struct {
        pub const gen = @import("handlers/cancel_order.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/cancel_order.zig").input_valid;
    };
    pub const search_products = struct {
        pub const gen = @import("handlers/search_products.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/search_products.zig").input_valid;
    };
    pub const page_load_dashboard = struct {
        pub const gen = @import("handlers/page_load_dashboard.zig").gen_fuzz_message;
    };
    pub const request_login_code = struct {
        pub const gen = @import("handlers/request_login_code.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/request_login_code.zig").input_valid;
    };
    pub const verify_login_code = struct {
        pub const gen = @import("handlers/verify_login_code.zig").gen_fuzz_message;
        pub const input_valid = @import("handlers/verify_login_code.zig").input_valid;
    };
    pub const logout = struct {
        pub const gen = @import("handlers/logout.zig").gen_fuzz_message;
    };
    pub const page_load_login = struct {
        pub const gen = @import("handlers/page_load_login.zig").gen_fuzz_message;
    };
};

/// ID pools for fuzz message generation. Handlers that reference
/// existing entities (get_product, transfer_inventory, etc.) pick
/// IDs from these pools.
pub const IdPools = struct {
    product_ids: []const u128,
    collection_ids: []const u128,
    order_ids: []const u128,
};

/// Generate a random number, biased towards all bit 'edges' of T. That is,
/// given a u64, it's very likely to not only get 0 or maxInt(u64), but also
/// values around maxInt(u63), maxInt(u62), ..., maxInt(u1).
pub fn int_edge_biased(prng: *PRNG, comptime T: type) T {
    const bits = @typeInfo(T).int.bits;
    comptime assert(@typeInfo(T).int.signedness == .unsigned);

    // With bits * 2, there's a ~50% chance of generating a uniform integer
    // within the full range, and a ~50% chance of generating an integer
    // biased towards an edge.
    const bias_to = prng.range_inclusive(T, 0, bits * 2);

    if (bias_to > bits) {
        return prng.int(T);
    } else {
        const bias_center: T = if (bias_to == bits)
            math.maxInt(T)
        else
            math.pow(T, 2, bias_to);
        const bias_min = if (bias_to == 0) 0 else bias_center - @min(bias_center, 8);
        const bias_max = if (bias_to == bits) bias_center else bias_center + 8;

        return prng.range_inclusive(T, bias_min, bias_max);
    }
}

pub fn pick_or_random_id(prng: *PRNG, pool: []const u128) u128 {
    if (pool.len > 0 and prng.chance(PRNG.ratio(3, 4))) {
        return pool[prng.int_inclusive(usize, pool.len - 1)];
    }
    return prng.int(u128) | 1;
}

pub fn gen_search_query(prng: *PRNG) message.SearchQuery {
    var sq = std.mem.zeroes(message.SearchQuery);
    sq.query_len = @intCast(gen_utf8_text(prng, &sq.query, 1, message.search_query_max));
    return sq;
}

pub fn gen_product(prng: *PRNG) message.Product {
    return gen_product_with_id(prng, prng.int(u128) | 1);
}

pub fn gen_product_with_id(prng: *PRNG, id: u128) message.Product {
    var p: message.Product = std.mem.zeroes(message.Product);
    p.id = id;
    p.price_cents = prng.range_inclusive(u32, 0, 999_999);
    p.inventory = prng.range_inclusive(u32, 0, 10_000);
    p.version = 1;
    p.flags = .{ .active = prng.boolean() };
    p.name_len = @intCast(gen_utf8_text(prng, &p.name, 1, message.product_name_max));
    const desc_len = gen_utf8_text(prng, &p.description, 0, message.product_description_max);
    p.description_len = @intCast(desc_len);
    return p;
}

pub fn gen_collection(prng: *PRNG) message.ProductCollection {
    var col: message.ProductCollection = std.mem.zeroes(message.ProductCollection);
    col.id = prng.int(u128) | 1;
    col.name_len = @intCast(gen_utf8_text(prng, &col.name, 1, message.collection_name_max));
    col.flags = .{ .active = true };
    return col;
}

pub fn gen_order(prng: *PRNG, product_ids: []const u128) message.OrderRequest {
    var order = std.mem.zeroes(message.OrderRequest);
    order.id = prng.int(u128) | 1;
    const max_items: u8 = @intCast(@min(message.order_items_max, product_ids.len));
    order.items_len = prng.range_inclusive(u8, 1, max_items);

    var used: [message.order_items_max]usize = undefined;
    var used_count: u8 = 0;

    for (0..order.items_len) |i| {
        var prod_idx = prng.int_inclusive(usize, product_ids.len - 1);
        var attempts: usize = 0;
        while (attempts < product_ids.len) : (attempts += 1) {
            var dup = false;
            for (used[0..used_count]) |u| {
                if (u == prod_idx) {
                    dup = true;
                    break;
                }
            }
            if (!dup) break;
            prod_idx = (prod_idx + 1) % product_ids.len;
        }
        used[used_count] = prod_idx;
        used_count += 1;

        order.items[i] = .{
            .product_id = product_ids[prod_idx],
            .quantity = prng.range_inclusive(u32, 1, 100),
            .reserved = .{0} ** 12,
        };
    }
    return order;
}

/// Generate a message with random fields — likely invalid, exercises input_valid.
pub fn gen_random_message(prng: *PRNG, operation: message.Operation) message.Message {
    const id = prng.int(u128);
    const M = message.Message;
    return switch (message.event_tag(operation)) {
        .product => M.init(operation, id, blk: {
            var p = std.mem.zeroes(message.Product);
            p.id = prng.int(u128);
            p.name_len = prng.int(u8);
            p.description_len = prng.int(u16);
            p.price_cents = prng.int(u32);
            p.inventory = prng.int(u32);
            p.version = prng.int(u32);
            p.flags = .{ .active = prng.boolean() };
            prng.fill(&p.name);
            prng.fill(&p.description);
            break :blk p;
        }),
        .collection => M.init(operation, id, blk: {
            var col = std.mem.zeroes(message.ProductCollection);
            col.id = prng.int(u128);
            col.name_len = prng.int(u8);
            col.flags = .{ .active = prng.boolean() };
            prng.fill(&col.name);
            break :blk col;
        }),
        .order => M.init(operation, id, blk: {
            var o = std.mem.zeroes(message.OrderRequest);
            o.id = prng.int(u128);
            o.items_len = prng.int(u8);
            const len = @min(o.items_len, message.order_items_max);
            for (o.items[0..len]) |*item| {
                item.* = .{
                    .product_id = prng.int(u128),
                    .quantity = prng.int(u32),
                    .reserved = .{0} ** 12,
                };
            }
            break :blk o;
        }),
        .transfer => M.init(operation, id, message.InventoryTransfer{
            .target_id = prng.int(u128),
            .quantity = prng.int(u32),
            .reserved = .{0} ** 12,
        }),
        .completion => M.init(operation, id, blk: {
            var comp = std.mem.zeroes(message.OrderCompletion);
            comp.result = prng.enum_uniform(message.OrderCompletion.OrderCompletionResult);
            comp.payment_ref_len = prng.int(u8);
            prng.fill(&comp.payment_ref);
            break :blk comp;
        }),
        .search => M.init(operation, id, blk: {
            var sq = std.mem.zeroes(message.SearchQuery);
            sq.query_len = prng.int(u8);
            prng.fill(&sq.query);
            break :blk sq;
        }),
        .member_id => M.init(operation, id, prng.int(u128)),
        .list => M.init(operation, id, blk: {
            var lp = std.mem.zeroes(message.ListParams);
            lp.active_filter = prng.enum_uniform(message.ListParams.ActiveFilter);
            lp.price_min = prng.int(u32);
            lp.price_max = prng.int(u32);
            lp.name_prefix_len = prng.int(u8);
            prng.fill(&lp.name_prefix);
            break :blk lp;
        }),
        .login_request => M.init(operation, id, gen_login_code_request(prng)),
        .login_verify => M.init(operation, id, gen_login_verification(prng)),
        .none => M.init(operation, id, {}),
    };
}

pub fn gen_login_code_request(prng: *PRNG) message.LoginCodeRequest {
    var ev = std.mem.zeroes(message.LoginCodeRequest);
    const email_len = prng.range_inclusive(u8, 5, 32);
    ev.email_len = email_len;
    for (ev.email[0..email_len]) |*byte| {
        byte.* = 'a' + @as(u8, @intCast(prng.int(u8) % 26));
    }
    if (email_len > 3) ev.email[email_len / 2] = '@';
    return ev;
}

pub fn gen_login_verification(prng: *PRNG) message.LoginVerification {
    var ev = std.mem.zeroes(message.LoginVerification);
    const email_len = prng.range_inclusive(u8, 5, 32);
    ev.email_len = email_len;
    for (ev.email[0..email_len]) |*byte| {
        byte.* = 'a' + @as(u8, @intCast(prng.int(u8) % 26));
    }
    if (email_len > 3) ev.email[email_len / 2] = '@';
    for (&ev.code) |*c| {
        c.* = '0' + @as(u8, @intCast(prng.int(u8) % 10));
    }
    return ev;
}

/// Fill buf with random UTF-8 text between min_len and max_len bytes.
/// ~70% ASCII-only, ~30% mixed with multi-byte characters (2-3 byte).
/// Returns the actual byte length written.
pub fn gen_utf8_text(prng: *PRNG, buf: []u8, min_len: u16, max_len: u16) u16 {
    assert(max_len >= min_len);
    assert(max_len > 0);
    assert(buf.len >= max_len);

    const use_multibyte = prng.chance(PRNG.ratio(3, 10));
    if (!use_multibyte) {
        const len = prng.range_inclusive(u16, min_len, max_len);
        for (buf[0..len]) |*c| {
            c.* = 'a' + @as(u8, @intCast(prng.int_inclusive(u8, 25)));
        }
        return len;
    }

    var pos: u16 = 0;
    while (pos < min_len or (pos < max_len and prng.boolean())) {
        const remaining = max_len - pos;
        if (remaining == 0) break;

        const cp: u21 = if (remaining >= 3 and prng.chance(PRNG.ratio(1, 4)))
            prng.range_inclusive(u21, 0x0800, 0x9FFF)
        else if (remaining >= 2 and prng.chance(PRNG.ratio(1, 3)))
            prng.range_inclusive(u21, 0x00C0, 0x07FF)
        else
            @as(u21, 'a') + prng.int_inclusive(u21, 25);

        const seq_len = std.unicode.utf8Encode(cp, buf[pos..max_len]) catch break;
        pos += @intCast(seq_len);
    }

    while (pos < min_len) {
        buf[pos] = 'a' + @as(u8, @intCast(prng.int_inclusive(u8, 25)));
        pos += 1;
    }

    return pos;
}

pub fn gen_list_params(prng: *PRNG) message.ListParams {
    var params = std.mem.zeroes(message.ListParams);
    if (prng.boolean()) {
        params.active_filter = prng.enum_uniform(message.ListParams.ActiveFilter);
    }
    if (prng.boolean()) {
        params.price_min = int_edge_biased(prng, u32);
    }
    if (prng.boolean()) {
        params.price_max = int_edge_biased(prng, u32);
        if (params.price_max < params.price_min) {
            params.price_max = params.price_min;
        }
    }
    if (prng.boolean()) {
        params.name_prefix_len = @intCast(gen_utf8_text(prng, &params.name_prefix, 1, 3));
    }
    if (prng.boolean()) {
        params.cursor = prng.int(u128);
    }
    return params;
}
