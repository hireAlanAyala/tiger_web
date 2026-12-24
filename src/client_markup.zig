//! The client's build, its first pass: which literals of a file are
//! markup, the pieces in them (signals scripts, handler attributes,
//! `{{ }}`), and the refusals of place, where the build cannot know
//! what the browser will read. Ported from the sixth experiment's
//! `build/build.js` (`findPieces`, `choiceOfLiterals`).
//!
//! The invariant (2026-12-23). The markup is read by HTML's tokenizer
//! (`client_html.zig`), a function of the bytes, and the standard lets
//! a browser's tree builder change that reading in exactly two ways:
//! an element's content is raw text or it is markup, and `<![CDATA[`
//! opens a section or it does not. The build models no tree to guess
//! which: every raw text element's content must read safely both ways
//! wherever it stands (`raw_contents_check`), `<plaintext>` and every
//! `<!...>` or `<?...>` that is neither a comment nor the doctype are
//! refused (`comments_check`), so a visitor's text is where the build
//! read it under every reading a browser may take.
//!
//! Every state of the standard's tokenizer, and which of three things
//! holds for it:
//!
//! - Followed, a function of the bytes alone: data; tag open, end tag
//!   open, tag name; the attribute name and value states and
//!   self-closing start tag; markup declaration open; the comment
//!   states; bogus comment; the DOCTYPE states (read as one: each ends
//!   at the first `>`); the character reference states, which change
//!   no state (a reference is text in text and in a value).
//! - Entered or not as the tree builder says, so read both ways
//!   (`raw_contents_check`): RCDATA (`<title>`, `<textarea>`), RAWTEXT
//!   (`<style>`, `<xmp>`, `<iframe>`, `<noembed>`, `<noframes>`,
//!   `<noscript>`) and script data, each with its less-than sign and
//!   end tag states. Inside svg or math, in a select, or without
//!   scripting, a browser reads the same bytes in data.
//! - Never entered, because what begins them is refused:
//!   the script data escaped and double escaped states (all of them
//!   begin with `<!--` in script data: `client_script_comment_open`,
//!   for every script element a browser is sent. A signals script is
//!   not sent: the build takes it out and writes in its place a script
//!   whose text is `[`, `,`, `]` and what the SDK's `value` wrote,
//!   which holds no `<`); PLAINTEXT (`<plaintext>`:
//!   `client_plaintext`); the CDATA section states (`<![CDATA[`, as
//!   every `<!` that opens neither a comment nor the doctype:
//!   `client_markup_declaration`, which also refuses `<?`, a bogus
//!   comment to every reader but one that knows XML).
//!
//! There is no fourth kind: a state added to this file is added to
//! this list.
//!
//! A literal is markup when it holds a tag, a comment or a doctype, or
//! sits in a hole of one that does. A literal nested in a hole of
//! another begins in the reading state at that hole (`html.Start`: the
//! tokenizer's state, the raw text element open, the tag and attribute
//! open) and must end in the same one, in the tag and the attribute it
//! began in, as the outer literal goes on after the hole as if nothing
//! had changed (`ends_check`). A literal in a hole whose state the
//! tokenizer cannot resume (`html.State.startable`) is not read: that
//! hole is refused. The browser's reading of a hole's text is assumed
//! to leave the state as it found it, and every state where that fails
//! for text the markup encoder wrote is refused (the hole-position
//! rule).
//!
//! Every top-level literal (one in no hole of a markup literal) is read
//! from text, outside raw text. The build cannot see what is glued
//! before it (with `+`, by a function, in another file), so that holds
//! because every literal that could leave the reading anywhere else is
//! refused at its end: one that ends in a tag, a comment or right after
//! `<` (`client_literal_ends_in_tag`), and one that ends in a quoted
//! value or inside a raw text, RCDATA or script element
//! (`client_literal_ends_open`). What it shows of a tag glued on before
//! it (a `>` before any `<`) is refused where a piece or a hole stands
//! before that `>` (`client_literal_starts_in_tag`).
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
    /// One per literal: not read, because it is in a hole the build
    /// refuses as a place (a state the tokenizer cannot begin in, or a
    /// script's code), or in a literal that is not read. Such a literal
    /// is neither markup nor the client's syntax.
    unread: []bool,
    scripts: std.ArrayListUnmanaged(Script) = .{},
    handlers: std.ArrayListUnmanaged(Handler) = .{},
    bindings: std.ArrayListUnmanaged(Binding) = .{},
    heads: std.ArrayListUnmanaged(Head) = .{},
    /// Each inline script a browser would run (`<script>go()</script>`),
    /// by its tag's span. Refused by the build in a project whose table
    /// holds a piece (`client_inline_script`): its pages load the
    /// engine and are sent with a policy that runs no inline script. A
    /// project with no piece loads no engine, and its scripts run as
    /// written. That is one fact the build has (did anything compile),
    /// and nothing of this pass depends on it: every other refusal is
    /// made for every project.
    inline_scripts: std.ArrayListUnmanaged(Span) = .{},
};

/// A refusal, as the pass makes it: the build adds each to its list.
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
    /// The attributes the build marks on tags written across literals
    /// (`family_duplicate`).
    family: std.ArrayListUnmanaged(FamilyAttribute) = .{},

    const Error = error{ Refused, OutOfMemory };

    fn refuse(pass: *Pass, kind: Kind, span: Span, name: []const u8) Error {
        try pass.refusals.append(pass.arena, .{ .kind = kind, .span = span, .name = name });
        return error.Refused;
    }

    /// A refusal the pass goes on after.
    fn note(pass: *Pass, kind: Kind, span: Span, name: []const u8) !void {
        try pass.refusals.append(pass.arena, .{ .kind = kind, .span = span, .name = name });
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
        .pieces = .{
            .tokens = try arena.alloc(?html.Tokens, literals.len),
            .unread = try arena.alloc(bool, literals.len),
        },
    };
    @memset(pass.pieces.tokens, null);
    @memset(pass.pieces.unread, false);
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
    var start: html.Start = .{
        .state = place.state,
        .raw_name = place.raw_name,
    };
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
    // SQL, or the values bound to it: never markup.
    if (literal.sql) {
        pass.pieces.unread[index] = true;
        return;
    }
    if (literal.parent) |parent| {
        if (pass.pieces.unread[parent.literal]) {
            pass.pieces.unread[index] = true;
            return;
        }
    }
    if (literal.parent) |parent| {
        // A hole the tokenizer cannot begin a literal in is refused
        // (`holes_check`); a literal in a script's hole is a value's
        // text, never markup. Neither is read.
        if (pass.pieces.tokens[parent.literal]) |tokens| {
            const place = tokens.holes[parent.hole];
            if (!html.resumable(place) or place.state == .script) {
                pass.pieces.unread[index] = true;
                return;
            }
        }
    }
    const start = start_of(pass, literal);
    const holes = try holes_of(pass.arena, literal);
    const tokens = try html.tokenize(pass.arena, literal.text, start, holes);
    var real = false;
    for (tokens.tags) |tag| real = real or !tag.synthetic;
    real = real or tokens.comments.len > 0;
    const markup = start != null or real;
    if (!markup) return text_lt_check(pass, literal, &tokens);
    pass.pieces.tokens[index] = tokens;
    // A tagged template: the tag function may do anything with its
    // parts, so its server values are held to every rule of place a
    // plain template's are, and its pieces are not read.
    if (literal.tagged) try tagged_check(pass, literal, &tokens);
    try ends_check(pass, literal, &tokens, start);
    try holes_check(pass, index, &tokens);
    try comments_check(pass, literal, &tokens, 0);
    try noscript_check(pass, index, &tokens);
    try raw_contents_check(pass, index, &tokens);
    if (literal.tagged) return;
    try tags_check(pass, index, &tokens);
    try bindings_find(pass, index, &tokens);
}

/// A tagged template that holds a piece: refused at the first.
fn tagged_check(pass: *Pass, literal: *const Literal, tokens: *const html.Tokens) !void {
    assert(literal.tagged);
    var first: ?Span = null;
    for (tokens.attributes) |attribute| {
        if (!handler_name(attribute.name) or attribute.value_start == none) continue;
        first = span_of(literal, attribute.name_start, attribute.name_end);
        break;
    }
    for (tokens.tags) |*tag| {
        if (tag.closing or tag.synthetic or !signals_script(literal, tokens, tag)) continue;
        const span = tag_span(literal, tag);
        if (first == null or span.start < first.?.start) first = span;
        break;
    }
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, literal.text, at, "{{")) |found| : (at = found + 2) {
        const coarse = tokens.coarse[found];
        if (coarse == .raw or coarse == .comment) continue;
        const span = span_of(literal, found, found + 2);
        if (first == null or span.start < first.?.start) first = span;
        break;
    }
    if (first) |span| try pass.note(.client_tagged_template, span, "");
}

/// A `<script>` whose type, trimmed and in any case, is `kissly`.
fn signals_script(literal: *const Literal, tokens: *const html.Tokens, tag: *const html.Tag) bool {
    if (!std.mem.eql(u8, tag.name, "script")) return false;
    for (tokens.tag_attributes(tag)) |attribute| {
        if (!std.mem.eql(u8, attribute.name, "type") or attribute.value_end == none) continue;
        const value = literal.text[attribute.value_start..attribute.value_end];
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value, " \t\n\r\x0C"), "kissly")) return true;
    }
    return false;
}

/// A literal that holds no tag, read from text: one that ends right
/// after `<`, `</` or `<!` makes what is glued after it a tag, and a
/// server value right after one is a tag of its own. Refused unless the
/// source around the literal shows it never reaches a page (`lone`).
/// However the `<` is written: as an escape (`"\x3c"`) it is the same
/// character to the browser, and the next literal's server value the
/// same attribute (found by `client_page_fuzz.zig`'s pages in parse5).
fn text_lt_check(pass: *Pass, literal: *const Literal, tokens: *const html.Tokens) !void {
    assert(literal.parent == null or pass.pieces.tokens[literal.parent.?.literal] == null);
    const text = literal.text;
    // Text that holds no tag ends in data or right after `<`, `</` or
    // `<!`.
    const at_end = tokens.end.state != .data;
    if (at_end) {
        assert(tokens.end.state.coarse() == .tag or tokens.end.state.coarse() == .comment);
    }
    var hole_at: ?usize = null;
    for (tokens.holes, 0..) |place, hole_index| {
        if (place.state != .data) {
            hole_at = hole_index;
            break;
        }
    }
    if (!at_end and hole_at == null) return;
    if (literal.lone) return;
    if (hole_at) |hole_index| {
        const name = try std.fmt.allocPrint(
            pass.arena,
            "a server value {s}",
            .{tokens.holes[hole_index].state.describe()},
        );
        const span = hole_span(literal.holes[hole_index]);
        try pass.defer_refusal(.client_text_lt_starts_tag, span, name);
    }
    if (at_end) {
        const name = try std.fmt.allocPrint(pass.arena, "ends {s}", .{tokens.end.state.describe()});
        try pass.defer_refusal(
            .client_text_lt_starts_tag,
            span_of(literal, text.len -| 1, text.len),
            name,
        );
    }
}

fn holes_of(arena: std.mem.Allocator, literal: *const Literal) ![]html.Hole {
    const holes = try arena.alloc(html.Hole, literal.holes.len);
    for (literal.holes, holes) |hole, *out| out.* = .{ .start = hole.start, .end = hole.end };
    return holes;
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
        // A nested literal ends in the reading state it began in: what
        // follows the hole in the outer literal was read in that state.
        if (try edge_changed(pass, literal, begin, tokens.end)) |name| {
            return pass.refuse(
                .client_nested_literal_changes_context,
                span_of(literal, 0, text.len),
                name,
            );
        }
        return;
    }
    // A top-level literal is read from text. When what it shows says
    // otherwise (a `>` before any `<`), a handler, a `{{` or a hole
    // before that `>` cannot be placed.
    const lt = std.mem.indexOfScalar(u8, text, '<');
    if (std.mem.indexOfScalar(u8, text, '>')) |gt| {
        if (lt == null or gt < lt.?) try starts_in_tag_check(pass, literal, gt);
    }
    // A literal that ends anywhere but in text, outside raw text,
    // leaves what follows it (glued on with `+`,
    // by a function, in another file) read where the build cannot see:
    // it would read that from text.
    const end = tokens.end;
    const end_span = span_of(literal, text.len -| 1, text.len);
    if (end.state.coarse() == .tag or end.state.coarse() == .comment or
        end.state == .value_unquoted)
    {
        try pass.defer_refusal(.client_literal_ends_in_tag, end_span, end.state.describe());
    } else if (end.state != .data) {
        try pass.defer_refusal(.client_literal_ends_open, end_span, try edge_describe(
            pass.arena,
            end,
        ));
    }
}

/// A top-level literal whose first `>` (at `gt`) comes before any `<`:
/// the first handler, `{{` or hole before it is refused.
fn starts_in_tag_check(pass: *Pass, literal: *const Literal, gt: usize) !void {
    const before = literal.text[0..gt];
    var at: ?usize = null;
    var span: Span = undefined;
    if (handler_find(before)) |found| {
        at = found.start;
        span = span_of(literal, found.start, found.end);
    }
    if (std.mem.indexOf(u8, before, "{{")) |braces| {
        if (at == null or braces < at.?) {
            at = braces;
            span = span_of(literal, braces, braces + 2);
        }
    }
    // Holes are in order: the first is the first before the `>`.
    if (literal.holes.len > 0 and literal.holes[0].start < gt) {
        const hole = literal.holes[0];
        if (at == null or hole.start < at.?) {
            at = hole.start;
            span = hole_span(hole);
        }
    }
    if (at != null) try pass.defer_refusal(.client_literal_starts_in_tag, span, "");
}

/// Where a literal ends or a place is, in a developer's words: its
/// state's, or the element it is inside.
fn edge_describe(arena: std.mem.Allocator, place: html.Place) ![]const u8 {
    if (place.state == .plaintext) return "inside <plaintext>";
    if (place.raw_name.len > 0) return std.fmt.allocPrint(arena, "inside <{s}>", .{place.raw_name});
    assert(place.state != .data);
    return place.state.describe();
}

/// How the edge a nested literal ends at differs from the one it began
/// at (`begin`), in words; null when it does not.
fn edge_changed(
    pass: *Pass,
    literal: *const Literal,
    begin: html.Start,
    end: html.Place,
) !?[]const u8 {
    const state_same = begin.state == end.state or
        (begin.state.between_attributes() and end.state.between_attributes()) or
        (begin.state.between_attributes() and end.state == .attribute_name and
            name_ends_after(pass, literal)) or
        begin.state == .plaintext;
    if (!state_same) return end.state.describe();
    if (begin.state == .plaintext) return null;
    if (!std.mem.eql(u8, begin.raw_name, end.raw_name)) {
        assert(end.raw_name.len > 0);
        return try std.fmt.allocPrint(pass.arena, "inside <{s}>", .{end.raw_name});
    }
    // A literal begins only where raw text cannot be ending.
    if (end.raw_end_open) {
        return try std.fmt.allocPrint(pass.arena, "in an end tag of <{s}>", .{end.raw_name});
    }
    // The tag and the attribute it began in: one that closes its tag
    // and ends in another of the same state (`a"><p title="b` in a
    // quoted value) leaves the outer literal in a tag the build read
    // as the first.
    if (begin.state.inside_tag()) {
        assert(end.tag != null);
        if (end.tag.? != html.synthetic_tag) return "in another tag than it began in";
        const in_value = begin.state == .value_double_quoted or
            begin.state == .value_single_quoted;
        if (in_value and end.attribute.? != html.synthetic_attribute) {
            return "in another attribute than it began in";
        }
    }
    return null;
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
    for (literal.holes, tokens.holes) |hole, place| {
        const state = place.state;
        switch (state) {
            .data, .plaintext => continue,
            .rcdata, .rawtext, .script => {
                // After `</sty`, a visitor's `le>` ends the element.
                if (place.raw_end_open) {
                    const name = try std.fmt.allocPrint(
                        pass.arena,
                        "in an end tag of <{s}>",
                        .{place.raw_name},
                    );
                    return pass.refuse(.client_hole_in_tag, hole_span(hole), name);
                }
                // A signals script's holes are its first values, which
                // the second pass reads. No other script holds one: its
                // text is code or data, which no encoder of markup
                // writes. Found by the pages in parse5
                // (`client_page_fuzz.zig`).
                if (state == .script and !hole_in_signals_script(literal, tokens, hole)) {
                    return pass.refuse(.client_hole_in_plain_script, hole_span(hole), "");
                }
                continue;
            },
            .value_double_quoted, .value_single_quoted => {
                const attribute = tokens.attributes[place.attribute.?];
                if (std.mem.eql(u8, tokens.tags[attribute.tag].name, "script")) {
                    return pass.refuse(.client_hole_in_script_attribute, hole_span(hole), "");
                }
                // A page of its own, read again as markup once decoded.
                if (std.mem.eql(u8, attribute.name, "srcdoc")) {
                    return pass.refuse(.client_srcdoc, hole_span(hole), "a server value");
                }
                // JSON's own quote ends the attribute.
                if (hole.value != .none) {
                    return pass.refuse(.client_value_outside_sig, hole_span(hole), "");
                }
                continue;
            },
            .value_unquoted, .before_attribute_value => {
                return pass.refuse(.client_hole_unquoted, hole_span(hole), "");
            },
            else => {},
        }
        if (state.between_attributes() and hole.choice) continue;
        const in_tag = state.between_attributes() or switch (state) {
            .tag_open, .end_tag_open, .tag_name, .attribute_name => true,
            else => false,
        };
        if (in_tag) return pass.refuse(.client_hole_in_tag, hole_span(hole), state.describe());
        return pass.refuse(.client_hole_in_comment, hole_span(hole), state.describe());
    }
}

/// Whether `hole` is in the content of a signals script of its literal.
fn hole_in_signals_script(
    literal: *const Literal,
    tokens: *const html.Tokens,
    hole: literals_reader.Hole,
) bool {
    for (tokens.tags) |*tag| {
        if (tag.closing or tag.synthetic) continue;
        const content = tag.content orelse continue;
        if (hole.start < content.start) continue;
        if (content.end != none and hole.start >= content.end) continue;
        if (!std.mem.eql(u8, tag.name, "script")) continue;
        return signals_script(literal, tokens, tag);
    }
    return false;
}

fn comments_check(
    pass: *Pass,
    literal: *const Literal,
    tokens: *const html.Tokens,
    base: u32,
) Pass.Error!void {
    try declarations_check(pass, literal, tokens, base);
    for (tokens.comments) |comment| {
        if (comment.doctype) continue;
        if (marker_data(literal.text[base..], comment.data_start)) {
            return pass.refuse(
                .client_marker_comment,
                span_of(literal, base + comment.start, base + comment.data_start + 2),
                "",
            );
        }
    }
}

/// What the tokenizer of one reading reads another way in another, or a
/// browser may come to: `<![CDATA[` (a section to `]]>` inside svg and
/// math, a comment to the first `>` elsewhere), every other `<!...>`,
/// `<?...>` and `</` before what is no name, which HTML reads as
/// comments today; and `<plaintext>`, after which a browser reads
/// nothing as markup again, or everything, by where it stands. `tokens`
/// are of the literal's text from `base`.
fn declarations_check(
    pass: *Pass,
    literal: *const Literal,
    tokens: *const html.Tokens,
    base: u32,
) Pass.Error!void {
    for (tokens.comments) |comment| {
        if (!comment.bogus or comment.doctype) continue;
        const start = base + comment.start;
        const cdata = std.mem.startsWith(u8, literal.text[start..], "<![CDATA[");
        const end = if (cdata) start + "<![CDATA[".len else base + comment.data_start + 1;
        return pass.refuse(
            .client_markup_declaration,
            span_of(literal, start, @min(end, literal.text.len)),
            if (cdata) "a CDATA section" else "not a comment",
        );
    }
    for (tokens.tags) |*tag| {
        if (tag.closing or tag.synthetic) continue;
        if (!std.mem.eql(u8, tag.name, "plaintext")) continue;
        const start = base + tag.start;
        return pass.refuse(
            .client_plaintext,
            span_of(literal, start, start + "<plaintext".len),
            "",
        );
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

/// The most raw text elements inside one another's content, each read
/// as markup: `<xmp><noembed><style>` is three. A person writes one;
/// deeper is refused, never read wrong. Bounds `raw_content_check`'s
/// recursion.
const raw_depth_max = 4;

/// The content of every raw text, RCDATA and script element of the
/// literal is safe read both ways: as the text the tokenizer read, and
/// as markup, which is how a browser reads it where its tree builder
/// does not switch the tokenizer (inside svg and math, in a select, a
/// `<noscript>` read without scripts, and wherever the next browser
/// decides). The build asks nothing of where the element stands.
fn raw_contents_check(pass: *Pass, index: u32, tokens: *const html.Tokens) Pass.Error!void {
    const literal = &pass.literals[index];
    for (tokens.tags) |*tag| {
        if (tag.synthetic or tag.closing) continue;
        const content = tag.content orelse continue;
        // A signals script is compiled and taken out of the page, its
        // values left in an element the build writes
        // (`client_build.zig`, `script_replace`), or the build fails
        // (one that is not closed, not of the exact type, or in a
        // tagged template): nothing of its text is read by a browser.
        if (signals_script(literal, tokens, tag)) continue;
        const a = content.start;
        const b = if (content.end == none) @as(u32, @intCast(literal.text.len)) else content.end;
        if (std.mem.eql(u8, tag.name, "script")) {
            // The script data escaped states begin with `<!--` and
            // with nothing else: no script holds it, so they are never
            // entered, and a script ends at its first `</script>` to
            // every reader.
            if (std.mem.indexOf(u8, literal.text[a..b], "<!--")) |found| {
                return pass.refuse(
                    .client_script_comment_open,
                    span_of(literal, a + found, a + found + 4),
                    "",
                );
            }
        }
        try raw_content_check(pass, index, .{
            .name = tag.name,
            .span = span_of(literal, tag.start, b),
            .a = a,
            .b = b,
        }, 0);
    }
}

const RawContent = struct {
    /// The element's name, and its start tag through its content, in
    /// the file.
    name: []const u8,
    span: Span,
    /// Its content in the literal's text.
    a: u32,
    b: u32,
};

/// One element's content (`raw_contents_check`), read as markup: no
/// piece the build would neither compile nor refuse (a handler, a
/// script, a marker), nothing refused of markup anywhere
/// (`declarations_check`), ending in text where its raw text ends,
/// every hole in text or a quoted value, and no literal nested in a
/// hole of it that could be markup. A raw text element in it is read
/// both ways in its turn.
fn raw_content_check(
    pass: *Pass,
    index: u32,
    raw: RawContent,
    depth: u32,
) Pass.Error!void {
    assert(depth < raw_depth_max);
    const literal = &pass.literals[index];
    const inner = try content_tokens(pass, literal, raw.a, raw.b);
    try declarations_check(pass, literal, &inner, raw.a);
    var marker = false;
    for (inner.comments) |comment| {
        if (comment.doctype) continue;
        marker = marker or marker_data(literal.text[raw.a..raw.b], comment.data_start);
    }
    const bad = live_tag(&inner) or marker or inner.end.state != .data or
        try holes_two_ways(pass, index, &inner, raw.a, raw.b);
    if (bad) return pass.refuse(.client_raw_text_read_two_ways, raw.span, raw.name);
    for (inner.tags) |*tag| {
        if (tag.closing) continue;
        const content = tag.content orelse continue;
        // It ended in text: every raw text element in it is closed.
        assert(content.end != none);
        if (depth + 1 == raw_depth_max) {
            return pass.refuse(.client_raw_text_read_two_ways, raw.span, raw.name);
        }
        try raw_content_check(pass, index, .{
            .name = raw.name,
            .span = raw.span,
            .a = raw.a + content.start,
            .b = raw.a + content.end,
        }, depth + 1);
    }
}

/// Whether a hole of literal `index` between `a` and `b`, read as
/// markup (`inner`, the tokens of that text), is anywhere a visitor's
/// text may not go under that reading, or holds a literal that the two
/// readings could read differently: one nested there (at any depth)
/// with a `<` in it, which is text in raw text and a tag in markup;
/// or, where the markup reading has the hole in a quoted value, with a
/// quote or `>`, which could end the value or the tag.
fn holes_two_ways(
    pass: *const Pass,
    index: u32,
    inner: *const html.Tokens,
    a: u32,
    b: u32,
) !bool {
    const holes = pass.literals[index].holes;
    var inner_index: usize = 0;
    for (holes, 0..) |hole, hole_index| {
        if (hole.start < a or hole.end > b) continue;
        const state = inner.holes[inner_index].state;
        inner_index += 1;
        const forbidden: []const u8 = switch (state) {
            .data => "<",
            .value_double_quoted, .value_single_quoted => "<>\"'",
            else => return true,
        };
        if (nested_holds(pass, index, @intCast(hole_index), forbidden)) return true;
    }
    assert(inner_index == inner.holes.len);
    return false;
}

/// Whether a literal nested in hole `hole_index` of literal `index`, or
/// in a hole of one nested there, holds one of `bytes`.
fn nested_holds(pass: *const Pass, index: u32, hole_index: u32, bytes: []const u8) bool {
    for (pass.literals) |*literal| {
        if (std.mem.indexOfAny(u8, literal.text, bytes) == null) continue;
        var child = literal;
        // Up the literals it is nested in: fewer than there are.
        for (0..pass.literals.len) |_| {
            const parent = child.parent orelse break;
            if (parent.literal == index) {
                if (parent.hole == hole_index) return true;
                break;
            }
            child = &pass.literals[parent.literal];
        } else unreachable;
    }
    return false;
}

/// `<noscript>` is raw text in a navigated document (scripts on) and
/// markup in DOMParser, which is how the engine reads an arriving page:
/// a `{{ }}` in it would be bound in neither, and a handler, a script
/// or a marker is said here in `<noscript>`'s own words. The rest of
/// the two readings is `raw_contents_check`'s, as every raw text
/// element's.
fn noscript_check(pass: *Pass, index: u32, tokens: *const html.Tokens) Pass.Error!void {
    const literal = &pass.literals[index];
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
    }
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
    var type_span: Span = undefined;
    var type_exact = false;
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
            type_span = span_of(literal, attribute.value_start, attribute.value_end);
            type_exact = std.mem.eql(u8, raw, "kissly");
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
        // The engine's selector is `script[type="kissly"]`.
        if (!type_exact) return pass.refuse(.client_script_type_not_exact, type_span, "");
        const closed = tag.end != none and tag.content != null and tag.content.?.end != none;
        if (!closed) {
            return pass.refuse(.client_script_not_closed, tag_span(literal, tag), "");
        }
        try pass.pieces.scripts.append(pass.arena, .{ .literal = index, .tag = tag_index });
        return true;
    }
    var language_value: ?[]const u8 = null;
    if (type_index == null) {
        if (attribute_find(tokens, tag, "language")) |at| {
            const attribute = &tokens.attributes[at];
            language_value = if (attribute.value_end == none)
                ""
            else
                try std.ascii.allocLowerString(pass.arena, try value_of(pass, literal, attribute));
        }
    } else if (type_value == null) {
        // `<script type>`: the type is the empty string.
        type_value = "";
    }
    const plain = script_runs(type_value, language_value);
    if (source == null and tag.end != none and plain) {
        const content = tag.content.?;
        const end = if (content.end == none) literal.text.len else content.end;
        if (sig_found(literal.text[content.start..end])) {
            return pass.refuse(.client_sig_in_plain_script, tag_span(literal, tag), "");
        }
        try pass.pieces.inline_scripts.append(pass.arena, tag_span(literal, tag));
    }
    return false;
}

/// The HTML standard's JavaScript MIME type essence strings: a script
/// whose type is one of them runs as a classic script.
const javascript_essences = [_][]const u8{
    "application/ecmascript",
    "application/javascript",
    "application/x-ecmascript",
    "application/x-javascript",
    "text/ecmascript",
    "text/javascript",
    "text/javascript1.0",
    "text/javascript1.1",
    "text/javascript1.2",
    "text/javascript1.3",
    "text/javascript1.4",
    "text/javascript1.5",
    "text/jscript",
    "text/livescript",
    "text/x-ecmascript",
    "text/x-javascript",
};

/// Whether a browser runs a `<script>` of this type and language (the
/// HTML standard, "prepare the script element"): its type lowercased and
/// trimmed, null when it has none, and its language lowercased, null when
/// it has none (looked at only with no type). No type and no language, an
/// empty type, or an empty language is JavaScript; no type and a language
/// is `text/` and the language; `module` is a module. The essence is what
/// is before any `;`, trimmed: the standard matches the whole type, and a
/// type with parameters a browser may still run is refused with the rest.
fn script_runs(type_value: ?[]const u8, language_value: ?[]const u8) bool {
    if (type_value != null) assert(language_value == null);
    var buffer: [64]u8 = undefined;
    const type_string = type_value orelse blk: {
        const language = language_value orelse return true;
        if (language.len == 0) return true;
        if (language.len > buffer.len - "text/".len) return false;
        const text = "text/";
        for (text, 0..) |char, index| buffer[index] = char;
        for (language, 0..) |char, index| buffer[text.len + index] = char;
        break :blk buffer[0 .. text.len + language.len];
    };
    if (type_string.len == 0) return true;
    const end = std.mem.indexOfScalar(u8, type_string, ';') orelse type_string.len;
    const essence = std.mem.trim(u8, type_string[0..end], " \t\n\r\x0C");
    if (std.ascii.eqlIgnoreCase(essence, "module")) return true;
    for (javascript_essences) |known| {
        if (std.ascii.eqlIgnoreCase(essence, known)) return true;
    }
    return false;
}

test "client_markup: the script types a browser runs" {
    try testing.expect(script_runs(null, null));
    try testing.expect(script_runs("", null));
    try testing.expect(script_runs("module", null));
    try testing.expect(script_runs("application/javascript", null));
    try testing.expect(script_runs("text/ecmascript", null));
    try testing.expect(script_runs("text/javascript1.5", null));
    try testing.expect(script_runs("text/javascript; charset=utf-8", null));
    try testing.expect(script_runs("TEXT/JScript", null));
    try testing.expect(script_runs(null, "javascript"));
    try testing.expect(script_runs(null, ""));
    try testing.expect(!script_runs("kissly", null));
    try testing.expect(!script_runs("application/json", null));
    try testing.expect(!script_runs("application/ld+json", null));
    try testing.expect(!script_runs("text/javascript2.0", null));
    try testing.expect(!script_runs(null, "vbscript"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const refused = [_][]const u8{
        "const a = `<p></p><script type=\"application/javascript\">go()</script>`;",
        "const a = `<p></p><script type=\"text/ecmascript\">go()</script>`;",
        "const a = `<p></p><script type=\"\">go()</script>`;",
        "const a = `<p></p><script type>go()</script>`;",
        "const a = `<p></p><script language=\"javascript\">go()</script>`;",
        "const a = `<p></p><script type=\" Module \">go()</script>`;",
    };
    for (refused) |source| {
        const pass = try test_pass(arena.allocator(), source);
        try testing.expectEqual(@as(usize, 0), pass.refusals.items.len);
        try testing.expectEqual(@as(usize, 1), pass.pieces.inline_scripts.items.len);
    }
    const allowed = [_][]const u8{
        "const a = `<p></p><script type=\"application/json\">{}</script>`;",
        "const a = `<p></p><script type=\"application/ld+json\">{}</script>`;",
        "const a = `<p></p><script language=\"vbscript\">x</script>`;",
    };
    for (allowed) |source| {
        const pass = try test_pass(arena.allocator(), source);
        try testing.expectEqual(@as(usize, 0), pass.refusals.items.len);
        try testing.expectEqual(@as(usize, 0), pass.pieces.inline_scripts.items.len);
    }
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

/// An attribute the build marks (a handler, a bound attribute), by the
/// tag it is written on: the tag's own literal and index, and the hole
/// of that tag it came through when it is written in a nested literal.
const FamilyAttribute = struct { literal: u32, tag: u32, branch: ?u32, name: []const u8 };

/// Whether the attribute `name`, which the build marks, is written a
/// second time on its element where the literals show it. A browser
/// keeps the first of two attributes of one name and drops the rest,
/// and the build's markers have other names: both would stay, and the
/// engine would find two handlers of one event, or two bindings of one
/// attribute, on one element.
///
/// In one literal the tag's own attributes show it (the callers'
/// count). Here: a tag that goes on in nested literals
/// (`<p onclick="a" ${c ? ` onclick="b"` : ``}>`). The nested literal's
/// attribute is looked for among the attributes of the tag it is
/// written into, at every level up; and among the marked attributes
/// that reached the same tag through another of its holes. Two literals
/// in one hole are taken for alternatives (`c ? ` onclick="a"` : `
/// onclick="b"``), of which one is written.
fn family_duplicate(
    pass: *Pass,
    index: u32,
    tokens: *const html.Tokens,
    tag_index: u32,
    name: []const u8,
) error{OutOfMemory}!bool {
    var literal_index = index;
    var tag = tag_index;
    var branch: ?u32 = null;
    var level = tokens.*;
    // Up the literals it is nested in: fewer than there are.
    for (0..pass.literals.len) |_| {
        if (!level.tags[tag].synthetic) break;
        const parent = pass.literals[literal_index].parent orelse break;
        const outer = pass.pieces.tokens[parent.literal] orelse break;
        const outer_tag = outer.holes[parent.hole].tag orelse break;
        for (outer.tag_attributes(&outer.tags[outer_tag])) |other| {
            if (std.mem.eql(u8, other.name, name)) return true;
        }
        branch = parent.hole;
        literal_index = parent.literal;
        tag = outer_tag;
        level = outer;
    }
    for (pass.family.items) |seen| {
        if (seen.literal != literal_index or seen.tag != tag) continue;
        if (!std.mem.eql(u8, seen.name, name)) continue;
        // The tag's own attribute twice is the callers' count; one
        // attribute asked about twice (two `{{ }}` in its value) is one.
        if (seen.branch == null and branch == null) continue;
        if (seen.branch == null or branch == null) return true;
        if (seen.branch.? != branch.?) return true;
    }
    try pass.family.append(pass.arena, .{
        .literal = literal_index,
        .tag = tag,
        .branch = branch,
        .name = name,
    });
    return false;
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
        if (try family_duplicate(pass, index, tokens, attribute.tag, attribute.name)) {
            return pass.refuse(.client_attribute_duplicate, name_span, attribute.name);
        }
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
    if (inside_template(pass, index, start)) {
        return pass.refuse(.client_binding_in_template, whole, "");
    }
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
    if (element_open(pass, index, start)) |name| {
        if (text_moved_out(name)) return pass.refuse(.client_binding_text_moved, whole, name);
    }
    return .{ .literal = index, .start = start, .end = end, .context = .text, .target = 0 };
}

/// The elements a browser does not keep text directly inside: it moves
/// the text before the table, or ends the element, and the comments
/// the build wrote around the text stay where they were.
fn text_moved_out(name: []const u8) bool {
    const names = [_][]const u8{
        "table", "tbody", "thead", "tfoot", "tr", "colgroup", "select", "head",
    };
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

/// Whether `at` in literal `index` is in the content of a `<template>`,
/// as far as the literals show: a template open in this literal, or in
/// one this literal is nested in, at its hole. A template's content is
/// no part of the page: nothing there is shown, and the engine binds
/// nothing there.
fn inside_template(pass: *const Pass, index: u32, at: u32) bool {
    var literal_index = index;
    var position = at;
    // Up the literals it is nested in: fewer than there are.
    for (0..pass.literals.len) |_| {
        const tokens = pass.pieces.tokens[literal_index] orelse return false;
        var open: u32 = 0;
        for (tokens.tags) |tag| {
            if (tag.synthetic) continue;
            // A tag `position` is in is not yet content.
            if (tag.end == none or tag.end > position) break;
            if (!std.mem.eql(u8, tag.name, "template")) continue;
            if (tag.closing) {
                // One that closes a template opened before this
                // literal: what is open outside it is not known.
                if (open == 0) return false;
                open -= 1;
            } else if (!tag.self_closing) {
                open += 1;
            }
        }
        if (open > 0) return true;
        const parent = pass.literals[literal_index].parent orelse return false;
        position = pass.literals[parent.literal].holes[parent.hole].start;
        literal_index = parent.literal;
    }
    unreachable;
}

/// The element open at `at` in literal `index`, by its tags alone (an
/// end tag closes the nearest element of its name); for a literal in a
/// hole that opens none before `at`, the element open at its hole.
/// Null when the literals show none.
fn element_open(pass: *const Pass, index: u32, at: u32) ?[]const u8 {
    var literal_index = index;
    var position = at;
    // Up the literals it is nested in: fewer than there are.
    for (0..pass.literals.len) |_| {
        const tokens = pass.pieces.tokens[literal_index] orelse return null;
        var stack_buffer: [64][]const u8 = undefined;
        var depth: usize = 0;
        // What an end tag closed below the literal's first tag.
        var closed_outer = false;
        for (tokens.tags) |tag| {
            if (tag.synthetic) continue;
            if (tag.start >= position) break;
            if (tag.closing) {
                var found = depth;
                while (found > 0) : (found -= 1) {
                    if (std.mem.eql(u8, stack_buffer[found - 1], tag.name)) break;
                }
                if (found > 0) depth = found - 1 else closed_outer = true;
                continue;
            }
            if (void_element(tag.name) or tag.self_closing) continue;
            // Deeper than this is no table a person wrote: unknown.
            if (depth == stack_buffer.len) return null;
            stack_buffer[depth] = tag.name;
            depth += 1;
        }
        if (depth > 0) return stack_buffer[depth - 1];
        if (closed_outer) return null;
        const parent = pass.literals[literal_index].parent orelse return null;
        position = pass.literals[parent.literal].holes[parent.hole].start;
        literal_index = parent.literal;
    }
    unreachable;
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
    if (std.mem.eql(u8, attribute.name, "srcdoc")) {
        return pass.refuse(.client_srcdoc, whole, "`{{ }}`");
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
    if (count > 1 or try family_duplicate(pass, index, tokens, attribute.tag, attribute.name)) {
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
    const read = try literals_reader.read(arena, content, .typescript);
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
    try testing.expectEqual(@as(usize, 1), pass.pieces.scripts.items.len);
    try testing.expectEqual(@as(usize, 1), pass.pieces.handlers.items.len);
    try testing.expectEqual(@as(usize, 3), pass.pieces.bindings.items.len);
    try testing.expectEqual(Context.text, pass.pieces.bindings.items[0].context);
    try testing.expectEqual(Context.attribute, pass.pieces.bindings.items[1].context);
    try testing.expectEqual(Context.textarea, pass.pieces.bindings.items[2].context);
    try testing.expectEqual(@as(usize, 1), pass.pieces.heads.items.len);
}

test "client_markup: an inline script is no refusal of the pass, and is told to the build" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const pass = try test_pass(arena.allocator(),
        \\const page = `<div data-on-click="@post('/x')">${esc(name)}</div><script>go()</script>`;
    );
    try testing.expectEqual(@as(usize, 0), pass.refusals.items.len);
    try testing.expectEqual(@as(usize, 1), pass.pieces.inline_scripts.items.len);
}

test "client_markup: a string with no tag is no markup, and holes out of place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // A string with no tag is no markup, whatever it holds: the
    // review's three (SQL, a command line, a schedule).
    const plain = [_][]const u8{
        "const a = ' onclick=\"go()\"';",
        "const q = \"UPDATE presence SET online='1' WHERE id = ?\";",
        "const c = \"npm test --only='unit'\";",
        "const s = \"once='daily'\";",
        "const m = \"Hello {{first_name}}\";",
    };
    for (plain) |source| {
        const pass = try test_pass(arena.allocator(), source);
        try testing.expectEqual(@as(usize, 0), pass.refusals.items.len);
    }
    const unquoted = try test_pass(arena.allocator(), "const a = `<p title=${t}>x</p>`;");
    try testing.expectEqual(Kind.client_hole_unquoted, unquoted.refusals.items[0].kind);

    const in_tag = try test_pass(arena.allocator(), "const a = `<p ${t}>x</p>`;");
    try testing.expectEqual(Kind.client_hole_in_tag, in_tag.refusals.items[0].kind);

    const chosen = try test_pass(arena.allocator(), "const a = `<p ${c ? ` hidden` : ``}>x</p>`;");
    try testing.expectEqual(@as(usize, 0), chosen.refusals.items.len);
}
