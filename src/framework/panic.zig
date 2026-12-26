//! A program that panics stops. A root file that says
//!
//!     pub const panic = @import("framework/panic.zig").panic;
//!
//! and calls `faults_install` first thing in `main` writes a panic, or a
//! fault (SIGSEGV and its kind), and aborts, whatever its stack holds
//! and whoever reads its standard error.
//!
//! Zig 0.14.1's own handler does not promise that. On aarch64 Linux it
//! can write one frame of its trace without end: its unwinder leaves
//! where a frame starts out of what `DW_CFA_restore_state` restores
//! (std/debug/SelfInfo.zig, `remember_state`), so a function whose panic
//! is laid out after its epilogue is taken for its callee again and
//! again. A server then holds its port and its database's lock, and
//! answers nobody. On any machine it waits for good when its standard
//! error is a pipe nobody reads.
//!
//! Two things stop it here. The trace cannot go on: it is of the frame
//! pointers, at most `frames_max`, each above the last. And the kernel is
//! asked for a signal first (alarm(2)), whose handler aborts: it holds
//! for what no bound in this file covers, a lock taken and never given
//! back, a write that waits, a file that does not answer. TigerBeetle
//! has neither: its release is stripped, and Zig's handler then writes
//! the message alone and walks nothing (`strip_root_module`, its
//! build.zig). A user's server is not: its trace is what a failure in
//! production is found by.
//!
//! Until it ends the server holds its port and its database's lock, and
//! its sidecars run on; a start beside it is refused, as beside any
//! running server. SIGTERM does not hurry it: a server with sidecars
//! only notes the signal, for a loop that no longer turns (`main.zig`,
//! `stop_signals_install`). The bound ends all of it, so nothing here
//! answers the signal. The measurements, and what goes when Zig is
//! upgraded: docs/internal/decision-panic-stops.md.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;

/// How long the panic is given to be written, in seconds. Measured from
/// the request that panics to the server's end, on aarch64: the slowest
/// of 4,800 servers took 2.2 s built for production and, of 4,000, 4.7 s
/// built for Debug, eight at once on four cores; most of it is reading
/// the debug information, once. A slower machine loses the end of the
/// trace, its functions and lines, and never the addresses, which are
/// written before the program's file is read.
pub const write_max_s = 5;

/// The bound a test's child runs with. Only a test can change it, to
/// look at a whole trace on a machine of any speed: outside a test
/// binary there is nothing here to set.
pub var write_max_tests_s: if (builtin.is_test) u32 else void =
    if (builtin.is_test) write_max_s else {};

/// The deepest stack the server has is about 25. What is past the bound
/// is not written.
pub const frames_max = 64;

const linux_handled = builtin.os.tag == .linux and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);

extern "c" fn alarm(seconds: c_uint) c_uint;

pub const panic = std.debug.FullPanic(panicked);

fn panicked(message: []const u8, first_address: ?usize) noreturn {
    @branchHint(.cold);
    write_start(message);
    const stderr = std.io.getStdErr().writer();
    stderr.print("thread {d} panic: {s}\n", .{ std.Thread.getCurrentId(), message }) catch
        posix.abort();
    if (@errorReturnTrace()) |trace| std.debug.dumpStackTrace(trace.*);

    var stack: Stack = .{};
    stack.walk(@frameAddress());
    stack.start_at(first_address orelse @returnAddress());
    stack.write_or_say(stderr);
    posix.abort();
}

pub var writing: std.atomic.Value(bool) = .init(false);

/// The bound, before anything that may wait. A panic or a fault while
/// one is written, on this thread or another, is said in a line and
/// ends the program there.
pub fn write_start(message: []const u8) void {
    if (writing.swap(true, .seq_cst)) {
        const said = "stopped by another panic while writing one: ";
        for ([_][]const u8{ said, message, "\n" }) |part| {
            _ = posix.write(posix.STDERR_FILENO, part) catch {};
        }
        posix.abort();
    }
    const action: posix.Sigaction = .{
        .handler = .{ .handler = write_ended },
        .mask = posix.empty_sigset,
        .flags = 0,
    };
    posix.sigaction(posix.SIG.ALRM, &action, null);
    // A program is started with the signals blocked that were blocked
    // in what started it.
    if (builtin.os.tag == .linux) {
        var mask = posix.empty_sigset;
        std.os.linux.sigaddset(&mask, posix.SIG.ALRM);
        posix.sigprocmask(posix.SIG.UNBLOCK, &mask, null);
    }
    _ = alarm(if (builtin.is_test) write_max_tests_s else write_max_s);
}

/// Not the signal's default action: that would end the program as if by
/// a stranger's SIGALRM, and not at all as process 1 of a container.
fn write_ended(signal: i32) callconv(.c) void {
    assert(signal == posix.SIG.ALRM);
    posix.abort();
}

/// Return addresses, the innermost first.
pub const Stack = struct {
    addresses: [frames_max]usize = undefined,
    count: usize = 0,
    /// Where what is written starts (`start_at`).
    first: usize = 0,

    /// Follow the frame pointers up from `frame`. Every function that
    /// calls another keeps one: x86-64 and aarch64 Zig, and the C that
    /// Zig compiles. The stack grows down, so a caller's frame is above
    /// its callee's: the first that is not ends the walk. One that
    /// points at no memory is a fault, which ends the program
    /// (`write_start`).
    pub fn walk(stack: *Stack, frame_first: usize) void {
        var frame = frame_first;
        while (stack.count < frames_max) {
            if (frame == 0 or !std.mem.isAligned(frame, @alignOf(usize))) break;
            const record: *const [2]usize = @ptrFromInt(frame);
            if (record[1] == 0) break;
            stack.addresses[stack.count] = record[1];
            stack.count += 1;
            if (record[0] <= frame) break;
            frame = record[0];
        }
        assert(stack.count <= frames_max);
    }

    /// Leave out what is below `address`, the panic's own functions;
    /// nothing, when it is not there.
    fn start_at(stack: *Stack, address: usize) void {
        const addresses = stack.addresses[0..stack.count];
        stack.first = std.mem.indexOfScalar(usize, addresses, address) orelse 0;
    }

    /// A trace that ends early with no such line was cut by the bound.
    fn write_or_say(stack: *const Stack, stderr: anytype) void {
        stack.write(stderr) catch |err| {
            stderr.print("the trace could not be written: {s}\n", .{@errorName(err)}) catch {};
        };
    }

    /// The addresses first, which needs nothing but the write; then
    /// their functions and lines, which reads the program's own file.
    fn write(stack: *const Stack, stderr: anytype) !void {
        const addresses = stack.addresses[stack.first..stack.count];
        try stderr.writeAll("stack:");
        for (addresses) |address| try stderr.print(" 0x{x}", .{address});
        try stderr.writeAll("\n");

        if (builtin.strip_debug_info) return;
        const debug_info = try std.debug.getSelfDebugInfo();
        const tty = std.io.tty.detectConfig(std.io.getStdErr());
        for (addresses) |address| {
            // The call, not what follows it: that may be another
            // function's, after a call that does not return.
            try std.debug.printSourceAtAddress(debug_info, stderr, address -| 1, tty);
        }
    }
};

const faults = [_]u6{ posix.SIG.SEGV, posix.SIG.ILL, posix.SIG.BUS, posix.SIG.FPE };

/// A fault does not go through `panic`: Zig's start gives it a handler
/// of its own, with the same unwinder. Take its place. Other systems
/// than Linux keep Zig's: macOS's follows the frame pointers already.
pub fn faults_install() void {
    if (!linux_handled) return;
    const action: posix.Sigaction = .{
        .handler = .{ .sigaction = faulted },
        .mask = posix.empty_sigset,
        // Once: a fault in the handler is the kernel's to end.
        .flags = posix.SA.SIGINFO | posix.SA.RESETHAND,
    };
    for (faults) |signal| posix.sigaction(signal, &action, null);
}

fn faulted(
    signal: i32,
    info: *const posix.siginfo_t,
    context_unaligned: ?*anyopaque,
) callconv(.c) noreturn {
    const name = switch (signal) {
        posix.SIG.SEGV => "segmentation fault",
        posix.SIG.ILL => "illegal instruction",
        posix.SIG.BUS => "bus error",
        posix.SIG.FPE => "arithmetic exception",
        else => unreachable,
    };
    write_start(name);
    const stderr = std.io.getStdErr().writer();
    const at = @intFromPtr(info.fields.sigfault.addr);
    stderr.print("thread {d}: {s} at address 0x{x}\n", .{
        std.Thread.getCurrentId(),
        name,
        at,
    }) catch posix.abort();

    // "Some kernels don't align `ctx_ptr` properly" (std/debug.zig).
    const context: *align(1) const posix.ucontext_t = @ptrCast(context_unaligned.?);
    var stack: Stack = .{};
    const frame = switch (builtin.cpu.arch) {
        .x86_64 => frame: {
            const registers = &context.mcontext.gregs;
            // The instruction itself: `write` takes one from each.
            stack.addresses[0] = registers[posix.REG.RIP] +| 1;
            stack.count = 1;
            break :frame registers[posix.REG.RBP];
        },
        .aarch64 => frame: {
            stack.addresses[0] = context.mcontext.pc +| 1;
            stack.count = 1;
            break :frame context.mcontext.regs[29];
        },
        else => comptime unreachable,
    };
    stack.walk(frame);
    stack.write_or_say(stderr);
    posix.abort();
}
