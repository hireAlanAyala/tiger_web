//! What a command is doing while it takes long, said while it does it.
//!
//! On a pipe or in a file, which is where an agent, CI and a log read: a
//! step that is over soon says nothing. One that is not is said after ten
//! seconds, again every thirty, and once more when it is done:
//!
//!     working: compiling the server, 10 s so far
//!     working: compiling the server, 40 s so far
//!     done: compiled the server in 62 s
//!
//! Each is a line, whole by itself, on standard error: nothing moves the
//! cursor, and `grep -v '^working:'` leaves the rest. What is said is what
//! was measured: how long it has taken, and how many of how many where they
//! are counted. Never how long it will take, and no percentage
//! (docs/internal/decision-plain-text.md).
//!
//! At a terminal a person sees one line that moves instead (`terminal.zig`).
//! Then what is written here is a message to whoever draws it: a byte no
//! text has, a letter, what it is about, and a line's end (`Message`).
//!
//! No thread is made for it here but by `Watched`, for a step that waits
//! for another program. A step made of parts says it between two of them
//! (`Step.count`): the program of `check` forks, and has one thread.

const std = @import("std");
const assert = std.debug.assert;

/// A step is first said when it has taken this long. Shorter ones are most
/// of them, and a line each time would tell nobody anything.
pub const first_s = 10;
/// And again after each of these: often enough that a reader who waits knows
/// it goes on, and a build of seven minutes is fifteen lines.
pub const again_s = 30;

/// Before each line of a step that goes on, and the one that ends it.
pub const goes_on = "working: ";
pub const ended = "done: ";

/// A line of these: for tests, which compare the rest of what is said.
pub fn is_line(line: []const u8) bool {
    return std.mem.startsWith(u8, line, goes_on) or std.mem.startsWith(u8, line, ended);
}

/// `text` without them: how many there are and what time they say is the
/// machine's, and what two runs are compared by is the rest.
pub fn lines_left_out(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var kept: std.ArrayListUnmanaged(u8) = .empty;
    var rest = text;
    while (rest.len > 0) {
        const line_end = std.mem.indexOfScalar(u8, rest, '\n');
        const size = if (line_end) |at| at + 1 else rest.len;
        if (!is_line(rest[0..size])) try kept.appendSlice(arena, rest[0..size]);
        rest = rest[size..];
    }
    return kept.items;
}

/// The words of a step: as it goes on, and when it is done. Null when its
/// result is the next thing that is said.
pub const Words = struct {
    doing: []const u8,
    did: ?[]const u8,
};

pub const Step = struct {
    words: Words,
    /// Its end, or that it stopped, was told to whoever draws it.
    over: bool = false,
    /// By a clock nobody sets.
    timer: std.time.Timer,
    /// How many of how many, when they are counted.
    counted: ?Count = null,
    /// What they are, after the number: " MB".
    unit: []const u8 = "",
    /// When it is said next, in seconds since it began.
    next_s: u64 = first_s,
    /// Said at least once, so its end is said too.
    said: bool = false,

    const Count = struct { number: u32, total: u32 };

    /// Said from the first moment, for a step that most often takes long.
    pub fn begin_said(words: Words) Step {
        var step = begin(words);
        step.said = true;
        if (!relayed()) line_write(goes_on ++ "{s}\n", .{words.doing});
        return step;
    }

    pub fn begin(words: Words) Step {
        assert(words.doing.len > 0);
        if (words.did) |did| assert(did.len > 0);
        // A machine without a clock that only goes forward runs no server.
        const timer = std.time.Timer.start() catch unreachable;
        if (relayed()) line_write("\x1eb{s}\n", .{words.doing});
        return .{ .words = words, .timer = timer };
    }

    /// `number` parts of `total` are done.
    pub fn count(step: *Step, number: u32, total: u32) void {
        assert(number <= total);
        step.counted = .{ .number = number, .total = total };
        if (relayed()) line_write("\x1ec{d} of {d}{s}\n", .{ number, total, step.unit });
        step.say_due();
    }

    /// Said when it is time to.
    pub fn say_due(step: *Step) void {
        if (relayed()) return;
        var buffer: [line_size_max]u8 = undefined;
        const text = step.text_due(&buffer, step.timer.read() / std.time.ns_per_s) orelse return;
        std.io.getStdErr().writeAll(text) catch {};
    }

    /// Nothing more is said of it: it failed, and why is said by others.
    pub fn stop(step: *Step) void {
        if (step.over) return;
        step.over = true;
        if (relayed()) line_write("\x1es\n", .{});
    }

    pub fn end(step: *Step) void {
        assert(!step.over);
        step.over = true;
        const did = step.words.did orelse {
            if (relayed()) line_write("\x1es\n", .{});
            return;
        };
        if (relayed()) return line_write("\x1ee{s}\n", .{did});
        if (!step.said) return;
        var buffer: [line_size_max]u8 = undefined;
        const text = step.text_ended(&buffer, step.timer.read() / std.time.ns_per_s);
        std.io.getStdErr().writeAll(text) catch {};
    }

    fn text_due(step: *Step, buffer: []u8, elapsed_s: u64) ?[]const u8 {
        if (elapsed_s < step.next_s) return null;
        // From now, not from when it was due: a part that took minutes is
        // one line behind it, and not ten.
        step.next_s = elapsed_s + again_s;
        step.said = true;
        const counted = step.counted orelse return std.fmt.bufPrint(
            buffer,
            goes_on ++ "{s}, {d} s so far\n",
            .{ step.words.doing, elapsed_s },
        ) catch unreachable;
        return std.fmt.bufPrint(buffer, goes_on ++ "{s}: {d} of {d}{s}, {d} s so far\n", .{
            step.words.doing, counted.number, counted.total, step.unit, elapsed_s,
        }) catch unreachable;
    }

    fn text_ended(step: *const Step, buffer: []u8, elapsed_s: u64) []const u8 {
        assert(step.said);
        return std.fmt.bufPrint(buffer, ended ++ "{s} in {d} s\n", .{
            step.words.did.?, elapsed_s,
        }) catch unreachable;
    }
};

/// A step that is another program's to do, and ours to wait for: a thread
/// says it while this one waits.
///
///     var watched: working.Watched = undefined;
///     watched.start(.{ ... });
///     defer watched.stop();
///     ...
///     watched.end();
pub const Watched = struct {
    step: Step,
    /// A file that grows as the step goes on: how much of it there is.
    growing: ?Growing,
    over: std.Thread.ResetEvent,
    /// Null when the machine gave none: the step is done without a word.
    thread: ?std.Thread,

    pub const Growing = struct { file: std.fs.File, size_mb: u32 };

    pub fn start(watched: *Watched, words: Words) void {
        watched.start_step(Step.begin(words), null);
    }

    /// `Step.begin_said`.
    pub fn start_said(watched: *Watched, words: Words, growing: ?Growing) void {
        watched.start_step(Step.begin_said(words), growing);
    }

    fn start_step(watched: *Watched, step: Step, growing: ?Growing) void {
        watched.* = .{ .step = step, .growing = growing, .over = .{}, .thread = null };
        if (growing != null) watched.step.unit = " MB";
        // It moves by itself there.
        if (growing == null and relayed()) return;
        watched.thread = std.Thread.spawn(.{}, watch, .{watched}) catch null;
    }

    fn watch(watched: *Watched) void {
        // Ends with `stop`, however long the step takes.
        while (true) {
            watched.over.timedWait(std.time.ns_per_s) catch |err| switch (err) {
                error.Timeout => {
                    if (watched.growing) |*growing| watched.step.count(
                        size_read(growing),
                        growing.size_mb,
                    ) else watched.step.say_due();
                    continue;
                },
            };
            return;
        }
    }

    fn size_read(growing: *const Growing) u32 {
        const size = growing.file.getEndPos() catch 0;
        // Never over it: the size is what we say it is, in whole MB.
        return @intCast(@min(size / (1000 * 1000), growing.size_mb));
    }

    /// Nothing more is said of it, when its end was not.
    pub fn stop(watched: *Watched) void {
        watched.thread_end();
        watched.step.stop();
    }

    fn thread_end(watched: *Watched) void {
        const thread = watched.thread orelse return;
        watched.over.set();
        thread.join();
        watched.thread = null;
    }

    pub fn end(watched: *Watched) void {
        watched.thread_end();
        watched.step.end();
    }
};

// =====================================================================
// At a terminal
// =====================================================================

/// Before each message. Text has no such byte (ASCII's record separator).
pub const message_mark = 0x1e;
/// Under what a pipe takes whole: no other line comes into the middle of one.
pub const message_size_max = line_size_max;

/// What is told to whoever draws, after the mark and a letter.
pub const Message = union(enum) {
    /// A step began: what it does.
    begun: []const u8,
    /// How much of it is done.
    counted: []const u8,
    /// It is over: what it did.
    ended: []const u8,
    /// It is over, and nothing is said of it.
    stopped,
    /// What stands under a step that is drawn, for as long as it is.
    aside: []const u8,
    /// A line that only a person is told.
    person: []const u8,
    /// What takes time begins now: a save.
    restarted,

    pub fn parse(text: []const u8) ?Message {
        if (text.len == 0) return null;
        const rest = text[1..];
        return switch (text[0]) {
            'b' => .{ .begun = rest },
            'c' => .{ .counted = rest },
            'e' => .{ .ended = rest },
            's' => .stopped,
            'a' => .{ .aside = rest },
            'p' => .{ .person = rest },
            'r' => .restarted,
            else => null,
        };
    }
};

/// Under the next step that is drawn, for a person who waits.
pub fn aside(text: []const u8) void {
    if (relayed()) line_write("\x1ea{s}\n", .{text});
}

/// To a person, and not to a pipe: nothing an agent or a log has use for.
pub fn person_say(text: []const u8) void {
    if (relayed()) line_write("\x1ep{s}\n", .{text});
}

/// What is timed begins again.
pub fn restart() void {
    if (relayed()) line_write("\x1er\n", .{});
}

/// The pipe somebody draws from, by its number on this machine. A program
/// this one starts is given the variable too, and with it this pipe or
/// another output: it says messages only into the pipe that is named.
const relay_variable = "FRAMEWORK_DRAWN";
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// Null until it was asked.
var relayed_known: ?bool = null;

/// Standard error is a pipe that somebody draws from: from now on.
pub fn relay() void {
    assert(relayed_known == null);
    const number = pipe_number() orelse return;
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrintZ(&buffer, "{d}", .{number}) catch unreachable;
    if (setenv(relay_variable, text, 1) != 0) return;
    assert(relayed());
}

fn relayed() bool {
    if (relayed_known) |known| return known;
    const known = known: {
        const text = std.posix.getenv(relay_variable) orelse break :known false;
        const number = std.fmt.parseInt(u64, text, 10) catch break :known false;
        break :known number == pipe_number();
    };
    relayed_known = known;
    return known;
}

/// Of standard error, when it is a pipe.
fn pipe_number() ?u64 {
    const stat = std.posix.fstat(std.posix.STDERR_FILENO) catch return null;
    if (!std.posix.S.ISFIFO(stat.mode)) return null;
    return @intCast(stat.ino);
}

const line_size_max = 256;

/// One write for a line: others write on the same descriptor.
fn line_write(comptime format: []const u8, args: anytype) void {
    var buffer: [line_size_max]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch unreachable;
    std.io.getStdErr().writeAll(text) catch {};
}

const words_test: Words = .{ .doing = "compiling the server", .did = "compiled the server" };

test "working: one that is over soon is never said, one that is not every thirty seconds" {
    var buffer: [line_size_max]u8 = undefined;
    var step = Step.begin(words_test);
    for (0..first_s) |second| {
        try std.testing.expectEqual(null, step.text_due(&buffer, second));
    }
    try std.testing.expect(!step.said);

    var said: std.ArrayListUnmanaged(u8) = .empty;
    defer said.deinit(std.testing.allocator);

    for (first_s..first_s + 2 * again_s + 1) |second| {
        const line = step.text_due(&buffer, second) orelse continue;
        try said.appendSlice(std.testing.allocator, line);
    }
    try std.testing.expect(step.said);
    try said.appendSlice(std.testing.allocator, step.text_ended(&buffer, 71));
    try std.testing.expectEqualStrings(
        \\working: compiling the server, 10 s so far
        \\working: compiling the server, 40 s so far
        \\working: compiling the server, 70 s so far
        \\done: compiled the server in 71 s
        \\
    , said.items);

    var lines = std.mem.tokenizeScalar(u8, said.items, '\n');
    while (lines.next()) |line| try std.testing.expect(is_line(line));
    try std.testing.expect(!is_line("built framework/bin/server (2 actions)"));
}

test "working: what is said of it is left out, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "working: a, 10 s so far\ndone: a in 12 s\n", "" },
        .{ "note: b\nworking: a, 10 s so far\n\nbuilt\n", "note: b\n\nbuilt\n" },
        .{ "error: working: a\nno end", "error: working: a\nno end" },
    }) |pair| try std.testing.expectEqualStrings(pair[1], try lines_left_out(arena, pair[0]));
}

test "working: how many of how many, and one line after a part that took minutes" {
    var buffer: [line_size_max]u8 = undefined;
    var step = Step.begin(.{ .doing = "playing the tests", .did = "played the tests" });
    step.counted = .{ .number = 3, .total = 48 };
    try std.testing.expectEqualStrings(
        "working: playing the tests: 3 of 48, 200 s so far\n",
        step.text_due(&buffer, 200).?,
    );
    try std.testing.expectEqual(null, step.text_due(&buffer, 201));
    try std.testing.expectEqual(null, step.text_due(&buffer, 200 + again_s - 1));
    try std.testing.expect(step.text_due(&buffer, 200 + again_s) != null);
}

test "working: a watched one that was short ends without a word, and may be stopped after" {
    var watched: Watched = undefined;
    watched.start(words_test);
    watched.end();
    watched.stop();
    watched.stop();
    try std.testing.expect(!watched.step.said);
    try std.testing.expect(watched.step.over);
}
