//! Project tests: what a handle answers, held to its rules end to end, by
//! the build and behind it.
//!
//! The build refuses a handle that can end without a status
//! (`handle_return_missing`) and a GET's that writes (`get_writes`), the
//! route's match shown beside, and a render that does not cover its
//! handle's statuses, or tests for one that is none of them. What no
//! reading of the code sees, here a status or a session spread into the
//! returned object, is held at run time under `tiger-web dev`, with the
//! real sidecar: an answer with no status, one with a status the build
//! did not read, and a GET that signs the browser out each fail, nothing
//! of them saved, the failure page saying why.
//!
//! In a file of its own, imported by `project_tests.zig` (its head).

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const failure_page = @import("framework/failure_page.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

const imports =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { HandleContext, WriteDb } from "tigerweb-node";
    \\import { worker } from "tigerweb-node";
    \\
    \\
;

/// Ends with a status only when it saves (line 20 is its last brace).
const no_status_source = imports ++
    \\// [route] .save_note
    \\// match POST /note
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: JSON.parse(req.body).id, data: {} };
    \\}
    \\
    \\// [prefetch] .save_note
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .save_note
    \\export function handle(ctx: HandleContext, db: WriteDb): any {
    \\  if (ctx.now > 0) {
    \\    db.execute("INSERT INTO items (id, name) VALUES (?1, 'note')", ctx.id);
    \\    return "ok";
    \\  }
    \\}
    \\
    \\// [render] .save_note
    \\export function render(_ctx: RenderContext, page: Page): void { page.html("saved"); }
    \\
;

/// A page whose GET dispatches a worker (line 16).
const get_writes_source = imports ++
    \\// [route] .peek
    \\// match GET /peek/:id
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: req.params.id, data: {} };
    \\}
    \\
    \\// [prefetch] .peek
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .peek
    \\export function handle(ctx: HandleContext): string {
    \\  worker.stamp_item(ctx.id, { suffix: "-seen" });
    \\  return "ok";
    \\}
    \\
    \\// [render] .peek
    \\export function render(_ctx: RenderContext, page: Page): void { page.html("peeked"); }
    \\
;

/// A render whose second test is not of a status of its handle: the one
/// below, which returns `ok` and `gone`, or none, which answers `ok`. The
/// `[handle]` is on line 14, its function, when it has one, a line more.
fn render_source(comptime handle: []const u8, comptime status: []const u8) []const u8 {
    return imports ++
        \\// [route] .look
        \\// match GET /look/:id
        \\export function route(req: RouteRequest): RouteResult | null {
        \\  return { id: req.params.id, data: {} };
        \\}
        \\
        \\// [prefetch] .look
        \\export function prefetch() { return {}; }
        \\
        \\// [handle] .look
        \\
    ++ handle ++
        \\
        \\// [render] .look
        \\export function render(ctx: RenderContext, page: Page): void {
        \\  if (ctx.status === "ok") page.html("seen");
        \\  if (ctx.status === "
    ++ status ++
        \\") page.html("gone");
        \\}
        \\
    ;
}
const look_missing_source = render_source(look_handle, "goen");
const look_unreturned_source = render_source("", "gone");
const look_handle =
    \\export const handle = (ctx: HandleContext) => ctx.now > 0 ? "ok" : "gone";
    \\
;

/// Two actions the build accepts, `said` spread into what each returns.
/// `answer` saves an item first.
const answer_source = imports ++
    \\// [route] .answer
    \\// match POST /answer
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const { id, said } = JSON.parse(req.body);
    \\  return { id, data: { said } };
    \\}
    \\
    \\// [prefetch] .answer
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .answer
    \\export function handle(ctx: HandleContext, db: WriteDb): any {
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, 'answered')", ctx.id);
    \\  return { status: "ok", ...ctx.data.said };
    \\}
    \\
    \\// [render] .answer
    \\export function render(_ctx: RenderContext, page: Page): void { page.html("answered"); }
    \\
;
const leave_source = imports ++
    \\// [route] .leave
    \\// match GET /leave
    \\export function route(_req: RouteRequest): RouteResult | null { return {}; }
    \\
    \\// [prefetch] .leave
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .leave
    \\export function handle(_ctx: HandleContext): any {
    \\  const said = JSON.parse('{"session":"signOut"}');
    \\  return { status: "ok", ...said };
    \\}
    \\
    \\// [render] .leave
    \\export function render(_ctx: RenderContext, page: Page): void { page.html("left"); }
    \\
;

fn answer_body(comptime last: []const u8, comptime said: []const u8) []const u8 {
    return "{\"id\":\"" ++ "0" ** 31 ++ last ++ "\",\"said\":" ++ said ++ "}";
}

/// The failure page of an answer refused, `parts` on it.
fn expect_refused(response: project_tests.Response, parts: []const []const u8) !void {
    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expectEqual(
        @as(?failure_page.Outcome, .failed),
        failure_page.outcome_of(response.body),
    );
    for (parts) |part| {
        if (std.mem.indexOf(u8, response.body, part) != null) continue;
        std.debug.print("not on the page: {s}\npage: {s}\n", .{ part, response.body });
        return error.TestUnexpectedResult;
    }
}

test "scaffolded project: a handle that ends with no status, or a GET that writes, is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try project_tests.build_refused(shell, project, "src/note.ts", no_status_source, .{
        .kind = "handle_return_missing",
        .place = "src/note.ts:20:1",
    });
    try project_tests.build_refused(shell, project, "src/peek.ts", get_writes_source, .{
        .kind = "get_writes",
        .place = "src/peek.ts:16:3",
    });
    // A render held to its handle's statuses, both ways, and to the `ok`
    // that a handle with no function answers.
    try project_tests.build_refused(shell, project, "src/look.ts", look_missing_source, .{
        .kind = "render_status_missing",
        .place = "src/look.ts:17:4",
    });
    try project_tests.build_refused(shell, project, "src/look.ts", look_missing_source, .{
        .kind = "render_status_unreturned",
        .place = "src/look.ts:20:22",
    });
    try project_tests.build_refused(shell, project, "src/look.ts", look_unreturned_source, .{
        .kind = "render_status_unreturned",
        .place = "src/look.ts:19:22",
    });

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/answer.ts", .data = answer_source });
    try dir.writeFile(.{ .sub_path = "src/leave.ts", .data = leave_source });
    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const saved = try dev.request(.POST, "/answer", answer_body("1", "{}"));
    try saved.expect_ok();
    try expect_refused(
        try dev.request(.POST, "/answer", answer_body("2", "{\"status\":\"lost\"}")),
        &.{
            "Nothing was changed.",
            "cause      status_unknown (application)&#10;applied    nothing",
            "[handle] .answer: returned the status ",
        },
    );
    try expect_refused(
        try dev.request(.POST, "/answer", answer_body("3", "{\"status\":null}")),
        &.{
            "cause      sidecar_failed (application)&#10;applied    nothing",
            "[handle] .answer: handle returned an object with no status",
        },
    );
    const left = try dev.request(.GET, "/leave", null);
    try expect_refused(left, &.{
        "cause      get_writes (application)&#10;applied    nothing",
        "[handle] .leave: a GET only reads",
    });

    // Only the first was saved.
    const items = try dev.request(.GET, "/", null);
    try items.expect_ok();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, items.body, "answered"));
}
