//! CSS's tokenizer: CSS Syntax Module Level 3, section 4
//! (https://www.w3.org/TR/css-syntax-3/#tokenization), written from the
//! standard's algorithms, one function for each, under the standard's
//! names. Pure, and it knows nothing of what its tokens are for.
//!
//! Why a tokenizer and not a search for `url(`: where a stylesheet names
//! a file is decided by CSS's own reading of it. A string may hold
//! `url(`; a comment may; an escape (`\75rl(`, `url(\2e\2e/x)`) spells a
//! name or a path the bytes do not show; `@import"x"` has no space to
//! look for. The build rewrites the paths a browser would fetch
//! (`client_assets.zig`), so it reads the text as a browser does.
//!
//! The input is bytes. The standard's preprocessing is done in place,
//! so every token keeps its place in the text as written: CR, FF and
//! CR LF are newlines; NUL is U+FFFD. A byte of 0x80 or more is part of
//! a non-ASCII code point, which is an ident code point whichever one it
//! is, so UTF-8 is carried through and never decoded.
//!
//! Each token has its place (`start`, `end`) and, for the kinds that
//! have one, its value with escapes decoded (`Tokens.value`): an ident's
//! name, a string's or a URL's text, a dimension's unit.
//!
//! Tested against the conformance tests the tokenizers of the browsers'
//! own engines grew up on (`testdata/css_component_value_list.json`,
//! see the test).

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;

pub const Kind = enum(u8) {
    ident,
    function,
    at_keyword,
    hash,
    string,
    bad_string,
    url,
    bad_url,
    delim,
    number,
    percentage,
    dimension,
    whitespace,
    cdo,
    cdc,
    colon,
    semicolon,
    comma,
    square_open,
    square_close,
    paren_open,
    paren_close,
    curly_open,
    curly_close,
};

pub const Token = struct {
    kind: Kind,
    /// Its bytes in the text: `text[start..end]`.
    start: u32,
    end: u32,
    /// Its value, in `Tokens.values`: empty for a kind that has none.
    value_start: u32 = 0,
    value_end: u32 = 0,
    /// A hash whose value is an identifier (`type` "id").
    hash_id: bool = false,
    /// A number, percentage or dimension written as an integer.
    integer: bool = false,
    /// For a number, percentage or dimension: where its digits end.
    number_end: u32 = 0,
    /// A string or a URL the text ended inside.
    eof: bool = false,
};

pub const Tokens = struct {
    text: []const u8,
    tokens: []const Token,
    values: []const u8,

    pub fn value(tokens: *const Tokens, token: Token) []const u8 {
        return tokens.values[token.value_start..token.value_end];
    }

    pub fn raw(tokens: *const Tokens, token: Token) []const u8 {
        return tokens.text[token.start..token.end];
    }
};

/// The longest text read: a token's place is 32 bits.
pub const text_size_max = std.math.maxInt(u32) - 1;

pub fn tokenize(arena: std.mem.Allocator, text: []const u8) !Tokens {
    assert(text.len <= text_size_max);
    var tokenizer: Tokenizer = .{ .arena = arena, .text = text };
    while (try tokenizer.consume_token()) |token| {
        assert(token.start < token.end);
        assert(token.end <= text.len);
        try tokenizer.tokens.append(arena, token);
    }
    assert(tokenizer.at == text.len);
    return .{ .text = text, .tokens = tokenizer.tokens.items, .values = tokenizer.values.items };
}

const replacement = "\u{FFFD}";

fn is_newline(char: u8) bool {
    return char == '\n' or char == '\r' or char == 0x0C;
}

fn is_whitespace(char: u8) bool {
    return is_newline(char) or char == '\t' or char == ' ';
}

fn is_digit(char: u8) bool {
    return char >= '0' and char <= '9';
}

fn is_hex_digit(char: u8) bool {
    return is_digit(char) or (char >= 'a' and char <= 'f') or (char >= 'A' and char <= 'F');
}

/// An ident-start code point: a letter, a non-ASCII code point, `_`.
/// NUL is U+FFFD after preprocessing, which is non-ASCII.
fn is_ident_start(char: u8) bool {
    return (char >= 'a' and char <= 'z') or (char >= 'A' and char <= 'Z') or
        char >= 0x80 or char == '_' or char == 0;
}

fn is_ident(char: u8) bool {
    return is_ident_start(char) or is_digit(char) or char == '-';
}

/// A non-printable code point. Not NUL: preprocessing made it U+FFFD.
fn is_non_printable(char: u8) bool {
    return (char >= 0x01 and char <= 0x08) or char == 0x0B or
        (char >= 0x0E and char <= 0x1F) or char == 0x7F;
}

const Tokenizer = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    at: u32 = 0,
    tokens: std.ArrayListUnmanaged(Token) = .{},
    values: std.ArrayListUnmanaged(u8) = .{},

    /// The code point `ahead` past the next: null at the end.
    fn peek(t: *const Tokenizer, ahead: u32) ?u8 {
        const index = @as(usize, t.at) + ahead;
        if (index >= t.text.len) return null;
        return t.text[index];
    }

    /// The bytes of the white space code point `ahead` past the next: 0
    /// when it is not white space, 2 for CR LF, which is one newline.
    fn whitespace_size(t: *const Tokenizer, ahead: u32) u32 {
        const char = t.peek(ahead) orelse return 0;
        if (!is_whitespace(char)) return 0;
        if (char == '\r' and t.peek(ahead + 1) == '\n') return 2;
        return 1;
    }

    /// Consumes one code point's first byte; CR LF is one newline.
    fn advance(t: *Tokenizer) void {
        assert(t.at < t.text.len);
        const char = t.text[t.at];
        t.at += 1;
        if (char == '\r' and t.at < t.text.len and t.text[t.at] == '\n') t.at += 1;
    }

    /// Appends the byte at `at` to the value, as preprocessing leaves it.
    fn value_append_next(t: *Tokenizer) !void {
        const char = t.text[t.at];
        if (char == 0) {
            try t.values.appendSlice(t.arena, replacement);
        } else {
            try t.values.append(t.arena, char);
        }
        t.at += 1;
    }

    /// 4.3.8: two code points are a valid escape.
    fn valid_escape(first: ?u8, second: ?u8) bool {
        if (first == null or first.? != '\\') return false;
        if (second) |char| return !is_newline(char);
        return true;
    }

    /// 4.3.9: three code points would start an ident sequence.
    fn would_start_ident(first: ?u8, second: ?u8, third: ?u8) bool {
        const char = first orelse return false;
        if (char == '-') {
            if (second) |next| {
                if (is_ident_start(next) or next == '-') return true;
            }
            return valid_escape(second, third);
        }
        if (is_ident_start(char)) return true;
        if (char == '\\') return valid_escape(first, second);
        return false;
    }

    /// 4.3.10: three code points would start a number.
    fn would_start_number(first: ?u8, second: ?u8, third: ?u8) bool {
        const char = first orelse return false;
        if (char == '+' or char == '-') {
            const next = second orelse return false;
            if (is_digit(next)) return true;
            if (next != '.') return false;
            return third != null and is_digit(third.?);
        }
        if (char == '.') return second != null and is_digit(second.?);
        return is_digit(char);
    }

    /// 4.3.2: comments, any number of them. One the text ends inside
    /// runs to the end.
    fn consume_comments(t: *Tokenizer) void {
        while (t.peek(0) == '/' and t.peek(1) == '*') {
            t.at += 2;
            while (true) {
                if (t.at >= t.text.len) return;
                if (t.peek(0) == '*' and t.peek(1) == '/') {
                    t.at += 2;
                    break;
                }
                t.at += 1;
            }
        }
    }

    /// 4.3.1: the next token; null at the end of the text.
    fn consume_token(t: *Tokenizer) !?Token {
        t.consume_comments();
        const start = t.at;
        const char = t.peek(0) orelse return null;
        if (is_whitespace(char)) {
            while (t.peek(0)) |next| {
                if (!is_whitespace(next)) break;
                t.advance();
            }
            return t.simple(.whitespace, start);
        }
        switch (char) {
            '"', '\'' => return try t.consume_string(),
            '#' => {
                const named = t.peek(1) != null and is_ident(t.peek(1).?);
                if (!named and !valid_escape(t.peek(1), t.peek(2))) return t.delim(start);
                t.at += 1;
                const id = would_start_ident(t.peek(0), t.peek(1), t.peek(2));
                var token = try t.consume_ident_sequence(.hash, start);
                token.hash_id = id;
                return token;
            },
            '(' => return t.single(.paren_open, start),
            ')' => return t.single(.paren_close, start),
            '+', '.' => {
                if (would_start_number(t.peek(0), t.peek(1), t.peek(2))) {
                    return try t.consume_numeric();
                }
                return t.delim(start);
            },
            ',' => return t.single(.comma, start),
            '-' => {
                if (would_start_number(t.peek(0), t.peek(1), t.peek(2))) {
                    return try t.consume_numeric();
                }
                if (t.peek(1) == '-' and t.peek(2) == '>') {
                    t.at += 3;
                    return t.simple(.cdc, start);
                }
                if (would_start_ident(t.peek(0), t.peek(1), t.peek(2))) {
                    return try t.consume_ident_like();
                }
                return t.delim(start);
            },
            ':' => return t.single(.colon, start),
            ';' => return t.single(.semicolon, start),
            '<' => {
                if (t.peek(1) == '!' and t.peek(2) == '-' and t.peek(3) == '-') {
                    t.at += 4;
                    return t.simple(.cdo, start);
                }
                return t.delim(start);
            },
            '@' => {
                if (!would_start_ident(t.peek(1), t.peek(2), t.peek(3))) return t.delim(start);
                t.at += 1;
                return try t.consume_ident_sequence(.at_keyword, start);
            },
            '[' => return t.single(.square_open, start),
            '\\' => {
                // Not a valid escape: a parse error, and a delim.
                if (!valid_escape(t.peek(0), t.peek(1))) return t.delim(start);
                return try t.consume_ident_like();
            },
            ']' => return t.single(.square_close, start),
            '{' => return t.single(.curly_open, start),
            '}' => return t.single(.curly_close, start),
            else => {},
        }
        if (is_digit(char)) return try t.consume_numeric();
        if (is_ident_start(char)) return try t.consume_ident_like();
        return t.delim(start);
    }

    fn simple(t: *const Tokenizer, kind: Kind, start: u32) Token {
        assert(t.at > start);
        return .{ .kind = kind, .start = start, .end = t.at };
    }

    fn single(t: *Tokenizer, kind: Kind, start: u32) Token {
        assert(t.at == start);
        t.at += 1;
        return .{ .kind = kind, .start = start, .end = t.at };
    }

    /// A delim: one code point, all the bytes of it (a non-ASCII code
    /// point is never one: it starts an ident).
    fn delim(t: *Tokenizer, start: u32) Token {
        assert(t.at == start);
        assert(t.text[start] < 0x80);
        t.at += 1;
        return .{ .kind = .delim, .start = start, .end = t.at };
    }

    /// 4.3.7: an escaped code point, the `\` already consumed, appended
    /// to the value.
    fn consume_escaped(t: *Tokenizer) !void {
        const char = t.peek(0) orelse {
            // The end of the text: a parse error, U+FFFD.
            try t.values.appendSlice(t.arena, replacement);
            return;
        };
        if (!is_hex_digit(char)) {
            try t.value_append_next();
            return;
        }
        var code: u32 = 0;
        var digits: u32 = 0;
        while (digits < 6) : (digits += 1) {
            const digit = t.peek(0) orelse break;
            if (!is_hex_digit(digit)) break;
            code = code * 16 + (std.fmt.charToDigit(digit, 16) catch unreachable);
            t.at += 1;
        }
        assert(digits >= 1);
        if (t.peek(0)) |next| {
            if (is_whitespace(next)) t.advance();
        }
        const surrogate = code >= 0xD800 and code <= 0xDFFF;
        if (code == 0 or surrogate or code > 0x10FFFF) {
            try t.values.appendSlice(t.arena, replacement);
            return;
        }
        var buffer: [4]u8 = undefined;
        const size = std.unicode.utf8Encode(@intCast(code), &buffer) catch unreachable;
        try t.values.appendSlice(t.arena, buffer[0..size]);
    }

    /// 4.3.11: an ident sequence, into the value; the token is of `kind`
    /// from `start`.
    fn consume_ident_sequence(t: *Tokenizer, kind: Kind, start: u32) !Token {
        const value_start: u32 = @intCast(t.values.items.len);
        while (t.peek(0)) |char| {
            if (is_ident(char)) {
                try t.value_append_next();
            } else if (valid_escape(t.peek(0), t.peek(1))) {
                t.at += 1;
                try t.consume_escaped();
            } else break;
        }
        return .{
            .kind = kind,
            .start = start,
            .end = t.at,
            .value_start = value_start,
            .value_end = @intCast(t.values.items.len),
        };
    }

    /// 4.3.4: an ident-like token: an ident, a function, a URL or a bad
    /// URL.
    fn consume_ident_like(t: *Tokenizer) !Token {
        const start = t.at;
        var token = try t.consume_ident_sequence(.ident, start);
        if (t.peek(0) != '(') return token;
        const name = t.values.items[token.value_start..token.value_end];
        t.at += 1;
        token.end = t.at;
        token.kind = .function;
        if (!std.ascii.eqlIgnoreCase(name, "url")) return token;
        // `url(`: a function when a string follows, else a URL. White
        // space is consumed while two code points of it are next, so
        // one is left before a quote for the function's arguments.
        while (true) {
            const first = t.whitespace_size(0);
            if (first == 0) break;
            if (t.whitespace_size(first) == 0) break;
            t.at += first;
        }
        const quote_at = t.whitespace_size(0);
        const quote = t.peek(quote_at);
        if (quote == '"' or quote == '\'') return token;
        // The name is no part of a URL's value.
        t.values.shrinkRetainingCapacity(token.value_start);
        return try t.consume_url(start);
    }

    /// 4.3.5: a string, from its quote.
    fn consume_string(t: *Tokenizer) !Token {
        const start = t.at;
        const ending = t.text[t.at];
        assert(ending == '"' or ending == '\'');
        t.at += 1;
        const value_start: u32 = @intCast(t.values.items.len);
        var kind: Kind = .string;
        var eof = false;
        while (true) {
            const char = t.peek(0) orelse {
                eof = true;
                break;
            };
            if (char == ending) {
                t.at += 1;
                break;
            }
            if (is_newline(char)) {
                // A parse error: a bad string, the newline not consumed.
                kind = .bad_string;
                t.values.shrinkRetainingCapacity(value_start);
                break;
            }
            if (char == '\\') {
                const next = t.peek(1) orelse {
                    // A `\` at the end of the text: nothing.
                    t.at += 1;
                    continue;
                };
                t.at += 1;
                if (is_newline(next)) {
                    t.advance();
                } else {
                    try t.consume_escaped();
                }
                continue;
            }
            try t.value_append_next();
        }
        return .{
            .kind = kind,
            .start = start,
            .end = t.at,
            .value_start = value_start,
            .value_end = @intCast(t.values.items.len),
            .eof = eof,
        };
    }

    /// 4.3.6: a URL, `url(` already consumed; the token is from `start`.
    fn consume_url(t: *Tokenizer, start: u32) !Token {
        const value_start: u32 = @intCast(t.values.items.len);
        t.consume_whitespace();
        var eof = false;
        while (true) {
            const char = t.peek(0) orelse {
                eof = true;
                break;
            };
            if (char == ')') {
                t.at += 1;
                break;
            }
            if (is_whitespace(char)) {
                t.consume_whitespace();
                const next = t.peek(0) orelse {
                    eof = true;
                    break;
                };
                if (next == ')') {
                    t.at += 1;
                    break;
                }
                return t.consume_bad_url(start, value_start);
            }
            if (char == '"' or char == '\'' or char == '(' or is_non_printable(char)) {
                return t.consume_bad_url(start, value_start);
            }
            if (char == '\\') {
                if (!valid_escape(t.peek(0), t.peek(1))) {
                    return t.consume_bad_url(start, value_start);
                }
                t.at += 1;
                try t.consume_escaped();
                continue;
            }
            try t.value_append_next();
        }
        return .{
            .kind = .url,
            .start = start,
            .end = t.at,
            .value_start = value_start,
            .value_end = @intCast(t.values.items.len),
            .eof = eof,
        };
    }

    fn consume_whitespace(t: *Tokenizer) void {
        while (t.peek(0)) |char| {
            if (!is_whitespace(char)) break;
            t.advance();
        }
    }

    /// 4.3.14: the remnants of a bad URL, up to its `)` or the end. It
    /// has no value.
    fn consume_bad_url(t: *Tokenizer, start: u32, value_start: u32) Token {
        t.values.shrinkRetainingCapacity(value_start);
        while (t.peek(0)) |char| {
            if (char == ')') {
                t.at += 1;
                break;
            }
            if (valid_escape(t.peek(0), t.peek(1))) {
                // An escaped `)` does not end it. What the escape spells
                // is not kept.
                t.at += 1;
                if (t.at < t.text.len) t.at += 1;
                continue;
            }
            t.at += 1;
        }
        return .{ .kind = .bad_url, .start = start, .end = t.at };
    }

    /// 4.3.12: a number: its digits end at `at`. Whether it is written
    /// as an integer.
    fn consume_number(t: *Tokenizer) bool {
        var integer = true;
        if (t.peek(0) == '+' or t.peek(0) == '-') t.at += 1;
        t.consume_digits();
        if (t.peek(0) == '.' and t.peek(1) != null and is_digit(t.peek(1).?)) {
            t.at += 2;
            integer = false;
            t.consume_digits();
        }
        if (t.peek(0) == 'e' or t.peek(0) == 'E') {
            const signed = t.peek(1) == '+' or t.peek(1) == '-';
            const digit = if (signed) t.peek(2) else t.peek(1);
            if (digit != null and is_digit(digit.?)) {
                t.at += if (signed) 3 else 2;
                integer = false;
                t.consume_digits();
            }
        }
        return integer;
    }

    fn consume_digits(t: *Tokenizer) void {
        while (t.peek(0)) |char| {
            if (!is_digit(char)) break;
            t.at += 1;
        }
    }

    /// 4.3.3: a numeric token: a number, a percentage or a dimension.
    fn consume_numeric(t: *Tokenizer) !Token {
        const start = t.at;
        const integer = t.consume_number();
        const number_end = t.at;
        assert(number_end > start);
        if (would_start_ident(t.peek(0), t.peek(1), t.peek(2))) {
            var token = try t.consume_ident_sequence(.dimension, start);
            token.integer = integer;
            token.number_end = number_end;
            return token;
        }
        var kind: Kind = .number;
        if (t.peek(0) == '%') {
            t.at += 1;
            kind = .percentage;
        }
        return .{
            .kind = kind,
            .start = start,
            .end = t.at,
            .integer = integer,
            .number_end = number_end,
        };
    }
};

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

/// The component values of `tokens` from `index`, up to the token that
/// ends the block open (`ending`, or the text's end), written as the
/// conformance tests write them. Returns the index past what it read.
fn components_write(
    out: *std.ArrayList(u8),
    tokens: *const Tokens,
    index_start: usize,
    ending: ?Kind,
) !usize {
    var index = index_start;
    while (index < tokens.tokens.len) {
        const token = tokens.tokens[index];
        index += 1;
        if (ending != null and token.kind == ending.?) return index;
        const w = out.writer();
        switch (token.kind) {
            .ident, .at_keyword, .string, .url => {
                try w.print("[{s} ", .{switch (token.kind) {
                    .ident => "ident",
                    .at_keyword => "at-keyword",
                    .string => "string",
                    .url => "url",
                    else => unreachable,
                }});
                try std.json.stringify(tokens.value(token), .{}, w);
                try w.writeAll("]");
                if (token.eof) {
                    try w.print("[error eof-in-{s}]", .{@tagName(token.kind)});
                }
            },
            .hash => {
                try w.writeAll("[hash ");
                try std.json.stringify(tokens.value(token), .{}, w);
                try w.print(" {s}]", .{if (token.hash_id) "id" else "unrestricted"});
            },
            .bad_string => try w.writeAll("[error bad-string]"),
            .bad_url => try w.writeAll("[error bad-url]"),
            .delim => try std.json.stringify(tokens.raw(token), .{}, w),
            .number, .percentage, .dimension => {
                const representation = tokens.text[token.start..token.number_end];
                try w.print("[{s} ", .{@tagName(token.kind)});
                try std.json.stringify(representation, .{}, w);
                // Zero has one spelling here: `-0` is 0.
                try w.print(" {d} {s}", .{
                    zero_plain(try std.fmt.parseFloat(f64, representation)),
                    if (token.integer) "integer" else "number",
                });
                if (token.kind == .dimension) {
                    try w.writeAll(" ");
                    try std.json.stringify(tokens.value(token), .{}, w);
                }
                try w.writeAll("]");
            },
            .whitespace => try w.writeAll("\" \""),
            .cdo => try w.writeAll("\"<!--\""),
            .cdc => try w.writeAll("\"-->\""),
            .colon => try w.writeAll("\":\""),
            .semicolon => try w.writeAll("\";\""),
            .comma => try w.writeAll("\",\""),
            .function => {
                try w.writeAll("[function ");
                try std.json.stringify(tokens.value(token), .{}, w);
                index = try components_write(out, tokens, index, .paren_close);
                try w.writeAll("]");
            },
            .square_open => {
                try w.writeAll("[\"[]\"");
                index = try components_write(out, tokens, index, .square_close);
                try w.writeAll("]");
            },
            .paren_open => {
                try w.writeAll("[\"()\"");
                index = try components_write(out, tokens, index, .paren_close);
                try w.writeAll("]");
            },
            .curly_open => {
                try w.writeAll("[\"{}\"");
                index = try components_write(out, tokens, index, .curly_close);
                try w.writeAll("]");
            },
            .square_close => try w.writeAll("[error ]]"),
            .paren_close => try w.writeAll("[error )]"),
            .curly_close => try w.writeAll("[error }]"),
        }
    }
    return index;
}

fn zero_plain(number: f64) f64 {
    return if (number == 0) 0 else number;
}

/// The tests' expected component values, written the same way. The
/// tests are of the draft before Level 3 dropped two kinds of token:
/// the match tokens (`~=`, `|=`, `^=`, `$=`, `*=`, `||`), which Level 3
/// reads as two delims and are written here as that; and unicode
/// ranges, whose cases are passed over (`unicode_range`).
fn expected_write(out: *std.ArrayList(u8), value: std.json.Value) !void {
    const w = out.writer();
    switch (value) {
        .string => |text| {
            const match = text.len == 2 and (text[1] == '=' or text[1] == '|') and
                std.mem.indexOfScalar(u8, "~|^$*", text[0]) != null;
            if (match) {
                try std.json.stringify(text[0..1], .{}, w);
                try std.json.stringify(text[1..2], .{}, w);
            } else {
                try std.json.stringify(text, .{}, w);
            }
        },
        .array => |array| {
            const items = array.items;
            const head = items[0].string;
            const block = std.mem.eql(u8, head, "[]") or std.mem.eql(u8, head, "()") or
                std.mem.eql(u8, head, "{}");
            if (block) {
                try w.print("[\"{s}\"", .{head});
                for (items[1..]) |item| try expected_write(out, item);
                try w.writeAll("]");
            } else if (std.mem.eql(u8, head, "function")) {
                try w.writeAll("[function ");
                try std.json.stringify(items[1].string, .{}, w);
                for (items[2..]) |item| try expected_write(out, item);
                try w.writeAll("]");
            } else if (std.mem.eql(u8, head, "error")) {
                try w.print("[error {s}]", .{items[1].string});
            } else if (std.mem.eql(u8, head, "hash")) {
                try w.writeAll("[hash ");
                try std.json.stringify(items[1].string, .{}, w);
                try w.print(" {s}]", .{items[2].string});
            } else if (items.len == 2) {
                try w.print("[{s} ", .{head});
                try std.json.stringify(items[1].string, .{}, w);
                try w.writeAll("]");
            } else {
                // A number, a percentage, a dimension.
                assert(items.len == 4 or items.len == 5);
                const number: f64 = switch (items[2]) {
                    .integer => |integer| @floatFromInt(integer),
                    .float => |float| float,
                    else => unreachable,
                };
                try w.print("[{s} ", .{head});
                try std.json.stringify(items[1].string, .{}, w);
                try w.print(" {d} {s}", .{ zero_plain(number), items[3].string });
                if (items.len == 5) {
                    try w.writeAll(" ");
                    try std.json.stringify(items[4].string, .{}, w);
                }
                try w.writeAll("]");
            }
        },
        else => unreachable,
    }
}

fn unicode_range(value: std.json.Value) bool {
    const items = switch (value) {
        .array => |array| array.items,
        else => return false,
    };
    if (items.len > 0 and items[0] == .string and
        std.mem.eql(u8, items[0].string, "unicode-range")) return true;
    for (items) |item| {
        if (unicode_range(item)) return true;
    }
    return false;
}

test "css_tokenizer: the conformance tests' component values" {
    // css-parsing-tests (CourtBouillon, before that SimonSapin), commit
    // 203ce36bffd617db7f118c551e32794561fb273d, component_value_list.json,
    // public domain (CC0): each case is a text and the component values a
    // conforming tokenizer and block reader make of it. Not typed here:
    // the file as fetched, its digest checked below.
    const fixture = @embedFile("testdata/css_component_value_list.json");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(fixture, &digest, .{});
    try testing.expectEqualStrings(
        fixture_sha256,
        &std.fmt.bytesToHex(digest, .lower),
    );

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, fixture, .{});
    const cases = parsed.array.items;
    try testing.expect(cases.len % 2 == 0);

    var compared: u32 = 0;
    var passed_over: u32 = 0;
    var index: usize = 0;
    while (index < cases.len) : (index += 2) {
        const text = cases[index].string;
        if (unicode_range(cases[index + 1])) {
            passed_over += 1;
            continue;
        }
        const tokens = try tokenize(arena, text);
        var found = std.ArrayList(u8).init(arena);
        const end = try components_write(&found, &tokens, 0, null);
        try testing.expectEqual(tokens.tokens.len, end);
        var expected = std.ArrayList(u8).init(arena);
        for (cases[index + 1].array.items) |item| try expected_write(&expected, item);
        testing.expectEqualStrings(expected.items, found.items) catch |err| {
            std.debug.print("css text: {s}\n", .{text});
            return err;
        };
        compared += 1;
    }
    // Every case is compared but the unicode ranges', by count: a case
    // passed over by mistake changes these.
    try testing.expectEqual(@as(u32, fixture_cases_compared), compared);
    try testing.expectEqual(@as(u32, fixture_cases_unicode_range), passed_over);
}

const fixture_sha256 = "a8d7a5252373b892cfcac359360930ad9a57ed918a84331bcf0c872b80f83200";
const fixture_cases_compared = 41;
const fixture_cases_unicode_range = 9;

test "css_tokenizer: every token keeps its place, and the places cover the text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const text = "@import\"a.css\";/* c */a{b:url( x\\29 y )}\r\n" ++
        ".c{d:image-set('e' 1x)} u\\72l(f) \\";
    const tokens = try tokenize(arena, text);
    var at: u32 = 0;
    for (tokens.tokens) |token| {
        // Between two tokens there is nothing, or comments.
        const gap = text[at..token.start];
        if (gap.len > 0) {
            try testing.expect(std.mem.startsWith(u8, gap, "/*"));
            try testing.expect(std.mem.endsWith(u8, gap, "*/"));
        }
        at = token.end;
    }
    try testing.expectEqual(text.len, at);

    const kinds = [_]Kind{
        .at_keyword, .string,      .semicolon,   .ident,      .curly_open, .ident,
        .colon,      .url,         .curly_close, .whitespace, .delim,      .ident,
        .curly_open, .ident,       .colon,       .function,   .string,     .whitespace,
        .dimension,  .paren_close, .curly_close, .whitespace, .url,        .whitespace,
        .ident,
    };
    try testing.expectEqual(kinds.len, tokens.tokens.len);
    for (kinds, tokens.tokens) |kind, token| try testing.expectEqual(kind, token.kind);
    try testing.expectEqualStrings("import", tokens.value(tokens.tokens[0]));
    try testing.expectEqualStrings("a.css", tokens.value(tokens.tokens[1]));
    try testing.expectEqualStrings("x)y", tokens.value(tokens.tokens[7]));
    try testing.expectEqualStrings("url( x\\29 y )", tokens.raw(tokens.tokens[7]));
    try testing.expectEqualStrings("image-set", tokens.value(tokens.tokens[15]));
    // An escape spells the name: `u\72l(` is `url(`.
    try testing.expectEqualStrings("f", tokens.value(tokens.tokens[22]));
    // A `\` at the text's end is U+FFFD, in an ident.
    try testing.expectEqualStrings(replacement, tokens.value(tokens.tokens[24]));
}

test "css_tokenizer: any bytes are read to the end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var prng = stdx.PRNG.from_seed(0x5eed);
    const alphabet = "url(\"')\\/*@#-.+e0a \n\r\x0c\x00\x7f\xc3{}[];:,<!>%";
    var text: [48]u8 = undefined;
    for (0..20_000) |_| {
        const size = prng.int_inclusive(usize, text.len);
        for (text[0..size]) |*byte| {
            byte.* = if (prng.boolean()) alphabet[prng.index(alphabet)] else prng.int(u8);
        }
        const tokens = try tokenize(arena, text[0..size]);
        var at: u32 = 0;
        for (tokens.tokens) |token| {
            try testing.expect(token.start >= at);
            try testing.expect(token.end > token.start);
            try testing.expect(token.value_start <= token.value_end);
            at = token.end;
        }
        try testing.expect(at <= size);
        _ = arena_state.reset(.retain_capacity);
    }
}
