//! Project tests: `tiger-web dev` and a build that is refused.
//!
//! `dev` scans the project in its own process, with a server and a
//! sidecar it started running beside it. A build that is refused during
//! `dev` must leave all three as they were: the refusal is printed, the
//! server that is running goes on answering, and the next edit is built.
//! When `dev` ends, nothing it started is left.
//!
//! The scanner once ended the process where it refused
//! (`std.process.exit`), which ended `dev` without its `defer`s and left
//! the server and the sidecar with nobody to stop them. `zig build tidy`
//! now refuses such a call below a program's entry file; this is the
//! test of what a developer sees.
//!
//! Imported by `project_tests.zig`: it uses its helpers, and so is in
//! its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

/// Its render is not exported: the build refuses it.
const refused_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\
    \\// [route] .refused
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: "", data: {} };
    \\}
    \\
    \\// [prefetch] .refused
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .refused
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .refused
    \\function render(ctx: RenderContext, page: Page): void {
    \\  page.html("<p>refused</p>");
    \\}
    \\
;

/// How many processes run with their working directory in `directory`:
/// `dev`'s server, its sidecar and what the sidecar's command started.
fn processes_in(shell: *Shell, directory: []const u8) !u32 {
    var proc = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
    defer proc.close();

    var count: u32 = 0;
    var entries = proc.iterate();
    while (try entries.next()) |entry| {
        _ = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        // A process that ended while it was read, or another user's.
        const cwd = std.posix.readlink(
            try shell.fmt("/proc/{s}/cwd", .{entry.name}),
            &buffer,
        ) catch continue;
        if (!std.mem.startsWith(u8, cwd, directory)) continue;
        if (cwd.len > directory.len and cwd[directory.len] != '/') continue;
        count += 1;
    }
    return count;
}

test "scaffolded project: a build refused during dev leaves the server running, and no process" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    // As the kernel names it in /proc.
    const project_real = try std.fs.cwd().realpathAlloc(shell.arena.allocator(), project);

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    {
        var dev = try ProjectServer.start(shell, project);
        defer dev.stop();

        try dev.wait_until_serving();
        try dev.wait_until_body(.GET, "/", "No items yet");
        const dev_pid = dev.child.?.id;
        try std.testing.expect(try processes_in(shell, project_real) >= 3);

        // The build is refused: `dev` says so and goes on, and the
        // server it started still answers.
        try dir.writeFile(.{ .sub_path = "src/refused.ts", .data = refused_source });
        try dev.wait_until_log_count("build failed — still running the previous build", 1);
        try std.posix.kill(dev_pid, 0);
        try dev.wait_until_body(.GET, "/", "No items yet");
        const log_refused = try dev.log_read();
        const said = "error[function_not_exported]";
        try std.testing.expect(std.mem.indexOf(u8, log_refused, said) != null);
        try std.testing.expect(std.mem.indexOf(u8, log_refused, "src/refused.ts") != null);

        // The next edit is built: `dev` was not left half stopped.
        try dir.deleteFile("src/refused.ts");
        try project_tests.handler_edit(
            shell,
            dir,
            "src/list_items.ts",
            "No items yet",
            "Nothing here yet",
        );
        try dev.wait_until_body(.GET, "/", "Nothing here yet");
        try std.posix.kill(dev_pid, 0);
    }
    // `dev` has ended: what it started ends with it. The sidecar's own
    // processes end when the server's socket closes, a moment later.
    const left = for (0..100) |_| {
        const count = try processes_in(shell, project_real);
        if (count == 0) break count;
        std.time.sleep(100 * std.time.ns_per_ms);
    } else try processes_in(shell, project_real);
    try std.testing.expectEqual(@as(u32, 0), left);
}

const sheet_page_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "tigerweb-node";
    \\
    \\// [route] .show_sheet
    \\// match GET /sheet
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return { id: "0".repeat(32), data: {} };
    \\}
    \\
    \\// [prefetch] .show_sheet
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .show_sheet
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .show_sheet
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<html><head><link rel="stylesheet" href="/assets/site.css"></head>
    \\<body><p>Sheet.</p></body></html>`);
    \\}
    \\
;

/// The address the build gives `assets/site.css` of these bytes.
fn sheet_address(shell: *Shell, bytes: []const u8) ![]const u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    const digest = std.fmt.bytesToHex(hash[0..16].*, .lower);
    return shell.fmt("href=\"/assets/site.{s}.css\"", .{&digest});
}

test "scaffolded project: dev builds for a file renamed into assets/, made after it started" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();
    try dev.wait_until_body(.GET, "/", "No items yet");

    // `assets` is made after `dev` started, and its file arrives by a
    // rename, as an editor's save and `mv` do: nothing is written in
    // the directory, a name appears in it.
    const first = "body { margin: 0 }\n";
    const second = "body { margin: 1px }\n";
    try dir.makeDir("assets");
    try dir.writeFile(.{ .sub_path = "site.next", .data = first });
    try dir.rename("site.next", "assets/site.css");
    try dir.writeFile(.{ .sub_path = "src/sheet.ts", .data = sheet_page_source });
    try dev.wait_until_body(.GET, "/sheet", try sheet_address(shell, first));

    // Another renamed over it: the one event is the rename.
    try dir.writeFile(.{ .sub_path = "site.next", .data = second });
    try dir.rename("site.next", "assets/site.css");
    try dev.wait_until_body(.GET, "/sheet", try sheet_address(shell, second));

    // Renamed away: the page names a file that is not there, the build
    // says so, and the server of the build before goes on.
    try dir.rename("assets/site.css", "site.gone");
    try dev.wait_until_log_count("build failed — still running the previous build", 1);
    const log_text = try dev.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "error[asset_not_found]") != null);
    try dev.wait_until_body(.GET, "/sheet", try sheet_address(shell, second));
}
