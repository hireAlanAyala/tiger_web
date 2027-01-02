//! The project's own tests of plain functions, which `kissly check`
//! runs beside the written ones: a calculation needs no person, request,
//! clock or row, and is tested in the project's language, next to its
//! function. The command is the project's (`unit_tests` in `.framework`),
//! so that no test tool and no language is known here.
//!
//! It is run whatever the written tests came to, and one line says how it
//! ended (`Units.write`), so that no run is silent about it: none named,
//! none found and none run are said too.
//!
//! Its end is its exit code. What it prints is read for one thing, how
//! many tests ran, as a tool given a pattern that matches no file ends
//! well: Node's does (`tests_count`).
//!
//! Bounded: `timeout_ms_default`, `output_kept_max`, and a process group
//! of its own, killed when the command ends, when its time is over and
//! when `check` is stopped.

const std = @import("std");
const builtin = @import("builtin");
const command_error = @import("command_error.zig");
const working = @import("working.zig");
const assert = std.debug.assert;
const pack_start = @import("pack_start.zig");
const project_settings = @import("project_settings.zig");
const secrets = @import("dte/secrets.zig");
const HandlersProcess = @import("replay_command.zig").HandlersProcess;

/// How long the command may take. What it bounds: a test in a loop that
/// does not end, which would hold `check` and a build machine for ever.
/// Why this number: a function's test takes milliseconds, and one that
/// tries a million amounts takes seconds; five minutes is long past both,
/// on a slow machine too. What is over it is killed, and fails.
pub const timeout_ms_default = 5 * std.time.ms_per_min;

/// The most bytes shown of what the command printed, its last ones. What
/// it bounds: the memory it is kept in and the screen it fills; the
/// command may print any amount, which is read and let go. Why this
/// number: some 200 lines, and a test tool says what failed at its end.
pub const output_kept_max = 16 * 1024;

/// How often the command is looked at while it prints nothing: something
/// it left running may hold its output open after it ended.
const look_ms = 50;

/// What a project is told to write, and what a new one has.
pub const command_example = "node --import tsx --test --test-reporter=spec \"src/**/*.test.ts\"";

/// The same, of a project whose actions are Zig. `check` puts the compiler
/// it builds with first on the PATH, so none has to be installed (`cli.zig`).
pub const command_example_zig = "zig test src/price.zig";
/// A Rust project's: the package the build writes holds the project's
/// files, each with the tests written in it.
pub const command_example_rust = "cargo test --manifest-path framework/rust/Cargo.toml";

/// What the project's actions are written in.
pub const Language = enum { typescript, zig, rust };

pub const Units = struct {
    end: End,
    /// Those that ran, when the command says it.
    tests: ?u64 = null,
    /// The last bytes it printed, and how many came before them.
    output: []const u8 = "",
    output_left: u64 = 0,

    const End = union(enum) {
        exited: u8,
        /// By another than us: the memory was out, or it crashed.
        signal: u32,
        /// Its time was over, and it was killed.
        late: u32,
    };

    pub fn passed(units: *const Units) bool {
        return units.end == .exited and units.end.exited == 0;
    }

    /// How it ended, in one line; and before it, of a failure, what it
    /// printed.
    pub fn write(units: *const Units, writer: anytype, command: []const u8) !void {
        assert(command.len > 0);
        if (units.passed()) {
            const tests = units.tests orelse return writer.print("unit tests passed, and " ++
                "`{s}` did not say how many\n", .{command});
            if (tests == 0) return writer.print("no unit test ran: `{s}` found none\n", .{
                command,
            });
            return writer.print("{d} unit {s} passed\n", .{ tests, tests_word(tests) });
        }
        if (units.output_left > 0) {
            try writer.print("... {d} bytes before this are not shown\n", .{units.output_left});
        }
        try writer.writeAll(units.output);
        if (!std.mem.endsWith(u8, units.output, "\n") and units.output.len > 0) {
            try writer.writeAll("\n");
        }
        try writer.writeAll("unit tests failed: ");
        switch (units.end) {
            .exited => |code| try writer.print("`{s}` exited with {d}\n", .{ command, code }),
            .signal => |number| try writer.print("`{s}` was ended by signal {d}\n", .{
                command, number,
            }),
            .late => |timeout_ms| try writer.print("`{s}` was stopped after {d} seconds, the " ++
                "most it may take\n", .{ command, timeout_ms / std.time.ms_per_s }),
        }
    }
};

fn tests_word(count: u64) []const u8 {
    return if (count == 1) "test" else "tests";
}

/// Before every command of `check` that runs the project's code: the same
/// time zone and language on every machine, so that a page with a date on
/// it is the same page. UTC, as `at` is.
pub const environment = "export TZ=UTC LC_ALL=en_US.UTF-8; ";

/// `refused`: they could not be run, which is said on standard error.
pub const Said = enum { passed, failed, refused };

/// Run the project's tests of functions, and say on standard output how
/// they ended: the last line of its results. When tests were named they are
/// not run, which is said, as `all` is false. By the program that plays
/// the written tests, and by the CLI in a project that has none.
pub fn run_say(allocator: std.mem.Allocator, all: bool, language: Language) Said {
    var stdout = std.io.bufferedWriter(std.io.getStdOut().writer());
    const said = project_run(allocator, all, language, stdout.writer()) catch |err| {
        command_error.write(std.io.getStdErr().writer(), .units_failed, "the unit tests could " ++
            "not be run\n" ++
            "  = cause: {s}\n" ++
            "  = help: run the command by hand: it is the line `unit_tests` of .framework\n", .{
            @errorName(err),
        }) catch {};
        return .refused;
    };
    // As every line `check` prints: nobody may be reading.
    stdout.flush() catch {};
    return said;
}

fn project_run(
    allocator: std.mem.Allocator,
    all: bool,
    language: Language,
    writer: anytype,
) !Said {
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    if (!all) {
        try writer.writeAll("unit tests not run: `kissly check` with no test named runs them\n");
        return .passed;
    }
    const settings = project_settings.read(arena, std.io.getStdErr().writer()) catch {
        return .refused;
    };
    const command = (if (settings) |*found| found.unit_tests() else null) orelse {
        try writer.print("no unit tests: .framework names no command for them. " ++
            "For those beside your functions, add `unit_tests = {s}`\n", .{switch (language) {
            .typescript => command_example,
            .zig => command_example_zig,
            .rust => command_example_rust,
        }});
        return .passed;
    };
    const units = try run(arena, environment, command, timeout_ms_default);
    try units.write(writer, command);
    return if (units.passed()) .passed else .failed;
}

/// The last line of a `check`, on standard error, whatever it found: who reads
/// only the end of what it said is told what it came to, as the exit code says
/// it to a program. What went wrong is said above, where it was found.
pub fn verdict_say(said: Said) void {
    std.io.getStdErr().writeAll(verdict(said)) catch {};
}

pub fn verdict(said: Said) []const u8 {
    return switch (said) {
        .passed => "check passed\n",
        .failed => "check failed: what went wrong is said above\n",
        .refused => "check refused: what to correct is said above\n",
    };
}

/// The command run to its end, or to `timeout_ms`. `before` is what is
/// said ahead of it to the shell. What is returned is the arena's.
pub fn run(
    arena: std.mem.Allocator,
    before: []const u8,
    command: []const u8,
    timeout_ms: u32,
) !Units {
    assert(command.len > 0);
    assert(timeout_ms > 0);
    var variables = try secrets.project_environment(arena);
    // The bucket's key is the server's.
    variables.remove(pack_start.env_key_id);
    variables.remove(pack_start.env_secret);
    try HandlersProcess.reaper_become();

    // Both of its outputs are one, in the order they were written.
    const script = try std.mem.concat(arena, u8, &.{ "exec 2>&1; ", before, command });
    var child = std.process.Child.init(&.{ "sh", "-c", script }, arena);
    child.env_map = &variables;
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    // Zero: a group of its own, numbered by its pid.
    child.pgid = 0;
    Stopped.install();
    defer Stopped.remove();

    try child.spawn();
    Stopped.group.store(child.id, .release);

    const tail = try arena.create(Tail);
    tail.* = .{};
    const ended = output_read(&child, tail, timeout_ms) catch |err| {
        _ = group_end(&child) catch {};
        return err;
    };
    const term = try group_end(&child);
    const output = try tail.text(arena);
    return .{
        .end = if (!ended) .{ .late = timeout_ms } else switch (term) {
            .Exited => |code| .{ .exited = code },
            .Signal, .Stopped, .Unknown => |number| .{ .signal = number },
        },
        .tests = tests_count(output),
        .output = output,
        .output_left = tail.total - output.len,
    };
}

/// Nothing of the command's group is left when this returns.
fn group_end(child: *std.process.Child) !std.process.Child.Term {
    const leader = child.id;
    HandlersProcess.group_kill(leader);
    // Before the wait: after it the number may be another's.
    Stopped.group.store(0, .release);
    const term = child.wait();
    HandlersProcess.group_reap(leader);
    return term;
}

/// Read what it prints until it ended. False when its time was over.
fn output_read(child: *std.process.Child, tail: *Tail, timeout_ms: u32) !bool {
    const file = child.stdout.?;
    var timer = try std.time.Timer.start();
    var doing = working.Step.begin(.{
        .doing = "running the tests of your functions",
        .did = null,
    });
    defer doing.end();

    var ended = false;
    while (true) {
        doing.say_due();
        const elapsed_ms = timer.read() / std.time.ns_per_ms;
        if (elapsed_ms >= timeout_ms) return ended;
        // Ended: what is in the pipe is read, and no more is waited for.
        const wait_ms = if (ended) 0 else @min(look_ms, timeout_ms - elapsed_ms);
        var fds = [_]std.posix.pollfd{.{
            .fd = file.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try std.posix.poll(&fds, @intCast(wait_ms)) == 0) {
            if (ended) return true;
            ended = leader_ended(child.id);
            continue;
        }
        var buffer: [4096]u8 = undefined;
        const count = try file.read(&buffer);
        if (count > 0) {
            tail.add(buffer[0..count]);
            continue;
        }
        // Its output is closed, and it may run on.
        while (!leader_ended(child.id)) {
            if (timer.read() / std.time.ns_per_ms >= timeout_ms) return false;
            std.time.sleep(std.time.ns_per_ms);
        }
        return true;
    }
}

/// Whether the command itself ended. It is not reaped by the question
/// (`WNOWAIT`): until it is, its number is its group's and no other's.
fn leader_ended(leader: std.posix.pid_t) bool {
    // Elsewhere the wait after its output is closed says it.
    if (builtin.os.tag != .linux) return true;
    const linux = std.os.linux;
    var info: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    const flags = linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT;
    return switch (linux.E.init(linux.waitid(.PID, leader, &info, flags))) {
        .SUCCESS => info.fields.common.first.piduid.pid == leader,
        .INTR => false,
        // Our own child, not waited for yet.
        else => unreachable,
    };
}

/// The last `output_kept_max` bytes.
const Tail = struct {
    ring: [output_kept_max]u8 = undefined,
    total: u64 = 0,

    fn add(tail: *Tail, bytes: []const u8) void {
        for (bytes) |byte| {
            tail.ring[@intCast(tail.total % output_kept_max)] = byte;
            tail.total += 1;
        }
    }

    /// In their order; from the first whole line, when some were let go.
    fn text(tail: *const Tail, arena: std.mem.Allocator) ![]const u8 {
        if (tail.total <= output_kept_max) {
            return arena.dupe(u8, tail.ring[0..@intCast(tail.total)]);
        }
        const start: usize = @intCast(tail.total % output_kept_max);
        const kept = try std.mem.concat(arena, u8, &.{ tail.ring[start..], tail.ring[0..start] });
        const line_end = std.mem.indexOfScalar(u8, kept, '\n') orelse return kept;
        return kept[line_end + 1 ..];
    }
};

/// How many tests ran, from the last line that says it as Node's test
/// tool does, `# tests 12` or `ℹ tests 12`, as Zig's, `All 12 tests
/// passed.`, or as Rust's, `test result: ok. 12 passed; 0 failed; ...`.
/// Null when none does: another tool's, of which we say that we do not
/// know.
fn tests_count(output: []const u8) ?u64 {
    var found: ?u64 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        for ([_][]const u8{ "# tests ", "ℹ tests " }) |start| {
            if (!std.mem.startsWith(u8, line, start)) continue;
            const number = std.mem.trimRight(u8, line[start.len..], " \r");
            found = std.fmt.parseInt(u64, number, 10) catch continue;
        }
        const result = "test result: ok. ";
        if (std.mem.startsWith(u8, line, result)) {
            const rest = line[result.len..];
            const close = std.mem.indexOf(u8, rest, " passed; ") orelse continue;
            found = std.fmt.parseInt(u64, rest[0..close], 10) catch continue;
        }
        const end = " tests passed.";
        if (std.mem.startsWith(u8, line, "All ") and std.mem.endsWith(u8, line, end)) {
            const number = line["All ".len .. line.len - end.len];
            found = std.fmt.parseInt(u64, number, 10) catch continue;
        }
    }
    return found;
}

/// `check` stopped while the command runs, by Ctrl-C or a build machine:
/// the terminal's signal does not reach a group of its own, so the group
/// is killed here, and then `check` ends as it would have.
const Stopped = struct {
    var group = std.atomic.Value(std.posix.pid_t).init(0);
    const signals = [_]u6{ std.posix.SIG.INT, std.posix.SIG.TERM, std.posix.SIG.HUP };

    /// What each signal did before.
    var before: [signals.len]std.posix.Sigaction = undefined;

    fn install() void {
        assert(group.load(.acquire) == 0);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = on_signal },
            .mask = std.posix.empty_sigset,
            .flags = std.posix.SA.RESETHAND,
        };
        for (signals, &before) |signal, *old| {
            std.posix.sigaction(signal, &action, old);
            // Not to be stopped by it, as under `nohup`: left so.
            if (old.handler.handler == std.posix.SIG.IGN) std.posix.sigaction(signal, old, null);
        }
    }

    fn remove() void {
        assert(group.load(.acquire) == 0);
        for (signals, &before) |signal, *old| std.posix.sigaction(signal, old, null);
    }

    fn on_signal(signal: c_int) callconv(.c) void {
        const leader = group.load(.acquire);
        if (leader > 0) std.posix.kill(-leader, std.posix.SIG.KILL) catch {};
        // The default again (`RESETHAND`): it ends this process once the
        // handler returns.
        std.posix.raise(@intCast(signal)) catch {};
    }
};

const testing = std.testing;

fn run_expect(timeout_ms: u32, command: []const u8, expected: []const u8) !Units {
    const units = try run(testing_arena.allocator(), "export TZ=UTC; ", command, timeout_ms);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    try units.write(text.writer(testing_arena.allocator()), "node t");
    try testing.expectEqualStrings(expected, text.items);
    return units;
}

var testing_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
const testing_timeout_ms = 60 * std.time.ms_per_s;

test "units: how the command ended is one line, and a failure shows what it printed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer _ = testing_arena.reset(.free_all);

    const long = testing_timeout_ms;
    _ = try run_expect(long, "echo \"# tests 12\"; echo x >&2", "12 unit tests passed\n");
    _ = try run_expect(long, "echo 'ℹ tests 1'", "1 unit test passed\n");
    _ = try run_expect(long, "echo 'All 4 tests passed.' >&2", "4 unit tests passed\n");
    _ = try run_expect(long, "echo 'test result: ok. 3 passed; 0 failed; 1 ignored; 0 " ++
        "measured; 0 filtered out; finished in 0.00s'", "3 unit tests passed\n");
    _ = try run_expect(long, "echo '# tests 0'", "no unit test ran: `node t` found none\n");
    _ = try run_expect(long, "true", "unit tests passed, and `node t` did not say how many\n");
    _ = try run_expect(long, "echo '# tests 3'; echo $TZ >&2; printf last; exit 3", "# tests 3\n" ++
        "UTC\nlast\nunit tests failed: `node t` exited with 3\n");
    _ = try run_expect(long, "kill -KILL $$", "unit tests failed: `node t` was ended by signal " ++
        "9\n");
    // Its input is empty, and not the terminal's.
    _ = try run_expect(long, "cat; exit 1", "unit tests failed: `node t` exited with 1\n");
}

test "units: the command named for a language is the one its new project names" {
    defer _ = testing_arena.reset(.free_all);

    const arena = testing_arena.allocator();
    for ([_]struct { []const u8, []const u8 }{
        .{ "ts", command_example },
        .{ "zig", command_example_zig },
        .{ "rust", command_example_rust },
    }) |case| {
        const folder, const command = case;
        const path = try std.fmt.allocPrint(arena, "templates/{s}/dot-framework", .{folder});
        const settings = try std.fs.cwd().readFileAlloc(arena, path, 1 << 16);
        const line = try std.fmt.allocPrint(arena, "unit_tests = {s}\n", .{command});
        try testing.expectEqual(1, std.mem.count(u8, settings, line));
    }
}

test "units: over its time, the command and what it started are killed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer _ = testing_arena.reset(.free_all);

    const arena = testing_arena.allocator();
    const units = try run(arena, "", "sleep 600 & echo $!; wait", 1000);
    var text: std.ArrayListUnmanaged(u8) = .empty;
    try units.write(text.writer(arena), "node t");
    const started = units.output;
    try testing.expectEqualStrings("unit tests failed: `node t` was stopped after 1 seconds, " ++
        "the most it may take\n", text.items[started.len..]);
    // What it started is ended and waited for: no process has its number.
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, started, "\n"), 10);
    try testing.expectError(error.ProcessNotFound, std.posix.kill(pid, 0));
}

test "units: what is left running does not hold it, and is killed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer _ = testing_arena.reset(.free_all);

    // It holds the output open.
    _ = try run_expect(testing_timeout_ms, "sleep 600 & echo '# tests 2'", "2 unit tests passed\n");
}

test "units: the last of a long output is kept, from a whole line" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer _ = testing_arena.reset(.free_all);

    const arena = testing_arena.allocator();
    const command = "i=0; while [ $i -lt 5000 ]; do echo line $i; i=$((i+1)); done; exit 1";
    const units = try run(arena, "", command, testing_timeout_ms);
    try testing.expect(units.output.len <= output_kept_max);
    try testing.expect(units.output.len > output_kept_max - 16);
    try testing.expect(std.mem.startsWith(u8, units.output, "line "));
    try testing.expect(std.mem.endsWith(u8, units.output, "\nline 4999\n"));
    // 10 numbers of one digit, 90 of two, 900 of three, 4,000 of four.
    const printed = 5000 * "line \n".len + 10 + 90 * 2 + 900 * 3 + 4000 * 4;
    try testing.expectEqual(printed, units.output.len + units.output_left);
}
