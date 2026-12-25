//! A sidecar `[handle]` read as statements: which `return`s are the
//! handle's own (`handle_read`), not those of a function written inside
//! it (`items.filter(function (i) { return i.qty > 5; })`), in which of
//! its blocks each is, and the status each returns (`return_branches`,
//! `handle_statuses`), and which returns a write or a dispatch can
//! reach (`refusal_after_write_check`), and that each write that can
//! miss says its rows (`write_rows_check`), and that the handle ends by
//! returning (`return_missing_check`): the rules of
//! `docs/plans/audit-build-1.md`, section 2, that need the handle's control flow and not only its
//! words. In a file of its own because the scanner and its body checks
//! are near the 256 KiB a file may have (tidy, "tidy no large blobs").
//!
//! A sidecar's `[render]` is read by the same walk (`render_read`), for
//! which statuses it tests; what is made of them is
//! `annotation_render_checks.zig`'s.
//!
//! TypeScript only. A Zig handle's status is a field of its project's
//! `Status` enum, which the Zig compiler holds it to; the scanner reads
//! its statuses by its adapter's patterns (`extract_statuses_from_body`).
//!
//! What this reads is code: comments, strings, template literals and
//! regular expressions are skipped whole, so a brace or a `return` in
//! one is text. A `return` inside a template's `${...}` is in a function
//! written there, so skipping the template loses none of the handle's. A
//! render's test may be in one (`${ctx.status === "ok" ? a : b}`), so its
//! walk skips the template's text and reads that code.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const sql = @import("annotation_sql.zig");
const annotation_binding = @import("annotation_binding.zig");
const diagnostic = @import("build_diagnostic.zig");
const handle_end = @import("annotation_handle_end.zig");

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

/// A test of a render's status: a `case "x":` of a `switch` on it, or a
/// comparison of it with `"x"`, in the render's own code.
pub const StatusTest = struct {
    /// The literal, with its quotes.
    literal: Span,
    /// The branch it guards is that status's: a `case` or `===`. A `!==`
    /// guards every other status, and says nothing of which.
    covers: bool,

    pub fn name(status_test: StatusTest, content: []const u8) []const u8 {
        const text = status_test.literal.text(content);
        assert(text.len >= 2);
        assert(text[0] == '"' or text[0] == '\'');
        return text[1 .. text.len - 1];
    }
};

/// What `handle_read` read of one handle. Its lists are bounded by the
/// handle's length: each entry is at a different place in it.
pub const HandleCode = struct {
    blocks: std.ArrayList(Block),
    returns: std.ArrayList(Return),
    writes: std.ArrayList(Write),
    /// Its own words and marks, for how it ends (`return_missing_check`).
    tokens: std.ArrayList(handle_end.Token),
    /// A render's tests of its status (`render_read`); none for a handle.
    status_tests: std.ArrayList(StatusTest),

    pub fn deinit(code: *HandleCode) void {
        code.status_tests.deinit();
        code.tokens.deinit();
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
    return function_read(allocator, content, function, line_comment, null);
}

/// A render, read as a handle is, with the tests of its status
/// (`HandleCode.status_tests`): of `<context_name>.status`, in its own
/// code. Null, a render that gives its context no name, has none.
pub fn render_read(
    allocator: std.mem.Allocator,
    content: []const u8,
    function: Function,
    line_comment: []const u8,
    context_name: ?[]const u8,
) !HandleCode {
    return function_read(allocator, content, function, line_comment, .{
        .context_name = context_name,
    });
}

fn function_read(
    allocator: std.mem.Allocator,
    content: []const u8,
    function: Function,
    line_comment: []const u8,
    render: ?Render,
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
            .tokens = std.ArrayList(handle_end.Token).init(allocator),
            .status_tests = std.ArrayList(StatusTest).init(allocator),
        },
        .stack = std.ArrayList(Open).init(allocator),
        .render = render,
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
    if (render == null) assert(walk.code.status_tests.items.len == 0);
    return walk.code;
}

/// What a render's walk reads beside a handle's.
const Render = struct { context_name: ?[]const u8 };

/// A bracket that is open where the walk is: a brace (one of the
/// handle's own blocks, or not), a parenthesis or a square bracket; and,
/// in a render, the code of a template's `${` (`$`) and an arrow's body
/// that is an expression (`>`), which no bracket opens or closes.
const Open = struct {
    char: u8,
    start: usize,
    /// The handle's own block the brace opens; null for any other.
    block: ?u32,
    /// For a `(`: the word just before it (`if`, `for`, a function's
    /// name), which says what a `{` after its `)` opens.
    word: ?Span,
    /// In a render: the body of a function written inside it.
    function: bool = false,
    /// In a render: the body of a `switch` on its status.
    status_switch: bool = false,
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
    /// Null for a handle.
    render: ?Render,
    /// Functions open that are written inside the render: while any is,
    /// a test is not the render's own.
    functions: u32 = 0,
    /// The `switch` whose `)` the walk is past is on the status.
    status_switch_pending: bool = false,
    /// Past the last thing of code the walk passed.
    code_end: usize = 0,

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

    /// A word or mark of the handle's own code: nothing inside a bracket
    /// that is not one of its blocks. Several of `other` are one.
    fn token(walk: *Walk, kind: handle_end.Token.Kind, start: usize) !void {
        if (walk.foreign > 0) return;
        const tokens = &walk.code.tokens;
        if (kind == .other and tokens.items.len > 0) {
            if (tokens.items[tokens.items.len - 1].kind == .other) return;
        }
        try tokens.append(.{ .kind = kind, .start = start });
    }

    /// One thing of code at `pos`, and where the next begins.
    fn step(walk: *Walk, pos: usize, end: usize) !usize {
        const content = walk.content;
        if (code_skip(content, pos, end, walk.line_comment)) |skipped| return skipped;
        if (std.ascii.isWhitespace(content[pos])) {
            if (content[pos] == '\n' and walk.arrow_open() and
                !line_goes_on(content, pos, walk.code_end, pos, end)) walk.arrows_close();
            return pos + 1;
        }
        const next = try walk.code_step(pos, end);
        assert(next > pos);
        walk.code_end = next;
        return next;
    }

    /// `step`, where neither white space nor a comment is.
    fn code_step(walk: *Walk, pos: usize, end: usize) !usize {
        const content = walk.content;
        const char = content[pos];
        if (char == '`' and walk.render != null) {
            try walk.token(.other, pos);
            return walk.template_text(pos + 1, end);
        }
        if (char == '"' or char == '\'' or char == '`') {
            try walk.status_test_reversed(pos, end);
            walk.previous = .{ .other = '"' };
            try walk.token(.other, pos);
            return @min(skip_string_literal(content, pos), end);
        }
        if (char == '/' and walk.regex_may_begin()) {
            walk.previous = .{ .other = '"' };
            try walk.token(.other, pos);
            return regex_skip(content, pos, end);
        }
        if (is_identifier_char(char)) return walk.word(pos, end);
        if (std.mem.startsWith(u8, content[pos..end], "=>")) {
            walk.previous = .arrow;
            try walk.token(.other, pos);
            if (walk.render != null) try walk.arrow_expression_open(pos + 2, end);
            return pos + 2;
        }
        switch (char) {
            '{' => try walk.brace_open(pos),
            '(', '[' => try walk.bracket_open(pos),
            '}', ')', ']' => return walk.close(pos, end),
            else => {
                if (char == ',' or char == ';') walk.arrows_close();
                try walk.token(switch (char) {
                    ';' => .semicolon,
                    ':' => .colon,
                    else => .other,
                }, pos);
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
        try walk.token(if (member) .other else handle_end.Token.Kind.of_word(text), pos);
        if (!member) {
            try walk.status_test_word(span, end);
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
        const function = walk.render != null and walk.brace_function();
        const status_switch = walk.status_switch_pending;
        walk.status_switch_pending = false;
        if (function) walk.functions += 1;
        const kind = walk.brace_kind();
        if (walk.foreign > 0 or kind == null) {
            try walk.token(.group, pos);
            try walk.stack.append(.{
                .char = '{',
                .start = pos,
                .block = null,
                .word = null,
                .function = function,
                .status_switch = status_switch,
            });
            walk.foreign += 1;
        } else {
            try walk.token(.block_open, pos);
            const block: u32 = @intCast(walk.code.blocks.items.len);
            try walk.code.blocks.append(.{
                .parent = walk.block_innermost(),
                .kind = kind.?.kind,
                .chain = kind.?.chain,
                .start = pos,
                .end = pos,
            });
            try walk.stack.append(.{
                .char = '{',
                .start = pos,
                .block = block,
                .word = null,
                .function = function,
                .status_switch = status_switch,
            });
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
        try walk.token(.group, pos);
        try walk.stack.append(.{ .char = char, .start = pos, .block = null, .word = before });
        walk.foreign += 1;
        walk.previous = .{ .other = char };
    }

    /// A closing bracket, and where the code after it begins. One that
    /// closes nothing open (code the language's own compiler refuses) is
    /// passed over.
    fn close(walk: *Walk, pos: usize, end: usize) !usize {
        const char = walk.content[pos];
        walk.arrows_close();
        const open = walk.stack.pop() orelse {
            walk.previous = .{ .other = char };
            return pos + 1;
        };
        if (open.function) walk.functions -= 1;
        if (open.block) |block| {
            try walk.token(.block_close, pos);
            walk.code.blocks.items[block].end = pos + 1;
            walk.previous = .{ .close_brace = walk.code.blocks.items[block].chain };
            return pos + 1;
        }
        assert(walk.foreign > 0);
        walk.foreign -= 1;
        // The template the code was in goes on.
        if (open.char == '$') return walk.template_text(pos + 1, end);
        walk.previous = if (char == ')') .{ .close_paren = open.word } else .{ .other = char };
        if (char == ')' and open.word != null) {
            if (std.mem.eql(u8, open.word.?.text(walk.content), "switch")) {
                walk.status_switch_pending = walk.status_only(open.start + 1, pos);
            }
        }
        return pos + 1;
    }

    // -----------------------------------------------------------------
    // A render's tests of its status. All of this is of a render's walk
    // alone: a handle's reads a template whole, and no test.
    // -----------------------------------------------------------------

    /// A template's text from `from`: to past its closing backtick, or
    /// into the code of its next `${`, which the walk reads as any other
    /// and whose `}` goes on with the text (`close`).
    fn template_text(walk: *Walk, from: usize, end: usize) !usize {
        assert(walk.render != null);
        const content = walk.content;
        var pos = from;
        while (pos < end) : (pos += 1) {
            if (content[pos] == '\\') {
                pos += 1;
            } else if (content[pos] == '`') {
                break;
            } else if (std.mem.startsWith(u8, content[pos..end], "${")) {
                try walk.stack.append(.{
                    .char = '$',
                    .start = pos + 1,
                    .block = null,
                    .word = null,
                });
                walk.foreign += 1;
                walk.previous = .{ .other = '(' };
                return pos + 2;
            }
        }
        walk.previous = .{ .other = '"' };
        return @min(pos + 1, end);
    }

    /// Past an arrow's `=>`: when its body is an expression, a function
    /// that no bracket opens. It ends at the `,` or `;` after it, at the
    /// bracket that closes around it, or with its line (`line_goes_on`).
    fn arrow_expression_open(walk: *Walk, from: usize, end: usize) !void {
        assert(walk.render != null);
        const pos = code_next(walk.content, from, end, walk.line_comment);
        if (pos == end or walk.content[pos] == '{') return;
        try walk.stack.append(.{
            .char = '>',
            .start = pos,
            .block = null,
            .word = null,
            .function = true,
        });
        walk.functions += 1;
        walk.foreign += 1;
    }

    fn arrow_open(walk: *const Walk) bool {
        const depth = walk.stack.items.len;
        return depth > 0 and walk.stack.items[depth - 1].char == '>';
    }

    /// The arrows whose expression ends here: `a => b => c` is two.
    fn arrows_close(walk: *Walk) void {
        while (walk.arrow_open()) {
            _ = walk.stack.pop();
            walk.functions -= 1;
            walk.foreign -= 1;
        }
    }

    /// Whether a `{` the walk is at opens a function's body, or a
    /// class's, by what came before it: not a block of a statement, nor
    /// an object literal, which is where an expression is.
    fn brace_function(walk: *const Walk) bool {
        return switch (walk.previous) {
            .arrow => true,
            .none, .close_brace => false,
            .close_paren => |before| !word_among(walk.content, before, &.{
                "if", "for", "while", "switch", "catch", "with",
            }),
            // The last word of a return type, or a class's name.
            .word => |before| !word_among(walk.content, before, &.{
                "else",  "do",     "try",    "finally", "catch", "return", "throw", "typeof",
                "case",  "in",     "of",     "new",     "void",  "delete", "await", "yield",
                "const", "import", "export", "default",
            }),
            // The end of a return type: `Promise<x>`, `x[]`, `{ x: y }`, `"x"`.
            .other => |other| other == '>' or other == ']' or other == '}' or
                other == '"',
        };
    }

    /// `<context>.status` whose first word is at `start`, whole: past it,
    /// or null. A member of the status (`ctx.status.length`), or a call
    /// of it, is not the status.
    fn status_end(walk: *const Walk, start: usize, end: usize) ?usize {
        const name = (walk.render orelse return null).context_name orelse return null;
        assert(name.len > 0);
        const content = walk.content;
        if (!word_is(content, start, end, name)) return null;
        const dot = code_next(content, start + name.len, end, walk.line_comment);
        if (dot == end or content[dot] != '.') return null;
        const member = code_next(content, dot + 1, end, walk.line_comment);
        if (!word_is(content, member, end, "status")) return null;
        const member_end = member + "status".len;
        const next = code_next(content, member_end, end, walk.line_comment);
        if (next < end and std.mem.indexOfScalar(u8, ".[(?!", content[next]) != null) {
            // `ctx.status !== "x"` and `ctx.status ? a : b` go on with
            // an operator; `ctx.status?.length` and `ctx.status!` do not.
            if (std.mem.startsWith(u8, content[next..end], "!==")) return member_end;
            if (content[next] == '?' and !std.mem.startsWith(u8, content[next..end], "?.")) {
                return member_end;
            }
            return null;
        }
        return member_end;
    }

    /// Whether the code from `start` to `end`, a `switch`'s subject, is
    /// the status, with a type after it (`ctx.status as Status`) or not.
    fn status_only(walk: *const Walk, start: usize, end: usize) bool {
        const from = code_next(walk.content, start, end, walk.line_comment);
        const past = walk.status_end(from, end) orelse return false;
        const next = code_next(walk.content, past, end, walk.line_comment);
        return next == end or word_is(walk.content, next, end, "as");
    }

    /// At a word: `ctx.status === "x"`, or `!==`; or `case "x":` of a
    /// `switch` on the status.
    fn status_test_word(walk: *Walk, word_span: Span, end: usize) !void {
        if (walk.render == null or walk.functions > 0) return;
        const content = walk.content;
        if (std.mem.eql(u8, word_span.text(content), "case")) {
            const depth = walk.stack.items.len;
            if (depth == 0 or !walk.stack.items[depth - 1].status_switch) return;
            const literal = walk.literal_at(word_span.end, end) orelse return;
            const colon = code_next(content, literal.end, end, walk.line_comment);
            if (colon == end or content[colon] != ':') return;
            try walk.code.status_tests.append(.{ .literal = literal, .covers = true });
            return;
        }
        if (walk.operand_applied()) return;
        const status_past = walk.status_end(word_span.start, end) orelse return;
        const operator = walk.equality_at(status_past, end) orelse return;
        const literal = walk.literal_at(operator.end, end) orelse return;
        if (walk.operand_goes_on(literal.end, end)) return;
        try walk.code.status_tests.append(.{ .literal = literal, .covers = operator.equal });
    }

    /// At a string: `"x" === ctx.status`, or `!==`.
    fn status_test_reversed(walk: *Walk, pos: usize, end: usize) !void {
        if (walk.render == null or walk.functions > 0) return;
        if (walk.operand_applied()) return;
        const literal = walk.literal_at(pos, end) orelse return;
        const operator = walk.equality_at(literal.end, end) orelse return;
        const status_start = code_next(walk.content, operator.end, end, walk.line_comment);
        const status_past = walk.status_end(status_start, end) orelse return;
        if (walk.operand_goes_on(status_past, end)) return;
        try walk.code.status_tests.append(.{ .literal = literal, .covers = operator.equal });
    }

    /// Something before an operand that binds to it closer than `===`
    /// does (`typeof ctx.status === "string"`, `"a" + "b" === ...`): what
    /// is compared is not the operand.
    fn operand_applied(walk: *const Walk) bool {
        return switch (walk.previous) {
            .word => |before| word_among(walk.content, before, &.{ "typeof", "void", "await" }),
            .other => |other| std.mem.indexOfScalar(u8, "+-*/%!~", other) != null,
            .none, .arrow, .close_brace, .close_paren => false,
        };
    }

    /// The same, after it (`ctx.status === "a" + b`, `"a".length`).
    fn operand_goes_on(walk: *const Walk, from: usize, end: usize) bool {
        const next = code_next(walk.content, from, end, walk.line_comment);
        if (next == end) return false;
        return std.mem.indexOfScalar(u8, "+-*/%.[(", walk.content[next]) != null;
    }

    /// The string literal that is the next code from `from`.
    fn literal_at(walk: *const Walk, from: usize, end: usize) ?Span {
        const content = walk.content;
        const start = code_next(content, from, end, walk.line_comment);
        if (start == end) return null;
        if (content[start] != '"' and content[start] != '\'') return null;
        const past = skip_string_literal(content[0..end], start);
        if (past < start + 2 or content[past - 1] != content[start]) return null;
        return .{ .start = @intCast(start), .end = @intCast(past) };
    }

    const Equality = struct { equal: bool, end: usize };

    fn equality_at(walk: *const Walk, from: usize, end: usize) ?Equality {
        const start = code_next(walk.content, from, end, walk.line_comment);
        const rest = walk.content[start..end];
        if (std.mem.startsWith(u8, rest, "===")) return .{ .equal = true, .end = start + 3 };
        if (std.mem.startsWith(u8, rest, "!==")) return .{ .equal = false, .end = start + 3 };
        return null;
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

/// Whether the word at `span` is one of `words`; no word is none.
fn word_among(content: []const u8, span: ?Span, words: []const []const u8) bool {
    const text = (span orelse return false).text(content);
    for (words) |among| {
        if (std.mem.eql(u8, text, among)) return true;
    }
    return false;
}

/// Whether the whole word at `start` is `wanted`.
fn word_is(content: []const u8, start: usize, end: usize, wanted: []const u8) bool {
    assert(start <= end);
    if (!std.mem.startsWith(u8, content[start..end], wanted)) return false;
    const past = start + wanted.len;
    return past == end or !is_identifier_char(content[past]);
}

/// The next code from `from`, past white space and comments, or `end`.
fn code_next(content: []const u8, from: usize, end: usize, line_comment: []const u8) usize {
    assert(from <= end);
    var pos = from;
    while (pos < end) {
        if (std.ascii.isWhitespace(content[pos])) {
            pos += 1;
        } else {
            pos = code_skip(content, pos, end, line_comment) orelse return pos;
        }
    }
    assert(pos == end);
    return end;
}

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

/// `db.execute` or `worker.<name>` for the word `db` or `worker` at
/// `start`, when a call follows: what records a write (`dispatch.ts`)
/// or a dispatch.
fn write_call(content: []const u8, start: usize, word_end: usize, end: usize) ?Span {
    assert(start < word_end);
    const text = content[start..word_end];
    const method: ?[]const u8 = if (std.mem.eql(u8, text, "db"))
        "execute"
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
        keep: ?Span = null,
        /// The object's own `session`, when it has one (`get_writes`).
        session: ?Span = null,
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
    if (text[0] == '"' or text[0] == '\'') return string_status(content, part);
    if (text[0] == '{' and skip_balanced(content[0..part.end], part.start, '{', '}') == part.end) {
        return object_status(content, part);
    }
    return refused_here;
}

/// A string literal that is all of `part`, as a status: refused when it
/// is not one string, and spelled wrong when its text is not
/// `[a-z0-9_]+` (`"sold-out"`, `""`).
fn string_status(content: []const u8, part: Span) Branch {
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
    return .{ .status = .{ .name = name } };
}

/// An object literal that is all of `part`: its own `status:`, which is
/// a string literal, and its own `keep: true` and `session`, if it has
/// them.
fn object_status(content: []const u8, part: Span) Branch {
    assert(content[part.start] == '{');
    assert(content[part.end - 1] == '}');
    var status: ?Span = null;
    var keep: ?Span = null;
    var session: ?Span = null;
    var entries = EntryIterator{ .content = content, .pos = part.start + 1, .end = part.end - 1 };
    while (entries.next()) |entry| {
        const key = entry.key orelse continue;
        const key_text = key.text(content);
        if (std.mem.eql(u8, key_text, "status")) {
            status = entry.value orelse key;
        } else if (std.mem.eql(u8, key_text, "keep")) {
            const value = expression_trim(content, entry.value orelse continue);
            if (std.mem.eql(u8, value.text(content), "true")) keep = key;
        } else if (std.mem.eql(u8, key_text, "session")) {
            session = key;
        }
    }
    const value = expression_trim(content, status orelse
        return .{ .refused = .{ .kind = .status_not_literal, .at = part } });
    const value_text = value.text(content);
    if (value_text.len > 0 and (value_text[0] == '"' or value_text[0] == '\'')) {
        var branch = string_status(content, value);
        if (branch == .status) {
            branch.status.keep = keep;
            branch.status.session = session;
        }
        return branch;
    }
    return .{ .refused = .{ .kind = .status_not_literal, .at = value } };
}

/// The `session` of an object a return names: the handle signs the
/// browser in or out, or revokes a user. A return that is refused is
/// not read for it.
pub fn session_returned(content: []const u8, returned: Return) ?Span {
    const branches = return_branches(content, returned);
    for (branches.slice()) |branch| switch (branch) {
        .status => |status| if (status.session) |session| return session,
        .refused => {},
    };
    return null;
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

/// A handle that can run off its end, refused at the `}` it would reach:
/// it gives no status, which is its answer (`annotation_handle_end.zig`
/// says which code is taken to end). An arrow whose body is an
/// expression returns it.
pub fn return_missing_check(
    diagnostics: *Diagnostics,
    allocator: std.mem.Allocator,
    handle: Annotation,
    content: []const u8,
    code: *const HandleCode,
) !void {
    assert(handle.phase == .execute);
    const function = handle.binding.function;
    if (function.body_kind == .expression) return;
    if (try handle_end.body_ends(allocator, content, code.tokens.items)) return;
    const close = function.body.end - 1;
    assert(content[close] == '}');
    diagnostics.add(diagnostic.make(.handle_return_missing, handle.file_index, .{
        .start = @intCast(close),
        .end = @intCast(close + 1),
    }, .{ .annotation = handle.span }));
}

// =====================================================================
// Every write that can miss says its rows
//
// A write whose SQL can change no row, or more than one, says how many
// it expects: it ends with `.expectRows(n)`, `n` a whole number written
// out, or `.expectRows("any")`. Only an INSERT of one row with no
// conflict clause makes exactly one row or fails, and needs none; which
// forms need one, from SQLite's own counts, is `annotation_sql.rows_form`.
// The server compares SQLite's count of the rows the statement changed
// (`storage.zig`, `execute_raw`). The SQL is read as the SDK sends it,
// in any quote (`annotation_sql.literal_read`). A write whose SQL is not
// written out at the call is refused for that (`sql_not_literal`), and
// a REPLACE for what it deletes (`write_replace`), not here.
// =====================================================================

/// Each `db.execute` whose SQL can miss and that does not say its rows,
/// refused at the call, naming the statement's form; and each
/// `.expectRows` whose count is not written out, refused at the count.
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
        var buffer: [sql.text_max]u8 = undefined;
        const call = write_call_read(content, write.call, body.end, line_comment, &buffer) orelse
            continue;
        const form = sql.rows_form(sql.statement_read(call.sql)) orelse continue;
        const at: Span = if (call.rows) |rows|
            rows_refused(content, rows) orelse continue
        else
            write.call;
        assert(form.len > 0);
        diagnostics.add(diagnostic.make(.write_rows_unstated, handle.file_index, at, .{
            .annotation = handle.span,
            .name = form,
        }));
    }
}

/// A write call as the check reads it: its SQL, when one literal is its
/// first argument, and the count of `.expectRows(...)` after its
/// closing parenthesis.
const WriteCall = struct { sql: []const u8, rows: ?Span };

fn write_call_read(
    content: []const u8,
    call: Span,
    end: usize,
    line_comment: []const u8,
    buffer: *[sql.text_max]u8,
) ?WriteCall {
    assert(call.end <= end);
    const text = call.text(content);
    // A dispatch (`worker.<name>`) writes no SQL.
    if (!std.mem.eql(u8, text, "db.execute")) return null;
    var pos = sql.space_skip(content, call.end, end, line_comment);
    if (pos == end or content[pos] != '(') return null;
    const open = pos;
    pos = sql.space_skip(content, pos + 1, end, line_comment);
    // SQL that is not one literal is refused as that (`sql_not_literal`).
    const literal = sql.literal_read(content, pos, end, buffer) catch return null;
    const close = skip_balanced(content[0..end], open, '(', ')') orelse return null;
    const after = sql.space_skip(content, close, end, line_comment);
    const method = ".expectRows";
    if (!std.mem.startsWith(u8, content[after..end], method)) {
        return .{ .sql = literal.text, .rows = null };
    }
    const rows_open = sql.space_skip(content, after + method.len, end, line_comment);
    if (rows_open == end or content[rows_open] != '(') {
        return .{ .sql = literal.text, .rows = null };
    }
    const rows_close = skip_balanced(content[0..end], rows_open, '(', ')') orelse
        return .{ .sql = literal.text, .rows = null };
    return .{ .sql = literal.text, .rows = expression_trim(content, .{
        .start = @intCast(rows_open + 1),
        .end = @intCast(rows_close - 1),
    }) };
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
