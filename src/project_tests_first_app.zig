//! Project tests: a developer's first hour.
//!
//! What `tiger-web new` writes, untouched, under `dev`; then the app
//! `docs/guide/your-first-app.md` makes of it (`examples/first-app`, the
//! files the guide's code is taken from: `docs_check.zig` holds the two
//! together), on the same database, each used in a real browser
//! (`packages/client/test/first_app_page.js`).
//!
//! And what `dev` says of readiness: it says it is running, or that a
//! saved file was reloaded, only when a page can be served, so the first
//! request after either is a page; and it says when the handlers failed
//! to start, and when they are slow.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const project_tests_types = @import("project_tests_types.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

const example = "examples/first-app";
/// The files of the guide's app: every one is copied over the
/// scaffold's.
const example_files = [_][]const u8{
    "schema.sql",
    "migrations/0002_add_votes.sql",
    "migrations/0003_add_items_by_age.sql",
    "src/list_items.ts",
    "src/create_item.ts",
    "src/add_vote.ts",
    "src/browse_items.ts",
};

/// What `dev` prints when the handlers' process ended before it was
/// ready, and when it is not ready in `handlers_slow_s` (cli.zig).
const said_failed = "your handlers did not start";
const said_slow = "your handlers are not ready after 10 s";

test "scaffolded project: the starter's page, then the guide's app, in a browser" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    {
        var dev = try ProjectServer.start(shell, project);
        defer dev.stop();

        // `start` returns when `dev` has said it is running: the first
        // request is a page.
        const first = try dev.request(.GET, "/", null);
        try first.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, first.body, "No items yet.") != null);
        try browse(shell, dev.port, "starter");
        try project_tests_types.check(shell, project);
        try project_tests_types.mistake_check(shell, project);
    }

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    var app = try std.fs.cwd().openDir(example, .{});
    defer app.close();

    for (example_files) |path| try app.copyFile(path, dir, path, .{});
    // The guide leaves the form's action as the scaffold wrote it, and the
    // first migration, which a migration that was applied has to be.
    const arena = shell.arena.allocator();
    for ([_][2][]const u8{
        .{ "src/create_item.ts", "src/create_item.ts" },
        .{ "schema.sql", "migrations/0001_initial.sql" },
    }) |pair| try std.testing.expectEqualStrings(
        try std.fs.cwd().readFileAlloc(
            arena,
            try shell.fmt("templates/ts/{s}", .{pair[0]}),
            64 * 1024,
        ),
        try app.readFileAlloc(arena, pair[1], 64 * 1024),
    );

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    // The database the scaffold made is brought to the guide's schema.
    try dev.wait_until_log_count("tiger_web.db: applying migration 2 (0002_add_votes.sql)", 1);
    try dev.wait_until_log_count("tiger_web.db: migration 3 applied in ", 1);
    try browse(shell, dev.port, "first-app");
    try project_tests_types.check(shell, project);
}

fn browse(shell: *Shell, port: u16, page: []const u8) !void {
    try shell.exec("node packages/client/test/first_app_page.js {page} {base}", .{
        .page = page,
        .base = try shell.fmt("http://localhost:{d}", .{port}),
    });
}

test "scaffolded project: dev says it serves only when it does, and when it does not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const path = "src/list_items.ts";
    const source = try dir.readFileAlloc(shell.arena.allocator(), path, 64 * 1024);

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    // A saved handler: said once the new process serves it.
    try dir.writeFile(.{ .sub_path = path, .data = try edited(shell, source, "") });
    try dev.wait_until_log_count("sidecar restarted", 1);
    const reloaded = try dev.request(.GET, "/", null);
    try reloaded.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, reloaded.body, "Nothing here yet.") != null);

    // Handlers that do not load: said, and not said to be restarted,
    // until a fix is saved.
    try dir.writeFile(.{
        .sub_path = path,
        .data = try edited(shell, source, "throw new Error(\"not today\");\n"),
    });
    try dev.wait_until_log_count(said_failed, 1);
    const failed = try dev.request(.GET, "/", null);
    try failed.expect_failure(.nothing_applied);
    try dir.writeFile(.{ .sub_path = path, .data = source });
    try dev.wait_until_log_count("sidecar restarted", 2);
    const fixed = try dev.request(.GET, "/", null);
    try fixed.expect_ok();

    // Handlers that load late: said once they are late, and again when
    // they serve.
    try dir.writeFile(.{
        .sub_path = path,
        .data = try edited(shell, source, "await new Promise((r) => setTimeout(r, 12_000));\n"),
    });
    try dev.wait_until_log_count(said_slow, 1);
    try dev.wait_until_log_count("sidecar restarted", 3);
    const late = try dev.request(.GET, "/", null);
    try late.expect_ok();

    // Each was said once.
    const log = try dev.log_read();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, said_failed));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, said_slow));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "running on"));
}

/// The page's source with other words in it, and `last` after it.
fn edited(shell: *Shell, source: []const u8, last: []const u8) ![]const u8 {
    const arena = shell.arena.allocator();
    const words = try std.mem.replaceOwned(u8, arena, source, "No items yet.", "Nothing here yet.");
    try std.testing.expect(!std.mem.eql(u8, words, source));
    return shell.fmt("{s}{s}", .{ words, last });
}
