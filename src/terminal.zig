//! What a person sees: the same lines that a pipe is given, coloured
//! (`terminal_paint.zig`), and under them, while a step takes long, one that
//! says which it is and for how long.
//!
//! Every command but `start` is run so when it writes to a terminal. This
//! process becomes two at its very beginning (`show`): the one that goes on is
//! the command, and what it and every program it starts say goes into a pipe.
//! The other reads the pipe and draws. So nothing that writes a line anywhere
//! has to know what is on the screen: not the build, the server `check`
//! becomes, npm or the compiler. And none of them is at a terminal: a pipe is
//! what they all write to, here as in CI, and there is one form of every
//! text. When the command's output is no terminal, there is one process and
//! nothing of this file runs.
//!
//! The two are one command to whoever started it: its exit code is the
//! command's, a signal sent to it is sent on, and a command ended by a signal
//! is an end by that signal. A Ctrl-C the terminal sends to both; the one
//! that draws waits for the other.
//!
//! What is drawn and wiped again is only ever the last line or two, below
//! everything that was said: what was said stays, and can be scrolled to.

const std = @import("std");
const builtin = @import("builtin");
const stdx = @import("stdx");
const paint = @import("terminal_paint.zig");
const working = @import("working.zig");
const assert = std.debug.assert;
const posix = std.posix;
const Style = paint.Style;

/// A step shorter than this is not drawn: it would be a flicker.
const live_after_ns = 300 * std.time.ns_per_ms;
/// How often the line of a step is drawn again.
const frame_ms = 100;
/// One shorter than this leaves no line behind it.
const kept_after_ns = std.time.ns_per_s;
/// What an action prints without an end to its line is shown after this.
const partial_after_ns = 100 * std.time.ns_per_ms;
/// Where the times end, on a screen that is wide enough: near what they are
/// the times of.
const columns_max = 72;
const columns_min = 20;
/// On a narrower one the terminal breaks the lines: by words there would be
/// one in each.
const wrapped_columns_min = 40;
const line_size_max = 16 * 1024;

const spinner_unicode = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
const spinner_ascii = [_][]const u8{ "|", "/", "-", "\\" };

/// The screen, and what is on its last lines. Every function is given the
/// time and the writer, so that a test has neither a terminal nor a clock.
pub const Screen = struct {
    style: Style,
    /// What is said is a command's help.
    help: bool = false,
    columns: u16 = 80,

    /// The line that is being said, until its end comes.
    line: [line_size_max]u8 = undefined,
    line_size: usize = 0,
    /// A line with its colours, before it is broken.
    painted: [2 * line_size_max]u8 = undefined,
    line_since_ns: u64 = 0,
    /// The beginning of this line is on the screen already, as it was said.
    line_begun: bool = false,
    /// What is being read is a message about a step (`working.Message`).
    message: bool = false,

    step: ?Live = null,
    /// Said under it, for as long as it is there.
    aside: Text = .{},
    /// When what is going on began: the command, or `dev`'s newest save.
    begun_ns: u64 = 0,
    /// How many lines of the step are on the screen. The cursor is at the
    /// end of the last one.
    drawn: u2 = 0,
    frame: u32 = 0,

    const Live = struct {
        doing: Text,
        counted: Text = .{},
        since_ns: u64,
    };

    const Text = struct {
        buffer: [working.message_size_max]u8 = undefined,
        size: usize = 0,

        fn of(text: []const u8) Text {
            var kept: Text = .{};
            kept.size = @min(text.len, kept.buffer.len);
            stdx.copy_disjoint(.inexact, u8, &kept.buffer, text[0..kept.size]);
            return kept;
        }

        fn slice(text: *const Text) []const u8 {
            return text.buffer[0..text.size];
        }
    };

    /// What the command, or a program it started, said.
    pub fn take(screen: *Screen, writer: anytype, bytes: []const u8, now_ns: u64) !void {
        for (bytes) |byte| {
            if (byte == working.message_mark and !screen.message) {
                // Between two parts of a line, when two said at once.
                try screen.line_part_write(writer);
                screen.message = true;
                continue;
            }
            if (byte == '\n') {
                if (screen.message) {
                    screen.message = false;
                    const text = screen.line[0..screen.line_size];
                    screen.line_size = 0;
                    try screen.message_take(writer, text, now_ns);
                } else try screen.line_write(writer, now_ns);
                continue;
            }
            if (screen.line_size == screen.line.len) {
                // Longer than any line of ours: as it was said.
                if (screen.message) screen.line_size = 0 else try screen.line_part_write(writer);
            }
            if (screen.line_size == 0) screen.line_since_ns = now_ns;
            screen.line[screen.line_size] = byte;
            screen.line_size += 1;
        }
    }

    /// Nothing was said for a moment.
    pub fn idle(screen: *Screen, writer: anytype, now_ns: u64) !void {
        if (screen.line_size > 0 and !screen.message and
            now_ns -| screen.line_since_ns >= partial_after_ns)
        {
            try screen.line_part_write(writer);
        }
        try screen.draw(writer, now_ns);
    }

    /// Whether `idle` has anything to do before something is said.
    pub fn waits(screen: *const Screen) bool {
        return screen.step == null and screen.line_size == 0;
    }

    /// The command ended.
    pub fn end(screen: *Screen, writer: anytype) !void {
        try screen.wipe(writer);
        if (!screen.message) try screen.line_part_write(writer);
        screen.step = null;
        assert(screen.drawn == 0);
    }

    fn line_write(screen: *Screen, writer: anytype, now_ns: u64) !void {
        try screen.wipe(writer);
        const text = screen.line[0..screen.line_size];
        screen.line_size = 0;
        if (screen.line_begun) {
            screen.line_begun = false;
            try writer.writeAll(text);
        } else if (screen.help) {
            try paint.help_write(writer, screen.style, text);
        } else {
            try screen.line_painted_write(writer, text);
            if (paint.result_of(text)) |result| if (result.timed) {
                const column = 2 + text.len - result.skip;
                try screen.time_write(writer, column, screen.begun_ns, now_ns);
            };
        }
        try writer.writeByte('\n');
    }

    /// Broken by words when it is wider than the screen, and may be.
    fn line_painted_write(screen: *Screen, writer: anytype, text: []const u8) !void {
        const columns: usize = screen.columns;
        const indent = paint.indent_of(text) orelse 0;
        if (indent == 0 or text.len <= columns or columns < wrapped_columns_min) {
            return paint.line_write(writer, screen.style, text);
        }
        var painted = std.io.fixedBufferStream(&screen.painted);
        // One of more colours than any of ours has.
        paint.line_write(painted.writer(), screen.style, text) catch {
            return paint.line_write(writer, screen.style, text);
        };
        try paint.wrap_write(writer, painted.getWritten(), columns, indent);
    }

    /// What there is of a line, as it is.
    fn line_part_write(screen: *Screen, writer: anytype) !void {
        if (screen.line_size == 0) return;
        try screen.wipe(writer);
        try writer.writeAll(screen.line[0..screen.line_size]);
        screen.line_size = 0;
        screen.line_begun = true;
    }

    fn message_take(screen: *Screen, writer: anytype, text: []const u8, now_ns: u64) !void {
        // Ours, or what somebody printed by chance: then it is not shown.
        const message = working.Message.parse(text) orelse return;
        switch (message) {
            .begun => |doing| {
                try screen.wipe(writer);
                screen.step = .{ .doing = Text.of(doing), .since_ns = now_ns };
            },
            .counted => |counted| if (screen.step) |*step| {
                step.counted = Text.of(counted);
            },
            .ended => |did| {
                const step = screen.step orelse return;
                try screen.step_over(writer);
                if (now_ns -| step.since_ns < kept_after_ns or screen.line_begun) return;
                try paint.mark_write(writer, screen.style, .done);
                try writer.writeAll(did);
                try screen.time_write(writer, 2 + did.len, step.since_ns, now_ns);
                try writer.writeByte('\n');
            },
            .stopped => try screen.step_over(writer),
            .aside => |said| screen.aside = Text.of(said),
            .person => |said| {
                try screen.wipe(writer);
                try paint.write(writer, screen.style, .dim, said);
                try writer.writeByte('\n');
            },
            .restarted => screen.begun_ns = now_ns,
        }
    }

    fn step_over(screen: *Screen, writer: anytype) !void {
        try screen.wipe(writer);
        screen.step = null;
        screen.aside = .{};
    }

    /// Take the step's lines off the screen: the cursor is where they began.
    fn wipe(screen: *Screen, writer: anytype) !void {
        if (screen.drawn == 0) return;
        if (screen.drawn == 2) try writer.writeAll("\x1b[1A");
        try writer.writeAll("\r\x1b[J");
        screen.drawn = 0;
    }

    fn draw(screen: *Screen, writer: anytype, now_ns: u64) !void {
        const step = if (screen.step) |*step| step else return;
        // The end of a line is awaited, and the cursor is in its middle.
        if (screen.line_begun or screen.line_size > 0) return;
        if (now_ns -| step.since_ns < live_after_ns) return;
        try screen.wipe(writer);

        const spinner: []const []const u8 =
            if (screen.style.unicode) &spinner_unicode else &spinner_ascii;
        try paint.write(writer, screen.style, .cyan, spinner[screen.frame % spinner.len]);
        screen.frame +%= 1;
        try writer.writeByte(' ');

        var time_buffer: [16]u8 = undefined;
        const time = time_text(&time_buffer, now_ns -| step.since_ns, .whole);
        // What does not fit is cut: a line that wrapped could not be wiped.
        const room = screen.width() -| (2 + 2 + time.len);
        var column: usize = 2;
        const doing = cut(step.doing.slice(), room);
        try writer.writeAll(doing);
        column += doing.len;
        const counted = step.counted.slice();
        if (counted.len > 0 and doing.len + 2 + counted.len <= room) {
            try writer.writeAll("  ");
            try writer.writeAll(counted);
            column += 2 + counted.len;
        }
        try writer.writeByteNTimes(' ', screen.width() - column - time.len);
        try paint.write(writer, screen.style, .dim, time);
        screen.drawn = 1;
        if (screen.aside.size == 0) return;
        try writer.writeAll("\n  ");
        try paint.write(writer, screen.style, .dim, cut(
            screen.aside.slice(),
            screen.width() - 2,
        ));
        screen.drawn = 2;
    }

    /// The time since, at the right, after a line that is `column` wide.
    fn time_write(
        screen: *const Screen,
        writer: anytype,
        column: usize,
        since_ns: u64,
        now_ns: u64,
    ) !void {
        var buffer: [16]u8 = undefined;
        const time = time_text(&buffer, now_ns -| since_ns, .tenths);
        try writer.writeByteNTimes(' ', @max(2, screen.width() -| (column + time.len)));
        try paint.write(writer, screen.style, .dim, time);
    }

    /// One less than there are: after the last column some terminals have
    /// wrapped already, and some have not.
    fn width(screen: *const Screen) usize {
        return std.math.clamp(screen.columns -| 1, columns_min, columns_max);
    }
};

/// The beginning of `text` that fits in `columns`. What is cut is ours, and
/// ASCII; of another's no character is cut in two.
fn cut(text: []const u8, columns: usize) []const u8 {
    if (text.len <= columns) return text;
    var size = columns;
    while (size > 0 and (text[size] & 0xc0) == 0x80) size -= 1;
    return text[0..size];
}

/// `0.4s`, `12s`, `1m 04s`.
fn time_text(buffer: *[16]u8, duration_ns: u64, form: enum { tenths, whole }) []const u8 {
    const seconds = duration_ns / std.time.ns_per_s;
    if (form == .tenths and seconds < 10) {
        return std.fmt.bufPrint(buffer, "{d}.{d}s", .{
            seconds, duration_ns % std.time.ns_per_s / (100 * std.time.ns_per_ms),
        }) catch unreachable;
    }
    if (seconds < 60) return std.fmt.bufPrint(buffer, "{d}s", .{seconds}) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d}m {d:0>2}s", .{
        seconds / 60, seconds % 60,
    }) catch unreachable;
}

// =====================================================================
// The two processes
// =====================================================================

/// Called first of all, before a thread is made or a file is opened. At a
/// terminal this process draws from here on and never returns: what returns
/// is the command, in a process of its own. Otherwise it returns at once.
pub fn show(argv: []const [*:0]const u8) void {
    const plan = plan_read(argv) orelse return;
    // Two ends: whoever reads, and whoever says.
    const pipe = posix.pipe2(.{ .CLOEXEC = true }) catch return;
    const command = posix.fork() catch {
        // No process to spare: the command, and its plain lines.
        for (pipe) |end| posix.close(end);
        return;
    };
    if (command == 0) {
        command_begin(&plan, pipe);
        return;
    }
    posix.close(pipe[1]);
    const ended = draw(&plan, pipe[0], command);
    end_as(ended);
}

const Plan = struct {
    /// Which of the command's two outputs are the terminal.
    output: bool,
    errors: bool,
    style: Style,
    help: bool,

    fn terminal(plan: *const Plan) posix.fd_t {
        return if (plan.errors) posix.STDERR_FILENO else posix.STDOUT_FILENO;
    }
};

fn plan_read(argv: []const [*:0]const u8) ?Plan {
    const output = posix.isatty(posix.STDOUT_FILENO);
    const errors = posix.isatty(posix.STDERR_FILENO);
    if (!output and !errors) return null;
    const style = style_of(.{
        .TERM = posix.getenv("TERM"),
        .NO_COLOR = posix.getenv("NO_COLOR"),
        .LC_ALL = posix.getenv("LC_ALL"),
        .LC_CTYPE = posix.getenv("LC_CTYPE"),
        .LANG = posix.getenv("LANG"),
    }) orelse return null;
    const command = if (argv.len > 1) std.mem.span(argv[1]) else "";
    // A site's server: its log is as it is, and no process stands between it
    // and whoever watches over it.
    if (std.mem.eql(u8, command, "start")) return null;
    return .{
        .output = output,
        .errors = errors,
        .style = style,
        .help = help_asked(argv),
    };
}

fn help_asked(argv: []const [*:0]const u8) bool {
    if (argv.len < 2) return true;
    if (std.mem.eql(u8, std.mem.span(argv[1]), "help")) return true;
    for (argv[1..]) |argument_z| {
        const argument = std.mem.span(argument_z);
        // What follows is another program's (`benchmark`).
        if (std.mem.eql(u8, argument, "--")) return false;
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return true;
    }
    return false;
}

/// Null: a terminal that only takes lines, `TERM=dumb`, or that does not say
/// what it is. It is given what a pipe is.
fn style_of(environment: struct {
    TERM: ?[]const u8 = null,
    NO_COLOR: ?[]const u8 = null,
    LC_ALL: ?[]const u8 = null,
    LC_CTYPE: ?[]const u8 = null,
    LANG: ?[]const u8 = null,
}) ?Style {
    const term = environment.TERM orelse return null;
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) return null;
    // The first of them that is set says it (POSIX).
    const locale = for ([_]?[]const u8{
        environment.LC_ALL, environment.LC_CTYPE, environment.LANG,
    }) |maybe| {
        const value = maybe orelse continue;
        if (value.len > 0) break value;
    } else "";
    const utf8 = std.ascii.indexOfIgnoreCase(locale, "utf-8") != null or
        std.ascii.indexOfIgnoreCase(locale, "utf8") != null;
    return .{
        // https://no-color.org: set, and not empty.
        .colored = if (environment.NO_COLOR) |value| value.len == 0 else true,
        // Linux's own console has neither the marks nor the spinner.
        .unicode = utf8 and !std.mem.eql(u8, term, "linux"),
    };
}

/// In the command's process: what it says goes into the pipe.
fn command_begin(plan: *const Plan, pipe: [2]posix.fd_t) void {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        // Whoever draws is gone: the command ends as at the terminal's end.
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), posix.SIG.HUP, 0, 0, 0);
    }
    if (plan.output) posix.dup2(pipe[1], posix.STDOUT_FILENO) catch unreachable;
    if (plan.errors) posix.dup2(pipe[1], posix.STDERR_FILENO) catch unreachable;
    for (pipe) |end| posix.close(end);
    // Where the steps are said.
    if (plan.errors) working.relay();
}

/// Set before a handler can run.
var command_id: std.atomic.Value(posix.pid_t) = .init(0);
/// Written to when the command ended: a wait for what it says ends then, also
/// when a process it left behind holds the pipe open.
var wake_end: posix.fd_t = -1;

const signals_forwarded = [_]u6{ posix.SIG.INT, posix.SIG.TERM, posix.SIG.HUP, posix.SIG.QUIT };

fn on_signal(signal: i32, info: *const posix.siginfo_t, _: ?*anyopaque) callconv(.C) void {
    // Sent by a process to this one alone: the command is who it is for. The
    // terminal sends its own (a Ctrl-C) to both, and Linux says which it is:
    // elsewhere the command is sent that one twice.
    if (builtin.os.tag == .linux and info.code > 0) return;
    const command = command_id.load(.acquire);
    if (command > 0) posix.kill(command, @intCast(signal)) catch {};
}

fn on_child(_: c_int) callconv(.C) void {
    const errno = std.c._errno().*;
    defer std.c._errno().* = errno;

    _ = std.c.write(wake_end, "x", 1);
}

fn draw(plan: *const Plan, said: posix.fd_t, command: posix.pid_t) u32 {
    command_id.store(command, .release);
    const wake = posix.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch {
        // Nothing to wait by: what is said is passed on, to its end.
        return pass_on(plan, said, command);
    };
    wake_end = wake[1];
    for (signals_forwarded) |signal| posix.sigaction(signal, &.{
        .handler = .{ .sigaction = on_signal },
        .mask = posix.empty_sigset,
        .flags = posix.SA.SIGINFO | posix.SA.RESTART,
    }, null);
    posix.sigaction(posix.SIG.CHLD, &.{
        .handler = .{ .handler = on_child },
        .mask = posix.empty_sigset,
        .flags = posix.SA.NOCLDSTOP | posix.SA.RESTART,
    }, null);
    _ = posix.fcntl(said, posix.F.SETFL, @as(usize, @as(u32, @bitCast(
        posix.O{ .NONBLOCK = true },
    )))) catch unreachable;

    screen_run(plan, said, wake[0], command) catch {};
    // The terminal is gone, or the command is: its end is awaited.
    posix.close(said);
    return posix.waitpid(command, 0).status;
}

fn pass_on(plan: *const Plan, said: posix.fd_t, command: posix.pid_t) u32 {
    const terminal: std.fs.File = .{ .handle = plan.terminal() };
    var buffer: [4096]u8 = undefined;
    while (true) {
        const size = posix.read(said, &buffer) catch break;
        if (size == 0) break;
        terminal.writeAll(buffer[0..size]) catch break;
    }
    return posix.waitpid(command, 0).status;
}

fn screen_run(
    plan: *const Plan,
    said: posix.fd_t,
    woken: posix.fd_t,
    command: posix.pid_t,
) !void {
    const terminal: std.fs.File = .{ .handle = plan.terminal() };
    var buffered: std.io.BufferedWriter(16 * 1024, std.fs.File.Writer) = .{
        .unbuffered_writer = terminal.writer(),
    };
    const writer = buffered.writer();
    var timer = try std.time.Timer.start();
    const Kept = struct {
        // Not on the stack, for its line.
        var screen: Screen = undefined;
    };
    const screen = &Kept.screen;
    screen.* = .{ .style = plan.style, .help = plan.help };

    var over = false;
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        screen.columns = columns_read(terminal.handle);
        var polled = [_]posix.pollfd{
            .{ .fd = said, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = woken, .events = posix.POLL.IN, .revents = 0 },
        };
        // Once it ended, only what is there already is read.
        const wait_ms: i32 = if (over) 0 else if (screen.waits()) -1 else frame_ms;
        _ = try posix.poll(&polled, wait_ms);
        if (!over and polled[1].revents != 0) {
            over = ended_read(woken, command);
            continue;
        }
        const size = posix.read(said, &buffer) catch |err| switch (err) {
            error.WouldBlock => {
                if (over) break;
                try screen.idle(writer, timer.read());
                try buffered.flush();
                continue;
            },
            else => return err,
        };
        // Every process that could say something has ended.
        if (size == 0) break;
        try screen.take(writer, buffer[0..size], timer.read());
        try screen.idle(writer, timer.read());
        try buffered.flush();
    }
    try screen.end(writer);
    try buffered.flush();
}

/// Whether it was the command that ended: it is this process's only child.
/// It is not taken yet, so its number stays its own (`on_signal`).
fn ended_read(woken: posix.fd_t, command: posix.pid_t) bool {
    assert(command > 0);
    var buffer: [16]u8 = undefined;
    _ = posix.read(woken, &buffer) catch return false;
    return true;
}

fn columns_read(terminal: posix.fd_t) u16 {
    var size: posix.winsize = undefined;
    const result = posix.system.ioctl(terminal, posix.T.IOCGWINSZ, @intFromPtr(&size));
    if (posix.errno(result) != .SUCCESS or size.col == 0) return 80;
    return size.col;
}

/// End as the command did.
fn end_as(status: u32) noreturn {
    if (posix.W.IFEXITED(status)) posix.exit(posix.W.EXITSTATUS(status));
    const signal: u6 = @intCast(posix.W.TERMSIG(status));
    posix.sigaction(signal, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.empty_sigset,
        .flags = 0,
    }, null);
    // One dump of a fault is enough, and it is the command's.
    posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
    posix.kill(std.c.getpid(), signal) catch {};
    posix.exit(128 +| @as(u8, signal));
}

// =====================================================================
// Tests
// =====================================================================

/// A screen without colours, whose time a test sets.
const Shown = struct {
    screen: *Screen,
    text: std.ArrayList(u8),

    fn init(columns: u16) !Shown {
        const screen = try std.testing.allocator.create(Screen);
        screen.* = .{ .style = .{ .colored = false, .unicode = false }, .columns = columns };
        return .{ .screen = screen, .text = std.ArrayList(u8).init(std.testing.allocator) };
    }

    fn deinit(shown: *Shown) void {
        std.testing.allocator.destroy(shown.screen);
        shown.text.deinit();
    }

    fn say(shown: *Shown, text: []const u8, at_ms: u64) !void {
        const now_ns = at_ms * std.time.ns_per_ms;
        try shown.screen.take(shown.text.writer(), text, now_ns);
    }

    fn wait(shown: *Shown, at_ms: u64) !void {
        try shown.screen.idle(shown.text.writer(), at_ms * std.time.ns_per_ms);
    }

    fn expect(shown: *Shown, expected: []const u8) !void {
        try std.testing.expectEqualStrings(expected, shown.text.items);
        shown.text.clearRetainingCapacity();
    }
};

test "terminal: a step is drawn while it takes long, wiped, and leaves one line" {
    var shown = try Shown.init(41);
    defer shown.deinit();

    try shown.say("\x1ebcompiling the server\n", 1000);
    try shown.wait(1200);
    try shown.expect("");
    try shown.wait(1300);
    try shown.expect("| compiling the server                0s");
    try shown.wait(63_000);
    try shown.expect("\r\x1b[J/ compiling the server            1m 02s");

    // What is said meanwhile stays above it.
    try shown.say("note: a\nerror: b\n", 64_000);
    try shown.expect("\r\x1b[Jnote: a\nerror: b\n");
    try shown.wait(64_000);
    try shown.expect("- compiling the server            1m 03s");
    try shown.say("\x1eecompiled the server\n", 65_000);
    try shown.expect("\r\x1b[J+ compiled the server             1m 04s\n");
    try shown.wait(66_000);
    try shown.expect("");

    // One that was over at once leaves none, and so does one that stopped.
    try shown.say("\x1ebreading\n\x1eeread\n\x1ebreading\n\x1es\n", 67_000);
    try shown.wait(70_000);
    try shown.expect("");
}

test "terminal: how many of how many, something under it, and a narrow screen" {
    var shown = try Shown.init(41);
    defer shown.deinit();

    try shown.say("\x1eaKeep it super simple\n\x1ebplaying the tests\n\x1ec3 of 48\n", 0);
    try shown.wait(2000);
    try shown.expect("| playing the tests  3 of 48          2s\n  Keep it super simple");
    try shown.wait(2100);
    try shown.expect("\x1b[1A\r\x1b[J/ playing the tests  3 of 48          2s\n" ++
        "  Keep it super simple");
    shown.screen.columns = 24;
    try shown.wait(2200);
    try shown.expect("\x1b[1A\r\x1b[J- playing the tests  2s\n  Keep it super simple");
    shown.screen.columns = 3;
    try shown.wait(2300);
    try shown.expect("\x1b[1A\r\x1b[J\\ playing the te  2s\n  Keep it super simp");
    try shown.screen.end(shown.text.writer());
    try shown.expect("\x1b[1A\r\x1b[J");
}

test "terminal: a line without an end is shown, and a step said in its middle does not cut it" {
    var shown = try Shown.init(41);
    defer shown.deinit();

    try shown.say("50%", 0);
    try shown.expect("");
    try shown.wait(50);
    try shown.expect("");
    try shown.wait(100);
    try shown.expect("50%");
    try shown.say("\x1ebcompiling\n", 200);
    // The step waits for the line's end.
    try shown.wait(900);
    try shown.expect("");
    try shown.say(" and more\n", 1000);
    try shown.expect(" and more\n");
    try shown.wait(1100);
    try shown.expect("| compiling                           0s");

    // Longer than a line is kept: all of it, in its order.
    const long = "a" ** (line_size_max + 7);
    try shown.say(long ++ "\n", 1200);
    try shown.expect("\r\x1b[J" ++ long ++ "\n");

    // No message of ours: not shown, and nothing else is lost.
    try shown.say("\x1e?\n\x1e\nafter\n", 1300);
    try shown.expect("after\n");
}

test "terminal: every byte that is no message arrives, wherever the pipe cut it" {
    var shown = try Shown.init(80);
    defer shown.deinit();

    const text = "one\n\n two\x1bm\xc3\xa9 \x00 three\nfour";
    for (1..text.len) |at| {
        try shown.say(text[0..at], 0);
        try shown.say(text[at..], 0);
        try shown.screen.end(shown.text.writer());
        try shown.expect(text);
        shown.screen.line_begun = false;
    }
}

test "terminal: how long a save took" {
    var shown = try Shown.init(41);
    defer shown.deinit();

    try shown.say("\x1er\n", 5000);
    try shown.say("rebuilt\n", 5420);
    try shown.expect("+ rebuilt                           0.4s\n");
    // On a screen that is too narrow for both, two spaces.
    try shown.say("check failed: what went wrong is said above\n", 66_000);
    try shown.expect("x check failed: what went wrong is said above  1m 01s\n");
}

test "terminal: what the environment says of one" {
    try std.testing.expectEqual(null, style_of(.{}));
    try std.testing.expectEqual(null, style_of(.{ .TERM = "dumb", .LANG = "en_US.UTF-8" }));
    const utf8: Style = .{ .colored = true, .unicode = true };
    const ascii: Style = .{ .colored = true, .unicode = false };
    const plain: Style = .{ .colored = false, .unicode = true };
    try std.testing.expectEqual(utf8, style_of(.{ .TERM = "xterm", .LANG = "en_US.UTF-8" }));
    try std.testing.expectEqual(utf8, style_of(.{ .TERM = "xterm", .LC_CTYPE = "C.utf8" }));
    try std.testing.expectEqual(ascii, style_of(.{ .TERM = "xterm" }));
    try std.testing.expectEqual(ascii, style_of(.{ .TERM = "linux", .LANG = "en_US.UTF-8" }));
    try std.testing.expectEqual(ascii, style_of(.{
        .TERM = "xterm",
        .LC_ALL = "C",
        .LANG = "en_US.UTF-8",
    }));
    try std.testing.expectEqual(plain, style_of(.{
        .TERM = "xterm",
        .NO_COLOR = "1",
        .LANG = "en_US.UTF-8",
    }));
    try std.testing.expectEqual(utf8, style_of(.{
        .TERM = "xterm",
        .NO_COLOR = "",
        .LANG = "en_US.UTF-8",
    }));
}

test "terminal: which commands are asked for their help" {
    try std.testing.expect(help_asked(&.{"kissly"}));
    try std.testing.expect(help_asked(&.{ "kissly", "help" }));
    try std.testing.expect(help_asked(&.{ "kissly", "check", "-h" }));
    try std.testing.expect(!help_asked(&.{ "kissly", "check" }));
    try std.testing.expect(!help_asked(&.{ "kissly", "benchmark", "--", "ls", "--help" }));
}
