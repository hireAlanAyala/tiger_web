//! The client build's reading of markup across literals
//! (`client_markup.zig`, through `client_build.build`): where a server
//! value lands when a page is written in pieces.
//!
//! Each event writes a random document from a tree: elements of random
//! names and of the names that matter (p, div, b, li; the raw text and
//! RCDATA elements style, xmp, noscript, textarea, title, script; svg
//! and math with children, their HTML integration points among them),
//! comments, attributes in all three quotings, handler attributes,
//! `{{ }}` in text and values, text, some of it with markup's
//! characters in it; math's annotation-xml with the encodings that make
//! it hold HTML and with others; an end tag of the svg or math inside an
//! HTML element of an integration point, which the browser ignores.
//! While it writes, it puts visitor holes
//! (`${esc(ctx.v)}`) at random places and says where each is, as the
//! browser reads the document (`Truth`): in text, in a "..." or '...'
//! value, in raw text (by its element), or anywhere else (a tag, a
//! comment, an unquoted value, right after `<`), where a visitor's
//! encoded text is markup. In svg and math every child is read as
//! markup, whatever its name, but in an integration point.
//!
//! The document is then cut at random places into literals, each
//! glued to the one before with `+` or nested in a hole of it
//! (`${ctx.c ? `...` : ``}`, its text the document's when the choice is
//! taken), and written as a handler file beside a page that writes the
//! client's syntax (sometimes alone, without it). Beside the render the
//! file holds strings that are no markup and look like the client's
//! syntax (`decoys`): SQL and commands with `on<letters>='`, and, in a
//! file alone, a mail's merge tags in `{{ }}`.
//!
//! Checked:
//! - The build returns, whatever the input: it refuses or it builds.
//! - A project that writes none of the client's syntax is refused
//!   nothing. The generator says whether it wrote any (a handler
//!   attribute; `{{ }}` alone is none): when it wrote none in a file
//!   alone, the build must find none, and when it wrote one in a tag of
//!   a page in one literal, the build must find it.
//! - No refusal is at a decoy.
//! - When the build refuses nothing, every visitor hole is where the
//!   build read it (its literal's `html.Place`, the literal read from
//!   text when it is not markup): a place a visitor's encoded text may
//!   go, and the place `Truth` says. Raw text in svg or math is read
//!   again from text, as `client_markup.zig`'s foreign check reads it.
//! - The generator's own word, against the tokenizer: outside raw text
//!   in svg and math, the tokenizer's state at a hole, read from the
//!   document's start with every hole before it filled with visitor
//!   text, is the place `Truth` says.

const std = @import("std");
const assert = std.debug.assert;
const PRNG = @import("stdx").PRNG;

const fuzz_lib = @import("fuzz_lib.zig");
const FuzzArgs = fuzz_lib.FuzzArgs;
const client_build = @import("client_build.zig");
const markup = @import("client_markup.zig");
const html = @import("client_html.zig");
const literals_reader = @import("client_literals.zig");
const diagnostic = @import("build_diagnostic.zig");
const examples_client = @import("build_diagnostic_examples_client.zig");

const log = std.log.scoped(.fuzz);

/// A document's size, about: the generator stops adding children past
/// it. Large enough for a page of a few nested elements, small enough
/// that an event takes a millisecond or two.
const document_size_max = 600;
/// The depth of elements in a document.
const element_depth_max = 5;
/// The depth of literals nested in holes: below the reader's
/// `nesting_max`.
const literal_depth_max = 5;
comptime {
    assert(literal_depth_max + 1 < literals_reader.nesting_max);
}
/// What a visitor hole's text is taken to be, to read the document as
/// the browser does: encoded text is letters, digits, space, `=`, `/`.
const visitor_text = "vv";

/// Where a place is, as the browser reads it, for a visitor's encoded
/// text.
const Place = union(enum) {
    text,
    double,
    single,
    /// The content of a raw text, RCDATA or script element, by its name.
    raw: []const u8,
    /// Anywhere else: a tag, a comment, an unquoted value, after `<`.
    markup,

    fn eql(a: Place, b: Place) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .raw => |name| std.mem.eql(u8, name, b.raw),
            else => true,
        };
    }
};

const Hole = struct {
    /// Where it is in the document's text: before the byte at `at`.
    at: u32,
    truth: Place,
    /// Inside a raw text element's name in svg or math: the tokenizer
    /// reads raw text there, the browser markup.
    foreign_raw: bool,
};

const Mode = enum { html, foreign };

/// A child of the document, from its first byte to past its last.
const Wrap = struct { start: u32, end: u32 };

/// Where a document is cut into literals: anywhere, only between tags
/// and text, or around whole children (`Generator.wraps`), each nested
/// in a hole of the literal around it, the rest glued between tags and
/// text.
const Cuts = enum { anywhere, boundaries, wraps };

const Child = enum {
    text,
    element,
    raw,
    comment,
    binding,
    hole,
    foreign_root,
    integration,
    annotation,
    stray_end,
};

const AttributeKind = enum { plain, handler, binding, hole, unquoted, bare, hole_between };

const Stats = struct {
    events: u64 = 0,
    built: u64 = 0,
    refused: u64 = 0,
    inactive: u64 = 0,
    holes_checked: u64 = 0,
    holes_raw: u64 = 0,
    holes_nested: u64 = 0,
    built_code_glued: u64 = 0,
    truth_checked: u64 = 0,
    /// Files alone with decoys and no handler: not the client's.
    inactive_decoys: u64 = 0,
    /// Files alone, in one literal, with a handler in a tag: the client's.
    active_agreed: u64 = 0,
    /// Pages built with a decoy beside them.
    built_decoys: u64 = 0,
    /// Pages built with an annotation-xml that holds HTML, and with one
    /// that does not.
    built_annotation_html: u64 = 0,
    built_annotation_foreign: u64 = 0,
    /// Pages refused for an end tag out of place in svg or math.
    refused_foreign_end: u64 = 0,
};

pub fn main(gpa: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 2_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};
    var arena_instance = std.heap.ArenaAllocator.init(gpa);
    defer arena_instance.deinit();

    while (stats.events < events_max) : (stats.events += 1) {
        _ = arena_instance.reset(.retain_capacity);
        try event(arena_instance.allocator(), &prng, &stats);
    }
    log.info("client_markup fuzz: events={d} built={d} refused={d} inactive={d} " ++
        "holes_checked={d} holes_raw={d} holes_nested={d} built_code_glued={d} " ++
        "truth_checked={d} inactive_decoys={d} active_agreed={d} built_decoys={d} " ++
        "built_annotation_html={d} built_annotation_foreign={d} refused_foreign_end={d}", .{
        stats.events,                stats.built,
        stats.refused,               stats.inactive,
        stats.holes_checked,         stats.holes_raw,
        stats.holes_nested,          stats.built_code_glued,
        stats.truth_checked,         stats.inactive_decoys,
        stats.active_agreed,         stats.built_decoys,
        stats.built_annotation_html, stats.built_annotation_foreign,
        stats.refused_foreign_end,
    });
    if (events_max >= 1_000) {
        // The events reached what they are for: pages built and refused,
        // holes of nested literals and in raw text compared.
        assert(stats.built > 0);
        assert(stats.refused > 0);
        assert(stats.holes_checked > 0);
        assert(stats.holes_raw > 0);
        assert(stats.holes_nested > 0);
        assert(stats.built_code_glued > 0);
        assert(stats.truth_checked > 0);
        assert(stats.inactive_decoys > 0);
        assert(stats.active_agreed > 0);
        assert(stats.built_decoys > 0);
    }
    if (events_max >= 20_000) {
        assert(stats.built_annotation_html > 0);
        assert(stats.built_annotation_foreign > 0);
        assert(stats.refused_foreign_end > 0);
    }
}

fn event(arena: std.mem.Allocator, prng: *PRNG, stats: *Stats) !void {
    var generator: Generator = .{
        .arena = arena,
        .prng = prng,
        .children = fuzz_lib.random_enum_weights(prng, Child),
        .attributes = fuzz_lib.random_enum_weights(prng, AttributeKind),
    };
    try generator.children_write(.html, 0);
    const document = generator.document.items;
    const holes = generator.holes.items;
    try truth_check(arena, document, holes, stats);

    const alone = prng.chance(PRNG.ratio(1, 4));
    const file = try file_write(arena, prng, &generator, alone);
    const files: []const diagnostic.File = if (alone)
        &.{.{ .path = "handlers/page.ts", .content = file.content }}
    else
        &.{ .{ .path = "handlers/page.ts", .content = file.content }, examples_client.beside };
    const sources = try arena.alloc(u16, files.len);
    for (sources, 0..) |*source, index| source.* = @intCast(index);
    var list: diagnostic.List = .{};
    const output = try client_build.build(arena, &list, .{
        .files = files,
        .sources = sources,
        .operations = &.{},
        .renders = &.{},
        .development = true,
    });
    // The generator's word on the client's syntax, against the build's:
    // a file alone that holds no handler attribute is not the client's,
    // whatever its strings look like; a page in one literal with a
    // handler in a tag is.
    if (alone and generator.handlers == 0 and output.active) {
        std.debug.print("no client syntax written, and the build found some:\n{s}\n", .{
            file.content,
        });
        @panic("client_markup fuzz: a project switched on by what is not the client's syntax");
    }
    if (alone and generator.handlers_in_tags > 0 and file.literals == 1) {
        if (!output.active) {
            std.debug.print("a handler in a tag, and the build found none:\n{s}\n", .{
                file.content,
            });
            @panic("client_markup fuzz: a handler the build did not find");
        }
        stats.active_agreed += 1;
    }
    for (list.errors_slice()) |found| {
        if (found.file != 0) continue;
        for (file.decoys) |decoy| {
            if (found.span.start < decoy.start or found.span.start >= decoy.end) continue;
            std.debug.print("refused at a string that is no markup ({s}):\n{s}\n", .{
                @tagName(found.kind), file.content,
            });
            @panic("client_markup fuzz: a refusal at a string that is not markup");
        }
    }
    if (!output.active) {
        // A project that writes none of the client's syntax is built as
        // it was: nothing refused, nothing rewritten.
        stats.inactive += 1;
        if (file.decoys_total > 0) stats.inactive_decoys += 1;
        assert(list.errors_total == 0);
        for (files, output.copies) |source, copy| assert(std.mem.eql(u8, source.content, copy));
        return;
    }
    if (list.errors_total > 0) {
        stats.refused += 1;
        for (list.errors_slice()) |found| {
            if (found.kind == .client_foreign_end_tag) {
                stats.refused_foreign_end += 1;
                break;
            }
        }
        return;
    }
    // The browser ignores the end tag, and the build cannot follow what
    // comes after one: it is refused.
    assert(generator.stray_ends == 0);
    stats.built += 1;
    if (file.decoys.len > 0) stats.built_decoys += 1;
    if (generator.annotations_html > 0) stats.built_annotation_html += 1;
    if (generator.annotations_foreign > 0) stats.built_annotation_foreign += 1;
    if (file.code_glued > 0) stats.built_code_glued += 1;
    try places_check(arena, file, holes, stats);
}

/// The generator's word against the tokenizer's, where the tokenizer
/// reads as the browser does (all but raw text in svg and math).
fn truth_check(
    arena: std.mem.Allocator,
    document: []const u8,
    holes: []const Hole,
    stats: *Stats,
) !void {
    var filled: std.ArrayListUnmanaged(u8) = .{};
    var from: u32 = 0;
    for (holes) |hole| {
        assert(hole.at >= from);
        try filled.appendSlice(arena, document[from..hole.at]);
        from = hole.at;
        if (!hole.foreign_raw) {
            const tokens = try html.tokenize(arena, filled.items, null, &.{});
            const read = place_of(tokens.end);
            if (!read.eql(hole.truth)) {
                std.debug.print("generator and tokenizer differ at {d}: {any} {any}\n{s}\n", .{
                    hole.at, hole.truth, read, document,
                });
                @panic("client_markup fuzz: the generator's place is not the tokenizer's");
            }
            stats.truth_checked += 1;
        }
        // A visitor's text where it is markup makes the rest of the
        // document something else: the build refuses it, and the
        // generator's word after it holds for the document without it.
        if (hole.truth != .markup) try filled.appendSlice(arena, visitor_text);
    }
}

/// A tokenizer's place, as a visitor's text sees it.
fn place_of(place: html.Place) Place {
    return switch (place.state) {
        .data => .text,
        .value_double_quoted => .double,
        .value_single_quoted => .single,
        // After `<`, a visitor's `/style>` ends the element.
        .rcdata, .rawtext, .script => if (place.raw_end_open) .markup else .{
            .raw = place.raw_name,
        },
        .plaintext => .{ .raw = "plaintext" },
        else => .markup,
    };
}

/// The build's places, read again from its first pass, against the
/// generator's word: called only when the build refused nothing.
fn places_check(
    arena: std.mem.Allocator,
    file: File,
    holes: []const Hole,
    stats: *Stats,
) !void {
    const read = try literals_reader.read(arena, file.content, "//");
    assert(read.failure == null);
    const pass = try markup.pass_run(arena, file.content, read.items);
    for (holes, file.hole_offsets) |hole, offset| {
        const found = hole_find(read.items, offset).?;
        const literal = &read.items[found.literal];
        assert(!pass.pieces.unread[found.literal]);
        const built = try built_place(arena, &pass, literal, found.literal, found.hole);
        stats.holes_checked += 1;
        if (literal.parent != null) stats.holes_nested += 1;
        if (hole.truth == .raw) stats.holes_raw += 1;
        if (built != .markup and built.eql(hole.truth)) continue;
        std.debug.print("a hole built {any} where the browser reads {any}:\n{s}\n", .{
            built,
            hole.truth,
            file.content,
        });
        @panic("client_markup fuzz: a visitor's text where the build did not read it");
    }
}

const Found = struct { literal: u32, hole: u32 };

fn hole_find(literals: []const literals_reader.Literal, offset: u32) ?Found {
    for (literals, 0..) |literal, literal_index| {
        for (literal.holes, 0..) |hole, hole_index| {
            if (markup.hole_span(hole).start == offset) {
                return .{ .literal = @intCast(literal_index), .hole = @intCast(hole_index) };
            }
        }
    }
    return null;
}

/// Where the build read a hole: its literal's place there, the literal
/// read from text when it is not markup; raw text in svg or math read
/// again as markup, as the foreign check reads it.
fn built_place(
    arena: std.mem.Allocator,
    pass: *const markup.Pass,
    literal: *const literals_reader.Literal,
    literal_index: u32,
    hole_index: u32,
) !Place {
    const tokens = pass.pieces.tokens[literal_index] orelse {
        // Not markup: read from text, as every top-level literal is.
        assert(literal.parent == null or pass.pieces.tokens[literal.parent.?.literal] == null);
        const holes = try arena.alloc(html.Hole, literal.holes.len);
        for (literal.holes, holes) |hole, *out| out.* = .{ .start = hole.start, .end = hole.end };
        const tokens = try html.tokenize(arena, literal.text, null, holes);
        return place_of(tokens.holes[hole_index]);
    };
    const place = tokens.holes[hole_index];
    const raw_text = place.state == .rcdata or place.state == .rawtext or place.state == .script;
    if (!raw_text) return place_of(place);
    // The raw text element it is in, in this literal: when it was
    // opened in svg or math, its content is markup.
    const at = literal.holes[hole_index].start;
    const roots = pass.pieces.foreign_roots[literal_index].?;
    var content: ?html.Content = null;
    var enclosed = false;
    for (tokens.tags, 0..) |tag, tag_index| {
        const tag_content = tag.content orelse continue;
        if (tag.synthetic or at < tag_content.start) continue;
        if (tag_content.end != html.none and at >= tag_content.end) continue;
        content = if (roots[tag_index] == null) null else tag_content;
        enclosed = true;
    }
    const inside = content orelse {
        // A literal in a hole of raw text opened in svg or math: the
        // build accepts it only when it reads the same as raw text and as
        // markup, so its holes are where that hole is.
        if (literal.parent) |parent| {
            if (!enclosed and pass.pieces.foreign_roots[parent.literal] != null) {
                const outer = &pass.literals[parent.literal];
                const outer_place =
                    try built_place(arena, pass, outer, parent.literal, parent.hole);
                if (outer_place != .markup) return outer_place;
            }
        }
        return place_of(place);
    };
    const end: u32 = if (inside.end == html.none) @intCast(literal.text.len) else inside.end;
    var holes: std.ArrayListUnmanaged(html.Hole) = .{};
    var index: ?usize = null;
    for (literal.holes) |hole| {
        if (hole.start < inside.start or hole.end > end) continue;
        if (hole.start == at) index = holes.items.len;
        try holes.append(arena, .{
            .start = hole.start - inside.start,
            .end = hole.end - inside.start,
        });
    }
    const again = try html.tokenize(arena, literal.text[inside.start..end], null, holes.items);
    return place_of(again.holes[index.?]);
}

// =====================================================================
// The document
// =====================================================================

const Generator = struct {
    const Error = error{OutOfMemory};

    arena: std.mem.Allocator,
    prng: *PRNG,
    children: PRNG.EnumWeightsType(Child),
    attributes: PRNG.EnumWeightsType(AttributeKind),
    document: std.ArrayListUnmanaged(u8) = .{},
    holes: std.ArrayListUnmanaged(Hole) = .{},
    /// Children to be written each in a literal of its own, nested in a
    /// hole of the literal around it (`Cuts.wraps`), and how many are
    /// open.
    wraps: std.ArrayListUnmanaged(Wrap) = .{},
    wraps_open: u32 = 0,
    /// The svg or math the children are in (in foreign content or in an
    /// integration point of it).
    root: []const u8 = "",
    /// Inside an element whose name is a raw text element's, opened in
    /// svg or math: the tokenizer reads raw text there, the browser
    /// markup.
    foreign_raw: bool = false,
    /// Handler attributes written, anywhere: the client's syntax, if the
    /// build reads the place as a tag. None: the document holds none.
    handlers: u32 = 0,
    /// Those written in a tag the browser and the tokenizer both read
    /// as a tag.
    handlers_in_tags: u32 = 0,
    stray_ends: u32 = 0,
    annotations_html: u32 = 0,
    annotations_foreign: u32 = 0,

    fn write(generator: *Generator, text: []const u8) Error!void {
        try generator.document.appendSlice(generator.arena, text);
    }

    fn hole(generator: *Generator, truth: Place) Error!void {
        try generator.holes.append(generator.arena, .{
            .at = @intCast(generator.document.items.len),
            .truth = truth,
            .foreign_raw = generator.foreign_raw,
        });
    }

    fn full(generator: *const Generator) bool {
        return generator.document.items.len >= document_size_max;
    }

    fn open_write(generator: *Generator, name: []const u8) Error!void {
        try generator.write("<");
        try generator.write(name);
        try generator.write(">");
    }

    fn close_write(generator: *Generator, name: []const u8) Error!void {
        try generator.write("</");
        try generator.write(name);
        try generator.write(">");
    }

    fn children_write(generator: *Generator, mode: Mode, depth: u32) Error!void {
        const count = generator.prng.int_inclusive(u32, 5);
        for (0..count) |_| {
            if (generator.full()) return;
            const child = generator.prng.enum_weighted(Child, generator.children);
            const wrap = child != .hole and generator.wraps_open < literal_depth_max and
                generator.prng.chance(PRNG.ratio(1, 4));
            const start: u32 = @intCast(generator.document.items.len);
            if (wrap) generator.wraps_open += 1;
            try generator.child_write(child, mode, depth);
            if (wrap) {
                generator.wraps_open -= 1;
                const end: u32 = @intCast(generator.document.items.len);
                if (end > start) {
                    try generator.wraps.append(generator.arena, .{ .start = start, .end = end });
                }
            }
        }
    }

    fn child_write(generator: *Generator, child: Child, mode: Mode, depth: u32) Error!void {
        const deeper = depth < element_depth_max;
        switch (child) {
            .text => try generator.text_write(),
            .binding => try generator.write("{{n}}"),
            .hole => try generator.hole(.text),
            .comment => try generator.comment_write(),
            .element => if (deeper) try generator.element_write(mode, depth),
            .raw => if (deeper) switch (mode) {
                .html => try generator.raw_write(),
                .foreign => try generator.foreign_raw_write(depth),
            },
            .foreign_root => if (deeper and mode == .html) {
                try generator.foreign_root_write(depth);
            },
            .integration => if (deeper and mode == .foreign) {
                try generator.integration_write(depth);
            },
            .annotation => if (deeper and mode == .foreign) {
                try generator.annotation_write(depth);
            },
            .stray_end => if (mode == .html and generator.root.len > 0) {
                try generator.stray_end_write();
            },
        }
    }

    /// The svg's or math's end tag inside an HTML element of an
    /// integration point: the browser ignores it (the element is one of
    /// HTML's special ones, which an end tag of another name does not
    /// close), so everything after it is where it would be without it.
    fn stray_end_write(generator: *Generator) Error!void {
        // Inside svg's title the tokenizer reads no tags.
        if (generator.foreign_raw) return;
        const names = [_][]const u8{ "div", "p", "li" };
        const name = names[generator.prng.index(&names)];
        try generator.open_write(name);
        try generator.close_write(generator.root);
        try generator.close_write(name);
        generator.stray_ends += 1;
    }

    /// annotation-xml: an HTML integration point in math when its
    /// encoding is `text/html` or `application/xhtml+xml`, in any case of
    /// letters; an element of foreign content with any other encoding,
    /// with none, and in svg.
    fn annotation_write(generator: *Generator, depth: u32) Error!void {
        assert(generator.root.len > 0);
        const encodings_html = [_][]const u8{
            "text/html", "TEXT/HTML", "application/xhtml+xml", "Application/XHTML+xml",
        };
        const encodings_foreign = [_][]const u8{
            "MathML-Content", "text/htmlx", " text/html", "application/xml", "",
        };
        const in_math = std.mem.eql(u8, generator.root, "math");
        const holds_html = generator.prng.boolean();
        const encoding = if (holds_html)
            encodings_html[generator.prng.index(&encodings_html)]
        else
            encodings_foreign[generator.prng.index(&encodings_foreign)];
        try generator.write("<annotation-xml");
        if (encoding.len > 0 or generator.prng.boolean()) {
            try generator.write(" encoding=\"");
            try generator.write(encoding);
            try generator.write("\"");
        }
        try generator.write(">");
        if (holds_html and in_math) {
            generator.annotations_html += 1;
            try generator.children_write(.html, depth + 1);
        } else {
            generator.annotations_foreign += 1;
            try generator.children_write(.foreign, depth + 1);
        }
        try generator.close_write("annotation-xml");
    }

    fn text_write(generator: *Generator) Error!void {
        const texts = [_][]const u8{ "a", "hello there", " ", "x > y", "a &amp; b", "1 < 2", "\n" };
        try generator.write(texts[generator.prng.index(&texts)]);
        // A bare `<`: a visitor's text after it is a tag.
        if (generator.prng.chance(PRNG.ratio(1, 8))) {
            try generator.write(" <");
            try generator.hole(.markup);
            try generator.write(" ");
        }
    }

    fn comment_write(generator: *Generator) Error!void {
        try generator.write("<!-- note ");
        if (generator.prng.boolean()) try generator.hole(.markup);
        try generator.write(" -->");
    }

    fn element_write(generator: *Generator, mode: Mode, depth: u32) Error!void {
        const names_html = [_][]const u8{ "p", "div", "b", "li", "span", "qa", "qbc" };
        // None on the breakout list: they would leave svg and math.
        const names_foreign = [_][]const u8{ "g", "circle", "text", "rect", "qa", "mrow" };
        const name = switch (mode) {
            .html => names_html[generator.prng.index(&names_html)],
            .foreign => names_foreign[generator.prng.index(&names_foreign)],
        };
        try generator.write("<");
        try generator.write(name);
        // A visitor's text after a tag's name: more of the name.
        if (generator.prng.chance(PRNG.ratio(1, 16))) try generator.hole(.markup);
        try generator.attributes_write();
        if (mode == .foreign and generator.prng.chance(PRNG.ratio(1, 4))) {
            try generator.write("/>");
            return;
        }
        try generator.write(">");
        try generator.children_write(mode, depth + 1);
        try generator.close_write(name);
    }

    fn attributes_write(generator: *Generator) Error!void {
        const count = generator.prng.int_inclusive(u32, 3);
        for (0..count) |_| {
            try generator.write(" ");
            const kind = generator.prng.enum_weighted(AttributeKind, generator.attributes);
            const double = generator.prng.boolean();
            switch (kind) {
                .plain => try generator.write("title=\"a <b> 'c'\""),
                .handler => {
                    try generator.write(if (double) "onclick=\"n++\"" else "oninput='n = 1'");
                    generator.handlers += 1;
                    if (!generator.foreign_raw) generator.handlers_in_tags += 1;
                },
                .binding => try generator.write(
                    if (double) "class=\"x {{n}}\"" else "value='{{n}}'",
                ),
                .hole => {
                    try generator.write(if (double) "alt=\"a " else "alt='a ");
                    try generator.hole(if (double) .double else .single);
                    try generator.write(if (double) " b\"" else " b'");
                },
                .unquoted => {
                    try generator.write("id=");
                    if (double) try generator.hole(.markup);
                    try generator.write("k");
                },
                .bare => try generator.write("hidden"),
                .hole_between => try generator.hole(.markup),
            }
        }
    }

    /// A raw text, RCDATA or script element in HTML: its content is text
    /// to the browser until its end tag, which the content never holds.
    fn raw_write(generator: *Generator) Error!void {
        const names = [_][]const u8{ "style", "xmp", "noscript", "textarea", "title", "script" };
        const name = names[generator.prng.index(&names)];
        try generator.open_write(name);
        const count = generator.prng.int_inclusive(u32, 4);
        for (0..count) |_| {
            const contents = [_][]const u8{
                "p { color: red }", "<b onclick=\"n++\">", "{{n}}", "<p title=\"", " > ",
                "a &amp; b",        "<!-- x",              "<",
            };
            const content = contents[generator.prng.index(&contents)];
            // Script data's escape states are not followed by either side.
            if (std.mem.eql(u8, name, "script") and std.mem.startsWith(u8, content, "<!")) continue;
            try generator.write(content);
            if (std.mem.indexOf(u8, content, "onclick") != null) generator.handlers += 1;
            // After `<`, a visitor's `/style>` ends the element.
            const truth: Place = if (std.mem.eql(u8, content, "<")) .markup else .{ .raw = name };
            if (generator.prng.boolean()) try generator.hole(truth);
        }
        try generator.close_write(name);
    }

    /// A raw text element's name in svg or math: an element of foreign
    /// content, whose children are markup.
    fn foreign_raw_write(generator: *Generator, depth: u32) Error!void {
        // svg's title is an integration point (`integration_write`).
        const names = [_][]const u8{ "style", "xmp", "textarea", "script", "noscript" };
        const name = names[generator.prng.index(&names)];
        try generator.open_write(name);
        const foreign_raw = generator.foreign_raw;
        generator.foreign_raw = true;
        try generator.children_write(.foreign, depth + 1);
        generator.foreign_raw = foreign_raw;
        try generator.close_write(name);
    }

    fn foreign_root_write(generator: *Generator, depth: u32) Error!void {
        const name: []const u8 = if (generator.prng.boolean()) "svg" else "math";
        try generator.open_write(name);
        const root = generator.root;
        generator.root = name;
        try generator.children_write(.foreign, depth + 1);
        generator.root = root;
        try generator.close_write(name);
    }

    /// An HTML integration point: its children are HTML.
    fn integration_write(generator: *Generator, depth: u32) Error!void {
        assert(generator.root.len > 0);
        const names_svg = [_][]const u8{ "foreignObject", "desc", "title" };
        const names_math = [_][]const u8{ "mi", "mo", "mn", "ms", "mtext" };
        const name = if (std.mem.eql(u8, generator.root, "svg"))
            names_svg[generator.prng.index(&names_svg)]
        else
            names_math[generator.prng.index(&names_math)];
        try generator.open_write(name);
        // svg's title is RCDATA to the tokenizer.
        const foreign_raw = generator.foreign_raw;
        if (std.mem.eql(u8, name, "title")) generator.foreign_raw = true;
        try generator.children_write(.html, depth + 1);
        generator.foreign_raw = foreign_raw;
        try generator.close_write(name);
    }
};

// =====================================================================
// The file
// =====================================================================

const File = struct {
    content: []const u8,
    /// Each visitor hole's `${` in the file, in the document's order.
    hole_offsets: []const u32,
    /// How many times code, not a literal, was glued between two literals.
    code_glued: u32,
    /// How many literals the document was written in.
    literals: u32,
    /// The strings beside the render that are no markup and hold no
    /// `{{ }}`: refused nothing in any project.
    decoys: []const diagnostic.Span,
    /// Those and the ones with `{{ }}`.
    decoys_total: u32,
};

const Decoys = struct { plain: []const diagnostic.Span, total: u32 };

/// Strings that are no markup and hold what a handler attribute or a
/// `{{ }}` is made of: a project is not the client's for them, and in
/// one that is they are refused nothing.
const decoys_plain = [_][]const u8{
    "const q = \"UPDATE presence SET online='1' WHERE id = ?\";\n",
    "const c = \"npm test --only='unit'\";\n",
    "const s = \"once='daily'\";\n",
    "const a = ' onclick=\"go()\"';\n",
    "const w = `SELECT * FROM t WHERE region='${ctx.r}' AND onhold=\"0\"`;\n",
};
/// A mail's merge tags: `{{ }}` for another program. In a project that
/// is the client's they are refused (they read no signal), so they are
/// written only in a file alone.
const decoys_alone = [_][]const u8{
    "const m = \"<p>Hello {{first_name}}</p><a href=\\\"{{unsubscribe_url}}\\\">x</a>\";\n",
    "const d = `<code>{{ value }}</code>`;\n",
    "const t = \"{{name}} joined {{ team }}\";\n",
};

fn decoys_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    out: *std.ArrayListUnmanaged(u8),
    alone: bool,
) !Decoys {
    var plain: std.ArrayListUnmanaged(diagnostic.Span) = .{};
    const count = prng.int_inclusive(u32, 3);
    for (0..count) |_| {
        if (alone and prng.boolean()) {
            try out.appendSlice(arena, decoys_alone[prng.index(&decoys_alone)]);
            continue;
        }
        const start: u32 = @intCast(out.items.len);
        try out.appendSlice(arena, decoys_plain[prng.index(&decoys_plain)]);
        try plain.append(arena, .{ .start = start, .end = @intCast(out.items.len) });
    }
    return .{ .plain = plain.items, .total = count };
}

/// The document cut into literals, glued with `+` or nested in a hole
/// of the one before, as a handler file's render.
fn file_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    generator: *const Generator,
    alone: bool,
) !File {
    const document = generator.document.items;
    const holes = generator.holes.items;
    var out: std.ArrayListUnmanaged(u8) = .{};
    const offsets = try arena.alloc(u32, holes.len);
    try out.appendSlice(arena, "import { esc } from \"../sdk.ts\";\n");
    if (!alone) {
        try out.appendSlice(arena, "export const signals = " ++
            "`<script type=\"kissly\">sig n = 0;</script>`;\n");
    }
    const decoys = try decoys_write(arena, prng, &out, alone);
    const render_start = out.items.len;
    try out.appendSlice(arena, "export function render(ctx) {\n  return `");
    // From a cut or two in a page to one every few bytes.
    const cut_ratio = PRNG.ratio(prng.range_inclusive(u64, 1, 100), 1000);
    // Cuts between tags and text, or around whole children, make
    // literals the build accepts more often, so that more of their holes
    // are compared.
    const cuts = prng.enum_uniform(Cuts);
    var depth: u32 = 0;
    var choices: u32 = 0;
    var code_glued: u32 = 0;
    var hole_next: usize = 0;
    var at: u32 = 0;
    while (true) {
        if (cuts == .wraps) {
            try wraps_write(arena, generator.wraps.items, at, &out, &depth, &choices);
        }
        while (hole_next < holes.len and holes[hole_next].at == at) : (hole_next += 1) {
            if (cuts == .anywhere and prng.chance(cut_ratio)) {
                try cut(arena, prng, &out, &depth, &choices, &code_glued, .any);
            }
            offsets[hole_next] = @intCast(out.items.len);
            try out.appendSlice(arena, "${esc(ctx.v)}");
        }
        if (at == document.len) break;
        const boundary = at == 0 or document[at - 1] == '>' or document[at] == '<';
        if ((boundary or cuts == .anywhere) and prng.chance(cut_ratio)) {
            const kinds: CutKinds = if (cuts == .wraps) .glue else .any;
            try cut(arena, prng, &out, &depth, &choices, &code_glued, kinds);
        }
        const char = document[at];
        assert(char != '`' and char != '\\' and char != '$');
        try out.append(arena, char);
        at += 1;
    }
    assert(hole_next == holes.len);
    while (depth > 0) : (depth -= 1) try out.appendSlice(arena, "` : ``}");
    try out.appendSlice(arena, "`;\n}\n");
    const render = out.items[render_start..];
    const literals: u32 = @intCast(1 + std.mem.count(u8, render, "` + ") +
        std.mem.count(u8, render, " ? `"));
    return .{
        .content = out.items,
        .hole_offsets = offsets,
        .code_glued = code_glued,
        .literals = literals,
        .decoys = decoys.plain,
        .decoys_total = decoys.total,
    };
}

/// At `at`, the wraps that end there close their literals, then those
/// that begin there open theirs.
fn wraps_write(
    arena: std.mem.Allocator,
    wraps: []const Wrap,
    at: u32,
    out: *std.ArrayListUnmanaged(u8),
    depth: *u32,
    choices: *u32,
) !void {
    for (wraps) |wrap| {
        if (wrap.end != at) continue;
        assert(depth.* > 0);
        try out.appendSlice(arena, "` : ``}");
        depth.* -= 1;
    }
    for (wraps) |wrap| {
        if (wrap.start != at) continue;
        try out.writer(arena).print("${{ctx.c{d} ? `", .{choices.*});
        choices.* += 1;
        depth.* += 1;
    }
}

/// One cut: the literal ends and the next is glued on with `+`, a
/// literal opens in a hole of this one, or the literal this one is in
/// a hole of goes on.
const CutKinds = enum { any, glue };

fn cut(
    arena: std.mem.Allocator,
    prng: *PRNG,
    out: *std.ArrayListUnmanaged(u8),
    depth: *u32,
    choices: *u32,
    code_glued: *u32,
    kinds: CutKinds,
) !void {
    const Cut = enum { glue, open, close };
    const kind = if (kinds == .glue) .glue else prng.enum_uniform(Cut);
    switch (kind) {
        // Code glued between two literals: the build cannot know its
        // value, so a literal after it is read from text, and the truth
        // is the page with the value empty.
        .glue => if (prng.boolean()) {
            try out.appendSlice(arena, "` + `");
        } else {
            try out.appendSlice(arena, "` + ctx.x + `");
            code_glued.* += 1;
        },
        .open => if (depth.* < literal_depth_max) {
            try out.writer(arena).print("${{ctx.c{d} ? `", .{choices.*});
            choices.* += 1;
            depth.* += 1;
        },
        .close => if (depth.* > 0) {
            try out.appendSlice(arena, "` : ``}");
            depth.* -= 1;
        },
    }
}
