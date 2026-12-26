//! Integration tests for tiger-web. Although the term is not particularly
//! well-defined, here it means a specific thing — borrowing TB's framing
//! (`tigerbeetle/src/integration_tests.zig`):
//!
//!   * the test binary itself doesn't contain any code from tiger-web,
//!   * but it has access to a pre-built `./tiger-web` binary.
//!
//! All testing is done by interacting with a separate tiger-web process.
//!
//! This is the **CLI/binary boundary** test layer. Handler-pipeline coverage
//! belongs in `src/sim.zig` and `src/state_machine_tests.zig` — those run
//! against the native Zig handlers deterministically. The shape here matches
//! TB's: small, scenario-light, asserts only properties that can't be
//! reached through the in-process sim (the binary boots, listens, serves
//! one happy-path request, exits cleanly).

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;

const Shell = @import("shell.zig");
const stdx = @import("stdx");
const failure_page = @import("framework/failure_page.zig");

const tiger_web: []const u8 = @import("test_options").tiger_web_exe;

test "start smoke" {
    if (builtin.os.tag != .linux) {
        return error.SkipZigTest;
    }

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const random_suffix: [8]u8 = std.fmt.bytesToHex(random_bytes, .lower);
    const db_file = try shell.fmt("./.zig-cache/tmp/tiger-web-int-{s}.db", .{&random_suffix});
    defer {
        for (&[_][]const u8{ "", "-wal", "-shm", ".wal" }) |suffix| {
            const path = shell.fmt("{s}{s}", .{ db_file, suffix }) catch continue;
            std.fs.cwd().deleteFile(path) catch {};
        }
    }

    try std.fs.cwd().makePath("./.zig-cache/tmp");

    var port_buffer: [6]u8 = undefined;
    const spawned = try shell.spawn_server_read_port(
        &port_buffer,
        "{tiger_web} start --port=0 --db={db}",
        .{ .tiger_web = tiger_web, .db = db_file },
    );
    var child = spawned.child;
    defer {
        // wait() drains and closes the pipes via cleanupStreams; closing
        // stdin first would BADF inside that path. SIGTERM lets the
        // server's signal handler shut down cleanly.
        _ = std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
        _ = child.wait() catch {};
    }

    const port = try std.fmt.parseInt(u16, spawned.port, 10);
    assert(port != 0);

    // Hit the happy path. /products is the simplest read endpoint.
    var client = std.http.Client{ .allocator = std.testing.allocator };
    defer client.deinit();

    const url = try std.fmt.allocPrint(
        std.testing.allocator,
        "http://127.0.0.1:{d}/products",
        .{port},
    );
    defer std.testing.allocator.free(url);

    var response_body = std.ArrayList(u8).init(std.testing.allocator);
    defer response_body.deinit();

    const response = try client.fetch(.{
        .location = .{ .url = url },
        .response_storage = .{ .dynamic = &response_body },
    });

    try std.testing.expectEqual(std.http.Status.ok, response.status);
    try std.testing.expect(response_body.items.len > 0);
    // Every answer is 200: the page says whether it is the handler's.
    const failure = failure_page.outcome_of(response_body.items);
    try std.testing.expectEqual(@as(?failure_page.Outcome, null), failure);

    // The write-ahead log is this database's, beside it.
    try std.fs.cwd().access(try shell.fmt("{s}.wal", .{db_file}), .{});
}

test "start: a process the server starts has none of its descriptors, and dies with it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // The sidecar's command is a project's code: it is told where the
    // server's socket and shared memory are (`SOCK`, `SHM`), and is
    // given no descriptor of the server's: not its database, its log,
    // its failure record, its listeners, its ring. Every descriptor the
    // server opens is closed on exec, each where it is opened. Here the
    // command writes down what it was started with, once.
    try std.fs.cwd().makePath("./.zig-cache/tmp");
    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const suffix: [8]u8 = std.fmt.bytesToHex(random_bytes, .lower);
    const db_file = try shell.fmt("./.zig-cache/tmp/tiger-web-int-fds-{s}.db", .{&suffix});
    const script = try shell.fmt("./.zig-cache/tmp/tiger-web-int-fds-{s}.sh", .{&suffix});
    const listed = try shell.fmt("./.zig-cache/tmp/tiger-web-int-fds-{s}.txt", .{&suffix});
    // The test's own: the default is the port's, in the shared directory.
    const socket = try shell.fmt("./.zig-cache/tmp/tiger-web-int-fds-{s}.sock", .{&suffix});
    defer {
        for (&[_][]const u8{ "", "-wal", "-shm", ".wal", ".failures" }) |end| {
            const path = shell.fmt("{s}{s}", .{ db_file, end }) catch continue;
            std.fs.cwd().deleteFile(path) catch {};
        }
        std.fs.cwd().deleteFile(script) catch {};
        std.fs.cwd().deleteFile(listed) catch {};
        std.fs.cwd().deleteFile(socket) catch {};
    }
    // The shell's descriptors and what each is, listed by a program
    // it starts (`ls` of the shell's `/proc` entry: the shell listing
    // itself opens descriptors to do it, and lists those). The list is
    // written from a subshell: to write one command's output to a file
    // dash points its own there, and keeps the one it had at another
    // number meanwhile, which the list would show. Written whole, then
    // renamed, so the test never reads half. Then the shell stays, as a
    // sidecar does.
    try std.fs.cwd().writeFile(.{ .sub_path = script, .data = try shell.fmt(
        \\if [ ! -e {s} ]; then
        \\  (exec > {s}.part; echo "pid $$"; exec ls -l /proc/$$/fd)
        \\  mv {s}.part {s}
        \\fi
        \\exec sleep 600
        \\
    , .{ listed, listed, listed, listed }) });

    var port_buffer: [6]u8 = undefined;
    const spawned = try shell.spawn_server_read_port(
        &port_buffer,
        "{tiger_web} start --port=0 --db={db} --sidecar={socket} -- sh {script}",
        .{ .tiger_web = tiger_web, .db = db_file, .socket = socket, .script = script },
    );
    var child = spawned.child;
    // The process started, once it has said who it is: stopped here
    // whatever the test found, with its group. Before the server is
    // waited for: a process left alive holds the server's output open.
    var started: ?std.posix.pid_t = null;
    defer {
        if (started) |pid| std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
        _ = std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        _ = child.wait() catch {};
        paths.shared_memory_remove(std.fmt.parseInt(u16, spawned.port, 10) catch unreachable);
    }

    const text = for (0..500) |_| {
        if (std.fs.cwd().readFileAlloc(shell.arena.allocator(), listed, 64 * 1024)) |text| {
            break text;
        } else |err| switch (err) {
            error.FileNotFound => std.time.sleep(20 * std.time.ns_per_ms),
            else => return err,
        }
    } else return error.TestUnexpectedResult;

    var count: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (stdx.cut_prefix(line, "pid ")) |pid_text| {
            started = try std.fmt.parseInt(std.posix.pid_t, pid_text, 10);
            continue;
        }
        // `ls -l`: `... <number> -> <target>`; its `total` line has no
        // arrow.
        const entry, const target = stdx.cut(line, " -> ") orelse continue;
        const number_at = std.mem.lastIndexOfScalar(u8, entry, ' ').? + 1;
        const number = try std.fmt.parseInt(u32, entry[number_at..], 10);
        count += 1;
        // Its input, output and error: the server gives it those.
        if (number <= 2) continue;
        // The shell's own: the script it reads.
        if (std.mem.endsWith(u8, target, script[2..])) continue;
        std.debug.print("the started process was given descriptor {d}: {s}\nall:\n{s}", .{
            number,
            target,
            text,
        });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(count >= 3);

    // The server is killed, as a server is (it has no shutdown): the
    // process it started, which never connected to it and so has no
    // closed socket to notice, is killed by the kernel with it.
    const pid = started.?;
    try std.posix.kill(pid, 0);
    try std.posix.kill(child.id, std.posix.SIG.KILL);
    for (0..500) |_| {
        // A process of this test's server only: no other can have the
        // number while the first is not yet reaped by anyone but init.
        std.posix.kill(pid, 0) catch |err| switch (err) {
            error.ProcessNotFound => break,
            else => return err,
        };
        std.time.sleep(10 * std.time.ns_per_ms);
    } else {
        std.debug.print("the process the server started ({d}) outlived it\n", .{pid});
        return error.TestUnexpectedResult;
    }
}

/// A server started with a command for its sidecar, `start ... -- <argv>`,
/// its port and log in files beside `base` (the log read while it runs),
/// and its own sidecar socket there. What the started processes do, they
/// write in files the test reads.
const ServerCommanded = struct {
    child: std.process.Child,
    port: u16,
    log_path: []const u8,

    /// The socket the sidecars connect to: the test's own beside its
    /// other files, or the server's default (no `--sidecar`).
    const Socket = enum { own, default };

    fn start(
        shell: *Shell,
        base: []const u8,
        command: []const u8,
        socket: Socket,
    ) !ServerCommanded {
        const arena = shell.arena.allocator();
        // `$2` is the command, split by the shell into words; `$3`, when
        // not empty, asks for the test's own socket.
        var child = std.process.Child.init(&.{
            "sh",
            "-c",
            "exec \"$0\" start --port=0 --db=\"$1.db\" ${3:+\"--sidecar=$1.sock\"} -- $2 " ++
                ">\"$1.port\" 2>\"$1.log\"",
            tiger_web,
            base,
            command,
            switch (socket) {
                .own => "own",
                .default => "",
            },
        }, arena);
        child.stdin_behavior = .Ignore;
        try child.spawn();
        errdefer {
            _ = std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
            _ = child.wait() catch {};
        }

        const port_path = try shell.fmt("{s}.port", .{base});
        const port = for (0..500) |_| {
            const text = std.fs.cwd().readFileAlloc(arena, port_path, 16) catch "";
            if (std.mem.indexOfScalar(u8, text, '\n')) |line_end| {
                break try std.fmt.parseInt(u16, text[0..line_end], 10);
            }
            std.time.sleep(10 * std.time.ns_per_ms);
        } else return error.ServerNeverListened;
        return .{
            .child = child,
            .port = port,
            .log_path = try shell.fmt("{s}.log", .{base}),
        };
    }

    /// SIGKILL: the server has no shutdown, and nothing of it runs after.
    fn kill(server: *ServerCommanded) void {
        _ = std.posix.kill(server.child.id, std.posix.SIG.KILL) catch {};
        _ = server.child.wait() catch {};
        paths.shared_memory_remove(server.port);
    }

    /// Wait until the log holds `text`; its count then.
    fn log_wait(server: *const ServerCommanded, arena: std.mem.Allocator, text: []const u8) !u32 {
        for (0..1_000) |_| {
            const count = try log_count(arena, server.log_path, text);
            if (count > 0) return count;
            std.time.sleep(10 * std.time.ns_per_ms);
        }
        const log = std.fs.cwd().readFileAlloc(arena, server.log_path, 1 << 20) catch "";
        std.debug.print("the log never said '{s}':\n{s}\n", .{ text, log });
        return error.TheLogNeverSaidSo;
    }
};

/// The files of a `ServerCommanded` at `base`, removed.
fn server_commanded_files_remove(shell: *Shell, base: []const u8) void {
    for ([_][]const u8{
        ".db",
        ".db-wal",
        ".db-shm",
        ".db.wal",
        ".db.failures",
        ".port",
        ".log",
        ".sock",
        ".sh",
        ".pids",
        ".pids.part",
    }) |end| {
        const path = shell.fmt("{s}{s}", .{ base, end }) catch continue;
        std.fs.cwd().deleteFile(path) catch {};
    }
}

/// A started command that leaves a process of its own in its group,
/// in the background, as `npx` leaves `node`, and stays. Each start
/// adds a line to `<base>.pids`: the command's pid, then the one it
/// left. Written whole, then renamed: the test never reads half.
fn script_write(shell: *Shell, base: []const u8) !void {
    try std.fs.cwd().writeFile(.{
        .sub_path = try shell.fmt("{s}.sh", .{base}),
        .data = try shell.fmt(
            \\sleep 600 &
            \\{{ cat {s}.pids 2>/dev/null; echo "$$ $!"; }} > {s}.pids.part
            \\mv {s}.pids.part {s}.pids
            \\exec sleep 600
            \\
        , .{ base, base, base, base }),
    });
}

/// The pids each start of the script wrote, once `count` starts have.
fn script_pids(
    shell: *Shell,
    base: []const u8,
    count: u32,
) ![]const [2]std.posix.pid_t {
    const arena = shell.arena.allocator();
    const path = try shell.fmt("{s}.pids", .{base});
    for (0..1_000) |_| {
        const text = std.fs.cwd().readFileAlloc(arena, path, 4096) catch "";
        if (std.mem.count(u8, text, "\n") >= count) {
            var pids = std.ArrayList([2]std.posix.pid_t).init(arena);
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const command, const left = stdx.cut(line, " ") orelse
                    return error.TestUnexpectedResult;
                try pids.append(.{
                    try std.fmt.parseInt(std.posix.pid_t, command, 10),
                    try std.fmt.parseInt(std.posix.pid_t, left, 10),
                });
            }
            return pids.items;
        }
        std.time.sleep(10 * std.time.ns_per_ms);
    }
    return error.TheCommandNeverStarted;
}

/// Wait until `pid` is gone: no process has it (a zombie still has it,
/// until whoever is its parent reaps it). Whether it went in time.
fn process_gone_wait(pid: std.posix.pid_t) !bool {
    for (0..500) |_| {
        std.posix.kill(pid, 0) catch |err| switch (err) {
            error.ProcessNotFound => return true,
            else => return err,
        };
        std.time.sleep(10 * std.time.ns_per_ms);
    }
    return false;
}

/// The process group of `pid`, from `/proc/<pid>/stat` (`pid (comm)
/// state ppid pgrp ...`): this test binary links no libc for getpgid.
fn group_read(arena: std.mem.Allocator, pid: std.posix.pid_t) !std.posix.pid_t {
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/stat", .{pid});
    const stat = try std.fs.cwd().readFileAlloc(arena, path, 4096);
    const fields_at = std.mem.lastIndexOfScalar(u8, stat, ')').? + 2;
    var fields = std.mem.tokenizeScalar(u8, stat[fields_at..], ' ');
    _ = fields.next().?; // state
    _ = fields.next().?; // ppid
    return std.fmt.parseInt(std.posix.pid_t, fields.next().?, 10);
}

/// The children of `parent` (its own threads' children: it has one
/// thread), and how many of them are zombies.
fn children_count(arena: std.mem.Allocator, parent: std.posix.pid_t) !struct {
    running: u32,
    zombies: u32,
} {
    var running: u32 = 0;
    var zombies: u32 = 0;
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/task/{d}/children", .{ parent, parent });
    const text = try std.fs.cwd().readFileAlloc(arena, path, 4096);
    var pids = std.mem.tokenizeScalar(u8, text, ' ');
    while (pids.next()) |pid| {
        const stat_path = try std.fmt.allocPrint(arena, "/proc/{s}/stat", .{pid});
        const stat = std.fs.cwd().readFileAlloc(arena, stat_path, 4096) catch continue;
        // `pid (comm) state ...`: the state follows the last parenthesis.
        const state_at = std.mem.lastIndexOfScalar(u8, stat, ')').? + 2;
        if (stat[state_at] == 'Z') zombies += 1 else running += 1;
    }
    return .{ .running = running, .zombies = zombies };
}

test "start: what a started process starts dies with the server, however the server dies" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // The command leaves a process in its group and stays. The server is
    // killed with SIGKILL, so nothing of it runs: the watcher it forked
    // beside the command, into the command's group, sees its end of
    // their link close, and kills the group. A death signal set in the
    // server's child reached that child only: the process left in the
    // background lived on.
    var base_buffer: [paths.path_max]u8 = undefined;
    const base = paths.temporary(&base_buffer, "int_guard_death", "");
    defer server_commanded_files_remove(shell, base);

    try script_write(shell, base);

    var server = try ServerCommanded.start(
        shell,
        base,
        try shell.fmt("sh {s}.sh", .{base}),
        .own,
    );
    var killed = false;
    defer if (!killed) server.kill();

    const pids = (try script_pids(shell, base, 1))[0];
    try std.posix.kill(pids[0], 0);
    try std.posix.kill(pids[1], 0);
    server.kill();
    killed = true;
    for (pids) |pid| {
        if (!try process_gone_wait(pid)) {
            std.debug.print("process {d}, which the server's command started, outlived " ++
                "the server\n", .{pid});
            // Not left behind by the test.
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            return error.TestUnexpectedResult;
        }
    }
}

test "start: a command that exits is reaped and started again, with no zombie, and named" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();
    var base_buffer: [paths.path_max]u8 = undefined;
    const base = paths.temporary(&base_buffer, "int_guard_restart", "");
    defer server_commanded_files_remove(shell, base);

    try script_write(shell, base);

    const command = try shell.fmt("sh {s}.sh", .{base});
    var server = try ServerCommanded.start(shell, base, command, .own);
    defer server.kill();

    // The command is killed, alone: it did not pair, and no one asked.
    // Its watcher kills what it left; the server reaps the command, the
    // child it started, says how it ended, and starts it again.
    const first = (try script_pids(shell, base, 1))[0];
    try std.posix.kill(first[0], std.posix.SIG.KILL);
    const second = (try script_pids(shell, base, 2))[1];
    try std.testing.expect(second[0] != first[0]);
    try std.testing.expect(try process_gone_wait(first[0]));
    try std.testing.expect(try process_gone_wait(first[1]));
    _ = try server.log_wait(arena, try shell.fmt(
        "exited before it paired with the server: its command '{s}' was ended by signal 9",
        .{command},
    ));

    // The server's children are the new command itself (the pid the
    // script wrote as its own) and its watcher, the server's fork in
    // the command's group, and no zombie of the old is left: the
    // server reaped both the command and the watcher it forked for it.
    const children = try children_count(arena, server.child.id);
    try std.testing.expectEqual(@as(u32, 2), children.running);
    try std.testing.expectEqual(@as(u32, 0), children.zombies);
    const children_path = try shell.fmt("/proc/{d}/task/{d}/children", .{
        server.child.id,
        server.child.id,
    });
    const children_text = try std.fs.cwd().readFileAlloc(arena, children_path, 4096);
    var children_pids = std.mem.tokenizeScalar(u8, children_text, ' ');
    var command_seen = false;
    var watcher_seen = false;
    while (children_pids.next()) |text| {
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
        if (pid == second[0]) {
            command_seen = true;
            continue;
        }
        // The other is the watcher: in the command's group.
        try std.testing.expectEqual(second[0], try group_read(arena, pid));
        watcher_seen = true;
    }
    try std.testing.expect(command_seen);
    try std.testing.expect(watcher_seen);
    try std.posix.kill(second[0], 0);
    try std.posix.kill(second[1], 0);
}

test "start: a command that cannot be executed is named, with the errno of its exec" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var base_buffer: [paths.path_max]u8 = undefined;
    const base = paths.temporary(&base_buffer, "int_guard_exec", "");
    defer server_commanded_files_remove(shell, base);

    var server = try ServerCommanded.start(
        shell,
        base,
        "/nonexistent/tiger-web-command a",
        .own,
    );
    defer server.kill();

    // Said at each start that fails; the backoff between them holds.
    _ = try server.log_wait(
        shell.arena.allocator(),
        "its command '/nonexistent/tiger-web-command a' could not be executed: NOENT",
    );
}

test "start: two servers given a command and no socket each listen on their own" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();
    // The default was one name for every server: the second took the
    // socket over, and the first's sidecars, started again, connected
    // to the second, which refused them. It is named by the port now.
    var bases: [2][paths.path_max]u8 = undefined;
    const base_first = paths.temporary(&bases[0], "int_socket_first", "");
    const base_second = paths.temporary(&bases[1], "int_socket_second", "");
    defer server_commanded_files_remove(shell, base_first);
    defer server_commanded_files_remove(shell, base_second);

    var first = try ServerCommanded.start(shell, base_first, "sleep 600", .default);
    defer first.kill();

    var second = try ServerCommanded.start(shell, base_second, "sleep 600", .default);
    defer second.kill();

    const said = "sidecar: expected on ";
    // A killed server leaves its socket: the test removes it.
    var sockets: [2][]const u8 = .{ "", "" };
    defer for (sockets) |socket| {
        if (socket.len > 0) std.fs.cwd().deleteFile(socket) catch {};
    };

    for ([_]*const ServerCommanded{ &first, &second }, &sockets) |server, *socket| {
        _ = try server.log_wait(arena, said);
        const log = try std.fs.cwd().readFileAlloc(arena, server.log_path, 1 << 20);
        const start = std.mem.indexOf(u8, log, said).? + said.len;
        const end = std.mem.indexOfScalarPos(u8, log, start, '\n') orelse log.len;
        socket.* = log[start..end];
        try std.testing.expect(std.mem.endsWith(
            u8,
            socket.*,
            try shell.fmt("_{d}.sock", .{server.port}),
        ));
        _ = try server.log_wait(arena, try shell.fmt("listening on {s}", .{socket.*}));
    }
    try std.testing.expect(first.port != second.port);
    try std.testing.expect(!std.mem.eql(u8, sockets[0], sockets[1]));
}

test "start: a sidecar socket path that is too long is refused, not a crash" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // What an operator typed, not an invariant of the program: an
    // error that says so. It was an assertion failure.
    const path = "/" ++ "a" ** 120 ++ ".sock";
    const result = try shell.exec_raw(
        "{tiger_web} start --port=0 --db=unused.db --sidecar={path}",
        .{ .tiger_web = tiger_web, .path = path },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "--sidecar") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "107") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);
}

test "start: a sidecar socket that cannot be made stops the server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // The server went on without it and answered every request for a
    // sidecar that nothing was applied, with one warning in its log.
    // And it must leave no shared memory behind: it never got as far as
    // serving.
    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const db_file = "./.zig-cache/tmp/tiger-web-int-no-socket.db";
    defer inline for (.{ "", "-wal", "-shm", ".wal" }) |suffix| {
        std.fs.cwd().deleteFile(db_file ++ suffix) catch {};
    };

    // A port of its own, so that the regions looked for are this
    // server's: counting every server's on the machine made this test
    // fail when another checkout's tests ran beside it.
    const port = try port_unused();
    const port_text = try shell.fmt("{d}", .{port});
    try std.testing.expectEqual(@as(u32, 0), try paths.shared_memory_count(port));
    const result = try shell.exec_raw(
        "{tiger_web} start --port={port} --db={db} --sidecar=/no-such-directory/sidecar.sock",
        .{ .tiger_web = tiger_web, .port = port_text, .db = db_file },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "sidecar socket") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);
    try std.testing.expectEqual(@as(u32, 0), try paths.shared_memory_count(port));
}

/// A port nothing listens on: the kernel's choice for a listener that is
/// closed again here.
fn port_unused() !u16 {
    const address = try std.net.Address.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(.{});
    defer listener.deinit();

    const port = listener.listen_address.getPort();
    assert(port > 0);
    return port;
}

test "start: a database that is not a file is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const result = try shell.exec_raw(
        "{tiger_web} start --port=0 --db=:memory:",
        .{ .tiger_web = tiger_web },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "write-ahead log") != null);
}

test "start: at the connection limit the next client waits, and the log says so once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();

    // The server's connection limit (`constants.connections_max`). This
    // binary holds no code of the server, so the number is repeated; if
    // the limit changes this test fails at "the log never said so".
    const connections_max = 128;

    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const base = try shell.fmt(
        "./.zig-cache/tmp/tiger-web-int-limit-{s}",
        .{&std.fmt.bytesToHex(random_bytes, .lower)},
    );
    try std.fs.cwd().makePath("./.zig-cache/tmp");
    defer inline for (.{ ".db", ".db-wal", ".db-shm", ".db.wal", ".port", ".log" }) |suffix| {
        std.fs.cwd().deleteFile(shell.fmt("{s}{s}", .{ base, suffix }) catch "") catch {};
    };

    const log_path = try shell.fmt("{s}.log", .{base});
    const port_path = try shell.fmt("{s}.port", .{base});

    // The port is the first line of stdout; the log goes to a file so
    // that it can be read while the server runs.
    var child = std.process.Child.init(&.{
        "sh",                                                                  "-c",
        "exec \"$0\" start --port=0 --db=\"$1.db\" >\"$1.port\" 2>\"$1.log\"", tiger_web,
        base,
    }, arena);
    child.stdin_behavior = .Ignore;
    try child.spawn();
    defer {
        _ = std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        _ = child.wait() catch {};
    }

    const port = for (0..500) |_| {
        const text = std.fs.cwd().readFileAlloc(arena, port_path, 16) catch "";
        if (std.mem.indexOfScalar(u8, text, '\n')) |line_end| {
            break try std.fmt.parseInt(u16, text[0..line_end], 10);
        }
        std.time.sleep(10 * std.time.ns_per_ms);
    } else return error.ServerNeverListened;
    const address = try std.net.Address.parseIp4("127.0.0.1", port);

    var streams: [connections_max]std.net.Stream = undefined;
    var streams_open: usize = 0;
    defer for (streams[0..streams_open]) |stream| stream.close();

    for (&streams) |*stream| {
        stream.* = try std.net.tcpConnectToAddress(address);
        streams_open += 1;
    }

    const limit_text = "connection limit";
    for (0..500) |_| {
        if (try log_count(arena, log_path, limit_text) > 0) break;
        std.time.sleep(10 * std.time.ns_per_ms);
    } else return error.TheLogNeverSaidSo;

    // One client more. The kernel completes its connection; the server
    // does not take it, so its request gets no answer.
    const waiting = try std.net.tcpConnectToAddress(address);
    defer waiting.close();

    try waiting.writeAll("GET /products HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var buffer: [16]u8 = undefined;
    try std.posix.setsockopt(
        waiting.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&std.posix.timeval{ .sec = 0, .usec = 300 * std.time.us_per_ms }),
    );
    try std.testing.expectError(error.WouldBlock, waiting.read(&buffer));

    // A connection closes: the waiting client is taken and answered.
    streams_open -= 1;
    streams[streams_open].close();
    try std.posix.setsockopt(
        waiting.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&std.posix.timeval{ .sec = 5, .usec = 0 }),
    );
    const read = try waiting.read(&buffer);
    try std.testing.expect(std.mem.startsWith(u8, buffer[0..read], "HTTP/1.1 200"));

    // The limit was reached a second time. Once is enough: the line is
    // there to say the limit exists, not to count.
    try std.testing.expectEqual(@as(u32, 1), try log_count(arena, log_path, limit_text));
}

/// What a client that sent all of its request, and only then reads, gets
/// until the server ends its side. A reset is an error of the read's: the
/// page it would destroy is what these tests are for.
fn answer_read(
    address: std.net.Address,
    head: []const u8,
    body_len: usize,
    options: struct { piece_len: usize, pause_ms: u64 },
    buffer: []u8,
) ![]const u8 {
    const stream = try std.net.tcpConnectToAddress(address);
    defer stream.close();

    try std.posix.setsockopt(
        stream.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&std.posix.timeval{ .sec = 20, .usec = 0 }),
    );
    try stream.writeAll(head);
    const piece = [_]u8{'b'} ** (64 * 1024);
    assert(options.piece_len <= piece.len);
    var sent: usize = 0;
    while (sent < body_len) {
        const len = @min(options.piece_len, body_len - sent);
        try stream.writeAll(piece[0..len]);
        sent += len;
        if (options.pause_ms > 0) std.time.sleep(options.pause_ms * std.time.ns_per_ms);
    }
    const len = try stream.readAll(buffer);
    assert(len < buffer.len);
    return buffer[0..len];
}

test "start: a request over a limit is answered whole, fast or slow; a malformed one is not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const suffix: [8]u8 = std.fmt.bytesToHex(random_bytes, .lower);
    const db_file = try shell.fmt("./.zig-cache/tmp/tiger-web-int-large-{s}.db", .{&suffix});
    try std.fs.cwd().makePath("./.zig-cache/tmp");
    defer for (&[_][]const u8{ "", "-wal", "-shm", ".wal", ".failures" }) |end| {
        std.fs.cwd().deleteFile(shell.fmt("{s}{s}", .{ db_file, end }) catch "") catch {};
    };

    var port_buffer: [6]u8 = undefined;
    const spawned = try shell.spawn_server_read_port(
        &port_buffer,
        "{tiger_web} start --port=0 --db={db}",
        .{ .tiger_web = tiger_web, .db = db_file },
    );
    var child = spawned.child;
    defer {
        _ = std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
        _ = child.wait() catch {};
    }

    const port = try std.fmt.parseInt(u16, spawned.port, 10);
    const address = try std.net.Address.parseIp4("127.0.0.1", port);
    var buffer: [16 * 1024]u8 = undefined;

    // A file of 20 MB as fast as it goes, far past what the kernel holds
    // for a socket nobody reads; 400 KB over two seconds; a byte over.
    const post = "POST /products HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n";
    const bodies = [_]struct { len: usize, piece_len: usize, pause_ms: u64 }{
        .{ .len = 20_000_000, .piece_len = 64 * 1024, .pause_ms = 0 },
        .{ .len = 400_000, .piece_len = 4_000, .pause_ms = 20 },
        .{ .len = 4_097, .piece_len = 4_097, .pause_ms = 0 },
    };
    for (bodies) |body| {
        const head = try shell.fmt(post, .{body.len});
        const answer = try answer_read(address, head, body.len, .{
            .piece_len = body.piece_len,
            .pause_ms = body.pause_ms,
        }, &buffer);
        try expect_too_large(answer, "At most 4,096 bytes");
    }
    // An address of 300 KB; the page is a document's, whole as well.
    const long = try shell.fmt("GET /{s} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{
        "a" ** 300_000,
    });
    const address_long =
        try answer_read(address, long, 0, .{ .piece_len = 1, .pause_ms = 0 }, &buffer);
    try expect_too_large(address_long, "This address is too long");

    // Malformed: closed, with nothing said.
    const malformed = "POST /products HTTP/1.1\r\nContent-Length: 5\r\n" ++
        "Content-Length: 9000\r\n\r\n";
    const closed =
        try answer_read(address, malformed, 0, .{ .piece_len = 1, .pause_ms = 0 }, &buffer);
    try std.testing.expectEqualStrings("", closed);

    // And the server serves on.
    const served = try answer_read(
        address,
        "GET /products HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        0,
        .{ .piece_len = 1, .pause_ms = 0 },
        &buffer,
    );
    try std.testing.expect(std.mem.startsWith(u8, served, "HTTP/1.1 200"));
    try std.testing.expectEqual(null, failure_page.outcome_of(served));
}

/// The framework's page, whole, that says `text`.
fn expect_too_large(answer: []const u8, text: []const u8) !void {
    errdefer std.debug.print("answered: {s}\n", .{answer});
    try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 200 OK\r\n"));
    const head, const page = stdx.cut(answer, "\r\n\r\n") orelse
        return error.TestUnexpectedResult;
    _, const length_on = stdx.cut(head, "Content-Length: ") orelse
        return error.TestUnexpectedResult;
    const length_end = std.mem.indexOfScalar(u8, length_on, '\r') orelse length_on.len;
    const length = try std.fmt.parseInt(usize, length_on[0..length_end], 10);
    try std.testing.expectEqual(length, page.len);
    try std.testing.expectEqual(.failed, failure_page.outcome_of(page).?);
    try std.testing.expect(std.mem.indexOf(u8, page, "Nothing was changed.") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, text) != null);
}

fn log_count(arena: std.mem.Allocator, path: []const u8, text: []const u8) !u32 {
    const log = std.fs.cwd().readFileAlloc(arena, path, 16 * 1024 * 1024) catch "";
    return @intCast(std.mem.count(u8, log, text));
}

test "start: a file at the log's path that is not this server's log is refused, and kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    // The log is beside the database, so its path is not typed: it is
    // whatever `<db>.wal` already is. The server deleted a file there
    // that did not start with its root entry and began a new log.
    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const db_file = "./.zig-cache/tmp/tiger-web-int-not-a-log.db";
    const wal_file = db_file ++ ".wal";
    defer inline for (.{ "", "-wal", "-shm", ".wal" }) |suffix| {
        std.fs.cwd().deleteFile(db_file ++ suffix) catch {};
    };

    const contents = "not a write-ahead log: somebody's notes, or a log of another version\n" ** 4;
    try std.fs.cwd().writeFile(.{ .sub_path = wal_file, .data = contents });

    const result = try shell.exec_raw(
        "{tiger_web} start --port=0 --db={db}",
        .{ .tiger_web = tiger_web, .db = db_file },
    );
    try std.testing.expect(result.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, wal_file) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);

    const kept = try std.fs.cwd().readFileAlloc(shell.arena.allocator(), wal_file, 4096);
    try std.testing.expectEqualStrings(contents, kept);
}

/// Start a server on `db` until it listens, then end it: the database
/// and its log exist and belong together.
fn database_begin(shell: *Shell, db: []const u8) !void {
    var port_buffer: [6]u8 = undefined;
    const spawned = try shell.spawn_server_read_port(
        &port_buffer,
        "{tiger_web} start --port=0 --db={db}",
        .{ .tiger_web = tiger_web, .db = db },
    );
    var child = spawned.child;
    _ = std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
    _ = child.wait() catch {};
}

test "start: a log that is not this database's is refused, and both files are kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const db_a = "./.zig-cache/tmp/tiger-web-int-lineage-a.db";
    const db_b = "./.zig-cache/tmp/tiger-web-int-lineage-b.db";
    const db_new = "./.zig-cache/tmp/tiger-web-int-lineage-new.db";
    const cleanup = struct {
        fn all() void {
            inline for (.{ db_a, db_b, db_new }) |db| {
                inline for (.{ "", "-wal", "-shm", ".wal" }) |suffix| {
                    std.fs.cwd().deleteFile(db ++ suffix) catch {};
                }
            }
        }
    };
    cleanup.all();
    defer cleanup.all();

    try database_begin(shell, db_a);
    try database_begin(shell, db_b);
    // Each starts again on its own files.
    try database_begin(shell, db_a);

    // The log of A beside the database of B.
    const cwd = std.fs.cwd();
    try cwd.copyFile(db_a ++ ".wal", cwd, db_b ++ ".wal", .{});
    const log_a = try cwd.readFileAlloc(shell.arena.allocator(), db_a ++ ".wal", 4096);
    {
        const result = try shell.exec_raw(
            "{tiger_web} start --port=0 --db={db}",
            .{ .tiger_web = tiger_web, .db = db_b },
        );
        try std.testing.expect(result.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
        try std.testing.expect(
            std.mem.indexOf(u8, result.stderr, "is the log of another database") != null,
        );
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);
        const kept = try cwd.readFileAlloc(shell.arena.allocator(), db_b ++ ".wal", 4096);
        try std.testing.expectEqualSlices(u8, log_a, kept);
    }

    // The log of A beside a database that has never been a server's.
    try cwd.copyFile(db_a ++ ".wal", cwd, db_new ++ ".wal", .{});
    {
        const result = try shell.exec_raw(
            "{tiger_web} start --port=0 --db={db}",
            .{ .tiger_web = tiger_web, .db = db_new },
        );
        try std.testing.expect(result.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "has never had") != null);
        const kept = try cwd.readFileAlloc(shell.arena.allocator(), db_new ++ ".wal", 4096);
        try std.testing.expectEqualSlices(u8, log_a, kept);
    }

    // Moving the wrong log away is the way out: B begins a new one.
    try cwd.deleteFile(db_b ++ ".wal");
    try database_begin(shell, db_b);
}

test "start --trace: a trace from the start, whole events, within its bound" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const arena = shell.arena.allocator();

    // The bound, small enough for a few requests to reach it.
    const trace_max = 4 * 1024;

    // The trace file is written in the server's working directory, so
    // the server runs in a directory of its own.
    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const dir_path = try shell.fmt(
        "./.zig-cache/tmp/tiger-web-int-trace-{s}",
        .{&std.fmt.bytesToHex(random_bytes, .lower)},
    );
    try std.fs.cwd().makePath(dir_path);
    defer std.fs.cwd().deleteTree(dir_path) catch {};

    const exe = try std.fs.cwd().realpathAlloc(arena, tiger_web);

    var child = std.process.Child.init(&.{
        "sh",
        "-c",
        "cd \"$1\" && exec \"$0\" start --port=0 --db=trace.db --trace --trace-max=$2 " ++
            ">port 2>log",
        exe,
        dir_path,
        try shell.fmt("{d}", .{trace_max}),
    }, arena);
    child.stdin_behavior = .Ignore;
    try child.spawn();
    defer {
        _ = std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
        _ = child.wait() catch {};
    }

    const port_path = try shell.fmt("{s}/port", .{dir_path});
    const log_path = try shell.fmt("{s}/log", .{dir_path});
    const port = for (0..500) |_| {
        const text = std.fs.cwd().readFileAlloc(arena, port_path, 16) catch "";
        if (std.mem.indexOfScalar(u8, text, '\n')) |line_end| {
            break try std.fmt.parseInt(u16, text[0..line_end], 10);
        }
        std.time.sleep(10 * std.time.ns_per_ms);
    } else return error.ServerNeverListened;
    const started = try log_count(arena, log_path, "tracing started: trace-");
    try std.testing.expectEqual(@as(u32, 1), started);

    // Requests until the trace reaches its bound and stops.
    var client = std.http.Client{ .allocator = std.testing.allocator };
    defer client.deinit();

    const url = try shell.fmt("http://127.0.0.1:{d}/products", .{port});
    for (0..500) |_| {
        if (try log_count(arena, log_path, "trace file limit reached") > 0) break;
        var response_body = std.ArrayList(u8).init(std.testing.allocator);
        defer response_body.deinit();

        const response = try client.fetch(.{
            .location = .{ .url = url },
            .response_storage = .{ .dynamic = &response_body },
        });
        try std.testing.expectEqual(std.http.Status.ok, response.status);
    } else return error.TheTraceNeverReachedItsBound;

    // One file, of the trace command's name.
    var dir = try std.fs.cwd().openDir(dir_path, .{ .iterate = true });
    defer dir.close();

    var trace_name: ?[]const u8 = null;
    var entries = dir.iterate();
    while (try entries.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "trace-")) continue;
        try std.testing.expect(trace_name == null);
        try std.testing.expect(std.mem.endsWith(u8, entry.name, ".json"));
        try std.testing.expectEqual("trace-YYYY-MM-DD-HHMMSS.json".len, entry.name.len);
        trace_name = try arena.dupe(u8, entry.name);
    }
    const trace = try dir.readFileAlloc(arena, trace_name.?, 2 * trace_max);

    // Within the bound, and Chrome Tracing's array of events, each whole:
    // an object on a line of its own, then a comma (the closing bracket
    // is optional to its readers and never written).
    try std.testing.expect(trace.len <= trace_max);
    try std.testing.expect(std.mem.startsWith(u8, trace, "[\n"));
    try std.testing.expect(std.mem.endsWith(u8, trace, ",\n"));
    var events: u32 = 0;
    var lines = std.mem.splitScalar(u8, trace["[\n".len .. trace.len - "\n".len], '\n');
    while (lines.next()) |line| {
        try std.testing.expect(std.mem.endsWith(u8, line, ","));
        const parsed = try std.json.parseFromSlice(
            std.json.Value,
            arena,
            line[0 .. line.len - 1],
            .{},
        );
        try std.testing.expect(parsed.value == .object);
        try std.testing.expect(parsed.value.object.get("ph") != null);
        events += 1;
    }
    try std.testing.expect(events > 0);
}

test "start: --trace and --trace-max are given together, with a bound that holds an event" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const db_file = "./.zig-cache/tmp/tiger-web-int-trace-refused.db";
    defer inline for (.{ "", "-wal", "-shm", ".wal" }) |suffix| {
        std.fs.cwd().deleteFile(db_file ++ suffix) catch {};
    };

    const Case = struct { flags: []const []const u8, said: []const u8 };
    const cases = [_]Case{
        .{
            .flags = &.{"--trace-max=50mb"},
            .said = "--trace must be provided when using --trace-max",
        },
        .{ .flags = &.{"--trace"}, .said = "--trace needs --trace-max=<size>" },
        .{
            .flags = &.{ "--trace", "--trace-max=100" },
            .said = "--trace-max: a trace file holds at least",
        },
        .{ .flags = &.{ "--trace", "--trace-max=50tb" }, .said = "--trace-max: unknown unit" },
    };
    for (cases) |case| {
        const result = try shell.exec_raw(
            "{tiger_web} start --port=0 --db={db} {flags}",
            .{ .tiger_web = tiger_web, .db = db_file, .flags = case.flags },
        );
        try std.testing.expect(result.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), result.term.Exited);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, case.said) != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "panic") == null);
        // Refused before the database is opened.
        try std.testing.expectError(error.FileNotFound, std.fs.cwd().access(db_file, .{}));
    }
}

test "start: a server that faults stops, says where, and lets go of its database" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const db_file = "./.zig-cache/tmp/tiger-web-int-fault.db";
    defer inline for (.{ "", "-wal", "-shm", ".wal", ".failures" }) |suffix| {
        std.fs.cwd().deleteFile(db_file ++ suffix) catch {};
    };

    // Twice on one database: the second start is given the lock.
    for (0..2) |_| {
        var server = std.process.Child.init(
            &.{ tiger_web, "start", "--port=0", "--db=" ++ db_file },
            std.testing.allocator,
        );
        server.stdout_behavior = .Pipe;
        server.stderr_behavior = .Pipe;
        try server.spawn();
        errdefer _ = server.kill() catch {};

        var port: [6]u8 = undefined;
        try std.testing.expect(try server.stdout.?.read(&port) > 0);

        try std.posix.kill(server.id, std.posix.SIG.SEGV);
        // Until it closes its standard error, which its end does. One
        // that wrote without end is over the most that is read.
        const said = try server.stderr.?.readToEndAlloc(std.testing.allocator, 64 * 1024);
        defer std.testing.allocator.free(said);

        const term = try server.wait();
        errdefer std.debug.print("{}: {s}\n", .{ term, said });
        try std.testing.expectEqual(std.process.Child.Term{ .Signal = std.posix.SIG.ABRT }, term);
        // `panic.zig`'s words, not those of Zig's own handler.
        try std.testing.expect(std.mem.indexOf(u8, said, ": segmentation fault at") != null);
        // Where, by its addresses. Their functions come after, and the
        // bound may cut them on a slow machine: `panic_test.zig`, which
        // can give more time, reads those.
        try std.testing.expect(std.mem.indexOf(u8, said, "\nstack: 0x") != null);
    }
}
