//! Pages the client's build accepts, for a parser that is not the
//! build's to read (`packages/client/test/pages_test.js`, parse5).
//!
//! `client_markup_fuzz.zig` holds the build's reading of a page against
//! its generator's word and the build's own tokenizer: three readers
//! that could share a misreading of HTML, and twice did (a CDATA
//! section in an svg, raw text in a select). This fuzzer has no word of
//! its own on what a page means. It writes pages as bytes, has the
//! build read them, and writes out every page the build accepted, as
//! the file the build was given and the copy it made of it
//! (`TIGER_CLIENT_PAGES=<file>`, a JSON object a line). The test runs
//! the copy as the server would, with a visitor's value that would be
//! an attribute if it stood in a tag (`x data-k-h-click=0 y`), and
//! gives the page to parse5, an implementation of HTML's tree builder
//! the build shares no code with. No element of the tree may carry the
//! visitor's attribute, the tree may hold no marker the build did not
//! write, and no marker the build wrote may be text in it. Its first
//! runs found what neither other reader had: a string that ends in a
//! `<` written as an escape (`"\x3c"`), which the build let through as
//! data, and the next literal's server value a tag's attribute.
//!
//! A page is bytes, not a tree: fragments of markup in any order
//! (start tags of the elements whose content a browser reads its own
//! way, end tags that close nothing, void and self-closing tags,
//! halves of tags and of quoted values, CDATA sections, `<!` and `<?`,
//! comments, raw-text elements inside select, table, svg and math),
//! with visitor holes anywhere between. Half the pages follow a
//! recipe, the shape of every misreading found so far: a context, then
//! something one reader takes for the start of raw text, a comment or
//! a section and another does not, then a tag whose quoted value holds
//! the end of it, then a tag with a hole. The page is cut into
//! literals at random, as templates and as strings with escapes,
//! glued with `+` or nested in a choice, among statements that a
//! reader of the file must not take for literals: regular expressions
//! that hold a quote (after `)`, after `=`, as an argument), divisions,
//! comments.
//!
//! Half the pages are in two files: the render's, and a helper of
//! another extension it imports (`.ts`, `.mts`, `.js`, `.mjs`), which
//! the build reads by following the import. One page in eight holds no
//! signals script and no handler of the fuzzer's own: the build reads
//! it the same way. Scripts with content (`application/json`, with a
//! `src`) and holes that are a whole address, id or name are among the
//! fragments.
//!
//! Without the file, the fuzzer still checks what needs no parser: the
//! build returns, it reads every file this writes (each is TypeScript
//! that parses, and the import finds its file), and every file is one
//! whose copy the build made.

const std = @import("std");
const assert = std.debug.assert;
const PRNG = @import("stdx").PRNG;

const fuzz_lib = @import("fuzz_lib.zig");
const FuzzArgs = fuzz_lib.FuzzArgs;
const client_build = @import("client_build.zig");
const closure_reader = @import("client_closure.zig");
const diagnostic = @import("build_diagnostic.zig");

const log = std.log.scoped(.fuzz);

/// The environment variable that names the file accepted pages are
/// written to. Unset: none is written.
pub const pages_variable = "TIGER_CLIENT_PAGES";

/// The fragments of a page that follows no recipe, at most.
const fragments_max = 12;

/// The page's first literal, alone in its statement: a signals script
/// whose second signal's first value is the server's (`w`, which the
/// test makes as hostile to a script as it can), whatever the rest of
/// the page is. Its handler is no `click`: the test takes any
/// `data-k-h-click` for the visitor's.
const client_literal = "`<script type=\"kissly\">sig n = 0; sig first = ${value(w)};</script>" ++
    "<button oninput=\"n++\">{{n}}</button>`";

const names = [_][]const u8{
    "div",       "p",       "b",              "span",          "a",        "li",
    "table",     "tbody",   "tr",             "td",            "caption",  "colgroup",
    "select",    "option",  "optgroup",       "button",        "form",     "template",
    "svg",       "g",       "desc",           "foreignObject", "title",    "math",
    "mi",        "mtext",   "annotation-xml", "style",         "textarea", "xmp",
    "iframe",    "noembed", "noframes",       "noscript",      "br",       "img",
    "input",     "hr",      "head",           "body",          "html",     "frameset",
    "plaintext", "script",
};

/// What follows a tag's name, hole-free: attributes in every quoting,
/// some whose value holds what ends something else.
const attributes = [_][]const u8{
    "",
    " a=\"x\"",
    " b='y'",
    " c=z",
    " d",
    " oninput=\"n++\"",
    " title=\"{{n}}\"",
    " hidden=\"{{n > 1}}\"",
    " e=\"</xmp>\"",
    " e=\"</style>\"",
    " e=\"]]>\"",
    " e=\"-->\"",
    " e=\">\"",
    " e='<b f=\"'",
    " encoding=\"text/html\"",
    " type=\"kissly\"",
    " type=\"application/json\"",
    " type=\"module\"",
    " src=\"/assets/a.js\"",
    " href=\"/x\"",
};

/// The attributes a hole is the whole value of: an address, and the
/// names a script finds an element by.
const hole_attributes = [_][]const u8{ " href=\"", " src=\"", " id=\"", " name=\"", " action=\"" };

/// The extensions of a helper file the render's file imports: the
/// build reads each (`client_closure.zig`).
const helper_extensions = [_][]const u8{ ".ts", ".mts", ".js", ".mjs" };

/// Markup that is no tag, and halves of tags.
const specials = [_][]const u8{
    "<![CDATA[", "]]>",    "<!-- c -->", "<!--",  "-->",
    "<!x>",      "<!x ",   "<?x?>",      "<?x ",  "<!doctype html>",
    ">",         "\"",     "'",          "\">",   "'>",
    "<a b=\"",   "<a b='", "<g c=",      " d=\"", "/>",
    "<",         "</",     "&lt;",       "&amp;", "{{n}}",
    "{{n + 1}}", "text",   " ",          "\n",    "=",
    "\\",        "`",      "${",         "}",     "\\u003c",
};

/// A recipe's context: where the tree builder may read what follows
/// its own way.
const contexts = [_][]const u8{
    "",                                              "<svg>",         "<math>",
    "<select>",                                      "<table>",       "<table><tr><td>",
    "<svg><desc>",                                   "<svg><title>",  "<svg><foreignObject>",
    "<math><mi>",                                    "<math><mtext>", "<math><annotation-xml>",
    "<math><annotation-xml encoding=\"text/html\">", "<template>",    "<p>",
    "<select><option>",                              "<svg><g>",      "<noscript>",
    "<frameset>",                                    "<head>",        "<button>",
};

/// A recipe's switch and what ends it: one reader takes what is
/// between for raw text, a comment or a section, another for markup.
const Switch = struct { []const u8, []const u8 };
const switches = switches_raw ++ switches_script ++ switches_other;

const switches_raw = [_]Switch{
    .{ "<![CDATA[", "]]>" },          .{ "<![CDATA[>", "]]>" },
    .{ "<xmp>", "</xmp>" },           .{ "<style>", "</style>" },
    .{ "<textarea>", "</textarea>" }, .{ "<title>", "</title>" },
    .{ "<noscript>", "</noscript>" }, .{ "<iframe>", "</iframe>" },
    .{ "<noembed>", "</noembed>" },   .{ "<noframes>", "</noframes>" },
    .{ "<script>", "</script>" },     .{ "<plaintext>", "</plaintext>" },
};

/// Scripts with content: data, with an address, and with what changes
/// how a script's text is read.
const switches_script = [_]Switch{
    .{ "<script type=\"application/json\">", "</script>" },
    .{ "<script type=\"application/json\">{\"a\":\"<!--<script>\"}", "</script>" },
    .{ "<script type=\"application/json\"><!--", "--></script>" },
    // A comment to a reader of markup, closed by `--!>`; to a reader of
    // a script, the double escaped state, which `--!>` does not leave
    // and in which `</script>` ends nothing.
    .{ "<script type=\"application/json\"><!--<script>--!>", "</script>" },
    .{ "<script src=\"/assets/a.js\"><!--<script >--!>", "</script>" },
    .{ "<script src=\"/assets/a.js\">", "</script>" },
    .{ "<script type=\"application/json\">{\"a\":1}</script>", "" },
};

const switches_other = [_]Switch{
    .{ "<!--", "-->" },               .{ "<!--", "--!>" },
    .{ "<!x ", ">" },                 .{ "<?x ", "?>" },
    .{ "<template>", "</template>" }, .{ "<select>", "</select>" },
    .{ "<svg>", "</svg>" },           .{ "<math>", "</math>" },
    .{ "<title>", "</svg>" },         .{ "<desc>", "</desc>" },
};

/// Statements that hold no literal of the page, each valid alone at
/// the top of a function. `#` is a number that makes its name the
/// statement's own.
const statements = [_][]const u8{
    "if (v) /\"/.test(v);",
    "if (v) /'/.test(v);",
    "if (v) /`/.test(v);",
    "while (false) /\"/.test(v);",
    "const r# = /\"/g;",
    "const r# = /'[`]/;",
    "const q# = v.split(/`/);",
    "const q# = v.replace(/\\//g, \"\");",
    "const d# = 4 / 2 / 1;",
    "const d# = (4) / 2 + v.length / 2;",
    "// it's a \"comment\" with a ` in it",
    "/* \" ' ` */",
    "const o# = { a: \"x\", 'b': 1 };",
    "const e# = v === \"<p \" || v == '>';",
    "const t# = v ? `${v ? 1 : 2}` : \"\";",
};

const Piece = union(enum) {
    /// Bytes of the page.
    text: []const u8,
    /// A visitor's value: `${esc(v)}`.
    hole,
};

const Stats = struct {
    events: u64 = 0,
    accepted: u64 = 0,
    accepted_holes: u64 = 0,
    accepted_recipes: u64 = 0,
    accepted_cut: u64 = 0,
    /// With a part of the page in a file the render's file imports.
    accepted_helper: u64 = 0,
    /// With no signals script, handler or `{{ }}` of the fuzzer's own.
    accepted_plain: u64 = 0,
    refused: u64 = 0,
};

pub fn main(gpa: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse 2_000;
    var prng = PRNG.from_seed(args.seed);
    var stats: Stats = .{};
    var arena_instance = std.heap.ArenaAllocator.init(gpa);
    defer arena_instance.deinit();

    const pages: ?std.fs.File = if (std.posix.getenv(pages_variable)) |path|
        try std.fs.cwd().createFile(path, .{})
    else
        null;
    defer if (pages) |file| file.close();

    var buffered = if (pages) |file| std.io.bufferedWriter(file.writer()) else null;
    while (stats.events < events_max) : (stats.events += 1) {
        _ = arena_instance.reset(.retain_capacity);
        const accepted = try event(arena_instance.allocator(), &prng, &stats) orelse continue;
        if (buffered) |*out| {
            try std.json.stringify(.{
                .index = stats.events,
                .source = accepted.source,
                .copy = accepted.copy,
                .helper = accepted.helper,
            }, .{}, out.writer());
            try out.writer().writeByte('\n');
        }
    }
    if (buffered) |*out| try out.flush();
    log.info("client_page fuzz: events={d} accepted={d} accepted_holes={d} " ++
        "accepted_recipes={d} accepted_cut={d} accepted_helper={d} accepted_plain={d} " ++
        "refused={d}", .{
        stats.events,           stats.accepted,     stats.accepted_holes,
        stats.accepted_recipes, stats.accepted_cut, stats.accepted_helper,
        stats.accepted_plain,   stats.refused,
    });
    if (events_max >= 1_000) {
        // The events reached what they are for: pages the build takes,
        // with a visitor's value in them, by recipe and in several
        // literals; and pages it refuses.
        assert(stats.accepted_holes > 0);
        assert(stats.accepted_recipes > 0);
        assert(stats.accepted_cut > 0);
        assert(stats.accepted_helper > 0);
        assert(stats.accepted_plain > 0);
        assert(stats.refused > 0);
    }
}

/// The render's file and its copy; the helper it imports, when the page
/// is in two files.
const Accepted = struct {
    source: []const u8,
    copy: []const u8,
    helper: ?struct { path: []const u8, source: []const u8, copy: []const u8 },
};

fn event(arena: std.mem.Allocator, prng: *PRNG, stats: *Stats) !?Accepted {
    var pieces: std.ArrayListUnmanaged(Piece) = .{};
    const recipe = prng.boolean();
    if (recipe) try recipe_write(arena, prng, &pieces) else try soup_write(arena, prng, &pieces);
    var holes: u32 = 0;
    for (pieces.items) |piece| {
        if (piece == .hole) holes += 1;
    }

    const client = !prng.chance(PRNG.ratio(1, 8));
    const written = try files_write(arena, prng, pieces.items, client);
    // The project's directory, and the files the build has read: it
    // is given the render's and finds the helper by the import.
    var project = std.ArrayList(diagnostic.File).init(arena);
    try project.append(.{ .path = "handlers/page.ts", .content = written.render });
    if (written.helper) |helper| {
        try project.append(.{ .path = helper.path, .content = helper.content });
    }
    var test_tree: closure_reader.TestTree = .{ .files = project.items };
    var files = std.ArrayList(diagnostic.File).init(arena);
    try files.appendSlice(project.items);
    var list: diagnostic.List = .{};
    const closed = try client_build.build_closed(
        arena,
        &list,
        &files,
        &.{.{ .file = 0, .page = true }},
        test_tree.tree(),
        .{ .operations = &.{}, .renders = &.{}, .development = true },
        std.io.getStdErr().writer(),
    );
    for (list.errors_slice()) |found| {
        switch (found.kind) {
            .client_file_not_parsed,
            .client_literals_unreadable,
            .client_literals_too_deep,
            .client_import_not_found,
            .client_import_no_grammar,
            => {
                std.debug.print("{s} at {d}:\n{s}\n", .{
                    @tagName(found.kind), found.span.start, written.render,
                });
                @panic("client_page fuzz: a file of valid TypeScript the build did not read");
            },
            else => {},
        }
    }
    if (list.errors_total > 0) {
        stats.refused += 1;
        return null;
    }
    // Every file is one the build read, and a page's: the copy that
    // runs holds no other code.
    assert(closed.sources.len == files.items.len);
    stats.accepted += 1;
    if (holes > 0) stats.accepted_holes += 1;
    if (holes > 0 and recipe) stats.accepted_recipes += 1;
    if (holes > 0 and written.literals > 1) stats.accepted_cut += 1;
    if (written.helper != null) stats.accepted_helper += 1;
    if (!client) stats.accepted_plain += 1;
    var accepted: Accepted = .{ .source = written.render, .copy = "", .helper = null };
    for (closed.sources, closed.output.copies) |file, copy| {
        if (file == 0) {
            accepted.copy = copy;
        } else {
            const helper = written.helper.?;
            accepted.helper = .{ .path = helper.path, .source = helper.content, .copy = copy };
        }
    }
    return accepted;
}

fn pick(prng: *PRNG, comptime list: anytype) @TypeOf(list[0]) {
    return list[prng.index(&list)];
}

fn text_add(
    arena: std.mem.Allocator,
    pieces: *std.ArrayListUnmanaged(Piece),
    text: []const u8,
) !void {
    if (text.len > 0) try pieces.append(arena, .{ .text = text });
}

/// A start tag, whole: its name, attributes, sometimes a hole in a
/// quoted value or (what the build refuses) bare among them.
fn tag_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    pieces: *std.ArrayListUnmanaged(Piece),
) !void {
    try text_add(arena, pieces, "<");
    try text_add(arena, pieces, pick(prng, names));
    for (0..prng.int_inclusive(u32, 2)) |_| {
        switch (prng.int_inclusive(u32, 9)) {
            0 => {
                try text_add(arena, pieces, " h=\"");
                try pieces.append(arena, .hole);
                try text_add(arena, pieces, "\"");
            },
            1 => {
                try text_add(arena, pieces, " h='p ");
                try pieces.append(arena, .hole);
                try text_add(arena, pieces, "'");
            },
            2 => {
                try text_add(arena, pieces, pick(prng, [_][]const u8{ " ", " h=" }));
                try pieces.append(arena, .hole);
            },
            3 => {
                try text_add(arena, pieces, pick(prng, hole_attributes));
                try pieces.append(arena, .hole);
                try text_add(arena, pieces, "\"");
            },
            else => try text_add(arena, pieces, pick(prng, attributes)),
        }
    }
    try text_add(arena, pieces, pick(prng, [_][]const u8{ ">", ">", ">", "/>" }));
}

fn fragment_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    pieces: *std.ArrayListUnmanaged(Piece),
) !void {
    switch (prng.int_inclusive(u32, 9)) {
        0, 1, 2 => try tag_write(arena, prng, pieces),
        3, 4 => {
            try text_add(arena, pieces, "</");
            try text_add(arena, pieces, pick(prng, names));
            try text_add(arena, pieces, ">");
        },
        5, 6 => try pieces.append(arena, .hole),
        else => try text_add(arena, pieces, pick(prng, specials)),
    }
}

fn soup_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    pieces: *std.ArrayListUnmanaged(Piece),
) !void {
    for (0..prng.range_inclusive(u32, 1, fragments_max)) |_| {
        try fragment_write(arena, prng, pieces);
    }
}

/// A context, a switch, a tag whose quoted value holds the switch's
/// end, then a tag with a hole: in a value, or bare. Each part is
/// sometimes another fragment, so that the recipe is a centre and not a
/// list.
fn recipe_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    pieces: *std.ArrayListUnmanaged(Piece),
) !void {
    const noise = PRNG.ratio(1, 6);
    try text_add(arena, pieces, pick(prng, contexts));
    if (prng.chance(noise)) try fragment_write(arena, prng, pieces);
    const switched = pick(prng, switches);
    try text_add(arena, pieces, switched[0]);
    if (prng.chance(noise)) try fragment_write(arena, prng, pieces);
    const quote = pick(prng, [_][]const u8{ "\"", "'" });
    switch (prng.int_inclusive(u32, 7)) {
        0 => {},
        1 => try text_add(arena, pieces, "text "),
        else => {
            const opened = [_][]const u8{ "<a b=", "<option a=", "<p x=" };
            try text_add(arena, pieces, pick(prng, opened));
            try text_add(arena, pieces, quote);
        },
    }
    try text_add(arena, pieces, switched[1]);
    if (prng.chance(noise)) try fragment_write(arena, prng, pieces);
    // The tag with the hole. Where one reader took the tag before it
    // for text and the other did not, a bare hole is in a quoted value
    // to one and in the tag to the other; so is a hole in a value that
    // the same quote opens.
    switch (prng.int_inclusive(u32, 7)) {
        0, 1 => try text_add(arena, pieces, "<b "),
        2 => try text_add(arena, pieces, "<g c="),
        3, 4, 5 => {
            try text_add(arena, pieces, "<b c=");
            try text_add(arena, pieces, quote);
        },
        6 => try text_add(arena, pieces, "<u>"),
        else => {},
    }
    try pieces.append(arena, .hole);
    try text_add(arena, pieces, pick(prng, [_][]const u8{ " d=", "", " " }));
    try text_add(arena, pieces, quote);
    try text_add(arena, pieces, ">");
    if (prng.boolean()) try text_add(arena, pieces, "x</a>");
    if (prng.boolean()) try text_add(arena, pieces, quote);
    if (prng.chance(noise)) try fragment_write(arena, prng, pieces);
}

const Files = struct {
    render: []const u8,
    helper: ?struct { path: []const u8, content: []const u8 },
    /// The literals the page is in.
    literals: u32,
};

const Writer = struct {
    arena: std.mem.Allocator,
    prng: *PRNG,
    out: std.ArrayListUnmanaged(u8) = .{},
    statements: u32 = 0,

    fn statement(writer: *Writer) !void {
        const text = pick(writer.prng, statements);
        try writer.out.appendSlice(writer.arena, "  ");
        for (text) |char| {
            if (char == '#') {
                try writer.out.writer(writer.arena).print("{d}", .{writer.statements});
            } else try writer.out.append(writer.arena, char);
        }
        try writer.out.append(writer.arena, '\n');
        writer.statements += 1;
    }

    /// `pieces` cut into literals at random, each a constant `p<n>`
    /// among statements that hold none. Returns how many.
    fn body(writer: *Writer, pieces: []const Piece) !u32 {
        const out = &writer.out;
        var literals: u32 = 0;
        var index: usize = 0;
        while (index < pieces.len) {
            while (writer.prng.chance(PRNG.ratio(1, 3))) try writer.statement();
            const count = if (writer.prng.chance(PRNG.ratio(1, 3)))
                pieces.len - index
            else
                writer.prng.range_inclusive(usize, 1, pieces.len - index);
            try out.writer(writer.arena).print("  const p{d} = ", .{literals});
            try writer.literal(pieces[index..][0..count], 0);
            try out.appendSlice(writer.arena, ";\n");
            literals += 1;
            index += count;
        }
        while (writer.prng.chance(PRNG.ratio(1, 3))) try writer.statement();
        return literals;
    }

    /// A byte of the page in a literal closed by `quote`: as it is, as
    /// the escape the literal needs, or sometimes as an escape it does
    /// not need: more often where the literal ends, as a `<` there was
    /// once let through when written as one.
    fn byte(writer: *Writer, char: u8, quote: u8, next: ?u8, last: bool) !void {
        const out = writer.out.writer(writer.arena);
        const needed = char == '\\' or char == quote or char == '\n' or char == '\r' or
            (quote == '`' and char == '$' and next == '{');
        if (needed) {
            switch (char) {
                '\n' => try out.writeAll(if (quote == '`') "\n" else "\\n"),
                '\r' => try out.writeAll("\\r"),
                else => try out.print("\\{c}", .{char}),
            }
            return;
        }
        if (writer.prng.chance(if (last) PRNG.ratio(1, 4) else PRNG.ratio(1, 40))) {
            switch (writer.prng.int_inclusive(u32, 2)) {
                0 => try out.print("\\x{x:0>2}", .{char}),
                1 => try out.print("\\u{x:0>4}", .{char}),
                else => try out.print("\\u{{{x}}}", .{char}),
            }
            return;
        }
        try out.writeByte(char);
    }

    /// `pieces` as one literal: a template, or a string when it holds
    /// no hole. In a template, a run of pieces is sometimes nested in a
    /// choice that is taken.
    fn literal(writer: *Writer, pieces: []const Piece, depth: u32) !void {
        var holes = false;
        for (pieces) |piece| {
            if (piece == .hole) holes = true;
        }
        const quote: u8 = if (holes or depth > 0 or writer.prng.boolean())
            '`'
        else if (writer.prng.boolean()) '"' else '\'';
        try writer.out.append(writer.arena, quote);
        var index: usize = 0;
        while (index < pieces.len) {
            const nest = quote == '`' and depth < 2 and pieces.len > 1 and
                writer.prng.chance(PRNG.ratio(1, 16));
            if (nest) {
                const count = writer.prng.range_inclusive(usize, 1, pieces.len - index);
                try writer.out.appendSlice(writer.arena, "${c ? ");
                try writer.literal(pieces[index..][0..count], depth + 1);
                try writer.out.appendSlice(writer.arena, " : ``}");
                index += count;
                continue;
            }
            switch (pieces[index]) {
                .hole => try writer.out.appendSlice(writer.arena, "${esc(v)}"),
                .text => |text| for (text, 0..) |char, at| {
                    const next = if (at + 1 < text.len) text[at + 1] else null;
                    const last = index + 1 == pieces.len and next == null;
                    try writer.byte(char, quote, next, last);
                },
            }
            index += 1;
        }
        try writer.out.append(writer.arena, quote);
    }
};

/// The page as a handler file: the client's literal (not in a page
/// that is to hold no client syntax of the fuzzer's own), then the
/// page's pieces cut into literals at random, each a constant of its
/// own among statements that hold none, and their sum returned. Half
/// the time the last literals are in a file of another extension that
/// the render's file imports, as a function whose value ends the sum.
fn files_write(
    arena: std.mem.Allocator,
    prng: *PRNG,
    pieces: []const Piece,
    client: bool,
) !Files {
    var render: Writer = .{ .arena = arena, .prng = prng };
    var helper: Writer = .{ .arena = arena, .prng = prng };
    const helper_path: ?[]const u8 = if (prng.boolean())
        try std.mem.concat(arena, u8, &.{ "lib/part", pick(prng, helper_extensions) })
    else
        null;
    // Where the helper's part of the page begins.
    const cut = if (helper_path == null) pieces.len else prng.int_inclusive(usize, pieces.len);
    try render.out.appendSlice(arena, "import { esc, value } from \"tigerweb-node\";\n");
    if (helper_path) |path| {
        try render.out.writer(arena).print("import {{ part }} from \"../{s}\";\n", .{path});
    }
    try render.out.appendSlice(arena, "export function render(v, c, w) {\n  const s = ");
    try render.out.appendSlice(arena, if (client) client_literal else "``");
    try render.out.appendSlice(arena, ";\n");
    const render_literals = try render.body(pieces[0..cut]);
    try render.out.appendSlice(arena, "  return s");
    for (0..render_literals) |literal| try render.out.writer(arena).print(" + p{d}", .{literal});
    if (helper_path != null) try render.out.appendSlice(arena, " + part(v, c)");
    try render.out.appendSlice(arena, ";\n}\n");
    var literals = render_literals;
    if (helper_path != null) {
        try helper.out.appendSlice(arena, "import { esc } from \"tigerweb-node\";\n" ++
            "export function part(v, c) {\n");
        const helper_literals = try helper.body(pieces[cut..]);
        try helper.out.appendSlice(arena, "  return \"\"");
        for (0..helper_literals) |literal| {
            try helper.out.writer(arena).print(" + p{d}", .{literal});
        }
        try helper.out.appendSlice(arena, ";\n}\n");
        literals += helper_literals;
    }
    return .{
        .render = render.out.items,
        .helper = if (helper_path) |path| .{ .path = path, .content = helper.out.items } else null,
        .literals = literals,
    };
}
