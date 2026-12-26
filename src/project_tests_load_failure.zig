//! Project tests: a handler file that does not load.
//!
//! The build catches most of what stops a file from loading. What it does
//! not (a name declared twice, a package that is not installed, code
//! outside the functions that throws) stops the process that runs the
//! handlers, which is started again at longer and longer waits. A
//! developer sees why, with their own file and line, once: under `dev`
//! and in the log of a server started as in production, however many
//! processes and starts fail for it; and sees it when it changes.
//!
//! The words for each kind are the SDK's, tested whole there
//! (`packages/ts/test/load_failure_test.ts`); when a failure is said, the
//! supervisor's (`failure_say`, supervisor.zig).
//!
//! Imported by `project_tests.zig`: it uses its helpers, and so is in
//! its binary.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;

const handler = "src/list_items.ts";
const said_failed = "your handlers did not start";

/// Each start writes a byte in `starts.txt`, and throws what
/// `reason.txt` says: neither is in `src/`, so writing them saves no
/// handler.
const thrower =
    \\import { appendFileSync, readFileSync } from "node:fs";
    \\appendFileSync("starts.txt", ".");
    \\throw new Error(readFileSync("reason.txt", "utf8"));
    \\
;

const Kind = struct { last: []const u8, said: []const u8 };

/// A handler's last lines, and what is said of the file: its first line
/// and its place, whose line is `{d}`.
const kinds = [_]Kind{
    .{
        .last = "const twice = 1;\nconst twice = 2;\n",
        .said = "error: a handler file is not valid JavaScript: The symbol \"twice\" has " ++
            "already been declared\n",
    },
    .{
        .last = "import \"not-installed\";\n",
        .said = "error: a handler file imports a package that is not installed: not-installed\n",
    },
};

test "scaffolded project: handlers that do not load are said once, with their file and line" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();
    // A project with a worker: three processes load the handlers.
    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const source = try dir.readFileAlloc(arena, handler, 64 * 1024);
    try std.testing.expect(std.mem.endsWith(u8, source, "\n"));
    const lines = std.mem.count(u8, source, "\n");

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    for (kinds, 1..) |kind, count| {
        const broken = try shell.fmt("{s}{s}", .{ source, kind.last });
        try dir.writeFile(.{ .sub_path = handler, .data = broken });
        try dev.wait_until_log_count(said_failed, @intCast(count));
        // Its last line is the one that is wrong.
        const line = std.mem.count(u8, broken, "\n");
        try std.testing.expect(line > lines);
        const log = try dev.log_read();
        try said_once(log, kind.said);
        try said_once(log, try shell.fmt("--> {s}:{d}:", .{ handler, line }));
        // Loading again before the next: a start between a build and the
        // restart that follows it would say the next one early, and the
        // restart asks for it again.
        try dir.writeFile(.{ .sub_path = handler, .data = source });
        try dev.wait_until_log_count("processes restarted", @intCast(count));
    }

    // A throw, through many starts; then another reason, with nothing
    // saved: the next start says it, and once too.
    try reason_write(dir, "DATABASE_KEY is not set");
    try dir.writeFile(.{
        .sub_path = handler,
        .data = try shell.fmt("{s}{s}", .{ source, thrower }),
    });
    try dev.wait_until_log_count(said_failed, kinds.len + 1);
    try starts_wait(dir, 18);
    const first = "error: a handler file threw as it loaded: Error: DATABASE_KEY is not set\n";
    const place = try shell.fmt("--> {s}:{d}:7\n", .{ handler, lines + 3 });
    try said_once(try dev.log_read(), first);
    try said_once(try dev.log_read(), place);

    try reason_write(dir, "SMTP_HOST is not set");
    const second = "error: a handler file threw as it loaded: Error: SMTP_HOST is not set\n";
    try dev.wait_until_log_count(second, 1);
    const log = try dev.log_read();
    try said_once(log, first);
    for (kinds) |kind| try said_once(log, kind.said);
    // What the supervisor says of each: with the reason, never without.
    try std.testing.expectEqual(kinds.len + 2, std.mem.count(u8, log, "did not start, for the"));
    try std.testing.expectEqual(0, std.mem.count(u8, log, "exited before it paired"));

    // The same handlers in a server started as in production.
    dev.stop();
    try server_check(shell, dir, project, second, place);

    // A fix is taken as before.
    try dir.writeFile(.{ .sub_path = handler, .data = source });
    var fixed = try ProjectServer.start(shell, project);
    defer fixed.stop();

    try fixed.wait_until_serving();
}

/// The server alone, with the sidecar's command after `--` and its log
/// as it is without `dev` (which asks for warnings only): the reason
/// once, in a log that has a line for each start; and the files the
/// processes leave it in gone with it.
fn server_check(
    shell: *Shell,
    dir: std.fs.Dir,
    project: []const u8,
    said: []const u8,
    place: []const u8,
) !void {
    const arena = shell.arena.allocator();
    var child = std.process.Child.init(&.{
        "sh",
        "-c",
        "exec tigerweb/dev/bin/tiger-web start --port=0 --db=server.db --sidecar=\"$0\" -- " ++
            "sh -c 'exec node --import tsx " ++
            "node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts \"$SHM\" \"$SOCK\"' " ++
            ">server.out 2>server.log",
        "server.sock",
    }, arena);
    child.cwd = project;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try dir.deleteFile("starts.txt");
    try child.spawn();
    {
        errdefer _ = child.kill() catch {};

        try starts_wait(dir, 18);
    }
    // SIGTERM, and the wait: the server's own stop.
    _ = try child.kill();

    const log = try dir.readFileAlloc(arena, "server.log", 1024 * 1024);
    errdefer std.debug.print("\n--- server.log ---\n{s}\n", .{log});

    try said_once(log, said);
    try said_once(log, place);
    try std.testing.expect(std.mem.count(u8, log, "spawned sidecar") >= 18);
    // Nothing of a process's own, printed for each start.
    const out = try dir.readFileAlloc(arena, "server.out", 1024);
    try std.testing.expectEqual(1, std.mem.count(u8, out, "\n"));

    var files = try std.fs.openDirAbsolute(project, .{ .iterate = true });
    defer files.close();

    var entries = files.iterate();
    while (try entries.next()) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "server.sock.start-"));
    }
}

/// What the next start throws, in one step: written beside, then renamed
/// over the last. Written in place, a start that read it between its
/// truncation and its bytes would throw an empty message, another reason,
/// said as one (`Supervisor.failure_say`): every start reads one reason
/// or the other, as when a variable is set between two starts.
fn reason_write(dir: std.fs.Dir, reason: []const u8) !void {
    assert(reason.len > 0);
    try dir.writeFile(.{ .sub_path = "reason.txt.next", .data = reason });
    try dir.rename("reason.txt.next", "reason.txt");
}

/// Wait until the handlers were started `count` times.
fn starts_wait(dir: std.fs.Dir, count: u64) !void {
    for (0..600) |_| {
        const stat = dir.statFile("starts.txt") catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |found| if (found.size >= count) return;
        std.time.sleep(100 * std.time.ns_per_ms);
    }
    return error.HandlersNeverStartedAgain;
}

fn said_once(log: []const u8, text: []const u8) !void {
    const count = std.mem.count(u8, log, text);
    if (count == 1) return;
    std.debug.print("\nsaid {d} times, not once: \"{s}\"\n--- log ---\n{s}\n", .{
        count,
        text,
        log,
    });
    return error.NotSaidOnce;
}
