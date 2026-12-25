//! A sidecar's handler file, as the client build reads it: its string
//! and template literals, each as the text the program makes at run
//! time, with every byte's offset in the file. What the TypeScript
//! adapter gives the client build (`client_build.zig`), as it gives the
//! SQL checks their literals: the one reader of a literal's value is
//! `annotation_sql.zig`'s (`part_decode`), so a page and a query are
//! decoded alike.
//!
//! Where a literal begins and ends, what is a hole of a template, what
//! is a regular expression or a comment and so holds no literal: none
//! of that is decided here. The file is parsed by the language's own
//! grammar (tree-sitter's TypeScript for a `.ts` file, its JavaScript
//! for a `.js` one, pinned by hash in `build.zig.zon`), and the
//! literals are the tree's `string` and `template_string` nodes, the
//! holes its `template_substitution` nodes. A file whose tree has an
//! error or a missing node is not read at all (`Failure.syntax`, at
//! the node): a reading that guessed its way past the error is how a
//! page went unseen. What the build needs of the code around a literal
//! is read off the same tree, never off the bytes beside it: the call
//! it is an argument of (`page.run`, `page.set`, a call that runs SQL, a tag
//! function), the comparison or `case` it stands in (`lone`), the
//! import it names (`specifier`), what a hole's expression is
//! (`Hole.choice`, `Hole.value`), the keys of the object given to
//! `page.run` and `page.set` (`Call.object`), and what each `return`
//! of a function gives (`Return`).
//!
//! Per literal: its value, with each `${...}` a placeholder the markup
//! reader treats as opaque (`Hole`); the offset in the file of every
//! byte of it, and of its closing delimiter; its holes' expressions;
//! whether it is tagged (its tag function receives the raw text too,
//! so it is not rewritten); whether it is the code of `page.run(code,
//! values)` (compiled apart, never markup); and the literal whose hole
//! it is in. Writing back needs one more thing of the language: a line
//! break that adds nothing to the value (`line_break`), so that a
//! rewrite keeps every line where it was.
//!
//! A string in a type (`type A = "<p>"`) is a literal to this reader,
//! and a template in one a template: neither reaches a page, and
//! reading them costs nothing.

const std = @import("std");
const assert = std.debug.assert;

const sql = @import("annotation_sql.zig");
const diagnostic = @import("build_diagnostic.zig");
const ts = @import("tree_sitter.zig");
const Span = diagnostic.Span;

/// The most templates open inside one another's holes: a page, a list
/// in it, an item of the list, an attribute of an item, with room to
/// spare. A file nested deeper is refused (`Failure.nesting`), never
/// read wrong. Bounds the recursion of the passes that follow a
/// literal into its holes.
pub const nesting_max = 16;

/// A line break in the file that adds nothing to the value of a string
/// or a template: a backslash before it. What a rewrite pads with to
/// keep the lines of a span it replaced.
pub const line_break = "\\\n";

/// The grammar a file is parsed by.
pub const Language = enum {
    typescript,
    javascript,

    /// By the file's extension: the sidecar adapter's (`.ts`, `.js`).
    pub fn of_path(path: []const u8) Language {
        if (std.mem.endsWith(u8, path, ".js")) return .javascript;
        return .typescript;
    }
};

/// A hole: a `${...}` of a template. Its placeholder in the value is
/// `name`, at `start..end`; its expression is `expression` in the file.
pub const Hole = struct {
    start: u32,
    end: u32,
    expression: Span,
    name: []const u8,
    /// The expression only chooses between literals: `c ? `a` : `b``
    /// (each side a string or a template that is not tagged), or
    /// `c && `a``, in brackets or not.
    choice: bool = false,
    /// What the expression has to do with `value`, the encoder for a
    /// script.
    value: Value = .none,

    pub const Value = enum {
        /// No call of `value` outside a template nested in it.
        none,
        /// A call of `value` somewhere in it.
        call,
        /// The whole of it is `value(<one argument>)`.
        one,
    };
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
    /// The first argument of `page.run(code, values)`.
    js_code: bool,
    /// In a call of `db.query`, `db.queryAll`, `db.execute` or
    /// `ctx.write` (`annotation_sql.zig`'s calls): SQL or the values
    /// bound to it, never markup. A literal in a hole of one is SQL
    /// too, which the markup pass follows from the parent.
    sql: bool = false,
    /// The code around it shows it never reaches a page: an operand of
    /// `===`, `!==`, `==` or `!=`, a `case` label, or the first
    /// argument of a string method that only reads it (`s.split("<")`,
    /// `methods_reading`). Anything else may be glued into a page: with
    /// `+`, in an array that is joined, by a function it is given to or
    /// returned from, through a name it is kept in.
    lone: bool = false,
    /// What a module is loaded by when the file runs: the source of an
    /// `import` or an `export ... from` (not of an `import type` or an
    /// `export type`), or the argument of `import(` or `require(`.
    specifier: bool = false,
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
        /// The file's tree has an error or a missing node, at `offset`:
        /// it does not parse, or it is written in syntax the pinned
        /// grammar does not know.
        syntax,
        /// A literal with an escape the language refuses, or one the
        /// tree and the decoder end differently.
        unreadable,
    },
    offset: u32,
};

/// A call of `page.run(...)` or `page.set(...)`, the methods of a
/// render's page whose arguments the build reads: the code of `run` and
/// the names of the values beside it, the names of the signals a render
/// sets. A call on a name other than `page` is not one: a render's page
/// is its parameter `page` (`render_page_not_named`), and a helper that
/// writes on it is given it under that name to be read.
pub const Call = struct {
    name: CallName,
    /// Its `(`.
    open: u32,
    /// Its first argument, when that is a literal: an index into
    /// `Literals.items`.
    literal: ?u32,
    /// The object the call is given: the second argument of `run`, the
    /// first of `set`.
    object: Object,
};

pub const CallName = enum { run, set };

/// The name a render's page is written on (`Call`).
pub const page_name = "page";

/// A function's `return`, or the expression an arrow's body is: what
/// the build reads of whether a render returns a value
/// (`client_render_returns_value`).
pub const Return = struct {
    /// The `return` and what it gives, or the arrow's expression, up to
    /// the end of its first line.
    span: Span,
    /// Where the body of the innermost function it is in begins, as
    /// the scan spans a function's body (`annotation_binding.Function`):
    /// past a block's `{`, or an arrow's expression's first byte.
    function_body: u32,
    value: ReturnValue,
};

pub const ReturnValue = enum {
    /// `return;`, `return undefined;` or `return void ...;`.
    none,
    /// A call: what it returns the build cannot tell, so the SDK's
    /// refusal at run time holds it.
    call,
    /// Anything else: a value.
    other,
};

pub const Object = union(enum) {
    /// `page.run(code)`: no values.
    none,
    /// An object written in place: each member a name, a string, `name:
    /// value` or a shorthand.
    keys: []const Key,
    /// Anything else there: a name, a call, an object with a spread, a
    /// computed key or a method; or more arguments than the function
    /// takes.
    other,
};

pub const Key = struct { name: []const u8, span: Span, bare: bool };

/// An import the file names: the string of an `import`, an `export
/// ... from`, an `import()` or a `require()`, never of an `import
/// type`.
pub const Import = struct {
    /// The specifier, or the call's arguments when they are not one
    /// plain string.
    span: Span,
    /// The specifier's text. Null: the file is given by something the
    /// build cannot read (a name, a template with a hole, a sum).
    text: ?[]const u8,
};

/// The selector of a placement or a removal written as one plain
/// string: `page.html(markup, { append: "#list" })` (prepend, before,
/// after alike) and `page.remove("#row")`. The build checks its syntax
/// (`client_selector.zig`); one written any other way is the browser's
/// to read at the piece's turn.
pub const Selector = struct {
    /// The string, its quotes included.
    span: Span,
    text: []const u8,
};

pub const Literals = struct {
    items: []const Literal,
    calls: []const Call,
    /// In the order they begin.
    selectors: []const Selector = &.{},
    /// In the order they begin.
    returns: []const Return = &.{},
    /// In no order.
    imports: []const Import = &.{},
    /// Why the file was not read, when it was not: `items` and `calls`
    /// are then empty.
    failure: ?Failure,
};

/// The string methods whose first argument is only read: one there is
/// data the method searches or splits by, never part of a page.
const methods_reading = [_][]const u8{
    "split", "startsWith", "endsWith", "includes", "indexOf",    "lastIndexOf",
    "match", "matchAll",   "search",   "replace",  "replaceAll",
};

/// Every string and template literal of `content`, in the order they
/// begin. Allocates in `arena`, which owns the result.
pub fn read(arena: std.mem.Allocator, content: []const u8, language: Language) !Literals {
    assert(content.len < std.math.maxInt(u32));
    const tree = ts.parse(switch (language) {
        .typescript => ts.typescript(),
        .javascript => ts.javascript(),
    }, content) orelse return error.OutOfMemory;
    defer tree.deinit();

    const failed: Literals = .{ .items = &.{}, .calls = &.{}, .failure = null };
    if (error_first(tree.root())) |offset| {
        var result = failed;
        result.failure = .{ .reason = .syntax, .offset = offset };
        return result;
    }
    var reader: Reader = .{
        .arena = arena,
        .content = content,
        .scratch_bytes = try arena.alloc(u8, content.len),
        .scratch_offsets = try arena.alloc(u32, content.len),
    };
    reader.walk(tree.root()) catch |err| switch (err) {
        error.Stop => {
            var result = failed;
            result.failure = reader.failure.?;
            return result;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    assert(reader.frames.items.len == 0);
    for (reader.literals.items) |literal| {
        if (!literal.specifier) continue;
        const plain = literal.holes.len == 0 and literal.parent == null;
        try reader.imports.append(arena, .{
            .span = literal.span,
            .text = if (plain) literal.text else null,
        });
    }
    return .{
        .items = reader.literals.items,
        .calls = reader.calls.items,
        .returns = reader.returns.items,
        .imports = reader.imports.items,
        .selectors = reader.selectors.items,
        .failure = null,
    };
}

/// Where the first error or missing node of the tree under `root`
/// begins; null when the tree has none.
fn error_first(root: ts.Node) ?u32 {
    if (!root.has_error()) return null;
    var node = root;
    // Down to the first node that is itself the error: a node "has an
    // error" when it or one under it is one.
    descend: while (true) {
        if (node.is_error() or node.missing()) return node.start();
        for (0..node.child_count()) |index| {
            const child = node.child(@intCast(index));
            if (child.has_error() or child.missing()) {
                node = child;
                continue :descend;
            }
        }
        return node.start();
    }
}

/// What the walk is inside of, innermost last. A frame is left when the
/// walk leaves the node it was entered at (`depth`).
const Frame = struct {
    depth: u32,
    what: union(enum) {
        template: Template,
        /// A hole of the template in the frame below.
        hole: Parent,
        /// A call that runs SQL.
        sql,
        /// A function, whose body begins here (`Return.function_body`).
        function: u32,
    },
};

const Template = struct {
    slot: u32,
    /// The template's node ends at `end`; its value is decoded up to
    /// `pos` so far.
    end: u32,
    pos: u32,
    text: std.ArrayListUnmanaged(u8) = .{},
    offsets: std.ArrayListUnmanaged(u32) = .{},
    holes: std.ArrayListUnmanaged(Hole) = .{},
};

const Reader = struct {
    arena: std.mem.Allocator,
    content: []const u8,
    /// In the order they begin: a template takes its place when it
    /// begins, before the literals in its holes, and its value when it
    /// ends.
    literals: std.ArrayListUnmanaged(Literal) = .{},
    calls: std.ArrayListUnmanaged(Call) = .{},
    returns: std.ArrayListUnmanaged(Return) = .{},
    imports: std.ArrayListUnmanaged(Import) = .{},
    selectors: std.ArrayListUnmanaged(Selector) = .{},
    frames: std.ArrayListUnmanaged(Frame) = .{},
    failure: ?Failure = null,
    holes_named: u32 = 0,
    templates_open: u32 = 0,
    /// A part is decoded here before it is copied out: its value is
    /// never longer than the file (an escape decodes to no more bytes
    /// than it is).
    scratch_bytes: []u8,
    scratch_offsets: []u32,

    const Error = error{ Stop, OutOfMemory };

    fn stop(reader: *Reader, reason: @FieldType(Failure, "reason"), offset: usize) Error {
        reader.failure = .{ .reason = reason, .offset = @intCast(offset) };
        return error.Stop;
    }

    /// Every node under `root`, parents before children, in the file's
    /// order. A loop and not a recursion: a tree is as deep as the code
    /// (`a + b + c + ...` is one level a term).
    fn walk(reader: *Reader, root: ts.Node) Error!void {
        var cursor = ts.Cursor.init(root);
        defer cursor.deinit();

        var depth: u32 = 0;
        while (true) {
            try reader.enter(cursor.current(), depth);
            if (cursor.child_first()) {
                depth += 1;
                continue;
            }
            while (true) {
                try reader.leave(depth);
                if (cursor.sibling_next()) break;
                if (!cursor.parent()) return;
                depth -= 1;
            }
        }
    }

    fn enter(reader: *Reader, node: ts.Node, depth: u32) Error!void {
        // A word of the language is a node of its own kind, and the
        // type `string` is one: not the literal's.
        if (!node.named()) return;
        const kind = node.kind();
        if (std.mem.eql(u8, kind, "string")) return reader.string(node);
        if (std.mem.eql(u8, kind, "template_string") or
            std.mem.eql(u8, kind, "template_literal_type"))
        {
            return reader.template_open(node, depth);
        }
        if (std.mem.eql(u8, kind, "template_substitution") or
            std.mem.eql(u8, kind, "template_type"))
        {
            return reader.hole_open(node, depth);
        }
        if (std.mem.eql(u8, kind, "call_expression")) return reader.call(node, depth);
        if (std.mem.eql(u8, kind, "return_statement")) return reader.return_read(node);
        for (function_kinds) |function_kind| {
            if (std.mem.eql(u8, kind, function_kind)) return reader.function_open(node, depth);
        }
    }

    /// A function's body opens a frame, so that a `return` in it is
    /// known to be its own and not of a function around it. An arrow
    /// whose body is an expression returns it.
    fn function_open(reader: *Reader, node: ts.Node, depth: u32) Error!void {
        const body = node.child_by_field("body") orelse return;
        const block = std.mem.eql(u8, body.kind(), "statement_block");
        const body_start = if (block) body.start() + 1 else body.start();
        try reader.frames.append(reader.arena, .{
            .depth = depth,
            .what = .{ .function = body_start },
        });
        if (block) return;
        try reader.returns.append(reader.arena, .{
            .span = reader.line_span(body),
            .function_body = body_start,
            .value = return_value(body, reader.content),
        });
    }

    /// The node's span, cut at the end of its first line.
    fn line_span(reader: *const Reader, node: ts.Node) Span {
        const start = node.start();
        const line_end = std.mem.indexOfScalarPos(u8, reader.content, start, '\n') orelse
            reader.content.len;
        return .{ .start = start, .end = @intCast(@min(node.end(), line_end)) };
    }

    fn return_read(reader: *Reader, node: ts.Node) Error!void {
        var index = reader.frames.items.len;
        const function_body = while (index > 0) {
            index -= 1;
            switch (reader.frames.items[index].what) {
                .function => |body_start| break body_start,
                .template, .hole, .sql => {},
            }
        } else return; // A `return` outside a function does not parse.
        const value: ReturnValue = for (0..node.named_count()) |child_index| {
            const child = node.named_child(@intCast(child_index));
            if (std.mem.eql(u8, child.kind(), "comment")) continue;
            break return_value(child, reader.content);
        } else .none;
        try reader.returns.append(reader.arena, .{
            .span = reader.line_span(node),
            .function_body = function_body,
            .value = value,
        });
    }

    fn leave(reader: *Reader, depth: u32) Error!void {
        while (reader.frames.items.len > 0) {
            const frame = &reader.frames.items[reader.frames.items.len - 1];
            assert(frame.depth <= depth);
            if (frame.depth != depth) return;
            switch (frame.what) {
                .template => |*template| try reader.template_close(template),
                .hole, .sql, .function => {},
            }
            _ = reader.frames.pop();
        }
    }

    /// The hole a literal that begins now is in, and whether it is in
    /// the arguments of a call that runs SQL (a hole of a template
    /// there begins code again).
    fn place(reader: *const Reader) struct { parent: ?Parent, sql: bool } {
        var index = reader.frames.items.len;
        while (index > 0) {
            index -= 1;
            switch (reader.frames.items[index].what) {
                .template, .function => {},
                .hole => |parent| return .{ .parent = parent, .sql = false },
                .sql => {
                    const parent = while (index > 0) {
                        index -= 1;
                        switch (reader.frames.items[index].what) {
                            .hole => |parent| break parent,
                            .template, .sql, .function => {},
                        }
                    } else null;
                    return .{ .parent = parent, .sql = true };
                },
            }
        }
        return .{ .parent = null, .sql = false };
    }

    /// A literal as the markup reader takes it (`normalise_line_breaks`);
    /// the code of `page.run` as the program has it, which is the table's key.
    fn normalise(reader: *Reader, literal: Literal) Error!Literal {
        if (literal.js_code) return literal;
        return normalise_line_breaks(reader.arena, literal);
    }

    /// The call whose first argument the node is, when it is one of
    /// `page.run` or `page.set`: the last call recorded, since a call is
    /// entered before its arguments and nothing is between them.
    fn call_of(reader: *const Reader, node: ts.Node) ?u32 {
        if (reader.calls.items.len == 0) return null;
        const arguments = node.parent() orelse return null;
        if (!std.mem.eql(u8, arguments.kind(), "arguments")) return null;
        const index: u32 = @intCast(reader.calls.items.len - 1);
        if (reader.calls.items[index].open != arguments.start()) return null;
        const first = argument(arguments, 0) orelse return null;
        if (first.start() != node.start()) return null;
        return index;
    }

    fn string(reader: *Reader, node: ts.Node) Error!void {
        const content = reader.content;
        const start = node.start();
        const end = node.end();
        assert(end - start >= 2);
        const quote = content[start];
        assert(quote == '"' or quote == '\'');
        const part = sql.part_decode(
            content,
            start + 1,
            end,
            quote,
            reader.scratch_bytes,
            reader.scratch_offsets,
        ) catch return reader.stop(.unreadable, start);
        if (part.substitution or part.stop != end - 1) return reader.stop(.unreadable, start);
        const index: u32 = @intCast(reader.literals.items.len);
        const call_index = reader.call_of(node);
        if (call_index) |at| reader.calls.items[at].literal = index;
        const at = reader.place();
        const around = Around.of(node, content);
        try reader.literals.append(reader.arena, try reader.normalise(.{
            .span = .{ .start = start, .end = end },
            .template = false,
            .text = try reader.arena.dupe(u8, reader.scratch_bytes[0..part.len]),
            .offsets = try reader.arena.dupe(u32, reader.scratch_offsets[0..part.len]),
            .end_offset = end - 1,
            .holes = &.{},
            .tagged = false,
            .js_code = call_index != null and reader.calls.items[call_index.?].name == .run,
            .sql = at.sql,
            .lone = around.lone,
            .specifier = around.specifier,
            .parent = at.parent,
        }));
    }

    fn template_open(reader: *Reader, node: ts.Node, depth: u32) Error!void {
        const start = node.start();
        if (reader.templates_open == nesting_max) return reader.stop(.nesting, start);
        assert(reader.content[start] == '`');
        const slot: u32 = @intCast(reader.literals.items.len);
        const call_index = reader.call_of(node);
        if (call_index) |at| reader.calls.items[at].literal = slot;
        const at = reader.place();
        const tag = Tag.of(node, reader.content);
        const around = Around.of(node, reader.content);
        try reader.literals.append(reader.arena, .{
            .span = .{ .start = start, .end = node.end() },
            .template = true,
            .text = "",
            .offsets = &.{},
            .end_offset = node.end() - 1,
            .holes = &.{},
            .tagged = tag == .tagged,
            .raw = tag == .raw,
            .js_code = call_index != null and reader.calls.items[call_index.?].name == .run,
            .sql = at.sql,
            .lone = around.lone,
            .specifier = false,
            .parent = at.parent,
        });
        try reader.frames.append(reader.arena, .{ .depth = depth, .what = .{ .template = .{
            .slot = slot,
            .end = node.end(),
            .pos = start + 1,
        } } });
        reader.templates_open += 1;
    }

    /// The template's text from where it is decoded to, up to the hole
    /// or the closing backtick the tree has at `stop`: the decoder and
    /// the tree end the part at the same byte, or the file is not read.
    fn part_read(
        reader: *Reader,
        template: *Template,
        stop_at: u32,
        substitution: bool,
    ) Error!void {
        const content = reader.content;
        const slot = &reader.literals.items[template.slot];
        const decoded = if (slot.raw) raw_part(
            content,
            template.pos,
            template.end,
            reader.scratch_bytes,
            reader.scratch_offsets,
        ) catch return reader.stop(.unreadable, slot.span.start) else sql.part_decode(
            content,
            template.pos,
            template.end,
            '`',
            reader.scratch_bytes,
            reader.scratch_offsets,
        ) catch return reader.stop(.unreadable, slot.span.start);
        if (decoded.stop != stop_at or decoded.substitution != substitution) {
            return reader.stop(.unreadable, slot.span.start);
        }
        try template.text.appendSlice(reader.arena, reader.scratch_bytes[0..decoded.len]);
        try template.offsets.appendSlice(reader.arena, reader.scratch_offsets[0..decoded.len]);
    }

    fn hole_open(reader: *Reader, node: ts.Node, depth: u32) Error!void {
        assert(reader.frames.items.len > 0);
        const frame = &reader.frames.items[reader.frames.items.len - 1];
        assert(frame.depth + 1 == depth);
        const template = &frame.what.template;
        const start = node.start();
        const end = node.end();
        assert(end - start >= 3);
        assert(reader.content[start] == '$');
        assert(reader.content[end - 1] == '}');
        try reader.part_read(template, start, true);

        // Holes are numbered in the order they open in the file.
        const name = try std.fmt.allocPrint(reader.arena, "__kh{d}__", .{reader.holes_named});
        reader.holes_named += 1;
        const name_start: u32 = @intCast(template.text.items.len);
        try template.text.appendSlice(reader.arena, name);
        // The placeholder's bytes stand where the `${` is.
        try template.offsets.appendNTimes(reader.arena, start, name.len);
        const expression = argument(node, 0);
        const hole: u32 = @intCast(template.holes.items.len);
        try template.holes.append(reader.arena, .{
            .start = name_start,
            .end = @intCast(template.text.items.len),
            .expression = .{ .start = start + 2, .end = end - 1 },
            .name = name,
            .choice = if (expression) |given| choice(given) else false,
            .value = if (expression) |given| value_whole(given, reader.content) else .none,
        });
        template.pos = end;
        const slot = template.slot;
        try reader.frames.append(reader.arena, .{
            .depth = depth,
            .what = .{ .hole = .{ .literal = slot, .hole = hole } },
        });
    }

    fn template_close(reader: *Reader, template: *Template) Error!void {
        try reader.part_read(template, template.end - 1, false);
        var literal = reader.literals.items[template.slot];
        literal.text = template.text.items;
        literal.offsets = template.offsets.items;
        literal.holes = template.holes.items;
        reader.literals.items[template.slot] = try reader.normalise(literal);
        reader.templates_open -= 1;
    }

    /// A call: one of `page.run` or `page.set` is recorded with the
    /// object it is given; one that runs SQL opens its frame; one of
    /// `value` marks the hole it is in.
    fn call(reader: *Reader, node: ts.Node, depth: u32) Error!void {
        const content = reader.content;
        const function = node.child_by_field("function") orelse return;
        const arguments = node.child_by_field("arguments") orelse return;
        if (!std.mem.eql(u8, arguments.kind(), "arguments")) return;
        if (sql_call(function, content)) {
            try reader.frames.append(reader.arena, .{ .depth = depth, .what = .sql });
            return;
        }
        const importing = std.mem.eql(u8, function.kind(), "import") or
            text_is(function, content, "identifier", "require");
        if (importing) {
            // One plain string, written as a string and nothing around
            // it, is a literal with `specifier`, found as every literal
            // is; anything else (a template, a sum, a name, a string in
            // parentheses) is no file the build names.
            const first = argument(arguments, 0);
            if (first == null or !std.mem.eql(u8, first.?.kind(), "string")) {
                try reader.imports.append(reader.arena, .{
                    .span = .{ .start = arguments.start(), .end = arguments.end() },
                    .text = null,
                });
            }
            return;
        }
        if (std.mem.eql(u8, function.kind(), "identifier")) {
            const name = content[function.start()..function.end()];
            if (std.mem.eql(u8, name, "value")) return reader.value_mark();
            return;
        }
        if (!std.mem.eql(u8, function.kind(), "member_expression")) return;
        const receiver = function.child_by_field("object") orelse return;
        const property = function.child_by_field("property") orelse return;
        if (!text_is(receiver, content, "identifier", page_name)) return;
        if (text_is(property, content, "property_identifier", "html")) {
            return reader.selector_of_place(arguments);
        }
        if (text_is(property, content, "property_identifier", "remove")) {
            const first = argument(arguments, 0) orelse return;
            return reader.selector_read(first);
        }
        const call_name: CallName = if (text_is(property, content, "property_identifier", "run"))
            .run
        else if (text_is(property, content, "property_identifier", "set"))
            .set
        else
            return;
        try reader.calls.append(reader.arena, .{
            .name = call_name,
            .open = arguments.start(),
            .literal = null,
            .object = try reader.object_of(call_name, arguments),
        });
    }

    /// The selector of `page.html(markup, { place: "..." })`: an object
    /// written in place of one member, a place's name and a string.
    fn selector_of_place(reader: *Reader, arguments: ts.Node) Error!void {
        const given_place = argument(arguments, 1) orelse return;
        if (!std.mem.eql(u8, given_place.kind(), "object")) return;
        var pair: ?ts.Node = null;
        for (0..given_place.named_count()) |index| {
            const member = given_place.named_child(@intCast(index));
            if (std.mem.eql(u8, member.kind(), "comment")) continue;
            if (pair != null or !std.mem.eql(u8, member.kind(), "pair")) return;
            pair = member;
        }
        const given = pair orelse return;
        const key = given.child_by_field("key") orelse return;
        const places = [_][]const u8{ "append", "prepend", "before", "after" };
        const named = for (places) |name| {
            if (text_is(key, reader.content, "property_identifier", name)) break true;
        } else false;
        if (!named) return;
        const value = given.child_by_field("value") orelse return;
        try reader.selector_read(value);
    }

    /// A selector written as one plain string, recorded; anything else
    /// is not read.
    fn selector_read(reader: *Reader, node: ts.Node) Error!void {
        if (!std.mem.eql(u8, node.kind(), "string")) return;
        const start = node.start();
        const decoded = sql.part_decode(
            reader.content,
            start + 1,
            node.end(),
            reader.content[start],
            reader.scratch_bytes,
            null,
        ) catch return reader.stop(.unreadable, start);
        if (decoded.substitution or decoded.stop != node.end() - 1) {
            return reader.stop(.unreadable, start);
        }
        try reader.selectors.append(reader.arena, .{
            .span = .{ .start = start, .end = node.end() },
            .text = try reader.arena.dupe(u8, reader.scratch_bytes[0..decoded.len]),
        });
    }

    /// The hole the walk is in holds a call of `value`.
    fn value_mark(reader: *Reader) void {
        var index = reader.frames.items.len;
        while (index > 0) {
            index -= 1;
            const parent = switch (reader.frames.items[index].what) {
                .hole => |parent| parent,
                .template, .sql, .function => continue,
            };
            // A hole's frame stands on its template's.
            const template = &reader.frames.items[index - 1].what.template;
            assert(template.slot == parent.literal);
            const hole = &template.holes.items[parent.hole];
            if (hole.value == .none) hole.value = .call;
            return;
        }
    }

    fn object_of(reader: *Reader, name: CallName, arguments: ts.Node) Error!Object {
        const given = switch (name) {
            .run => given: {
                if (argument(arguments, 2) != null) return .other;
                break :given argument(arguments, 1) orelse return .none;
            },
            .set => argument(arguments, 0) orelse return .other,
        };
        if (!std.mem.eql(u8, given.kind(), "object")) return .other;
        var keys: std.ArrayListUnmanaged(Key) = .{};
        for (0..given.named_count()) |index| {
            const member = given.named_child(@intCast(index));
            const kind = member.kind();
            if (std.mem.eql(u8, kind, "comment")) continue;
            if (std.mem.eql(u8, kind, "shorthand_property_identifier")) {
                try keys.append(reader.arena, reader.key_bare(member));
                continue;
            }
            if (!std.mem.eql(u8, kind, "pair")) return .other;
            const key = member.child_by_field("key") orelse return .other;
            if (std.mem.eql(u8, key.kind(), "property_identifier")) {
                try keys.append(reader.arena, reader.key_bare(key));
                continue;
            }
            if (!std.mem.eql(u8, key.kind(), "string")) return .other;
            const start = key.start();
            const decoded = sql.part_decode(
                reader.content,
                start + 1,
                key.end(),
                reader.content[start],
                reader.scratch_bytes,
                null,
            ) catch return reader.stop(.unreadable, start);
            if (decoded.stop != key.end() - 1) return reader.stop(.unreadable, start);
            try keys.append(reader.arena, .{
                .name = try reader.arena.dupe(u8, reader.scratch_bytes[0..decoded.len]),
                .span = .{ .start = start, .end = key.end() },
                .bare = false,
            });
        }
        return .{ .keys = keys.items };
    }

    fn key_bare(reader: *const Reader, node: ts.Node) Key {
        return .{
            .name = reader.content[node.start()..node.end()],
            .span = .{ .start = node.start(), .end = node.end() },
            .bare = true,
        };
    }
};

/// The argument at `index` of an `arguments` node, or the expression
/// of a hole: its named children that are no comment.
fn argument(arguments: ts.Node, index: u32) ?ts.Node {
    var seen: u32 = 0;
    for (0..arguments.named_count()) |at| {
        const child = arguments.named_child(@intCast(at));
        if (std.mem.eql(u8, child.kind(), "comment")) continue;
        if (seen == index) return child;
        seen += 1;
    }
    return null;
}

/// The kinds of node, in the pinned grammars, that are a function with a
/// body of its own (`Reader.function_open`).
const function_kinds = [_][]const u8{
    "function_declaration",           "function_expression", "function",
    "generator_function_declaration", "generator_function",  "arrow_function",
    "method_definition",
};

/// What a `return` gives, or an arrow's expression is (`ReturnValue`).
fn return_value(node: ts.Node, content: []const u8) ReturnValue {
    const kind = node.kind();
    if (std.mem.eql(u8, kind, "call_expression")) return .call;
    // The grammar's node for `undefined`, or a name when it reads one.
    if (std.mem.eql(u8, kind, "undefined")) return .none;
    if (text_is(node, content, "identifier", "undefined")) return .none;
    if (std.mem.eql(u8, kind, "unary_expression")) {
        const operator = node.child_by_field("operator") orelse return .other;
        if (std.mem.eql(u8, content[operator.start()..operator.end()], "void")) return .none;
        return .other;
    }
    if (std.mem.eql(u8, kind, "parenthesized_expression")) {
        const inner = argument(node, 0) orelse return .other;
        return return_value(inner, content);
    }
    return .other;
}

fn text_is(node: ts.Node, content: []const u8, kind: []const u8, text: []const u8) bool {
    return std.mem.eql(u8, node.kind(), kind) and
        std.mem.eql(u8, content[node.start()..node.end()], text);
}

/// `object.property`, both plain names.
fn member_is(
    node: ts.Node,
    content: []const u8,
    object: []const u8,
    properties: []const []const u8,
) bool {
    if (!std.mem.eql(u8, node.kind(), "member_expression")) return false;
    const of = node.child_by_field("object") orelse return false;
    const property = node.child_by_field("property") orelse return false;
    if (!text_is(of, content, "identifier", object)) return false;
    for (properties) |name| {
        if (text_is(property, content, "property_identifier", name)) return true;
    }
    return false;
}

/// `db.query`, `db.queryAll`, `db.execute` or `ctx.write`: a call whose
/// arguments are SQL and the values bound to it (`annotation_sql.zig`'s
/// `call_open`).
fn sql_call(function: ts.Node, content: []const u8) bool {
    return member_is(function, content, "db", &.{ "query", "queryAll", "execute" }) or
        member_is(function, content, "ctx", &.{"write"});
}

/// What stands before a template.
const Tag = enum {
    none,
    /// `String.raw`, the one tag function whose result the build knows:
    /// the text as written.
    raw,
    tagged,

    fn of(node: ts.Node, content: []const u8) Tag {
        const parent = node.parent() orelse return .none;
        if (!std.mem.eql(u8, parent.kind(), "call_expression")) return .none;
        const arguments = parent.child_by_field("arguments") orelse return .none;
        if (arguments.start() != node.start() or arguments.end() != node.end()) return .none;
        const function = parent.child_by_field("function") orelse return .tagged;
        if (parent.child_by_field("type_arguments") != null) return .tagged;
        return if (member_is(function, content, "String", &.{"raw"})) .raw else .tagged;
    }
};

/// What the code a literal stands in says of it (`Literal.lone`,
/// `Literal.specifier`).
const Around = struct {
    lone: bool = false,
    specifier: bool = false,

    fn of(node: ts.Node, content: []const u8) Around {
        const parent = node.parent() orelse return .{};
        const kind = parent.kind();
        if (std.mem.eql(u8, kind, "binary_expression")) {
            const operator = parent.child_by_field("operator") orelse return .{};
            const text = content[operator.start()..operator.end()];
            for ([_][]const u8{ "===", "!==", "==", "!=" }) |equality| {
                if (std.mem.eql(u8, text, equality)) return .{ .lone = true };
            }
            return .{};
        }
        if (std.mem.eql(u8, kind, "switch_case")) {
            const value = parent.child_by_field("value") orelse return .{};
            return .{ .lone = value.start() == node.start() and value.end() == node.end() };
        }
        if (std.mem.eql(u8, kind, "import_require_clause")) return .{ .specifier = true };
        if (std.mem.eql(u8, kind, "import_statement") or
            std.mem.eql(u8, kind, "export_statement"))
        {
            const source = parent.child_by_field("source") orelse return .{};
            if (source.start() != node.start()) return .{};
            // `import type { A } from` and `export type { A } from` load
            // nothing: their `type` is the statement's own word, where
            // a value named `type` is inside the import's clause.
            for (0..parent.child_count()) |index| {
                const child = parent.child(@intCast(index));
                if (!child.named() and std.mem.eql(u8, child.kind(), "type")) return .{};
            }
            return .{ .specifier = true };
        }
        if (!std.mem.eql(u8, kind, "arguments")) return .{};
        const first = argument(parent, 0) orelse return .{};
        if (first.start() != node.start()) return .{};
        const call = parent.parent() orelse return .{};
        if (!std.mem.eql(u8, call.kind(), "call_expression")) return .{};
        const function = call.child_by_field("function") orelse return .{};
        if (std.mem.eql(u8, function.kind(), "import")) return .{ .specifier = true };
        if (text_is(function, content, "identifier", "require")) return .{ .specifier = true };
        if (!std.mem.eql(u8, function.kind(), "member_expression")) return .{};
        const property = function.child_by_field("property") orelse return .{};
        for (methods_reading) |method| {
            if (text_is(property, content, "property_identifier", method)) return .{ .lone = true };
        }
        return .{};
    }
};

/// The expression without the brackets round it.
fn unwrapped(expression: ts.Node) ts.Node {
    var node = expression;
    while (std.mem.eql(u8, node.kind(), "parenthesized_expression")) {
        node = argument(node, 0) orelse return node;
    }
    return node;
}

/// A string, or a template that is not tagged.
fn literal_node(expression: ts.Node) bool {
    const node = unwrapped(expression);
    if (std.mem.eql(u8, node.kind(), "string")) return true;
    return std.mem.eql(u8, node.kind(), "template_string");
}

/// `Hole.choice`: `c ? <literal> : <literal>` or `c && <literal>`.
fn choice(expression: ts.Node) bool {
    const node = unwrapped(expression);
    if (std.mem.eql(u8, node.kind(), "ternary_expression")) {
        const consequence = node.child_by_field("consequence") orelse return false;
        const alternative = node.child_by_field("alternative") orelse return false;
        return literal_node(consequence) and literal_node(alternative);
    }
    if (!std.mem.eql(u8, node.kind(), "binary_expression")) return false;
    const operator = node.child_by_field("operator") orelse return false;
    if (!std.mem.eql(u8, operator.kind(), "&&")) return false;
    const right = node.child_by_field("right") orelse return false;
    return literal_node(right);
}

/// `Hole.value` of a hole whose whole expression is a call of `value`;
/// a call deeper in it is found by the walk (`value_mark`).
fn value_whole(expression: ts.Node, content: []const u8) Hole.Value {
    if (!std.mem.eql(u8, expression.kind(), "call_expression")) return .none;
    const function = expression.child_by_field("function") orelse return .none;
    if (!text_is(function, content, "identifier", "value")) return .none;
    const arguments = expression.child_by_field("arguments") orelse return .none;
    if (!std.mem.eql(u8, arguments.kind(), "arguments")) return .call;
    if (expression.child_by_field("type_arguments") != null) return .call;
    const first = argument(arguments, 0) orelse return .call;
    if (argument(arguments, 1) != null) return .call;
    if (std.mem.eql(u8, first.kind(), "spread_element")) return .call;
    return .one;
}

/// A part of a `String.raw` template, from `start` to its closing
/// backtick or a `${`, read no further than `end`: the text as written,
/// a backslash and the character after it both kept (so `\`` and `\${`
/// end nothing), CR LF and CR each a line feed. `sql.part_decode`'s
/// shape.
fn raw_part(content: []const u8, start: usize, end: usize, buffer: []u8, offsets: []u32) !sql.Part {
    assert(start <= end);
    assert(end <= content.len);
    assert(buffer.len >= content.len);
    assert(offsets.len >= content.len);
    var len: usize = 0;
    var pos = start;
    while (pos < end) {
        const char = content[pos];
        if (char == '`') return .{ .len = len, .stop = pos, .substitution = false };
        if (char == '$' and pos + 1 < end and content[pos + 1] == '{') {
            return .{ .len = len, .stop = pos, .substitution = true };
        }
        if (char == '\\' and pos + 1 < end and content[pos + 1] != '\r' and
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
        pos += if (char == '\r' and pos + 1 < end and content[pos + 1] == '\n') 2 else 1;
    }
    return error.Unclosed;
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

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

fn read_test(arena: std.mem.Allocator, content: []const u8) !Literals {
    return read(arena, content, .typescript);
}

test "client_literals: strings and templates, their values and offsets, in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "const a = 'x\\ny'; // `not`\nconst b = `<p>${f(`<i>${c}</i>`)}</p>`;";
    const literals = try read_test(arena.allocator(), content);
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

test "client_literals: the arguments of a call that runs SQL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "db.query(\"a <\" + `b ${c ? \"d\" : \"e\"}`, \"f\"); " ++
        "ctx.write([\"g\", \"h\"]); x.query(\"i\"); db.execute((\"j\"), k(\"l\"));";
    const literals = try read_test(arena.allocator(), content);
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

test "client_literals: a regular expression, a division, a tagged template, run(code)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "x = a / b / c; y = /'`/g.test(s); z = html`<p>`; page.run('run()', {});" ++
        " w = String.raw`a\\n${b}`; v = a.String.raw`c`;";
    const literals = try read_test(arena.allocator(), content);
    try testing.expect(literals.failure == null);
    try testing.expectEqual(@as(usize, 4), literals.items.len);
    try testing.expect(literals.items[0].tagged);
    try testing.expect(!literals.items[0].js_code);
    try testing.expect(literals.items[1].js_code);
    try testing.expectEqualStrings("run()", literals.items[1].text);
    try testing.expect(literals.items[2].raw);
    try testing.expect(!literals.items[2].tagged);
    try testing.expectEqualStrings("a\\n__kh0__", literals.items[2].text);
    try testing.expect(literals.items[3].tagged);
    try testing.expect(!literals.items[3].raw);
}

test "client_literals: what is a regular expression is the grammar's to say" {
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
        const literals = try read_test(arena.allocator(), content);
        try testing.expect(literals.failure == null);
        try testing.expectEqual(@as(usize, 1), literals.items.len);
        try testing.expectEqualStrings("x", literals.items[0].text);
    }
    // Each `/` begins a regular expression, whose quote opens no
    // string: after an operator, and after the `)` of an `if`, a
    // `while` or a `for`, where a reader that goes by the token before
    // takes it for a division.
    const expressions = [_][]const u8{
        "ok = !/'/.test(s);",
        "ok = a != /'/.source;",
        "function f() { return !/'/.test(s); }",
        "if (v) /\"/.test(v);",
        "while (v) /'/.test(v);",
        "for (;;) /`/.test(v);",
    };
    for (expressions) |content| {
        const literals = try read_test(arena.allocator(), content);
        try testing.expect(literals.failure == null);
        try testing.expectEqual(@as(usize, 0), literals.items.len);
    }
}

test "client_literals: the code around a literal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content =
        \\import a from "./a";
        \\import type { B } from "./b";
        \\import type from "./c";
        \\export { d } from "./d";
        \\export type { E } from "./e";
        \\const f = await import("./f");
        \\const g = require("./g");
        \\if (x === "h" || "i" != x) {}
        \\switch (x) { case "j": break; }
        \\const k = s.split("k").includes("l", "m");
        \\const n = "n" + f("o");
    ;
    const literals = try read_test(arena.allocator(), content);
    try testing.expect(literals.failure == null);
    const expected = [_]struct { []const u8, enum { none, lone, specifier } }{
        .{ "./a", .specifier }, .{ "./b", .none }, .{ "./c", .specifier },
        .{ "./d", .specifier }, .{ "./e", .none }, .{ "./f", .specifier },
        .{ "./g", .specifier }, .{ "h", .lone },   .{ "i", .lone },
        .{ "j", .lone },        .{ "k", .lone },   .{ "l", .lone },
        .{ "m", .none },        .{ "n", .none },   .{ "o", .none },
    };
    try testing.expectEqual(expected.len, literals.items.len);
    for (expected, literals.items) |want, literal| {
        try testing.expectEqualStrings(want[0], literal.text);
        try testing.expectEqual(want[1] == .lone, literal.lone);
        try testing.expectEqual(want[1] == .specifier, literal.specifier);
    }
}

test "client_literals: what a hole's expression is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "const t = `${a ? `b` : \"\"}${(a && ` c`)}${a ? b : `d`}${a || `e`}" ++
        "${value(f)}${value(f, g)}${\"\" + value(h)}${value(...i)}${`${value(j)}`}${k}`;";
    const literals = try read_test(arena.allocator(), content);
    try testing.expect(literals.failure == null);
    const holes = literals.items[0].holes;
    const expected = [_]struct { bool, Hole.Value }{
        .{ true, .none },  .{ true, .none },  .{ false, .none }, .{ false, .none },
        .{ false, .one },  .{ false, .call }, .{ false, .call }, .{ false, .call },
        .{ false, .none }, .{ false, .none },
    };
    try testing.expectEqual(expected.len, holes.len);
    for (expected, holes) |want, hole| {
        try testing.expectEqual(want[0], hole.choice);
        try testing.expectEqual(want[1], hole.value);
    }
}

test "client_literals: the object page.run and page.set are given" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content = "page.run('a()'); page.run('b()', { c, d: 1, /* e */ 'f': g(`,`), });" ++
        " page.run('h()', i); page.run('j()', { ...k }); page.run('l()', {}, m);" ++
        " page.set({ n: /}/, o }); page.set(p); page.run(q); x.run('r'); js('r2()');" ++
        " page.run('s()', { t() {} }); page.run('u()', { [v]: 1 }); page.html('w');";
    const literals = try read_test(arena.allocator(), content);
    try testing.expect(literals.failure == null);
    const calls = literals.calls;
    try testing.expectEqual(@as(usize, 10), calls.len);
    try testing.expect(calls[0].object == .none);
    try testing.expectEqualStrings("a()", literals.items[calls[0].literal.?].text);
    try testing.expectEqual(@as(usize, 3), calls[1].object.keys.len);
    try testing.expectEqualStrings("c", calls[1].object.keys[0].name);
    try testing.expectEqualStrings("d", calls[1].object.keys[1].name);
    try testing.expectEqualStrings("f", calls[1].object.keys[2].name);
    try testing.expect(calls[1].object.keys[0].bare);
    try testing.expect(!calls[1].object.keys[2].bare);
    try testing.expect(calls[2].object == .other);
    try testing.expect(calls[3].object == .other);
    try testing.expect(calls[4].object == .other);
    try testing.expect(calls[0].name == .run);
    try testing.expect(calls[5].name == .set);
    try testing.expectEqual(@as(usize, 2), calls[5].object.keys.len);
    try testing.expectEqualStrings("o", calls[5].object.keys[1].name);
    try testing.expect(calls[6].object == .other);
    try testing.expect(calls[7].literal == null);
    try testing.expect(calls[8].object == .other);
    try testing.expect(calls[9].object == .other);
    try testing.expectEqual(content[calls[1].open], '(');
}

test "client_literals: a function's returns, each with the body it is in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content =
        \\function a(ctx, page) { if (x) return; return "a"; }
        \\const b = (ctx, page) => `b`;
        \\const c = (ctx, page) => page.html("c");
        \\function d() { const e = rows.map((r) => { return r.f; }); return undefined; }
        \\function g() { return void h(); return (i()); return /* j */ k; }
    ;
    const literals = try read_test(arena.allocator(), content);
    try testing.expect(literals.failure == null);
    const returns = literals.returns;
    const expected = [_]struct { []const u8, ReturnValue, []const u8 }{
        .{ "return;", .none, " if (x)" },
        .{ "return \"a\";", .other, " if (x)" },
        .{ "`b`", .other, "`b`" },
        .{ "page.html(\"c\")", .call, "page.html" },
        .{ "return r.f;", .other, " return r.f" },
        .{ "return undefined;", .none, " const e" },
        .{ "return void h();", .none, " return void" },
        .{ "return (i());", .call, " return void" },
        .{ "return /* j */ k;", .other, " return void" },
    };
    try testing.expectEqual(expected.len, returns.len);
    for (expected, returns) |want, got| {
        try testing.expectEqualStrings(want[0], content[got.span.start..got.span.end]);
        try testing.expectEqual(want[1], got.value);
        try testing.expect(std.mem.startsWith(u8, content[got.function_body..], want[2]));
    }
}

test "client_literals: the selectors of placements and removals written as strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const content =
        \\page.html(m, { append: "#list" }); page.html(m, { after: '.a > b' });
        \\page.remove("#r\x31"); page.remove(id); page.html(m, { before: `#t` });
        \\page.html(m, { prepend: x }); page.html(m, { append: "#a", before: "#b" });
        \\page.html(m, { inside: "#c" }); other.remove("#d"); page.html("#e");
    ;
    const literals = try read_test(arena.allocator(), content);
    try testing.expect(literals.failure == null);
    const expected = [_]struct { []const u8, []const u8 }{
        .{ "\"#list\"", "#list" },
        .{ "'.a > b'", ".a > b" },
        .{ "\"#r\\x31\"", "#r1" },
    };
    try testing.expectEqual(expected.len, literals.selectors.len);
    for (expected, literals.selectors) |want, got| {
        try testing.expectEqualStrings(want[0], content[got.span.start..got.span.end]);
        try testing.expectEqualStrings(want[1], got.text);
    }
}

test "client_literals: CR LF is LF; types; a JavaScript file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const crlf = try read_test(arena.allocator(), "const a = 'a\\r\\nb';");
    try testing.expectEqualStrings("a\nb", crlf.items[0].text);

    const types = try read_test(
        arena.allocator(),
        "type A = \"a\" | `b${C}`; const d = <D>(e: D) => e as unknown as \"f\";",
    );
    try testing.expect(types.failure == null);
    try testing.expectEqual(@as(usize, 3), types.items.len);
    try testing.expectEqualStrings("b__kh0__", types.items[1].text);

    // A type is no JavaScript.
    const typed = "const a: string = `b`;";
    try testing.expect((try read_test(arena.allocator(), typed)).failure == null);
    const script = try read(arena.allocator(), typed, .javascript);
    try testing.expect(script.failure.?.reason == .syntax);
    const plain = try read(arena.allocator(), "const a = `b`;", .javascript);
    try testing.expectEqualStrings("b", plain.items[0].text);
}

test "client_literals: a file that does not parse is not read; nesting past the bound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const unclosed = try read_test(arena.allocator(), "a = `x`; b = 'y;\nc = `z`;");
    try testing.expect(unclosed.failure.?.reason == .syntax);
    try testing.expectEqual(@as(usize, 0), unclosed.items.len);

    const broken = "const a = `<p>`;\nconst b = ) => 1;\n";
    const stray = try read_test(arena.allocator(), broken);
    try testing.expect(stray.failure.?.reason == .syntax);
    const at: u32 = @intCast(std.mem.indexOf(u8, broken, ")").?);
    try testing.expectEqual(at, stray.failure.?.offset);

    var deep: std.ArrayListUnmanaged(u8) = .{};
    try deep.appendSlice(arena.allocator(), "a = ");
    for (0..nesting_max + 1) |_| try deep.appendSlice(arena.allocator(), "`${");
    try deep.appendSlice(arena.allocator(), "1");
    for (0..nesting_max + 1) |_| try deep.appendSlice(arena.allocator(), "}`");
    const nested = try read_test(arena.allocator(), deep.items);
    try testing.expect(nested.failure.?.reason == .nesting);
}
