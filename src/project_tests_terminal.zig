//! Project tests: `kissly` at a terminal, a real one of the system's
//! (`/dev/ptmx`), with the processes that `terminal.zig` makes.
//!
//! What only they show: that what a person sees is what a pipe is given, and
//! colours; that the exit code comes through; and that a signal sent to the
//! command reaches it, and leaves nothing running. What is drawn when, and
//! what each line looks like, are `terminal.zig`'s and `terminal_paint.zig`'s
//! own tests, which need no process.
//!
//! Imported by `project_tests.zig`: it uses its helpers, and so is in
//! its binary.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const linux = std.os.linux;
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");
const paint = @import("terminal_paint.zig");

const cli_exe = project_tests.cli_exe;

/// What a command says at a terminal, and how it ended.
const Shown = struct { text: []const u8, status: u32 };

const Terminal = struct {
    shell: *Shell,
    /// The side a terminal's program has: what is shown, and the keys.
    master: std.fs.File,
    command: posix.pid_t,
    text: std.ArrayListUnmanaged(u8) = .empty,

    /// A command longer than this hangs.
    const wait_max_ms = 300 * std.time.ms_per_s;

    fn start(shell: *Shell, arguments: []const []const u8) !Terminal {
        const arena = shell.arena.allocator();
        const master = try std.fs.openFileAbsolute("/dev/ptmx", .{ .mode = .read_write });
        errdefer master.close();

        var locked: c_int = 0;
        var number: c_uint = 0;
        try control(master.handle, linux.T.IOCSPTLCK, @intFromPtr(&locked));
        try control(master.handle, linux.T.IOCGPTN, @intFromPtr(&number));
        // So wide that no line is broken: what is compared is the text.
        const size: posix.winsize = .{ .row = 40, .col = 250, .xpixel = 0, .ypixel = 0 };
        try control(master.handle, linux.T.IOCSWINSZ, @intFromPtr(&size));

        const path = try std.fmt.allocPrintZ(arena, "/dev/pts/{d}", .{number});
        const argv = try arena.allocSentinel(?[*:0]const u8, arguments.len + 1, null);
        argv[0] = try arena.dupeZ(u8, cli_exe);
        for (argv[1..], arguments) |*target, argument| target.* = try arena.dupeZ(u8, argument);
        const environment = try std.process.createEnvironFromMap(arena, &shell.env, .{});
        const folder = try shell.cwd.realpathAlloc(arena, ".");

        const command = try posix.fork();
        if (command == 0) {
            command_become(path, folder, argv, @ptrCast(environment.ptr)) catch {};
            posix.exit(127);
        }
        return .{ .shell = shell, .master = master, .command = command };
    }

    /// As a shell's: the terminal is its own, and what it starts is in front.
    fn command_become(
        path: [:0]const u8,
        folder: []const u8,
        argv: [:null]?[*:0]const u8,
        environment: [*:null]?[*:0]const u8,
    ) !void {
        _ = linux.setsid();
        const own = try posix.openZ(path, .{ .ACCMODE = .RDWR }, 0);
        try control(own, linux.T.IOCSCTTY, 0);
        for ([_]posix.fd_t{ 0, 1, 2 }) |descriptor| try posix.dup2(own, descriptor);
        try posix.chdir(folder);
        return posix.execveZ(argv[0].?, argv.ptr, environment);
    }

    fn control(descriptor: posix.fd_t, request: u32, argument: usize) !void {
        const result = linux.ioctl(descriptor, request, argument);
        if (posix.errno(result) != .SUCCESS) return error.TerminalControl;
    }

    /// Read until `text` is shown, or to the command's end when it is null.
    fn wait(terminal: *Terminal, text: ?[]const u8) !void {
        const arena = terminal.shell.arena.allocator();
        var timer = try std.time.Timer.start();
        while (timer.read() < wait_max_ms * std.time.ns_per_ms) {
            if (text) |wanted| {
                if (std.mem.indexOf(u8, terminal.text.items, wanted) != null) return;
            }
            var polled = [_]posix.pollfd{.{
                .fd = terminal.master.handle,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            if (try posix.poll(&polled, 1000) == 0) continue;
            var buffer: [4096]u8 = undefined;
            // The last program at it has ended.
            const size = terminal.master.read(&buffer) catch |err| switch (err) {
                error.InputOutput => 0,
                else => return err,
            };
            if (size > 0) {
                try terminal.text.appendSlice(arena, buffer[0..size]);
                continue;
            }
            if (text == null) return;
            std.debug.print("it ended, and showed:\n{s}\n", .{terminal.text.items});
            return error.CommandEnded;
        }
        posix.kill(-terminal.command, posix.SIG.KILL) catch {};
        std.debug.print("it did not end, and showed:\n{s}\n", .{terminal.text.items});
        return error.CommandHangs;
    }

    fn end(terminal: *Terminal) !Shown {
        try terminal.wait(null);
        terminal.master.close();
        const status = posix.waitpid(terminal.command, 0).status;
        return .{ .text = terminal.text.items, .status = status };
    }
};

fn run(shell: *Shell, arguments: []const []const u8) !Shown {
    var terminal = try Terminal.start(shell, arguments);
    return terminal.end();
}

/// A terminal that shows colours and every character.
fn environment_set(shell: *Shell) !void {
    try shell.env.put("TERM", "xterm-256color");
    try shell.env.put("LC_ALL", "C.UTF-8");
    shell.env.remove("NO_COLOR");
}

/// What is shown without its colours and marks, as a pipe ends its lines.
fn plain(arena: std.mem.Allocator, shown: []const u8) ![]const u8 {
    const text = try std.mem.replaceOwned(u8, arena, shown, "\r\n", "\n");
    const uncoloured = paint.plain(try arena.alloc(u8, text.len), text);
    var lines: std.ArrayListUnmanaged(u8) = .empty;
    var rest = std.mem.splitScalar(u8, uncoloured, '\n');
    while (rest.next()) |line| {
        const style: paint.Style = .{ .colored = false, .unicode = true };
        const mark = for ([_]paint.Mark{ .done, .failed }) |mark| {
            if (std.mem.startsWith(u8, line, mark.text(style))) break mark.text(style).len;
        } else 0;
        try lines.appendSlice(arena, line[mark..]);
        if (rest.index != null) try lines.append(arena, '\n');
    }
    return lines.items;
}

const hint = "K.I.S.S. Keep it super simple.";

test "terminal: a new project is shown as a pipe is told it, with colours and a hint" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();
    try environment_set(shell);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try shell.pushd_dir(tmp.dir);
    defer shell.popd();

    const piped = try shell.exec_raw("{cli} new --ts piped", .{ .cli = cli_exe });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, piped.term);
    try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, piped.stdout, '\x1b'));
    try std.testing.expectEqual(null, std.mem.indexOf(u8, piped.stdout, hint));
    try std.testing.expectEqualStrings("", piped.stderr);

    const shown = try run(shell, &.{ "new", "--ts", "shown" });
    try std.testing.expectEqual(0, shown.status);
    try std.testing.expect(std.mem.indexOf(u8, shown.text, "\x1b[32m✓ \x1b[0mCreated ") != null);
    // The same words in the same order, and under them the hint.
    const expected = try std.mem.concat(arena, u8, &.{
        try std.mem.replaceOwned(
            u8,
            arena,
            try std.mem.replaceOwned(u8, arena, piped.stdout, "  Created", "Created"),
            "piped",
            "shown",
        ),
        "  " ++ hint ++ "\n\n",
    });
    try std.testing.expectEqualStrings(expected, try plain(arena, shown.text));

    // Somebody who wants no colours has none, and one that takes lines only
    // is a pipe.
    try shell.env.put("NO_COLOR", "1");
    const uncoloured = try run(shell, &.{ "new", "--ts", "uncoloured" });
    try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, uncoloured.text, '\x1b'));
    try std.testing.expect(std.mem.indexOf(u8, uncoloured.text, "✓ Created uncoloured/") != null);
    try shell.env.put("TERM", "dumb");
    const dumb = try run(shell, &.{ "new", "--ts", "dumb" });
    try std.testing.expect(std.mem.indexOf(u8, dumb.text, "\n  Created dumb/\r\n") != null);
    try std.testing.expectEqual(null, std.mem.indexOf(u8, dumb.text, hint));
}

test "terminal: what is refused is shown whole, with its exit code" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();
    try environment_set(shell);
    for ([_][]const []const u8{
        &.{"chek"},
        &.{ "check", "tests/a.txt" },
        &.{ "repl", "empty" },
        &.{},
    }) |arguments| {
        const piped = try shell.exec_raw("{cli} {arguments}", .{
            .cli = cli_exe,
            .arguments = arguments,
        });
        // Whose standard input is a terminal is told so.
        if (arguments.len == 2 and std.mem.eql(u8, arguments[0], "repl")) {
            const shown = try run(shell, arguments);
            try std.testing.expectEqual(2, posix.W.EXITSTATUS(shown.status));
            const refused = "error[repl_terminal]";
            try std.testing.expect(std.mem.indexOf(u8, shown.text, refused) != null);
            continue;
        }
        const shown = try run(shell, arguments);
        try std.testing.expect(posix.W.IFEXITED(shown.status));
        try std.testing.expectEqual(piped.term.Exited, posix.W.EXITSTATUS(shown.status));
        try std.testing.expectEqual(1, piped.term.Exited);
        try std.testing.expectEqualStrings(piped.stderr, try plain(arena, shown.text));
        try std.testing.expect(std.mem.indexOfScalar(u8, shown.text, '\x1b') != null);
    }
}

test "scaffolded project: dev at a terminal, until it is told to stop" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try environment_set(shell);
    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    var terminal = try Terminal.start(shell, &.{"dev"});
    try terminal.wait("watching src/");
    // No message about a step is shown as one, and nothing of the compiler's.
    try std.testing.expectEqual(null, std.mem.indexOfScalar(u8, terminal.text.items, 0x1e));
    try std.testing.expectEqual(null, std.mem.indexOf(u8, terminal.text.items, "LLVM"));

    const path = "src/list_items.ts";
    const source = try shell.cwd.readFileAlloc(shell.arena.allocator(), path, 1 << 20);
    try shell.cwd.writeFile(.{
        .sub_path = path,
        .data = try std.mem.concat(shell.arena.allocator(), u8, &.{ source, "\n// saved\n" }),
    });
    try terminal.wait("✓ \x1b[0mrebuilt");

    // To the one process that whoever started it knows.
    try posix.kill(terminal.command, posix.SIG.TERM);
    const shown = try terminal.end();
    try std.testing.expectEqual(0, shown.status);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimRight(u8, shown.text, "\r\n"), "..." ++
        "\x1b[0m"));
    assert(shown.text.len > 0);
    try std.testing.expectEqual(0, try project_tests.replay_processes_count(project));
}
