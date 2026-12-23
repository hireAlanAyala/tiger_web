//! The markup of one literal, as the browser's tokenizer reads it: the
//! states of HTML's tokenizer (WHATWG, "Tokenization"), the tags and
//! their attributes, the comments, and the state at each of the
//! literal's holes, where a server value will go at run time. The build
//! (`client_build.zig`) reads every markup literal with it to find the
//! client's pieces and to refuse what it cannot place.
//!
//! Ported from the sixth experiment's `build/html.js`
//! (`kissly-light-state-experiment-6`, outside the repository), which
//! ran 3,078 attack pages against Chromium.
//!
//! Holes are opaque: the build assumes a hole's text leaves the state as
//! it found it, and refuses every state where that assumption fails for
//! text that went through the markup encoder (`client_build.zig`,
//! `hole_check`). A literal nested in a hole of another starts in the
//! state at that hole (`Start`).
//!
//! Not followed, each said where it matters: foreign content (svg and
//! math, where `<style>` is markup; `client_build.zig` follows it as far
//! as its check needs), CDATA sections, the script data escape states
//! (`<!--<script>` inside a script) and the tree builder. Each makes the
//! build mark less than the browser parses, or mark what the browser
//! reads as text, never the reverse for a visitor's text.
//!
//! Text is UTF-8: every state change is on an ASCII byte, so a byte of
//! a longer character is "anything else" in every state, as its
//! character is.

const std = @import("std");
const assert = std.debug.assert;

/// The fine states: HTML's tokenizer's own, by its names.
pub const State = enum(u8) {
    data,
    tag_open,
    end_tag_open,
    tag_name,
    before_attribute_name,
    attribute_name,
    after_attribute_name,
    before_attribute_value,
    value_double_quoted,
    value_single_quoted,
    value_unquoted,
    after_attribute_value,
    self_closing,
    markup_declaration,
    comment_start,
    comment_start_dash,
    comment,
    comment_end_dash,
    comment_end,
    comment_end_bang,
    bogus_comment,
    doctype,
    rcdata,
    rawtext,
    script,
    plaintext,

    pub fn coarse(state: State) Coarse {
        return switch (state) {
            .data => .text,
            .value_double_quoted, .value_single_quoted, .value_unquoted => .value,
            .rcdata => .rcdata,
            .rawtext, .script, .plaintext => .raw,
            .comment_start,
            .comment_start_dash,
            .comment,
            .comment_end_dash,
            .comment_end,
            .comment_end_bang,
            .bogus_comment,
            .doctype,
            .markup_declaration,
            => .comment,
            .tag_open,
            .end_tag_open,
            .tag_name,
            .before_attribute_name,
            .attribute_name,
            .after_attribute_name,
            .before_attribute_value,
            .after_attribute_value,
            .self_closing,
            => .tag,
        };
    }

    /// Between a tag's attributes: where a nested literal of attributes
    /// may start, and must end.
    pub fn between_attributes(state: State) bool {
        return switch (state) {
            .before_attribute_name,
            .after_attribute_name,
            .after_attribute_value,
            .self_closing,
            => true,
            else => false,
        };
    }

    pub fn inside_tag(state: State) bool {
        return state.between_attributes() or switch (state) {
            .tag_name,
            .attribute_name,
            .before_attribute_value,
            .value_double_quoted,
            .value_single_quoted,
            .value_unquoted,
            => true,
            else => false,
        };
    }

    pub fn comment_like(state: State) bool {
        return switch (state) {
            .comment_start,
            .comment_start_dash,
            .comment,
            .comment_end_dash,
            .comment_end,
            .comment_end_bang,
            .bogus_comment,
            => true,
            else => false,
        };
    }

    /// Where the state is, in a developer's words.
    pub fn describe(state: State) []const u8 {
        return switch (state) {
            .data => "in text",
            .tag_open => "right after `<`",
            .end_tag_open => "right after `</`",
            .tag_name => "in a tag's name",
            .before_attribute_name => "between attributes",
            .attribute_name => "in an attribute's name",
            .after_attribute_name => "after an attribute's name",
            .before_attribute_value => "right after `=`",
            .value_double_quoted => "in a \"...\" value",
            .value_single_quoted => "in a '...' value",
            .value_unquoted => "in an unquoted value",
            .after_attribute_value => "after an attribute's value",
            .self_closing => "after `/` in a tag",
            .markup_declaration => "right after `<!`",
            .comment_start, .comment_start_dash => "at a comment's start",
            .comment, .comment_end_dash => "in a comment",
            .comment_end, .comment_end_bang => "at a comment's end",
            .bogus_comment => "in a `<!...>` or `<?...>`",
            .doctype => "in a doctype",
            .rcdata => "in a textarea or title",
            .rawtext => "in a style or other raw text",
            .script => "in a script",
            .plaintext => "in plaintext",
        };
    }
};

/// The state of each byte, coarsely: what the build asks of a place.
pub const Coarse = enum(u8) { text, tag, value, raw, rcdata, comment };

pub const Quote = enum(u8) {
    /// The attribute has no value.
    none,
    double,
    single,
    unquoted,

    pub fn char(quote: Quote) u8 {
        return switch (quote) {
            .double => '"',
            .single => '\'',
            .none, .unquoted => unreachable,
        };
    }
};

/// Absent, for an offset: a synthetic tag's start, an end not reached.
pub const none: u32 = std.math.maxInt(u32);

/// The content of a raw text, RCDATA or script element: from past its
/// start tag's `>` to its end tag's `<`, or `none` when the literal ends
/// first.
pub const Content = struct { start: u32, end: u32 };

pub const Tag = struct {
    /// Lowercase, as HTML compares it.
    name: []const u8,
    raw_name: []const u8,
    /// `none` for a synthetic tag: one the literal begins inside.
    start: u32,
    /// Past its `>`, or `none` while it is open.
    end: u32,
    /// Its `>`, or `none`.
    gt: u32,
    /// Its attributes: `Tokens.attributes[attributes_start..attributes_end]`.
    attributes_start: u32,
    attributes_end: u32,
    closing: bool,
    self_closing: bool,
    content: ?Content,
    synthetic: bool,
};

pub const Attribute = struct {
    /// Lowercase.
    name: []const u8,
    raw_name: []const u8,
    name_start: u32,
    name_end: u32,
    /// Past its opening quote; `none` when it has none (yet).
    value_start: u32,
    /// Its closing quote; `none` while it is open.
    value_end: u32,
    quote: Quote,
    /// An index into `Tokens.tags`.
    tag: u32,
    synthetic: bool,
};

pub const Comment = struct {
    /// `none` for one the literal begins inside.
    start: u32,
    /// Past its `>`, or `none`.
    end: u32,
    data_start: u32,
    bogus: bool,
    doctype: bool,
};

/// A hole's span in the literal's text: the placeholder a server value
/// takes.
pub const Hole = struct { start: u32, end: u32 };

/// Where something stands: its state, and the tag and attribute open
/// there (indexes into `Tokens.tags` and `Tokens.attributes`).
pub const Place = struct {
    state: State,
    tag: ?u32,
    attribute: ?u32,
};

/// Where a literal begins, when it is not text: the state at the hole
/// of the literal it is nested in, and the names open there.
pub const Start = struct {
    state: State,
    tag_name: []const u8 = "",
    tag_raw_name: []const u8 = "",
    attribute_name: []const u8 = "",
    attribute_raw_name: []const u8 = "",
};

pub const Tokens = struct {
    coarse: []Coarse,
    tags: []Tag,
    attributes: []Attribute,
    comments: []Comment,
    /// One a hole, in the order of `holes`: the place at its start.
    holes: []Place,
    /// Where the literal ends.
    end: Place,

    pub fn tag_attributes(tokens: *const Tokens, tag: *const Tag) []Attribute {
        return tokens.attributes[tag.attributes_start..tag.attributes_end];
    }
};

const rcdata_elements = [_][]const u8{ "textarea", "title" };
/// noscript: the browser runs scripts (JavaScript is assumed on), so its
/// content is raw text when navigated to (DOMParser differs: the build's
/// `<noscript>` check).
const rawtext_elements = [_][]const u8{
    "style",
    "xmp",
    "iframe",
    "noembed",
    "noframes",
    "noscript",
};

fn one_of(name: []const u8, comptime names: []const []const u8) bool {
    inline for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn whitespace(char: u8) bool {
    return char == ' ' or char == '\n' or char == '\t' or char == 0x0C or char == '\r';
}

const Tokenizer = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    coarse: []Coarse,
    tags: std.ArrayListUnmanaged(Tag) = .{},
    attributes: std.ArrayListUnmanaged(Attribute) = .{},
    comments: std.ArrayListUnmanaged(Comment) = .{},
    state: State = .data,
    tag: ?u32 = null,
    attribute: ?u32 = null,
    comment: ?u32 = null,
    /// The raw text, RCDATA or script element open: its name, and its
    /// tag when the literal holds it.
    raw_name: []const u8 = "",
    raw_tag: ?u32 = null,
    /// A tag's name grows by bytes; kept apart so that its lowercase
    /// copy is made once, at its end.
    name_start: u32 = 0,

    fn tag_new(t: *Tokenizer, start: u32, closing: bool) !void {
        try t.tags.append(t.arena, .{
            .name = "",
            .raw_name = "",
            .start = start,
            .end = none,
            .gt = none,
            .attributes_start = @intCast(t.attributes.items.len),
            .attributes_end = @intCast(t.attributes.items.len),
            .closing = closing,
            .self_closing = false,
            .content = null,
            .synthetic = false,
        });
        t.tag = @intCast(t.tags.items.len - 1);
    }

    fn attribute_new(t: *Tokenizer, at: u32) !void {
        const tag = t.tag.?;
        try t.attributes.append(t.arena, .{
            .name = "",
            .raw_name = "",
            .name_start = at,
            .name_end = at,
            .value_start = none,
            .value_end = none,
            .quote = .none,
            .tag = tag,
            .synthetic = false,
        });
        t.attribute = @intCast(t.attributes.items.len - 1);
        t.tags.items[tag].attributes_end = @intCast(t.attributes.items.len);
    }

    fn attribute_name_end(t: *Tokenizer, at: u32) !void {
        const attribute = &t.attributes.items[t.attribute.?];
        attribute.name_end = at;
        attribute.raw_name = t.text[attribute.name_start..at];
        attribute.name = try std.ascii.allocLowerString(t.arena, attribute.raw_name);
    }

    fn tag_name_end(t: *Tokenizer, at: u32) !void {
        const tag = &t.tags.items[t.tag.?];
        tag.raw_name = t.text[t.name_start..at];
        tag.name = try std.ascii.allocLowerString(t.arena, tag.raw_name);
    }

    /// The tag's `>` at `at`: the state after it.
    fn tag_emit(t: *Tokenizer, at: u32) State {
        const index = t.tag.?;
        const tag = &t.tags.items[index];
        tag.end = at + 1;
        tag.gt = at;
        t.attribute = null;
        t.tag = null;
        if (tag.closing) return .data;
        const name = tag.name;
        const state: State = if (one_of(name, &rcdata_elements))
            .rcdata
        else if (one_of(name, &rawtext_elements))
            .rawtext
        else if (std.mem.eql(u8, name, "script"))
            .script
        else if (std.mem.eql(u8, name, "plaintext"))
            .plaintext
        else
            return .data;
        tag.content = .{ .start = at + 1, .end = none };
        if (state != .plaintext) {
            t.raw_name = name;
            t.raw_tag = index;
        }
        return state;
    }

    fn comment_new(
        t: *Tokenizer,
        start: u32,
        data_start: u32,
        kind: enum { comment, bogus, doctype },
    ) !void {
        try t.comments.append(t.arena, .{
            .start = start,
            .end = none,
            .data_start = data_start,
            .bogus = kind != .comment,
            .doctype = kind == .doctype,
        });
        t.comment = @intCast(t.comments.items.len - 1);
    }

    fn comment_emit(t: *Tokenizer, at: u32) State {
        t.comments.items[t.comment.?].end = at + 1;
        t.comment = null;
        return .data;
    }

    /// The end of raw text at `at`: `</name` and then white space, `/`
    /// or `>`.
    fn raw_end_at(t: *const Tokenizer, at: u32) bool {
        const text = t.text;
        if (at + 1 >= text.len or text[at] != '<' or text[at + 1] != '/') return false;
        const name = t.raw_name;
        const after = at + 2 + name.len;
        if (after >= text.len) return false;
        if (!std.ascii.eqlIgnoreCase(text[at + 2 .. after], name)) return false;
        const char = text[after];
        return whitespace(char) or char == '/' or char == '>';
    }

    fn mark(t: *Tokenizer, at: u32) void {
        t.coarse[at] = t.state.coarse();
    }

    /// One step at `at`: the next offset. A step that changes the state
    /// without reading the byte returns `at` (the byte is read again in
    /// the new state, as the specification's "reconsume").
    fn step(t: *Tokenizer, at: u32) !u32 {
        const text = t.text;
        const char = text[at];
        t.mark(at);
        switch (t.state) {
            .data => {
                if (char == '<') {
                    t.state = .tag_open;
                    t.coarse[at] = .tag;
                }
                return at + 1;
            },
            .tag_open => {
                if (char == '!') {
                    t.state = .markup_declaration;
                    t.coarse[at] = .comment;
                    t.coarse[at - 1] = .comment;
                    return at + 1;
                }
                if (char == '/') {
                    t.state = .end_tag_open;
                    return at + 1;
                }
                if (std.ascii.isAlphabetic(char)) {
                    try t.tag_new(at - 1, false);
                    t.name_start = at;
                    t.state = .tag_name;
                    return at;
                }
                if (char == '?') {
                    try t.comment_new(at - 1, at, .bogus);
                    t.state = .bogus_comment;
                    t.coarse[at - 1] = .comment;
                    return at;
                }
                t.state = .data;
                t.coarse[at - 1] = .text;
                return at;
            },
            .end_tag_open => {
                if (std.ascii.isAlphabetic(char)) {
                    try t.tag_new(at - 2, true);
                    t.name_start = at;
                    t.state = .tag_name;
                    return at;
                }
                if (char == '>') {
                    t.state = .data;
                    return at + 1;
                }
                try t.comment_new(at - 2, at, .bogus);
                t.state = .bogus_comment;
                return at;
            },
            .tag_name => {
                if (whitespace(char) or char == '/' or char == '>') {
                    try t.tag_name_end(at);
                    if (whitespace(char)) {
                        t.state = .before_attribute_name;
                    } else if (char == '/') {
                        t.state = .self_closing;
                    } else {
                        t.state = t.tag_emit(at);
                    }
                }
                return at + 1;
            },
            .before_attribute_name => {
                if (whitespace(char)) return at + 1;
                if (char == '/' or char == '>') {
                    t.state = .after_attribute_name;
                    return at;
                }
                try t.attribute_new(at);
                t.state = .attribute_name;
                // `=` here starts an attribute's name.
                return if (char == '=') at + 1 else at;
            },
            .attribute_name => {
                if (whitespace(char) or char == '/' or char == '>') {
                    try t.attribute_name_end(at);
                    t.state = .after_attribute_name;
                    return at;
                }
                if (char == '=') {
                    try t.attribute_name_end(at);
                    t.state = .before_attribute_value;
                }
                return at + 1;
            },
            .after_attribute_name => {
                if (whitespace(char)) return at + 1;
                if (char == '/') {
                    t.state = .self_closing;
                    return at + 1;
                }
                if (char == '=') {
                    t.state = .before_attribute_value;
                    return at + 1;
                }
                if (char == '>') {
                    t.state = t.tag_emit(at);
                    return at + 1;
                }
                try t.attribute_new(at);
                t.state = .attribute_name;
                return at;
            },
            .before_attribute_value => {
                if (whitespace(char)) return at + 1;
                const attribute = &t.attributes.items[t.attribute.?];
                if (char == '"' or char == '\'') {
                    attribute.quote = if (char == '"') .double else .single;
                    attribute.value_start = at + 1;
                    t.state = if (char == '"') .value_double_quoted else .value_single_quoted;
                    return at + 1;
                }
                attribute.quote = .unquoted;
                attribute.value_start = at;
                if (char == '>') {
                    attribute.value_end = at;
                    t.state = t.tag_emit(at);
                    return at + 1;
                }
                t.state = .value_unquoted;
                return at;
            },
            .value_double_quoted, .value_single_quoted => {
                const quote: u8 = if (t.state == .value_double_quoted) '"' else '\'';
                if (char == quote) {
                    t.attributes.items[t.attribute.?].value_end = at;
                    t.coarse[at] = .tag;
                    t.state = .after_attribute_value;
                }
                return at + 1;
            },
            .value_unquoted => {
                if (whitespace(char)) {
                    t.attributes.items[t.attribute.?].value_end = at;
                    t.coarse[at] = .tag;
                    t.state = .before_attribute_name;
                } else if (char == '>') {
                    t.attributes.items[t.attribute.?].value_end = at;
                    t.coarse[at] = .tag;
                    t.state = t.tag_emit(at);
                }
                return at + 1;
            },
            .after_attribute_value => {
                if (whitespace(char)) {
                    t.state = .before_attribute_name;
                    return at + 1;
                }
                if (char == '/') {
                    t.state = .self_closing;
                    return at + 1;
                }
                if (char == '>') {
                    t.state = t.tag_emit(at);
                    return at + 1;
                }
                t.state = .before_attribute_name;
                return at;
            },
            .self_closing => {
                if (char == '>') {
                    t.tags.items[t.tag.?].self_closing = true;
                    t.state = t.tag_emit(at);
                    return at + 1;
                }
                t.state = .before_attribute_name;
                return at;
            },
            .markup_declaration => {
                if (std.mem.startsWith(u8, text[at..], "--")) {
                    t.coarse[at] = .comment;
                    t.coarse[at + 1] = .comment;
                    try t.comment_new(at - 2, at + 2, .comment);
                    t.state = .comment_start;
                    return at + 2;
                }
                if (text.len - at >= 7 and std.ascii.eqlIgnoreCase(text[at..][0..7], "doctype")) {
                    try t.comment_new(at - 2, at, .doctype);
                    t.state = .doctype;
                    return at;
                }
                try t.comment_new(at - 2, at, .bogus);
                t.state = .bogus_comment;
                return at;
            },
            .comment_start => {
                if (char == '-') {
                    t.state = .comment_start_dash;
                    return at + 1;
                }
                if (char == '>') {
                    t.state = t.comment_emit(at);
                    return at + 1;
                }
                t.state = .comment;
                return at;
            },
            .comment_start_dash => {
                if (char == '-') {
                    t.state = .comment_end;
                    return at + 1;
                }
                if (char == '>') {
                    t.state = t.comment_emit(at);
                    return at + 1;
                }
                t.state = .comment;
                return at;
            },
            .comment => {
                if (char == '-') t.state = .comment_end_dash;
                return at + 1;
            },
            .comment_end_dash => {
                if (char == '-') {
                    t.state = .comment_end;
                    return at + 1;
                }
                t.state = .comment;
                return at;
            },
            .comment_end => {
                if (char == '>') {
                    t.state = t.comment_emit(at);
                    return at + 1;
                }
                if (char == '!') {
                    t.state = .comment_end_bang;
                    return at + 1;
                }
                if (char == '-') return at + 1;
                t.state = .comment;
                return at;
            },
            .comment_end_bang => {
                if (char == '-') {
                    t.state = .comment_end_dash;
                    return at + 1;
                }
                if (char == '>') {
                    t.state = t.comment_emit(at);
                    return at + 1;
                }
                t.state = .comment;
                return at;
            },
            .bogus_comment, .doctype => {
                if (char == '>') t.state = t.comment_emit(at);
                return at + 1;
            },
            .rcdata, .rawtext, .script => {
                if (t.raw_end_at(at)) {
                    if (t.raw_tag) |raw_tag| t.tags.items[raw_tag].content.?.end = at;
                    t.raw_tag = null;
                    t.raw_name = "";
                    t.state = .data;
                    t.coarse[at] = .text;
                    return at;
                }
                return at + 1;
            },
            .plaintext => return at + 1,
        }
    }

    /// The literal begins inside something: the synthetic tag,
    /// attribute or comment it begins inside.
    fn start_set(t: *Tokenizer, start: Start) !void {
        t.state = start.state;
        if (start.state.inside_tag()) {
            try t.tags.append(t.arena, .{
                .name = start.tag_name,
                .raw_name = start.tag_raw_name,
                .start = none,
                .end = none,
                .gt = none,
                .attributes_start = 0,
                .attributes_end = 0,
                .closing = false,
                .self_closing = false,
                .content = null,
                .synthetic = true,
            });
            t.tag = 0;
            const in_attribute = switch (start.state) {
                .value_double_quoted,
                .value_single_quoted,
                .value_unquoted,
                .attribute_name,
                .before_attribute_value,
                => true,
                else => false,
            };
            if (in_attribute) {
                const valued = start.state != .attribute_name and
                    start.state != .before_attribute_value;
                try t.attributes.append(t.arena, .{
                    .name = start.attribute_name,
                    .raw_name = start.attribute_raw_name,
                    .name_start = none,
                    .name_end = none,
                    .value_start = if (valued) 0 else none,
                    .value_end = none,
                    .quote = switch (start.state) {
                        .value_double_quoted => .double,
                        .value_single_quoted => .single,
                        .value_unquoted => .unquoted,
                        else => .none,
                    },
                    .tag = 0,
                    .synthetic = true,
                });
                t.attribute = 0;
                t.tags.items[0].attributes_end = 1;
            }
            // A tag's name the literal begins inside is the outer
            // literal's: this one adds to it nothing the build reads.
            t.name_start = 0;
        } else if (start.state == .rcdata or start.state == .rawtext or
            start.state == .script)
        {
            t.raw_name = start.tag_name;
            t.raw_tag = null;
        } else if (start.state.comment_like()) {
            try t.comment_new(none, 0, if (start.state == .bogus_comment) .bogus else .comment);
        }
    }
};

/// The markup of `text`, beginning in `start` (text when null), with
/// the holes at `holes` (in order, apart): each read as opaque.
/// Allocates in `arena`, which owns the result.
pub fn tokenize(
    arena: std.mem.Allocator,
    text: []const u8,
    start: ?Start,
    holes: []const Hole,
) !Tokens {
    assert(text.len < none);
    var t: Tokenizer = .{
        .arena = arena,
        .text = text,
        .coarse = try arena.alloc(Coarse, text.len),
    };
    if (start) |begin| try t.start_set(begin);
    const places = try arena.alloc(Place, holes.len);
    var hole_next: u32 = 0;
    var at: u32 = 0;
    while (at < text.len) {
        if (hole_next < holes.len and holes[hole_next].start == at) {
            const hole = holes[hole_next];
            assert(hole.end > hole.start);
            places[hole_next] = .{ .state = t.state, .tag = t.tag, .attribute = t.attribute };
            @memset(t.coarse[hole.start..hole.end], t.state.coarse());
            hole_next += 1;
            at = hole.end;
            continue;
        }
        // A hole's span is never stepped into.
        assert(hole_next == holes.len or holes[hole_next].start > at);
        at = try t.step(at);
    }
    assert(hole_next == holes.len);
    // A tag's name that runs to the end of the literal.
    if (t.state == .tag_name) try t.tag_name_end(@intCast(text.len));
    if (t.state == .attribute_name) try t.attribute_name_end(@intCast(text.len));
    return .{
        .coarse = t.coarse,
        .tags = t.tags.items,
        .attributes = t.attributes.items,
        .comments = t.comments.items,
        .holes = places,
        .end = .{ .state = t.state, .tag = t.tag, .attribute = t.attribute },
    };
}

/// The character references the build decodes, as the browser does:
/// any other `&name;` or one it cannot read is refused, so that the text
/// the build keys a piece on is the text the browser gives the engine.
const named_references = [_]struct { []const u8, []const u8 }{
    .{ "amp", "&" },
    .{ "lt", "<" },
    .{ "gt", ">" },
    .{ "quot", "\"" },
    .{ "apos", "'" },
    .{ "nbsp", "\u{a0}" },
};

pub const Decoded = union(enum) {
    /// The text as the browser reads it, and each byte's offset in the
    /// file (the offset of the reference it came from).
    text: struct { text: []const u8, offsets: []const u32 },
    /// The index in the text of a reference the build does not decode.
    refused: u32,
};

/// `text` with its character references decoded; `offsets` is each
/// byte's offset in the file.
pub fn decode(arena: std.mem.Allocator, text: []const u8, offsets: []const u32) !Decoded {
    assert(text.len == offsets.len);
    var out: std.ArrayListUnmanaged(u8) = .{};
    var out_offsets: std.ArrayListUnmanaged(u32) = .{};
    var at: usize = 0;
    while (at < text.len) {
        const is_reference = text[at] == '&' and at + 1 < text.len and
            (std.ascii.isAlphanumeric(text[at + 1]) or text[at + 1] == '#');
        if (!is_reference) {
            try out.append(arena, text[at]);
            try out_offsets.append(arena, offsets[at]);
            at += 1;
            continue;
        }
        const reference = reference_read(text[at..]) orelse return .{ .refused = @intCast(at) };
        var encoded: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(reference.point, &encoded) catch
            return .{ .refused = @intCast(at) };
        try out.appendSlice(arena, encoded[0..length]);
        for (0..length) |_| try out_offsets.append(arena, offsets[at]);
        at += reference.length;
    }
    return .{ .text = .{ .text = out.items, .offsets = out_offsets.items } };
}

const Reference = struct { point: u21, length: usize };

/// `&#123;`, `&#x7b;` or one of `named_references`, at the start of
/// `text`, with its `;`. Null for anything else.
fn reference_read(text: []const u8) ?Reference {
    assert(text[0] == '&');
    // The longest the build reads: `&#x10FFFF;` and `&nbsp;` fit in 12.
    const window = text[0..@min(text.len, 12)];
    const semicolon = std.mem.indexOfScalar(u8, window, ';') orelse return null;
    const body = window[1..semicolon];
    if (body.len == 0) return null;
    if (body[0] == '#') {
        const hex = body.len > 1 and (body[1] == 'x' or body[1] == 'X');
        const digits = if (hex) body[2..] else body[1..];
        if (digits.len == 0) return null;
        for (digits) |digit| {
            const valid = if (hex) std.ascii.isHex(digit) else std.ascii.isDigit(digit);
            if (!valid) return null;
        }
        const value = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return null;
        // What the browser makes of zero, a surrogate or past Unicode is
        // not the number: refused, as an unknown name is.
        if (value == 0 or value > 0x10FFFF) return null;
        if (value >= 0xD800 and value <= 0xDFFF) return null;
        return .{ .point = @intCast(value), .length = semicolon + 1 };
    }
    for (body) |char| if (!std.ascii.isAlphabetic(char)) return null;
    for (named_references) |named| {
        if (std.mem.eql(u8, body, named[0])) {
            const point = std.unicode.utf8Decode(named[1]) catch unreachable;
            return .{ .point = point, .length = semicolon + 1 };
        }
    }
    return null;
}

/// HTML's boolean attributes: a `{{ }}` there shows presence, not text.
pub fn boolean_attribute(name: []const u8) bool {
    return one_of(name, &.{
        "hidden",          "disabled", "checked",  "selected",  "readonly",    "required",
        "multiple",        "open",     "inert",    "autofocus", "novalidate",  "formnovalidate",
        "allowfullscreen", "async",    "defer",    "nomodule",  "reversed",    "ismap",
        "loop",            "muted",    "controls", "autoplay",  "playsinline", "default",
        "itemscope",
    });
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

fn tokens_of(arena: std.mem.Allocator, text: []const u8) !Tokens {
    return tokenize(arena, text, null, &.{});
}

test "client_html: tags, attributes and their values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "<p ID=\"a\" title='b c' hidden data-x=y>t</P>";
    const tokens = try tokens_of(arena.allocator(), text);
    try testing.expectEqual(@as(usize, 2), tokens.tags.len);
    const p = tokens.tags[0];
    try testing.expectEqualStrings("p", p.name);
    try testing.expect(!p.closing);
    try testing.expectEqual(@as(u32, 0), p.start);
    const attributes = tokens.tag_attributes(&p);
    try testing.expectEqual(@as(usize, 4), attributes.len);
    try testing.expectEqualStrings("id", attributes[0].name);
    try testing.expectEqualStrings("ID", attributes[0].raw_name);
    try testing.expectEqualStrings("a", text[attributes[0].value_start..attributes[0].value_end]);
    try testing.expectEqual(Quote.double, attributes[0].quote);
    try testing.expectEqual(Quote.single, attributes[1].quote);
    try testing.expectEqual(Quote.none, attributes[2].quote);
    try testing.expectEqual(Quote.unquoted, attributes[3].quote);
    try testing.expectEqualStrings("y", text[attributes[3].value_start..attributes[3].value_end]);
    try testing.expect(tokens.tags[1].closing);
    try testing.expectEqualStrings("p", tokens.tags[1].name);
    try testing.expectEqual(State.data, tokens.end.state);
    try testing.expectEqual(Coarse.text, tokens.coarse[std.mem.indexOf(u8, text, ">t<").? + 1]);
}

test "client_html: raw text, RCDATA and script end only at their end tag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "<textarea><b onclick=\"x\"></textarea >" ++
        "<style></b></style><script>a</scriptx></script>";
    const tokens = try tokens_of(arena.allocator(), text);
    var names: [8][]const u8 = undefined;
    for (tokens.tags, 0..) |tag, index| names[index] = tag.name;
    try testing.expectEqual(@as(usize, 6), tokens.tags.len);
    try testing.expectEqualStrings("textarea", names[0]);
    try testing.expectEqualStrings("textarea", names[1]);
    try testing.expectEqualStrings("style", names[2]);
    try testing.expectEqualStrings("style", names[3]);
    try testing.expectEqualStrings("script", names[4]);
    try testing.expectEqualStrings("script", names[5]);
    const textarea = tokens.tags[0];
    try testing.expectEqualStrings(
        "<b onclick=\"x\">",
        text[textarea.content.?.start..textarea.content.?.end],
    );
    try testing.expectEqualStrings(
        "a</scriptx>",
        text[tokens.tags[4].content.?.start..tokens.tags[4].content.?.end],
    );
}

test "client_html: comments, bogus comments and a doctype" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "<!DOCTYPE html><!-- a --!><b>x</b><!--><!---><?x><!k:0></n>";
    const tokens = try tokens_of(arena.allocator(), text);
    try testing.expectEqual(@as(usize, 6), tokens.comments.len);
    try testing.expect(tokens.comments[0].doctype);
    try testing.expect(!tokens.comments[1].bogus);
    try testing.expectEqual(@as(u32, 26), tokens.comments[1].end);
    // `<!-->` and `<!--->` are whole, empty comments.
    try testing.expect(tokens.comments[2].end != none);
    try testing.expect(tokens.comments[3].end != none);
    try testing.expect(tokens.comments[4].bogus);
    try testing.expect(tokens.comments[5].bogus);
    try testing.expectEqualStrings("k:", text[tokens.comments[5].data_start..][0..2]);
    try testing.expectEqual(@as(usize, 3), tokens.tags.len);
    try testing.expect(tokens.tags[2].closing);
    try testing.expectEqual(State.data, tokens.end.state);
}

test "client_html: the state at each hole, and a literal that begins inside a tag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // H stands for a hole's placeholder.
    const text = "<p HH title=\"HH\" x=HH>HH<!--HH--></p>";
    var holes: [5]Hole = undefined;
    var count: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "HH")) |found| : (at = found + 2) {
        holes[count] = .{ .start = @intCast(found), .end = @intCast(found + 2) };
        count += 1;
    }
    const tokens = try tokenize(arena.allocator(), text, null, holes[0..count]);
    try testing.expectEqual(State.before_attribute_name, tokens.holes[0].state);
    try testing.expectEqual(State.value_double_quoted, tokens.holes[1].state);
    try testing.expectEqual(State.before_attribute_value, tokens.holes[2].state);
    try testing.expectEqual(State.data, tokens.holes[3].state);
    try testing.expectEqual(State.comment_start, tokens.holes[4].state);

    const nested = try tokenize(arena.allocator(), " onclick=\"go()\"", .{
        .state = .before_attribute_name,
        .tag_name = "button",
        .tag_raw_name = "button",
    }, &.{});
    try testing.expect(nested.tags[0].synthetic);
    try testing.expectEqualStrings("button", nested.tags[0].name);
    try testing.expectEqual(@as(usize, 1), nested.attributes.len);
    try testing.expectEqualStrings("onclick", nested.attributes[0].name);
    try testing.expectEqual(State.after_attribute_value, nested.end.state);
}

test "client_html: a literal that ends inside a tag says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const open = try tokens_of(arena.allocator(), "<button id=\"b\" ");
    try testing.expectEqual(State.before_attribute_name, open.end.state);
    try testing.expectEqual(none, open.tags[0].end);
    const value = try tokens_of(arena.allocator(), "<p title=\"");
    try testing.expectEqual(State.value_double_quoted, value.end.state);
}

test "client_html: character references decoded, or refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "a &amp;&amp; b &#60; &#x3E; &nbsp;&";
    var offsets: [text.len]u32 = undefined;
    for (&offsets, 0..) |*offset, index| offset.* = @intCast(index + 100);
    const decoded = try decode(arena.allocator(), text, &offsets);
    try testing.expectEqualStrings("a && b < > \u{a0}&", decoded.text.text);
    try testing.expectEqual(decoded.text.text.len, decoded.text.offsets.len);
    try testing.expectEqual(@as(u32, 102), decoded.text.offsets[2]);
    try testing.expectEqual(@as(u32, 107), decoded.text.offsets[3]);

    const refused = try decode(arena.allocator(), "x &copy; y", offsets[0..10]);
    try testing.expectEqual(@as(u32, 2), refused.refused);
    const zero = try decode(arena.allocator(), "&#0;", offsets[0..4]);
    try testing.expectEqual(@as(u32, 0), zero.refused);
}

test "client_html: boolean attributes" {
    try testing.expect(boolean_attribute("hidden"));
    try testing.expect(boolean_attribute("checked"));
    try testing.expect(!boolean_attribute("title"));
    try testing.expect(!boolean_attribute("value"));
}
