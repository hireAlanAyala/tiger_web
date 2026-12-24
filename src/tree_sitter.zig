//! tree-sitter, as the build reads the page's JavaScript and a handler
//! file's TypeScript with it: the runtime and the two grammars,
//! compiled into the CLI and the scan tool from the packages
//! `build.zig.zon` pins by hash (`tree_sitter_link` in `build.zig`).
//! Only what `client_js.zig` and `client_literals.zig` use is declared
//! here: a parser for a language, a tree, a cursor to walk it, and a
//! node's parent and children. The declarations are `lib/include/tree_sitter/
//! api.h` of the pinned runtime, written out by hand rather than read
//! with `@cImport`, so that this file says exactly what the build
//! depends on.
//!
//! tree-sitter allocates with the C library's allocator. It runs only
//! in the build, never in a server, so that is the one place the
//! framework's code allocates outside its own allocators.

const std = @import("std");
const assert = std.debug.assert;

pub const Language = opaque {};
const Parser = opaque {};
const TreeC = opaque {};

/// `TSNode`: a node of a tree, by value. Valid while its tree is.
pub const Node = extern struct {
    context: [4]u32,
    id: ?*const anyopaque,
    tree: ?*const TreeC,

    pub fn kind(node: Node) [:0]const u8 {
        return std.mem.span(ts_node_type(node));
    }

    pub fn start(node: Node) u32 {
        return ts_node_start_byte(node);
    }

    pub fn end(node: Node) u32 {
        return ts_node_end_byte(node);
    }

    pub fn named(node: Node) bool {
        return ts_node_is_named(node);
    }

    pub fn is_error(node: Node) bool {
        return ts_node_is_error(node);
    }

    pub fn missing(node: Node) bool {
        return ts_node_is_missing(node);
    }

    pub fn has_error(node: Node) bool {
        return ts_node_has_error(node);
    }

    /// Null for the root. tree-sitter finds it from the root: linear
    /// in the node's depth.
    pub fn parent(node: Node) ?Node {
        const found = ts_node_parent(node);
        return if (found.id == null) null else found;
    }

    /// The child in the field `name`, or null.
    pub fn child_by_field(node: Node, name: []const u8) ?Node {
        const found = ts_node_child_by_field_name(node, name.ptr, @intCast(name.len));
        return if (found.id == null) null else found;
    }

    pub fn child_count(node: Node) u32 {
        return ts_node_child_count(node);
    }

    /// Linear in `index`: for the few children of a node the caller
    /// knows the kind of, never to walk a tree (`Cursor`).
    pub fn child(node: Node, index: u32) Node {
        assert(index < node.child_count());
        return ts_node_child(node, index);
    }

    pub fn named_count(node: Node) u32 {
        return ts_node_named_child_count(node);
    }

    pub fn named_child(node: Node, index: u32) Node {
        assert(index < node.named_count());
        return ts_node_named_child(node, index);
    }
};

/// `TSTreeCursor`: walks a tree from a node, one child or sibling at a
/// time, in constant time a step (`ts_node_child` is linear in the
/// index).
pub const Cursor = extern struct {
    tree: ?*const anyopaque,
    id: ?*const anyopaque,
    context: [3]u32,

    pub fn init(from: Node) Cursor {
        return ts_tree_cursor_new(from);
    }

    pub fn deinit(cursor: *Cursor) void {
        ts_tree_cursor_delete(cursor);
    }

    pub fn current(cursor: *const Cursor) Node {
        return ts_tree_cursor_current_node(cursor);
    }

    /// The field the current node is in its parent's, or null.
    pub fn field(cursor: *const Cursor) ?[:0]const u8 {
        const name = ts_tree_cursor_current_field_name(cursor) orelse return null;
        return std.mem.span(name);
    }

    pub fn child_first(cursor: *Cursor) bool {
        return ts_tree_cursor_goto_first_child(cursor);
    }

    pub fn sibling_next(cursor: *Cursor) bool {
        return ts_tree_cursor_goto_next_sibling(cursor);
    }

    pub fn parent(cursor: *Cursor) bool {
        return ts_tree_cursor_goto_parent(cursor);
    }
};

/// A parsed text. Its nodes are valid until `deinit`.
pub const Tree = struct {
    tree: *TreeC,

    pub fn root(tree: Tree) Node {
        return ts_tree_root_node(tree.tree);
    }

    pub fn deinit(tree: Tree) void {
        ts_tree_delete(tree.tree);
    }
};

/// The JavaScript grammar's language, of the pinned
/// tree-sitter-javascript.
pub fn javascript() *const Language {
    return tree_sitter_javascript();
}

/// The TypeScript grammar's language (the one for `.ts` files), of the
/// pinned tree-sitter-typescript.
pub fn typescript() *const Language {
    return tree_sitter_typescript();
}

/// `text` parsed as `language`. A text that does not parse still gives
/// a tree: its errors are `ERROR` and missing nodes (`Node.has_error`).
/// Null only when tree-sitter could not allocate.
pub fn parse(language: *const Language, text: []const u8) ?Tree {
    assert(text.len <= std.math.maxInt(u32));
    const parser = ts_parser_new() orelse return null;
    defer ts_parser_delete(parser);

    const set = ts_parser_set_language(parser, language);
    // A pinned grammar's ABI is one the pinned runtime reads: a
    // mismatch is the build's own bug, never the developer's.
    assert(set);
    const tree = ts_parser_parse_string(parser, null, text.ptr, @intCast(text.len)) orelse
        return null;
    return .{ .tree = tree };
}

extern fn tree_sitter_javascript() *const Language;
extern fn tree_sitter_typescript() *const Language;
extern fn ts_node_parent(node: Node) Node;
extern fn ts_node_child_by_field_name(node: Node, name: [*]const u8, name_length: u32) Node;
extern fn ts_node_child_count(node: Node) u32;
extern fn ts_node_child(node: Node, index: u32) Node;
extern fn ts_node_named_child_count(node: Node) u32;
extern fn ts_node_named_child(node: Node, index: u32) Node;
extern fn ts_parser_new() ?*Parser;
extern fn ts_parser_delete(parser: *Parser) void;
extern fn ts_parser_set_language(parser: *Parser, language: *const Language) bool;
extern fn ts_parser_parse_string(
    parser: *Parser,
    old_tree: ?*const TreeC,
    string: [*]const u8,
    length: u32,
) ?*TreeC;
extern fn ts_tree_delete(tree: *TreeC) void;
extern fn ts_tree_root_node(tree: *const TreeC) Node;
extern fn ts_node_type(node: Node) [*:0]const u8;
extern fn ts_node_start_byte(node: Node) u32;
extern fn ts_node_end_byte(node: Node) u32;
extern fn ts_node_is_named(node: Node) bool;
extern fn ts_node_is_error(node: Node) bool;
extern fn ts_node_is_missing(node: Node) bool;
extern fn ts_node_has_error(node: Node) bool;
extern fn ts_tree_cursor_new(node: Node) Cursor;
extern fn ts_tree_cursor_delete(cursor: *Cursor) void;
extern fn ts_tree_cursor_current_node(cursor: *const Cursor) Node;
extern fn ts_tree_cursor_current_field_name(cursor: *const Cursor) ?[*:0]const u8;
extern fn ts_tree_cursor_goto_first_child(cursor: *Cursor) bool;
extern fn ts_tree_cursor_goto_next_sibling(cursor: *Cursor) bool;
extern fn ts_tree_cursor_goto_parent(cursor: *Cursor) bool;

test "tree_sitter: a program parses, with its kinds and places" {
    const text = "let a = b + 1;";
    const tree = parse(javascript(), text).?;
    defer tree.deinit();

    const root = tree.root();
    try std.testing.expectEqualStrings("program", root.kind());
    try std.testing.expect(!root.has_error());
    try std.testing.expectEqual(@as(u32, 0), root.start());
    try std.testing.expectEqual(@as(u32, text.len), root.end());

    var cursor = Cursor.init(root);
    defer cursor.deinit();

    try std.testing.expect(cursor.child_first());
    try std.testing.expectEqualStrings("lexical_declaration", cursor.current().kind());
    try std.testing.expect(cursor.child_first());
    try std.testing.expectEqualStrings("let", cursor.current().kind());
    try std.testing.expect(cursor.field() != null);
    try std.testing.expectEqualStrings("kind", cursor.field().?);
    try std.testing.expect(!cursor.sibling_next() or cursor.current().named());
}

test "tree_sitter: a text that does not parse has an error in its tree" {
    const tree = parse(javascript(), "let = ;").?;
    defer tree.deinit();

    try std.testing.expect(tree.root().has_error());
}

test "tree_sitter: TypeScript parses, a node's parent and children" {
    const text = "const a: string = f<T>(`b`) as string;";
    const tree = parse(typescript(), text).?;
    defer tree.deinit();

    const root = tree.root();
    try std.testing.expect(!root.has_error());
    try std.testing.expect(root.parent() == null);
    const declaration = root.named_child(0);
    try std.testing.expectEqualStrings("lexical_declaration", declaration.kind());
    try std.testing.expectEqualStrings("program", declaration.parent().?.kind());
    const declarator = declaration.named_child(0);
    const name = declarator.child_by_field("name").?;
    try std.testing.expectEqualStrings("a", text[name.start()..name.end()]);
    try std.testing.expect(declarator.child_by_field("body") == null);
    try std.testing.expect(declarator.child_count() > declarator.named_count());
    // As JavaScript the same text does not parse.
    const other = parse(javascript(), text).?;
    defer other.deinit();

    try std.testing.expect(other.root().has_error());
}
