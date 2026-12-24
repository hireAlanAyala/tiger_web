//! The engine's file, parsed as a browser parses it, before it is
//! served (`docs/plans/client-travel.md`, section 3).
//!
//! The file a browser loads holds a project's code: its handlers, its
//! bindings, its signals script. The build reads that code with
//! tree-sitter, which is lenient and does not report JavaScript's early
//! errors, and one error anywhere in the one file stops every page. So
//! the build gives the file to a real JavaScript parser, node's (V8, the
//! parser of the browsers most visitors use), and refuses the project
//! when it is refused.
//!
//! What is checked is the bytes that are served: the file as joined
//! (`client_engine.join`), whole. Not the table, not a piece, not the
//! same text in another form: a check of anything else says nothing
//! about what a browser is sent.
//!
//! The file is parsed twice, by two node processes at once, and is
//! refused when either refuses it:
//!
//! - as the classic script it is served as (`node --check -`). This is
//!   what a browser does with it, and the only reading that refuses
//!   what a script may not hold (`import.meta`).
//! - as a module (`node --input-type=module --check`). A module's
//!   grammar is a classic strict script's without what the build's own
//!   reader (tree-sitter) does not read as a browser's script does: a
//!   script takes `<!--` and a `-->` that begins a line as comments, so
//!   `a <!-- b` is `a` to the browser and a comparison to the build; and
//!   a module reserves `await` everywhere, as the build reads every
//!   handler (as an async function). A module has neither reading, so
//!   what parses as both means to the browser what the build read.
//!
//! node reads the file from its standard input, so nothing is written
//! to the disk for it and no name on the disk decides how it is read.

const std = @import("std");
const assert = std.debug.assert;

/// Where node refused the file, and its words.
pub const Refusal = struct {
    /// From 1.
    line: u32,
    /// From 0, in bytes of the line.
    column: u32,
    message: []const u8,
};

pub const Checked = union(enum) {
    parsed,
    refused: Refusal,
};

/// The most of node's words that are read: it writes the line the error
/// is in, whole, a caret, the error and a short stack; and a line of the
/// file may be a whole piece of a project's code. Past it the words are
/// not a refusal that is read, and the build stops as for a node that
/// did not run.
const stderr_size_max = 4 * 1024 * 1024;

/// `error.EngineCheckNotRun`: node could not be started, or ended in a
/// way that says nothing about the file. Said by the caller: a project
/// that writes the client's syntax runs its handlers with node, so one
/// without it cannot run at all.
pub fn check(arena: std.mem.Allocator, engine: []const u8) error{EngineCheckNotRun}!Checked {
    assert(engine.len > 0);
    // Both started before either is waited for: they parse at once.
    var script = Parse.start(arena, &.{ "node", "--check", "-" }, engine);
    var module = Parse.start(arena, &.{ "node", "--input-type=module", "--check" }, engine);
    const script_said = script.end(arena);
    const module_said = module.end(arena);
    // The script's first: it is what a browser does.
    const first = try script_said;
    const second = try module_said;
    if (first == .refused) return first;
    return second;
}

/// One node process given the file on its input.
const Parse = struct {
    child: ?std.process.Child,

    fn start(arena: std.mem.Allocator, argv: []const []const u8, engine: []const u8) Parse {
        var child = std.process.Child.init(argv, arena);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Pipe;
        child.spawn() catch return .{ .child = null };
        // node reads all of its input before it writes a word: the
        // write does not wait on a pipe nobody is reading.
        child.stdin.?.writeAll(engine) catch {};
        child.stdin.?.close();
        child.stdin = null;
        return .{ .child = child };
    }

    /// Always waits for a child that started.
    fn end(parse: *Parse, arena: std.mem.Allocator) error{EngineCheckNotRun}!Checked {
        var child = parse.child orelse return error.EngineCheckNotRun;
        parse.child = null;
        const stderr = child.stderr.?.reader().readAllAlloc(arena, stderr_size_max) catch "";
        const term = child.wait() catch return error.EngineCheckNotRun;
        const code = switch (term) {
            .Exited => |code| code,
            else => return error.EngineCheckNotRun,
        };
        if (code == 0) return .parsed;
        return .{ .refused = refusal_read(stderr) orelse return error.EngineCheckNotRun };
    }
};

/// node's report of a syntax error:
///
///     [stdin]:4
///     const h = function () { /assets/a.txt };
///                             ^
///
///     SyntaxError: Invalid regular expression flags
///         at ...
///
/// after any warning of its own. Null when the words are not that: node
/// failed some other way.
pub fn refusal_read(stderr: []const u8) ?Refusal {
    const prefix = "[stdin]:";
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    const first = while (lines.next()) |text| {
        if (std.mem.startsWith(u8, text, prefix)) break text;
    } else return null;
    const line = std.fmt.parseInt(u32, first[prefix.len..], 10) catch return null;
    if (line == 0) return null;
    _ = lines.next() orelse return null;
    const caret_line = lines.next() orelse return null;
    const column = std.mem.indexOfScalar(u8, caret_line, '^') orelse 0;
    while (lines.next()) |text| {
        const marker = "SyntaxError: ";
        if (!std.mem.startsWith(u8, text, marker)) continue;
        if (text.len == marker.len) return null;
        return .{ .line = line, .column = @intCast(column), .message = text[marker.len..] };
    }
    return null;
}

/// The bytes of `engine` the refusal points at: one byte at its column,
/// or the line's start when the column is past the line.
pub fn span_of(engine: []const u8, refusal: Refusal) struct { start: u32, end: u32 } {
    assert(refusal.line > 0);
    var start: usize = 0;
    var line: u32 = 1;
    while (line < refusal.line) : (line += 1) {
        start = (std.mem.indexOfScalarPos(u8, engine, start, '\n') orelse return .{
            .start = @intCast(engine.len),
            .end = @intCast(engine.len),
        }) + 1;
    }
    const line_end = std.mem.indexOfScalarPos(u8, engine, start, '\n') orelse engine.len;
    const at = if (start + refusal.column < line_end) start + refusal.column else start;
    return .{ .start = @intCast(at), .end = @intCast(@min(at + 1, line_end)) };
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "client_engine_check: node's words read, and words that are not a refusal" {
    const refusal = refusal_read(
        \\[stdin]:4
        \\const h = function () { /assets/a.txt };
        \\                        ^
        \\
        \\SyntaxError: Invalid regular expression flags
        \\    at wrapSafe (node:internal/modules/cjs/loader:1713:18)
        \\
    ).?;
    try testing.expectEqual(@as(u32, 4), refusal.line);
    try testing.expectEqual(@as(u32, 24), refusal.column);
    try testing.expectEqualStrings("Invalid regular expression flags", refusal.message);
    const warned = refusal_read("(node:1) Warning: a\n(Use `node`)\n" ++
        "[stdin]:2\nexport const evil = 1\n^^^^^^\n\nSyntaxError: Unexpected token 'export'\n").?;
    try testing.expectEqual(@as(u32, 2), warned.line);
    try testing.expectEqual(@as(u32, 0), warned.column);

    for ([_][]const u8{
        "",
        "node: bad option: --check\n",
        "[stdin]:x\na\n^\n\nSyntaxError: a\n",
        "[stdin]:0\na\n^\n\nSyntaxError: a\n",
        "[stdin]:1\na\n^\n\nRangeError: a\n",
        "[stdin]:1\na\n^\n\nSyntaxError: \n",
        "[stdin]:1\n",
        "(node:1) Warning: something\n",
    }) |words| {
        try testing.expect(refusal_read(words) == null);
    }

    const engine = "one\ntwo words\nthree\n";
    const two = span_of(engine, .{ .line = 2, .column = 4, .message = "m" });
    try testing.expectEqualStrings("w", engine[two.start..two.end]);
    const past = span_of(engine, .{ .line = 2, .column = 40, .message = "m" });
    try testing.expectEqualStrings("t", engine[past.start..past.end]);
    const beyond = span_of(engine, .{ .line = 9, .column = 0, .message = "m" });
    try testing.expectEqual(@as(u32, engine.len), beyond.start);
}

test "client_engine_check: a file a browser parses, and each way it does not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const parsed = try check(arena, "\"use strict\";\n(() => {\nconst a = 1;\n})();\n");
    try testing.expect(parsed == .parsed);

    // A regular expression where a handler's code was to be; a name
    // declared twice (an early error tree-sitter does not report); a
    // scope left open; module syntax, which a classic script has none of.
    const cases = [_]struct { engine: []const u8, line: u32, at: []const u8 }{
        .{
            .engine = "\"use strict\";\n(() => {\n" ++
                "const h = function () { /assets/a.txt };\n})();\n",
            .line = 3,
            .at = "/",
        },
        .{ .engine = "\"use strict\";\nconst a = 1;\nconst a = 2;\n", .line = 3, .at = "a" },
        .{ .engine = "\"use strict\";\n(() => {\nconst a = 1;\n", .line = 4, .at = "" },
        .{ .engine = "\"use strict\";\nexport const evil = 1\n", .line = 2, .at = "e" },
    };
    for (cases) |case| {
        const checked = try check(arena, case.engine);
        try testing.expect(checked == .refused);
        try testing.expectEqual(case.line, checked.refused.line);
        try testing.expect(checked.refused.message.len > 0);
        const span = span_of(case.engine, checked.refused);
        try testing.expectEqualStrings(case.at, case.engine[span.start..span.end]);
    }
}
