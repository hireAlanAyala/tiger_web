//! Project tests: the example shop's rules, end to end
//! (`examples/ecommerce-ts/handlers/`), through the real server, the
//! real sidecar and its worker processes.
//!
//! An order's end and its payment (which may follow which, and the stock
//! given back), the guesses a login code takes, what is deleted, and
//! what a person may type. Users copy the shop, so each rule is held
//! here in the words the person is told.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

/// The shop, served, and one browser of it. An order is shown only to
/// the browser that placed it, so every request is that browser's.
const Shop = struct {
    shell: *Shell,
    project: []const u8,
    dev: ProjectServer,
    cookie: []const u8,

    fn open(shell: *Shell) !Shop {
        const project = try project_tests.project_scaffold_example(shell);
        errdefer std.fs.cwd().deleteTree(project) catch {};

        var dir = try std.fs.openDirAbsolute(project, .{});
        defer dir.close();

        try dir.writeFile(.{ .sub_path = "src/stock.ts", .data = stock_source });
        try dir.writeFile(.{ .sub_path = "src/purge_product.ts", .data = purge_product_source });
        // The stand-in for the payment provider, given two amounts more:
        // one whose outcome is never known, and one that takes longer
        // than the test.
        try project_tests.handler_edit(
            shell,
            dir,
            "src/charge_payment.ts",
            "    if (amount > card_limit_cents)",
            "    if (amount === 111) throw new Error(\"no answer\");\n" ++
                "    if (amount === 222) await new Promise((resolve) => " ++
                "setTimeout(resolve, 300_000));\n" ++
                "    if (amount > card_limit_cents)",
        );
        try project_tests.handler_edit(
            shell,
            dir,
            "src/charge_payment.ts",
            "// timeout 30s",
            "// timeout 10m",
        );

        var dev = try ProjectServer.start(shell, project);
        errdefer dev.stop();

        try dev.wait_until_serving();
        const first = try dev.request_with_cookie(.GET, "/login", null, null);
        return .{
            .shell = shell,
            .project = project,
            .dev = dev,
            .cookie = first.set_cookie orelse return error.TestUnexpectedResult,
        };
    }

    fn close(shop: *Shop) void {
        shop.dev.stop();
        std.fs.cwd().deleteTree(shop.project) catch {};
    }

    /// Send a request, and hold its answer to one of the shop's own
    /// pages (not the framework's failure page) that says `expected`.
    fn expect(
        shop: *const Shop,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
        expected: []const u8,
    ) !void {
        assert(expected.len > 0);
        const answer = try shop.dev.request_with_cookie(method, path, payload, shop.cookie);
        const body = answer.response.body;
        errdefer std.debug.print("{s} {s} {s}\nexpected: {s}\nanswered: {s}\n", .{
            @tagName(method),
            path,
            if (payload) |bytes| bytes[0..@min(bytes.len, 200)] else "",
            expected,
            body[0..@min(body.len, 2000)],
        });
        try answer.response.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, body, expected) != null);
    }

    /// What `route` refuses, as an address nothing answers is.
    fn expect_refused(
        shop: *const Shop,
        method: std.http.Method,
        path: []const u8,
        payload: []const u8,
    ) !void {
        try shop.expect(method, path, payload, "invalid request\n");
    }

    fn product_create(shop: *const Shop, id: []const u8, price_cents: u64, stock: u64) !void {
        const created = try shop.dev.request(.POST, "/products", try shop.shell.fmt(
            "{{\"id\":\"{s}\",\"name\":\"Lamp\",\"price_cents\":{d},\"inventory\":{d}}}",
            .{ id, price_cents, stock },
        ));
        try created.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, created.body, "invalid request") == null);
        try shop.expect_stock(id, stock);
    }

    fn expect_stock(shop: *const Shop, id: []const u8, stock: u64) !void {
        const path = try shop.shell.fmt("/stock/{s}", .{id});
        try shop.expect(.GET, path, null, try shop.shell.fmt("<div>stock: {d}</div>", .{stock}));
    }

    fn order_place(shop: *const Shop, id: []const u8, lines: []const Line) !void {
        try shop.expect(.POST, "/orders", try shop.order_body(id, lines), "Order created");
    }

    fn order_body(shop: *const Shop, id: []const u8, lines: []const Line) ![]const u8 {
        var body = std.ArrayList(u8).init(shop.shell.arena.allocator());
        try body.writer().print("{{\"id\":\"{s}\",\"items\":[", .{id});
        for (lines, 0..) |line, index| {
            if (index > 0) try body.append(',');
            try body.writer().print("{{\"product_id\":\"{s}\",\"quantity\":{d}}}", .{
                line.product,
                line.quantity,
            });
        }
        try body.appendSlice("]}");
        return body.items;
    }

    /// Wait until the order's page shows `payment`.
    fn payment_wait(shop: *const Shop, id: []const u8, payment: []const u8) !void {
        try shop.dev.wait_until_body_as(
            .GET,
            try shop.shell.fmt("/orders/{s}", .{id}),
            shop.cookie,
            try shop.shell.fmt("payment: {s}", .{payment}),
        );
    }

    const Action = enum { cancel, confirm, fail, retry };

    fn order_act(shop: *const Shop, id: []const u8, action: Action, expected: []const u8) !void {
        const name: []const u8, const payload: ?[]const u8 = switch (action) {
            .cancel => .{ "cancel", null },
            .confirm => .{ "complete", "{\"result\":\"confirmed\"}" },
            .fail => .{ "complete", "{\"result\":\"failed\"}" },
            .retry => .{ "retry_payment", null },
        };
        const path = try shop.shell.fmt("/orders/{s}/{s}", .{ id, name });
        try shop.expect(.POST, path, payload, expected);
    }

    /// The order's page shows this status and this payment.
    fn expect_order(
        shop: *const Shop,
        id: []const u8,
        status: []const u8,
        payment: []const u8,
    ) !void {
        const path = try shop.shell.fmt("/orders/{s}", .{id});
        const page = try shop.dev.request_with_cookie(.GET, path, null, shop.cookie);
        try page.response.expect_ok();
        errdefer std.debug.print("{s}\n", .{page.response.body});
        for ([_][]const u8{
            try shop.shell.fmt("Order {s} &mdash; {s} &mdash; ", .{ id, status }),
            try shop.shell.fmt("payment: {s}", .{payment}),
        }) |part| {
            try std.testing.expect(std.mem.indexOf(u8, page.response.body, part) != null);
        }
        // An order that has ended offers no payment to try again.
        if (!std.mem.eql(u8, status, "pending")) {
            try std.testing.expect(std.mem.indexOf(
                u8,
                page.response.body,
                "Try the payment again",
            ) == null);
        }
    }
};

const Line = struct { product: []const u8, quantity: u64 };

/// The stock of a product, deleted or not: the shop shows no deleted one.
const stock_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb, HandleContext } from "tigerweb-node";
    \\
    \\// [route] .stock
    \\// match GET /stock/:id
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: req.params.id };
    \\}
    \\
    \\// [prefetch] .stock
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { product: db.query("SELECT inventory FROM products WHERE id = ?1", ctx.id) };
    \\}
    \\
    \\// [handle] .stock
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .stock
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  page.html(`<div>stock: ${ctx.prefetched.product?.inventory}</div>`);
    \\}
    \\
;

/// A product taken out of the table, as an owner's own tool may: the
/// shop's delete keeps the row.
const purge_product_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";
    \\
    \\// [route] .purge_product
    \\// match POST /products/:id/purge
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: req.params.id };
    \\}
    \\
    \\// [prefetch] .purge_product
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return {};
    \\}
    \\
    \\// [handle] .purge_product
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("DELETE FROM products WHERE id = ?1", ctx.id).expectRows(1);
    \\  return "ok";
    \\}
    \\
    \\// [render] .purge_product
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html("<div>Purged</div>");
    \\}
    \\
;

const id_prefix = "0" ** 30;

// Prices, which are what an order of one is charged: the provider
// answers each its own way (`Shop.open`, charge_payment.ts).
const price_paid = 100;
const price_unknown = 111;
const price_charging = 222;
const price_declined = 100_001;

test "example shop: how an order ends, by what became of its payment" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var shop = try Shop.open(shell);
    defer shop.close();

    const paid = id_prefix ++ "a1";
    const unknown = id_prefix ++ "a2";
    const charging = id_prefix ++ "a3";
    const declined = id_prefix ++ "a4";
    const declined_other = id_prefix ++ "a5";
    try shop.product_create(paid, price_paid, 5);
    try shop.product_create(unknown, price_unknown, 5);
    try shop.product_create(charging, price_charging, 5);
    try shop.product_create(declined, price_declined, 5);
    try shop.product_create(declined_other, price_declined, 5);

    // Charged, or perhaps charged: neither cancelled nor failed, and the
    // person is told which it is. Nothing of the order or the stock
    // changes.
    const Case = struct {
        product: []const u8,
        order: []const u8,
        payment: []const u8,
        ends: []const u8,
        confirm: ?[]const u8,
        retry: []const u8,
    };
    const not_paid = "The order is not paid, and cannot be confirmed";
    const not_retryable = "The payment is not one to try again";
    for ([_]Case{
        .{
            .product = paid,
            .order = id_prefix ++ "b1",
            .payment = "paid",
            .ends = "The order is paid, and cannot ",
            .confirm = null,
            .retry = not_retryable,
        },
        .{
            .product = charging,
            .order = id_prefix ++ "b3",
            .payment = "charging",
            .ends = "The payment is being taken: try again in a moment",
            .confirm = not_paid,
            .retry = not_retryable,
        },
        .{
            .product = unknown,
            .order = id_prefix ++ "b2",
            .payment = "unknown",
            .ends = "It is not known whether the payment went through",
            .confirm = not_paid,
            .retry = "Trying the payment again",
        },
    }) |case| {
        try shop.order_place(case.order, &.{.{ .product = case.product, .quantity = 1 }});
        try shop.payment_wait(case.order, case.payment);
        try shop.order_act(case.order, .cancel, case.ends);
        try shop.order_act(case.order, .fail, case.ends);
        if (case.confirm) |refused| try shop.order_act(case.order, .confirm, refused);
        try shop.expect_order(case.order, "pending", case.payment);
        try shop.expect_stock(case.product, 4);
        try shop.order_act(case.order, .retry, case.retry);
    }

    // A paid order is confirmed, and the answer shows it so. It then
    // ends no other way, and is not charged again.
    const order_paid = id_prefix ++ "b1";
    try shop.order_act(order_paid, .confirm, "&mdash; confirmed &mdash; $1.00");
    for ([_]Shop.Action{ .cancel, .fail, .confirm, .retry }) |action| {
        try shop.order_act(order_paid, action, "Order is not pending");
    }
    try shop.expect_order(order_paid, "confirmed", "paid");
    try shop.expect_stock(paid, 4);

    // A declined order was not charged: it is not confirmed, and may be
    // cancelled, or fail. Each line's stock goes back, once.
    for ([_]Shop.Action{ .cancel, .fail }, [_][]const u8{ "b5", "b6" }) |action, suffix| {
        const order = try shell.fmt("{s}{s}", .{ id_prefix, suffix });
        try shop.order_place(order, &.{
            .{ .product = declined, .quantity = 2 },
            .{ .product = declined_other, .quantity = 3 },
        });
        try shop.payment_wait(order, "declined");
        try shop.order_act(order, .confirm, not_paid);
        try shop.expect_stock(declined, 3);
        try shop.expect_stock(declined_other, 2);

        const ended = if (action == .cancel) "cancelled" else "failed";
        const answer = if (action == .cancel) "Cancelled" else "&mdash; failed &mdash;";
        try shop.order_act(order, action, answer);
        // It ended: nothing more is given back, and it is never charged.
        for ([_]Shop.Action{ .cancel, .fail, .confirm, .retry }) |again| {
            try shop.order_act(order, again, "Order is not pending");
        }
        try shop.expect_order(order, ended, "declined");
        try shop.expect_stock(declined, 5);
        try shop.expect_stock(declined_other, 5);
    }

    // The products are gone when the orders end, each its own way: a
    // deleted one keeps its row and takes its stock back; one whose row
    // was removed does not keep an order from ending.
    const order_cancelled = id_prefix ++ "b7";
    const order_failed = id_prefix ++ "b8";
    for ([_][]const u8{ order_cancelled, order_failed }) |order| {
        try shop.order_place(order, &.{
            .{ .product = declined, .quantity = 2 },
            .{ .product = declined_other, .quantity = 2 },
        });
        try shop.payment_wait(order, "declined");
    }
    try shop.expect(.DELETE, "/products/" ++ declined, null, "Deleted");
    try shop.expect(.POST, "/products/" ++ declined_other ++ "/purge", null, "Purged");
    try shop.expect_stock(declined, 1);
    try shop.order_act(order_cancelled, .cancel, "Cancelled");
    try shop.expect_stock(declined, 3);
    try shop.order_act(order_failed, .fail, "&mdash; failed &mdash;");
    try shop.expect_stock(declined, 5);
    try shop.expect(.GET, "/products/" ++ declined, null, "Product not found");
}

test "example shop: a login code takes five wrong guesses, and a new code starts again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var shop = try Shop.open(shell);
    defer shop.close();

    // Four wrong guesses, and the right code still signs in; after five
    // it does not; and a new code does.
    const ended = "Too many wrong codes. Ask for a new one";
    const cases = [_]struct { wrong: u32, answer: []const u8 }{
        .{ .wrong = 4, .answer = "Verified" },
        .{ .wrong = 5, .answer = ended },
        .{ .wrong = 4, .answer = "Verified" },
    };
    for (cases) |case| {
        try shop.expect(.POST, "/login/request", "{\"email\":\"a@example.com\"}", "Code sent");
        const code = try project_tests.login_code_read(shell, shop.project, "a@example.com");
        var other = code;
        other[5] = if (code[5] == '9') '0' else code[5] + 1;
        for (0..case.wrong) |_| try login_verify(&shop, &other, "Invalid code");
        try login_verify(&shop, &code, case.answer);
        if (case.wrong == 5) try login_verify(&shop, &other, ended);
    }
}

fn login_verify(shop: *const Shop, code: *const [6]u8, expected: []const u8) !void {
    const payload = "{{\"email\":\"a@example.com\",\"code\":\"{s}\"}}";
    const body = try shop.shell.fmt(payload, .{code});
    try shop.expect(.POST, "/login/verify", body, expected);
}

test "example shop: what is deleted is not found, whatever is asked of it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var shop = try Shop.open(shell);
    defer shop.close();

    const product = id_prefix ++ "a1";
    const deleted = id_prefix ++ "a2";
    const collection_path = "/collections/" ++ id_prefix ++ "c1";
    const members_path = collection_path ++ "/members";
    try shop.product_create(product, price_paid, 5);
    try shop.product_create(deleted, price_paid, 5);
    try shop.expect(
        .POST,
        "/collections",
        "{\"id\":\"" ++ id_prefix ++ "c1\",\"name\":\"Lights\"}",
        "Created",
    );

    // A deleted product cannot be edited, which would bring it back.
    try shop.expect(.DELETE, "/products/" ++ deleted, null, "Deleted");
    const edit = "{\"name\":\"Lamp\",\"price_cents\":1,\"inventory\":1,\"version\":1}";
    try shop.expect(.PUT, "/products/" ++ deleted, edit, "Product not found");
    try shop.expect(.GET, "/products/" ++ deleted, null, "Product not found");
    try shop.expect_stock(deleted, 5);

    // A collection takes a product that is there, and no other.
    const member = "{\"product_id\":\"" ++ product ++ "\"}";
    try shop.expect(.POST, members_path, member, "Added");
    for ([_][]const u8{ deleted, id_prefix ++ "ff" }) |missing| {
        const body = try shell.fmt("{{\"product_id\":\"{s}\"}}", .{missing});
        try shop.expect(.POST, members_path, body, "Product not found");
    }

    // A deleted collection is not there, for any of its actions.
    try shop.expect(.GET, collection_path, null, "Collection: Lights");
    try shop.expect(.DELETE, collection_path, null, "Deleted");
    const missing = "Collection not found";
    try shop.expect(.GET, collection_path, null, missing);
    try shop.expect(.POST, members_path, member, missing);
    try shop.expect(.DELETE, members_path ++ "/" ++ product, null, missing);
    try shop.expect(.DELETE, collection_path, null, missing);
}

test "example shop: nothing a person types gives the failure page" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var shop = try Shop.open(shell);
    defer shop.close();

    const product = id_prefix ++ "a1";
    const product_path = "/products/" ++ product;
    const order = id_prefix ++ "b1";
    try shop.product_create(product, price_paid, 5);

    // The same order sent twice, by its browser and by another: it is
    // there, and nothing of it is shown. Its stock was taken once.
    const line = [_]Line{.{ .product = product, .quantity = 2 }};
    try shop.order_place(order, &line);
    const twice = try shop.order_body(order, &line);
    try shop.expect(.POST, "/orders", twice, "This order has already been placed");
    const stranger = try shop.dev.request(.POST, "/orders", twice);
    try stranger.expect_ok();
    try std.testing.expect(std.mem.indexOf(
        u8,
        stranger.body,
        "<div class=\"error\">This order has already been placed</div>",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, stranger.body, "$") == null);
    try shop.expect_stock(product, 3);

    // A body that is JSON and not an object, on every route that reads
    // one.
    const Route = struct { std.http.Method, []const u8 };
    for ([_]Route{
        .{ .POST, "/products" },
        .{ .PUT, product_path },
        .{ .POST, product_path ++ "/transfer-inventory/" ++ product },
        .{ .POST, "/collections" },
        .{ .POST, "/collections/" ++ product ++ "/members" },
        .{ .POST, "/orders" },
        .{ .POST, "/orders/" ++ order ++ "/complete" },
        .{ .POST, "/login/request" },
        .{ .POST, "/login/verify" },
    }) |route| {
        for ([_][]const u8{ "null", "5", "true", "\"x\"", "[]" }) |body| {
            try shop.expect_refused(route[0], route[1], body);
        }
    }

    try input_limits(&shop, product_path);
    try input_total(&shop);
    try input_lists(&shop);
}

/// Each limit of `limits.ts`: the most is taken, and one more is not.
fn input_limits(shop: *const Shop, product_path: []const u8) !void {
    const shell = shop.shell;
    const new = "{{\"id\":\"" ++ id_prefix ++ "{s}\",\"name\":\"{s}\",\"price_cents\":{d}," ++
        "\"inventory\":{d},\"description\":\"{s}\"}}";
    const name_most = "n" ** 100;
    const price_most = 100_000_000;
    const stock_most = 1_000_000_000;
    const most = try shell.fmt(new, .{ "d0", name_most, price_most, stock_most, "tab\\tline\\n" });
    try (try shop.dev.request(.POST, "/products", most)).expect_ok();
    try shop.expect(.GET, "/products/" ++ id_prefix ++ "d0", null, "$1000000.00");
    for ([_][]const u8{
        try shell.fmt(new, .{ "d1", name_most ++ "n", 1, 1, "" }),
        try shell.fmt(new, .{ "d1", "n", price_most + 1, 1, "" }),
        try shell.fmt(new, .{ "d1", "n", 1, stock_most + 1, "" }),
        // A control character, which no page can show.
        try shell.fmt(new, .{ "d1", "n\\u000b", 1, 1, "" }),
        try shell.fmt(new, .{ "d1", "n", 1, 1, "\\u0000" }),
    }) |body| {
        try shop.expect_refused(.POST, "/products", body);
        try shop.expect_refused(.PUT, product_path, body);
    }
    const collection = "{{\"id\":\"" ++ id_prefix ++ "c1\",\"name\":\"{s}\"}}";
    for ([_][]const u8{ name_most ++ "n", "n\\u000b" }) |name| {
        try shop.expect_refused(.POST, "/collections", try shell.fmt(collection, .{name}));
    }

    // An email, asking for a code and confirming an order.
    const code = "{{\"email\":\"{s}\"}}";
    const email_most = "e" ** 254;
    try shop.expect(.POST, "/login/request", try shell.fmt(code, .{email_most}), "Code sent");
    for ([_][]const u8{ email_most ++ "e", "e\\u0000" }) |email| {
        try shop.expect_refused(.POST, "/login/request", try shell.fmt(code, .{email}));
    }
    try shop.expect_refused(
        .POST,
        "/orders/" ++ id_prefix ++ "b1/complete",
        "{\"result\":\"confirmed\",\"email\":\"" ++ email_most ++ "e\"}",
    );

    // The longest address of an image reaches its worker and comes back
    // from it: the product shows the thumbnail. 3,000 bytes of JSON, its
    // quotes among them.
    const edit = "{{\"name\":\"Lamp\",\"price_cents\":100,\"inventory\":3,\"version\":{d}," ++
        "\"image_url\":\"{s}\"}}";
    const url_most = "u" ** 2998;
    const url_over = try shell.fmt(edit, .{ 2, url_most ++ "u" });
    try shop.expect_refused(.PUT, product_path, url_over);
    try shop.expect(.PUT, product_path, try shell.fmt(edit, .{ 2, url_most }), "Updated");
    try shop.dev.wait_until_body(.GET, product_path, "/thumb.jpg");
}

/// An order whose total JavaScript would not hold exactly is refused,
/// with nothing taken.
fn input_total(shop: *const Shop) !void {
    // `input_limits` made it: $1,000,000 each, a billion in stock.
    const product = id_prefix ++ "d0";
    const order = id_prefix ++ "b2";
    const line = [_]Line{.{ .product = product, .quantity = 1_000_000_000 }};
    const body = try shop.order_body(order, &line);
    try shop.expect(.POST, "/orders", body, "The order's total is too large");
    try shop.expect_stock(product, 1_000_000_000);
    try shop.expect(.GET, "/orders/" ++ order, null, "Order not found");
}

/// The pages that list products and collections, holding as many as they
/// show, each with the longest name and a long description. And fifty
/// deleted products, first by id, hide none.
fn input_lists(shop: *const Shop) !void {
    const shell = shop.shell;
    // Three bytes each: the most a character of a name takes.
    const name = "\u{5B57}" ** 100;
    const description = "d" ** 7_000;
    const list_most = 50;
    for (0..list_most) |index| {
        const id = try shell.fmt("{x:0>32}", .{0x1000 + index});
        const body = try shell.fmt(
            "{{\"id\":\"{s}\",\"name\":\"{s}\",\"price_cents\":1,\"inventory\":1," ++
                "\"description\":\"{s}\"}}",
            .{ id, name, description },
        );
        try (try shop.dev.request(.POST, "/products", body)).expect_ok();
        const collection = try shell.fmt("{{\"id\":\"{s}\",\"name\":\"{s}\"}}", .{ id, name });
        try shop.expect(.POST, "/collections", collection, "Created");
        const gone = try shell.fmt("{x:0>32}", .{0x100 + index});
        try shop.product_create(gone, 1, 1);
        try shop.expect(.DELETE, try shell.fmt("/products/{s}", .{gone}), null, "Deleted");
    }
    const pages = [_]struct { path: []const u8, names_min: u32 }{
        // Two products made before these come first by id.
        .{ .path = "/", .names_min = list_most - 2 + list_most },
        .{ .path = "/products", .names_min = list_most - 2 },
        .{ .path = "/products?q=%E5%AD%97", .names_min = list_most },
        .{ .path = "/collections", .names_min = list_most },
    };
    for (pages) |page| {
        const answer = try shop.dev.request(.GET, page.path, null);
        errdefer std.debug.print("{s}: {d} bytes\n", .{ page.path, answer.body.len });
        try answer.expect_ok();
        try std.testing.expect(std.mem.count(u8, answer.body, name) >= page.names_min);
    }
}
