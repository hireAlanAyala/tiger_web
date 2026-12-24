//! A selector as a render's page takes one: the target of
//! `page.html(markup, { append | prepend | before | after: selector })`
//! and of `page.remove(selector)`, written in the syntax of
//! `document.querySelector` (`docs/internal/decision-render-writes-to-
//! page.md`, "Placement"). The browser reads it at the piece's turn and
//! needs it to match exactly one element; what the build can tell before
//! that, of a selector written as a literal string, is here.
//!
//! The check refuses only what no browser's selector parser takes:
//! Selectors Level 4 over the tokens of CSS Syntax Level 3. It reads the
//! selector list at its top level: each complex selector a run of
//! compound selectors joined by white space, `>`, `+` or `~`, none
//! empty, none beginning or ending with a combinator; each simple
//! selector a type or `*` (with a namespace's `|`), `#name`, `.name`,
//! `[...]`, `:name`, `::name`, `:name(...)`, or `&`. Inside brackets and
//! parentheses it checks nothing: what a pseudo-class's argument may be
//! differs by pseudo-class and by browser (Chromium and WebKit take
//! `:is(a]`, Firefox does not), and the end of the selector closes what
//! is open, in all three. A selector it passes may still be one a browser
//! refuses (an unknown pseudo-class, a wrong argument): the engine then
//! stops the answer at that piece, naming the selector.
//!
//! The cases below are written to `packages/vectors/selector_vectors.json`,
//! and the browser test (`packages/client/test/browser_test.js`) asks
//! each browser it runs in whether `document.querySelectorAll` throws on
//! each: a selector refused here throws in every one, and one passed
//! here, among the cases marked so, does not.

const std = @import("std");
const assert = std.debug.assert;

/// The most bytes of a selector: `protocol.selector_max`, the server's
/// and the SDK's limit, held here at the build too.
pub const selector_max = @import("framework/protocol.zig").selector_max;

pub const Reason = enum {
    empty,
    too_long,
    /// A byte below 0x20, or DEL: a selector is one line of the wire.
    control,
    /// A `)` or `]` that closes nothing.
    unbalanced,
    /// A string outside brackets and parentheses.
    string_outside,
    /// A character no selector holds there.
    character,
    /// A complex selector that begins with `>`, `+` or `~`.
    combinator_first,
    /// One that ends with one.
    combinator_last,
    /// Two of them in a row.
    combinator_twice,
    /// A list with an empty selector in it: a `,` first, last or twice.
    list_empty,
    /// `#`, `.`, `:` or `::` not followed by a name.
    name_missing,
};

/// What a reason says, in the build's refusal (`client_selector_invalid`).
pub fn words(reason: Reason) []const u8 {
    return switch (reason) {
        .empty => "it is empty",
        .too_long => "it is longer than 256 bytes",
        .control => "it holds a control character",
        .unbalanced => "a `)` or `]` closes nothing",
        .string_outside => "a string is outside `[...]` and `(...)`",
        .character => "a character no selector holds there",
        .combinator_first => "it begins with `>`, `+` or `~`",
        .combinator_last => "a `>`, `+` or `~` has nothing after it",
        .combinator_twice => "two of `>`, `+` and `~` in a row",
        .list_empty => "an empty selector in its list: a `,` first, last or twice",
        .name_missing => "a `#`, `.`, `:` or `::` with no name after it",
    };
}

comptime {
    assert(selector_max == 256);
}

pub const Refusal = struct {
    reason: Reason,
    /// The byte of the selector it is at.
    offset: u32,
};

/// Why `text` is no selector a browser takes, or null when the build
/// cannot tell.
pub fn check(text: []const u8) ?Refusal {
    if (text.len > selector_max) return .{ .reason = .too_long, .offset = selector_max };
    for (text, 0..) |byte, at| {
        if (byte < 0x20 or byte == 0x7f) return .{ .reason = .control, .offset = @intCast(at) };
    }
    var reader: Reader = .{ .text = text };
    return reader.list();
}

const Reader = struct {
    text: []const u8,
    pos: u32 = 0,

    fn refuse(reader: *const Reader, reason: Reason, at: u32) ?Refusal {
        assert(at <= reader.text.len);
        return .{ .reason = reason, .offset = at };
    }

    fn list(reader: *Reader) ?Refusal {
        const text = reader.text;
        // What the current complex selector has read so far.
        var compounds: u32 = 0;
        var combinator: ?u32 = null;
        var selectors: u32 = 0;
        // Bounded: each pass moves `pos` on by one byte at least.
        while (reader.pos < text.len) {
            const at = reader.pos;
            const byte = text[at];
            switch (byte) {
                ' ' => reader.pos += 1,
                ',' => {
                    if (combinator) |where| return reader.refuse(.combinator_last, where);
                    if (compounds == 0) return reader.refuse(.list_empty, at);
                    compounds = 0;
                    selectors += 1;
                    reader.pos += 1;
                },
                '>', '+', '~' => {
                    if (combinator != null) return reader.refuse(.combinator_twice, at);
                    if (compounds == 0) return reader.refuse(.combinator_first, at);
                    combinator = at;
                    reader.pos += 1;
                },
                else => {
                    if (reader.compound()) |refusal| return refusal;
                    assert(reader.pos > at);
                    compounds += 1;
                    combinator = null;
                },
            }
        }
        if (combinator) |where| return reader.refuse(.combinator_last, where);
        if (compounds == 0) {
            return reader.refuse(if (selectors == 0) .empty else .list_empty, reader.pos);
        }
        return null;
    }

    /// One compound selector: simple selectors with nothing between
    /// them, up to white space, a combinator, a `,` or the end.
    fn compound(reader: *Reader) ?Refusal {
        const text = reader.text;
        const start = reader.pos;
        while (reader.pos < text.len) {
            const at = reader.pos;
            switch (text[at]) {
                ' ', ',', '>', '+', '~' => break,
                '#', '.' => {
                    reader.pos += 1;
                    if (!reader.name()) return reader.refuse(.name_missing, at);
                },
                ':' => {
                    reader.pos += 1;
                    if (reader.pos < text.len and text[reader.pos] == ':') reader.pos += 1;
                    if (!reader.name()) return reader.refuse(.name_missing, at);
                    if (reader.pos < text.len and text[reader.pos] == '(') {
                        reader.block();
                    }
                },
                '[' => reader.block(),
                '*', '|', '&' => reader.pos += 1,
                '"', '\'' => return reader.refuse(.string_outside, at),
                ')', ']' => return reader.refuse(.unbalanced, at),
                else => if (!reader.name()) return reader.refuse(.character, at),
            }
        }
        assert(reader.pos > start);
        return null;
    }

    /// A name (CSS Syntax's "ident sequence") that starts an
    /// identifier, read past; false, having read nothing, when none
    /// starts at `pos`.
    fn name(reader: *Reader) bool {
        const text = reader.text;
        const start = reader.pos;
        if (!ident_starts(text[start..])) return false;
        while (reader.pos < text.len) {
            const byte = text[reader.pos];
            if (byte == '\\') {
                if (!escape_valid(text[reader.pos..])) break;
                reader.escape();
            } else if (name_byte(byte)) {
                reader.pos += 1;
            } else break;
        }
        assert(reader.pos > start);
        return true;
    }

    /// An escape at `pos` (`\` and what follows it): up to six hex
    /// digits and one white space after them, or one character.
    fn escape(reader: *Reader) void {
        const text = reader.text;
        assert(text[reader.pos] == '\\');
        reader.pos += 1;
        if (reader.pos == text.len) return;
        if (!std.ascii.isHex(text[reader.pos])) {
            reader.pos += utf8_length(text[reader.pos]);
            reader.pos = @min(reader.pos, @as(u32, @intCast(text.len)));
            return;
        }
        var digits: u32 = 0;
        while (reader.pos < text.len and digits < 6 and std.ascii.isHex(text[reader.pos])) {
            reader.pos += 1;
            digits += 1;
        }
        if (reader.pos < text.len and text[reader.pos] == ' ') reader.pos += 1;
    }

    /// A block from its `(` or `[` at `pos` to the bracket that closes
    /// it, as CSS Syntax reads one: its strings and escapes skipped,
    /// blocks inside it matched, a closer of another kind a token like
    /// any other, and the end of the selector closing what is open
    /// (every browser takes `[data-x` and `:not(a`).
    fn block(reader: *Reader) void {
        const text = reader.text;
        var closers: [selector_max]u8 = undefined;
        var depth: u32 = 0;
        while (reader.pos < text.len) {
            const byte = text[reader.pos];
            switch (byte) {
                '(', '[' => {
                    closers[depth] = if (byte == '(') ')' else ']';
                    depth += 1;
                    reader.pos += 1;
                },
                ')', ']' => {
                    reader.pos += 1;
                    if (closers[depth - 1] != byte) continue;
                    depth -= 1;
                    if (depth == 0) return;
                },
                '"', '\'' => reader.string(),
                '\\' => reader.escape(),
                else => reader.pos += 1,
            }
            assert(depth >= 1);
            assert(depth <= selector_max);
        }
    }

    /// A string from its quote at `pos` to the same quote, escapes
    /// skipped; the end of the selector ends it too, as CSS Syntax
    /// reads one.
    fn string(reader: *Reader) void {
        const text = reader.text;
        const quote = text[reader.pos];
        reader.pos += 1;
        while (reader.pos < text.len) {
            const byte = text[reader.pos];
            if (byte == quote) {
                reader.pos += 1;
                return;
            }
            reader.pos += if (byte == '\\' and reader.pos + 1 < text.len) 2 else 1;
        }
    }
};

/// A byte of a name: a letter, a digit, `-`, `_`, or one of a character
/// past ASCII.
fn name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte >= 0x80;
}

/// A byte that may begin a name: a letter, `_`, or one past ASCII.
fn name_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte >= 0x80;
}

/// CSS Syntax's "valid escape": a `\` with no line break after it (the
/// selector holds none; at the end it is U+FFFD).
fn escape_valid(text: []const u8) bool {
    return text.len >= 1 and text[0] == '\\';
}

/// CSS Syntax's "would start an ident sequence".
fn ident_starts(text: []const u8) bool {
    if (text.len == 0) return false;
    switch (text[0]) {
        '-' => {
            if (text.len < 2) return false;
            return name_start(text[1]) or text[1] == '-' or escape_valid(text[1..]);
        },
        '\\' => return escape_valid(text),
        else => return name_start(text[0]),
    }
}

/// The bytes of the UTF-8 character that begins with `byte`: one for a
/// byte that begins none.
fn utf8_length(byte: u8) u32 {
    return std.unicode.utf8ByteSequenceLength(byte) catch 1;
}

// =====================================================================
// The cases, and the vectors the browsers check them against.
// =====================================================================

const Case = struct { text: []const u8, reason: ?Reason };

/// Each case's verdict here; the browser test checks every refused one
/// throws, and every passed one does not, in each browser.
pub const cases = [_]Case{
    .{ .text = "#list", .reason = null },
    .{ .text = ".row", .reason = null },
    .{ .text = "ul > li:last-child", .reason = null },
    .{ .text = "#a.b[data-x=\"y]z\"]:not(.c)", .reason = null },
    .{ .text = "section#s ~ p + p", .reason = null },
    .{ .text = "[data-id='7'] .item", .reason = null },
    .{ .text = "li:nth-child(2n+1)", .reason = null },
    .{ .text = "a::before", .reason = null },
    .{ .text = "*", .reason = null },
    .{ .text = "*|*", .reason = null },
    .{ .text = "#\\31 23", .reason = null },
    .{ .text = "#-a", .reason = null },
    .{ .text = "#--a", .reason = null },
    .{ .text = ".caf\xc3\xa9", .reason = null },
    .{ .text = "a, b", .reason = null },
    .{ .text = "div:has(> p)", .reason = null },
    .{ .text = "[data-x", .reason = null },
    .{ .text = ":not(a", .reason = null },
    .{ .text = "[data-x=\"y]", .reason = null },
    .{ .text = "a\\", .reason = null },
    .{ .text = "a\\ b", .reason = null },
    .{ .text = "|a", .reason = null },
    .{ .text = "", .reason = .empty },
    .{ .text = "   ", .reason = .empty },
    .{ .text = "#", .reason = .name_missing },
    .{ .text = "#1a", .reason = .name_missing },
    .{ .text = "#-1", .reason = .name_missing },
    .{ .text = ".5", .reason = .name_missing },
    .{ .text = "a:", .reason = .name_missing },
    .{ .text = "a::", .reason = .name_missing },
    .{ .text = "> li", .reason = .combinator_first },
    .{ .text = "ul >", .reason = .combinator_last },
    .{ .text = "ul > > li", .reason = .combinator_twice },
    .{ .text = "ul + ~ li", .reason = .combinator_twice },
    .{ .text = "a,", .reason = .list_empty },
    .{ .text = ",a", .reason = .list_empty },
    .{ .text = "a,,b", .reason = .list_empty },
    .{ .text = "a > , b", .reason = .combinator_last },
    .{ .text = "a]", .reason = .unbalanced },
    .{ .text = "a)", .reason = .unbalanced },
    .{ .text = "\"a\"", .reason = .string_outside },
    .{ .text = "a!b", .reason = .character },
    .{ .text = "a;b", .reason = .character },
    .{ .text = "1a", .reason = .character },
    .{ .text = "-", .reason = .character },
    .{ .text = "a{}", .reason = .character },
    .{ .text = "a\tb", .reason = .control },
};

test "client_selector: the cases" {
    for (cases) |case| {
        const refusal = check(case.text);
        if (case.reason) |reason| {
            try std.testing.expect(refusal != null);
            try std.testing.expectEqual(reason, refusal.?.reason);
        } else {
            try std.testing.expectEqual(@as(?Refusal, null), refusal);
        }
    }
}

test "client_selector: past the limit" {
    const long = "a" ** (selector_max + 1);
    try std.testing.expectEqual(Reason.too_long, check(long).?.reason);
    try std.testing.expectEqual(@as(?Refusal, null), check(long[0..selector_max]));
}

/// The vectors (`packages/vectors/selector_vectors.json`): each case's
/// text and whether the build refuses it, compared with the committed
/// file on every run (`framework/vectors.zig`). The `control` case is
/// left out: the SDK and the server refuse it before any browser could
/// be asked.
const vectors_path = "packages/vectors/selector_vectors.json";

test "client_selector: the cross-language vectors are the committed ones" {
    var list = std.ArrayList(u8).init(std.testing.allocator);
    defer list.deinit();

    const w = list.writer();
    try w.writeAll("[\n");
    var first = true;
    for (cases) |case| {
        if (case.reason == .control) continue;
        if (!first) try w.writeAll(",\n");
        first = false;
        try w.writeAll("  {\"selector\": ");
        try std.json.encodeJsonString(case.text, .{}, w);
        try w.print(", \"refused\": {}}}", .{case.reason != null});
    }
    try w.writeAll("\n]\n");
    try @import("framework/vectors.zig").check(vectors_path, .text, list.items);
}
