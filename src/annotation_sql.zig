//! SQL as a sidecar's handler writes it, read as the run time runs it.
//!
//! The SDK runs the first argument of `db.query`, `db.queryAll` and
//! `db.execute`. The build reads that argument here, once, for every check that needs its SQL:
//! that it is written out (`sql_not_literal`), what each phase may run
//! (`calls_check`), the rows a write says (`write_rows_check` in
//! `annotation_handle_checks.zig`), a worker's reads
//! (`annotation_body_checks.zig`) and the queries the server runs ahead
//! of the sidecar (`extract_prefetch_queries` in the scanner).
//!
//! A literal is read as the language reads it (`literal_read`): a
//! string in double or single quotes, or a template with no `${}`, its
//! escapes decoded and a template's line breaks as the language gives
//! them. The bytes the build checks are the bytes the SDK sends, so
//! the quotation marks a developer chooses never change what is checked
//! or how a request runs.
//!
//! A statement is read by its words (`statement_read`): the verb a
//! leading `WITH` leads to, an `INSERT`'s conflict clause and its rows.
//! Its own file because the scanner is near the 256 KiB a file may have
//! (tidy, "tidy no large blobs").

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const diagnostic = @import("build_diagnostic.zig");

const Annotation = scanner.Annotation;
const Diagnostics = diagnostic.List;
const Kind = diagnostic.Kind;
const Span = diagnostic.Span;
const is_identifier_char = body_checks.is_identifier_char;
const skip_string_literal = body_checks.skip_string_literal;

/// The most bytes of SQL the server runs (`protocol.sql_max`): a
/// literal whose value is longer is refused (`sql_too_long`), as the
/// server would refuse it at run time.
pub const text_max = protocol.sql_max;

// =====================================================================
// A string literal, as the language reads it
// =====================================================================

/// A string literal and its value.
pub const Literal = struct {
    /// The literal whole, its quotes included.
    span: Span,
    /// Its value as the SDK sends it: UTF-8, escapes decoded. In the
    /// buffer `literal_read` was given.
    text: []const u8,

    /// Between its quotes: where a check of its SQL points.
    pub fn inside(literal: Literal) Span {
        assert(literal.span.end - literal.span.start >= 2);
        return .{ .start = literal.span.start + 1, .end = literal.span.end - 1 };
    }
};

pub const LiteralError = error{
    /// Not a quote at the start.
    NotLiteral,
    /// A string that ends at its line, or a literal at the end of the code.
    Unclosed,
    /// A template with a `${}`: built when it runs.
    Substitution,
    /// An escape the language refuses in a module (`\1`, `\x4`), or
    /// bytes that are not UTF-8: the file does not load.
    Escape,
    /// A value longer than `text_max`.
    TooLong,
};

/// The literal whose opening quote is at `content[start]`, read no
/// further than `end`, its value decoded into `buffer` (`part_decode`).
pub fn literal_read(
    content: []const u8,
    start: usize,
    end: usize,
    buffer: *[text_max]u8,
) LiteralError!Literal {
    assert(start <= end);
    assert(end <= content.len);
    if (start == end) return error.NotLiteral;
    const quote = content[start];
    if (quote != '"' and quote != '\'' and quote != '`') return error.NotLiteral;

    const part = try part_decode(content, start + 1, end, quote, buffer, null);
    if (part.substitution) return error.Substitution;
    assert(content[part.stop] == quote);
    return .{
        .span = .{ .start = @intCast(start), .end = @intCast(part.stop + 1) },
        .text = buffer[0..part.len],
    };
}

/// A part of a literal, decoded: `len` bytes of value, and where it
/// stopped: at the closing quote, or at the `$` of a template's `${`
/// (`substitution`).
pub const Part = struct {
    len: usize,
    stop: usize,
    substitution: bool,
};

/// The part of a literal from `content[start]` (past its opening quote,
/// or past the `}` of a template's hole) to its closing `quote` or a
/// template's `${`, read no further than `end`, decoded into `buffer`
/// as the language reads it. TypeScript and JavaScript, which are
/// modules and so strict: `\n`, `\t`, `\r`, `\b`, `\f`, `\v`, `\0` (not
/// before a digit), `\xHH`, `\uHHHH`, `\u{H...}`, a line continuation (a
/// backslash before a line break: nothing), and a backslash before any
/// other character is that character. A template's line break is a
/// line feed, whichever it is in the file. UTF-16 surrogates written as
/// two escapes are joined; one alone is U+FFFD, as the SDK's encoder
/// writes it. With `offsets`, each byte of the value gets the offset in
/// `content` of the character or escape it was decoded from: the one
/// reader of a literal for the SQL checks and the client's build alike.
pub fn part_decode(
    content: []const u8,
    start: usize,
    end: usize,
    quote: u8,
    buffer: []u8,
    offsets: ?[]u32,
) LiteralError!Part {
    assert(start <= end);
    assert(end <= content.len);
    assert(quote == '"' or quote == '\'' or quote == '`');
    if (offsets) |given| assert(given.len >= buffer.len);

    var decoder: Decoder = .{ .buffer = buffer, .offsets = offsets };
    var pos = start;
    while (pos < end) {
        const char = content[pos];
        decoder.source = @intCast(pos);
        if (char == quote) {
            try decoder.surrogate_flush();
            return .{ .len = decoder.len, .stop = pos, .substitution = false };
        }
        if (char == '\\') {
            pos = try decoder.escape(content[0..end], pos + 1);
        } else if (char == '\r' or char == '\n') {
            if (quote != '`') return error.Unclosed;
            // A template's CR LF and CR are each one line feed.
            try decoder.unit('\n');
            pos += if (char == '\r' and pos + 1 < end and content[pos + 1] == '\n') 2 else 1;
        } else if (quote == '`' and char == '$' and pos + 1 < end and content[pos + 1] == '{') {
            try decoder.surrogate_flush();
            return .{ .len = decoder.len, .stop = pos, .substitution = true };
        } else {
            pos = try decoder.source_character(content[0..end], pos);
        }
    }
    return error.Unclosed;
}

/// The value of a literal as it is decoded: UTF-8 in `buffer`, the
/// offset in the file each byte came from in `offsets` when given, and
/// a high surrogate written as an escape, waiting for its low one.
const Decoder = struct {
    buffer: []u8,
    offsets: ?[]u32,
    len: usize = 0,
    /// The offset of the character or escape being decoded.
    source: u32 = 0,
    high: ?u16 = null,
    high_source: u32 = 0,

    fn bytes(decoder: *Decoder, value: []const u8, source: u32) LiteralError!void {
        if (decoder.len + value.len > decoder.buffer.len) return error.TooLong;
        stdx.copy_disjoint(.exact, u8, decoder.buffer[decoder.len..][0..value.len], value);
        if (decoder.offsets) |offsets| @memset(offsets[decoder.len..][0..value.len], source);
        decoder.len += value.len;
    }

    fn code_point(decoder: *Decoder, point: u21, source: u32) LiteralError!void {
        assert(point <= 0x10FFFF);
        assert(point < 0xD800 or point > 0xDFFF);
        var encoded: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(point, &encoded) catch unreachable;
        try decoder.bytes(encoded[0..length], source);
    }

    /// One UTF-16 code unit of the string, or a code point past them.
    fn unit(decoder: *Decoder, point: u21) LiteralError!void {
        assert(point <= 0x10FFFF);
        if (decoder.high) |high| {
            if (point >= 0xDC00 and point <= 0xDFFF) {
                decoder.high = null;
                const joined: u21 = 0x10000 + ((@as(u21, high) - 0xD800) << 10) + (point - 0xDC00);
                return decoder.code_point(joined, decoder.high_source);
            }
            try decoder.surrogate_flush();
        }
        if (point >= 0xD800 and point <= 0xDBFF) {
            decoder.high = @intCast(point);
            decoder.high_source = decoder.source;
        } else if (point >= 0xDC00 and point <= 0xDFFF) {
            try decoder.code_point(std.unicode.replacement_character, decoder.source);
        } else {
            try decoder.code_point(point, decoder.source);
        }
    }

    /// A high surrogate that no low one followed: U+FFFD.
    fn surrogate_flush(decoder: *Decoder) LiteralError!void {
        if (decoder.high == null) return;
        decoder.high = null;
        try decoder.code_point(std.unicode.replacement_character, decoder.high_source);
    }

    /// The character of the file at `pos`, as it is; past it.
    fn source_character(decoder: *Decoder, code: []const u8, pos: usize) LiteralError!usize {
        assert(pos < code.len);
        const length = std.unicode.utf8ByteSequenceLength(code[pos]) catch return error.Escape;
        if (pos + length > code.len) return error.Escape;
        const point = std.unicode.utf8Decode(code[pos..][0..length]) catch return error.Escape;
        try decoder.unit(point);
        return pos + length;
    }

    /// The escape after the backslash at `pos - 1`; past it.
    fn escape(decoder: *Decoder, code: []const u8, pos: usize) LiteralError!usize {
        assert(pos > 0);
        assert(code[pos - 1] == '\\');
        if (pos == code.len) return error.Unclosed;
        const simple: ?u8 = switch (code[pos]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            'b' => 0x08,
            'f' => 0x0C,
            'v' => 0x0B,
            else => null,
        };
        if (simple) |value| {
            try decoder.unit(value);
            return pos + 1;
        }
        switch (code[pos]) {
            // A line continuation: the backslash and the line break are
            // nothing, in a string and in a template.
            '\n' => return pos + 1,
            '\r' => {
                const line_feed = pos + 1 < code.len and code[pos + 1] == '\n';
                return pos + @as(usize, if (line_feed) 2 else 1);
            },
            '0' => {
                // `\0` before a digit is an octal escape, refused in a
                // module and in every template.
                if (pos + 1 < code.len and std.ascii.isDigit(code[pos + 1])) return error.Escape;
                try decoder.unit(0);
                return pos + 1;
            },
            // Octal and `\8`, `\9`: refused in a module, and in a template.
            '1'...'9' => return error.Escape,
            'x' => {
                if (pos + 3 > code.len) return error.Escape;
                const value = std.fmt.parseInt(u8, code[pos + 1 ..][0..2], 16) catch
                    return error.Escape;
                try decoder.unit(value);
                return pos + 3;
            },
            'u' => return decoder.escape_unicode(code, pos),
            else => {
                // U+2028 and U+2029 after a backslash continue the
                // line, as a line feed does.
                const separator = std.mem.startsWith(u8, code[pos..], "\u{2028}") or
                    std.mem.startsWith(u8, code[pos..], "\u{2029}");
                if (separator) return pos + 3;
                return decoder.source_character(code, pos);
            },
        }
    }

    /// `\uHHHH` or `\u{H...}`, its `u` at `pos`; past it.
    fn escape_unicode(decoder: *Decoder, code: []const u8, pos: usize) LiteralError!usize {
        assert(code[pos] == 'u');
        if (pos + 1 < code.len and code[pos + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, code, pos + 2, '}') orelse
                return error.Escape;
            const digits = code[pos + 2 .. close];
            if (digits.len == 0) return error.Escape;
            for (digits) |digit| if (!std.ascii.isHex(digit)) return error.Escape;
            // Leading zeros are allowed, any number of them.
            const significant = std.mem.trimLeft(u8, digits, "0");
            if (significant.len > 6) return error.Escape;
            const value = if (significant.len == 0)
                0
            else
                std.fmt.parseInt(u32, significant, 16) catch unreachable;
            if (value > 0x10FFFF) return error.Escape;
            try decoder.unit(@intCast(value));
            return close + 1;
        }
        if (pos + 5 > code.len) return error.Escape;
        for (code[pos + 1 ..][0..4]) |digit| if (!std.ascii.isHex(digit)) return error.Escape;
        const value = std.fmt.parseInt(u16, code[pos + 1 ..][0..4], 16) catch unreachable;
        try decoder.unit(value);
        return pos + 5;
    }
};

// =====================================================================
// The calls that run SQL
// =====================================================================

/// One call of `db.query`, `db.queryAll` or `db.execute` in a body.
pub const Call = struct {
    /// `db.execute`, ...: the call's name.
    name: Span,
    /// Its first argument.
    argument: Argument,
};

/// A call's first argument, from where its code starts to the `,`, `)`
/// or `]` that ends it outside brackets, strings and comments (`stop`),
/// and the part of it shown under the caret: its first line, or the
/// opening bracket when it is empty.
pub const Argument = struct { start: usize, stop: usize, shown: Span };

/// Each call that runs SQL in a body, in order. Every call is read:
/// those in a nested function or in a template's `${}` run SQL as well.
pub const CallIterator = struct {
    content: []const u8,
    body_end: usize,
    line_comment: []const u8,
    tokens: body_checks.CodeTokenIterator,

    pub fn init(content: []const u8, body: Span, line_comment: []const u8) CallIterator {
        assert(line_comment.len > 0);
        assert(body.end <= content.len);
        return .{
            .content = content,
            .body_end = body.end,
            .line_comment = line_comment,
            .tokens = .{
                .body = content[0..body.end],
                .pos = body.start,
                .line_comment = line_comment,
                .template_parts = true,
            },
        };
    }

    pub fn next(iterator: *CallIterator) ?Call {
        const content = iterator.content;
        while (iterator.tokens.next()) |token| {
            if (token.member) continue;
            const open = call_open(content, token.start, token.end, iterator.body_end) orelse
                continue;
            return .{
                .name = .{ .start = @intCast(token.start), .end = @intCast(open.name_end) },
                .argument = argument_read(
                    content,
                    open.argument,
                    iterator.body_end,
                    iterator.line_comment,
                ),
            };
        }
        return null;
    }
};

/// For the word at `start`, `db`: where the name of the call it begins
/// ends, and where its SQL starts, past `db.query(`, `db.queryAll(` or
/// `db.execute(`. Null for any other word or member.
fn call_open(
    content: []const u8,
    start: usize,
    word_end: usize,
    end: usize,
) ?struct { name_end: usize, argument: usize } {
    assert(start < word_end);
    assert(word_end <= end);
    const word = content[start..word_end];
    if (!std.mem.eql(u8, word, "db")) return null;
    if (word_end == end or content[word_end] != '.') return null;
    var name_end = word_end + 1;
    while (name_end < end and is_identifier_char(content[name_end])) name_end += 1;
    const name = content[word_end + 1 .. name_end];
    const runs_sql = std.mem.eql(u8, name, "query") or std.mem.eql(u8, name, "queryAll") or
        std.mem.eql(u8, name, "execute");
    if (!runs_sql) return null;
    var after = name_end;
    while (after < end and (content[after] == ' ' or content[after] == '\t')) after += 1;
    if (after == end or content[after] != '(') return null;
    return .{ .name_end = name_end, .argument = after + 1 };
}

fn argument_read(content: []const u8, from: usize, end: usize, line_comment: []const u8) Argument {
    assert(from > 0);
    assert(from <= end);
    const start = space_skip(content, from, end, line_comment);
    var depth: u32 = 0;
    var pos = start;
    var code_end = start;
    while (pos < end) {
        if (comment_skip(content, pos, end, line_comment)) |skipped| {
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

/// The SQL of an argument: one literal, with only white space and
/// comments after it, read by `literal_read`. `error.NotLiteral` for
/// anything else: a constant, strings joined with `+`, a tagged
/// template, a call, no argument.
pub fn argument_sql(
    content: []const u8,
    argument: Argument,
    line_comment: []const u8,
    buffer: *[text_max]u8,
) LiteralError!Literal {
    assert(argument.start <= argument.stop);
    const literal = try literal_read(content, argument.start, argument.stop, buffer);
    const after = space_skip(content, literal.span.end, argument.stop, line_comment);
    if (after != argument.stop) return error.NotLiteral;
    return literal;
}

/// How many values a call gives after its SQL, whose argument ends at
/// `stop`, or null when the text alone does not say: a spread
/// (`...values`), and what this reads no further (`<`, which opens the
/// types of a generic call as well as it compares; `/`, a regular
/// expression as well as a division; a template with a quote in its
/// `${}`; code that does not close). Null is never taken for a number.
pub fn values_count(
    content: []const u8,
    stop: usize,
    end: usize,
    line_comment: []const u8,
) ?u32 {
    assert(stop <= end);
    assert(end <= content.len);
    if (stop == end) return null;
    if (content[stop] == ')') return 0;
    if (content[stop] != ',') return null;
    var count: u32 = 0;
    var depth: u32 = 0;
    var begun = false;
    var pos = stop + 1;
    while (pos < end) {
        pos = space_skip(content, pos, end, line_comment);
        if (pos == end) return null;
        const char = content[pos];
        if (char == ')' and depth == 0) return count + @intFromBool(begun);
        if (char == ',' and depth == 0) {
            if (!begun) return null;
            count += 1;
            begun = false;
            pos += 1;
            continue;
        }
        begun = true;
        pos = switch (char) {
            '"', '\'', '`' => string_end(content[0..end], pos) orelse return null,
            '/' => return null,
            '<' => if (depth == 0) return null else pos + 1,
            '.' => if (depth == 0 and std.mem.startsWith(u8, content[pos..end], "..."))
                return null
            else
                pos + 1,
            '(', '[', '{' => next: {
                depth += 1;
                break :next pos + 1;
            },
            ')', ']', '}' => next: {
                if (depth == 0) return null;
                depth -= 1;
                break :next pos + 1;
            },
            else => pos + 1,
        };
    }
    return null;
}

/// Past the literal at `start`, or null when it does not close, or is a
/// template with a quote, a brace or a slash inside a `${}`.
fn string_end(code: []const u8, start: usize) ?usize {
    const quote = code[start];
    var hole = false;
    var pos = start + 1;
    while (pos < code.len) : (pos += 1) {
        const char = code[pos];
        if (hole) {
            switch (char) {
                '}' => hole = false,
                '"', '\'', '`', '{', '/' => return null,
                else => {},
            }
        } else if (char == '\\') {
            pos += 1;
        } else if (char == quote) {
            return pos + 1;
        } else if (quote == '`') {
            if (!std.mem.startsWith(u8, code[pos..], "${")) continue;
            hole = true;
            pos += 1;
        } else if (char == '\n') {
            return null;
        }
    }
    return null;
}

/// Past white space and comments from `from`.
pub fn space_skip(content: []const u8, from: usize, end: usize, line_comment: []const u8) usize {
    assert(from <= end);
    var pos = from;
    while (pos < end) {
        if (std.ascii.isWhitespace(content[pos])) {
            pos += 1;
        } else if (comment_skip(content, pos, end, line_comment)) |skipped| {
            pos = skipped;
        } else break;
    }
    return pos;
}

/// Past a comment at `pos`, or null when none begins there.
fn comment_skip(content: []const u8, pos: usize, end: usize, line_comment: []const u8) ?usize {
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

// =====================================================================
// What a phase may run
// =====================================================================

/// Each call of a sidecar's prefetch or handle that runs SQL, checked:
/// its SQL is written out (`sql_not_literal`), no longer than the
/// server runs (`sql_too_long`), what the phase may run (a prefetch
/// reads, a handle writes), never REPLACE (`write_replace`), and names
/// no table of the framework's.
pub fn calls_check(
    diagnostics: *Diagnostics,
    ann: Annotation,
    content: []const u8,
    line_comment: []const u8,
) void {
    assert(ann.phase == .prefetch or ann.phase == .execute);
    var calls = CallIterator.init(content, ann.binding.function.body, line_comment);
    while (calls.next()) |call| {
        var buffer: [text_max]u8 = undefined;
        const literal = argument_sql(content, call.argument, line_comment, &buffer) catch |err| {
            const kind: Kind = switch (err) {
                error.TooLong => .sql_too_long,
                error.NotLiteral,
                error.Unclosed,
                error.Substitution,
                error.Escape,
                => .sql_not_literal,
            };
            diagnostics.add(diagnostic.make(kind, ann.file_index, call.argument.shown, .{
                .annotation = ann.span,
            }));
            continue;
        };
        statement_check(diagnostics, ann, literal.inside(), literal.text);
    }
}

/// One statement's text, `text`, against what its phase may run, at
/// `span`.
pub fn statement_check(
    diagnostics: *Diagnostics,
    ann: Annotation,
    span: Span,
    text: []const u8,
) void {
    if (statement_refused(ann.phase, text)) |kind| {
        diagnostics.add(diagnostic.make(kind, ann.file_index, span, .{ .annotation = ann.span }));
    }
    if (scanner.sql_names_reserved(text)) {
        diagnostics.add(diagnostic.make(.sql_names_reserved_table, ann.file_index, span, .{
            .annotation = ann.span,
        }));
    }
}

/// Why the phase may not run the statement, by its words; null when it
/// may. A worker only reads, as a prefetch does; its refusal is worded
/// apart (`worker_reads_check`).
pub fn statement_refused(phase: scanner.Phase, text: []const u8) ?Kind {
    const statement = statement_read(text);
    return switch (phase) {
        .prefetch => if (statement.verb == .select) null else .prefetch_sql_not_select,
        .render => if (statement.verb == .select) null else .render_sql_not_select,
        .worker => if (statement.verb == .select) null else .worker_sql_not_select,
        .execute => switch (statement.verb) {
            .insert, .update, .delete => if (statement.conflict == .replace)
                .write_replace
            else
                null,
            .replace => .write_replace,
            .select, .values, .other => .handle_sql_not_write,
        },
        .translate, .cron => unreachable,
    };
}

// =====================================================================
// A statement, by its words
// =====================================================================

pub const Verb = enum { select, values, insert, replace, update, delete, other };

/// `INSERT OR <conflict>`, `UPDATE OR <conflict>`; `REPLACE` is
/// `INSERT OR REPLACE`.
pub const Conflict = enum { none, ignore, replace, rollback, abort, fail };

/// What an INSERT inserts.
pub const Rows = enum {
    /// `VALUES (...)`: one row.
    one,
    /// `VALUES (...), (...)`.
    several,
    /// `SELECT ...` (or `WITH ... SELECT`, `VALUES` read as a select).
    select,
    /// `DEFAULT VALUES`: one row.
    default_values,
    /// Not read: no INSERT, or one the words below do not follow.
    unknown,
};

pub const Statement = struct {
    verb: Verb,
    /// It begins with `WITH`.
    with: bool = false,
    conflict: Conflict = .none,
    rows: Rows = .unknown,
    /// `ON CONFLICT`, outside every bracket: an upsert.
    upsert: bool = false,
};

/// The statement `sql` runs: the verb a `WITH` leads to, an INSERT's
/// or an UPDATE's conflict clause, what an INSERT inserts and whether
/// it is an upsert. Read by its words, comments and quoted text not
/// read; a statement the words do not follow has `.other` (or, for an
/// INSERT, `.unknown` rows), which each check refuses or asks the most
/// of. The first statement only: SQLite runs no more of a string.
pub fn statement_read(sql: []const u8) Statement {
    var tokens: SqlTokens = .{ .sql = sql };
    var statement: Statement = .{ .verb = .other };
    var verb_token = tokens.next() orelse return statement;
    if (verb_token.word_is(sql, "WITH")) {
        statement.with = true;
        verb_token = with_skip(&tokens) orelse return statement;
    }
    const verbs = [_]struct { word: []const u8, verb: Verb }{
        .{ .word = "SELECT", .verb = .select },
        .{ .word = "VALUES", .verb = .values },
        .{ .word = "INSERT", .verb = .insert },
        .{ .word = "REPLACE", .verb = .replace },
        .{ .word = "UPDATE", .verb = .update },
        .{ .word = "DELETE", .verb = .delete },
    };
    for (verbs) |entry| {
        if (verb_token.word_is(sql, entry.word)) statement.verb = entry.verb;
    }
    switch (statement.verb) {
        .insert, .update => statement.conflict = conflict_read(&tokens),
        .replace => statement.conflict = .replace,
        .select, .values, .delete, .other => {},
    }
    if (statement.verb == .insert or statement.verb == .replace) {
        statement.rows = insert_rows(&tokens);
        statement.upsert = upsert_find(&tokens);
    }
    return statement;
}

/// Past `WITH [RECURSIVE] name [(columns)] AS [NOT] [MATERIALIZED]
/// (select) [, ...]`: the token after it, the statement's verb. Null
/// when the words are not those.
fn with_skip(tokens: *SqlTokens) ?SqlToken {
    const sql = tokens.sql;
    var token = tokens.next() orelse return null;
    if (token.word_is(sql, "RECURSIVE")) token = tokens.next() orelse return null;
    // Each table of the clause has at least a name and a bracket: the
    // tokens bound the loop.
    for (0..sql.len) |_| {
        if (token.kind != .word and token.kind != .quoted) return null;
        token = tokens.next() orelse return null;
        if (token.kind == .open) {
            if (!tokens.close_skip()) return null;
            token = tokens.next() orelse return null;
        }
        if (!token.word_is(sql, "AS")) return null;
        token = tokens.next() orelse return null;
        if (token.word_is(sql, "NOT")) token = tokens.next() orelse return null;
        if (token.word_is(sql, "MATERIALIZED")) token = tokens.next() orelse return null;
        if (token.kind != .open) return null;
        if (!tokens.close_skip()) return null;
        token = tokens.next() orelse return null;
        if (token.kind != .comma) return token;
        token = tokens.next() orelse return null;
    } else unreachable;
}

/// `OR <conflict>` after INSERT or UPDATE, if it is there.
fn conflict_read(tokens: *SqlTokens) Conflict {
    const sql = tokens.sql;
    const saved = tokens.pos;
    const token = tokens.next() orelse return .none;
    if (!token.word_is(sql, "OR")) {
        tokens.pos = saved;
        return .none;
    }
    const clause = tokens.next() orelse return .none;
    const clauses = [_]struct { word: []const u8, conflict: Conflict }{
        .{ .word = "IGNORE", .conflict = .ignore },
        .{ .word = "REPLACE", .conflict = .replace },
        .{ .word = "ROLLBACK", .conflict = .rollback },
        .{ .word = "ABORT", .conflict = .abort },
        .{ .word = "FAIL", .conflict = .fail },
    };
    for (clauses) |entry| {
        if (clause.word_is(sql, entry.word)) return entry.conflict;
    }
    return .none;
}

/// After `INSERT [OR ...]`: `INTO name [AS alias] [(columns)]`, then
/// what it inserts.
fn insert_rows(tokens: *SqlTokens) Rows {
    const sql = tokens.sql;
    var token = tokens.next() orelse return .unknown;
    if (!token.word_is(sql, "INTO")) return .unknown;
    // The table, `schema.table` at most.
    token = tokens.next() orelse return .unknown;
    if (token.kind != .word and token.kind != .quoted) return .unknown;
    token = tokens.next() orelse return .unknown;
    if (token.kind == .dot) {
        token = tokens.next() orelse return .unknown;
        if (token.kind != .word and token.kind != .quoted) return .unknown;
        token = tokens.next() orelse return .unknown;
    }
    if (token.word_is(sql, "AS")) {
        token = tokens.next() orelse return .unknown; // The alias.
        token = tokens.next() orelse return .unknown;
    }
    if (token.kind == .open) {
        if (!tokens.close_skip()) return .unknown;
        token = tokens.next() orelse return .unknown;
    }
    if (token.word_is(sql, "DEFAULT")) {
        const values = tokens.next() orelse return .unknown;
        return if (values.word_is(sql, "VALUES")) .default_values else .unknown;
    }
    if (token.word_is(sql, "SELECT") or token.word_is(sql, "WITH")) return .select;
    if (!token.word_is(sql, "VALUES")) return .unknown;
    var count: u32 = 0;
    // Each row is a bracket and a comma: the tokens bound the loop.
    for (0..sql.len + 1) |_| {
        const open = tokens.next() orelse return .unknown;
        if (open.kind != .open) return .unknown;
        if (!tokens.close_skip()) return .unknown;
        count += 1;
        const saved = tokens.pos;
        const after = tokens.next() orelse break;
        if (after.kind != .comma) {
            tokens.pos = saved;
            break;
        }
    } else unreachable;
    assert(count > 0);
    return if (count == 1) .one else .several;
}

/// Whether `ON CONFLICT` is in the rest, outside every bracket.
fn upsert_find(tokens: *SqlTokens) bool {
    const sql = tokens.sql;
    var depth: u32 = 0;
    var on = false;
    while (tokens.next()) |token| {
        switch (token.kind) {
            .open => depth += 1,
            .close => depth -|= 1,
            .semicolon => if (depth == 0) return false,
            else => {},
        }
        if (depth == 0 and on and token.word_is(sql, "CONFLICT")) return true;
        on = depth == 0 and token.word_is(sql, "ON");
    }
    return false;
}

const SqlToken = struct {
    kind: enum { word, quoted, string, open, close, comma, dot, semicolon, other },
    start: usize,
    end: usize,

    fn word_is(token: SqlToken, sql: []const u8, word: []const u8) bool {
        if (token.kind != .word) return false;
        return std.ascii.eqlIgnoreCase(sql[token.start..token.end], word);
    }
};

/// The tokens of SQL as SQLite reads them, for the words above: white
/// space and comments (`--`, `/* */`) skipped, a '...' string, a quoted
/// name ("...", `...`, [...]) and a word each one token.
const SqlTokens = struct {
    sql: []const u8,
    pos: usize = 0,

    fn next(tokens: *SqlTokens) ?SqlToken {
        const sql = tokens.sql;
        while (tokens.pos < sql.len) {
            const start = tokens.pos;
            const char = sql[start];
            if (std.ascii.isWhitespace(char)) {
                tokens.pos += 1;
                continue;
            }
            if (std.mem.startsWith(u8, sql[start..], "--")) {
                tokens.pos = std.mem.indexOfScalarPos(u8, sql, start, '\n') orelse sql.len;
                continue;
            }
            if (std.mem.startsWith(u8, sql[start..], "/*")) {
                const close = std.mem.indexOfPos(u8, sql, start + 2, "*/");
                tokens.pos = if (close) |at| at + 2 else sql.len;
                continue;
            }
            switch (char) {
                '\'', '"', '`', '[' => {
                    const closing: u8 = if (char == '[') ']' else char;
                    tokens.pos = quoted_end(sql, start, closing);
                    return .{
                        .kind = if (char == '\'') .string else .quoted,
                        .start = start,
                        .end = tokens.pos,
                    };
                },
                '(', ')', ',', '.', ';' => {
                    tokens.pos += 1;
                    return .{ .kind = switch (char) {
                        '(' => .open,
                        ')' => .close,
                        ',' => .comma,
                        '.' => .dot,
                        ';' => .semicolon,
                        else => unreachable,
                    }, .start = start, .end = tokens.pos };
                },
                else => {},
            }
            if (std.ascii.isAlphabetic(char) or char == '_' or char >= 0x80) {
                while (tokens.pos < sql.len and (is_identifier_char(sql[tokens.pos]) or
                    sql[tokens.pos] >= 0x80)) tokens.pos += 1;
                return .{ .kind = .word, .start = start, .end = tokens.pos };
            }
            tokens.pos += 1;
            return .{ .kind = .other, .start = start, .end = tokens.pos };
        }
        return null;
    }

    /// Past the bracket that closes the one just read. False when none
    /// closes it.
    fn close_skip(tokens: *SqlTokens) bool {
        var depth: u32 = 1;
        while (tokens.next()) |token| {
            if (token.kind == .open) depth += 1;
            if (token.kind == .close) {
                depth -= 1;
                if (depth == 0) return true;
            }
        }
        return false;
    }
};

/// Past the quote that closes the one at `start`: a doubled quote is
/// one of it, inside.
fn quoted_end(sql: []const u8, start: usize, closing: u8) usize {
    var pos = start + 1;
    while (pos < sql.len) : (pos += 1) {
        if (sql[pos] != closing) continue;
        if (closing != ']' and pos + 1 < sql.len and sql[pos + 1] == closing) {
            pos += 1;
            continue;
        }
        return pos + 1;
    }
    return sql.len;
}

// =====================================================================
// The rows a write says
// =====================================================================

/// The form of a write that can change no row, or more than one, and
/// so says how many it expects (`.expectRows`), as the error names it;
/// null for a write that makes exactly one row or fails. SQLite's count
/// (`sqlite3_changes64`, measured in `storage.zig`, "the rows SQLite
/// counts, for each form of write") is what the server compares:
///
/// - an INSERT of one row, `VALUES (...)` or `DEFAULT VALUES`, with no
///   conflict clause, or `OR ROLLBACK`, `OR ABORT`, `OR FAIL`: makes
///   its row, 1, or fails on a constraint, and its operation fails with
///   nothing applied. None needed.
/// - `INSERT OR IGNORE`: 0 when a constraint ignores it.
/// - `INSERT ... ON CONFLICT`: 1 when it updates, 0 for DO NOTHING.
/// - `INSERT ... SELECT`: the rows selected, 0 or many.
/// - `INSERT ... VALUES (...), (...)`: one for each row.
/// - an UPDATE or a DELETE: the rows its WHERE finds.
/// - a write that begins with `WITH`: whatever its statement does; the
///   build does not follow the tables of the clause into it.
/// - an INSERT the words above do not follow: asked for, as the safe
///   side.
///
/// Rows a trigger changes, rows a foreign key's action changes and the
/// rows REPLACE deletes are never counted; REPLACE is refused for that
/// (`write_replace`), not here.
pub fn rows_form(statement: Statement) ?[]const u8 {
    if (statement.with) return "a write that begins with WITH";
    return switch (statement.verb) {
        .update => "an UPDATE",
        .delete => "a DELETE",
        .insert => if (statement.upsert)
            "an INSERT ... ON CONFLICT"
        else if (statement.conflict == .ignore)
            "an INSERT OR IGNORE"
        else switch (statement.rows) {
            .one, .default_values => null,
            .several => "an INSERT of several rows",
            .select => "an INSERT ... SELECT",
            .unknown => "an INSERT the build does not read to its rows",
        },
        // Refused whole (`write_replace`), or not a write
        // (`handle_sql_not_write`).
        .replace, .select, .values, .other => null,
    };
}

// =====================================================================
// Tests
// =====================================================================

fn test_literal(source: []const u8) anyerror![]const u8 {
    const buffer = struct {
        var bytes: [text_max]u8 = undefined;
    };
    const literal = try literal_read(source, 0, source.len, &buffer.bytes);
    try std.testing.expectEqual(@as(u32, @intCast(source.len)), literal.span.end);
    return literal.text;
}

test "literal: each quote, read as the language reads it" {
    try std.testing.expectEqualStrings("SELECT 1", try test_literal("\"SELECT 1\""));
    try std.testing.expectEqualStrings("SELECT 'a'", try test_literal("'SELECT \\'a\\''"));
    try std.testing.expectEqualStrings("SELECT \"a\"", try test_literal("`SELECT \"a\"`"));
    // A template's line breaks are line feeds; a continuation is nothing.
    try std.testing.expectEqualStrings("SELECT\n  1\n2", try test_literal("`SELECT\r\n  1\r2`"));
    try std.testing.expectEqualStrings("SELECT 1", try test_literal("\"SELECT \\\n1\""));
    try std.testing.expectEqualStrings("SELECT 1", try test_literal("'SELECT \\\r\n1'"));
    // Escapes, and a backslash before any other character.
    try std.testing.expectEqualStrings(
        "a\tb\nc\x00d%$`",
        try test_literal("'a\\tb\\nc\\0d\\%\\$\\`'"),
    );
    try std.testing.expectEqualStrings("\u{e9}\u{e9}\u{1F600}\u{1F600}", try test_literal(
        "\"\\xe9\\u00e9\\u{1F600}\\uD83D\\uDE00\"",
    ));
    // A surrogate alone is U+FFFD, as the SDK's encoder writes it.
    try std.testing.expectEqualStrings("\u{FFFD}x\u{FFFD}", try test_literal("'\\uD83Dx\\uDE00'"));
    try std.testing.expectEqualStrings("caf\u{e9}", try test_literal("`caf\u{e9}`"));
    try std.testing.expectEqualStrings("$ {}", try test_literal("`$ {}`"));
}

test "literal: what is refused, and why" {
    try std.testing.expectError(error.Substitution, test_literal("`SELECT ${x}`"));
    try std.testing.expectError(error.Unclosed, test_literal("\"SELECT\n1\""));
    try std.testing.expectError(error.Unclosed, test_literal("'SELECT 1"));
    try std.testing.expectError(error.Escape, test_literal("'\\1'"));
    try std.testing.expectError(error.Escape, test_literal("'\\08'"));
    try std.testing.expectError(error.Escape, test_literal("'\\x4'"));
    try std.testing.expectError(error.Escape, test_literal("'\\u{110000}'"));
    try std.testing.expectError(error.Escape, test_literal("'\xff'"));
    try std.testing.expectError(error.NotLiteral, test_literal("SQL"));
    // The longest value the server runs, and one byte more.
    const longest = "'" ++ "a" ** text_max ++ "'";
    try std.testing.expectEqual(@as(usize, text_max), (try test_literal(longest)).len);
    try std.testing.expectError(error.TooLong, test_literal("'a" ++ longest[1..]));
}

test "statement: the verb, past WITH, and an INSERT's rows" {
    const cases = [_]struct { sql: []const u8, statement: Statement }{
        .{
            .sql = "select 1",
            .statement = .{ .verb = .select },
        },
        .{
            .sql = "  -- a comment\n /* and */ SELECT 1",
            .statement = .{ .verb = .select },
        },
        .{
            .sql = "WITH a AS (SELECT 1), b (x) AS NOT MATERIALIZED (SELECT 2) SELECT * FROM a",
            .statement = .{ .verb = .select, .with = true },
        },
        .{
            .sql = "with recursive \"a\" as (select 1) delete from t",
            .statement = .{ .verb = .delete, .with = true },
        },
        .{
            .sql = "WITH a AS SELECT",
            .statement = .{ .verb = .other, .with = true },
        },
        .{
            .sql = "INSERT INTO t (a, b) VALUES (?1, (SELECT 2))",
            .statement = .{ .verb = .insert, .rows = .one },
        },
        .{
            .sql = "insert into main.t values (1), (2)",
            .statement = .{ .verb = .insert, .rows = .several },
        },
        .{
            .sql = "INSERT INTO t SELECT * FROM u",
            .statement = .{ .verb = .insert, .rows = .select },
        },
        .{
            .sql = "INSERT INTO t DEFAULT VALUES",
            .statement = .{ .verb = .insert, .rows = .default_values },
        },
        .{
            .sql = "INSERT OR IGNORE INTO t VALUES (1)",
            .statement = .{ .verb = .insert, .conflict = .ignore, .rows = .one },
        },
        .{
            .sql = "INSERT OR FAIL INTO t VALUES (1)",
            .statement = .{ .verb = .insert, .conflict = .fail, .rows = .one },
        },
        .{
            .sql = "REPLACE INTO t VALUES (1)",
            .statement = .{ .verb = .replace, .conflict = .replace, .rows = .one },
        },
        .{
            .sql = "UPDATE OR REPLACE t SET a = 1",
            .statement = .{ .verb = .update, .conflict = .replace },
        },
        .{
            .sql = "INSERT INTO t AS x VALUES (1) ON CONFLICT (id) DO UPDATE SET n = x.n",
            .statement = .{ .verb = .insert, .rows = .one, .upsert = true },
        },
        .{
            .sql = "INSERT INTO t VALUES ('on conflict') -- on conflict",
            .statement = .{ .verb = .insert, .rows = .one },
        },
        .{
            .sql = "INSERT INTO [on] (\"conflict\") VALUES (1)",
            .statement = .{ .verb = .insert, .rows = .one },
        },
        .{
            .sql = "PRAGMA x",
            .statement = .{ .verb = .other },
        },
        .{
            .sql = "",
            .statement = .{ .verb = .other },
        },
    };
    for (cases) |case| {
        const statement = statement_read(case.sql);
        std.testing.expectEqualDeep(case.statement, statement) catch |err| {
            std.debug.print("{s}\n", .{case.sql});
            return err;
        };
    }
}

test "rows: only an INSERT of one row with no conflict clause says none" {
    const none = [_][]const u8{
        "INSERT INTO t VALUES (1)",
        "insert into t (a) values ((select max(a) from t))",
        "INSERT INTO t DEFAULT VALUES",
        "INSERT OR ROLLBACK INTO t VALUES (1)",
        "INSERT OR ABORT INTO t VALUES (1)",
        "INSERT OR FAIL INTO t VALUES (1)",
    };
    for (none) |sql| try std.testing.expect(rows_form(statement_read(sql)) == null);
    const said = [_]struct { sql: []const u8, form: []const u8 }{
        .{ .sql = "UPDATE t SET a = 1", .form = "an UPDATE" },
        .{ .sql = "DELETE FROM t", .form = "a DELETE" },
        .{
            .sql = "INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING",
            .form = "an INSERT ... ON CONFLICT",
        },
        .{ .sql = "INSERT OR IGNORE INTO t VALUES (1)", .form = "an INSERT OR IGNORE" },
        .{ .sql = "INSERT INTO t SELECT 1", .form = "an INSERT ... SELECT" },
        .{ .sql = "INSERT INTO t VALUES (1), (2)", .form = "an INSERT of several rows" },
        .{
            .sql = "WITH a AS (SELECT 1) INSERT INTO t VALUES (1)",
            .form = "a write that begins with WITH",
        },
        .{ .sql = "INSERT INTO t", .form = "an INSERT the build does not read to its rows" },
    };
    for (said) |case| {
        try std.testing.expectEqualStrings(case.form, rows_form(statement_read(case.sql)).?);
    }
}

test "values: how many a call gives, or that its text does not say" {
    const cases = [_]struct { []const u8, ?u32 }{
        .{ ")", 0 },
        .{ ", ctx.id)", 1 },
        .{ ", ctx.id,)", 1 },
        .{ ", f(a, b), [c, d], { e, f: 1 })", 3 },
        .{ ", \"a, b)\", 'c, d', `e, ${f}, g`)", 3 },
        .{ ", a, /* b, c */ d // e, f\n)", 2 },
        .{ ", rows.map((row) => row.id), (a < b))", 2 },
        .{ ", a as string, b ?? 0, !c, ctx.data?.d)", 4 },
        // Not said.
        .{ ", ...values)", null },
        .{ ", a, ...values)", null },
        .{ ", f<A, B>(c))", null },
        .{ ", a / 2)", null },
        .{ ", a.replace(/,/g, b))", null },
        .{ ", `${f(`a`)}`)", null },
        .{ ", a", null },
        .{ ", 'a", null },
        .{ ", , a)", null },
        .{ "]", null },
        .{ "", null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const count = values_count(case[0], 0, case[0].len, "//");
        try std.testing.expectEqual(case[1], count);
    }
}
