//! Project tests: a page one part of which follows the database.
//!
//! `examples/one-part`, the app the code of `docs/guide/update-one-part.md`
//! is from (`docs_check.zig` holds the two together), in a scaffolded
//! project: its own tests under `check`, then under `dev`, used in a real
//! browser by two people (`packages/client/test/one_part_page.js`,
//! `closing`). Then with the guide's code that makes a failed first call
//! again (`src/testdata/one_part_follow.js`), as a built server that is
//! stopped and started again while two pages are open (`follow`).

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("dte/testing/paths.zig");
const PortHeld = @import("dte/testing/port_held.zig").PortHeld;
const project_tests = @import("project_tests.zig");
const project_tests_check = @import("project_tests_check.zig");
const project_tests_types = @import("project_tests_types.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

const example = "examples/one-part";
const browser_run = "packages/client/test/one_part_page.js";
const follow_path = "src/testdata/one_part_follow.js";

test "guide: one part of a page follows the database" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    // The app's actions and table in place of the scaffold's.
    try dir.deleteTree("src");
    try shell.exec("cp -R {example}/. {project}", .{ .example = example, .project = project });

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try project_tests_check.check_expect(shell, project, 0, .{
        .stdout = "3 tests passed, 22 steps\n" ++
            "6400 random requests in 32 runs: nothing went wrong\n",
        .stderr = "working: installing what runs a page under `check` (jsdom, 23 MB, once)",
    });

    {
        var dev = try ProjectServer.start(shell, project);
        defer dev.stop();

        try shell.exec("node " ++ browser_run ++ " closing {base} {database}", .{
            .base = try shell.fmt("http://localhost:{d}", .{dev.port}),
            .database = try shell.fmt("{s}/site.db", .{project}),
        });
        try project_tests_types.check(shell, project);
    }
    try follow(shell, project, dir);
}

/// The guide's code that asks again, and a server that goes away and comes
/// back on the same port and data.
fn follow(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    const arena = shell.arena.allocator();
    const code = try std.fs.cwd().readFileAlloc(arena, follow_path, 4096);
    const page = "src/show_list.ts";
    const edit = project_tests.handler_edit;
    const opened = "onload=\"action.get_tasks(list, { opened_at })\"";
    try edit(shell, dir, page, opened, "onload=\"follow()\"");
    const finish = "async function finish(button) {\n";
    try edit(shell, dir, page, finish, try shell.fmt("{s}{s}", .{ code, finish }));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build", .{ .cli = project_tests.cli_exe });
        try dir.makeDir("built");
    }

    var held = try PortHeld.take();
    defer held.release();
    defer paths.shared_memory_remove(held.port);

    const base = try shell.fmt("http://localhost:{d}", .{held.port});
    const database = try shell.fmt("{s}/built/site.db", .{project});
    const pages_open = try shell.fmt("{s}/pages-open", .{project});
    const said = try shell.fmt("{s}/browser.log", .{project});

    var server = try ProjectServer.start_built(shell, project, held.port);
    defer server.stop();

    try server.wait_until_serving();

    var browser = std.process.Child.init(
        // Its words go to a file: this process's stdout is the test
        // runner's.
        &.{
            "sh",        "-c", "exec node \"$0\" follow \"$1\" \"$2\" \"$3\" >\"$4\" 2>&1",
            browser_run, base, database,
            pages_open,  said,
        },
        arena,
    );
    browser.env_map = &shell.env;
    browser.stdin_behavior = .Ignore;
    errdefer std.debug.print("{s}\n", .{
        std.fs.cwd().readFileAlloc(arena, said, 1 << 20) catch "the browser's run said nothing",
    });
    try browser.spawn();
    {
        errdefer _ = browser.kill() catch {};

        try pages_open_wait(pages_open);
        server.stop();
        server = try ProjectServer.start_built(shell, project, held.port);
        try std.fs.deleteFileAbsolute(pages_open);
    }
    // It ends by itself: each of its waits has an end.
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, try browser.wait());
}

/// Until the browser's run has written its file: two minutes, longer than
/// its own waits before it.
fn pages_open_wait(path: []const u8) !void {
    for (0..1200) |_| {
        if (std.fs.cwd().access(path, .{})) return else |_| {}
        std.time.sleep(100 * std.time.ns_per_ms);
    }
    return error.PagesNeverOpened;
}
