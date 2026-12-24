//! Where CSS names a file: every place of a stylesheet, a `<style>`
//! element's text or a `style` attribute's value that a browser reads as
//! a URL to fetch, found by CSS's own tokenizer (`css_tokenizer.zig`),
//! and every other place that names the project's `/assets/` and that
//! the build therefore cannot rewrite. Pure; `client_assets.zig` decides
//! what each reference is of.
//!
//! A reference is:
//!
//! - a `<url>`: a URL token, `url(x)`, or the string that is the first
//!   argument of `url("x")` or `src("x")`;
//! - the string after `@import`;
//! - a string directly in `image-set(...)` (or `-webkit-image-set`),
//!   where a string is a URL. A string in a function inside it, as in
//!   `type("image/avif")`, is not.
//!
//! Not a reference: the prelude of `@namespace`, whose URL names a
//! vocabulary and is never fetched.
//!
//! The names are compared as CSS compares them: without regard to case,
//! and after escapes are decoded, so `\75rl(x)` and `URL(x)` are `url(x)`.
//!
//! Left (`Left`): a place that is no reference and still names
//! `/assets/`: a string anywhere else (`content: "/assets/x.png"`), a
//! URL the tokenizer refuses (`url(/assets/a b.png)`), the bare tokens
//! `/assets/` outside any `url()`. A browser fetches none of these, and
//! a script that reads one back gets a path the server does not serve.

const std = @import("std");
const assert = std.debug.assert;
const css = @import("css_tokenizer.zig");

pub const Reference = struct {
    /// The token that holds the URL, in the text: `url(x)` whole, or a
    /// string with its quotes.
    start: u32,
    end: u32,
    /// The URL as CSS reads it, escapes decoded.
    value: []const u8,
    /// Where the URL is in the text when it is written there as it is
    /// read, byte for byte: `text[value_start..][0..value.len]`. Null
    /// when it is written with an escape, or the text ends inside it.
    value_start: ?u32,
};

pub const Left = struct { start: u32, end: u32 };

pub const Read = struct {
    references: []const Reference,
    left: []const Left,
    /// The comments: what is between the tokens. A comment may name
    /// anything.
    comments: []const Left,
};

/// The prefix of the project's files, as a path is compared here:
/// without regard to case, since the build says so before a browser
/// asks for a path the server holds under another case.
const assets_word = "assets";

/// Whether `value` names the project's `/assets/` at its root, in any
/// case: at its start, or after a byte that no path goes on through (a
/// quote, a space, a bracket, a comma). `cdn.example/assets/x` and
/// `../assets/x` do not: there `/assets/` is inside another path.
pub fn names_assets(value: []const u8) ?usize {
    return names_assets_from(value, 0);
}

/// The first such place at or after `from`.
pub fn names_assets_from(value: []const u8, from: usize) ?usize {
    const needle = "/" ++ assets_word ++ "/";
    var at: usize = from;
    while (std.ascii.indexOfIgnoreCasePos(value, at, needle)) |found| : (at = found + 1) {
        if (found == 0) return found;
        const before = value[found - 1];
        const path_goes_on = std.ascii.isAlphanumeric(before) or before >= 0x80 or
            std.mem.indexOfScalar(u8, "._~%-/:@", before) != null;
        if (!path_goes_on) return found;
    }
    return null;
}

const Frame = enum {
    /// A block or a function whose strings are not URLs.
    other,
    /// `url(` or `src(`: its first argument, a string, is a URL.
    url_function,
    /// `image-set(`: every string directly in it is a URL.
    image_set,
};

pub fn read(arena: std.mem.Allocator, text: []const u8) !Read {
    const tokens = try css.tokenize(arena, text);
    var references: std.ArrayListUnmanaged(Reference) = .{};
    var left: std.ArrayListUnmanaged(Left) = .{};
    var frames: std.ArrayListUnmanaged(Frame) = .{};
    // After `@import`, up to its string or URL; in `@namespace`'s
    // prelude, up to its `;`.
    var import_open = false;
    var namespace_open = false;
    // In a `url(` or `src(` function, before its first argument.
    var argument_first = false;

    var comments: std.ArrayListUnmanaged(Left) = .{};
    var token_end: u32 = 0;
    for (tokens.tokens) |token| {
        assert(token.start >= token_end);
        if (token.start > token_end) {
            try comments.append(arena, .{ .start = token_end, .end = token.start });
        }
        token_end = token.end;
    }
    if (text.len > token_end) {
        try comments.append(arena, .{ .start = token_end, .end = @intCast(text.len) });
    }

    for (tokens.tokens, 0..) |token, index| {
        const frame: Frame = if (frames.items.len > 0) frames.getLast() else .other;
        switch (token.kind) {
            .whitespace => continue,
            .at_keyword => {
                const name = tokens.value(token);
                import_open = std.ascii.eqlIgnoreCase(name, "import");
                namespace_open = std.ascii.eqlIgnoreCase(name, "namespace");
                continue;
            },
            .semicolon, .curly_open, .curly_close => namespace_open = false,
            else => {},
        }
        const was_import = import_open;
        const was_first = argument_first;
        import_open = false;
        argument_first = false;

        switch (token.kind) {
            .url => {
                if (namespace_open) continue;
                try references.append(arena, reference_of(&tokens, token));
            },
            .bad_url => {
                const raw = tokens.raw(token);
                if (std.ascii.indexOfIgnoreCase(raw, "/" ++ assets_word ++ "/") != null) {
                    try left.append(arena, .{ .start = token.start, .end = token.end });
                }
            },
            .string => {
                const is_reference = !namespace_open and (was_import or
                    (frame == .url_function and was_first) or frame == .image_set);
                if (is_reference) {
                    try references.append(arena, reference_of(&tokens, token));
                } else if (names_assets(tokens.value(token)) != null) {
                    try left.append(arena, .{ .start = token.start, .end = token.end });
                }
            },
            .function => {
                const name = tokens.value(token);
                const url_function = std.ascii.eqlIgnoreCase(name, "url") or
                    std.ascii.eqlIgnoreCase(name, "src");
                const image_set = std.ascii.eqlIgnoreCase(name, "image-set") or
                    std.ascii.eqlIgnoreCase(name, "-webkit-image-set");
                try frames.append(
                    arena,
                    if (url_function) .url_function else if (image_set) .image_set else .other,
                );
                argument_first = url_function;
            },
            .paren_open, .square_open, .curly_open => try frames.append(arena, .other),
            .paren_close, .square_close, .curly_close => _ = frames.pop(),
            .delim => {
                // `/assets/` as bare tokens: a delim, the ident, a delim,
                // with nothing between them.
                if (bare_at(&tokens, index)) |end| {
                    try left.append(arena, .{ .start = token.start, .end = end });
                }
            },
            else => {},
        }
    }
    return .{
        .references = references.items,
        .left = left.items,
        .comments = comments.items,
    };
}

fn reference_of(tokens: *const css.Tokens, token: css.Token) Reference {
    assert(token.kind == .url or token.kind == .string);
    const value = tokens.value(token);
    const raw = tokens.raw(token);
    // Written as it is read: no escape anywhere in the token, and the
    // text does not end inside it. Then the value is in the token once,
    // whole: after the quote, or after `url(` and its white space.
    var value_start: ?u32 = null;
    if (std.mem.indexOfScalar(u8, raw, '\\') == null and !token.eof) {
        const inner: usize = switch (token.kind) {
            .string => 1,
            .url => inner: {
                var at: usize = "url(".len;
                while (at < raw.len and std.mem.indexOfScalar(u8, " \t\n\r\x0c", raw[at]) != null) {
                    at += 1;
                }
                break :inner at;
            },
            else => unreachable,
        };
        // NUL is the one byte read as another without an escape.
        if (std.mem.indexOfScalar(u8, raw, 0) == null) {
            assert(std.mem.eql(u8, raw[inner..][0..value.len], value));
            value_start = token.start + @as(u32, @intCast(inner));
        }
    }
    return .{
        .start = token.start,
        .end = token.end,
        .value = value,
        .value_start = value_start,
    };
}

/// The end of `/assets/` written as bare tokens from the delim at
/// `index`: null when the tokens there are not that.
fn bare_at(tokens: *const css.Tokens, index: usize) ?u32 {
    const list = tokens.tokens;
    if (index + 2 >= list.len) return null;
    const slash = list[index];
    const word = list[index + 1];
    const close = list[index + 2];
    if (!std.mem.eql(u8, tokens.raw(slash), "/")) return null;
    if (word.kind != .ident or word.start != slash.end) return null;
    // An ident takes what follows it: `assets` alone, then the delim.
    if (!std.ascii.eqlIgnoreCase(tokens.value(word), assets_word)) return null;
    if (close.kind != .delim or close.start != word.end) return null;
    if (!std.mem.eql(u8, tokens.raw(close), "/")) return null;
    // `x/assets/`: inside another path.
    if (index > 0) {
        const before = list[index - 1];
        const adjoins = before.end == slash.start and
            (before.kind == .ident or before.kind == .dimension or before.kind == .number or
                before.kind == .delim);
        if (adjoins) return null;
    }
    return close.end;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

const Expected = struct { token: []const u8, value: []const u8, plain: bool = true };

fn expect_read(text: []const u8, references: []const Expected, left: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    errdefer std.debug.print("css: {s}\n", .{text});
    const found = try read(arena_state.allocator(), text);
    try testing.expectEqual(references.len, found.references.len);
    for (references, found.references) |expected, reference| {
        try testing.expectEqualStrings(expected.token, text[reference.start..reference.end]);
        try testing.expectEqualStrings(expected.value, reference.value);
        try testing.expectEqual(expected.plain, reference.value_start != null);
        if (reference.value_start) |start| {
            try testing.expectEqualStrings(expected.value, text[start..][0..expected.value.len]);
        }
    }
    try testing.expectEqual(left.len, found.left.len);
    for (left, found.left) |expected, place| {
        try testing.expectEqualStrings(expected, text[place.start..place.end]);
    }
}

test "client_assets_css: every place CSS names a file" {
    // A URL token, with and without white space; the function forms.
    try expect_read("a{b:url(x.png)}", &.{.{ .token = "url(x.png)", .value = "x.png" }}, &.{});
    try expect_read("a{b:url(  x.png\n)}", &.{
        .{ .token = "url(  x.png\n)", .value = "x.png" },
    }, &.{});
    try expect_read("a{b:url( \"x.png\" )}", &.{.{ .token = "\"x.png\"", .value = "x.png" }}, &.{});
    try expect_read("a{b:URL('x.png')}", &.{.{ .token = "'x.png'", .value = "x.png" }}, &.{});
    try expect_read("@font-face{src:src(\"f.woff2\")}", &.{
        .{ .token = "\"f.woff2\"", .value = "f.woff2" },
    }, &.{});
    // `@import`: a string or a URL, with or without a space before it.
    try expect_read("@import \"a.css\";", &.{.{ .token = "\"a.css\"", .value = "a.css" }}, &.{});
    try expect_read("@import\"a.css\";", &.{.{ .token = "\"a.css\"", .value = "a.css" }}, &.{});
    try expect_read("@IMPORT/**/'a.css' screen;", &.{
        .{ .token = "'a.css'", .value = "a.css" },
    }, &.{});
    try expect_read("@import url(a.css);", &.{.{ .token = "url(a.css)", .value = "a.css" }}, &.{});
    // `image-set`: each string in it, and each URL; not a string in a
    // function inside it.
    try expect_read(
        "a{b:image-set(\"x.png\" 1x, 'y.avif' type(\"image/avif\") 2x, url(z.png) 3x)}",
        &.{
            .{ .token = "\"x.png\"", .value = "x.png" },
            .{ .token = "'y.avif'", .value = "y.avif" },
            .{ .token = "url(z.png)", .value = "z.png" },
        },
        &.{},
    );
    try expect_read("a{b:-webkit-image-set(\"x.png\" 1x)}", &.{
        .{ .token = "\"x.png\"", .value = "x.png" },
    }, &.{});
}

test "client_assets_css: names and paths are read as CSS reads them" {
    // Escapes: in the function's name, and in the path. A path written
    // with one is not in the text as it is read.
    try expect_read("a{b:\\75rl(x.png)}", &.{
        .{ .token = "\\75rl(x.png)", .value = "x.png", .plain = false },
    }, &.{});
    try expect_read("a{b:url(\\2e\\2e/img/x.svg)}", &.{
        .{ .token = "url(\\2e\\2e/img/x.svg)", .value = "../img/x.svg", .plain = false },
    }, &.{});
    try expect_read("a{b:url(\"\\2f assets/x.png\")}", &.{
        .{ .token = "\"\\2f assets/x.png\"", .value = "/assets/x.png", .plain = false },
    }, &.{});
    try expect_read("@\\69mport 'a.css';", &.{.{ .token = "'a.css'", .value = "a.css" }}, &.{});
    // The text ends in the URL: it is read, and not in place.
    try expect_read("a{b:url(x.png", &.{
        .{ .token = "url(x.png", .value = "x.png", .plain = false },
    }, &.{});
}

test "client_assets_css: what is no reference" {
    // A comment, a string elsewhere, a second argument, an ident.
    try expect_read("/* url(x.png) @import 'a.css' */", &.{}, &.{});
    try expect_read("a{content:\"url(x.png)\"}", &.{}, &.{});
    try expect_read("a{b:my-url(x.png)}", &.{}, &.{});
    try expect_read("a{b:src(local, \"x.png\")}", &.{}, &.{});
    try expect_read("a::after{content:'a.css'}@import", &.{}, &.{});
    // `@namespace`'s URL names a vocabulary.
    try expect_read("@namespace url(http://www.w3.org/1999/xhtml);", &.{}, &.{});
    try expect_read("@namespace svg \"http://www.w3.org/2000/svg\";a{b:url(x)}", &.{
        .{ .token = "url(x)", .value = "x" },
    }, &.{});
    // A string after `@import` is the import's, not the next rule's.
    try expect_read("@import 'a.css';a{content:'b.css'}", &.{
        .{ .token = "'a.css'", .value = "a.css" },
    }, &.{});
}

test "client_assets_css: what names /assets/ and is no reference is left, and said" {
    try expect_read("a{content:\"/assets/x.png\"}", &.{}, &.{"\"/assets/x.png\""});
    try expect_read("a{content:'see /ASSETS/x.png'}", &.{}, &.{"'see /ASSETS/x.png'"});
    try expect_read("a{content:'\\2f assets/x.png'}", &.{}, &.{"'\\2f assets/x.png'"});
    try expect_read("a{--image:/assets/x.png}", &.{}, &.{"/assets/"});
    try expect_read("a{--image: /Assets/x.png}", &.{}, &.{"/Assets/"});
    // A URL the tokenizer refuses: a space in it, a quote, a `(`.
    try expect_read("a{b:url(/assets/a b.png)}", &.{}, &.{"url(/assets/a b.png)"});
    try expect_read("a{b:url(/assets/a'b.png)}", &.{}, &.{"url(/assets/a'b.png)"});
    // Inside another path, it is that path's.
    try expect_read("a{content:'https://cdn.example/assets/x.png'}", &.{}, &.{});
    try expect_read("a{--image:img/assets/x.png}", &.{}, &.{});
    try expect_read("a{b:url(x b.png)}", &.{}, &.{});

    try testing.expectEqual(@as(?usize, 0), names_assets("/assets/a.png"));
    try testing.expectEqual(@as(?usize, 0), names_assets("/ASSETS/"));
    try testing.expectEqual(@as(?usize, 6), names_assets("load('/assets/a.png')"));
    try testing.expectEqual(@as(?usize, 5), names_assets("a 1x,/assets/b.png 2x"));
    try testing.expectEqual(@as(?usize, 12), names_assets("x/assets/y, /assets/z"));
    try testing.expectEqual(@as(?usize, null), names_assets("https://cdn.example/assets/x"));
    try testing.expectEqual(@as(?usize, null), names_assets("../assets/x"));
    try testing.expectEqual(@as(?usize, null), names_assets("//assets/x"));
    try testing.expectEqual(@as(?usize, null), names_assets("/assets"));
    try testing.expectEqual(@as(?usize, null), names_assets(""));
}
