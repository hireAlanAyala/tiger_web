//! One example of every kind of the build's diagnostics
//! (`build_diagnostic.zig`): a small handler file with the mistake in
//! it, and where the diagnostic points. Rendered by the one writer the
//! build uses, they are the review copy of every rule's words
//! (`testdata/build_diagnostics.txt`, compared by the test below) and
//! the guide's page of them (`docs/guide/build-errors.md`, written by
//! `main` below).
//!
//! To write both again after a change of wording or a new kind:
//!
//!     ./zig/zig build build-errors
//!
//! and read the diff: it is what a developer will read.

const std = @import("std");
const assert = std.debug.assert;
const diagnostic = @import("build_diagnostic.zig");
const Kind = diagnostic.Kind;
const Span = diagnostic.Span;
const client = @import("build_diagnostic_examples_client.zig");
const assets = @import("build_diagnostic_examples_assets.zig");
const schema = @import("build_diagnostic_examples_schema.zig");

/// A file the example is in. Each place is named by its text: the first
/// time `at` appears, after the first `after` when one is given.
pub const Example = struct {
    path: []const u8,
    source: []const u8,
    at: []const u8,
    after: []const u8 = "",
    /// The text of the annotation the diagnostic is under; none when
    /// empty.
    in: []const u8 = "",
    name: []const u8 = "",
    related: ?Place = null,
    help_code: ?[]const u8 = null,
};

/// A second place: in the example's file, or in a file of its own.
pub const Place = struct {
    path: ?[]const u8 = null,
    source: ?[]const u8 = null,
    at: []const u8,
    after: []const u8 = "",
};

const ts = "src/orders.ts";
/// An operation's name one character past the limit.
const name_too_long = "place_order_" ** 21 ++ "abcd";
comptime {
    assert(name_too_long.len == diagnostic.operation_name_size_max + 1);
}
const zig = "handlers/orders.zig";

/// The example of `kind`: each group of kinds has its own function, and
/// exactly one of them knows the kind (the test of every kind's example
/// would reach `unreachable` otherwise).
pub fn example_of(kind: Kind) Example {
    var found: ?Example = null;
    inline for (example_groups) |group| {
        if (group(kind)) |example| {
            assert(found == null);
            found = example;
        }
    }
    return found orelse unreachable;
}

const example_groups = .{
    example_annotation_a,
    example_annotation_b,
    example_route_a,
    example_route_b,
    example_live,
    example_phases_a,
    example_phases_b,
    example_worker_a,
    example_worker_b,
    example_cron,
    example_names_a,
    example_names_b,
    example_sdk_a,
    example_sdk_b,
    example_code_a,
    example_code_b,
    example_queries,
    client.example_place,
    client.example_piece,
    client.example_script,
    client.example_code,
    assets.example,
    schema.example,
};

fn example_annotation_a(kind: Kind) ?Example {
    return switch (kind) {
        .annotation_without_function => .{
            .path = ts,
            .source = "// [render] .get_order\n\n// [route] .list_orders\n",
            .at = "[render] .get_order",
            .in = "[render] .get_order",
        },
        .annotation_inside_function => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx: HandleContext) {\n" ++
                "  // [render] .place_order\n  return \"ok\";\n}\n",
            .at = "[render] .place_order",
            .in = "[render] .place_order",
            .name = "handle",
            .related = .{ .at = "[handle] .place_order" },
        },
        .comment_under_annotation => .{
            .path = ts,
            .source = "// [worker] .charge_payment\n// tiemout 30s\n" ++
                "export async function charge(ctx, db) {\n",
            .at = "// tiemout 30s",
            .in = "[worker] .charge_payment",
        },
        .declaration_not_a_function => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport default function (ctx) {\n",
            .at = "export default function (ctx) {",
            .in = "[handle] .place_order",
        },
        .function_not_exported => .{
            .path = ts,
            .source = "// [handle] .place_order\nfunction handle(ctx: HandleContext) {\n",
            .at = "handle",
            .after = "\n",
            .in = "[handle] .place_order",
            .name = "handle",
        },
        .function_type_parameters => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle<T>(ctx: T) {\n",
            .at = "handle",
            .after = "\n",
            .in = "[handle] .place_order",
            .name = "handle",
        },
        .function_without_body => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx: Ctx): string;\n" ++
                "export function handle(ctx) {\n",
            .at = "handle",
            .after = "\n",
            .in = "[handle] .place_order",
            .name = "handle",
        },
        .constant_not_a_function => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport const handle = wrap(save);\n",
            .at = "handle",
            .after = "\n",
            .in = "[handle] .place_order",
            .name = "handle",
        },
        else => null,
    };
}

fn example_annotation_b(kind: Kind) ?Example {
    return switch (kind) {
        .arrow_without_semicolon => .{
            .path = ts,
            .source = "// [render] .get_order\n" ++
                "export const render = (ctx, page) => page.html(view(ctx))\n",
            .at = "render",
            .after = "\n",
            .in = "[render] .get_order",
            .name = "render",
        },
        .arrow_returns_function => .{
            .path = ts,
            .source = "// [render] .get_order\nexport const render = (a) => (b) => a;\n",
            .at = "render",
            .after = "\n",
            .in = "[render] .get_order",
            .name = "render",
        },
        .return_type_in_braces => .{
            .path = zig,
            .source = "// [route] .get_order\npub fn route(ctx: Context) error{Bad}!void {\n",
            .at = "route",
            .after = "\n",
            .in = "[route] .get_order",
            .name = "route",
        },
        .phase_repeated => .{
            .path = ts,
            .source = "// [handle] .place_order\n" ++
                "export function handle(ctx) { return \"ok\"; }\n" ++
                "\n// [handle] .place_order\nexport function save(ctx) { return \"ok\"; }\n",
            .at = "[handle] .place_order",
            .after = "\n\n",
            .in = "[handle] .place_order",
            .name = "handle",
            .related = .{ .at = "[handle] .place_order" },
        },
        .action_in_two_languages => .{
            .path = zig,
            .source = "// [render] .get_order\npub fn render(ctx: Context) []const u8 {\n",
            .at = "[render] .get_order",
            .in = "[render] .get_order",
            .name = "Zig",
            .related = .{
                .path = ts,
                .source = "// [route] .get_order\n// match GET /orders/:id\n",
                .at = "[route] .get_order",
            },
        },
        .action_name_uppercase => .{
            .path = ts,
            .source = "// [route] .PlaceOrder\n// match POST /orders\n",
            .at = "[route] .PlaceOrder",
            .in = "[route] .PlaceOrder",
            .name = "PlaceOrder",
        },
        .action_name_starts_with_digit => .{
            .path = ts,
            .source = "// [route] .1st_order\n// match POST /orders\n",
            .at = "[route] .1st_order",
            .in = "[route] .1st_order",
            .name = "1st_order",
        },
        .action_name_too_long => .{
            .path = ts,
            .source = "// [route] ." ++ name_too_long ++ "\n// match POST /orders\n",
            .at = "[route] ." ++ name_too_long,
            .in = "[route] ." ++ name_too_long,
            .name = name_too_long,
        },
        .action_name_reserved => .{
            .path = ts,
            .source = "// [route] .__proto__\n// match POST /orders\n",
            .at = "[route] .__proto__",
            .in = "[route] .__proto__",
            .name = "__proto__",
        },
        else => null,
    };
}

fn example_route_a(kind: Kind) ?Example {
    const route = "// [route] .get_order\n";
    return switch (kind) {
        .match_without_route => .{
            .path = ts,
            .source = "}\n\n// match GET /orders/:id\n",
            .at = "// match GET /orders/:id",
        },
        .match_malformed => .{
            .path = ts,
            .source = route ++ "// match /orders/:id\n",
            .at = "// match /orders/:id",
            .in = "[route] .get_order",
        },
        .match_repeated => .{
            .path = ts,
            .source = route ++ "// match GET /orders/:id\n// match GET /order/:id\n",
            .at = "// match GET /order/:id",
            .in = "[route] .get_order",
        },
        .route_pattern_trailing_slash => .{
            .path = ts,
            .source = route ++ "// match GET /orders/\n",
            .at = "/orders/",
            .in = "[route] .get_order",
        },
        .route_pattern_empty_segment => .{
            .path = ts,
            .source = route ++ "// match GET /orders//items\n",
            .at = "/orders//items",
            .in = "[route] .get_order",
        },
        .route_pattern_reserved => .{
            .path = ts,
            .source = route ++ "// match GET /assets/:name\n",
            .at = "/assets/:name",
            .in = "[route] .get_order",
        },
        .route_parameter_name_empty => .{
            .path = ts,
            .source = route ++ "// match GET /orders/:\n",
            .at = "/orders/:",
            .in = "[route] .get_order",
        },
        .route_parameter_name_invalid => .{
            .path = ts,
            .source = route ++ "// match GET /orders/:order-id\n",
            .at = "/orders/:order-id",
            .in = "[route] .get_order",
        },
        else => null,
    };
}

fn example_route_b(kind: Kind) ?Example {
    return switch (kind) {
        .route_shared => .{
            .path = "src/search.ts",
            .source = "// [route] .search_orders\n// match GET /orders\n",
            .at = "// match GET /orders",
            .in = "[route] .search_orders",
            .name = "list_orders",
            .related = .{
                .path = "src/list.ts",
                .source = "// [route] .list_orders\n// match GET /orders\n",
                .at = "// match GET /orders",
            },
        },
        .query_before_match => .{
            .path = ts,
            .source = "// [route] .search_orders\n// query q\n// match GET /orders\n",
            .at = "// query q",
            .in = "[route] .search_orders",
        },
        .query_malformed => .{
            .path = ts,
            .source = "// [route] .search_orders\n// match GET /orders\n// query q, sort\n",
            .at = "// query q, sort",
            .in = "[route] .search_orders",
        },
        .query_too_many => .{
            .path = ts,
            .source = "// query a\n// query b\n// query c\n// query d\n// query e\n",
            .at = "// query e",
            .in = "",
        },
        .param_malformed => .{
            .path = ts,
            .source = "// [prefetch] .place_order\n// @param items.product_id\n",
            .at = "// @param items.product_id",
            .in = "[prefetch] .place_order",
        },
        else => null,
    };
}

fn example_live(kind: Kind) ?Example {
    const live_route = "// [route] .order_page\n// match GET /orders/:id\n// live\n";
    return switch (kind) {
        .live_repeated => .{
            .path = ts,
            .source = live_route ++ "// live\n",
            .at = "// live",
            .after = "// live\n",
            .in = "[route] .order_page",
        },
        .live_takes_nothing => .{
            .path = ts,
            .source = "// [route] .order_page\n// match GET /orders/:id\n// live 5s\n",
            .at = "5s",
            .in = "[route] .order_page",
        },
        .live_route_is_cron,
        .live_route_is_worker,
        .live_route_without_match,
        .live_route_not_get,
        .live_route_without_render,
        => .{
            .path = ts,
            .source = live_route,
            .at = "[route] .order_page",
            .in = "[route] .order_page",
        },
        else => null,
    };
}

fn example_phases_a(kind: Kind) ?Example {
    const cron = "// [cron] .purge_carts\n// every 1h\n";
    return switch (kind) {
        .request_phase_missing => .{
            .path = ts,
            .source = "// [route] .get_order\n// match GET /orders/:id\n",
            .at = "[route] .get_order",
            .in = "[route] .get_order",
            .name = "render",
        },
        .worker_in_zig => .{
            .path = zig,
            .source = "// [worker] .charge_payment\n// timeout 30s\n",
            .at = "[worker] .charge_payment",
            .in = "[worker] .charge_payment",
        },
        .worker_has_phase => .{
            .path = ts,
            .source = "}\n\n// [render] .charge_payment\n",
            .at = "[render] .charge_payment",
            .in = "[render] .charge_payment",
            .name = "render",
        },
        .cron_in_zig => .{
            .path = zig,
            .source = cron,
            .at = "[cron] .purge_carts",
            .in = "[cron] .purge_carts",
        },
        .cron_has_phase => .{
            .path = ts,
            .source = "}\n\n// [route] .purge_carts\n",
            .at = "[route] .purge_carts",
            .in = "[route] .purge_carts",
            .name = "route",
        },
        .cron_phase_missing => .{
            .path = ts,
            .source = cron,
            .at = "[cron] .purge_carts",
            .in = "[cron] .purge_carts",
            .name = "handle",
        },
        else => null,
    };
}

fn example_phases_b(kind: Kind) ?Example {
    const cron = "// [cron] .purge_carts\n// every 1h\n";
    return switch (kind) {
        .cron_phase_in_other_file => .{
            .path = "src/purge_handle.ts",
            .source = "// [handle] .purge_carts\n",
            .at = "[handle] .purge_carts",
            .in = "[handle] .purge_carts",
            .related = .{ .path = "src/purge.ts", .source = cron, .at = "[cron] .purge_carts" },
        },
        .cron_handle_without_function,
        .submitted_handle_without_function,
        => .{
            .path = ts,
            .source = "}\n\n// [handle] .purge_carts\n",
            .at = "[handle] .purge_carts",
            .in = "[handle] .purge_carts",
        },
        .crons_too_many => .{
            .path = "src/crons.ts",
            .source = "// [cron] .crons_seventeenth\n// every 1h\n",
            .at = "[cron] .crons_seventeenth",
            .in = "[cron] .crons_seventeenth",
        },
        .cron_prefetch_needs_request => .{
            .path = ts,
            .source = "// [prefetch] .purge_carts\nexport function prefetch(ctx, db) {\n",
            .at = "[prefetch] .purge_carts",
            .in = "[prefetch] .purge_carts",
        },
        .submitted_has_render => .{
            .path = ts,
            .source = "}\n\n// [render] .payment_done\n",
            .at = "[render] .payment_done",
            .in = "[render] .payment_done",
        },
        .submitted_phase_missing => .{
            .path = ts,
            .source = "// [handle] .payment_done\nexport function handle(ctx, db) {\n",
            .at = "[handle] .payment_done",
            .in = "[handle] .payment_done",
            .name = "prefetch",
        },
        else => null,
    };
}

fn example_worker_a(kind: Kind) ?Example {
    const worker = "// [worker] .charge_payment\n";
    const timed = "// [worker] .charge_payment\n// timeout ";
    return switch (kind) {
        .worker_timeout_missing, .worker_failed_missing => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n",
            .at = "[worker] .charge_payment",
            .in = "[worker] .charge_payment",
        },
        .worker_timeout_repeated => .{
            .path = ts,
            .source = timed ++ "30s\n// timeout 1m\n",
            .at = "// timeout 1m",
            .in = "[worker] .charge_payment",
        },
        .worker_timeout_not_a_duration => .{
            .path = ts,
            .source = timed ++ "30\n",
            .at = "30",
            .in = "[worker] .charge_payment",
        },
        .worker_timeout_unit => .{
            .path = ts,
            .source = timed ++ "1h\n",
            .at = "1h",
            .in = "[worker] .charge_payment",
        },
        .worker_timeout_zero => .{
            .path = ts,
            .source = timed ++ "0s\n",
            .at = "0s",
            .in = "[worker] .charge_payment",
        },
        .worker_timeout_too_long => .{
            .path = ts,
            .source = timed ++ "20m\n",
            .at = "20m",
            .in = "[worker] .charge_payment",
        },
        else => null,
    };
}

fn example_worker_b(kind: Kind) ?Example {
    const worker = "// [worker] .charge_payment\n";
    return switch (kind) {
        .worker_failed_repeated => .{
            .path = ts,
            .source = worker ++ "// failed .payment_failed\n// failed .refund\n",
            .at = "// failed .refund",
            .in = "[worker] .charge_payment",
        },
        .worker_failed_names_nothing => .{
            .path = ts,
            .source = worker ++ "// failed payment_failed\n",
            .at = "payment_failed",
            .in = "[worker] .charge_payment",
        },
        .worker_failed_not_one_name => .{
            .path = ts,
            .source = worker ++ "// failed .payment_failed .refund\n",
            .at = ".payment_failed .refund",
            .in = "[worker] .charge_payment",
        },
        else => null,
    };
}

fn example_cron(kind: Kind) ?Example {
    const cron = "// [cron] .purge_carts\n";
    const every = "// [cron] .purge_carts\n// every ";
    return switch (kind) {
        .cron_every_missing => .{
            .path = ts,
            .source = cron ++ "\n// [prefetch] .purge_carts\n",
            .at = "[cron] .purge_carts",
            .in = "[cron] .purge_carts",
        },
        .cron_every_repeated => .{
            .path = ts,
            .source = every ++ "1h\n// every 2h\n",
            .at = "// every 2h",
            .in = "[cron] .purge_carts",
        },
        .cron_every_not_a_duration => .{
            .path = ts,
            .source = every ++ "1 h\n",
            .at = "1 h",
            .in = "[cron] .purge_carts",
        },
        .cron_every_unit => .{
            .path = ts,
            .source = every ++ "2d\n",
            .at = "2d",
            .in = "[cron] .purge_carts",
        },
        .cron_every_zero => .{
            .path = ts,
            .source = every ++ "0m\n",
            .at = "0m",
            .in = "[cron] .purge_carts",
        },
        .cron_every_too_long => .{
            .path = ts,
            .source = every ++ "48h\n",
            .at = "48h",
            .in = "[cron] .purge_carts",
        },
        else => null,
    };
}

fn example_names_a(kind: Kind) ?Example {
    const call = "export async function charge(ctx, db) {\n  action.";
    return switch (kind) {
        .render_status_missing => .{
            .path = ts,
            .source = "export function handle(ctx, db) {\n  if (!ctx.prefetched.stock) " ++
                "return \"sold_out\";\n  return \"ok\";\n}\n\n// [render] .place_order\n",
            .at = "[render] .place_order",
            .in = "[render] .place_order",
            .name = "sold_out",
            .related = .{ .at = "sold_out" },
        },
        .render_status_unreturned => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  if (!ctx.prefetched.stock) return \"sold_out\";\n  return \"ok\";\n}\n\n" ++
                "// [render] .place_order\nexport function render(ctx, page) {\n" ++
                "  switch (ctx.status) {\n    case \"soldout\": page.html(\"Sold out\"); return;\n",
            .at = "\"soldout\"",
            .in = "[render] .place_order",
            .name = "`sold_out`, which the handle returns",
            .related = .{ .at = "[handle] .place_order" },
        },
        .status_not_literal => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  const status = pick(ctx.prefetched.stock);\n  return status;\n",
            .at = "status",
            .after = "return ",
            .in = "[handle] .place_order",
        },
        .status_spelling => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  if (!ctx.prefetched.stock) return \"sold-out\";\n",
            .at = "\"sold-out\"",
            .in = "[handle] .place_order",
        },
        .handle_return_missing => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  if (!ctx.prefetched.stock) return \"sold_out\";\n" ++
                "  db.execute(\"INSERT INTO orders (id) VALUES (?1)\", ctx.id);\n}\n",
            .at = "}",
            .after = "ctx.id);\n",
            .in = "[handle] .place_order",
        },
        .get_writes => .{
            .path = ts,
            .source = "// [route] .sign_out\n// match GET /sign-out\n\n" ++
                "// [handle] .sign_out\nexport function handle() {\n" ++
                "  return { status: \"ok\", session: \"signOut\" };\n",
            .at = "session",
            .in = "[handle] .sign_out",
            .name = "session",
            .related = .{ .at = "// match GET /sign-out" },
        },
        .write_before_refusal => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  db.execute(\"UPDATE stock SET held = 1 WHERE id = ?1\", ctx.id)" ++
                ".expectRows(1);\n" ++
                "  if (!ctx.data.paid) return \"unpaid\";\n",
            .at = "\"unpaid\"",
            .in = "[handle] .place_order",
            .related = .{ .at = "db.execute" },
        },
        .keep_without_write => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  if (!ctx.data.paid) return { status: \"unpaid\", keep: true };\n",
            .at = "keep",
            .in = "[handle] .place_order",
        },
        .write_rows_unstated => .{
            .path = ts,
            .source = "// [handle] .pay_order\nexport function handle(ctx, db) {\n" ++
                "  db.execute(\"UPDATE orders SET paid = 1 WHERE id = ?1\", ctx.id);\n",
            .at = "db.execute",
            .in = "[handle] .pay_order",
            .name = "an UPDATE",
        },
        .status_name_invalid => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  return \"1st_try\";\n",
            .at = "1st_try",
            .in = "[handle] .place_order",
            .name = "1st_try",
        },
        .statuses_too_many => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  return \"gift_wrap_unavailable\";\n",
            .at = "gift_wrap_unavailable",
            .in = "[handle] .place_order",
            .name = "gift_wrap_unavailable",
        },
        .worker_not_declared => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport function handle(ctx, db) {\n" ++
                "  worker.charge_payment(ctx.id, { cents: 500 });\n",
            .at = "charge_payment",
            .in = "[handle] .place_order",
            .name = "charge_payment",
        },
        .worker_names_missing_action => .{
            .path = ts,
            .source = "// [worker] .charge_payment\n" ++ call ++ "payment_done(ctx.id, {});\n",
            .at = "payment_done",
            .in = "[worker] .charge_payment",
            .name = "payment_done",
        },
        .worker_names_worker => .{
            .path = ts,
            .source = "// [worker] .charge_payment\n" ++ call ++ "send_receipt(ctx.id, {});\n",
            .at = "send_receipt",
            .in = "[worker] .charge_payment",
            .name = "send_receipt",
        },
        else => null,
    };
}

fn example_names_b(kind: Kind) ?Example {
    const charge = "// [worker] .charge_payment\n// timeout 30s\n// failed ";
    const call = "export async function charge(ctx, db) {\n  action.";
    return switch (kind) {
        .worker_names_cron => .{
            .path = ts,
            .source = charge ++ ".purge_carts\n",
            .at = ".purge_carts",
            .in = "[worker] .charge_payment",
            .name = "purge_carts",
        },
        .worker_names_live_route => .{
            .path = ts,
            .source = "// [worker] .charge_payment\n" ++ call ++ "order_page(ctx.id, {});\n",
            .at = "order_page",
            .in = "[worker] .charge_payment",
            .name = "order_page",
        },
        .worker_names_handle_without_function => .{
            .path = ts,
            .source = "// [worker] .charge_payment\n" ++ call ++ "list_orders(ctx.id, {});\n",
            .at = "list_orders",
            .in = "[worker] .charge_payment",
            .name = "list_orders",
        },
        .worker_names_zig_action => .{
            .path = ts,
            .source = charge ++ ".payment_failed\n",
            .at = ".payment_failed",
            .in = "[worker] .charge_payment",
            .name = "payment_failed",
        },
        .worker_calls_failure_action => .{
            .path = ts,
            .source = charge ++ ".charge_failed\n" ++ call ++ "refund_failed(ctx.id, {});\n",
            .at = "refund_failed",
            .after = "action.",
            .in = "[worker] .charge_payment",
            .name = "refund_failed",
            .related = .{
                .path = "src/refunds.ts",
                .source = "// [worker] .refund\n// timeout 30s\n// failed .refund_failed\n",
                .at = ".refund_failed",
            },
        },
        else => null,
    };
}

fn example_sdk_a(kind: Kind) ?Example {
    const handle = "// [handle] .place_order\nexport function handle(ctx, db) {\n";
    const worker = "// [worker] .charge_payment\n";
    return switch (kind) {
        .sdk_imported_as_namespace => sdk("import * as sdk from \"tigerweb-node\";\n"),
        .sdk_imported_by_default => sdk("import sdk from \"tigerweb-node\";\n"),
        .sdk_required => sdk("const sdk = require(\"tigerweb-node\");\n"),
        .sdk_imported_at_run_time => sdk("const sdk = await import(\"tigerweb-node\");\n"),
        .sdk_exported_again => sdk("export { worker } from \"tigerweb-node\";\n"),
        .sdk_path_imported => .{
            .path = ts,
            .source = "import { worker } from \"tigerweb-node/src/worker\";\n",
            .at = "\"tigerweb-node/src/worker\"",
        },
        .sdk_named_outside_import => sdk("const name = \"tigerweb-node\";\n"),
        .name_imported_from_other_module => .{
            .path = ts,
            .source = "import { worker } from \"./jobs\";\n",
            .at = "worker",
            .name = "worker",
        },
        .worker_used_outside_handle => .{
            .path = ts,
            .source = "function charge(id: string) {\n  worker.charge_payment(id, {});\n",
            .at = "worker",
        },
        .worker_not_called => .{
            .path = ts,
            .source = handle ++ "  const dispatch = worker;\n",
            .at = "worker",
            .in = "[handle] .place_order",
        },
        .worker_call_in_template => .{
            .path = ts,
            .source = handle ++ "  const note = `${worker.charge_payment(ctx.id, {})}`;\n",
            .at = "`${worker.charge_payment(ctx.id, {})}`",
            .in = "[handle] .place_order",
        },
        .action_used_outside_worker => .{
            .path = ts,
            .source = "function done(id: string) {\n  action.payment_done(id, {});\n",
            .at = "action",
        },
        .action_not_called => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n" ++
                "  const record = action;\n",
            .at = "action",
            .in = "[worker] .charge_payment",
        },
        else => null,
    };
}

fn example_sdk_b(kind: Kind) ?Example {
    const worker = "// [worker] .charge_payment\n";
    return switch (kind) {
        .action_indexed => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n" ++
                "  action[ctx.data.next](ctx.id, {});\n",
            .at = "action",
            .in = "[worker] .charge_payment",
        },
        .action_call_in_template => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n" ++
                "  log(`${action.payment_done(ctx.id, {})}`);\n",
            .at = "`${action.payment_done(ctx.id, {})}`",
            .in = "[worker] .charge_payment",
        },
        .operation_renamed => .{
            .path = ts,
            .source = "import { operation } from \"tigerweb-node\";\n",
            .at = "operation",
        },
        .render_list_renamed => .{
            .path = ts,
            .source = "import { value, signals } from \"tigerweb-node\";\n",
            .at = "signals",
            .name = "signals",
        },
        .worker_db_not_named => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, reads) {\n",
            .at = "export async function charge(ctx, reads)",
            .in = "[worker] .charge_payment",
        },
        .worker_db_not_called => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n" ++
                "  const rows = load(db, ctx.id);\n",
            .at = "db",
            .after = "load(",
            .in = "[worker] .charge_payment",
        },
        .worker_sql_not_literal => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n" ++
                "  const order = await db.query(`SELECT * FROM orders WHERE id = ${ctx.id}`);\n",
            .at = "`SELECT * FROM orders WHERE id = ${ctx.id}`",
            .in = "[worker] .charge_payment",
        },
        .worker_sql_not_select => .{
            .path = ts,
            .source = worker ++ "export async function charge(ctx, db) {\n" ++
                "  await db.query(\"UPDATE orders SET paid = 1 WHERE id = ?1\", ctx.id);\n",
            .at = "\"UPDATE orders SET paid = 1 WHERE id = ?1\"",
            .in = "[worker] .charge_payment",
        },
        else => null,
    };
}

fn sdk(source: []const u8) Example {
    return .{ .path = ts, .source = source, .at = "\"tigerweb-node\"" };
}

fn example_code_a(kind: Kind) ?Example {
    const handle = "// [handle] .place_order\nexport function handle(ctx, db) {\n";
    const render = "// [render] .get_order\nexport function render(ctx, page) {\n";
    return switch (kind) {
        .route_async => .{
            .path = ts,
            .source = "// [route] .get_order\nexport async function route(req) {\n",
            .at = "async",
            .in = "[route] .get_order",
        },
        .route_returns_body => .{
            .path = ts,
            .source = "// [route] .get_order\nexport function route(req) {\n" ++
                "  return { id: req.params.id, body: { tab: req.params.tab } };\n",
            .at = "body",
            .in = "[route] .get_order",
        },
        .route_params_returned => .{
            .path = ts,
            .source = "// [route] .get_order\nexport function route(req) {\n" ++
                "  return { id: req.params.id, params: { tab: req.params.tab } };\n",
            .at = "params",
            .after = "id, ",
            .in = "[route] .get_order",
        },
        .handle_async => .{
            .path = ts,
            .source = "// [handle] .place_order\nexport async function handle(ctx, db) {\n",
            .at = "async",
            .in = "[handle] .place_order",
        },
        .render_async => .{
            .path = ts,
            .source = "// [render] .get_order\nexport async function render(ctx, page) {\n",
            .at = "async",
            .in = "[render] .get_order",
        },
        .render_page_not_named => .{
            .path = ts,
            .source = "// [render] .get_order\n" ++
                "export function render(ctx: RenderContext, out: Page) {\n",
            .at = "export function render(ctx: RenderContext, out: Page)",
            .in = "[render] .get_order",
        },
        .clock_read => .{
            .path = ts,
            .source = render ++ "  const today = Date.now();\n",
            .at = "Date.now()",
            .in = "[render] .get_order",
            .name = "`Date.now()`",
        },
        .randomness_unseeded => .{
            .path = ts,
            .source = handle ++ "  const code = Math.random();\n",
            .at = "Math.random()",
            .in = "[handle] .place_order",
            .name = "`Math.random()`",
        },
        .outside_reached => .{
            .path = ts,
            .source = handle ++ "  fetch(\"https://example.com/charge\");\n",
            .at = "fetch(\"https://example.com/charge\")",
            .in = "[handle] .place_order",
            .name = "`fetch()`",
        },
        .handler_waits => .{
            .path = ts,
            .source = handle ++ "  setTimeout(() => notify(ctx.id), 1000);\n",
            .at = "setTimeout(() => notify(ctx.id), 1000)",
            .in = "[handle] .place_order",
            .name = "`setTimeout()`",
        },
        .templates_too_deep => .{
            .path = ts,
            .source = render ++
                "  page.html(`${a ? `${b ? `${c ? `${d}` : \"\"}` : \"\"}` : \"\"}`);\n",
            .at = "`${d}`",
            .in = "[render] .get_order",
        },
        else => null,
    };
}

fn example_code_b(kind: Kind) ?Example {
    const handle = "// [handle] .place_order\nexport function handle(ctx, db) {\n";
    const prefetch = "// [prefetch] .get_order\nexport function prefetch(ctx, db) {\n";
    const render = "// [render] .get_order\nexport function render(ctx, page) {\n";
    return switch (kind) {
        .prefetch_parameters => .{
            .path = ts,
            .source = "// [prefetch] .get_order\nexport function prefetch(msg, db) {\n" ++
                "  return { order: db.query(\"SELECT id FROM orders WHERE id = ?1\", msg.id) };\n",
            .at = "msg",
            .in = "[prefetch] .get_order",
        },
        .prefetch_async => .{
            .path = ts,
            .source = "// [prefetch] .get_order\nexport async function prefetch(ctx, db) {\n",
            .at = "async",
            .in = "[prefetch] .get_order",
        },
        .prefetch_waits,
        .prefetch_returns_no_object,
        .prefetch_returns_twice,
        .prefetch_value_not_query,
        .prefetch_query_not_returned,
        .prefetch_order_differs,
        .prefetch_too_many_queries,
        => .{
            .path = ts,
            .source = prefetch,
            .at = "[prefetch] .get_order",
            .in = "[prefetch] .get_order",
        },
        .prefetch_sql_not_select => .{
            .path = ts,
            .source = prefetch ++ "  return { order: db.query(\"DELETE FROM carts\") };\n",
            .at = "DELETE FROM carts",
            .in = "[prefetch] .get_order",
        },
        .render_sql_not_select => .{
            .path = ts,
            .source = render ++ "  const sql = \"UPDATE orders SET seen = 1\";\n",
            .at = "UPDATE orders SET seen = 1",
            .in = "[render] .get_order",
        },
        .handle_sql_not_write => .{
            .path = ts,
            .source = handle ++ "  db.execute(\"SELECT * FROM orders WHERE id = ?1\", ctx.id);\n",
            .at = "SELECT * FROM orders WHERE id = ?1",
            .in = "[handle] .place_order",
        },
        .sql_names_reserved_table => .{
            .path = ts,
            .source = prefetch ++ "  return { log: db.query(\"SELECT * FROM tiger_web_log\") };\n",
            .at = "SELECT * FROM tiger_web_log",
            .in = "[prefetch] .get_order",
        },
        .sql_not_literal => .{
            .path = ts,
            .source = handle ++ "  db.execute(statements.paid, ctx.id);\n",
            .at = "statements.paid",
            .in = "[handle] .place_order",
        },
        .sql_too_long => .{
            .path = ts,
            .source = prefetch ++ "  return { order: db.query(`SELECT * FROM orders WHERE " ++
                "id IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14 ...`) };\n",
            .at = "`SELECT * FROM orders WHERE id IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, " ++
                "?11, ?12, ?13, ?14 ...`",
            .in = "[prefetch] .get_order",
        },
        .write_replace => .{
            .path = ts,
            .source = handle ++
                "  db.execute(\"REPLACE INTO stock (id, n) VALUES (?1, ?2)\", ctx.id, 5);\n",
            .at = "REPLACE INTO stock (id, n) VALUES (?1, ?2)",
            .in = "[handle] .place_order",
        },
        else => null,
    };
}

/// SQL against the project's tables. `annotation_queries_test.zig` builds
/// a project with each of these mistakes and holds the build to these
/// words.
fn example_queries(kind: Kind) ?Example {
    const in = "[prefetch] .get_order";
    const prefetch = "// [prefetch] .get_order\nexport function prefetch(ctx, db) {\n";
    return switch (kind) {
        .sql_column_unknown => .{
            .path = ts,
            .source = prefetch ++ "  return { order: db.query(\"SELECT id, totl FROM orders " ++
                "WHERE id = ?1\", ctx.id) };\n",
            .at = "totl",
            .in = in,
            .name = "no column `totl`; there is `orders.total`",
            .help_code = "`orders`, last changed by 0001_initial.sql, has: id, total, state",
        },
        .sql_table_unknown => .{
            .path = ts,
            .source = prefetch ++
                "  return { order: db.query(\"SELECT id FROM receipts WHERE id = ?1\", " ++
                "ctx.id) };\n",
            .at = "receipts",
            .in = in,
            .name = "no table `receipts`",
            .help_code = "The tables are: orders, stock",
        },
        .sql_not_prepared => .{
            .path = ts,
            .source = prefetch ++
                "  return { order: db.query(\"SELECT id FORM orders WHERE id = ?1\", ctx.id) };\n",
            .at = "orders",
            .in = in,
            .name = "near \"orders\": syntax error",
            .help_code = "`orders`, last changed by 0001_initial.sql, has: id, total, state",
        },
        .sql_clock_read => .{
            .path = ts,
            .source = prefetch ++ "  return { late: db.queryAll(\"SELECT id FROM orders " ++
                "WHERE state < CURRENT_TIMESTAMP\") };\n",
            .at = "CURRENT_TIMESTAMP",
            .in = in,
            .name = "`CURRENT_TIMESTAMP` reads the clock",
        },
        .sql_randomness_drawn => .{
            .path = ts,
            .source = prefetch ++ "  return { some: db.queryAll(\"SELECT id FROM orders " ++
                "ORDER BY random() LIMIT 5\") };\n",
            .at = "random",
            .in = in,
            .name = "`random` draws randomness",
        },
        .sql_values_count => .{
            .path = ts,
            .source = prefetch ++
                "  return { order: db.query(\"SELECT total FROM orders WHERE id = ?1\") };\n",
            .at = "db.query",
            .in = in,
            .name = "its SQL has 1 parameter and it gives 0 values",
        },
        else => null,
    };
}

// =====================================================================
// Rendering
// =====================================================================

/// Where an example points. One that names no place is of the file
/// itself, of which nothing is shown (a file of `assets/` refused
/// whole).
fn example_span(example: Example) Span {
    if (example.at.len > 0) return span_find(example.source, example.at, example.after);
    assert(example.source.len == 0);
    assert(example.after.len == 0);
    return .{ .start = 0, .end = 0 };
}

pub fn span_find(source: []const u8, at: []const u8, after: []const u8) Span {
    assert(at.len > 0);
    const from = if (after.len == 0)
        0
    else
        (std.mem.indexOf(u8, source, after) orelse unreachable) + after.len;
    const start = std.mem.indexOfPos(u8, source, from, at) orelse unreachable;
    return .{ .start = @intCast(start), .end = @intCast(start + at.len) };
}

/// The example of `kind`, as the build writes its diagnostic.
pub fn example_write(writer: anytype, kind: Kind) !void {
    const example = example_of(kind);
    var files: [2]diagnostic.File = undefined;
    files[0] = .{ .path = example.path, .content = example.source };
    var files_count: usize = 1;
    const annotation: ?Span = if (example.in.len == 0)
        null
    else
        span_find(example.source, example.in, "");
    var related: ?diagnostic.Related = null;
    if (example.related) |place| {
        var file: u16 = 0;
        if (place.path) |path| {
            files[1] = .{ .path = path, .content = place.source.? };
            files_count = 2;
            file = 1;
        }
        related = .{
            .file = file,
            .span = span_find(files[file].content, place.at, place.after),
        };
    }
    var diagnostic_example = diagnostic.make(
        kind,
        0,
        example_span(example),
        .{ .annotation = annotation, .name = example.name, .related = related },
    );
    diagnostic_example.help_code = example.help_code;
    var list: diagnostic.List = .{};
    // `add` holds an example to the rules a check is held to.
    list.add(diagnostic_example);
    try diagnostic.diagnostic_write(writer, files[0..files_count], &diagnostic_example);
}

/// Every kind's example, in the order of the kinds, a blank line
/// between them: `testdata/build_diagnostics.txt`.
pub fn examples_write(writer: anytype) !void {
    for (std.enums.values(Kind), 0..) |kind, index| {
        if (index > 0) try writer.writeAll("\n");
        try example_write(writer, kind);
    }
}

/// `docs/guide/build-errors.md`: every kind, its title, and its example.
pub fn guide_write(writer: anytype) !void {
    try writer.writeAll(guide_head);
    for (std.enums.values(Kind)) |kind| {
        const text = diagnostic.text_of(kind);
        try writer.print("\n## `{s}`\n\n{s}.\n\n```\n", .{ @tagName(kind), text.title });
        try example_write(writer, kind);
        try writer.writeAll("```\n");
    }
}

const guide_head =
    \\# What the build says when it refuses a project
    \\
    \\<!-- Written by `./zig/zig build build-errors` from
    \\src/build_diagnostic.zig and src/build_diagnostic_examples.zig. Do
    \\not edit: change the words there, and build this page again. -->
    \\
    \\`tiger-web build` reads every handler before it compiles anything. When
    \\a handler breaks one of the framework's rules, the build stops and says
    \\so, once for each mistake, sorted by file and place:
    \\
    \\- `error[kind]: title`: what is wrong. The kind is the rule's name,
    \\  the heading of its section below.
    \\- `--> path:line:column`: where, as an editor opens it. The column
    \\  counts characters.
    \\- The line, the line above it, and a caret under the exact text, with
    \\  what is wrong with it. A second `-->` block, when there is one, is
    \\  the other place the rule involves (where a phase was first written,
    \\  the return of a status a render does not show).
    \\- `= in:` the annotation the mistake is under.
    \\- `= why:` why the rule exists.
    \\- `= help:` what to write instead.
    \\
    \\The last line says how many errors there are, in how many files. The
    \\build shows the first 64 and counts the rest. Every kind is an error:
    \\the build has no warnings.
    \\
    \\## The browser's JavaScript: what the build catches and what it does not
    \\
    \\All of a project's client code (signals scripts, handlers, `{{ }}` and
    \\the code of `js`) is compiled into one JavaScript module. A browser
    \\refuses a module with an error of syntax in it as a whole: then no code
    \\of any page runs. So every build gives the whole module to node's
    \\parser, which is a browser's, and what it refuses is a build error at
    \\the handler, the `{{ }}`, the signals script or the `js` it is in, in
    \\the parser's own words (`client_code_refused_by_browser`): a name
    \\declared twice in one scope, `await` outside an async function, `yield`
    \\outside a generator, a regular expression that does not compile, what
    \\strict mode refuses (`delete` of a bare name, an octal literal, a
    \\reserved name as a variable).
    \\
    \\The build does not catch what fails while the code runs: a name that
    \\is not defined, a call of what is not a function, a property of `null`
    \\or `undefined`, an error thrown, a loop that does not end. Those fail
    \\in the browser one handler or `{{ }}` at a time, and the console shows
    \\them; a handler is an async function, so its error is an unhandled
    \\rejection.
    \\
    \\Each section below is one kind, with an example as the build prints it.
    \\
;

/// `./zig/zig build build-errors`, from the repository's root: writes
/// the guide's page and the golden file. `ci -- scan` runs it and fails
/// when either differs from what is committed.
pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer assert(gpa.deinit() == .ok);

    const allocator = gpa.allocator();
    var output = std.ArrayList(u8).init(allocator);
    defer output.deinit();

    try guide_write(output.writer());
    try std.fs.cwd().writeFile(.{ .sub_path = guide_path, .data = output.items });
    output.clearRetainingCapacity();
    try examples_write(output.writer());
    try std.fs.cwd().writeFile(.{ .sub_path = golden_path, .data = output.items });
}

const guide_path = "docs/guide/build-errors.md";
const golden_path = "src/testdata/build_diagnostics.txt";

test "every kind's example, rendered, is the golden file" {
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    try examples_write(output.writer());
    // A changed wording or a new kind: `./zig/zig build build-errors`
    // writes the file again; read its diff before committing it.
    try std.testing.expectEqualStrings(@embedFile("testdata/build_diagnostics.txt"), output.items);
}

test "every kind's example: its place is in its file, and its name fills its words" {
    var output = std.ArrayList(u8).init(std.testing.allocator);
    defer output.deinit();

    for (std.enums.values(Kind)) |kind| {
        const example = example_of(kind);
        const text = diagnostic.text_of(kind);
        // `span_find` reaches `unreachable` for a place not in its file.
        const span = example_span(example);
        try std.testing.expect(span.end <= example.source.len);
        if (example.in.len > 0) {
            try std.testing.expect(std.mem.indexOf(u8, example.source, example.in) != null);
        }
        try std.testing.expect(text.related.len > 0 or example.related == null);
        // A kind whose words take a name has one, and it is written
        // where `{name}` was; a kind whose words take none has none.
        try std.testing.expectEqual(diagnostic.text_uses_name(text), example.name.len > 0);
        output.clearRetainingCapacity();
        try example_write(output.writer(), kind);
        try std.testing.expect(std.mem.indexOf(u8, output.items, "{name}") == null);
        if (example.name.len > 0) {
            // As the build shows it: cut at `name_size_max`.
            const shown = diagnostic.Name.from(example.name);
            try std.testing.expect(std.mem.indexOf(u8, output.items, shown.slice()) != null);
        }
    }
}
