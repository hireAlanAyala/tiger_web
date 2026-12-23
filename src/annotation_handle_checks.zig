//! A sidecar `[handle]` read as statements: which `return`s are the
//! handle's own (`handle_read`), not those of a function written inside
//! it (`items.filter(function (i) { return i.qty > 5; })`), in which of
//! its blocks each is, and the status each returns (`return_branches`,
//! `handle_statuses`), and which returns a write or a dispatch can
//! reach (`refusal_after_write_check`), and that each write that can
//! miss says its rows (`write_rows_check`): the rules of
//! `docs/plans/audit-build-1.md`,
//! section 2, that need the handle's control flow and not only its
//! words. In a file of its own because the scanner and its body checks
//! are near the 256 KiB a file may have (tidy, "tidy no large blobs").
//!
//! TypeScript only. A Zig handle's status is a field of its project's
//! `Status` enum, which the Zig compiler holds it to; the scanner reads
//! its statuses by its adapter's patterns (`extract_statuses_from_body`).
//!
//! What this reads is code: comments, strings, template literals and
//! regular expressions are skipped whole, so a brace or a `return` in
//! one is text. A `return` inside a template's `${...}` is in a function
//! written there, so skipping the template loses none of the handle's.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const annotation_binding = @import("annotation_binding.zig");
const diagnostic = @import("build_diagnostic.zig");

const Annotation = scanner.Annotation;
const StatusSet = scanner.StatusSet;
const Diagnostics = diagnostic.List;
const Kind = diagnostic.Kind;
const Span = diagnostic.Span;
const Function = annotation_binding.Function;
const is_identifier_char = body_checks.is_identifier_char;
const skip_balanced = body_checks.skip_balanced;
const skip_string_literal = body_checks.skip_string_literal;

/// One of the handle's own blocks: its body, or a block of its own
/// statements (an `if`'s, a loop's, a `switch`'s, a `try`'s). A block of
/// a function written inside the handle, or an object literal, is not
/// one: no `return` of the handle is in it.
pub const Block = struct {
    /// The block it is in; null for the body.
    parent: ?u32,
    kind: BlockKind,
    /// The `if`/`else` chain it is a branch of, numbered from 0 in the
    /// order the chains begin: two branches of one chain never both run.
    /// Null for a block that is no branch, and for an `else` that does
    /// not follow a branch written in braces.
    chain: ?u32,
    /// Its `{` and past its `}`, in the file's content.
    start: usize,
    end: usize,
};

pub const BlockKind = enum { body, branch, loop, statements };

/// A `return` of the handle itself.
pub const Return = struct {
    /// Its `return`; for an arrow whose body is an expression, the body.
    keyword: Span,
    /// What it returns, without the white space around it: empty for a
    /// `return` that returns nothing.
    expression: Span,
    /// The innermost of the handle's own blocks it is in.
    block: u32,
};

/// A write or a dispatch the handle records: `db.execute(` or
/// `worker.<name>(`, in its own code or in a function written inside it.
pub const Write = struct {
    /// `db.execute` or `worker.<name>`.
    call: Span,
    /// The innermost of the handle's own blocks it is in.
    block: u32,
};

/// What `handle_read` read of one handle. Its lists are bounded by the
/// handle's length: each entry is at a different place in it.
pub const HandleCode = struct {
    blocks: std.ArrayList(Block),
    returns: std.ArrayList(Return),
    writes: std.ArrayList(Write),

    pub fn deinit(code: *HandleCode) void {
        code.blocks.deinit();
        code.returns.deinit();
        code.writes.deinit();
    }

    /// Whether block `inner` is `outer` or inside it.
    pub fn block_within(code: *const HandleCode, inner: u32, outer: u32) bool {
        var at: ?u32 = inner;
        // A block's parent is a block read before it: the walk up ends.
        for (0..code.blocks.items.len) |_| {
            const block = at orelse return false;
            if (block == outer) return true;
            assert(code.blocks.items[block].parent == null or
                code.blocks.items[block].parent.? < block);
            at = code.blocks.items[block].parent;
        } else return false;
    }
};

/// The handle's own blocks, returns, writes and dispatches, read from
/// its body. `line_comment` is its language's (`//`).
pub fn handle_read(
    allocator: std.mem.Allocator,
    content: []const u8,
    function: Function,
    line_comment: []const u8,
) !HandleCode {
    assert(function.body.end <= content.len);
    assert(line_comment.len > 0);
    var walk: Walk = .{
        .content = content,
        .line_comment = line_comment,
        .code = .{
            .blocks = std.ArrayList(Block).init(allocator),
            .returns = std.ArrayList(Return).init(allocator),
            .writes = std.ArrayList(Write).init(allocator),
        },
        .stack = std.ArrayList(Open).init(allocator),
    };
    errdefer walk.code.deinit();
    defer walk.stack.deinit();

    const body = function.body;
    try walk.code.blocks.append(.{
        .parent = null,
        .kind = .body,
        .chain = null,
        .start = body.start -| 1,
        .end = body.end,
    });
    switch (function.body_kind) {
        .block => {
            assert(content[body.end - 1] == '}');
            try walk.run(body.start, body.end - 1);
        },
        .expression => {
            // An arrow whose body is an expression returns it.
            try walk.run(body.start, body.end);
            try walk.code.returns.append(.{ .keyword = body, .expression = body, .block = 0 });
        },
    }
    assert(walk.code.blocks.items.len >= 1);
    return walk.code;
}

/// A bracket that is open where the walk is: a brace (one of the
/// handle's own blocks, or not), a parenthesis or a square bracket.
const Open = struct {
    char: u8,
    /// The handle's own block the brace opens; null for any other.
    block: ?u32,
    /// For a `(`: the word just before it (`if`, `for`, a function's
    /// name), which says what a `{` after its `)` opens.
    word: ?Span,
};

/// The last thing of code the walk passed, which says what a `{` opens
/// and whether a `/` begins a regular expression.
const Previous = union(enum) {
    none,
    word: Span,
    /// A `)`, with the word before its `(`.
    close_paren: ?Span,
    /// A `}` of one of the handle's own blocks, with its chain.
    close_brace: ?u32,
    arrow,
    /// A string, a number, a `]`, or any other punctuation.
    other: u8,
};

const Walk = struct {
    content: []const u8,
    line_comment: []const u8,
    code: HandleCode,
    stack: std.ArrayList(Open),
    previous: Previous = .none,
    /// Brackets open that are not the handle's own blocks: while any
    /// is, a `return` is not the handle's.
    foreign: u32 = 0,
    /// The chain the next `if` continues (after `else`) or begins.
    chain_next: u32 = 0,
    /// The chain of the `if` whose `(` the walk is past: its `{` is a
    /// branch of it.
    chain_pending: ?u32 = null,
    /// For an `else` the walk is just past: the chain of the branch in
    /// braces it follows, or null when it follows none.
    else_of: ?u32 = null,

    fn run(walk: *Walk, start: usize, end: usize) !void {
        assert(start <= end);
        assert(end <= walk.content.len);
        var pos = start;
        while (pos < end) {
            const next = try walk.step(pos, end);
            assert(next > pos);
            pos = next;
        }
    }

    /// One thing of code at `pos`, and where the next begins.
    fn step(walk: *Walk, pos: usize, end: usize) !usize {
        const content = walk.content;
        const char = content[pos];
        if (code_skip(content, pos, end, walk.line_comment)) |skipped| return skipped;
        if (char == '"' or char == '\'' or char == '`') {
            walk.previous = .{ .other = '"' };
            return @min(skip_string_literal(content, pos), end);
        }
        if (char == '/' and walk.regex_may_begin()) {
            walk.previous = .{ .other = '"' };
            return regex_skip(content, pos, end);
        }
        if (is_identifier_char(char)) return walk.word(pos, end);
        if (std.mem.startsWith(u8, content[pos..end], "=>")) {
            walk.previous = .arrow;
            return pos + 2;
        }
        switch (char) {
            '{' => try walk.brace_open(pos),
            '(', '[' => try walk.bracket_open(pos),
            '}', ')', ']' => walk.close(pos),
            else => if (!std.ascii.isWhitespace(char)) {
                walk.previous = .{ .other = char };
            },
        }
        return pos + 1;
    }

    fn word(walk: *Walk, pos: usize, end: usize) !usize {
        const content = walk.content;
        var word_end = pos;
        while (word_end < end and is_identifier_char(content[word_end])) word_end += 1;
        assert(word_end > pos);
        const span: Span = .{ .start = @intCast(pos), .end = @intCast(word_end) };
        const text = content[pos..word_end];
        const member = switch (walk.previous) {
            .other => |other| other == '.',
            else => false,
        };
        if (!member) {
            if (std.mem.eql(u8, text, "return") and walk.foreign == 0) {
                try walk.code.returns.append(.{
                    .keyword = span,
                    .expression = expression_read(content, word_end, end, walk.line_comment),
                    .block = walk.block_innermost(),
                });
            }
            if (write_call(content, pos, word_end, end)) |call| {
                try walk.code.writes.append(.{ .call = call, .block = walk.block_innermost() });
            }
            if (std.mem.eql(u8, text, "if")) {
                walk.chain_pending = walk.chain_continued() orelse chain: {
                    walk.chain_next += 1;
                    break :chain walk.chain_next - 1;
                };
            }
            if (std.mem.eql(u8, text, "else")) {
                walk.else_of = switch (walk.previous) {
                    .close_brace => |chain| chain,
                    else => null,
                };
            }
        }
        walk.previous = .{ .word = span };
        return word_end;
    }

    /// The chain an `if` just after `else` continues, when the `else`
    /// follows a branch written in braces.
    fn chain_continued(walk: *const Walk) ?u32 {
        const previous = switch (walk.previous) {
            .word => |previous| previous,
            else => return null,
        };
        if (!std.mem.eql(u8, previous.text(walk.content), "else")) return null;
        return walk.else_of;
    }

    fn brace_open(walk: *Walk, pos: usize) !void {
        assert(walk.content[pos] == '{');
        const kind = walk.brace_kind();
        if (walk.foreign > 0 or kind == null) {
            try walk.stack.append(.{ .char = '{', .block = null, .word = null });
            walk.foreign += 1;
        } else {
            const block: u32 = @intCast(walk.code.blocks.items.len);
            try walk.code.blocks.append(.{
                .parent = walk.block_innermost(),
                .kind = kind.?.kind,
                .chain = kind.?.chain,
                .start = pos,
                .end = pos,
            });
            try walk.stack.append(.{ .char = '{', .block = block, .word = null });
        }
        walk.previous = .{ .other = '{' };
    }

    const BraceKind = struct { kind: BlockKind, chain: ?u32 };

    /// What a `{` the walk is at opens, by what came before it: one of
    /// the handle's own blocks, or null for a function's body or an
    /// object literal.
    fn brace_kind(walk: *Walk) ?BraceKind {
        const content = walk.content;
        switch (walk.previous) {
            .close_paren => |before| {
                const keyword = (before orelse return null).text(content);
                if (std.mem.eql(u8, keyword, "if")) {
                    const chain = walk.chain_pending;
                    walk.chain_pending = null;
                    return .{ .kind = .branch, .chain = chain };
                }
                for ([_][]const u8{ "for", "while" }) |loop| {
                    if (std.mem.eql(u8, keyword, loop)) return .{ .kind = .loop, .chain = null };
                }
                for ([_][]const u8{ "switch", "catch", "with" }) |statement| {
                    if (std.mem.eql(u8, keyword, statement)) {
                        return .{ .kind = .statements, .chain = null };
                    }
                }
                return null;
            },
            .word => |before| {
                const keyword = before.text(content);
                if (std.mem.eql(u8, keyword, "else")) {
                    return .{ .kind = .branch, .chain = walk.else_of };
                }
                if (std.mem.eql(u8, keyword, "do")) return .{ .kind = .loop, .chain = null };
                for ([_][]const u8{ "try", "finally", "catch" }) |statement| {
                    if (std.mem.eql(u8, keyword, statement)) {
                        return .{ .kind = .statements, .chain = null };
                    }
                }
                return null;
            },
            // A block where a statement begins: after `;`, a block, a
            // `case "x":`, or at the start of the body.
            .none, .close_brace => return .{ .kind = .statements, .chain = null },
            .other => |other| return switch (other) {
                ';', '{', ':' => .{ .kind = .statements, .chain = null },
                else => null,
            },
            .arrow => return null,
        }
    }

    fn bracket_open(walk: *Walk, pos: usize) !void {
        const char = walk.content[pos];
        assert(char == '(' or char == '[');
        const before: ?Span = switch (walk.previous) {
            .word => |before| before,
            else => null,
        };
        try walk.stack.append(.{ .char = char, .block = null, .word = before });
        walk.foreign += 1;
        walk.previous = .{ .other = char };
    }

    /// A closing bracket. One that closes nothing open (code the
    /// language's own compiler refuses) is passed over.
    fn close(walk: *Walk, pos: usize) void {
        const char = walk.content[pos];
        const open = walk.stack.pop() orelse {
            walk.previous = .{ .other = char };
            return;
        };
        if (open.block) |block| {
            walk.code.blocks.items[block].end = pos + 1;
            walk.previous = .{ .close_brace = walk.code.blocks.items[block].chain };
            return;
        }
        assert(walk.foreign > 0);
        walk.foreign -= 1;
        walk.previous = if (char == ')') .{ .close_paren = open.word } else .{ .other = char };
    }

    /// The innermost of the handle's own blocks open: the body when
    /// none of its blocks is.
    fn block_innermost(walk: *const Walk) u32 {
        var index = walk.stack.items.len;
        while (index > 0) {
            index -= 1;
            if (walk.stack.items[index].block) |block| return block;
        }
        return 0;
    }

    /// A `/` here begins a regular expression, not a division: what came
    /// before it is not a value.
    fn regex_may_begin(walk: *const Walk) bool {
        return switch (walk.previous) {
            .none, .arrow => true,
            .word => |before| std.mem.eql(u8, before.text(walk.content), "return"),
            .close_paren, .close_brace => false,
            .other => |other| std.mem.indexOfScalar(u8, "(,=:[!&|?{};+-*%<>~^", other) != null,
        };
    }
};

/// Past a comment at `pos`, or null when none begins there.
fn code_skip(content: []const u8, pos: usize, end: usize, line_comment: []const u8) ?usize {
    assert(pos < end);
    const rest = content[pos..end];
    if (std.mem.startsWith(u8, rest, line_comment)) {
        return std.mem.indexOfScalarPos(u8, content[0..end], pos, '\n') orelse end;
    }
    if (std.mem.startsWith(u8, rest, "/*")) {
        const close = std.mem.indexOfPos(u8, content[0..end], pos + 2, "*/") orelse return end;
        return close + 2;
    }
    return null;
}

/// Past a regular expression literal at `pos`, its `/`: to the `/` that
/// closes it, not one escaped or in a class (`[/]`), and its flags; or
/// to the end of its line, when it does not close there.
fn regex_skip(content: []const u8, pos: usize, end: usize) usize {
    assert(content[pos] == '/');
    var at = pos + 1;
    var class = false;
    while (at < end) : (at += 1) {
        switch (content[at]) {
            '\\' => at += 1,
            '[' => class = true,
            ']' => class = false,
            '\n' => return at,
            '/' => if (!class) {
                at += 1;
                while (at < end and is_identifier_char(content[at])) at += 1;
                return at;
            },
            else => {},
        }
    }
    return end;
}

/// `db.execute`, `ctx.write` or `worker.<name>` for the word `db`,
/// `ctx` or `worker` at `start`, when a call follows: what records a
/// write (the SDK's two ways, `dispatch.ts`) or a dispatch.
fn write_call(content: []const u8, start: usize, word_end: usize, end: usize) ?Span {
    assert(start < word_end);
    const text = content[start..word_end];
    const method: ?[]const u8 = if (std.mem.eql(u8, text, "db"))
        "execute"
    else if (std.mem.eql(u8, text, "ctx"))
        "write"
    else if (std.mem.eql(u8, text, body_checks.primitive_worker))
        null
    else
        return null;
    if (word_end == end or content[word_end] != '.') return null;
    var name_end = word_end + 1;
    while (name_end < end and is_identifier_char(content[name_end])) name_end += 1;
    if (name_end == word_end + 1) return null;
    if (method) |name| {
        if (!std.mem.eql(u8, content[word_end + 1 .. name_end], name)) return null;
    }
    var after = name_end;
    while (after < end and (content[after] == ' ' or content[after] == '\t')) after += 1;
    if (after == end or content[after] != '(') return null;
    return .{ .start = @intCast(start), .end = @intCast(name_end) };
}

/// What a `return` whose word ends at `from` returns: to the `;` that
/// ends its statement, or the bracket that closes around it, or the end
/// of its line when the next line does not go on with it (JavaScript
/// ends a statement there). Without the white space and comments around
/// it.
fn expression_read(content: []const u8, from: usize, end: usize, line_comment: []const u8) Span {
    assert(from <= end);
    var depth: u32 = 0;
    var pos = from;
    var code_start: ?usize = null;
    var code_end: usize = from;
    while (pos < end) {
        if (code_skip(content, pos, end, line_comment)) |skipped| {
            pos = skipped;
            continue;
        }
        const char = content[pos];
        if (depth == 0) {
            if (char == ';' or char == '}' or char == ')' or char == ']') break;
            if (char == '\n' and !line_goes_on(content, code_start, code_end, pos, end)) break;
        }
        if (std.ascii.isWhitespace(char)) {
            pos += 1;
            continue;
        }
        if (code_start == null) code_start = pos;
        if (char == '"' or char == '\'' or char == '`') {
            pos = @min(skip_string_literal(content, pos), end);
        } else {
            if (char == '(' or char == '[' or char == '{') depth += 1;
            if (char == ')' or char == ']' or char == '}') depth -= 1;
            pos += 1;
        }
        code_end = pos;
    }
    const start = code_start orelse from;
    assert(start <= code_end);
    return .{ .start = @intCast(start), .end = @intCast(@max(start, code_end)) };
}

/// Whether a returned expression goes on past the line break at
/// `newline`: it has begun, and its line ends with an operator or the
/// next line begins with one (`?`, `:`, `.`, `&&`, `||`, `+`, ...).
fn line_goes_on(
    content: []const u8,
    code_start: ?usize,
    code_end: usize,
    newline: usize,
    end: usize,
) bool {
    assert(content[newline] == '\n');
    // `return` and a line break returns nothing.
    if (code_start == null) return false;
    assert(code_end > 0);
    const operators = "?:.&|+-*/%=<>,!^(";
    if (std.mem.indexOfScalar(u8, operators, content[code_end - 1]) != null) return true;
    var next = newline + 1;
    while (next < end and std.ascii.isWhitespace(content[next])) next += 1;
    if (next == end) return false;
    return std.mem.indexOfScalar(u8, "?:.&|+*/%=<>,^", content[next]) != null;
}

// =====================================================================
// What a return returns: a literal status
//
// A literal status is a string literal of `[a-z0-9_]+`, an object
// literal whose own `status:` is one, or a conditional (`a ? x : y`) of
// those; `as const` after any of them, and parentheses around it, are
// allowed. Anything else (a variable, a call, a template, a `status:`
// in a nested object) is a status the build cannot read: the build
// collects an operation's statuses from its handle's returns, so each
// is written out.
// =====================================================================

/// One status a return may give: a branch of its conditionals.
pub const Branch = union(enum) {
    status: struct {
        /// The status's name, inside its quotes.
        name: Span,
        /// The object's own `keep: true`, when it has one.
        keep: ?Span,
    },
    refused: struct { kind: Kind, at: Span },
};

/// The most branches of one return the build reads: its conditionals
/// nested, a branch each. A handle that needs more writes them as
/// returns of their own.
pub const branches_max = 16;

pub const Branches = struct {
    items: [branches_max]Branch = undefined,
    count: u32 = 0,

    fn add(branches: *Branches, branch: Branch) void {
        assert(branches.count < branches_max);
        branches.items[branches.count] = branch;
        branches.count += 1;
    }

    pub fn slice(branches: *const Branches) []const Branch {
        return branches.items[0..branches.count];
    }
};

/// The statuses `returned` gives, one branch for each of its
/// conditionals' ends, in the order they are written; a branch that is
/// not a literal status is refused at its text. A return of nothing is
/// refused at its `return`.
pub fn return_branches(content: []const u8, returned: Return) Branches {
    var branches: Branches = .{};
    if (returned.expression.start == returned.expression.end) {
        branches.add(.{ .refused = .{ .kind = .status_not_literal, .at = returned.keyword } });
        return branches;
    }
    // The ends still to read, the last first: a conditional's two ends
    // are pushed else first, so that its then is read first.
    var pending: [branches_max]Span = undefined;
    var pending_count: u32 = 1;
    pending[0] = returned.expression;
    while (pending_count > 0) {
        pending_count -= 1;
        const part = expression_trim(content, pending[pending_count]);
        if (conditional_split(content, part)) |ends| {
            if (pending_count + branches.count + 2 > branches_max) {
                branches.add(.{ .refused = .{ .kind = .status_not_literal, .at = part } });
                continue;
            }
            pending[pending_count] = ends.otherwise;
            pending[pending_count + 1] = ends.then;
            pending_count += 2;
            continue;
        }
        branches.add(literal_status(content, part));
    }
    assert(branches.count >= 1);
    return branches;
}

/// `part` without white space around it, `as const` after it, or the
/// parentheses that hold all of it.
fn expression_trim(content: []const u8, part: Span) Span {
    var span = part;
    // Each pass removes at least one character, or the loop ends.
    for (0..content.len + 1) |_| {
        const text = span.text(content);
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        const lead: u32 = @intCast(std.mem.indexOf(u8, text, trimmed).?);
        var next: Span = .{ .start = span.start + lead, .end = span.start + lead +
            @as(u32, @intCast(trimmed.len)) };
        const next_text = next.text(content);
        if (std.mem.endsWith(u8, next_text, "as const")) {
            const before = next_text[0 .. next_text.len - "as const".len];
            if (before.len > 0 and std.ascii.isWhitespace(before[before.len - 1])) {
                next.end -= @intCast("as const".len);
            }
        } else if (next_text.len >= 2 and next_text[0] == '(' and
            skip_balanced(content[0..next.end], next.start, '(', ')') == next.end)
        {
            next = .{ .start = next.start + 1, .end = next.end - 1 };
        }
        if (next.start == span.start and next.end == span.end) return span;
        span = next;
    } else unreachable;
}

const Conditional = struct { then: Span, otherwise: Span };

/// A conditional's two ends, `c ? then : otherwise`, split at its own
/// `?` and the `:` that matches it, outside brackets and strings; null
/// when `part` is not a conditional. `?.` and `??` are not its `?`.
fn conditional_split(content: []const u8, part: Span) ?Conditional {
    const question = top_level_find(content, part, '?', 0) orelse return null;
    // The `:` of this `?`: past the `?`s and `:`s of conditionals
    // nested in its then.
    var nested: u32 = 0;
    var pos: usize = question + 1;
    while (top_level_find(content, .{ .start = @intCast(pos), .end = part.end }, ':', '?')) |at| {
        if (content[at] == '?') {
            nested += 1;
        } else if (nested == 0) {
            return .{
                .then = .{ .start = @intCast(question + 1), .end = @intCast(at) },
                .otherwise = .{ .start = @intCast(at + 1), .end = part.end },
            };
        } else {
            nested -= 1;
        }
        pos = at + 1;
    }
    return null;
}

/// The first `char` (or `other`, when not 0) of `part` outside its
/// brackets, strings and comments; a `?` of `?.` or `??` is not one.
fn top_level_find(content: []const u8, part: Span, char: u8, other: u8) ?usize {
    var depth: u32 = 0;
    var pos: usize = part.start;
    while (pos < part.end) {
        const at = content[pos];
        if (at == '"' or at == '\'' or at == '`') {
            pos = skip_string_literal(content[0..part.end], pos);
            continue;
        }
        if (at == '(' or at == '[' or at == '{') depth += 1;
        if ((at == ')' or at == ']' or at == '}') and depth > 0) depth -= 1;
        if (at == '?' and pos + 1 < part.end and
            (content[pos + 1] == '.' or content[pos + 1] == '?'))
        {
            pos += 2;
            continue;
        }
        if (depth == 0 and (at == char or (other != 0 and at == other))) return pos;
        pos += 1;
    }
    return null;
}

/// One end of a return, which is a literal status or is refused.
fn literal_status(content: []const u8, part: Span) Branch {
    const text = part.text(content);
    const refused_here: Branch = .{ .refused = .{ .kind = .status_not_literal, .at = part } };
    if (text.len == 0) return refused_here;
    if (text[0] == '"' or text[0] == '\'') return string_status(content, part, null);
    if (text[0] == '{' and skip_balanced(content[0..part.end], part.start, '{', '}') == part.end) {
        return object_status(content, part);
    }
    return refused_here;
}

/// A string literal that is all of `part`, as a status: refused when it
/// is not one string, and spelled wrong when its text is not
/// `[a-z0-9_]+` (`"sold-out"`, `""`).
fn string_status(content: []const u8, part: Span, keep: ?Span) Branch {
    const text = part.text(content);
    assert(text.len > 0);
    assert(text[0] == '"' or text[0] == '\'');
    if (skip_string_literal(content[0..part.end], part.start) != part.end or text.len < 2 or
        text[text.len - 1] != text[0])
    {
        return .{ .refused = .{ .kind = .status_not_literal, .at = part } };
    }
    const name: Span = .{ .start = part.start + 1, .end = part.end - 1 };
    for (name.text(content)) |char| {
        const allowed = std.ascii.isLower(char) or std.ascii.isDigit(char) or char == '_';
        if (!allowed) return .{ .refused = .{ .kind = .status_spelling, .at = part } };
    }
    if (name.start == name.end) return .{ .refused = .{ .kind = .status_spelling, .at = part } };
    return .{ .status = .{ .name = name, .keep = keep } };
}

/// An object literal that is all of `part`: its own `status:`, which is
/// a string literal, and its own `keep: true`, if it has one.
fn object_status(content: []const u8, part: Span) Branch {
    assert(content[part.start] == '{');
    assert(content[part.end - 1] == '}');
    var status: ?Span = null;
    var keep: ?Span = null;
    var entries = EntryIterator{ .content = content, .pos = part.start + 1, .end = part.end - 1 };
    while (entries.next()) |entry| {
        const key = entry.key orelse continue;
        const key_text = key.text(content);
        if (std.mem.eql(u8, key_text, "status")) {
            status = entry.value orelse key;
        } else if (std.mem.eql(u8, key_text, "keep")) {
            const value = expression_trim(content, entry.value orelse continue);
            if (std.mem.eql(u8, value.text(content), "true")) keep = key;
        }
    }
    const value = expression_trim(content, status orelse
        return .{ .refused = .{ .kind = .status_not_literal, .at = part } });
    const value_text = value.text(content);
    if (value_text.len > 0 and (value_text[0] == '"' or value_text[0] == '\'')) {
        return string_status(content, value, keep);
    }
    return .{ .refused = .{ .kind = .status_not_literal, .at = value } };
}

/// The entries of an object literal, between its braces: each split at
/// the commas outside its brackets and strings, with its key when it
/// begins with a name (`status: "ok"`, or `status` alone) and the value
/// after its `:`.
const EntryIterator = struct {
    content: []const u8,
    pos: usize,
    end: usize,

    const Entry = struct { key: ?Span, value: ?Span };

    fn next(entries: *EntryIterator) ?Entry {
        const content = entries.content;
        if (entries.pos >= entries.end) return null;
        const part: Span = .{ .start = @intCast(entries.pos), .end = @intCast(entries.end) };
        const comma = top_level_find(content, part, ',', 0) orelse entries.end;
        const entry = expression_trim(content, .{
            .start = @intCast(entries.pos),
            .end = @intCast(comma),
        });
        entries.pos = comma + 1;
        const text = entry.text(content);
        var key_end: usize = 0;
        while (key_end < text.len and is_identifier_char(text[key_end])) key_end += 1;
        if (key_end == 0) return .{ .key = null, .value = null };
        const key: Span = .{
            .start = entry.start,
            .end = entry.start + @as(u32, @intCast(key_end)),
        };
        var colon = key_end;
        while (colon < text.len and std.ascii.isWhitespace(text[colon])) colon += 1;
        if (colon == text.len) return .{ .key = key, .value = null };
        if (text[colon] != ':') return .{ .key = null, .value = null };
        return .{ .key = key, .value = .{
            .start = entry.start + @as(u32, @intCast(colon + 1)),
            .end = entry.end,
        } };
    }
};

/// The statuses a sidecar handle returns, read from its own returns,
/// with `ok`, which every handle may return (an annotation with no
/// function answers it). Each return that is not a literal status, or
/// is one spelled wrong, is refused in `diagnostics`, under `handle`.
pub fn handle_statuses(
    diagnostics: *Diagnostics,
    handle: Annotation,
    content: []const u8,
    code: *const HandleCode,
) StatusSet {
    assert(handle.phase == .execute);
    var statuses: StatusSet = .{};
    for (code.returns.items) |returned| {
        const branches = return_branches(content, returned);
        for (branches.slice()) |branch| switch (branch) {
            .status => |status| statuses.add(status.name.text(content)),
            .refused => |refused| diagnostics.add(diagnostic.make(
                refused.kind,
                handle.file_index,
                refused.at,
                .{ .annotation = handle.span },
            )),
        };
    }
    statuses.add("ok");
    assert(scanner.has_name(&statuses, "ok"));
    return statuses;
}

// =====================================================================
// No refusal after a write
//
// A handle decides before it writes: a return of a status that is not
// `ok` that can be reached after a `db.execute` or a `worker.` call is
// refused, unless it says its writes are kept (`keep: true`). Reached:
// later than the write and not in another branch of an `if`/`else`
// chain the write is in, or anywhere in a loop that writes (its next
// turn comes after the write). An `else` that does not follow a branch
// in braces, and the cases of a `switch`, are taken as reached: the
// build errs towards refusing. A `keep` that no write can reach, or on
// `ok`, says nothing and is refused as well.
// =====================================================================

/// The first write or dispatch from which `returned` can be reached,
/// or null when none can reach it.
pub fn write_reaching(code: *const HandleCode, returned: Return) ?Write {
    for (code.writes.items) |write| {
        if (loop_around_both(code, write, returned)) return write;
        if (write.call.start >= returned.keyword.start) continue;
        if (branches_apart(code, write.block, returned.block)) continue;
        return write;
    }
    return null;
}

/// Whether a loop the return is in holds the write too.
fn loop_around_both(code: *const HandleCode, write: Write, returned: Return) bool {
    var at: ?u32 = returned.block;
    for (0..code.blocks.items.len) |_| {
        const index = at orelse return false;
        const block = code.blocks.items[index];
        if (block.kind == .loop and write.call.start >= block.start and
            write.call.end <= block.end) return true;
        at = block.parent;
    } else return false;
}

/// Whether blocks `a` and `b` are in two branches of one `if`/`else`
/// chain: one never runs after the other.
fn branches_apart(code: *const HandleCode, a: u32, b: u32) bool {
    var at_a: ?u32 = a;
    for (0..code.blocks.items.len) |_| {
        const index_a = at_a orelse return false;
        const block_a = code.blocks.items[index_a];
        if (block_a.chain) |chain| {
            var at_b: ?u32 = b;
            for (0..code.blocks.items.len) |_| {
                const index_b = at_b orelse break;
                const block_b = code.blocks.items[index_b];
                if (index_b != index_a and block_b.chain == chain) return true;
                at_b = block_b.parent;
            }
        }
        at_a = block_a.parent;
    } else return false;
}

/// Each return of a status that is not `ok` that a write or a dispatch
/// can reach, refused at its status, unless it keeps the writes; and
/// each `keep` that says nothing, refused at it.
pub fn refusal_after_write_check(
    diagnostics: *Diagnostics,
    handle: Annotation,
    content: []const u8,
    code: *const HandleCode,
) void {
    assert(handle.phase == .execute);
    for (code.returns.items) |returned| {
        const reaching = write_reaching(code, returned);
        const branches = return_branches(content, returned);
        for (branches.slice()) |branch| {
            const status = switch (branch) {
                .status => |status| status,
                // Refused already, as a status the build cannot read.
                .refused => continue,
            };
            const ok = std.mem.eql(u8, status.name.text(content), "ok");
            if (status.keep) |keep| {
                if (ok or reaching == null) {
                    diagnostics.add(diagnostic.make(.keep_without_write, handle.file_index, keep, .{
                        .annotation = handle.span,
                    }));
                }
                continue;
            }
            if (ok) continue;
            const write = reaching orelse continue;
            diagnostics.add(diagnostic.make(.write_before_refusal, handle.file_index, .{
                .start = status.name.start - 1,
                .end = status.name.end + 1,
            }, .{
                .annotation = handle.span,
                .related = .{ .file = handle.file_index, .span = write.call },
            }));
        }
    }
}

// =====================================================================
// Every write that can miss says its rows
//
// A write whose SQL can change no row, or more than one, says how many
// it expects: an `UPDATE`, a `DELETE` and an `INSERT ... ON CONFLICT`
// end with `.expectRows(n)`, `n` a whole number written out, or
// `.expectRows("any")`. A plain `INSERT` makes its row or fails on a
// constraint, and needs none. The server compares SQLite's count of the
// rows the statement changed (`storage.zig`, `execute_raw`). A write
// whose SQL is not written out at the call is refused for that
// (`sql_not_literal`), not here.
// =====================================================================

/// Each `db.execute` or `ctx.write` whose SQL can miss and that does not
/// say its rows, refused at the call; and each `.expectRows` whose
/// count is not written out, refused at the count.
pub fn write_rows_check(
    diagnostics: *Diagnostics,
    handle: Annotation,
    content: []const u8,
    code: *const HandleCode,
    line_comment: []const u8,
) void {
    assert(handle.phase == .execute);
    const body = handle.binding.function.body;
    for (code.writes.items) |write| {
        const call = write_call_read(content, write.call, body.end, line_comment) orelse continue;
        if (!sql_can_miss(call.sql.text(content))) continue;
        const at: Span = if (call.rows) |rows|
            rows_refused(content, rows) orelse continue
        else
            write.call;
        diagnostics.add(diagnostic.make(.write_rows_unstated, handle.file_index, at, .{
            .annotation = handle.span,
        }));
    }
}

/// A write call as the check reads it: its SQL, when a string written
/// out is its first argument (inside `[` for `ctx.write`), and the
/// count of `.expectRows(...)` after its closing parenthesis.
const WriteCall = struct { sql: Span, rows: ?Span };

fn write_call_read(
    content: []const u8,
    call: Span,
    end: usize,
    line_comment: []const u8,
) ?WriteCall {
    assert(call.end <= end);
    const text = call.text(content);
    // A dispatch (`worker.<name>`) writes no SQL.
    const ctx_write = std.mem.eql(u8, text, "ctx.write");
    if (!ctx_write and !std.mem.eql(u8, text, "db.execute")) return null;
    var pos = space_skip(content, call.end, end, line_comment);
    if (pos == end or content[pos] != '(') return null;
    const open = pos;
    pos = space_skip(content, pos + 1, end, line_comment);
    if (ctx_write) {
        if (pos == end or content[pos] != '[') return null;
        pos = space_skip(content, pos + 1, end, line_comment);
    }
    if (pos == end) return null;
    const quote = content[pos];
    if (quote != '"' and quote != '\'' and quote != '`') return null;
    const string_end = skip_string_literal(content[0..end], pos);
    if (string_end <= pos + 1 or content[string_end - 1] != quote) return null;
    const sql: Span = .{ .start = @intCast(pos + 1), .end = @intCast(string_end - 1) };
    // A template with a substitution is not written out.
    if (quote == '`' and std.mem.indexOf(u8, sql.text(content), "${") != null) return null;
    const close = skip_balanced(content[0..end], open, '(', ')') orelse return null;
    const after = space_skip(content, close, end, line_comment);
    const method = ".expectRows";
    if (!std.mem.startsWith(u8, content[after..end], method)) return .{ .sql = sql, .rows = null };
    const rows_open = space_skip(content, after + method.len, end, line_comment);
    if (rows_open == end or content[rows_open] != '(') return .{ .sql = sql, .rows = null };
    const rows_close = skip_balanced(content[0..end], rows_open, '(', ')') orelse
        return .{ .sql = sql, .rows = null };
    return .{ .sql = sql, .rows = expression_trim(content, .{
        .start = @intCast(rows_open + 1),
        .end = @intCast(rows_close - 1),
    }) };
}

/// Past white space and comments from `pos`.
fn space_skip(content: []const u8, from: usize, end: usize, line_comment: []const u8) usize {
    var pos = from;
    while (pos < end) {
        if (std.ascii.isWhitespace(content[pos])) {
            pos += 1;
        } else if (code_skip(content, pos, end, line_comment)) |skipped| {
            pos = skipped;
        } else break;
    }
    return pos;
}

/// The count `.expectRows` was given, when it is not a whole number
/// written out or `"any"`: where to refuse it. Null when it is one.
fn rows_refused(content: []const u8, rows: Span) ?Span {
    const text = rows.text(content);
    if (text.len == 0) return rows;
    if (std.mem.eql(u8, text, "\"any\"") or std.mem.eql(u8, text, "'any'")) return null;
    if (text.len > 10) return rows;
    for (text) |char| if (!std.ascii.isDigit(char)) return rows;
    _ = std.fmt.parseInt(u32, text, 10) catch return rows;
    return null;
}

/// Whether a write's SQL can change no row or more than one: an
/// `UPDATE`, a `DELETE`, or an `INSERT` with `ON CONFLICT` (an upsert,
/// which may update a row or, with `DO NOTHING`, change none).
pub fn sql_can_miss(sql: []const u8) bool {
    const keyword = scanner.sql_first_keyword(sql) orelse return false;
    if (std.ascii.eqlIgnoreCase(keyword, "UPDATE")) return true;
    if (std.ascii.eqlIgnoreCase(keyword, "DELETE")) return true;
    if (!std.ascii.eqlIgnoreCase(keyword, "INSERT")) return false;
    return sql_words_find(sql, "ON", "CONFLICT");
}

/// Whether `first` then `second` are two words of `sql`, one after the
/// other with only white space between, outside a '...' string.
fn sql_words_find(sql: []const u8, first: []const u8, second: []const u8) bool {
    var in_string = false;
    var index: usize = 0;
    while (index < sql.len) : (index += 1) {
        if (sql[index] == '\'') in_string = !in_string;
        if (in_string) continue;
        if (index > 0 and is_identifier_char(sql[index - 1])) continue;
        if (!word_at(sql, index, first)) continue;
        var next = index + first.len;
        if (next == sql.len or !std.ascii.isWhitespace(sql[next])) continue;
        while (next < sql.len and std.ascii.isWhitespace(sql[next])) next += 1;
        if (word_at(sql, next, second)) return true;
    }
    return false;
}

/// `word`, in any case, at `index` of `sql`, and no identifier going on
/// past it.
fn word_at(sql: []const u8, index: usize, word: []const u8) bool {
    if (sql.len - index < word.len) return false;
    if (!std.ascii.eqlIgnoreCase(sql[index..][0..word.len], word)) return false;
    const after = index + word.len;
    return after == sql.len or !is_identifier_char(sql[after]);
}

// =====================================================================
// SQL written out where it is run
//
// The first argument of a sidecar's `db.query`, `db.queryAll` and
// `db.execute`, and the first element of `ctx.write([...])`, is one
// string literal, or one template literal with no `${}`: the build
// checks the SQL against the schema by reading it there, and the server
// runs a prefetch's queries itself only when the build has read them. A
// constant, strings joined with `+`, a tagged template and a call are
// refused (`sql_not_literal`). A Zig handler's SQL is its project's
// constants, which its compiler checks: not read here.
// =====================================================================

/// Each call of a sidecar's prefetch or handle that runs SQL not
/// written out, refused at its first argument. Every call is read:
/// those in a nested function or in a template's `${}` run SQL as well.
pub fn sql_literal_check(
    diagnostics: *Diagnostics,
    ann: Annotation,
    content: []const u8,
    line_comment: []const u8,
) void {
    assert(ann.phase == .prefetch or ann.phase == .execute);
    assert(line_comment.len > 0);
    const body = ann.binding.function.body;
    var tokens = body_checks.CodeTokenIterator{
        .body = content[0..body.end],
        .pos = body.start,
        .line_comment = line_comment,
        .template_parts = true,
    };
    while (tokens.next()) |token| {
        if (token.member) continue;
        const open = sql_call_open(content, token.start, token.end, body.end) orelse continue;
        const argument = sql_argument(content, open, body.end, line_comment);
        if (sql_written_out(content, argument, line_comment)) continue;
        diagnostics.add(diagnostic.make(.sql_not_literal, ann.file_index, argument.shown, .{
            .annotation = ann.span,
        }));
    }
}

/// For the word at `start`, `db` or `ctx`: where the SQL of the call it
/// begins starts, past `db.query(`, `db.queryAll(`, `db.execute(` or
/// `ctx.write(` (and its `[`, when there is one). Null for any other
/// word or member.
fn sql_call_open(content: []const u8, start: usize, word_end: usize, end: usize) ?usize {
    assert(start < word_end);
    assert(word_end <= end);
    const word = content[start..word_end];
    const db = std.mem.eql(u8, word, "db");
    if (!db and !std.mem.eql(u8, word, "ctx")) return null;
    if (word_end == end or content[word_end] != '.') return null;
    var name_end = word_end + 1;
    while (name_end < end and is_identifier_char(content[name_end])) name_end += 1;
    const name = content[word_end + 1 .. name_end];
    const runs_sql = if (db)
        std.mem.eql(u8, name, "query") or std.mem.eql(u8, name, "queryAll") or
            std.mem.eql(u8, name, "execute")
    else
        std.mem.eql(u8, name, "write");
    if (!runs_sql) return null;
    var after = name_end;
    while (after < end and (content[after] == ' ' or content[after] == '\t')) after += 1;
    if (after == end or content[after] != '(') return null;
    after += 1;
    if (db) return after;
    // `ctx.write([sql, ...params])`; `ctx.write(declaration)` is read
    // as its argument whole, which is not written out.
    var bracket = after;
    while (bracket < end and std.ascii.isWhitespace(content[bracket])) bracket += 1;
    if (bracket < end and content[bracket] == '[') return bracket + 1;
    return after;
}

/// A call's first argument, from `from` (past the call's opening
/// bracket) to the `,`, `)` or `]` that ends it outside brackets,
/// strings and comments (`stop`): where its code starts, and the part of
/// it shown under the caret, its first line, or the opening bracket
/// when it is empty.
const Argument = struct { start: usize, stop: usize, shown: Span };

fn sql_argument(content: []const u8, from: usize, end: usize, line_comment: []const u8) Argument {
    assert(from > 0);
    assert(from <= end);
    const start = space_skip(content, from, end, line_comment);
    var depth: u32 = 0;
    var pos = start;
    var code_end = start;
    while (pos < end) {
        if (code_skip(content, pos, end, line_comment)) |skipped| {
            pos = skipped;
            continue;
        }
        const char = content[pos];
        if (char == '"' or char == '\'' or char == '`') {
            pos = @min(skip_string_literal(content, pos), end);
            code_end = pos;
            continue;
        }
        if (depth == 0 and (char == ',' or char == ')' or char == ']')) break;
        if (char == '(' or char == '[' or char == '{') depth += 1;
        if (depth > 0 and (char == ')' or char == ']' or char == '}')) depth -= 1;
        pos += 1;
        if (!std.ascii.isWhitespace(char)) code_end = pos;
    }
    assert(start <= code_end);
    assert(code_end <= pos);
    if (start == code_end) {
        return .{ .start = start, .stop = pos, .shown = .{
            .start = @intCast(from - 1),
            .end = @intCast(from),
        } };
    }
    const line_end = std.mem.indexOfScalarPos(u8, content[0..code_end], start, '\n') orelse
        code_end;
    const first_line = std.mem.trimRight(u8, content[start..line_end], " \t\r");
    assert(first_line.len > 0);
    return .{ .start = start, .stop = pos, .shown = .{
        .start = @intCast(start),
        .end = @intCast(start + first_line.len),
    } };
}

/// Whether an argument is one string literal, closed, or one template
/// literal with no `${}`, with only white space and comments after it.
fn sql_written_out(content: []const u8, argument: Argument, line_comment: []const u8) bool {
    assert(argument.start <= argument.stop);
    if (argument.stop - argument.start < 2) return false;
    const quote = content[argument.start];
    if (quote != '"' and quote != '\'' and quote != '`') return false;
    const literal_end = skip_string_literal(content[0..argument.stop], argument.start);
    // An unclosed string runs to the end of its line.
    if (literal_end - argument.start < 2 or content[literal_end - 1] != quote) return false;
    const after = space_skip(content, literal_end, argument.stop, line_comment);
    if (after != argument.stop) return false;
    const text = content[argument.start + 1 .. literal_end - 1];
    return quote != '`' or std.mem.indexOf(u8, text, "${") == null;
}
