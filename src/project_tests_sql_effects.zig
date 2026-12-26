//! Project tests: a handler's SQL that asks for the current time, end to
//! end.
//!
//! The build refuses what the SQL names (`random()`, `CURRENT_TIMESTAMP`:
//! `annotation_queries_test.zig`), and cannot see a time that arrives as
//! a value. A handler in TypeScript, added to the example shop, gives a
//! request's own text to SQLite's `date` and `unixepoch`. Under
//! `tiger-web dev`, with the real sidecar: a date is taken; `now` fails
//! the action, in its query and in its write, with nothing changed, and
//! the failure page says what to write instead.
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

const restock_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";
    \\
    \\// [route] .restock_on
    \\// match POST /products/:id/restock-on
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  return { id: req.params.id, data: { read: String(parsed.read), write: String(parsed.write) } };
    \\}
    \\
    \\// [prefetch] .restock_on
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { day: db.query("SELECT date(?1) AS day", ctx.data.read) };
    \\}
    \\
    \\// [handle] .restock_on
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute(
    \\    "UPDATE products SET inventory = unixepoch(?2) WHERE id = ?1",
    \\    ctx.id, ctx.data.write,
    \\  ).expectRows(1);
    \\  return "ok";
    \\}
    \\
    \\// [render] .restock_on
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  switch (ctx.status) {
    \\    case "ok": page.html(`<div>${ctx.prefetched.day.day}</div>`); return;
    \\  }
    \\  throw new Error("unreachable: " + ctx.status);
    \\}
    \\
;

const product_id = "000000000000000000000000000000d1";
const inventory_path = "/products/" ++ product_id ++ "/inventory";
const words = "the SQL asks for the current time (&#39;now&#39;, a date function given no time, " ++
    "or a column&#39;s default): pass the action&#39;s time, ctx.now, as a parameter";

test "example shop: a request whose text is `now` does not make its SQL read the clock" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/restock_on.ts", .data = restock_source });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const created = try dev.request(
        .POST,
        "/products",
        "{\"id\":\"" ++ product_id ++ "\",\"name\":\"Lamp\",\"price_cents\":1999,\"inventory\":2}",
    );
    try created.expect_ok();

    const cases = [_]struct { body: []const u8, says: []const u8 }{
        .{
            .body = "{\"read\":\"now\",\"write\":\"1970-01-01\"}",
            .says = "[prefetch] .restock_on: &quot;day&quot;, " ++ words,
        },
        .{
            .body = "{\"read\":\"2026-12-25\",\"write\":\"now\"}",
            .says = words ++ ", in write 1: UPDATE products SET inventory = unixepoch(?2)",
        },
    };
    for (cases) |case| {
        const path = "/products/" ++ product_id ++ "/restock-on";
        const refused = try dev.request(.POST, path, case.body);
        errdefer std.debug.print("{s}\n{s}\n", .{ case.body, refused.body });
        try std.testing.expectEqual(
            @as(?failure_page.Outcome, .failed),
            failure_page.outcome_of(refused.body),
        );
        try std.testing.expect(std.mem.indexOf(u8, refused.body, case.says) != null);
        try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">2</div>");
    }

    const taken = try dev.request(
        .POST,
        "/products/" ++ product_id ++ "/restock-on",
        "{\"read\":\"2026-12-25 10:00\",\"write\":\"1970-01-01 00:00:07\"}",
    );
    try taken.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, taken.body, "<div>2026-12-25</div>") != null);
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">7</div>");
}
