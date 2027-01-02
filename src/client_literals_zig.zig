//! A Zig action's file, as the client build reads it: what
//! `client_literals.zig` finds in a TypeScript file, found in a Zig one.
//! The compiler of a page's client code (`client_markup.zig`,
//! `client_build.zig`) is one for both. Working, not official: the one
//! project built so is the replay's (`adapter_scan.zig`).
//!
//! The file is parsed by the language's own parser (`std.zig.Ast`), and
//! every string of it is a literal, `"..."` and `\\` alike, wherever it
//! stands but in a `test` block, which is in no program: of one only its
//! imports are read. A file that does not parse is not read
//! (`Failure.syntax`).
//!
//! Zig prints a value into text by a format, so a hole is a placeholder,
//! `{s}`, of a string that is the format of a print (`print_of` lists the
//! calls). The format is followed from the call to a string written there,
//! to a `const` of the same file or of another of the project's that the
//! file imports (`files_link`), and through `a ++ b` of those. A format
//! is read as the text the print writes: `{{` is one `{`, one more escape
//! of the string. In any other string a brace is a brace; what a print
//! would take for a placeholder is told (`Literal.placeholders`), and the
//! compiler refuses it in markup: the value it stands for would be put in
//! the page with its place not checked.
//!
//! What a string is not here: its `tagged` is false and its function
//! returns no value to refuse (`Literals.returns`), as Zig has no tag
//! functions and a render's type is `void`.

const std = @import("std");
const assert = std.debug.assert;
const Ast = std.zig.Ast;
const Node = Ast.Node;

const diagnostic = @import("build_diagnostic.zig");
const literals = @import("client_literals.zig");
const Span = diagnostic.Span;
const Hole = literals.Hole;
const Literal = literals.Literal;
const Literals = literals.Literals;

/// The most `++`, names, brackets and strings followed from one print for
/// its format: far more than a page is put together from. A count and not
/// a depth, as a `const` that is another twice, which is a third twice,
/// doubles at each. What is past it is a part the build does not know,
/// never one read wrong. Bounds `format_follow`'s recursion too, a name
/// that is its own value among it.
const format_steps_max = 1024;

/// How a rewrite keeps the lines of a `\\` string. A line break between two
/// of its lines is part of the text, so none can be left in it; the string
/// is ended there instead, and joined to one of the rest of its text:
///
///     (\\<p>
///
///     ++ \\</p>
///     )
///
/// In brackets, as what stands beside the string was written of all of it.
const line_break = "\n";
const line_resume = "++ \\\\";

/// `Literal.encoder` of every string: the adapter's encoder
/// (`packages/zig/src/signal.zig`), from the module only the build's own
/// code names. What it returns writes itself, whatever the placeholder it
/// stands at says, so the format stays as it was. An `@import` is an
/// expression in Zig: nothing is brought into the file first.
const encoder: literals.Encoder = .{
    .before = "@import(\"build_only\").signal_value((",
    .between = "), \"",
    .after = "\")",
};

const words_arguments = "its values are not written at the call, `.{ ... }`";
const words_fewer = "the call gives it fewer values than its text takes";
const words_format = "a part of its text is written where the build does not follow it";
const words_other_file = "its text is in another file than the print";

/// Every string of `content`, a literal whose hole holds another before
/// that one, else in the order they begin. Allocates in `arena`, which
/// owns the result. Of a file alone: what it imports is not known.
pub fn read(arena: std.mem.Allocator, content: []const u8) error{OutOfMemory}!Literals {
    const reader = switch (try file_open(arena, content)) {
        .reader => |reader| reader,
        .failed => |literals_none| return literals_none,
    };
    try files_link(&.{reader});
    return reader.result.?;
}

pub const Opened = union(enum) {
    reader: *Reader,
    /// The file was not read.
    failed: Literals,
};

/// The first half of `read`: the file by itself, and what it imports
/// (`Reader.imports`). The caller finds those files, opens them, tells the
/// reader (`Reader.neighbours`) and links them all.
pub fn file_open(arena: std.mem.Allocator, content: []const u8) error{OutOfMemory}!Opened {
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, try arena.dupeZ(u8, content), .zig);
    if (tree.errors.len > 0) {
        const first = tree.errors[0];
        // What is missing after a token is said at the token's last byte.
        const past = tree.errorOffset(first) - @intFromBool(first.token_is_prev);
        const offset = tree.tokens.items(.start)[first.token] + past;
        var said: std.ArrayListUnmanaged(u8) = .{};
        try said.appendSlice(arena, "Zig's compiler says: ");
        try tree.renderError(first, said.writer(arena));
        return .{ .failed = failed(.{
            .reason = .syntax,
            .offset = @min(offset, @as(u32, @intCast(content.len))),
            .said = said.items,
        }) };
    }
    const reader = try arena.create(Reader);
    reader.* = .{ .arena = arena, .content = content, .tree = tree };
    reader.file_read() catch |err| switch (err) {
        error.Stop => return .{ .failed = reader.stopped() },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .reader = reader };
}

/// The other half: each print's format is followed to its strings,
/// whichever of the files they are in, before the strings of any are read
/// as formats or text. Every file of `readers` has its `result` then.
pub fn files_link(readers: []const *Reader) error{OutOfMemory}!void {
    for (readers) |reader| assert(reader.result == null);
    for (readers) |reader| try reader.formats_follow();
    for (readers) |reader| try reader.formats_read();
    for (readers) |reader| {
        for (reader.prints.items, reader.pieces) |print, *found| {
            try reader.arguments_read(print, found);
        }
    }
    for (readers) |reader| {
        reader.result = reader.finished() catch |err| switch (err) {
            error.Stop => reader.stopped(),
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
}

fn failed(failure: literals.Failure) Literals {
    return .{
        .items = &.{},
        .calls = &.{},
        .failure = failure,
    };
}

/// A string as it is read, before the literals are put in their order.
const Item = struct {
    node: Node.Index,
    literal: Literal,
    /// Of a format: its placeholders, one for each hole.
    specs: []const Spec = &.{},
    /// Of a format: every brace of it is one of a pair or a placeholder's.
    /// Else it is only a part, cut inside one.
    whole: bool = true,
};

/// A placeholder of a format, by what it says beside "the next argument".
const Spec = struct {
    /// Between its braces.
    text: []const u8,

    /// It takes its argument, or a width, by a number or a name.
    fn named(spec: Spec) bool {
        if (spec.text.len == 0) return false;
        return std.ascii.isDigit(spec.text[0]) or
            std.mem.indexOfScalar(u8, spec.text, '[') != null;
    }

    /// One a signal's value may stand at: nothing it says is lost when
    /// the build encodes the value.
    fn plain(spec: Spec) bool {
        for ([_][]const u8{ "", "s", "d", "any" }) |text| {
            if (std.mem.eql(u8, spec.text, text)) return true;
        }
        return false;
    }
};

/// A call that prints: its format, and the values.
const Print = struct {
    format: Node.Index,
    arguments: Node.Index,
    /// To a log, never to a page.
    log: bool,
};

/// The strings a print's format is put together from, in its order.
const Pieces = struct {
    items: std.ArrayListUnmanaged(Piece) = .{},
    /// Every part of it was found.
    whole: bool = true,
    steps: u32 = 0,
};

/// A string, by the file it is in.
const Piece = struct {
    reader: *Reader,
    index: u32,

    fn item(piece: Piece) *Item {
        return &piece.reader.items.items[piece.index];
    }
};

/// A file that one imports, by the path it writes.
pub const Neighbour = struct { specifier: []const u8, reader: *Reader };

/// The expression a print is given for a hole, for the literals in it.
const Given = struct { span: Span, parent: literals.Parent };

pub const Reader = struct {
    /// The project's files this one imports, but for those that were not
    /// read: given before `files_link`.
    neighbours: []const Neighbour = &.{},
    /// In the order of their nodes.
    imports: std.ArrayListUnmanaged(literals.Import) = .{},
    /// What `files_link` made of the file.
    result: ?Literals = null,

    // The rest is this file's own.
    arena: std.mem.Allocator,
    content: []const u8,
    tree: *const Ast,
    failure: ?literals.Failure = null,
    /// In the order they begin.
    items: std.ArrayListUnmanaged(Item) = .{},
    of_node: std.AutoHashMapUnmanaged(Node.Index, u32) = .{},
    calls: std.ArrayListUnmanaged(literals.Call) = .{},
    selectors: std.ArrayListUnmanaged(literals.Selector) = .{},
    prints: std.ArrayListUnmanaged(Print) = .{},
    /// Of each print, in their order (`formats_follow`).
    pieces: []Pieces = &.{},
    given: std.ArrayListUnmanaged(Given) = .{},
    /// The file's `test` blocks, in its order.
    tests: std.ArrayListUnmanaged(Span) = .{},
    /// The calls that run SQL.
    sql: std.ArrayListUnmanaged(Span) = .{},
    holes_named: u32 = 0,

    const Error = error{ Stop, OutOfMemory };

    fn stop(
        reader: *Reader,
        reason: @FieldType(literals.Failure, "reason"),
        offset: usize,
    ) Error {
        reader.failure = .{ .reason = reason, .offset = @intCast(offset) };
        return error.Stop;
    }

    fn stopped(reader: *const Reader) Literals {
        return failed(reader.failure.?);
    }

    fn file_read(reader: *Reader) Error!void {
        try reader.tests_read();
        try reader.strings_read();
        const tags = reader.tree.nodes.items(.tag);
        for (0..tags.len) |index| {
            const node: Node.Index = @intCast(index);
            var buffer: [1]Node.Index = undefined;
            if (reader.tree.fullCall(&buffer, node)) |call| {
                if (!reader.in_test(node)) try reader.call_read(node, call);
            } else switch (tags[node]) {
                .builtin_call_two, .builtin_call_two_comma => try reader.builtin_read(node),
                else => {},
            }
        }
    }

    fn formats_follow(reader: *Reader) error{OutOfMemory}!void {
        reader.pieces = try reader.arena.alloc(Pieces, reader.prints.items.len);
        for (reader.prints.items, reader.pieces) |print, *found| {
            found.* = .{};
            try reader.format_follow(print.format, found);
            for (found.items.items) |piece| {
                const literal = &piece.item().literal;
                literal.format = .print;
                literal.lone = literal.lone or print.log;
            }
        }
    }

    fn formats_read(reader: *Reader) error{OutOfMemory}!void {
        for (reader.items.items) |*item| {
            if (item.literal.format == .print) {
                try reader.format_read(item);
            } else {
                item.literal.placeholders = try placeholders_of(reader.arena, item.literal.text);
            }
        }
    }

    fn finished(reader: *Reader) Error!Literals {
        try reader.places_read();
        // The nodes are not in the file's order.
        std.mem.sort(literals.Call, reader.calls.items, {}, struct {
            fn less(_: void, a: literals.Call, b: literals.Call) bool {
                return a.open < b.open;
            }
        }.less);
        std.mem.sort(literals.Selector, reader.selectors.items, {}, struct {
            fn less(_: void, a: literals.Selector, b: literals.Selector) bool {
                return a.span.start < b.span.start;
            }
        }.less);
        return reader.ordered();
    }

    fn text_of(reader: *const Reader, token: Ast.TokenIndex) []const u8 {
        return reader.tree.tokenSlice(token);
    }

    fn token_span(reader: *const Reader, token: Ast.TokenIndex) Span {
        const start = reader.tree.tokens.items(.start)[token];
        return .{ .start = start, .end = start + @as(u32, @intCast(reader.text_of(token).len)) };
    }

    fn span_of(reader: *const Reader, node: Node.Index) Span {
        return .{
            .start = reader.token_span(reader.tree.firstToken(node)).start,
            .end = reader.token_span(reader.tree.lastToken(node)).end,
        };
    }

    // -----------------------------------------------------------------
    // The strings
    // -----------------------------------------------------------------

    fn tests_read(reader: *Reader) Error!void {
        for (reader.tree.nodes.items(.tag), 0..) |tag, index| {
            if (tag != .test_decl) continue;
            try reader.tests.append(reader.arena, reader.span_of(@intCast(index)));
        }
    }

    fn in_test(reader: *const Reader, node: Node.Index) bool {
        const start = reader.token_span(reader.tree.firstToken(node)).start;
        for (reader.tests.items) |block| {
            if (start >= block.start and start < block.end) return true;
        }
        return false;
    }

    /// Whether the string is what an `@import` names.
    fn imported(reader: *const Reader, node: Node.Index) bool {
        const first = reader.tree.firstToken(node);
        if (first < 2) return false;
        return std.mem.eql(u8, reader.text_of(first - 2), "@import");
    }

    fn strings_read(reader: *Reader) Error!void {
        for (reader.tree.nodes.items(.tag), 0..) |tag, index| {
            const node: Node.Index = @intCast(index);
            switch (tag) {
                .string_literal, .multiline_string_literal => {},
                else => continue,
            }
            if (reader.in_test(node) and !reader.imported(node)) continue;
            const literal = switch (tag) {
                .string_literal => try reader.string_read(node),
                .multiline_string_literal => try reader.lines_read(node),
                else => unreachable,
            };
            try reader.items.append(reader.arena, .{ .node = node, .literal = literal });
        }
        std.mem.sort(Item, reader.items.items, {}, struct {
            fn less(_: void, a: Item, b: Item) bool {
                return a.literal.span.start < b.literal.span.start;
            }
        }.less);
        for (reader.items.items, 0..) |item, index| {
            try reader.of_node.put(reader.arena, item.node, @intCast(index));
        }
    }

    /// `"..."`, its escapes read. The compiler refuses an escape it does
    /// not know, so none is dropped in silence: the browser is given what
    /// is written, and no backslash is refused (`backslash_before`).
    fn string_read(reader: *Reader, node: Node.Index) Error!Literal {
        const span = reader.token_span(reader.tree.nodes.items(.main_token)[node]);
        const bytes = reader.content[span.start..span.end];
        assert(bytes.len >= 2);
        assert(bytes[0] == '"' and bytes[bytes.len - 1] == '"');
        var text: std.ArrayListUnmanaged(u8) = .{};
        var offsets: std.ArrayListUnmanaged(u32) = .{};
        var at: usize = 1;
        while (at < bytes.len - 1) {
            const start = at;
            if (bytes[at] != '\\') {
                at += 1;
                try text.append(reader.arena, bytes[start]);
            } else switch (std.zig.string_literal.parseEscapeSequence(bytes, &at)) {
                .success => |point| if (bytes[start + 1] == 'u') {
                    var encoded: [4]u8 = undefined;
                    const size = std.unicode.utf8Encode(point, &encoded) catch
                        return reader.stop(.unreadable, span.start);
                    try text.appendSlice(reader.arena, encoded[0..size]);
                } else try text.append(reader.arena, @intCast(point)),
                .failure => return reader.stop(.unreadable, span.start),
            }
            const offset = span.start + @as(u32, @intCast(start));
            const written = text.items.len - offsets.items.len;
            try offsets.appendNTimes(reader.arena, offset, written);
        }
        if (at != bytes.len - 1) return reader.stop(.unreadable, span.start);
        return literal_of(span, span.end - 1, text.items, offsets.items, null);
    }

    /// A string of `\\` lines: each line as it is, a line break between
    /// two. Nothing in it is an escape.
    fn lines_read(reader: *Reader, node: Node.Index) Error!Literal {
        const data = reader.tree.nodes.items(.data)[node];
        var text: std.ArrayListUnmanaged(u8) = .{};
        var offsets: std.ArrayListUnmanaged(u32) = .{};
        var end: u32 = undefined;
        for (data.lhs..data.rhs + 1) |index| {
            const token: Ast.TokenIndex = @intCast(index);
            const span = reader.token_span(token);
            const line = std.mem.trimRight(u8, reader.text_of(token), "\r\n");
            assert(std.mem.startsWith(u8, line, "\\\\"));
            if (token > data.lhs) {
                try text.append(reader.arena, '\n');
                try offsets.append(reader.arena, end);
            }
            for (line[2..], span.start + 2..) |byte, offset| {
                try text.append(reader.arena, byte);
                try offsets.append(reader.arena, @intCast(offset));
            }
            end = span.start + @as(u32, @intCast(line.len));
        }
        const start = reader.token_span(data.lhs).start;
        return literal_of(
            .{ .start = start, .end = end },
            end,
            text.items,
            offsets.items,
            if (data.rhs > data.lhs) reader.brackets_of(start, end) else null,
        );
    }

    /// Where the brackets of a string of lines go: what is after its last
    /// line is on a line below it.
    fn brackets_of(reader: *const Reader, start: u32, end: u32) Span {
        const below = std.mem.indexOfScalarPos(u8, reader.content, end, '\n') orelse
            reader.content.len - 1;
        return .{ .start = start, .end = @intCast(below + 1) };
    }

    // -----------------------------------------------------------------
    // The calls
    // -----------------------------------------------------------------

    /// A call by its last name, and the name before that one: `a.b.print`
    /// is `print` on `b`.
    const Callee = struct { name: []const u8, on: ?[]const u8 };

    fn callee_of(reader: *const Reader, function: Node.Index) ?Callee {
        const tree = reader.tree;
        const main_token = tree.nodes.items(.main_token);
        switch (tree.nodes.items(.tag)[function]) {
            .identifier => return .{ .name = reader.text_of(main_token[function]), .on = null },
            .field_access => {
                const data = tree.nodes.items(.data)[function];
                return .{
                    .name = reader.text_of(data.rhs),
                    .on = switch (tree.nodes.items(.tag)[data.lhs]) {
                        .identifier => reader.text_of(main_token[data.lhs]),
                        .field_access => reader.text_of(tree.nodes.items(.data)[data.lhs].rhs),
                        else => "",
                    },
                };
            },
            else => return null,
        }
    }

    fn call_read(reader: *Reader, node: Node.Index, call: Ast.full.Call) Error!void {
        const callee = reader.callee_of(call.ast.fn_expr) orelse return;
        const given = call.ast.params;
        if (print_of(callee, given)) |print| return reader.prints.append(reader.arena, print);
        if (reader.sql_call(callee)) return reader.sql.append(reader.arena, reader.span_of(node));
        reader.lone_mark(callee, given);
        const on = callee.on orelse return;
        if (!std.mem.eql(u8, on, literals.page_name)) return;
        if (std.mem.eql(u8, callee.name, "html") and given.len == 2) {
            return reader.selector_of_place(given[1]);
        }
        if (std.mem.eql(u8, callee.name, "remove") and given.len == 1) {
            return reader.selector_read(given[0]);
        }
        const name = std.meta.stringToEnum(literals.CallName, callee.name) orelse return;
        var literal: ?u32 = null;
        if (name == .run and given.len > 0) {
            // The code of a `const` of the file is as fixed as one written
            // at the call.
            var pieces: Pieces = .{};
            try reader.format_follow(given[0], &pieces);
            if (pieces.whole and pieces.items.items.len == 1) {
                const piece = pieces.items.items[0];
                // No file knows another yet.
                assert(piece.reader == reader);
                literal = piece.index;
            }
        }
        if (literal) |index| reader.items.items[index].literal.js_code = true;
        const values: ?Node.Index = switch (name) {
            .run => if (given.len == 2) given[1] else null,
            .sig => if (given.len == 1) given[0] else null,
        };
        try reader.calls.append(reader.arena, .{
            .name = name,
            .open = reader.token_span(call.ast.lparen).start,
            .literal = literal,
            .object = object: {
                if (values) |object| break :object try reader.object_of(object);
                break :object if (name == .run and given.len == 1) .none else .other;
            },
        });
    }

    /// The calls of the standard library that print, by their names and
    /// how many arguments they take: `std.fmt`'s, and any writer's
    /// `print`, whose writer the build cannot tell from another thing with
    /// a method of that name and shape.
    fn print_of(callee: Callee, given: []const Node.Index) ?Print {
        const on = callee.on orelse "";
        const eql = std.mem.eql;
        const log = eql(u8, on, "log") or eql(u8, on, "debug");
        const place: usize = place: {
            for ([_][]const u8{ "bufPrint", "bufPrintZ", "allocPrint", "allocPrintZ" }) |name| {
                if (eql(u8, callee.name, name)) break :place 1;
            }
            if (eql(u8, callee.name, "format") and eql(u8, on, "fmt")) break :place 1;
            if (eql(u8, callee.name, "comptimePrint")) break :place 0;
            if (eql(u8, callee.name, "print") and callee.on != null) break :place 0;
            if (eql(u8, on, "debug") and eql(u8, callee.name, "panic")) break :place 0;
            for ([_][]const u8{ "err", "warn", "info", "debug" }) |name| {
                if (eql(u8, on, "log") and eql(u8, callee.name, name)) break :place 0;
            }
            return null;
        };
        if (given.len != place + 2) return null;
        return .{ .format = given[place], .arguments = given[place + 1], .log = log };
    }

    /// `query`, `query_all` and `execute` of what a phase is given for
    /// its SQL: a parameter of the type `Storage` or `Db`, or one that has
    /// the name every action gives it.
    fn sql_call(reader: *const Reader, callee: Callee) bool {
        const on = callee.on orelse return false;
        const names = [_][]const u8{ "query", "query_all", "execute" };
        const runs = for (names) |name| {
            if (std.mem.eql(u8, callee.name, name)) break true;
        } else false;
        if (!runs or on.len == 0) return false;
        if (std.mem.eql(u8, on, "storage") or std.mem.eql(u8, on, "db")) return true;
        const tags = reader.tree.tokens.items(.tag);
        for (tags[0 .. tags.len - 1], 0..) |tag, index| {
            if (tag != .identifier or tags[index + 1] != .colon) continue;
            if (!std.mem.eql(u8, reader.text_of(@intCast(index)), on)) continue;
            // `*t.Storage`: the type's last name.
            var last: ?Ast.TokenIndex = null;
            for (tags[index + 2 ..], index + 2..) |part, at| switch (part) {
                .asterisk, .keyword_const, .period => {},
                .identifier => last = @intCast(at),
                else => break,
            };
            const name = reader.text_of(last orelse continue);
            if (std.mem.eql(u8, name, "Storage") or std.mem.eql(u8, name, "Db")) return true;
        }
        return false;
    }

    /// The strings a function of `std.mem` or `std.ascii` only looks for
    /// or compares with (`Literal.lone`): never the text it looks in when
    /// it gives a part of that back.
    fn lone_mark(reader: *Reader, callee: Callee, given: []const Node.Index) void {
        const on = callee.on orelse return;
        if (!std.mem.eql(u8, on, "mem") and !std.mem.eql(u8, on, "ascii")) return;
        const compares = [_][]const u8{
            "eql",        "eqlIgnoreCase",     "startsWith", "startsWithIgnoreCase",
            "order",      "endsWith",          "count",      "endsWithIgnoreCase",
            "indexOf",    "indexOfIgnoreCase", "indexOfPos", "containsAtLeast",
            "indexOfAny", "lastIndexOf",
        };
        for (compares) |name| {
            if (!std.mem.eql(u8, callee.name, name)) continue;
            for (given) |argument| reader.lone_set(argument);
            return;
        }
        for ([_][]const u8{ "split", "tokenize", "trim" }) |name| {
            if (!std.mem.startsWith(u8, callee.name, name) or given.len != 3) continue;
            reader.lone_set(given[2]);
            return;
        }
    }

    fn lone_set(reader: *Reader, node: Node.Index) void {
        const index = reader.of_node.get(node) orelse return;
        reader.items.items[index].literal.lone = true;
    }

    fn builtin_read(reader: *Reader, node: Node.Index) Error!void {
        const tree = reader.tree;
        const token = tree.nodes.items(.main_token)[node];
        if (!std.mem.eql(u8, reader.text_of(token), "@import")) return;
        const first = tree.nodes.items(.data)[node].lhs;
        if (first == 0) return;
        // The compiler takes nothing there but a string.
        const index = reader.of_node.get(first) orelse return;
        const literal = &reader.items.items[index].literal;
        literal.specifier = true;
        try reader.imports.append(reader.arena, .{ .span = literal.span, .text = literal.text });
    }

    /// The object `.{ .name = value }`, by its names.
    fn object_of(reader: *Reader, node: Node.Index) Error!literals.Object {
        var buffer: [2]Node.Index = undefined;
        const object = reader.tree.fullStructInit(&buffer, node) orelse return .other;
        if (object.ast.type_expr != 0) return .other;
        const keys = try reader.arena.alloc(literals.Key, object.ast.fields.len);
        for (object.ast.fields, keys) |value, *key| {
            const token = reader.field_name(value);
            const name = reader.text_of(token);
            key.* = .{
                .name = name,
                .span = reader.token_span(token),
                .bare = !std.mem.startsWith(u8, name, "@"),
            };
        }
        return .{ .keys = keys };
    }

    /// The name of the field given `value`: `.name = value`.
    fn field_name(reader: *const Reader, value: Node.Index) Ast.TokenIndex {
        const first = reader.tree.firstToken(value);
        assert(first >= 3);
        assert(reader.tree.tokens.items(.tag)[first - 1] == .equal);
        assert(reader.tree.tokens.items(.tag)[first - 2] == .identifier);
        return first - 2;
    }

    fn selector_of_place(reader: *Reader, node: Node.Index) Error!void {
        var buffer: [2]Node.Index = undefined;
        const place = reader.tree.fullStructInit(&buffer, node) orelse return;
        if (place.ast.fields.len != 1) return;
        const value = place.ast.fields[0];
        const name = reader.text_of(reader.field_name(value));
        for ([_][]const u8{ "append", "prepend", "before", "after" }) |known| {
            if (std.mem.eql(u8, name, known)) return reader.selector_read(value);
        }
    }

    fn selector_read(reader: *Reader, node: Node.Index) Error!void {
        const index = reader.of_node.get(node) orelse return;
        const literal = &reader.items.items[index].literal;
        const found: literals.Selector = .{ .span = literal.span, .text = literal.text };
        try reader.selectors.append(reader.arena, found);
    }

    // -----------------------------------------------------------------
    // The formats
    // -----------------------------------------------------------------

    /// The strings `node` is put together from.
    fn format_follow(
        reader: *Reader,
        node: Node.Index,
        pieces: *Pieces,
    ) error{OutOfMemory}!void {
        if (pieces.steps == format_steps_max) {
            pieces.whole = false;
            return;
        }
        pieces.steps += 1;
        const tree = reader.tree;
        const data = tree.nodes.items(.data)[node];
        switch (tree.nodes.items(.tag)[node]) {
            .string_literal, .multiline_string_literal => {
                const index = reader.of_node.get(node).?;
                try pieces.items.append(reader.arena, .{ .reader = reader, .index = index });
            },
            .array_cat => {
                try reader.format_follow(data.lhs, pieces);
                try reader.format_follow(data.rhs, pieces);
            },
            .grouped_expression, .@"comptime" => {
                try reader.format_follow(data.lhs, pieces);
            },
            .identifier => if (reader.constant_of(node)) |value| {
                try reader.format_follow(value, pieces);
            } else {
                pieces.whole = false;
            },
            // `parts.row`: a `const` of the file that `parts` is.
            .field_access => {
                const file = reader.file_of(data.lhs, pieces) orelse {
                    pieces.whole = false;
                    return;
                };
                if (file.declared(reader.text_of(data.rhs))) |value| {
                    try file.format_follow(value, pieces);
                } else {
                    pieces.whole = false;
                }
            },
            else => pieces.whole = false,
        }
    }

    /// The file `node` is: an `@import` of one, or a `const` that is one,
    /// here or in a file this one names. Its steps are the print's.
    fn file_of(reader: *Reader, node: Node.Index, pieces: *Pieces) ?*Reader {
        if (pieces.steps == format_steps_max) return null;
        pieces.steps += 1;
        const tree = reader.tree;
        const data = tree.nodes.items(.data)[node];
        switch (tree.nodes.items(.tag)[node]) {
            .builtin_call_two, .builtin_call_two_comma => {
                const token = tree.nodes.items(.main_token)[node];
                if (!std.mem.eql(u8, reader.text_of(token), "@import")) return null;
                const index = reader.of_node.get(data.lhs) orelse return null;
                const specifier = reader.items.items[index].literal.text;
                for (reader.neighbours) |neighbour| {
                    if (std.mem.eql(u8, neighbour.specifier, specifier)) return neighbour.reader;
                }
                return null;
            },
            .grouped_expression => return reader.file_of(data.lhs, pieces),
            .identifier => {
                const value = reader.constant_of(node) orelse return null;
                return reader.file_of(value, pieces);
            },
            .field_access => {
                const file = reader.file_of(data.lhs, pieces) orelse return null;
                const value = file.declared(reader.text_of(data.rhs)) orelse return null;
                return file.file_of(value, pieces);
            },
            else => return null,
        }
    }

    /// The value of the file's own `const` of that name.
    fn declared(reader: *const Reader, name: []const u8) ?Node.Index {
        const tree = reader.tree;
        for (tree.rootDecls()) |node| {
            const variable = tree.fullVarDecl(node) orelse continue;
            const mutability = variable.ast.mut_token;
            if (tree.tokens.items(.tag)[mutability] != .keyword_const) continue;
            if (!std.mem.eql(u8, reader.text_of(mutability + 1), name)) continue;
            return if (variable.ast.init_node == 0) null else variable.ast.init_node;
        }
        return null;
    }

    /// The value of the `const` that the name `node` is: of those with the
    /// name, the one in the innermost scope the name is in too. A
    /// parameter cannot hide one: the language has no shadowing.
    fn constant_of(reader: *const Reader, node: Node.Index) ?Node.Index {
        const tree = reader.tree;
        const used = tree.nodes.items(.main_token)[node];
        const name = reader.text_of(used);
        var found: ?Node.Index = null;
        var scope_size: u32 = std.math.maxInt(u32);
        for (0..tree.nodes.len) |index| {
            const variable = tree.fullVarDecl(@intCast(index)) orelse continue;
            const mutability = variable.ast.mut_token;
            if (tree.tokens.items(.tag)[mutability] != .keyword_const) continue;
            if (!std.mem.eql(u8, reader.text_of(mutability + 1), name)) continue;
            if (variable.ast.init_node == 0) continue;
            const scope = reader.scope_of(mutability);
            if (used < scope.first or used > scope.last) continue;
            const size = scope.last - scope.first;
            if (size >= scope_size) continue;
            scope_size = size;
            found = variable.ast.init_node;
        }
        return found;
    }

    /// The innermost block or container the token is in, by its tokens.
    fn scope_of(
        reader: *const Reader,
        token: Ast.TokenIndex,
    ) struct { first: Ast.TokenIndex, last: Ast.TokenIndex } {
        const tree = reader.tree;
        var first: Ast.TokenIndex = 0;
        var last: Ast.TokenIndex = @intCast(tree.tokens.len - 1);
        for (tree.nodes.items(.tag), 0..) |tag, index| {
            const node: Node.Index = @intCast(index);
            var buffer: [2]Node.Index = undefined;
            const scopes = switch (tag) {
                .block, .block_semicolon, .block_two, .block_two_semicolon => true,
                .root => false,
                else => tree.fullContainerDecl(&buffer, node) != null,
            };
            if (!scopes) continue;
            const begins = tree.firstToken(node);
            const ends = tree.lastToken(node);
            if (token < begins or token > ends) continue;
            if (ends - begins >= last - first) continue;
            first = begins;
            last = ends;
        }
        assert(token >= first and token <= last);
        return .{ .first = first, .last = last };
    }

    /// A format as the text the print writes: `{{` one `{`, `}}` one `}`,
    /// and each placeholder a hole, as `std.fmt.format` reads it. A brace
    /// that is neither is the edge of a part (`"{" ++ "s}"`): kept as text,
    /// and the format is not known whole.
    fn format_read(reader: *Reader, item: *Item) error{OutOfMemory}!void {
        const arena = reader.arena;
        const from = &item.literal;
        var text: std.ArrayListUnmanaged(u8) = .{};
        var offsets: std.ArrayListUnmanaged(u32) = .{};
        var holes: std.ArrayListUnmanaged(Hole) = .{};
        var specs: std.ArrayListUnmanaged(Spec) = .{};
        var at: usize = 0;
        while (at < from.text.len) {
            const char = from.text[at];
            const brace = char == '{' or char == '}';
            const doubled = brace and at + 1 < from.text.len and from.text[at + 1] == char;
            const close = if (char == '{' and !doubled)
                std.mem.indexOfScalarPos(u8, from.text, at, '}')
            else
                null;
            if (close) |end| {
                const hole = try reader.hole_of(from, at, end, @intCast(text.items.len));
                try holes.append(arena, hole);
                try specs.append(arena, .{ .text = from.text[at + 1 .. end] });
                try text.appendSlice(arena, hole.name);
                try offsets.appendNTimes(arena, hole.span.start, hole.name.len);
                at = end + 1;
                continue;
            }
            if (brace and !doubled) item.whole = false;
            try text.append(arena, char);
            try offsets.append(arena, from.offsets[at]);
            at += if (doubled) 2 else 1;
        }
        from.text = text.items;
        from.offsets = offsets.items;
        from.holes = holes.items;
        item.specs = specs.items;
    }

    /// The placeholder from the `{` at `open` to the `}` at `close` of the
    /// string's text, its name to stand at `start` in the format's.
    fn hole_of(
        reader: *Reader,
        literal: *const Literal,
        open: usize,
        close: usize,
        start: u32,
    ) error{OutOfMemory}!Hole {
        assert(open < close);
        const name = try std.fmt.allocPrint(reader.arena, "__kh{d}__", .{reader.holes_named});
        reader.holes_named += 1;
        return .{
            .start = start,
            .end = start + @as(u32, @intCast(name.len)),
            .span = .{ .start = literal.offset_of(open), .end = literal.offset_of(close + 1) },
            .expression = .{
                .start = literal.offset_of(open + 1),
                .end = literal.offset_of(close),
            },
            .name = name,
        };
    }

    /// What the print gives for each hole of its format.
    fn arguments_read(
        reader: *Reader,
        print: Print,
        pieces: *const Pieces,
    ) error{OutOfMemory}!void {
        var whole = pieces.whole;
        var named: ?[]const u8 = null;
        for (pieces.items.items) |piece| {
            const item = piece.item();
            whole = whole and item.whole;
            for (item.specs) |spec| {
                if (spec.named() and named == null) named = spec.text;
            }
        }
        const values = try reader.tuple_of(print.arguments);
        var next: usize = 0;
        for (pieces.items.items) |piece| {
            const item = piece.item();
            const here = piece.reader == reader;
            const holes = try reader.arena.dupe(Hole, item.literal.holes);
            for (holes, item.specs, 0..) |*hole, spec, hole_index| {
                const value = if (values != null and next < values.?.len) values.?[next] else null;
                next += 1;
                var argument = try reader.argument_of(spec, named, whole, values != null, value);
                // A value's place is one of the file its text is in.
                if (!here and argument == .expression) argument = .{ .call = words_other_file };
                hole.arguments = try std.mem.concat(reader.arena, literals.Argument, &.{
                    hole.arguments, &.{argument},
                });
                // A value of another file's print is read there, as text of
                // its own: nothing says here what it chooses between.
                if (named != null or !whole or value == null or !here) {
                    hole.choice = false;
                    continue;
                }
                hole.choice = (hole.choice or hole.arguments.len == 1) and
                    reader.choice(value.?);
                try reader.given.append(reader.arena, .{
                    .span = reader.span_of(value.?),
                    .parent = .{ .literal = piece.index, .hole = @intCast(hole_index) },
                });
            }
            item.literal.holes = holes;
        }
    }

    fn argument_of(
        reader: *Reader,
        spec: Spec,
        named: ?[]const u8,
        whole: bool,
        tuple: bool,
        value: ?Node.Index,
    ) error{OutOfMemory}!literals.Argument {
        if (named) |text| return .{ .placeholder = try std.fmt.allocPrint(
            reader.arena,
            "`{{{s}}}` in this print takes a value by its number or its name",
            .{text},
        ) };
        if (!spec.plain()) return .{ .placeholder = try std.fmt.allocPrint(
            reader.arena,
            "`{{{s}}}` says how to write the value",
            .{spec.text},
        ) };
        if (!whole) return .{ .call = words_format };
        if (!tuple) return .{ .call = words_arguments };
        const node = value orelse return .{ .call = words_fewer };
        return .{ .expression = .{
            .span = reader.span_of(node),
            .refused = reader.no_signal(node),
        } };
    }

    /// The values of `.{ a, b }` written at the call; null for anything
    /// else, names in it included.
    fn tuple_of(reader: *Reader, node: Node.Index) !?[]const Node.Index {
        const buffer = try reader.arena.create([2]Node.Index);
        if (reader.tree.fullArrayInit(buffer, node)) |values| {
            return if (values.ast.type_expr == 0) values.ast.elements else null;
        }
        const values = reader.tree.fullStructInit(buffer, node) orelse return null;
        const empty = values.ast.type_expr == 0 and values.ast.fields.len == 0;
        return if (empty) &.{} else null;
    }

    /// A value written in place whose type the build sees, and which is no
    /// text, bool or number, so no signal's first value. Of every other
    /// the compiler alone knows the type.
    fn no_signal(reader: *const Reader, given: Node.Index) bool {
        const tree = reader.tree;
        const node = reader.unwrapped(given);
        return switch (tree.nodes.items(.tag)[node]) {
            .enum_literal, .error_value => true,
            .identifier => identifier: {
                const name = reader.text_of(tree.nodes.items(.main_token)[node]);
                break :identifier std.mem.eql(u8, name, "null") or
                    std.mem.eql(u8, name, "undefined");
            },
            else => literal: {
                var buffer: [2]Node.Index = undefined;
                break :literal tree.fullStructInit(&buffer, node) != null or
                    tree.fullArrayInit(&buffer, node) != null;
            },
        };
    }

    fn unwrapped(reader: *const Reader, given: Node.Index) Node.Index {
        var node = given;
        while (reader.tree.nodes.items(.tag)[node] == .grouped_expression) {
            node = reader.tree.nodes.items(.data)[node].lhs;
        }
        return node;
    }

    /// `if (c) "a" else "b"`, each side a string or another such choice
    /// (`Hole.choice`).
    fn choice(reader: *const Reader, given: Node.Index) bool {
        var node = reader.unwrapped(given);
        if (reader.tree.fullIf(node) == null) return false;
        while (reader.tree.fullIf(node)) |chosen| {
            if (chosen.ast.else_expr == 0) return false;
            if (!reader.of_node.contains(reader.unwrapped(chosen.ast.then_expr))) return false;
            node = reader.unwrapped(chosen.ast.else_expr);
        }
        return reader.of_node.contains(node);
    }

    // -----------------------------------------------------------------
    // The places
    // -----------------------------------------------------------------

    /// The hole each literal is in, and whether it is SQL's: by the
    /// innermost of the prints' values and the calls that run SQL it is
    /// in, as code in a hole of SQL is code again.
    fn places_read(reader: *Reader) Error!void {
        for (reader.items.items) |*item| {
            const span = item.literal.span;
            var value: ?Given = null;
            for (reader.given.items) |given| {
                if (!within(span, given.span)) continue;
                if (value == null or within(given.span, value.?.span)) value = given;
            }
            if (value) |given| item.literal.parent = given.parent;
            for (reader.sql.items) |call| {
                if (!within(span, call)) continue;
                if (value == null or within(call, value.?.span)) item.literal.sql = true;
            }
        }
    }

    fn within(inner: Span, outer: Span) bool {
        return inner.start >= outer.start and inner.end <= outer.end;
    }

    /// The literals with every parent before its child, which a format
    /// kept in a `const` below its print would not be.
    fn ordered(reader: *Reader) Error!Literals {
        const count = reader.items.items.len;
        const places = try reader.arena.alloc(?u32, count);
        @memset(places, null);
        const order = try reader.arena.alloc(u32, count);
        var placed: u32 = 0;
        for (0..count) |index| {
            // The literal and those it is in, the outermost placed first.
            var chain: [literals.nesting_max + 1]u32 = undefined;
            var depth: usize = 0;
            var at: ?u32 = @intCast(index);
            while (at) |link| {
                if (places[link] != null) break;
                if (depth == chain.len) {
                    return reader.stop(.nesting, reader.items.items[index].literal.span.start);
                }
                chain[depth] = link;
                depth += 1;
                const parent = reader.items.items[link].literal.parent;
                at = if (parent) |outer| outer.literal else null;
            }
            while (depth > 0) {
                depth -= 1;
                places[chain[depth]] = placed;
                order[placed] = chain[depth];
                placed += 1;
            }
        }
        assert(placed == count);
        try reader.nesting_check();
        const items = try reader.arena.alloc(Literal, count);
        for (order, items) |from, *literal| {
            literal.* = reader.items.items[from].literal;
            if (literal.parent) |*parent| parent.literal = places[parent.literal].?;
            // The code of `page.run` is the table's key: as the program
            // has it.
            if (!literal.js_code) {
                literal.* = try literals.normalise_line_breaks(reader.arena, literal.*);
            }
        }
        for (reader.calls.items) |*call| {
            if (call.literal) |*index| index.* = places[index.*].?;
        }
        return .{
            .items = items,
            .calls = reader.calls.items,
            .selectors = reader.selectors.items,
            .imports = reader.imports.items,
            .function_word = "fn ",
            .failure = null,
        };
    }

    /// No literal is deeper in others' holes than the compiler follows.
    fn nesting_check(reader: *Reader) Error!void {
        for (reader.items.items) |item| {
            var depth: u32 = 0;
            var parent = item.literal.parent;
            while (parent) |outer| : (depth += 1) {
                if (depth == literals.nesting_max) {
                    return reader.stop(.nesting, item.literal.span.start);
                }
                parent = reader.items.items[outer.literal].literal.parent;
            }
        }
    }
};

fn literal_of(
    span: Span,
    end_offset: u32,
    text: []const u8,
    offsets: []const u32,
    /// Of a string of more lines than one.
    brackets: ?Span,
) Literal {
    assert(text.len == offsets.len);
    return .{
        .span = span,
        .template = false,
        .text = text,
        .offsets = offsets,
        .end_offset = end_offset,
        .holes = &.{},
        .tagged = false,
        // A string of one line has none in it, and a rewrite writes none.
        .line_break = line_break,
        .line_resume = line_resume,
        .brackets = brackets,
        .backslash_before = null,
        .encoder = encoder,
        .format = .plain,
        .js_code = false,
        .parent = null,
    };
}

// =====================================================================
// What a print would take for a placeholder
// =====================================================================

/// Each placeholder of a string no print is seen to take. The rule: a `{`
/// that is not doubled, up to the next `}`, and between them, with nothing
/// else and no space:
///
/// - which value, if said: a number, or a name in `[]`;
/// - how, if said: any number of `?` and `!`, then one of `s`, `d`, `c`,
///   `u`, `b`, `o`, `x`, `X`, `e`, `*` or `any`: what `std.fmt` knows for
///   the types of the language;
/// - after a `:`, if there is one, `std.fmt`'s options: a fill and `<`,
///   `^` or `>`, a width, a `.` and a precision.
///
/// `{}` is one. `{ }`, `{name}`, `{color:red}` and `{"a":1}` are none, and
/// neither is a number alone, `{3}`: a pattern's count.
fn placeholders_of(
    arena: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}![]const literals.Placeholder {
    var found: std.ArrayListUnmanaged(literals.Placeholder) = .{};
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '{')) |open| {
        if (open + 1 < text.len and text[open + 1] == '{') {
            at = open + 2;
            continue;
        }
        at = open + 1;
        const close = std.mem.indexOfScalarPos(u8, text, at, '}') orelse break;
        if (!placeholder_is(text[at..close])) continue;
        try found.append(arena, .{
            .start = @intCast(open),
            .end = @intCast(close + 1),
            .empty = at == close,
        });
        at = close + 1;
    }
    return found.items;
}

fn placeholder_is(inner: []const u8) bool {
    var rest = inner;
    if (!value_named(&rest)) return false;
    while (rest.len > 0 and (rest[0] == '?' or rest[0] == '!')) rest = rest[1..];
    const how = rest[0 .. std.mem.indexOfScalar(u8, rest, ':') orelse rest.len];
    const known = how.len == 0 or std.mem.eql(u8, how, "any") or
        (how.len == 1 and std.mem.indexOfScalar(u8, "sdcuboxXe*", how[0]) != null);
    if (!known) return false;
    rest = rest[how.len..];
    if (rest.len == 0) return how.len > 0 or !std.ascii.isDigit(if (inner.len > 0) inner[0] else 0);
    assert(rest[0] == ':');
    return rest.len > 1 and options_are(rest[1..]);
}

/// A number or a `[name]` at the start of `rest`, if one is there, read.
/// False: a `[` that begins no name.
fn value_named(rest: *[]const u8) bool {
    if (rest.len > 0 and rest.*[0] == '[') {
        const end = std.mem.indexOfScalar(u8, rest.*, ']') orelse return false;
        if (!std.zig.isValidId(rest.*[1..end])) return false;
        rest.* = rest.*[end + 1 ..];
        return true;
    }
    while (rest.len > 0 and std.ascii.isDigit(rest.*[0])) rest.* = rest.*[1..];
    return true;
}

fn options_are(given: []const u8) bool {
    var rest = given;
    const fill = std.unicode.utf8ByteSequenceLength(if (rest.len > 0) rest[0] else 0) catch 1;
    if (rest.len > fill and std.mem.indexOfScalar(u8, "<^>", rest[fill]) != null) {
        rest = rest[fill + 1 ..];
    } else if (rest.len > 0 and std.mem.indexOfScalar(u8, "<^>", rest[0]) != null) {
        rest = rest[1..];
    }
    if (!value_named(&rest)) return false;
    if (rest.len > 0 and rest[0] == '.') {
        rest = rest[1..];
        if (!value_named(&rest)) return false;
    }
    return rest.len == 0;
}
