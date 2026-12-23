//! Project tests: the handlers' fingerprint, end to end (protocol 14).
//!
//! The sidecar `dev` runs states the fingerprint of the code it loaded
//! in its READY; the server copies it into each record of a CALL that
//! process answered; replay's process states its own, and replay says
//! what a different answer means. A handler that keeps state at the top
//! of its module, its code unchanged, is said to depend on something it
//! was not given; after the handler is edited under `dev`, an older
//! record is said to have been answered by code that changed since.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");
const failure_page = @import("framework/failure_page.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

test "scaffolded project: replay says whether the handlers are the ones that were recorded" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{
        .sub_path = "src/count_seen.ts",
        .data = project_tests.count_seen_source,
    });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // The counter twice: live, one process, so the second saw the first.
    const seen_first = try dev.request(.GET, "/seen", null);
    try std.testing.expect(std.mem.indexOf(u8, seen_first.body, "<p>seen=1</p>") != null);
    const seen_second = try dev.request(.GET, "/seen", null);
    try std.testing.expect(std.mem.indexOf(u8, seen_second.body, "<p>seen=2</p>") != null);

    const count_seen = try project_tests.registry_value(shell, project, "count_seen");
    const second = try project_tests.record_newest(shell, project, count_seen, .request, true);
    try std.testing.expect(second.handlers_fingerprint != 0);
    const fingerprint_short = try shell.fmt("{x:0>12}", .{
        @as(u48, @intCast(second.handlers_fingerprint >> 80)),
    });
    // The sidecar said it when it started, with what it cost.
    try std.testing.expect(std.mem.indexOf(
        u8,
        try dev.log_read(),
        try shell.fmt("[shm] handlers {s} (fingerprint in ", .{fingerprint_short}),
    ) != null);

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const second_hex = try shell.fmt("{x:0>32}", .{second.reference});
    // `failures` shows it in a record's full view.
    {
        const shown = try shell.exec_stdout("{cli} failures tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = second_hex,
        });
        try std.testing.expect(std.mem.indexOf(
            u8,
            shown,
            try shell.fmt("handlers          {s}\n", .{fingerprint_short}),
        ) != null);
    }
    // The same code, a different answer: the handler depends on what it
    // was not given. Beside the running server.
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = second_hex,
        });
        try project_tests.replay_expect(replay, 1, &.{
            try shell.fmt("handlers          {s} recorded, {s} now (the same)\n", .{
                fingerprint_short,
                fingerprint_short,
            }),
            "    recorded      <p>seen=2</p>\n",
            "    now           <p>seen=1</p>\n",
            "The handlers are the ones recorded: a handler depends on something it was not\n",
        }, &.{ "have changed since", "does not say which handlers" });
    }

    // The handler is edited: `dev` starts a sidecar process of the new
    // code, which states its own fingerprint.
    try project_tests.handler_edit(shell, dir, "src/count_seen.ts", "<p>seen=", "<p>count=");
    try dev.wait_until_log_count("[shm] polling started", 2);
    // Until the new process answers. Before the server has its READY a
    // request is answered with the failure page, no CALL sent and no
    // record made; the old process is gone, so the first answer of a
    // handler is the new one's first.
    try counted_wait(&dev);
    const edited = try project_tests.record_newest(shell, project, count_seen, .request, true);
    try std.testing.expect(edited.handlers_fingerprint != 0);
    try std.testing.expect(edited.handlers_fingerprint != second.handlers_fingerprint);
    dev.stop();

    // Another code, a different answer: the handlers changed. Replay
    // runs them as they are now, and does not refuse.
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = second_hex,
        });
        try project_tests.replay_expect(replay, 1, &.{
            try shell.fmt("handlers          {s} recorded, {x:0>12} now (changed)\n", .{
                fingerprint_short,
                @as(u48, @intCast(edited.handlers_fingerprint >> 80)),
            }),
            "    recorded      <p>seen=2</p>\n",
            "    now           <p>count=1</p>\n",
            "The handlers have changed since this was recorded: the difference may be the\n",
        }, &.{ "are the ones recorded", "does not say which handlers" });
    }
    // The record of the new code replays the same.
    {
        const replay = try shell.exec_raw("{cli} replay tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{edited.reference}),
        });
        try project_tests.replay_expect(replay, 0, &.{
            "now (the same)\n",
            "same: the answer is the recorded one, byte for byte (",
        }, &.{});
    }
    // Every record: the counter's two of the old code differ, with code
    // changed since; none differs with the code recorded.
    {
        const replay = try shell.exec_raw("{cli} replay --all tiger_web.db", .{ .cli = cli_exe });
        try project_tests.replay_expect(replay, 1, &.{
            " different (0 with the handlers recorded, 2 with handlers changed since); ",
            "  the handlers have changed since this was recorded\n",
            "2 differ with handlers changed since they were recorded",
        }, &.{ "differ with the handlers that were recorded", "unknown" });
    }
}

/// How long the edited handler's sidecar has to answer: `dev` restarts
/// it under `npx tsx`, seconds on a slow runner. Polled, never slept.
const counted_wait_ms = 120_000;
const counted_poll_ms = 100;

/// Until GET /seen is answered by a handler with `<p>count=1</p>`;
/// bounded, and its failure says what was waited for and how long.
fn counted_wait(dev: *const ProjectServer) !void {
    const expected = "<p>count=1</p>";
    var body_last: []const u8 = "";
    for (0..counted_wait_ms / counted_poll_ms) |_| {
        if (dev.request(.GET, "/seen", null)) |response| {
            body_last = response.body;
            if (failure_page.outcome_of(response.body) == null) {
                if (std.mem.indexOf(u8, response.body, expected) != null) return;
                // A handler answered, and not with the new code's first
                // count: waiting longer cannot change that.
                break;
            }
        } else |_| {}
        std.time.sleep(counted_poll_ms * std.time.ns_per_ms);
    }
    std.debug.print(
        "\nwaited up to {d} ms for GET /seen to answer \"{s}\" from the edited " ++
            "handler's new sidecar; the last answer was:\n{s}\n",
        .{ counted_wait_ms, expected, body_last },
    );
    return error.EditedHandlerNeverAnswered;
}
