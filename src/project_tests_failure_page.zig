//! Project tests: the failure page in development, end to end.
//!
//! `tiger-web dev` starts its server with `--failures-on-page`: a
//! request whose handler throws gets a failure page that shows the
//! failure's record under its message, what the handler threw with it,
//! and the commands that read and replay the record. The commands are
//! taken from the page as a developer copies them, their HTML read back
//! to text, and run by the shell as they stand: each finds the record
//! the page names, and replay fails again as it did.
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

const item_id = "0123456789abcdef0123456789abcdef";

test "scaffolded project: under dev a failure's page shows its record, and its commands run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"failure-page-item\"}",
    );
    try created.expect_ok();

    // The handle throws: the page says it failed, gives the reference,
    // and, under `dev`, the record.
    const thrown = try dev.request(
        .POST,
        "/stamp",
        "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"throw\"}",
    );
    try std.testing.expectEqual(std.http.Status.ok, thrown.status);
    const page = thrown.body;
    try std.testing.expectEqual(@as(?failure_page.Outcome, .failed), failure_page.outcome_of(page));
    const reference = failure_page.reference_of(page) orelse return error.TestUnexpectedResult;
    const hex = try shell.fmt("{x:0>32}", .{reference});
    for ([_][]const u8{
        "<section data-tiger-web-record ",
        "operation  .request_stamp&#10;stage      handle_pending&#10;" ++
            "cause      sidecar_failed (application)&#10;applied    nothing&#10;call took  ",
        // The SDK's text names where it threw after it.
        "&#10;error      [handle] .request_stamp: handle failed after its dispatch (at handle (",
    }) |part| try page_expect(page, part);

    const failures_command = try command_of(shell, page, "tiger-web failures ");
    const replay_command = try command_of(shell, page, "tiger-web replay ");
    try std.testing.expectEqualStrings(
        try shell.fmt("tiger-web failures tiger_web.db {s}", .{hex}),
        failures_command,
    );
    try std.testing.expectEqualStrings(
        try shell.fmt("tiger-web replay tiger_web.db {s}", .{hex}),
        replay_command,
    );

    // The commands as the page gives them, run by the shell from the
    // project's directory, with `tiger-web` the CLI under test.
    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    const path = shell.env.get("PATH") orelse "/usr/bin:/bin";
    try shell.env.put("PATH", try shell.fmt("{s}:{s}", .{
        std.fs.path.dirname(cli_exe).?,
        path,
    }));
    try shell.pushd(project);
    defer shell.popd();

    {
        const shown = try shell.exec_raw("sh -c {command}", .{ .command = failures_command });
        try project_tests.replay_expect(shown, 0, &.{
            try shell.fmt("reference         {s}\n", .{hex}),
            "failure text      [handle] .request_stamp: handle failed after its dispatch",
            "call took         ",
        }, &.{"call took         no call"});
    }
    {
        const replayed = try shell.exec_raw("sh -c {command}", .{ .command = replay_command });
        try project_tests.replay_expect(replayed, 0, &.{
            "failed at handle_pending: sidecar_failed (application)",
            "handle failed after its dispatch\n    at handle (",
            "same: it fails as it did when recorded, with the same text.",
        }, &.{});
    }
}

fn page_expect(page: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, page, part) == null) {
        std.debug.print("not on the page: {s}\npage: {s}\n", .{ part, page });
        return error.TestUnexpectedResult;
    }
}

/// The command the page gives that begins with `start`, read back from
/// its HTML to the text a developer copies.
fn command_of(shell: *Shell, page: []const u8, start: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, page, try shell.fmt(">{s}", .{start})) orelse {
        std.debug.print("no command {s}on the page: {s}\n", .{ start, page });
        return error.TestUnexpectedResult;
    };
    const begin = at + ">".len;
    const end = std.mem.indexOfPos(u8, page, begin, "</pre>") orelse
        return error.TestUnexpectedResult;
    return html_text(shell, page[begin..end]);
}

/// HTML's text: the entities the page writes, read back.
fn html_text(shell: *Shell, html: []const u8) ![]const u8 {
    const entities = [_]struct { entity: []const u8, byte: u8 }{
        .{ .entity = "&lt;", .byte = '<' },
        .{ .entity = "&gt;", .byte = '>' },
        .{ .entity = "&amp;", .byte = '&' },
        .{ .entity = "&quot;", .byte = '"' },
        .{ .entity = "&#39;", .byte = '\'' },
        .{ .entity = "&#10;", .byte = '\n' },
        .{ .entity = "&#13;", .byte = '\r' },
    };
    var text = std.ArrayList(u8).init(shell.arena.allocator());
    var index: usize = 0;
    outer: while (index < html.len) {
        if (html[index] == '&') {
            for (entities) |entity| {
                if (std.mem.startsWith(u8, html[index..], entity.entity)) {
                    try text.append(entity.byte);
                    index += entity.entity.len;
                    continue :outer;
                }
            }
            return error.TestUnexpectedResult;
        }
        try text.append(html[index]);
        index += 1;
    }
    return text.items;
}
