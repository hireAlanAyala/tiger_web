//! How a line that Kissly says looks at a terminal. The words are the same
//! everywhere: what a pipe, a log and a test read is the text, and this only
//! colours it, by the shape it has already (`error[...]`, ` --> `, `  = help:`).
//! A line of a result is given a mark before it (docs/internal/
//! decision-plain-text.md, "At a terminal").
//!
//! What each colour means, and nothing has another:
//!
//!     green    it is done, or it passed
//!     red      it failed, or was refused, and where
//!     yellow   it goes on, and somebody should look
//!     cyan     what can be typed or opened
//!     bold     the one thing to read
//!     dim      what holds the rest in place: gutters, labels, times
//!
//! No colour says anything alone: the word, or the mark, is there without it.
//! They are the terminal's own sixteen, so they suit a light one and a dark
//! one as its owner chose. Pure: the terminal is `terminal.zig`'s.

const std = @import("std");
const assert = std.debug.assert;

pub const Style = struct {
    /// Not with `NO_COLOR`.
    colored: bool,
    /// The terminal shows ✓; or the marks are ASCII.
    unicode: bool,
};

pub const Look = enum {
    bold,
    dim,
    red,
    green,
    yellow,
    cyan,
    red_bold,
    yellow_bold,
    cyan_bold,

    fn code(look: Look) []const u8 {
        return switch (look) {
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .red => "\x1b[31m",
            .green => "\x1b[32m",
            .yellow => "\x1b[33m",
            .cyan => "\x1b[36m",
            .red_bold => "\x1b[1;31m",
            .yellow_bold => "\x1b[1;33m",
            .cyan_bold => "\x1b[1;36m",
        };
    }
};

const reset = "\x1b[0m";

pub const Mark = enum {
    done,
    failed,

    /// As wide as the indent it stands in: what follows a mark and what is
    /// indented by two begin in the same column.
    pub fn text(mark: Mark, style: Style) []const u8 {
        return switch (mark) {
            .done => if (style.unicode) "✓ " else "+ ",
            .failed => if (style.unicode) "✗ " else "x ",
        };
    }
};

pub fn write(writer: anytype, style: Style, look: Look, text: []const u8) !void {
    if (!style.colored or text.len == 0) return writer.writeAll(text);
    try writer.writeAll(look.code());
    try writer.writeAll(text);
    try writer.writeAll(reset);
}

pub fn mark_write(writer: anytype, style: Style, mark: Mark) !void {
    try write(writer, style, switch (mark) {
        .done => .green,
        .failed => .red_bold,
    }, mark.text(style));
}

/// One line, without its end.
pub fn line_write(writer: anytype, style: Style, line: []const u8) !void {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    // Another program's, which coloured it itself.
    if (std.mem.indexOfScalar(u8, line, '\x1b') != null) return writer.writeAll(line);
    if (result_of(line)) |result| {
        try mark_write(writer, style, result.mark);
        const text = line[result.skip..];
        return switch (result.mark) {
            .done => done_write(writer, style, text),
            .failed => write(writer, style, .bold, text),
        };
    }
    if (try label_write(writer, style, line)) return;
    if (try place_write(writer, style, line)) return;
    if (try note_write(writer, style, line)) return;
    if (try gutter_write(writer, style, line)) return;
    if (try command_write(writer, style, line)) return;
    for (asides) |aside| {
        if (std.mem.startsWith(u8, line, aside)) return write(writer, style, .dim, line);
    }
    try writer.writeAll(line);
}

pub const Result = struct {
    mark: Mark,
    /// The indent the mark stands in, when the line has one.
    skip: usize = 0,
    /// The end of a command, or of a save's build: how long it took belongs
    /// to it.
    timed: bool = false,
};

/// Lines that say how something ended.
const results = [_]struct { start: []const u8, result: Result }{
    .{ .start = "  Created ", .result = .{ .mark = .done, .skip = 2 } },
    .{ .start = "  listening on ", .result = .{ .mark = .done, .skip = 2 } },
    .{ .start = "built ", .result = .{ .mark = .done, .timed = true } },
    .{ .start = "built: ", .result = .{ .mark = .done } },
    .{ .start = "rebuilt", .result = .{ .mark = .done, .timed = true } },
    .{ .start = "check passed", .result = .{ .mark = .done, .timed = true } },
    .{ .start = "check failed", .result = .{ .mark = .failed, .timed = true } },
    .{ .start = "check refused", .result = .{ .mark = .failed, .timed = true } },
};

/// Of no interest until somebody looks for it.
const asides = [_][]const u8{
    "building",
    "no unit test ran: ",
    "no unit tests: ",
    "unit tests not run: ",
    "  watching ",
    "  Only this machine reaches it. ",
    "[dev]     ",
};

pub fn result_of(line: []const u8) ?Result {
    for (results) |result| {
        if (std.mem.startsWith(u8, line, result.start)) return result.result;
    }
    // What `check` counts: `37 tests passed, 297 steps`, `1 of 2 tests
    // failed`, `6400 random requests in 32 runs: nothing went wrong`.
    if (line.len == 0 or !std.ascii.isDigit(line[0])) return null;
    const has = struct {
        fn has(text: []const u8, what: []const u8) bool {
            return std.mem.indexOf(u8, text, what) != null;
        }
    }.has;
    if (has(line, " |")) return null; // A line of source.
    // Before what passed: `1 of 3 tests refused, 2 passed`.
    if (has(line, " failed") and !has(line, ": nothing failed")) return .{ .mark = .failed };
    if (has(line, " refused, ")) return .{ .mark = .failed };
    if (has(line, " passed")) return .{ .mark = .done };
    if (has(line, ": nothing ")) return .{ .mark = .done };
    return null;
}

/// What is done: an address in it can be opened, and what is between
/// brackets is beside the point.
fn done_write(writer: anytype, style: Style, text: []const u8) !void {
    if (std.mem.indexOf(u8, text, "http")) |at| {
        const end = std.mem.indexOfScalarPos(u8, text, at, ' ') orelse text.len;
        try writer.writeAll(text[0..at]);
        try write(writer, style, .cyan_bold, text[at..end]);
        return writer.writeAll(text[end..]);
    }
    const created = "Created ";
    if (std.mem.startsWith(u8, text, created)) {
        try writer.writeAll(created);
        return write(writer, style, .bold, text[created.len..]);
    }
    if (std.mem.endsWith(u8, text, ")")) if (std.mem.lastIndexOf(u8, text, " (")) |at| {
        try writer.writeAll(text[0..at]);
        return write(writer, style, .dim, text[at..]);
    };
    try writer.writeAll(text);
}

/// `error[name]: title`, `failed: title`, `warning: ...`, `note: ...`, and
/// the compilers' own `src/a.zig:1:2: error: title`.
fn label_write(writer: anytype, style: Style, line: []const u8) !bool {
    const colon = std.mem.indexOf(u8, line, ": ") orelse return false;
    const label = line[0..colon];
    const rest = line[colon + 1 ..];
    if (named(label, "error") or std.mem.eql(u8, label, "failed")) {
        try write(writer, style, .red_bold, line[0 .. colon + 1]);
        try text_write(writer, style, .bold, rest);
        return true;
    }
    if (named(label, "warning")) {
        try write(writer, style, .yellow_bold, line[0 .. colon + 1]);
        try text_write(writer, style, null, rest);
        return true;
    }
    if (std.mem.eql(u8, label, "note") or named(label, "info")) {
        try write(writer, style, .dim, line[0 .. colon + 1]);
        try text_write(writer, style, null, rest);
        return true;
    }
    const error_compiler = ": error: ";
    if (std.mem.indexOf(u8, line, error_compiler)) |at| {
        if (at == 0 or std.mem.indexOfScalar(u8, line[0..at], ' ') != null) return false;
        try write(writer, style, .cyan, line[0..at]);
        try writer.writeAll(": ");
        try write(writer, style, .red_bold, "error:");
        try text_write(writer, style, .bold, line[at + ": error:".len ..]);
        return true;
    }
    return false;
}

/// `error`, `error[sql_missing]`, `error(server)`.
fn named(label: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, label, name)) return false;
    const rest = label[name.len..];
    if (rest.len == 0) return true;
    if (rest.len < 3) return false;
    return (rest[0] == '[' and rest[rest.len - 1] == ']') or
        (rest[0] == '(' and rest[rest.len - 1] == ')');
}

/// ` --> src/create_item.ts:38:10`
fn place_write(writer: anytype, style: Style, line: []const u8) !bool {
    const text = std.mem.trimLeft(u8, line, " ");
    const arrow = "--> ";
    if (!std.mem.startsWith(u8, text, arrow)) return false;
    const at = line.len - text.len + arrow.len;
    try write(writer, style, .dim, line[0..at]);
    try write(writer, style, .cyan, line[at..]);
    return true;
}

/// `  = help: write ...`, and the others: what to do stands out, and why
/// it is so does not.
fn note_write(writer: anytype, style: Style, line: []const u8) !bool {
    const text = std.mem.trimLeft(u8, line, " ");
    if (text.len == line.len or !std.mem.startsWith(u8, text, "= ")) return false;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return false;
    const label = text["= ".len..colon];
    for (label) |char| if (!std.ascii.isLower(char) and char != ' ') return false;
    const at = line.len - text.len + "= ".len;
    try write(writer, style, .dim, line[0..at]);
    const again = std.mem.eql(u8, label, "again");
    const act = again or std.mem.eql(u8, label, "help");
    const label_end = at + label.len + 1;
    try write(writer, style, if (act) .bold else .dim, line[at..label_end]);
    // A command, whole.
    if (again) try write(writer, style, .cyan, line[label_end..]) else {
        try text_write(writer, style, null, line[label_end..]);
    }
    return true;
}

/// `38 |   return status;`, and under it `   |          ^^^^^^ why`.
fn gutter_write(writer: anytype, style: Style, line: []const u8) !bool {
    var at: usize = 0;
    while (at < line.len and line[at] == ' ') at += 1;
    const number_at = at;
    while (at < line.len and std.ascii.isDigit(line[at])) at += 1;
    const numbered = at > number_at;
    if (at == 0) return false;
    while (at < line.len and line[at] == ' ') at += 1;
    if (at == line.len or line[at] != '|') return false;
    try write(writer, style, .dim, line[0 .. at + 1]);
    const rest = line[at + 1 ..];
    const points = !numbered and std.mem.startsWith(u8, std.mem.trimLeft(u8, rest, " "), "^");
    if (points) try write(writer, style, .red_bold, rest) else try writer.writeAll(rest);
    return true;
}

/// A line that is there to be typed: `    kissly dev`; or to be opened.
fn command_write(writer: anytype, style: Style, line: []const u8) !bool {
    const guide = "  The guide: ";
    if (std.mem.startsWith(u8, line, guide)) {
        try writer.writeAll(guide);
        try write(writer, style, .cyan, line[guide.len..]);
        return true;
    }
    for ([_][]const u8{ "    kissly ", "    cd ", "           kissly " }) |start| {
        if (!std.mem.startsWith(u8, line, start)) continue;
        try write(writer, style, .cyan, line);
        return true;
    }
    for ([_][]const u8{ "never sent ", "never reached ", "never ended " }) |start| {
        if (!std.mem.startsWith(u8, line, start)) continue;
        try write(writer, style, .yellow, start);
        try writer.writeAll(line[start.len..]);
        return true;
    }
    return false;
}

/// Where a line that is wider than the screen goes on: under its own text, so
/// that what it is of stays to be seen at the left. Null for one that is not
/// broken: a command to copy, a line of source, what an action printed.
pub fn indent_of(line: []const u8) ?usize {
    if (std.mem.indexOfScalar(u8, line, '\x1b') != null) return null;
    // One that a time stands after is short.
    if (result_of(line)) |result| return if (result.timed) null else 2;
    for ([_][]const u8{ "never sent     ", "never reached  ", "never ended    " }) |start| {
        if (std.mem.startsWith(u8, line, start)) return start.len;
    }
    for (asides) |aside| if (std.mem.startsWith(u8, line, aside)) return 2;
    const text = std.mem.trimLeft(u8, line, " ");
    const note = std.mem.startsWith(u8, text, "= ") and text.len < line.len;
    const colon = std.mem.indexOf(u8, line, ": ") orelse return null;
    const label = line[0..colon];
    if (note) {
        if (std.mem.endsWith(u8, label, "= again")) return null;
        return if (colon + 2 <= indent_max) colon + 2 else 4;
    }
    for ([_][]const u8{ "error", "warning", "info", "note", "failed" }) |name| {
        if (named(label, name)) return if (colon + 2 <= "failed: ".len) colon + 2 else 4;
    }
    return null;
}

const indent_max = 16;

/// `painted`, a line with its colours, broken where there is a space so that
/// none of its parts is wider than `columns`. Never between two backticks: what is
/// there is copied. A word that is wider than the screen is the terminal's to
/// break.
pub fn wrap_write(writer: anytype, painted: []const u8, columns: usize, indent: usize) !void {
    assert(columns > 2 * indent);
    var rest = painted;
    var column: usize = 0;
    // Each turn writes a part of the line, and one byte of it at least.
    while (rest.len > 0) {
        const broken_at = break_find(rest, columns - column) orelse {
            return writer.writeAll(rest);
        };
        assert(rest[broken_at] == ' ');
        try writer.writeAll(rest[0..broken_at]);
        try writer.writeByte('\n');
        try writer.writeByteNTimes(' ', indent);
        rest = rest[broken_at + 1 ..];
        column = indent;
    }
}

/// The last space that what fits in `room` columns can end at; the first one
/// after them, when there is none; null when all of it fits, or nothing ends.
fn break_find(text: []const u8, room: usize) ?usize {
    var found: ?usize = null;
    var column: usize = 0;
    var typed = false;
    // The indent a line begins with is no place to break it.
    var begun_text = false;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        if (std.mem.startsWith(u8, text[at..], "\x1b[")) {
            at = std.mem.indexOfScalarPos(u8, text, at, 'm') orelse return null;
            continue;
        }
        if (text[at] == '`') typed = !typed;
        if (text[at] == ' ' and begun_text and !typed) {
            if (column <= room) found = at else if (found == null) return at;
        }
        if (text[at] != ' ') begun_text = true;
        // A character of several bytes is one column: of ours each is.
        if ((text[at] & 0xc0) != 0x80) column += 1;
        if (column > room and found != null) return found;
    }
    return null;
}

/// Words, in which `what is between two of these` is typed or looked for.
fn text_write(writer: anytype, style: Style, look: ?Look, text: []const u8) !void {
    var rest = text;
    // Each turn takes a pair of them.
    while (std.mem.indexOfScalar(u8, rest, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, rest, open + 1, '`') orelse break;
        try words_write(writer, style, look, rest[0..open]);
        try write(writer, style, .cyan, rest[open .. close + 1]);
        rest = rest[close + 1 ..];
    }
    try words_write(writer, style, look, rest);
}

fn words_write(writer: anytype, style: Style, look: ?Look, words: []const u8) !void {
    if (look) |one| return write(writer, style, one, words);
    try writer.writeAll(words);
}

/// A line of a command's help: a heading, or what can be typed and, two
/// spaces on, what it does. Of the main help a few lines are of neither form.
pub fn help_write(writer: anytype, style: Style, line: []const u8) !void {
    assert(std.mem.indexOfScalar(u8, line, '\n') == null);
    const text = std.mem.trimLeft(u8, line, " ");
    const indent = line.len - text.len;
    if (indent == 0) {
        const heading = std.mem.endsWith(u8, line, ":") or for (headings) |start| {
            if (std.mem.startsWith(u8, line, start)) break true;
        } else false;
        if (heading) return write(writer, style, .bold, line);
        for (begun) |start| if (std.mem.startsWith(u8, line, start)) {
            try write(writer, style, .bold, line[0..start.len]);
            return write(writer, style, .cyan, line[start.len..]);
        };
    }
    if (indent != 2 and indent != 0) return writer.writeAll(line);
    const command = std.mem.startsWith(u8, text, "kissly ");
    // The last of them: `start   --data=<folder>  Run the server on it`.
    const typed = if (indent == 0 and !command)
        0
    else
        std.mem.lastIndexOf(u8, text, "  ") orelse
            if (command) text.len else 0;
    try writer.writeAll(line[0..indent]);
    try write(writer, style, .cyan, text[0..typed]);
    try writer.writeAll(text[typed..]);
}

/// What is typed follows.
const begun = [_][]const u8{ "Usage: ", "You are not in a project. Begin: " };

/// Of the main help (`commands.zig`), whose headings are sentences.
const headings = [_][]const u8{
    "Write it",
    "When something fails",
    "Run it as a site",
};

/// `text` without what colours it: what a pipe would have been given.
pub fn plain(buffer: []u8, text: []const u8) []const u8 {
    assert(buffer.len >= text.len);
    var size: usize = 0;
    var at: usize = 0;
    while (at < text.len) {
        if (std.mem.startsWith(u8, text[at..], "\x1b[")) {
            at = std.mem.indexOfScalarPos(u8, text, at, 'm').? + 1;
            continue;
        }
        buffer[size] = text[at];
        size += 1;
        at += 1;
    }
    return buffer[0..size];
}

const colored: Style = .{ .colored = true, .unicode = true };

fn paint_expect(line: []const u8, expected: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var said = std.io.fixedBufferStream(&buffer);
    try line_write(said.writer(), colored, line);
    try std.testing.expectEqualStrings(expected, said.getWritten());
}

test "terminal: what each shape of line looks like" {
    try paint_expect("error[sql_bad]: no table `itms`", "\x1b[1;31merror[sql_bad]:\x1b[0m" ++
        "\x1b[1m no table \x1b[0m\x1b[36m`itms`\x1b[0m");
    try paint_expect("  --> src/a.ts:3:1", "\x1b[2m  --> \x1b[0m\x1b[36msrc/a.ts:3:1\x1b[0m");
    try paint_expect("38 |   return status;", "\x1b[2m38 |\x1b[0m   return status;");
    try paint_expect("   |    ^^^ why", "\x1b[2m   |\x1b[0m\x1b[1;31m    ^^^ why\x1b[0m");
    try paint_expect("   = help: type `kissly dev`", "\x1b[2m   = \x1b[0m\x1b[1mhelp:\x1b[0m " ++
        "type \x1b[36m`kissly dev`\x1b[0m");
    try paint_expect("   = why: so", "\x1b[2m   = \x1b[0m\x1b[2mwhy:\x1b[0m so");
    try paint_expect("37 tests passed, 297 steps", "\x1b[32m✓ \x1b[0m37 tests passed, 297 steps");
    try paint_expect("1 of 2 tests failed", "\x1b[1;31m✗ \x1b[0m\x1b[1m1 of 2 tests failed\x1b[0m");
    try paint_expect("built framework/bin/server (2 actions)", "\x1b[32m✓ \x1b[0mbuilt " ++
        "framework/bin/server\x1b[2m (2 actions)\x1b[0m");
    try paint_expect("  listening on http://localhost:3000", "\x1b[32m✓ \x1b[0mlistening on " ++
        "\x1b[1;36mhttp://localhost:3000\x1b[0m");
    try paint_expect("src/a.zig:1:2: error: no", "\x1b[36msrc/a.zig:1:2\x1b[0m: " ++
        "\x1b[1;31merror:\x1b[0m\x1b[1m no\x1b[0m");
    // What an action prints is the project's own.
    try paint_expect("hello", "hello");
    try paint_expect("\x1b[35mmine\x1b[0m: error", "\x1b[35mmine\x1b[0m: error");
}

fn wrap_expect(line: []const u8, columns: usize, expected: []const u8) !void {
    var painted = std.ArrayList(u8).init(std.testing.allocator);
    defer painted.deinit();

    var wrapped = std.ArrayList(u8).init(std.testing.allocator);
    defer wrapped.deinit();

    var buffer: [1024]u8 = undefined;
    for ([_]Style{ colored, .{ .colored = false, .unicode = true } }) |style| {
        painted.clearRetainingCapacity();
        wrapped.clearRetainingCapacity();
        try line_write(painted.writer(), style, line);
        try wrap_write(wrapped.writer(), painted.items, columns, indent_of(line).?);
        try std.testing.expectEqualStrings(expected, plain(&buffer, wrapped.items));
    }
}

test "terminal: a line that is too wide goes on under its own text" {
    try wrap_expect("   = why: an action's statuses are its handle's own", 30,
        \\   = why: an action's statuses
        \\          are its handle's own
    );
    // What is to be copied is not broken, whatever is before it.
    try wrap_expect("  = help: write `return { rows: 1 };` or `return 2;`", 32,
        \\  = help: write
        \\          `return { rows: 1 };`
        \\          or `return 2;`
    );
    try wrap_expect("error[sql_bad]: no table has the column", 24,
        \\error[sql_bad]: no table
        \\    has the column
    );
    try wrap_expect("3 workers run: nothing failed", 20,
        \\✓ 3 workers run:
        \\  nothing failed
    );
    try wrap_expect("note: all of it fits", 20, "note: all of it fits");
    try wrap_expect("note: a word_that_is_wider_than_all b", 20,
        \\note: a
        \\      word_that_is_wider_than_all
        \\      b
    );
    for ([_][]const u8{
        "   = again: kissly replay --data=framework/check/runs/count 0543c37757f0",
        "38 |   return full ? 1 : 2; // error: no",
        "what an action printed",
    }) |line| try std.testing.expectEqual(null, indent_of(line));
}

test "terminal: the mark says what the colour does" {
    const kinds = [_]struct { line: []const u8, mark: ?Mark }{
        .{ .line = "6400 random requests in 32 runs: nothing went wrong", .mark = .done },
        .{ .line = "3 workers run on their own code, against a service that fails: nothing " ++
            "failed (workers.txt)", .mark = .done },
        .{ .line = "1 of 3 tests refused, 2 passed", .mark = .failed },
        .{ .line = "1 of 1 test refused, nothing run", .mark = .failed },
        .{ .line = "2 unit tests failed", .mark = .failed },
        .{ .line = "check failed: what went wrong is said above", .mark = .failed },
        .{ .line = "12 |   if (failed) return;", .mark = null },
        .{ .line = "2027 was a good year", .mark = null },
        .{ .line = "", .mark = null },
    };
    for (kinds) |kind| {
        errdefer std.debug.print("{s}\n", .{kind.line});
        const result = result_of(kind.line);
        try std.testing.expectEqual(kind.mark, if (result) |found| found.mark else null);
    }
}

test "terminal: nothing that is said is lost or changed, whatever its line" {
    // Every error the commands, the build and `check` have, and both helps.
    const paths = [_][]const u8{
        "src/testdata/command_errors.txt",
        "src/testdata/check_refusals.txt",
        "docs/guide/build-errors.md",
        "docs/guide/reference-cli.md",
    };
    var painted = std.ArrayList(u8).init(std.testing.allocator);
    defer painted.deinit();

    var buffer: [64 * 1024]u8 = undefined;
    var buffer_read: [64 * 1024]u8 = undefined;
    for (paths) |path| {
        const text = try std.fs.cwd().readFileAlloc(std.testing.allocator, path, 4 << 20);
        defer std.testing.allocator.free(text);

        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            painted.clearRetainingCapacity();
            try line_write(painted.writer(), colored, line);
            const result = result_of(line);
            const expected = if (result) |found| line[found.skip..] else line;
            const mark = if (result) |found| found.mark.text(colored) else "";
            const read = plain(&buffer_read, painted.items);
            try std.testing.expect(std.mem.startsWith(u8, read, mark));
            try std.testing.expectEqualStrings(expected, read[mark.len..]);
            // Broken on a narrow screen, it is the same but for the breaks.
            if (indent_of(line)) |indent| {
                var wrapped = std.ArrayList(u8).init(std.testing.allocator);
                defer wrapped.deinit();

                try wrap_write(wrapped.writer(), painted.items, 40, indent);
                const broken = plain(&buffer, wrapped.items);
                const gap = try std.testing.allocator.alloc(u8, 1 + indent);
                defer std.testing.allocator.free(gap);

                @memset(gap, ' ');
                gap[0] = '\n';
                const whole = try std.mem.replaceOwned(
                    u8,
                    std.testing.allocator,
                    broken,
                    gap,
                    " ",
                );
                defer std.testing.allocator.free(whole);

                try std.testing.expectEqualStrings(expected, whole[mark.len..]);
            }
            // And with no colour there is none.
            painted.clearRetainingCapacity();
            try line_write(painted.writer(), .{ .colored = false, .unicode = false }, line);
            try std.testing.expect(std.mem.indexOfScalar(u8, painted.items, '\x1b') == null);

            painted.clearRetainingCapacity();
            try help_write(painted.writer(), colored, line);
            try std.testing.expectEqualStrings(line, plain(&buffer, painted.items));
        }
    }
}
