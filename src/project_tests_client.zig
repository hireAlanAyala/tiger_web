//! Project tests: a page that writes the client's syntax, end to end.
//!
//! `dev` builds the project, copies the handlers to `tigerweb/run/` with
//! their pages rewritten, and runs the copy: the page the server sends
//! has the build's markers where the developer wrote a handler and a
//! `{{ }}`, and the engine's script after `<head>`; the developer's file
//! is left as written. Replay runs the same copy (the generated module
//! imports it), so a recorded call replays the same. An edit under `dev`
//! is rewritten again.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

const counter_source =
    \\import type { RouteRequest, RouteResult, HandleContext, RenderContext } from "tigerweb-node";
    \\
    \\// [route] .show_counter
    \\// match GET /counter
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return { id: "0".repeat(32), data: {} };
    \\}
    \\
    \\// [prefetch] .show_counter
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .show_counter
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .show_counter
    \\export function render(_ctx: RenderContext): string {
    \\  return `<html><head><title>Counter</title></head><body>
    \\<script type="kissly">sig count = 0;
    \\function more() { count++; }</script>
    \\<button onclick="more()">Clicked {{count}} times</button>
    \\</body></html>`;
    \\}
    \\
;

test "scaffolded project: a page of the client's runs from the rewritten copy, and replays" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/counter.ts", .data = counter_source });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const page = try dev.request(.GET, "/counter", null);
    const holds = [_][]const u8{
        "<head><script src=/kissly-",
        "<button data-k-h-click=\"0\">Clicked <!--k:0-->0<!--/k--> times</button>",
        // The signals script is the table's; the page keeps its place.
        "<script type=application/json data-k-s=0>[",
    };
    for (holds) |text| {
        try std.testing.expect(std.mem.indexOf(u8, page.body, text) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, page.body, "onclick=") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "{{") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.body, "sig count") == null);

    // The developer's file is as written; the copy runs.
    const source = try dir.readFileAlloc(shell.arena.allocator(), "src/counter.ts", 1 << 20);
    try std.testing.expectEqualStrings(counter_source, source);
    const copy = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/run/src/counter.ts",
        1 << 20,
    );
    try std.testing.expectEqual(
        std.mem.count(u8, counter_source, "\n"),
        std.mem.count(u8, copy, "\n"),
    );
    const generated = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/handlers.generated.ts",
        1 << 20,
    );
    try std.testing.expect(std.mem.indexOf(u8, generated, "\"./run/src/counter.ts\"") != null);
    const client = try dir.readFileAlloc(
        shell.arena.allocator(),
        "tigerweb/project.generated.js",
        1 << 20,
    );
    try std.testing.expect(std.mem.indexOf(u8, client, "export const development = true") != null);
    try std.testing.expect(std.mem.indexOf(u8, client, "$kf.more()") != null);

    const show_counter = try project_tests.registry_value(shell, project, "show_counter");
    const recorded = try project_tests.record_newest(shell, project, show_counter, .request, true);

    // An edit is rewritten again.
    try project_tests.handler_edit(shell, dir, "src/counter.ts", "Clicked ", "Pressed ");
    try dev.wait_until_log_count("[shm] polling started", 2);
    std.time.sleep(project_tests.sidecar_settle_ms * std.time.ns_per_ms);
    const edited = try dev.request(.GET, "/counter", null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        edited.body,
        "<button data-k-h-click=\"0\">Pressed <!--k:0-->0<!--/k--> times</button>",
    ) != null);
    const edited_record = try project_tests.record_newest(
        shell,
        project,
        show_counter,
        .request,
        true,
    );
    dev.stop();

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // Replay runs the copy: the record of the page as it is now replays
    // the same, and the one before the edit shows the edit.
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{edited_record.reference}),
        });
        try project_tests.replay_expect(replay, 0, &.{
            "same: the answer is the recorded one, byte for byte (",
        }, &.{});
    }
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{recorded.reference}),
        });
        try project_tests.replay_expect(replay, 1, &.{"(changed)\n"}, &.{});
    }
}
