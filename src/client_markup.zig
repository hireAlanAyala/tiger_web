//! The client's build, its first pass: which literals of a file are
//! markup, the pieces in them (signals scripts, handler attributes,
//! `{{ }}`), and the refusals of place, where the build cannot know
//! what the browser will read. Ported from the sixth experiment's
//! `build/build.js` (`findPieces`, `choiceOfLiterals`, `foreignTags`).
//!
//! A literal is markup when it holds a tag, a comment or a doctype, or
//! sits in a hole of one that does. A literal nested in a hole of
//! another begins in the state at that hole; one that is not begins in
//! text. The browser's reading of a hole's text is assumed to leave the
//! state as it found it, and every state where that fails for text the
//! markup encoder wrote is refused (the hole-position rule).
//!
//! The second pass, which reads the signals scripts and compiles every
//! piece, is `client_build.zig`'s.

const std = @import("std");
const assert = std.debug.assert;

const diagnostic = @import("build_diagnostic.zig");
const html = @import("client_html.zig");
const literals_reader = @import("client_literals.zig");

const Span = diagnostic.Span;
const Kind = diagnostic.Kind;
const Literal = literals_reader.Literal;
const none = html.none;

/// A signals script: `<script type="kissly">`, its tag in its literal.
pub const Script = struct { literal: u32, tag: u32 };

/// An `on<event>="..."` attribute, by its index in its literal's tokens.
pub const Handler = struct { literal: u32, attribute: u32 };

/// Where a `{{ }}` is: in text, in an attribute's value, or in a
/// textarea's content.
pub const Context = enum { text, attribute, textarea };

pub const Binding = struct {
    literal: u32,
    /// From its `{{` to past its `}}`, in the literal's value.
    start: u32,
    end: u32,
    context: Context,
    /// The attribute it is in (`attribute`) or the textarea (`textarea`),
    /// by index in the literal's tokens.
    target: u32,
};

/// Where the engine's script element goes: in `literal`, at `at`.
pub const Head = struct { literal: u32, at: u32 };

/// A file's pieces and what the first pass knows of each literal.
pub const Pieces = struct {
    /// One per literal: its markup when it is markup.
    tokens: []?html.Tokens,
    scripts: std.ArrayListUnmanaged(Script) = .{},
    handlers: std.ArrayListUnmanaged(Handler) = .{},
    bindings: std.ArrayListUnmanaged(Binding) = .{},
    heads: std.ArrayListUnmanaged(Head) = .{},
    /// The file writes the client's syntax: a piece, or something the
    /// build refused because it is one (a handler in a literal that
    /// holds no tag, a `{{` in a tagged template). A project none of
    /// whose files does is built as it was before the client existed:
    /// no refusal of this pass and no rewrite (`client_build.zig`).
    syntax: bool = false,
};

/// A refusal, as the pass makes it: it is added to the build's list
/// only when the project writes the client's syntax.
pub const Refusal = struct { kind: Kind, span: Span, name: []const u8 = "" };

pub const Pass = struct {
    arena: std.mem.Allocator,
    content: []const u8,
    literals: []const Literal,
    pieces: Pieces,
    refusals: std.ArrayListUnmanaged(Refusal) = .{},
    /// Said after the file's other refusals: a more particular one
    /// says more about the same place.
    deferred: std.ArrayListUnmanaged(Refusal) = .{},

    const Error = error{ Refused, OutOfMemory };

    fn refuse(pass: *Pass, kind: Kind, span: Span, name: []const u8) Error {
        try pass.refusals.append(pass.arena, .{ .kind = kind, .span = span, .name = name });
        return error.Refused;
    }

    fn defer_refusal(pass: *Pass, kind: Kind, span: Span, name: []const u8) !void {
        try pass.deferred.append(pass.arena, .{ .kind = kind, .span = span, .name = name });
    }
};

/// The file's span of `literal`'s value from `a` to `b`: from the
/// source of its first byte through the source of its last, at least
/// one byte, as a caret shows it.
pub fn span_of(literal: *const Literal, a: usize, b: usize) Span {
    const count = literal.offsets.len;
    if (count == 0) return .{ .start = literal.span.start, .end = literal.span.start + 1 };
    const first = @min(a, count - 1);
    const last = @max(first, @min(b, count) -| 1);
    const start = literal.offsets[first];
    const end = @max(start + 1, literal.offsets[last] + 1);
    return .{ .start = start, .end = end };
}

/// A hole's span in the file: `${...}`.
pub fn hole_span(hole: literals_reader.Hole) Span {
    assert(hole.expression.start >= 2);
    return .{ .start = hole.expression.start - 2, .end = hole.expression.end + 1 };
}

/// The first pass over a file's literals, which are in the order they
/// begin, so a literal's parent is read before it.
pub fn pass_run(arena: std.mem.Allocator, content: []const u8, literals: []const Literal) !Pass {
    var pass: Pass = .{
        .arena = arena,
        .content = content,
        .literals = literals,
        .pieces = .{ .tokens = try arena.alloc(?html.Tokens, literals.len) },
    };
    @memset(pass.pieces.tokens, null);
    for (literals, 0..) |*literal, index| {
        if (literal.parent) |parent| assert(parent.literal < index);
        pieces_find(&pass, @intCast(index)) catch |err| switch (err) {
            error.Refused => {},
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    try pass.refusals.appendSlice(arena, pass.deferred.items);
    pass.deferred.clearRetainingCapacity();
    return pass;
}

/// `on<letters>` then `=` then a quote, as a word, in any case: what
/// the build takes for a handler attribute in a literal's text.
pub const HandlerFound = struct { start: u32, end: u32, name_end: u32 };

pub fn handler_find(text: []const u8) ?HandlerFound {
    var at: usize = 0;
    while (at + 2 < text.len) : (at += 1) {
        if (std.ascii.toLower(text[at]) != 'o' or std.ascii.toLower(text[at + 1]) != 'n') continue;
        if (at > 0 and word_char(text[at - 1])) continue;
        var pos = at + 2;
        while (pos < text.len and std.ascii.isAlphabetic(text[pos])) pos += 1;
        if (pos == at + 2) continue;
        const name_end = pos;
        while (pos < text.len and html_space(text[pos])) pos += 1;
        if (pos == text.len or text[pos] != '=') continue;
        pos += 1;
        while (pos < text.len and html_space(text[pos])) pos += 1;
        if (pos == text.len or (text[pos] != '"' and text[pos] != '\'')) continue;
        return .{ .start = @intCast(at), .end = @intCast(pos + 1), .name_end = @intCast(name_end) };
    }
    return null;
}

fn word_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_';
}

fn html_space(char: u8) bool {
    return char == ' ' or char == '\n' or char == '\t' or char == '\r' or char == 0x0C;
}

/// `on` and lowercase letters: an event handler's attribute name.
pub fn handler_name(name: []const u8) bool {
    if (name.len < 3 or !std.mem.startsWith(u8, name, "on")) return false;
    for (name[2..]) |char| if (char < 'a' or char > 'z') return false;
    return true;
}

fn start_of(pass: *const Pass, literal: *const Literal) ?html.Start {
    const parent = literal.parent orelse return null;
    const tokens = pass.pieces.tokens[parent.literal] orelse return null;
    const place = tokens.holes[parent.hole];
    var start: html.Start = .{ .state = place.state };
    if (place.tag) |tag| {
        start.tag_name = tokens.tags[tag].name;
        start.tag_raw_name = tokens.tags[tag].raw_name;
    }
    if (place.attribute) |attribute| {
        start.attribute_name = tokens.attributes[attribute].name;
        start.attribute_raw_name = tokens.attributes[attribute].raw_name;
    }
    return start;
}

fn pieces_find(pass: *Pass, index: u32) Pass.Error!void {
    const literal = &pass.literals[index];
    if (literal.js_code) return;
    const holes = try holes_of(pass.arena, literal);
    var start: ?html.Start = null;
    if (literal.parent) |parent| {
        const parent_markup = pass.pieces.tokens[parent.literal] != null;
        if (parent_markup) {
            start = start_of(pass, literal).?;
            // A literal in a script's hole is a value's text: data,
            // never markup.
            if (start.?.state == .script) return;
        }
    }
    const tokens = try html.tokenize(pass.arena, literal.text, start, holes);
    var real = false;
    for (tokens.tags) |tag| real = real or !tag.synthetic;
    for (tokens.comments) |comment| real = real or comment.start != none;
    const markup = start != null or real;
    const text = literal.text;
    if (literal.tagged) {
        const piece = handler_find(text) != null or std.mem.indexOf(u8, text, "{{") != null;
        if (markup and piece) {
            pass.pieces.syntax = true;
            return pass.refuse(.client_tagged_template, span_of(literal, 0, text.len), "");
        }
        return;
    }
    if (!markup) {
        if (handler_find(text)) |found| {
            pass.pieces.syntax = true;
            return pass.refuse(
                .client_handler_outside_markup,
                span_of(literal, found.start, found.end),
                text[found.start..found.name_end],
            );
        }
        return;
    }
    pass.pieces.tokens[index] = tokens;
    syntax_seen(pass, literal, &tokens);
    try ends_check(pass, literal, &tokens, start);
    try holes_check(pass, index, &tokens);
    try comments_check(pass, literal, &tokens);
    try foreign_check(pass, literal, &tokens);
    try noscript_check(pass, literal, &tokens);
    try tags_check(pass, index, &tokens);
    try bindings_find(pass, index, &tokens);
}

fn holes_of(arena: std.mem.Allocator, literal: *const Literal) ![]html.Hole {
    const holes = try arena.alloc(html.Hole, literal.holes.len);
    for (literal.holes, holes) |hole, *out| out.* = .{ .start = hole.start, .end = hole.end };
    return holes;
}

/// Whether the literal writes the client's syntax: a signals script, a
/// handler attribute with a value, or a `{{` outside raw text and
/// comments.
fn syntax_seen(pass: *Pass, literal: *const Literal, tokens: *const html.Tokens) void {
    for (tokens.attributes) |attribute| {
        if (handler_name(attribute.name) and
            attribute.value_start != none) pass.pieces.syntax = true;
    }
    for (tokens.tags) |tag| {
        if (tag.closing or !std.mem.eql(u8, tag.name, "script")) continue;
        for (tokens.tag_attributes(&tag)) |attribute| {
            if (!std.mem.eql(u8, attribute.name, "type") or attribute.value_end == none) continue;
            const value = literal.text[attribute.value_start..attribute.value_end];
            const kissly = std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\n"), "kissly");
            if (kissly) pass.pieces.syntax = true;
        }
    }
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, literal.text, at, "{{")) |found| : (at = found + 2) {
        const coarse = tokens.coarse[found];
        if (coarse != .raw and coarse != .comment) pass.pieces.syntax = true;
    }
}

/// Where a literal begins and ends, when nothing around it in the
/// file shows the browser's state there.
fn ends_check(
    pass: *Pass,
    literal: *const Literal,
    tokens: *const html.Tokens,
    start: ?html.Start,
) Pass.Error!void {
    const text = literal.text;
    if (start) |begin| {
        // A nested literal ends in the state it began in: what follows
        // the hole in the outer literal was read in that state.
        const end = tokens.end.state;
        const same = begin.state == end or
            (begin.state.between_attributes() and end.between_attributes()) or
            (begin.state.between_attributes() and end == .attribute_name and
                name_ends_after(pass, literal)) or
            begin.state == .plaintext;
        if (!same) {
            return pass.refuse(
                .client_nested_literal_changes_context,
                span_of(literal, 0, text.len),
                end.describe(),
            );
        }
        return;
    }
    // A top-level literal is read from text. When what it shows says
    // otherwise (a `>` before any `<`), a handler or `{{` before that
    // `>` cannot be placed.
    const lt = std.mem.indexOfScalar(u8, text, '<');
    if (std.mem.indexOfScalar(u8, text, '>')) |gt| {
        if (lt == null or gt < lt.?) {
            const before = text[0..gt];
            if (handler_find(before)) |found| {
                try pass.defer_refusal(.client_literal_starts_in_tag, span_of(
                    literal,
                    found.start,
                    found.end,
                ), "");
            } else if (std.mem.indexOf(u8, before, "{{")) |braces| {
                try pass.defer_refusal(.client_literal_starts_in_tag, span_of(
                    literal,
                    braces,
                    braces + 2,
                ), "");
            }
        }
    }
    // A literal that ends inside a tag, a comment or an unquoted value
    // is continued by something the build cannot see. Ending inside a
    // quoted value, a textarea or raw text is safe for encoded text.
    const end = tokens.end.state;
    const safe = switch (end) {
        .data,
        .value_double_quoted,
        .value_single_quoted,
        .rcdata,
        .rawtext,
        .script,
        .plaintext,
        => true,
        else => false,
    };
    if (!safe) {
        try pass.defer_refusal(
            .client_literal_ends_in_tag,
            span_of(literal, text.len -| 1, text.len),
            end.describe(),
        );
    }
}

/// A literal between attributes that ends in an attribute's name
/// (`${c ? ` hidden` : ""}`) leaves the outer literal between attributes
/// when the outer goes on with what ends a name: space, `/` or `>`.
/// Ours, not the experiment's, whose own help wrote that form and
/// whose check refused it.
fn name_ends_after(pass: *const Pass, literal: *const Literal) bool {
    const parent = literal.parent.?;
    const outer = &pass.literals[parent.literal];
    const after = outer.holes[parent.hole].end;
    if (after == outer.text.len) return false;
    const char = outer.text[after];
    return html_space(char) or char == '/' or char == '>';
}

/// The hole-position rule: a hole is a place a visitor's text may go.
fn holes_check(pass: *Pass, index: u32, tokens: *const html.Tokens) Pass.Error!void {
    const literal = &pass.literals[index];
    for (literal.holes, tokens.holes, 0..) |hole, place, hole_index| {
        const state = place.state;
        switch (state) {
            .data, .rcdata, .rawtext, .plaintext, .script => continue,
            .value_double_quoted, .value_single_quoted => {
                const attribute = tokens.attributes[place.attribute.?];
                if (std.mem.eql(u8, tokens.tags[attribute.tag].name, "script")) {
                    return pass.refuse(.client_hole_in_script_attribute, hole_span(hole), "");
                }
                continue;
            },
            .value_unquoted, .before_attribute_value => {
                return pass.refuse(.client_hole_unquoted, hole_span(hole), "");
            },
            else => {},
        }
        if (state.between_attributes() and choice_of_literals(pass, index, @intCast(hole_index))) {
            continue;
        }
        const in_tag = state.between_attributes() or switch (state) {
            .tag_open, .end_tag_open, .tag_name, .attribute_name => true,
            else => false,
        };
        if (in_tag) return pass.refuse(.client_hole_in_tag, hole_span(hole), state.describe());
        return pass.refuse(.client_hole_in_comment, hole_span(hole), state.describe());
    }
}

/// A hole between a tag's attributes is a choice of literals when its
/// expression, with the literals in it blanked, only chooses: after its
/// `?` nothing but `:` and brackets (cond ? `a` : ``), or after its
/// last `&&` nothing (cond && ` hidden`).
fn choice_of_literals(pass: *const Pass, index: u32, hole_index: u32) bool {
    const hole = pass.literals[index].holes[hole_index];
    var inner = false;
    for (pass.literals) |literal| {
        const parent = literal.parent orelse continue;
        if (parent.literal == index and parent.hole == hole_index) inner = true;
    }
    if (!inner) return false;
    const expression = hole.expression;
    // The expression's bytes outside any literal in it.
    var question: ?u32 = null;
    var and_last: ?u32 = null;
    var at = expression.start;
    while (at < expression.end) {
        if (literal_at(pass.literals, at, expression)) |literal_end| {
            at = literal_end;
            continue;
        }
        const char = pass.content[at];
        if (char == '?' and question == null) question = at;
        if (char == '&' and at + 1 < expression.end and pass.content[at + 1] == '&') and_last = at;
        at += 1;
    }
    if (question) |q| return only_chars(pass, q + 1, expression, " \t\r\n:()");
    if (and_last) |a| return only_chars(pass, a + 2, expression, " \t\r\n()");
    return false;
}

/// The end of the literal of `literals` that begins at `at`, inside
/// `within`; null when none does.
fn literal_at(literals: []const Literal, at: u32, within: Span) ?u32 {
    for (literals) |literal| {
        if (literal.span.start == at and literal.span.end <= within.end) return literal.span.end;
    }
    return null;
}

/// Whether the expression from `from` holds, outside its literals,
/// only `allowed` bytes.
fn only_chars(pass: *const Pass, from: u32, expression: Span, allowed: []const u8) bool {
    var at = from;
    while (at < expression.end) {
        if (literal_at(pass.literals, at, expression)) |literal_end| {
            at = literal_end;
            continue;
        }
        if (std.mem.indexOfScalar(u8, allowed, pass.content[at]) == null) return false;
        at += 1;
    }
    return true;
}

fn comments_check(
    pass: *Pass,
    literal: *const Literal,
    tokens: *const html.Tokens,
) Pass.Error!void {
    for (tokens.comments) |comment| {
        // A bogus comment (<!k:...>, <?...>) has comment data too: the
        // engine finds it as it finds <!--k:...-->. Only a doctype is
        // not a comment.
        if (comment.start == none or comment.doctype) continue;
        if (marker_data(literal.text, comment.data_start)) {
            return pass.refuse(
                .client_marker_comment,
                span_of(literal, comment.start, comment.data_start + 2),
                "",
            );
        }
    }
}

fn marker_data(text: []const u8, data_start: u32) bool {
    if (data_start >= text.len) return false;
    const data = text[data_start..@min(text.len, data_start + 2)];
    return std.mem.startsWith(u8, data, "k:") or std.mem.startsWith(u8, data, "/k");
}

/// The content of an element read as markup, beginning in text, with
/// the holes in it.
fn content_tokens(
    pass: *Pass,
    literal: *const Literal,
    a: u32,
    b: u32,
) !html.Tokens {
    var holes: std.ArrayListUnmanaged(html.Hole) = .{};
    for (literal.holes) |hole| {
        if (hole.start >= a and hole.end <= b) {
            try holes.append(pass.arena, .{ .start = hole.start - a, .end = hole.end - a });
        }
    }
    return html.tokenize(pass.arena, literal.text[a..b], null, holes.items);
}

/// A handler, a script or a marker attribute among `tokens`' tags.
fn live_tag(tokens: *const html.Tokens) bool {
    for (tokens.tags) |tag| {
        if (std.mem.eql(u8, tag.name, "script")) return true;
    }
    for (tokens.attributes) |attribute| {
        if (handler_name(attribute.name)) return true;
        if (std.mem.startsWith(u8, attribute.name, "data-k")) return true;
    }
    return false;
}

fn holes_plain(tokens: *const html.Tokens) bool {
    for (tokens.holes) |place| {
        switch (place.state) {
            .data, .value_double_quoted, .value_single_quoted => {},
            else => return false,
        }
    }
    return true;
}

/// Inside `<svg>` and `<math>` the content of style, iframe, xmp,
/// textarea, title, script... is markup to the browser, where the
/// build reads raw text.
fn foreign_check(pass: *Pass, literal: *const Literal, tokens: *const html.Tokens) Pass.Error!void {
    const roots = try foreign_tags(pass.arena, tokens);
    for (tokens.tags, 0..) |tag, tag_index| {
        const root = roots[tag_index] orelse continue;
        if (tag.synthetic or tag.closing) continue;
        const content = tag.content orelse continue;
        const a = content.start;
        const b = if (content.end == none) @as(u32, @intCast(literal.text.len)) else content.end;
        const inner = try content_tokens(pass, literal, a, b);
        var marker = false;
        for (inner.comments) |comment| {
            if (comment.start == none or comment.doctype) continue;
            marker = marker or marker_data(literal.text[a..b], comment.data_start);
        }
        const braces = std.mem.indexOf(u8, literal.text[a..b], "{{") != null;
        const bad = live_tag(&inner) or marker or braces or inner.end.state != .data or
            !holes_plain(&inner);
        if (bad) {
            return pass.refuse(
                .client_raw_text_in_foreign,
                span_of(literal, tag.start, b),
                root,
            );
        }
    }
}

/// `<noscript>` is raw text in a navigated document (scripts on) and
/// markup in DOMParser, which is how the engine reads an arriving page.
fn noscript_check(
    pass: *Pass,
    literal: *const Literal,
    tokens: *const html.Tokens,
) Pass.Error!void {
    for (tokens.tags) |tag| {
        if (tag.closing or !std.mem.eql(u8, tag.name, "noscript")) continue;
        const content = tag.content orelse continue;
        const a = content.start;
        const b = if (content.end == none) @as(u32, @intCast(literal.text.len)) else content.end;
        const inner = try content_tokens(pass, literal, a, b);
        const braces = std.mem.indexOf(u8, literal.text[a..b], "{{") != null;
        if (live_tag(&inner) or braces) {
            return pass.refuse(.client_live_in_noscript, span_of(literal, a, b), "");
        }
        if (inner.end.state != .data or !holes_plain(&inner)) {
            return pass.refuse(.client_noscript_read_two_ways, span_of(literal, a, b), "");
        }
    }
}

/// The root (`svg` or `math`) of each tag opened in foreign content,
/// not in an HTML integration point. HTML's tree builder, as far as it
/// decides that: a start tag on the breakout list (or <font> with
/// color, face or size) leaves foreign content; foreignObject, desc and
/// title (svg) and mi, mo, mn, ms, mtext and annotation-xml with an
/// encoding (math) hold HTML.
fn foreign_tags(arena: std.mem.Allocator, tokens: *const html.Tokens) ![]?[]const u8 {
    const roots = try arena.alloc(?[]const u8, tokens.tags.len);
    @memset(roots, null);
    const Open = struct { name: []const u8, root: ?[]const u8, html: bool };
    var stack: std.ArrayListUnmanaged(Open) = .{};
    for (tokens.tags, 0..) |tag, index| {
        if (tag.synthetic) continue;
        if (tag.closing) {
            var at = stack.items.len;
            while (at > 0) : (at -= 1) {
                if (std.mem.eql(u8, stack.items[at - 1].name, tag.name)) {
                    stack.shrinkRetainingCapacity(at - 1);
                    break;
                }
            }
            continue;
        }
        if (root_of(stack.items) != null and breakout(tokens, &tag)) {
            while (stack.items.len > 0 and root_of(stack.items) != null) _ = stack.pop();
        }
        const root = root_of(stack.items);
        roots[index] = root;
        const svg_or_math = std.mem.eql(u8, tag.name, "svg") or std.mem.eql(u8, tag.name, "math");
        if (tag.self_closing and (root != null or svg_or_math)) continue;
        if (root == null and svg_or_math) {
            try stack.append(arena, .{ .name = tag.name, .root = tag.name, .html = false });
        } else if (root) |r| {
            try stack.append(arena, .{ .name = tag.name, .root = null, .html = integration(
                tokens,
                &tag,
                r,
            ) });
        } else if (!void_element(tag.name)) {
            try stack.append(arena, .{ .name = tag.name, .root = null, .html = false });
        }
    }
    return roots;
}

fn root_of(stack: anytype) ?[]const u8 {
    var at = stack.len;
    while (at > 0) : (at -= 1) {
        const open = stack[at - 1];
        if (open.html) return null;
        if (open.root) |root| return root;
    }
    return null;
}

fn breakout(tokens: *const html.Tokens, tag: *const html.Tag) bool {
    const names = [_][]const u8{
        "b",       "big",   "blockquote", "body",   "br",     "center", "code", "dd",
        "div",     "dl",    "dt",         "em",     "embed",  "h1",     "h2",   "h3",
        "h4",      "h5",    "h6",         "head",   "hr",     "i",      "img",  "li",
        "listing", "menu",  "meta",       "nobr",   "ol",     "p",      "pre",  "ruby",
        "s",       "small", "span",       "strong", "strike", "sub",    "sup",  "table",
        "tt",      "u",     "ul",         "var",
    };
    for (names) |name| if (std.mem.eql(u8, tag.name, name)) return true;
    if (!std.mem.eql(u8, tag.name, "font")) return false;
    for (tokens.tag_attributes(tag)) |attribute| {
        for ([_][]const u8{ "color", "face", "size" }) |name| {
            if (std.mem.eql(u8, attribute.name, name)) return true;
        }
    }
    return false;
}

fn integration(tokens: *const html.Tokens, tag: *const html.Tag, root: []const u8) bool {
    const svg = [_][]const u8{ "foreignobject", "desc", "title" };
    const math = [_][]const u8{ "mi", "mo", "mn", "ms", "mtext" };
    const names: []const []const u8 = if (std.mem.eql(u8, root, "svg")) &svg else &math;
    for (names) |name| if (std.mem.eql(u8, tag.name, name)) return true;
    if (!std.mem.eql(u8, tag.name, "annotation-xml")) return false;
    for (tokens.tag_attributes(tag)) |attribute| {
        if (std.mem.eql(u8, attribute.name, "encoding")) return true;
    }
    return false;
}

fn void_element(name: []const u8) bool {
    const names = [_][]const u8{
        "br",   "img",  "input", "meta",  "link",   "hr",    "wbr",
        "area", "base", "col",   "embed", "source", "track", "param",
    };
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

/// An attribute's value as the browser reads it: character references
/// decoded, or the raw text when it holds one the build does not know.
fn value_of(pass: *Pass, literal: *const Literal, attribute: *const html.Attribute) ![]const u8 {
    assert(attribute.value_end != none);
    const raw = literal.text[attribute.value_start..attribute.value_end];
    const offsets = literal.offsets[attribute.value_start..attribute.value_end];
    return switch (try html.decode(pass.arena, raw, offsets)) {
        .text => |decoded| decoded.text,
        .refused => raw,
    };
}

fn attribute_find(tokens: *const html.Tokens, tag: *const html.Tag, name: []const u8) ?u32 {
    var index = tag.attributes_start;
    while (index < tag.attributes_end) : (index += 1) {
        if (std.mem.eql(u8, tokens.attributes[index].name, name)) return index;
    }
    return null;
}

/// The element of id `kissly-failure`, where the framework swaps its
/// failure notice.
fn failure_element(
    pass: *Pass,
    literal: *const Literal,
    tokens: *const html.Tokens,
    tag: *const html.Tag,
) !bool {
    const id = attribute_find(tokens, tag, "id") orelse return false;
    if (tokens.attributes[id].value_end == none) return false;
    const value = try value_of(pass, literal, &tokens.attributes[id]);
    return std.mem.eql(u8, std.mem.trim(u8, value, " \t\n\r\x0C"), "kissly-failure");
}

fn tag_span(literal: *const Literal, tag: *const html.Tag) Span {
    const end = if (tag.end == none) literal.text.len else tag.end;
    return span_of(literal, tag.start, end);
}

fn tags_check(pass: *Pass, index: u32, tokens: *const html.Tokens) Pass.Error!void {
    const literal = &pass.literals[index];
    var head_found = false;
    for (tokens.tags, 0..) |*tag, tag_index| {
        if (tag.closing) continue;
        if (!head_found and !tag.synthetic and tag.end != none) {
            if (head_at(tokens, tag)) |at| {
                try pass.pieces.heads.append(pass.arena, .{ .literal = index, .at = at });
                head_found = true;
            }
        }
        for (tokens.tag_attributes(tag)) |attribute| {
            const name = attribute.name;
            const framework = std.mem.startsWith(u8, name, "data-k-") or
                std.mem.eql(
                    u8,
                    name,
                    "data-kissly",
                ) or std.mem.startsWith(u8, name, "data-kissly-");
            if (framework) {
                return pass.refuse(
                    .client_framework_attribute,
                    span_of(literal, attribute.name_start, attribute.name_end),
                    attribute.raw_name,
                );
            }
        }
        if (std.mem.eql(u8, tag.name, "script")) {
            if (try script_check(pass, index, tokens, tag, @intCast(tag_index))) continue;
        }
        try handlers_check(pass, index, tokens, tag);
    }
}

/// The engine's script element: after <head>; in a literal with no
/// <head>, after <html>; with neither, before <body> (the browser puts
/// a script there into the head it implies).
fn head_at(tokens: *const html.Tokens, tag: *const html.Tag) ?u32 {
    if (std.mem.eql(u8, tag.name, "head")) return tag.gt + 1;
    const has_head = tag_present(tokens, "head");
    if (std.mem.eql(u8, tag.name, "html") and !has_head) return tag.gt + 1;
    const body = std.mem.eql(u8, tag.name, "body");
    if (body and !has_head and !tag_present(tokens, "html")) return tag.start;
    return null;
}

fn tag_present(tokens: *const html.Tokens, name: []const u8) bool {
    for (tokens.tags) |tag| {
        const open = !tag.closing and !tag.synthetic and tag.end != none;
        if (open and std.mem.eql(u8, tag.name, name)) return true;
    }
    return false;
}

/// A `<script>`: a signals script (true: its tag is the script's), or
/// a script the page's policy refuses.
fn script_check(
    pass: *Pass,
    index: u32,
    tokens: *const html.Tokens,
    tag: *const html.Tag,
    tag_index: u32,
) Pass.Error!bool {
    const literal = &pass.literals[index];
    const type_index = attribute_find(tokens, tag, "type");
    var type_value: ?[]const u8 = null;
    if (type_index) |at| {
        const attribute = &tokens.attributes[at];
        if (attribute.value_end != none) {
            const raw = literal.text[attribute.value_start..attribute.value_end];
            if (std.mem.indexOfScalar(u8, raw, '&') != null) {
                return pass.refuse(
                    .client_script_type_encoded,
                    span_of(literal, attribute.value_start, attribute.value_end),
                    "",
                );
            }
            const value = std.mem.trim(u8, try value_of(pass, literal, attribute), " \t\n\r\x0C");
            type_value = try std.ascii.allocLowerString(pass.arena, value);
        }
    }
    const source = attribute_find(tokens, tag, "src");
    if (type_value) |value| {
        if (std.mem.eql(u8, value, "kissly-answer")) {
            return pass.refuse(.client_answer_script, tag_span(literal, tag), "");
        }
    }
    if (source) |at| {
        const attribute = &tokens.attributes[at];
        if (attribute.value_end != none) {
            const value = try value_of(pass, literal, attribute);
            const trimmed = std.mem.trimLeft(u8, value, " \t\n\r\x0C");
            if (std.mem.startsWith(u8, trimmed, "/kissly-")) {
                return pass.refuse(.client_engine_script, tag_span(literal, tag), "");
            }
        }
    }
    if (type_value != null and std.mem.eql(u8, type_value.?, "kissly")) {
        const closed = tag.end != none and tag.content != null and tag.content.?.end != none;
        if (!closed) {
            return pass.refuse(.client_script_not_closed, tag_span(literal, tag), "");
        }
        try pass.pieces.scripts.append(pass.arena, .{ .literal = index, .tag = tag_index });
        return true;
    }
    const plain = type_value == null or std.mem.eql(u8, type_value.?, "module") or
        std.mem.eql(u8, type_value.?, "text/javascript");
    if (source == null and tag.end != none and plain) {
        const content = tag.content.?;
        const end = if (content.end == none) literal.text.len else content.end;
        if (sig_found(literal.text[content.start..end])) {
            return pass.refuse(.client_sig_in_plain_script, tag_span(literal, tag), "");
        }
        return pass.refuse(.client_inline_script, tag_span(literal, tag), "");
    }
    return false;
}

/// `sig` and a name, at the start or after space, `;`, `{` or `}`.
fn sig_found(text: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "sig")) |found| : (at = found + 3) {
        const before_ok = found == 0 or switch (text[found - 1]) {
            ' ', '\t', '\n', '\r', 0x0C, ';', '{', '}' => true,
            else => false,
        };
        if (!before_ok) continue;
        var pos = found + 3;
        if (pos == text.len or !html_space(text[pos])) continue;
        while (pos < text.len and html_space(text[pos])) pos += 1;
        if (pos < text.len and (std.ascii.isAlphabetic(text[pos]) or text[pos] == '_' or
            text[pos] == '$')) return true;
    }
    return false;
}

fn hole_in(literal: *const Literal, a: u32, b: u32) ?literals_reader.Hole {
    for (literal.holes) |hole| {
        if (hole.start < b and hole.end > a) return hole;
    }
    return null;
}

fn handlers_check(
    pass: *Pass,
    index: u32,
    tokens: *const html.Tokens,
    tag: *const html.Tag,
) Pass.Error!void {
    const literal = &pass.literals[index];
    const length: u32 = @intCast(literal.text.len);
    var attribute_index = tag.attributes_start;
    while (attribute_index < tag.attributes_end) : (attribute_index += 1) {
        const attribute = &tokens.attributes[attribute_index];
        if (!handler_name(attribute.name) or attribute.value_start == none) continue;
        const name_span = span_of(literal, attribute.name_start, attribute.name_end);
        if (try failure_element(pass, literal, tokens, tag)) {
            return pass.refuse(.client_failure_element, name_span, "");
        }
        var count: u32 = 0;
        for (tokens.tag_attributes(tag)) |other| {
            if (std.mem.eql(u8, other.name, attribute.name)) count += 1;
        }
        if (count > 1) return pass.refuse(.client_attribute_duplicate, name_span, attribute.name);
        if (attribute.quote == .unquoted) {
            const end = if (attribute.value_end == none) length else attribute.value_end;
            return pass.refuse(
                .client_handler_unquoted,
                span_of(literal, attribute.name_start, end),
                attribute.name,
            );
        }
        if (attribute.value_end == none) {
            if (hole_in(literal, attribute.value_start, length)) |hole| {
                return pass.refuse(.client_hole_in_handler, hole_span(hole), attribute.name);
            }
            return pass.refuse(
                .client_handler_not_closed,
                span_of(literal, attribute.name_start, length),
                attribute.name,
            );
        }
        if (hole_in(literal, attribute.value_start, attribute.value_end)) |hole| {
            return pass.refuse(.client_hole_in_handler, hole_span(hole), attribute.name);
        }
        try pass.pieces.handlers.append(pass.arena, .{
            .literal = index,
            .attribute = attribute_index,
        });
    }
}

fn bindings_find(pass: *Pass, index: u32, tokens: *const html.Tokens) Pass.Error!void {
    const literal = &pass.literals[index];
    const text = literal.text;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "{{")) |found| {
        const coarse = tokens.coarse[found];
        if (coarse == .raw or coarse == .comment or in_handler(pass, index, tokens, found)) {
            at = found + 2;
            continue;
        }
        const close = std.mem.indexOfPos(u8, text, found + 2, "}}");
        const until: u32 = @intCast(close orelse text.len);
        if (hole_in(literal, @intCast(found), until)) |hole| {
            return pass.refuse(.client_hole_in_binding, hole_span(hole), "");
        }
        const end = (close orelse
            return pass.refuse(
                .client_binding_not_closed,
                span_of(literal, found, found + 2),
                "",
            )) + 2;
        const binding = try binding_place(pass, index, tokens, @intCast(found), @intCast(end));
        try pass.pieces.bindings.append(pass.arena, binding);
        at = end;
    }
}

fn in_handler(pass: *const Pass, index: u32, tokens: *const html.Tokens, at: usize) bool {
    for (pass.pieces.handlers.items) |handler| {
        if (handler.literal != index) continue;
        const attribute = tokens.attributes[handler.attribute];
        if (at >= attribute.value_start and at < attribute.value_end) return true;
    }
    return false;
}

/// Where a `{{ }}` is, and the refusals of its place.
fn binding_place(
    pass: *Pass,
    index: u32,
    tokens: *const html.Tokens,
    start: u32,
    end: u32,
) Pass.Error!Binding {
    const literal = &pass.literals[index];
    const whole = span_of(literal, start, end);
    switch (tokens.coarse[start]) {
        .tag => return pass.refuse(.client_binding_in_tag, whole, ""),
        .value => return binding_in_value(pass, index, tokens, start, end),
        .rcdata => return binding_in_textarea(pass, index, tokens, start, end),
        .text => {},
        .raw, .comment => unreachable,
    }
    for (tokens.coarse[start..end], start..) |coarse, at| {
        if (coarse != .text) {
            return pass.refuse(.client_binding_breaks_markup, span_of(literal, at, at + 1), "");
        }
    }
    return .{ .literal = index, .start = start, .end = end, .context = .text, .target = 0 };
}

fn binding_in_value(
    pass: *Pass,
    index: u32,
    tokens: *const html.Tokens,
    start: u32,
    end: u32,
) Pass.Error!Binding {
    const literal = &pass.literals[index];
    const whole = span_of(literal, start, end);
    const attribute_index = value_attribute(tokens, start) orelse
        return pass.refuse(.client_hole_beside_binding, whole, "");
    const attribute = &tokens.attributes[attribute_index];
    if (attribute.synthetic) return pass.refuse(.client_hole_beside_binding, whole, "");
    if (attribute.quote == .unquoted) {
        return pass.refuse(.client_binding_unquoted, whole, attribute.raw_name);
    }
    if (attribute.value_end != none and end > attribute.value_end) {
        const quote_span = span_of(literal, attribute.value_end, attribute.value_end + 1);
        return pass.refuse(.client_binding_quote_ends, quote_span, attribute.name);
    }
    if (attribute.value_end == none) {
        const open = span_of(literal, attribute.name_start, literal.text.len);
        return pass.refuse(.client_binding_attribute_not_closed, open, attribute.name);
    }
    if (hole_in(literal, attribute.value_start, attribute.value_end)) |hole| {
        return pass.refuse(.client_hole_beside_binding, hole_span(hole), "");
    }
    const tag = &tokens.tags[attribute.tag];
    var count: u32 = 0;
    for (tokens.tag_attributes(tag)) |other| {
        if (std.mem.eql(u8, other.name, attribute.name)) count += 1;
    }
    if (count > 1) {
        const name_span = span_of(literal, attribute.name_start, attribute.name_end);
        return pass.refuse(.client_attribute_duplicate, name_span, attribute.name);
    }
    if (try failure_element(pass, literal, tokens, tag)) {
        return pass.refuse(.client_failure_element, whole, "");
    }
    return .{
        .literal = index,
        .start = start,
        .end = end,
        .context = .attribute,
        .target = attribute_index,
    };
}

fn value_attribute(tokens: *const html.Tokens, at: u32) ?u32 {
    for (tokens.attributes, 0..) |attribute, index| {
        if (attribute.value_start == none or at < attribute.value_start) continue;
        if (attribute.value_end == none or at < attribute.value_end) return @intCast(index);
    }
    return null;
}

fn binding_in_textarea(
    pass: *Pass,
    index: u32,
    tokens: *const html.Tokens,
    start: u32,
    end: u32,
) Pass.Error!Binding {
    const literal = &pass.literals[index];
    const whole = span_of(literal, start, end);
    const tag_index = content_tag(tokens, start) orelse
        return pass.refuse(.client_hole_beside_binding, whole, "");
    const tag = &tokens.tags[tag_index];
    if (std.mem.eql(u8, tag.name, "title")) return pass.refuse(.client_binding_in_title, whole, "");
    const content = tag.content.?;
    if (content.end == none) {
        const open = span_of(literal, tag.start, literal.text.len);
        return pass.refuse(.client_binding_attribute_not_closed, open, tag.name);
    }
    if (hole_in(literal, content.start, content.end)) |hole| {
        return pass.refuse(.client_hole_beside_binding, hole_span(hole), "");
    }
    if (try failure_element(pass, literal, tokens, tag)) {
        return pass.refuse(.client_failure_element, whole, "");
    }
    return .{
        .literal = index,
        .start = start,
        .end = end,
        .context = .textarea,
        .target = tag_index,
    };
}

fn content_tag(tokens: *const html.Tokens, at: u32) ?u32 {
    for (tokens.tags, 0..) |tag, index| {
        const content = tag.content orelse continue;
        if (at < content.start) continue;
        if (content.end == none or at < content.end) return @intCast(index);
    }
    return null;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

fn test_pass(arena: std.mem.Allocator, content: []const u8) !Pass {
    const read = try literals_reader.read(arena, content, "//");
    assert(read.failure == null);
    return pass_run(arena, content, read.items);
}

test "client_markup: the pieces of a page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const pass = try test_pass(arena.allocator(),
        \\const page = `<html><head></head><body>
        \\<script type="kissly">sig n = 1;</script>
        \\<button onclick="n++">{{n}}</button><input value="{{n}}">
        \\<textarea>{{n}}</textarea></body></html>`;
    );
    try testing.expectEqual(@as(usize, 0), pass.refusals.items.len);
    try testing.expect(pass.pieces.syntax);
    try testing.expectEqual(@as(usize, 1), pass.pieces.scripts.items.len);
    try testing.expectEqual(@as(usize, 1), pass.pieces.handlers.items.len);
    try testing.expectEqual(@as(usize, 3), pass.pieces.bindings.items.len);
    try testing.expectEqual(Context.text, pass.pieces.bindings.items[0].context);
    try testing.expectEqual(Context.attribute, pass.pieces.bindings.items[1].context);
    try testing.expectEqual(Context.textarea, pass.pieces.bindings.items[2].context);
    try testing.expectEqual(@as(usize, 1), pass.pieces.heads.items.len);
}

test "client_markup: a page with none of the pieces writes no syntax" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const pass = try test_pass(arena.allocator(),
        \\const page = `<div data-on-click="@post('/x')">${esc(name)}</div><script>go()</script>`;
    );
    try testing.expect(!pass.pieces.syntax);
    // Refused, and dropped by the build for a project without the syntax.
    try testing.expectEqual(Kind.client_inline_script, pass.refusals.items[0].kind);
}

test "client_markup: a handler in a literal with no tag, and holes out of place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const outside = try test_pass(arena.allocator(), "const a = ' onclick=\"go()\"';");
    try testing.expectEqual(Kind.client_handler_outside_markup, outside.refusals.items[0].kind);
    try testing.expectEqualStrings("onclick", outside.refusals.items[0].name);

    const unquoted = try test_pass(arena.allocator(), "const a = `<p title=${t}>x</p>`;");
    try testing.expectEqual(Kind.client_hole_unquoted, unquoted.refusals.items[0].kind);

    const in_tag = try test_pass(arena.allocator(), "const a = `<p ${t}>x</p>`;");
    try testing.expectEqual(Kind.client_hole_in_tag, in_tag.refusals.items[0].kind);

    const chosen = try test_pass(arena.allocator(), "const a = `<p ${c ? ` hidden` : ``}>x</p>`;");
    try testing.expectEqual(@as(usize, 0), chosen.refusals.items.len);
}
