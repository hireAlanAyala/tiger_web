//! `panic.zig` in a child process: that it stops, soon, and what it
//! says. On aarch64 Linux the first two are what Zig 0.14.1's own
//! handler fails (`std.debug.defaultPanic` never ends there); CI runs
//! them on such a machine (`test-arm64`).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const posix = std.posix;

const panic_bounded = @import("panic.zig");

const Stop = enum {
    panics,
    faults,
    panics_twice,
    stack_broken,
    nobody_reads,
    lock_held,
    lock_needed,

    /// What the child's panic is given. A test of the bound has the
    /// server's own. A test of what is written has more: the server's
    /// may cut a trace on a slow machine, as it is meant to, and no
    /// test can be sure of a machine. Under kcov on CI's one was cut:
    /// kcov writes its report every five seconds, and what it traces
    /// waits meanwhile (4 s on a workstation).
    fn write_max_s(how: Stop) u32 {
        return switch (how) {
            .nobody_reads, .lock_needed => panic_bounded.write_max_s,
            .panics, .faults, .panics_twice, .stack_broken, .lock_held => 120,
        };
    }
};

/// The most a child is given past its bound, on a busy machine.
const child_late_max_s = 25;

/// A child stopped by the bound took it, less what a clock may be off.
const bound_ms_min = panic_bounded.write_max_s * std.time.ms_per_s - 100;

const Stopped = struct {
    status: u32,
    ms: u64,
    said: []const u8,

    fn print(stopped: *const Stopped) void {
        const head = stopped.said[0..@min(stopped.said.len, 8192)];
        std.debug.print("status {d} after {d} ms, said:\n{s}\n", .{
            stopped.status,
            stopped.ms,
            head,
        });
    }

    fn aborted(stopped: *const Stopped) !void {
        errdefer stopped.print();
        try testing.expect(posix.W.IFSIGNALED(stopped.status));
        try testing.expectEqual(@as(u32, posix.SIG.ABRT), posix.W.TERMSIG(stopped.status));
    }
};

fn stop(how: Stop, buffer: []u8) !Stopped {
    const pipe = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(pipe[0]);

    const child_max_ms = (how.write_max_s() + child_late_max_s) * std.time.ms_per_s;
    var timer = try std.time.Timer.start();
    const child = try posix.fork();
    if (child == 0) child_run(how, pipe[1]);
    posix.close(pipe[1]);

    var said: usize = 0;
    var status: ?u32 = null;
    while (status == null) {
        if (timer.read() > @as(u64, child_max_ms) * std.time.ns_per_ms) {
            try posix.kill(child, posix.SIG.KILL);
            _ = posix.waitpid(child, 0);
            const head = buffer[0..@min(said, 4096)];
            std.debug.print("{s}: it did not stop in {d} ms, and said:\n{s}\n", .{
                @tagName(how),
                child_max_ms,
                head,
            });
            return error.ChildDidNotStop;
        }
        // What does not fit is read and let go: a child that waited for
        // its reader would be stopped by the bound.
        if (how != .nobody_reads) said += read_some(pipe[0], buffer[said..]);
        const result = posix.waitpid(child, posix.W.NOHANG);
        if (result.pid == child) status = result.status else std.time.sleep(std.time.ns_per_ms);
    }
    const ms = timer.read() / std.time.ns_per_ms;
    while (true) {
        const more = read_some(pipe[0], buffer[said..]);
        if (more == 0) break;
        said += more;
    }
    return .{ .status = status.?, .ms = ms, .said = buffer[0..said] };
}

fn read_some(fd: posix.fd_t, buffer: []u8) usize {
    var dropped: [4096]u8 = undefined;
    if (buffer.len > 0) return posix.read(fd, buffer) catch 0;
    _ = posix.read(fd, &dropped) catch {};
    return 0;
}

fn child_run(how: Stop, stderr: posix.fd_t) noreturn {
    child_prepare(how, stderr) catch posix.exit(1);
    outer(how, 3);
    posix.exit(0);
}

fn child_prepare(how: Stop, stderr: posix.fd_t) !void {
    try posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 });
    try posix.dup2(stderr, posix.STDERR_FILENO);
    if (how == .nobody_reads) {
        // Full already; then a write waits.
        while (true) _ = posix.write(posix.STDERR_FILENO, "x" ** 4096) catch break;
        while (true) _ = posix.write(posix.STDERR_FILENO, "x") catch break;
        // As a program that was started with every signal blocked.
        var all: posix.sigset_t = std.mem.zeroes(posix.sigset_t);
        @memset(std.mem.asBytes(&all), 0xff);
        posix.sigprocmask(posix.SIG.SETMASK, &all, null);
    }
    const flags = try posix.fcntl(posix.STDERR_FILENO, posix.F.GETFL, 0);
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    _ = try posix.fcntl(posix.STDERR_FILENO, posix.F.SETFL, flags & ~@as(usize, nonblock));
    panic_bounded.write_max_tests_s = how.write_max_s();
    panic_bounded.faults_install();
    if (how == .lock_held or how == .lock_needed) {
        const holder = try std.Thread.spawn(.{}, lock_hold, .{});
        holder.detach();
        while (!lock_is_held.load(.acquire)) std.time.sleep(std.time.ns_per_ms);
    }
}

var lock_is_held: std.atomic.Value(bool) = .init(false);

/// The lock Zig's own handler and `std.debug.print` take, on another
/// thread (its own may take it again), and never given back.
fn lock_hold() void {
    std.debug.lockStdErr();
    lock_is_held.store(true, .release);
    while (true) std.time.sleep(std.time.ns_per_s);
}

/// Two functions whose names are looked for in the trace. Each has a way
/// out before its panic, as most do, so that the panic is laid out after
/// the epilogue.
noinline fn outer(how: Stop, count: u32) void {
    if (count == 0) return;
    inner(how, count - 1);
    std.mem.doNotOptimizeAway(count);
}

noinline fn inner(how: Stop, count: u32) void {
    if (count == 9) return;
    switch (how) {
        .panics, .nobody_reads, .lock_held => panic_bounded.panic.call("the words", null),
        .lock_needed => {
            // What `panic` writes needs no lock. In its place a handler
            // that does, behind the same bound.
            panic_bounded.write_start("the words");
            std.debug.defaultPanic("the words", null);
        },
        .faults => {
            const nowhere: *allowzero volatile u32 = @ptrFromInt(count & 0);
            nowhere.* = count;
        },
        .panics_twice => {
            panic_bounded.writing.store(true, .seq_cst);
            panic_bounded.panic.call("the words", null);
        },
        .stack_broken => {
            // A caller's frame where there is no memory.
            const frame: *volatile usize = @ptrFromInt(@frameAddress());
            frame.* = std.math.maxInt(usize) - 15;
            panic_bounded.panic.call("the words", null);
        },
    }
    std.mem.doNotOptimizeAway(count);
}

/// The words, then the two functions, the inner first and each once.
fn trace_expect(stopped: *const Stopped, words: []const u8) !void {
    errdefer stopped.print();
    const said = stopped.said;
    // This handler's own, whole: a panic in it would be written by Zig's,
    // which is this binary's, and name the functions too.
    try testing.expect(std.mem.startsWith(u8, said, "thread "));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, said, "\nthread "));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "\nstack: 0x"));
    const at_words = std.mem.indexOf(u8, said, words) orelse return error.WordsMissing;
    const at_inner = std.mem.indexOf(u8, said, " in inner (") orelse return error.InnerMissing;
    const at_outer = std.mem.indexOf(u8, said, " in outer (") orelse return error.OuterMissing;
    try testing.expect(at_words < at_inner);
    try testing.expect(at_inner < at_outer);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, " in inner ("));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, " in outer ("));
}

test "panic: it stops, and names the functions it was called through" {
    var buffer: [64 * 1024]u8 = undefined;
    const stopped = try stop(.panics, &buffer);
    try stopped.aborted();
    try trace_expect(&stopped, "panic: the words\n");
}

test "panic: a fault stops, and names the functions it was called through" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [64 * 1024]u8 = undefined;
    const stopped = try stop(.faults, &buffer);
    try stopped.aborted();
    try trace_expect(&stopped, "segmentation fault at address 0x0\n");
}

test "panic: one while one is written is said in a line, and stops" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const line = "stopped by another panic while writing one: ";
    var buffer: [64 * 1024]u8 = undefined;
    const twice = try stop(.panics_twice, &buffer);
    try twice.aborted();
    errdefer twice.print();
    try testing.expectEqualStrings(line ++ "the words\n", twice.said);

    const broken = try stop(.stack_broken, &buffer);
    try broken.aborted();
    errdefer broken.print();
    try testing.expect(std.mem.indexOf(u8, broken.said, "panic: the words\n") != null);
    try testing.expect(std.mem.endsWith(u8, broken.said, line ++ "segmentation fault\n"));
}

test "panic: with nobody reading what it writes, the bound stops it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [64 * 1024]u8 = undefined;
    const stopped = try stop(.nobody_reads, &buffer);
    try stopped.aborted();
    errdefer stopped.print();
    // By the bound, and no sooner: it did wait.
    try testing.expect(stopped.ms >= bound_ms_min);
}

test "panic: a lock another thread holds does not keep it, and the bound stops one it would" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [64 * 1024]u8 = undefined;
    const held = try stop(.lock_held, &buffer);
    try held.aborted();
    try trace_expect(&held, "panic: the words\n");

    const needed = try stop(.lock_needed, &buffer);
    try needed.aborted();
    errdefer needed.print();
    try testing.expectEqualStrings("", needed.said);
    try testing.expect(needed.ms >= bound_ms_min);
}

test "panic: a walk of the stack ends, whatever the frames point at" {
    // Each frame: its caller's, and the address to return to.
    var frames: [2 * panic_bounded.frames_max][2]usize = undefined;
    for (&frames, 0..) |*frame, index| {
        frame.* = .{ @intFromPtr(&frames) + (index + 1) * @sizeOf([2]usize), 0x1000 + index };
    }
    const Case = struct { caller: usize, count: usize };
    const cases = [_]Case{
        .{ .caller = @intFromPtr(&frames[3]), .count = 4 }, // Its own.
        .{ .caller = @intFromPtr(&frames[0]), .count = 4 }, // One below: a circle.
        .{ .caller = 0, .count = 4 }, // The last.
        .{ .caller = @intFromPtr(&frames[4]) + 1, .count = 4 }, // No frame.
        .{ .caller = @intFromPtr(&frames[4]), .count = panic_bounded.frames_max },
    };
    for (cases) |case| {
        frames[3][0] = case.caller;
        var stack: panic_bounded.Stack = .{};
        stack.walk(@intFromPtr(&frames));
        try testing.expectEqual(case.count, stack.count);
        for (stack.addresses[0..stack.count], 0..) |address, index| {
            try testing.expectEqual(0x1000 + index, address);
        }
    }
}
