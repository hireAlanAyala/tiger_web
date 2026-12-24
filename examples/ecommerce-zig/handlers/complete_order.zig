const std = @import("std");
const stdx = @import("stdx");
const t = @import("../prelude.zig");
const message = t.message;
const PRNG = @import("stdx").PRNG;

pub const Status = enum { ok, not_found, order_not_pending, order_expired };

pub const Prefetch = struct {
    order: ?t.OrderRow,
    items: ?t.BoundedListType(t.OrderItemRow, t.order_items_max),
};

pub const Context = t.HandlerContextType(
    Prefetch,
    t.OrderCompletion,
    t.Identity,
    Status,
);

pub fn gen_fuzz_message(prng: *PRNG, pools: t.fuzz.IdPools) ?t.Message {
    if (pools.order_ids.len == 0) return null;
    const fuzz = t.fuzz;
    const result: message.OrderCompletion.OrderCompletionResult =
        if (prng.boolean()) .confirmed else .failed;
    var completion = @import("std").mem.zeroes(message.OrderCompletion);
    completion.result = result;
    if (result == .confirmed and prng.boolean()) {
        completion.payment_ref_len = prng.range_inclusive(u8, 1, message.payment_ref_max);
        for (completion.payment_ref[0..completion.payment_ref_len]) |*byte| {
            byte.* = 'a' + @as(u8, @intCast(prng.int_inclusive(u8, 25)));
        }
    }
    return t.Message.init(
        .complete_order,
        fuzz.pick_or_random_id(prng, pools.order_ids),
        completion,
    );
}

pub fn input_valid(msg: t.Message) bool {
    const comp = msg.body_as(message.OrderCompletion);
    if (msg.id == 0) return false;
    _ = @import("std").meta.intToEnum(
        message.OrderCompletion.OrderCompletionResult,
        @intFromEnum(comp.result),
    ) catch return false;
    if (comp.payment_ref_len > t.payment_ref_max) return false;
    return true;
}

// [route] .complete_order
// match POST /orders/:id/complete
pub fn route(params: t.RouteParams, body: []const u8) ?t.Message {
    const id = t.stdx.parse_uuid(params.get("id") orelse return null) orelse return null;
    if (body.len == 0) return null;
    const completion = parse_completion_json(body) orelse return null;
    return t.Message.init(.complete_order, id, completion);
}

// [prefetch] .complete_order
pub fn prefetch(storage: anytype, msg: *const t.Message) ?Prefetch {
    return .{
        .order = storage.query(
            t.OrderRow,
            "SELECT id, total_cents, items_len, status, timeout_at, payment_ref FROM orders WHERE id = ?1;",
            .{msg.id},
        ),
        .items = storage.query_all(
            t.OrderItemRow,
            t.order_items_max,
            "SELECT product_id, name, quantity, price_cents, line_total_cents FROM order_items WHERE order_id = ?1 LIMIT ?2;",
            .{ msg.id, @as(u32, t.order_items_max) },
        ),
    };
}

// [handle] .complete_order
pub fn handle(ctx: Context, db: anytype) t.HandleResult {
    const order = ctx.prefetched.order orelse return .{ .status = .not_found };
    if (order.status != .pending) return .{ .status = .order_not_pending };
    if (ctx.fw.now > 0 and order.timeout_at > 0 and ctx.fw.now >= order.timeout_at) {
        // Order expired — restore inventory and mark failed.
        db.execute(
            t.sql.orders.update_status,
            .{ order.id, @intFromEnum(message.OrderStatus.failed) },
        );
        const items = ctx.prefetched.items orelse return .{ .status = .order_expired };
        for (items.slice()) |item| {
            db.execute(
                "UPDATE products SET inventory = inventory + ?2 WHERE id = ?1;",
                .{ item.product_id, item.quantity },
            );
        }
        return .{ .status = .order_expired };
    }

    const event = ctx.body_val();
    const new_status: message.OrderStatus = switch (event.result) {
        .confirmed => .confirmed,
        .failed => .failed,
    };

    db.execute(t.sql.orders.update_status, .{ order.id, @intFromEnum(new_status) });

    // If failed, restore inventory for each order item.
    if (new_status == .failed) {
        const items = ctx.prefetched.items orelse return .{};
        for (items.slice()) |item| {
            db.execute(
                "UPDATE products SET inventory = inventory + ?2 WHERE id = ?1;",
                .{ item.product_id, item.quantity },
            );
        }
    }

    return .{};
}

// [render] .complete_order
pub fn render(ctx: Context, db: anytype) []const u8 {
    const h = t.html;
    var buf = ctx.render_buf;
    var pos: usize = 0;

    switch (ctx.status) {
        .not_found => return "<div class=\"error\">Order not found</div>",
        .order_not_pending => return "<div class=\"error\">Order is not pending</div>",
        .order_expired => return "<div class=\"error\">Order Expired</div>",
        .ok => {},
    }

    // Query post-mutation order state — the order is now confirmed/failed.
    const order = db.query(
        t.OrderRow,
        "SELECT id, total_cents, items_len, status, timeout_at, payment_ref FROM orders WHERE id = ?1;",
        .{ctx.prefetched.order.?.id},
    ) orelse return "<div class=\"error\">Order not found after completion</div>";

    pos += h.raw(buf[pos..], "<div class=\"card\">Order <strong>");
    pos += h.short_uuid(buf[pos..], order.id);
    pos += h.raw(buf[pos..], "...</strong> &mdash; ");
    pos += h.raw(buf[pos..], switch (order.status) {
        .pending => "Pending",
        .confirmed => "Confirmed",
        .failed => "Failed",
        .cancelled => "Cancelled",
    });
    pos += h.raw(buf[pos..], " &mdash; ");
    pos += h.price_u64(buf[pos..], order.total_cents);
    pos += h.raw(buf[pos..], "</div>");

    return buf[0..pos];
}

fn parse_completion_json(body: []const u8) ?t.OrderCompletion {
    // Longer than "confirmed": neither of the two.
    var result_buffer: ["confirmed".len]u8 = undefined;
    const result_str = t.parse.json_string_field(body, "result", &result_buffer) orelse
        return null;
    const result: t.OrderCompletion.OrderCompletionResult =
        if (std.mem.eql(u8, result_str, "confirmed"))
            .confirmed
        else if (std.mem.eql(u8, result_str, "failed"))
            .failed
        else
            return null;

    var completion = std.mem.zeroes(t.OrderCompletion);
    completion.result = result;

    // One longer than the completion holds is left out, as it was: decoded
    // apart, so that none of its bytes is left in the message.
    var ref_buffer: [message.payment_ref_max]u8 = undefined;
    if (t.parse.json_string_field(body, "payment_ref", &ref_buffer)) |ref| {
        stdx.copy_disjoint(.exact, u8, completion.payment_ref[0..ref.len], ref);
        completion.payment_ref_len = @intCast(ref.len);
    }

    return completion;
}
