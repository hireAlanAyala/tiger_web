//! Project tests: a failed `assert`, end to end, and the time zone.
//!
//! Under `tiger-web dev`, with the real sidecar and worker processes. An
//! assertion has no message, so what a developer is shown must name its
//! file and line: on the page, in the server's log and in the failure
//! record, though the handler caught it and went on; the same for a
//! worker's, whose failure action runs. Each stops the development
//! server (class `assertion`, piece 9.5), and `dev` starts it again at
//! the next save. Replay fails as it did. The server is started with
//! `TZ` set to a zone that is not UTC, as is replay, and a handler's and
//! a worker's dates are UTC's all the same.
//!
//! In a file of its own, imported by `project_tests.zig` (its head).

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const failure_page = @import("framework/failure_page.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

const item_id = "0123456789abcdef0123456789abcdef";

/// The handle's assertion is on line 17, the worker's on line 38.
const weigh_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\import type { HandleContext, WriteDb, WorkerContext } from "tigerweb-node";
    \\import { action, assert, worker } from "tigerweb-node";
    \\// [route] .weigh
    \\// match POST /weigh/:id
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: req.params.id, data: { grams: JSON.parse(req.body).grams } };
    \\}
    \\
    \\// [prefetch] .weigh
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .weigh
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, 'weighed')", ctx.id);
    \\  try {
    \\    assert(ctx.data.grams > 0);
    \\  } catch {
    \\    // Swallowed: the request fails all the same.
    \\  }
    \\  worker.weigh_again(ctx.id, { grams: ctx.data.grams });
    \\  return "ok";
    \\}
    \\
    \\// [render] .weigh
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  const noon = new Date(2020, 0, 1, 12);
    \\  page.html(`<p>${noon.toISOString()} ${noon.getTimezoneOffset()}</p>`);
    \\}
    \\
    \\// [worker] .weigh_again
    \\// timeout 30s
    \\// failed .weigh_failed
    \\export async function weigh_again(ctx: WorkerContext) {
    \\  await Promise.resolve();
    \\  console.log(`weighed at ${new Date(2020, 0, 1, 12).toISOString()}`);
    \\  try {
    \\    assert(ctx.data.grams < 100);
    \\  } catch {
    \\    // Swallowed: the run fails all the same.
    \\  }
    \\  action.weigh_done(ctx.id, {});
    \\}
    \\
    \\// [prefetch] .weigh_done
    \\export function prefetch_done() { return {}; }
    \\
    \\// [handle] .weigh_done
    \\export function handle_done(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("UPDATE items SET name = 'weighed:done' WHERE id = ?1", ctx.id).expectRows(1);
    \\  return "ok";
    \\}
    \\
    \\// [prefetch] .weigh_failed
    \\export function prefetch_failed() { return {}; }
    \\
    \\// [handle] .weigh_failed
    \\export function handle_failed(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("UPDATE items SET name = 'weighed:' || ?2 WHERE id = ?1",
    \\    ctx.id, ctx.data.ended).expectRows(1);
    \\  return "ok";
    \\}
    \\
;
const handle_place = "src/weigh.ts:17:";
const worker_place = "src/weigh.ts:38:";

test "scaffolded project: a failed assertion names its line, caught or not, and runs are in UTC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    {
        var dir = try std.fs.openDirAbsolute(project, .{});
        defer dir.close();

        try dir.writeFile(.{ .sub_path = "src/weigh.ts", .data = weigh_source });
    }
    // Fourteen hours ahead of UTC: its noon is another day there.
    try shell.env.put("TZ", "Pacific/Kiritimati");
    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // Fails: the page, the log and the record name the line, and
    // nothing the handle wrote is saved.
    const failed = try dev.request(.POST, "/weigh/" ++ item_id, "{\"grams\":0}");
    try failed.expect_failure(.failed);
    try contains(failed.body, "error      [handle] .weigh: assertion failed (at handle (");
    try contains(failed.body, handle_place);
    const reference = failure_page.reference_of(failed.body) orelse
        return error.TestUnexpectedResult;
    // The server stops at it, and `dev` says where it is.
    try dev.wait_until_log_count(stopped_said, 1);
    const log_failed = try dev.log_read();
    try contains(log_failed, "[handle] .weigh: assertion failed (at handle (");
    try contains(log_failed, handle_place);
    try contains(log_failed, "[server]  assertion failed: [handle] .weigh: assertion failed (at ");
    // A save starts it again.
    try save(project);
    try dev.wait_until_serving();
    const items = try dev.request(.GET, "/", null);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, items.body, "weighed"));

    // Passes, in UTC. Its worker's assertion holds too, and the action it
    // named runs.
    const passed = try dev.request(.POST, "/weigh/" ++ item_id, "{\"grams\":5}");
    try passed.expect_ok();
    try contains(passed.body, "<p>2020-01-01T12:00:00.000Z 0</p>");
    try dev.wait_until_body(.GET, "/", "weighed:done");
    try contains(try dev.log_read(), "weighed at 2020-01-01T12:00:00.000Z");

    // The worker's fails, and stops the server too. Started again at a
    // save, its failure action runs, not the one it named after catching
    // it.
    const heavy = "0123456789abcdef0123456789abcde0";
    const dispatched = try dev.request(.POST, "/weigh/" ++ heavy, "{\"grams\":500}");
    try dispatched.expect_ok();
    try dev.wait_until_log_count(stopped_said, 2);
    try contains(try dev.log_read(), "an assertion failed: assertion failed (at weigh_again (");
    try contains(try dev.log_read(), worker_place);
    try save(project);
    try dev.wait_until_body(.GET, "/", "weighed:threw");
    dev.stop();

    // The records on the disk, and replay in the same zone.
    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const run = try project_tests.record_newest(shell, project, null, .worker_run, false);
    for ([_]struct { u128, []const u8 }{
        .{ reference, handle_place },
        .{ run.reference, worker_place },
    }) |case| {
        const shown = try shell.exec_raw("{cli} failures tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{case[0]}),
        });
        try project_tests.replay_expect(shown, 0, &.{ "assertion failed (at ", case[1] }, &.{});
    }
    const replayed = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
        .cli = cli_exe,
        .reference = try shell.fmt("{x:0>32}", .{reference}),
    });
    try project_tests.replay_expect(replayed, 0, &.{
        "assertion failed\n    at handle (",
        handle_place,
        "same: it fails as it did when recorded, with the same text.",
    }, &.{});
    // Every call of the session, the page that shows a date among them.
    const all = try shell.exec_raw("{cli} replay --all tiger_web.db", .{ .cli = cli_exe });
    try project_tests.replay_expect(all, 0, &.{" same, 0 different;"}, &.{});
}

/// What `dev` says when its server stopped at an assertion.
const stopped_said = "stopped at an assertion. Waiting for the next save";

/// A save of the handlers' file, its bytes the same: `dev` starts the
/// server again, and the lines the records name stay where they are.
fn save(project: []const u8) !void {
    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/weigh.ts", .data = weigh_source });
}

fn contains(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("not found: {s}\nin: {s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}
