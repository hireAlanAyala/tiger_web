//! A sidecar's handler file, as the client build reads it: its string
//! and template literals, each as the text the program makes at run
//! time, with every byte's offset in the file. What the TypeScript
//! adapter gives the client build (`client_build.zig`), as it gives the
//! SQL checks their literals: the one reader of a literal's value is
//! `annotation_sql.zig`'s (`part_decode`), so a page and a query are
//! decoded alike.
//!
//! Per literal: its value, with each `${...}` a placeholder the markup
//! reader treats as opaque (`Hole`); the offset in the file of every
//! byte of it, and of its closing delimiter; its holes' expressions;
//! whether it is tagged (its tag function receives the raw text too,
//! so it is not rewritten); whether it is the code of `js(code,
//! values)` (compiled apart, never markup); and the literal whose hole
//! it is in. Writing back needs one more thing of the language: a line
//! break that adds nothing to the value (`line_break`), so that a
//! rewrite keeps every line where it was.
//!
//! The file is read as code, its comments, strings, templates and
//! regular expressions skipped as the language skips them. A regular
//! expression is told from a division by what comes before the `/`,
//! as tokenizers of the language without a parser do: after a name
//! (not a keyword that ends no expression), a number, a literal, `)`
//! or `]` it divides; anywhere else it begins a regular expression.
//! Type annotations are code to this reader: a string in a type is a
//! literal, which holds no markup.

const std = @import("std");
const assert = std.debug.assert;

const sql = @import("annotation_sql.zig");
const diagnostic = @import("build_diagnostic.zig");
const Span = diagnostic.Span;

/// The most templates open inside one another's holes: a page, a list
/// in it, an item of the list, an attribute of an item, with room to
/// spare. A file nested deeper is refused (`Failure.nesting`), never
/// read wrong. Bounds the reader's recursion.
pub const nesting_max = 16;

/// A line break in the file that adds nothing to the value of a string
/// or a template: a backslash before it. What a rewrite pads with to
/// keep the lines of a span it replaced.
pub const line_break = "\\\n";

/// A hole: a `${...}` of a template. Its placeholder in the value is
/// `name`, at `start..end`; its expression is `expression` in the file.
pub const Hole = struct {
    start: u32,
    end: u32,
    expression: Span,
    name: []const u8,
};

pub const Parent = struct { literal: u32, hole: u32 };

pub const Literal = struct {
    /// The literal, its delimiters included.
    span: Span,
    template: bool,
    /// Its value, with its holes' placeholders, CR LF and CR as LF (the
    /// markup reader's input, as HTML's preprocessing makes it).
    text: []const u8,
    /// For each byte of `text`, its offset in the file.
    offsets: []const u32,
    /// The closing delimiter's offset.
    end_offset: u32,
    holes: []const Hole,
    /// A template after a tag function other than `String.raw`: the
    /// function is given the parts and returns what it likes, so the
    /// pieces in it are not compiled and it is not rewritten.
    tagged: bool,
    /// A `String.raw` template: its value is the text as written, a
    /// backslash a backslash (`text` is that text). A rewrite cannot pad
    /// it with `line_break`, which would be part of the value.
    raw: bool = false,
    /// The first argument of `js(code, values)`.
    js_code: bool,
    /// In the arguments of `db.query`, `db.queryAll`, `db.execute` or
    /// `ctx.write`: SQL or the values bound to it, never markup. The
    /// calls are `annotation_sql.zig`'s (`call_open`), read here as the
    /// literals are: a member call of the name `db` or `ctx`, up to the
    /// `)` that closes it. Set by `code` once the literal is read; a
    /// literal in a hole of one is SQL too, which the markup pass
    /// follows from the parent.
    sql: bool = false,
    parent: ?Parent,

    /// The offset in the file of the value's byte at `index`, or of the
    /// closing delimiter past the end.
    pub fn offset_of(literal: *const Literal, index: usize) u32 {
        if (index < literal.offsets.len) return literal.offsets[index];
        return literal.end_offset;
    }
};

pub const Failure = struct {
    reason: enum {
        /// Templates nested past `nesting_max`.
        nesting,
        /// A literal that does not end, or an escape the language
        /// refuses: the file does not load, and its compiler says so.
        unreadable,
    },
    offset: u32,
};

/// A call of `js(...)` or `signals(...)`, the functions of a render
/// whose arguments the build reads: the code of `js` and the names of
/// the values beside it, the names of the signals a render sends.
pub const Call = struct {
    name: CallName,
    /// Its `(`.
    open: u32,
    /// Its first argument, when that is a literal: an index into
    /// `Literals.items`.
    literal: ?u32,
};

pub const CallName = enum { js, signals };

pub const Literals = struct {
    items: []const Literal,
    calls: []const Call,
    /// Where the reading stopped, when it did: the literals before it
    /// are read, none after.
    failure: ?Failure,
};

/// Every string and template literal of `content`, in the order they
/// begin. Allocates in `arena`, which owns the result.
pub fn read(arena: std.mem.Allocator, content: []const u8, line_comment: []const u8) !Literals {
    assert(line_comment.len > 0);
    assert(content.len < std.math.maxInt(u32));
    var reader: Reader = .{ .arena = arena, .content = content, .line_comment = line_comment };
    if (reader.code(0, null, 0)) |stop| {
        assert(stop == null);
    } else |err| switch (err) {
        error.Stop => assert(reader.failure != null),
        error.OutOfMemory => return error.OutOfMemory,
    }
    // A template whose reading stopped holds no value: those before it
    // are whole.
    var whole = reader.literals.items.len;
    for (reader.literals.items, 0..) |literal, index| {
        if (literal.text.len == 0 and literal.span.end == 0) {
            whole = index;
            break;
        }
    }
    const items = reader.literals.items[0..whole];
    // The calls read before the reading stopped, whose literal is whole.
    const stopped: u32 = if (reader.failure) |failure| failure.offset else std.math.maxInt(u32);
    var calls_whole: usize = 0;
    for (reader.calls.items) |call| {
        if (call.open >= stopped) break;
        if (call.literal) |literal| {
            if (literal >= whole) break;
        }
        calls_whole += 1;
    }
    return .{
        .items = items,
        .calls = reader.calls.items[0..calls_whole],
        .failure = reader.failure,
    };
}

const keywords_before_expression = [_][]const u8{
    "return", "typeof", "case",  "else",  "in", "of",         "new",     "delete",
    "void",   "throw",  "yield", "await", "do", "instanceof", "extends",
};

/// What the code before a `/` or a backtick was: after a value (a
/// name, a number, a literal, `)` or `]`) a `/` divides and a backtick
/// begins a tagged template.
const Previous = enum { start, operator, value, keyword };

const Reader = struct {
    arena: std.mem.Allocator,
    content: []const u8,
    line_comment: []const u8,
    /// In the order they begin: a template takes its place when it
    /// begins (`text` empty and `span.end` 0 until it ends), before the
    /// literals in its holes.
    literals: std.ArrayListUnmanaged(Literal) = .{},
    failure: ?Failure = null,
    calls: std.ArrayListUnmanaged(Call) = .{},
    holes_named: u32 = 0,
    scratch_bytes: []u8 = &.{},
    scratch_offsets: []u32 = &.{},

    const Error = error{ Stop, OutOfMemory };

    fn stop(reader: *Reader, reason: @FieldType(Failure, "reason"), offset: usize) Error {
        reader.failure = .{ .reason = reason, .offset = @intCast(offset) };
        return error.Stop;
    }

    /// Code from `from`: to the end of the file (null), or, in a hole
    /// (`parent`), to the `}` that closes it, whose offset it returns.
    fn code(reader: *Reader, from: usize, parent: ?Parent, depth: u32) Error!?usize {
        const content = reader.content;
        var pos = from;
        var braces: u32 = 0;
        var previous: Previous = .start;
        // The last name, and whether a `.` came before it.
        var name: ?Span = null;
        var name_member = false;
        var dot = false;
        // Just past `js(` or `signals(`: the call the next literal is
        // the first argument of.
        var call_open: ?u32 = null;
        // The name before the last `.` (`db` of `db.query`), and the
        // object of the last name when it is a member's.
        var member_object: ?Span = null;
        var object: ?Span = null;
        // `(` and `[` open; and, inside the arguments of a call that
        // runs SQL, how many were open at their start.
        var brackets: u32 = 0;
        var sql_depth: ?u32 = null;
        while (pos < content.len) {
            const char = content[pos];
            const rest = content[pos..];
            if (std.ascii.isWhitespace(char)) {
                pos += 1;
                continue;
            }
            if (std.mem.startsWith(u8, rest, reader.line_comment)) {
                pos = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "/*")) {
                const close = std.mem.indexOfPos(u8, content, pos + 2, "*/") orelse
                    return reader.stop(.unreadable, pos);
                pos = close + 2;
                continue;
            }
            const call = call_open;
            call_open = null;
            if (call) |index| {
                const literal: u32 = @intCast(reader.literals.items.len);
                if (char == '"' or char == '\'' or char == '`') {
                    reader.calls.items[index].literal = literal;
                }
            }
            const js_code = call != null and reader.calls.items[call.?].name == .js and
                (char == '"' or char == '\'' or char == '`');
            if (char == '"' or char == '\'') {
                const index = reader.literals.items.len;
                pos = try reader.string(pos, parent, js_code);
                reader.literals.items[index].sql = sql_depth != null;
                previous = .value;
                dot = false;
                continue;
            }
            if (char == '`') {
                const raw = previous == .value and string_raw_before(content, pos);
                const tagged = previous == .value and !raw;
                const index = reader.literals.items.len;
                pos = try reader.template(pos, parent, depth, .{
                    .tagged = tagged,
                    .raw = raw,
                    .js_code = js_code,
                });
                reader.literals.items[index].sql = sql_depth != null;
                previous = .value;
                dot = false;
                continue;
            }
            if (char == '/' and previous != .value) {
                pos = try reader.regular_expression(pos);
                previous = .value;
                dot = false;
                continue;
            }
            if (identifier_char(char)) {
                const start = pos;
                while (pos < content.len and identifier_char(content[pos])) pos += 1;
                const text = content[start..pos];
                previous = if (!std.ascii.isDigit(char) and keyword(text)) .keyword else .value;
                name = .{ .start = @intCast(start), .end = @intCast(pos) };
                name_member = dot;
                object = if (dot) member_object else null;
                dot = false;
                continue;
            }
            // After a value, `!` is TypeScript's non-null assertion
            // (`total!`) and `++`/`--` the postfix update (`i++`): what
            // follows is still after a value, so a `/` there divides. A
            // `!=` goes on to its `=`, an operator. Before an operand
            // `++` is never followed by a `/` in code that parses.
            if (previous == .value) {
                const postfix: usize = if (char == '!')
                    1
                else if (std.mem.startsWith(u8, rest, "++") or std.mem.startsWith(u8, rest, "--"))
                    2
                else
                    0;
                if (postfix > 0) {
                    dot = false;
                    pos += postfix;
                    continue;
                }
            }
            switch (char) {
                '{' => braces += 1,
                '}' => {
                    if (braces > 0) {
                        braces -= 1;
                    } else if (parent != null) {
                        return pos;
                    }
                },
                '(' => {
                    call_open = try reader.call_add(previous, name, name_member, pos);
                    brackets += 1;
                    const runs_sql = previous == .value and name_member and
                        name.?.end == pos_before_space(content, pos) and
                        sql_call(content, object, name.?);
                    if (runs_sql and sql_depth == null) sql_depth = brackets;
                },
                '[' => brackets += 1,
                ')', ']' => {
                    brackets -|= 1;
                    if (sql_depth) |at| {
                        if (brackets < at) sql_depth = null;
                    }
                },
                else => {},
            }
            member_object = if (char == '.' and previous == .value) name else null;
            previous = if (char == ')' or char == ']') .value else .operator;
            dot = char == '.';
            pos += 1;
        }
        if (parent != null) return reader.stop(.unreadable, from);
        return null;
    }

    /// The scratch a part is decoded into before it is copied out: a
    /// part's value is never longer than the rest of the file it is
    /// read from (an escape decodes to no more bytes than it is), so
    /// one buffer the file's size serves every part. Parts of nested
    /// templates are copied out before their holes are read.
    fn scratch(reader: *Reader) Error!void {
        if (reader.scratch_bytes.len > 0) return;
        reader.scratch_bytes = try reader.arena.alloc(u8, reader.content.len);
        reader.scratch_offsets = try reader.arena.alloc(u32, reader.content.len);
    }

    /// A literal as the markup reader takes it (`normalise`); the code
    /// of `js` as the program has it, which is the table's key.
    fn normalise(reader: *Reader, literal: Literal) Error!Literal {
        if (literal.js_code) return literal;
        return normalise_line_breaks(reader.arena, literal);
    }

    /// A `(` after the name `js` or `signals`, not a member's: the call
    /// is recorded, and its index returned.
    fn call_add(
        reader: *Reader,
        previous: Previous,
        name: ?Span,
        name_member: bool,
        pos: usize,
    ) Error!?u32 {
        if (previous != .value or name_member) return null;
        const callee = name orelse return null;
        if (callee.end != pos_before_space(reader.content, pos)) return null;
        const call_name: CallName = if (std.mem.eql(u8, callee.text(reader.content), "js"))
            .js
        else if (std.mem.eql(u8, callee.text(reader.content), "signals"))
            .signals
        else
            return null;
        try reader.calls.append(reader.arena, .{
            .name = call_name,
            .open = @intCast(pos),
            .literal = null,
        });
        return @intCast(reader.calls.items.len - 1);
    }

    fn string(reader: *Reader, start: usize, parent: ?Parent, js_code: bool) Error!usize {
        const content = reader.content;
        const quote = content[start];
        try reader.scratch();
        const part = sql.part_decode(
            content,
            start + 1,
            content.len,
            quote,
            reader.scratch_bytes,
            reader.scratch_offsets,
        ) catch return reader.stop(.unreadable, start);
        assert(!part.substitution);
        const end = part.stop + 1;
        const literal = try reader.normalise(.{
            .span = .{ .start = @intCast(start), .end = @intCast(end) },
            .template = false,
            .text = try reader.arena.dupe(u8, reader.scratch_bytes[0..part.len]),
            .offsets = try reader.arena.dupe(u32, reader.scratch_offsets[0..part.len]),
            .end_offset = @intCast(part.stop),
            .holes = &.{},
            .tagged = false,
            .js_code = js_code,
            .parent = parent,
        });
        try reader.literals.append(reader.arena, literal);
        return end;
    }

    fn template(
        reader: *Reader,
        start: usize,
        parent: ?Parent,
        depth: u32,
        options: struct { tagged: bool, raw: bool, js_code: bool },
    ) Error!usize {
        const tagged = options.tagged;
        const js_code = options.js_code;
        if (depth == nesting_max) return reader.stop(.nesting, start);
        const content = reader.content;
        try reader.scratch();
        const slot: u32 = @intCast(reader.literals.items.len);
        try reader.literals.append(reader.arena, .{
            .span = .{ .start = @intCast(start), .end = 0 },
            .template = true,
            .text = "",
            .offsets = &.{},
            .end_offset = 0,
            .holes = &.{},
            .tagged = tagged,
            .raw = options.raw,
            .js_code = js_code,
            .parent = parent,
        });
        var text: std.ArrayListUnmanaged(u8) = .{};
        var offsets: std.ArrayListUnmanaged(u32) = .{};
        var holes: std.ArrayListUnmanaged(Hole) = .{};
        var pos = start + 1;
        while (true) {
            const part = if (options.raw) raw_part(
                content,
                pos,
                reader.scratch_bytes,
                reader.scratch_offsets,
            ) catch return reader.stop(.unreadable, start) else sql.part_decode(
                content,
                pos,
                content.len,
                '`',
                reader.scratch_bytes,
                reader.scratch_offsets,
            ) catch return reader.stop(.unreadable, start);
            try text.appendSlice(reader.arena, reader.scratch_bytes[0..part.len]);
            try offsets.appendSlice(reader.arena, reader.scratch_offsets[0..part.len]);
            if (!part.substitution) {
                const end = part.stop + 1;
                reader.literals.items[slot] = try reader.normalise(.{
                    .span = .{ .start = @intCast(start), .end = @intCast(end) },
                    .template = true,
                    .text = text.items,
                    .offsets = offsets.items,
                    .end_offset = @intCast(part.stop),
                    .holes = holes.items,
                    .tagged = tagged,
                    .raw = options.raw,
                    .js_code = js_code,
                    .parent = parent,
                });
                return end;
            }
            const expression_start = part.stop + 2;
            const hole: u32 = @intCast(holes.items.len);
            // Holes are numbered in the order they open in the file.
            const name = try std.fmt.allocPrint(reader.arena, "__kh{d}__", .{reader.holes_named});
            reader.holes_named += 1;
            const close = (try reader.code(
                expression_start,
                .{ .literal = slot, .hole = hole },
                depth + 1,
            )).?;
            const name_start: u32 = @intCast(text.items.len);
            try text.appendSlice(reader.arena, name);
            // The placeholder's bytes stand where the `${` is.
            try offsets.appendNTimes(reader.arena, @intCast(part.stop), name.len);
            try holes.append(reader.arena, .{
                .start = name_start,
                .end = @intCast(text.items.len),
                .expression = .{ .start = @intCast(expression_start), .end = @intCast(close) },
                .name = name,
            });
            pos = close + 1;
        }
    }

    fn regular_expression(reader: *Reader, start: usize) Error!usize {
        const content = reader.content;
        var pos = start + 1;
        var class = false;
        while (true) : (pos += 1) {
            if (pos >= content.len) return reader.stop(.unreadable, start);
            switch (content[pos]) {
                '\\' => pos += 1,
                '[' => class = true,
                ']' => class = false,
                '\n' => return reader.stop(.unreadable, start),
                '/' => if (!class) break,
                else => {},
            }
        }
        pos += 1;
        while (pos < content.len and identifier_char(content[pos])) pos += 1;
        return pos;
    }
};

/// Whether the code before the backtick at `pos` is `String.raw`, the
/// one tag function whose result the build knows: the text as written.
fn string_raw_before(content: []const u8, pos: usize) bool {
    const name = "String.raw";
    const end = pos_before_space(content, pos);
    if (end < name.len or !std.mem.eql(u8, content[end - name.len .. end], name)) return false;
    const before = end - name.len;
    if (before == 0) return true;
    const char = content[before - 1];
    return !identifier_char(char) and char != '.';
}

/// A part of a `String.raw` template, from `start` to its closing
/// backtick or a `${`: the text as written, a backslash and the
/// character after it both kept (so `\`` and `\${` end nothing), CR LF
/// and CR each a line feed. `sql.part_decode`'s shape.
fn raw_part(content: []const u8, start: usize, buffer: []u8, offsets: []u32) !sql.Part {
    assert(buffer.len >= content.len);
    assert(offsets.len >= content.len);
    var len: usize = 0;
    var pos = start;
    while (pos < content.len) {
        const char = content[pos];
        if (char == '`') return .{ .len = len, .stop = pos, .substitution = false };
        if (char == '$' and pos + 1 < content.len and content[pos + 1] == '{') {
            return .{ .len = len, .stop = pos, .substitution = true };
        }
        if (char == '\\' and pos + 1 < content.len and content[pos + 1] != '\r' and
            content[pos + 1] != '\n')
        {
            buffer[len] = char;
            offsets[len] = @intCast(pos);
            buffer[len + 1] = content[pos + 1];
            offsets[len + 1] = @intCast(pos + 1);
            len += 2;
            pos += 2;
            continue;
        }
        const line_feed = char == '\r' or char == '\n';
        buffer[len] = if (line_feed) '\n' else char;
        offsets[len] = @intCast(pos);
        len += 1;
        pos += if (char == '\r' and pos + 1 < content.len and content[pos + 1] == '\n') 2 else 1;
    }
    return error.Unclosed;
}

/// The end of the code before `pos`, past white space.
/// `db.query`, `db.queryAll`, `db.execute` or `ctx.write`: a call whose
/// arguments are SQL and the values bound to it (`annotation_sql.zig`'s
/// `call_open`).
fn sql_call(content: []const u8, object: ?Span, name: Span) bool {
    const of = object orelse return false;
    const word = of.text(content);
    const method = name.text(content);
    if (std.mem.eql(u8, word, "db")) {
        return std.mem.eql(u8, method, "query") or std.mem.eql(u8, method, "queryAll") or
            std.mem.eql(u8, method, "execute");
    }
    return std.mem.eql(u8, word, "ctx") and std.mem.eql(u8, method, "write");
}

fn pos_before_space(content: []const u8, pos: usize) usize {
    var at = pos;
    while (at > 0 and std.ascii.isWhitespace(content[at - 1])) at -= 1;
    return at;
}

/// HTML's input preprocessing: CR LF and CR are LF. Only an escape
/// (`\r`) makes a CR: a template's own line breaks are LF already.
fn normalise_line_breaks(arena: std.mem.Allocator, literal: Literal) !Literal {
    if (std.mem.indexOfScalar(u8, literal.text, '\r') == null) return literal;
    const text = try arena.alloc(u8, literal.text.len);
    const offsets = try arena.alloc(u32, literal.text.len);
    const holes = try arena.dupe(Hole, literal.holes);
    var len: usize = 0;
    var index: usize = 0;
    var hole: usize = 0;
    while (index < literal.text.len) {
        if (hole < holes.len and holes[hole].start == index) {
            const width = holes[hole].end - holes[hole].start;
            holes[hole].start = @intCast(len);
            holes[hole].end = @intCast(len + width);
            hole += 1;
        }
        const char = literal.text[index];
        text[len] = if (char == '\r') '\n' else char;
        offsets[len] = literal.offsets[index];
        len += 1;
        const crlf = char == '\r' and index + 1 < literal.text.len and
            literal.text[index + 1] == '\n';
        index += if (crlf) 2 else 1;
    }
    var normalised = literal;
    normalised.text = text[0..len];
    normalised.offsets = offsets[0..len];
    normalised.holes = holes;
    return normalised;
}

/// A byte of a name or a number. Bytes of a character past ASCII are
/// taken as a name's: the language allows most of them in names, and a
/// stray one outside a literal is the compiler's to refuse.
fn identifier_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$' or char >= 0x80;
}

fn keyword(text: []const u8) bool {
    for (keywords_before_expression) |candidate| {
        if (std.mem.eql(u8, text, candidate)) return true;
    }
    return false;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "client_literals: strings and templates, their values and offsets, in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "const a = 'x\\ny'; // `not`\nconst b = `<p>${f(`<i>${c}</i>`)}</p>`;";
    const literals = try read(arena.allocator(), content, "//");
    try testing.expect(literals.failure == null);
    try testing.expectEqual(@as(usize, 3), literals.items.len);
    const string = literals.items[0];
    try testing.expectEqualStrings("x\ny", string.text);
    try testing.expectEqual(@as(u32, 11), string.offsets[0]);
    // The escape's two bytes give one byte of value, at the backslash.
    try testing.expectEqual(@as(u32, 12), string.offsets[1]);
    try testing.expectEqual(@as(u32, 14), string.offsets[2]);
    const page = literals.items[1];
    try testing.expect(page.template);
    try testing.expectEqualStrings("<p>__kh0__</p>", page.text);
    try testing.expectEqual(@as(usize, 1), page.holes.len);
    try testing.expectEqualStrings("f(`<i>${c}</i>`)", page.holes[0].expression.text(content));
    const inner = literals.items[2];
    try testing.expectEqualStrings("<i>__kh1__</i>", inner.text);
    try testing.expectEqual(@as(u32, 1), inner.parent.?.literal);
    try testing.expectEqual(@as(u32, 0), inner.parent.?.hole);
    try testing.expectEqual(content[page.end_offset], '`');
}

test "client_literals: the first argument of a call that runs SQL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "db.query(\"a <\" + `b ${c ? \"d\" : \"e\"}`, \"f\"); " ++
        "ctx.write([\"g\", \"h\"]); x.query(\"i\"); db.execute((\"j\"), k(\"l\"));";
    const literals = try read(arena.allocator(), content, "//");
    const expected = [_]struct { []const u8, bool }{
        .{ "a <", true }, .{ "b __kh0__", true }, .{ "d", false }, .{ "e", false },
        .{ "f", true },   .{ "g", true },         .{ "h", true },  .{ "i", false },
        .{ "j", true },   .{ "l", true },
    };
    try testing.expectEqual(expected.len, literals.items.len);
    for (expected, literals.items) |want, literal| {
        try testing.expectEqualStrings(want[0], literal.text);
        try testing.expectEqual(want[1], literal.sql);
    }
}

test "client_literals: a regular expression, a division, a tagged template, js(code)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "x = a / b / c; y = /'`/g.test(s); z = html`<p>`; js('run()', {});";
    const literals = try read(arena.allocator(), content, "//");
    try testing.expect(literals.failure == null);
    try testing.expectEqual(@as(usize, 2), literals.items.len);
    try testing.expect(literals.items[0].tagged);
    try testing.expect(!literals.items[0].js_code);
    try testing.expect(literals.items[1].js_code);
    try testing.expectEqualStrings("run()", literals.items[1].text);
}

test "client_literals: a division after a non-null assertion or a postfix update" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Each `/` divides: read as a regular expression, the first would
    // run to the second and take the string `'x'` into it.
    const divisions = [_][]const u8{
        "const half = total! / count + 'x' + 1 / 2;",
        "const h = a[0]! / 2 + 'x' + f()! / 3;",
        "i++ / 2 + 'x' + j-- / 3;",
        "a !== b / 2 + 'x' + 1 / 2;",
    };
    for (divisions) |content| {
        const literals = try read(arena.allocator(), content, "//");
        try testing.expect(literals.failure == null);
        try testing.expectEqual(@as(usize, 1), literals.items.len);
        try testing.expectEqualStrings("x", literals.items[0].text);
    }
    // After an operator, `!` is a not and a `/` begins a regular expression.
    const expressions = [_][]const u8{
        "ok = !/'/.test(s);",
        "ok = a != /'/.source;",
        "return !/'/.test(s);",
    };
    for (expressions) |content| {
        const literals = try read(arena.allocator(), content, "//");
        try testing.expect(literals.failure == null);
        try testing.expectEqual(@as(usize, 0), literals.items.len);
    }
}

test "client_literals: CR LF is LF; nesting past the bound and an unclosed literal stop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const crlf = try read(arena.allocator(), "'a\\r\\nb'", "//");
    try testing.expectEqualStrings("a\nb", crlf.items[0].text);

    const unclosed = try read(arena.allocator(), "a = 'x; b = `y`;", "//");
    try testing.expect(unclosed.failure.?.reason == .unreadable);
    try testing.expectEqual(@as(usize, 0), unclosed.items.len);

    var deep: std.ArrayListUnmanaged(u8) = .{};
    for (0..nesting_max + 1) |_| try deep.appendSlice(arena.allocator(), "`${");
    const nested = try read(arena.allocator(), deep.items, "//");
    try testing.expect(nested.failure.?.reason == .nesting);
}
