//! Project tests: a rule stated in the schema stops a handler that is
//! wrong, end to end.
//!
//! The example shop's schema says stock is never below zero
//! (`product_inventory_not_negative`, `examples/ecommerce-ts/schema.sql`).
//! A handler added here sells without checking the stock, as a bug
//! would. Under `tiger-web dev`, with the real sidecar: the oversell is
//! refused by SQLite, the browser is told nothing was applied, the stock
//! is as it was, the failure page and `tiger-web failures` name the
//! constraint, `tiger-web replay` gives back the handler's answer (the
//! write is the server's to refuse, not the handler's), and the server
//! goes on serving.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const failure_page = @import("framework/failure_page.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

/// A handler with a bug: it takes the quantity from the stock and never
/// checks that there is that much. Its SQL is relative, as the guide
/// says to write it; the schema's CHECK is what stops it.
const oversell_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";
    \\
    \\// [route] .oversell
    \\// match POST /products/:id/oversell
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  return { id: req.params.id, data: { quantity: Number(parsed.quantity) } };
    \\}
    \\
    \\// [prefetch] .oversell
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return {
    \\    product: db.query("SELECT id, inventory FROM products WHERE id = ?1", ctx.id),
    \\  };
    \\}
    \\
    \\// [handle] .oversell
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  if (!ctx.prefetched.product) return "not_found";
    \\  // The bug: the stock is never compared with the quantity.
    \\  db.execute(
    \\    "UPDATE products SET inventory = inventory - ?2 WHERE id = ?1",
    \\    ctx.id, ctx.data.quantity,
    \\  ).expectRows(1);
    \\  return "ok";
    \\}
    \\
    \\// [render] .oversell
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  switch (ctx.status) {
    \\    case "ok": page.html("<div>Sold</div>"); return;
    \\    case "not_found": page.html('<div class="error">Product not found</div>'); return;
    \\  }
    \\  throw new Error("unreachable: " + ctx.status);
    \\}
    \\
;

const product_id = "000000000000000000000000000000c1";
const inventory_path = "/products/" ++ product_id ++ "/inventory";
const refused_text = "CHECK constraint failed: product_inventory_not_negative, in write 1: " ++
    "UPDATE products SET inventory = inventory - ?2 WHERE id = ?1";

test "example shop: a handler that oversells is stopped by the schema's CHECK" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/oversell.ts", .data = oversell_source });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const created = try dev.request(
        .POST,
        "/products",
        "{\"id\":\"" ++ product_id ++ "\",\"name\":\"Lamp\",\"price_cents\":1999,\"inventory\":2}",
    );
    try created.expect_ok();
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">2</div>");

    // Five of two: refused by the database. The browser is told nothing
    // was applied; under `dev` the page shows the constraint.
    const oversold = try dev.request(
        .POST,
        "/products/" ++ product_id ++ "/oversell",
        "{\"quantity\":5}",
    );
    try std.testing.expectEqual(std.http.Status.ok, oversold.status);
    try std.testing.expectEqual(
        @as(?failure_page.Outcome, .failed),
        failure_page.outcome_of(oversold.body),
    );
    const reference = failure_page.reference_of(oversold.body) orelse
        return error.TestUnexpectedResult;
    for ([_][]const u8{
        "Nothing was changed.",
        "cause      write_failed (application)&#10;applied    nothing",
        "&#10;error      " ++ refused_text,
    }) |part| {
        if (std.mem.indexOf(u8, oversold.body, part) == null) {
            std.debug.print("not on the page: {s}\npage: {s}\n", .{ part, oversold.body });
            return error.TestUnexpectedResult;
        }
    }
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">2</div>");

    // The server serves on: one of two is sold.
    const sold = try dev.request(
        .POST,
        "/products/" ++ product_id ++ "/oversell",
        "{\"quantity\":1}",
    );
    try sold.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, sold.body, "<div>Sold</div>") != null);
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">1</div>");

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const hex = try shell.fmt("{x:0>32}", .{reference});
    // `failures` names the cause, its kind and the constraint.
    {
        const shown = try shell.exec_raw("{cli} failures tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = hex,
        });
        try project_tests.replay_expect(shown, 0, &.{
            try shell.fmt("reference         {s}\n", .{hex}),
            "write_failed",
            "application",
            "failure text      " ++ refused_text ++ "\n",
        }, &.{});
    }
    // Replay gives the handler the same request, and it answers as it
    // did, the write included: the refusal came after, in the database.
    {
        const replayed = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = hex,
        });
        try project_tests.replay_expect(replayed, 0, &.{
            "failed at execute_writes: write_failed (application)",
            "failure text      " ++ refused_text ++ "\n",
            "same: the handlers answer as they did. What failed came after their answer",
            "(write_failed)",
        }, &.{"different"});
    }
}
