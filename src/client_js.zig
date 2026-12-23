//! The page's JavaScript, as the build reads it: a signals script's
//! code, a handler's and a `{{ }}`'s, parsed by tree-sitter
//! (`tree_sitter.zig`) into a tree the build walks in Zig (`Tree`), and
//! the names in it that are a file's signals or its scripts' functions,
//! found by a walk of its scopes (`signal_edits`) and written as the
//! engine's (`$ks.name`, `$kf.name`).
//!
//! The walk is the sixth experiment's (`build/js.js`, there on acorn's
//! tree), on tree-sitter's: a name is a signal's when no function,
//! block, parameter or catch around it binds it and the file declares
//! it. Everything else in the code is left as written.

const std = @import("std");
const assert = std.debug.assert;

const tree_sitter = @import("tree_sitter.zig");

/// The most nodes nested in one another that the build walks: the walk
/// is recursive, and this bounds its stack. Code a person writes nests
/// a few dozen deep; past it the piece is refused as too deep
/// (`Parsed.too_deep`), never walked in part.
pub const depth_max = 256;

/// The kinds of node the walk tells apart: tree-sitter-javascript's
/// names. Every other named node is `other`, every token `token`.
pub const Kind = enum(u8) {
    program,
    identifier,
    property_identifier,
    shorthand_property_identifier,
    shorthand_property_identifier_pattern,
    function_declaration,
    generator_function_declaration,
    function_expression,
    generator_function,
    arrow_function,
    method_definition,
    class_declaration,
    class,
    class_body,
    class_heritage,
    field_definition,
    class_static_block,
    formal_parameters,
    statement_block,
    lexical_declaration,
    variable_declaration,
    variable_declarator,
    object_pattern,
    array_pattern,
    assignment_pattern,
    object_assignment_pattern,
    rest_pattern,
    pair_pattern,
    pair,
    computed_property_name,
    catch_clause,
    for_statement,
    for_in_statement,
    switch_statement,
    switch_body,
    switch_case,
    switch_default,
    assignment_expression,
    augmented_assignment_expression,
    update_expression,
    member_expression,
    subscript_expression,
    call_expression,
    parenthesized_expression,
    expression_statement,
    labeled_statement,
    break_statement,
    continue_statement,
    return_statement,
    with_statement,
    import_statement,
    export_statement,
    unary_expression,
    await_expression,
    string,
    template_string,
    template_substitution,
    number,
    true,
    false,
    other,
    token,
};

/// The fields the walk reads a child by.
pub const Field = enum(u8) {
    none,
    name,
    parameters,
    parameter,
    body,
    left,
    right,
    value,
    key,
    object,
    property,
    index,
    function,
    arguments,
    kind,
    label,
    initializer,
    condition,
    increment,
    argument,
    declaration,
    operator,
    other,
};

pub const Node = struct {
    kind: Kind,
    field: Field,
    start: u32,
    end: u32,
    /// `Tree.children[children_start..][0..children_count]`.
    children_start: u32,
    children_count: u32,
};

pub const Tree = struct {
    source: []const u8,
    nodes: []const Node,
    children: []const u32,
    /// The root's index: `program`.
    root: u32,

    pub fn node(tree: *const Tree, index: u32) *const Node {
        return &tree.nodes[index];
    }

    pub fn children_of(tree: *const Tree, index: u32) []const u32 {
        const n = tree.nodes[index];
        return tree.children[n.children_start..][0..n.children_count];
    }

    pub fn text(tree: *const Tree, index: u32) []const u8 {
        const n = tree.nodes[index];
        return tree.source[n.start..n.end];
    }

    /// The child in `field`, or null.
    pub fn field_child(tree: *const Tree, index: u32, field: Field) ?u32 {
        assert(field != .none and field != .other);
        for (tree.children_of(index)) |child| {
            if (tree.nodes[child].field == field) return child;
        }
        return null;
    }

    /// The named children, in order (tokens left out).
    pub fn named_children(tree: *const Tree, index: u32, buffer: []u32) []const u32 {
        var count: usize = 0;
        for (tree.children_of(index)) |child| {
            if (tree.nodes[child].kind == .token) continue;
            buffer[count] = child;
            count += 1;
        }
        return buffer[0..count];
    }
};

pub const Parsed = union(enum) {
    tree: Tree,
    /// The text does not parse: the offset of the first place
    /// tree-sitter could not read. It gives a place and no message.
    syntax_error: u32,
    /// Nested past `depth_max`: the offset of the node too deep.
    too_deep: u32,
};

/// `source` parsed as JavaScript, as a `Tree` in `arena`.
pub fn parse(arena: std.mem.Allocator, source: []const u8) !Parsed {
    const tree = tree_sitter.parse(tree_sitter.javascript(), source) orelse
        return error.OutOfMemory;
    defer tree.deinit();

    const root = tree.root();
    if (root.has_error()) return .{ .syntax_error = error_find(root) };

    var builder: Builder = .{ .arena = arena };
    var cursor = tree_sitter.Cursor.init(root);
    defer cursor.deinit();

    const index = builder.add(&cursor, 0) catch |err| switch (err) {
        error.TooDeep => return .{ .too_deep = builder.too_deep_at },
        error.OutOfMemory => return error.OutOfMemory,
    };
    assert(builder.nodes.items[index].kind == .program);
    return .{ .tree = .{
        .source = source,
        .nodes = builder.nodes.items,
        .children = builder.children.items,
        .root = index,
    } };
}

/// The first `ERROR` or missing node under `node`, by its place.
fn error_find(node: tree_sitter.Node) u32 {
    var cursor = tree_sitter.Cursor.init(node);
    defer cursor.deinit();

    var first: u32 = node.end();
    var depth: u32 = 0;
    // A walk of the whole tree without recursion: down, across, up.
    while (true) {
        const current = cursor.current();
        if (current.is_error() or current.missing()) first = @min(first, current.start());
        const descend = current.has_error() and cursor.child_first();
        if (descend) {
            depth += 1;
            continue;
        }
        while (!cursor.sibling_next()) {
            if (depth == 0) return first;
            assert(cursor.parent());
            depth -= 1;
        }
    }
}

const Builder = struct {
    arena: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(Node) = .{},
    children: std.ArrayListUnmanaged(u32) = .{},
    too_deep_at: u32 = 0,

    /// The cursor's node and everything under it; its index.
    fn add(builder: *Builder, cursor: *tree_sitter.Cursor, depth: u32) !u32 {
        const current = cursor.current();
        if (depth == depth_max) {
            builder.too_deep_at = current.start();
            return error.TooDeep;
        }
        const index: u32 = @intCast(builder.nodes.items.len);
        try builder.nodes.append(builder.arena, .{
            .kind = kind_of(current),
            .field = field_of(cursor.field()),
            .start = current.start(),
            .end = current.end(),
            .children_start = 0,
            .children_count = 0,
        });
        var own: std.ArrayListUnmanaged(u32) = .{};
        if (cursor.child_first()) {
            while (true) {
                try own.append(builder.arena, try builder.add(cursor, depth + 1));
                if (!cursor.sibling_next()) break;
            }
            assert(cursor.parent());
        }
        const node = &builder.nodes.items[index];
        node.children_start = @intCast(builder.children.items.len);
        node.children_count = @intCast(own.items.len);
        try builder.children.appendSlice(builder.arena, own.items);
        return index;
    }
};

fn kind_of(node: tree_sitter.Node) Kind {
    if (!node.named()) return .token;
    const name = node.kind();
    inline for (comptime std.enums.values(Kind)) |kind| {
        if (kind == .other or kind == .token) continue;
        if (std.mem.eql(u8, name, @tagName(kind))) return kind;
    }
    return .other;
}

fn field_of(name: ?[:0]const u8) Field {
    const field = name orelse return .none;
    inline for (comptime std.enums.values(Field)) |candidate| {
        if (candidate == .none or candidate == .other) continue;
        if (std.mem.eql(u8, field, @tagName(candidate))) return candidate;
    }
    return .other;
}

// =====================================================================
// Names, and the scopes that bind them
// =====================================================================

/// What a name of the file is, and the engine's object that holds it.
pub const Resolution = enum {
    /// A signal: `$ks.name`.
    signal,
    /// A function of a signals script: `$kf.name`.
    function,
    /// Another top-level name of a signals script: not reachable from
    /// a handler or `{{ }}` (`$ko`, refused by the build).
    script_other,

    pub fn prefix(resolution: Resolution) []const u8 {
        return switch (resolution) {
            .signal => "$ks",
            .function => "$kf",
            .script_other => "$ko",
        };
    }
};

/// A use of a name of the file: its identifier node, and whether it is
/// assigned.
pub const Reference = struct {
    node: u32,
    name: []const u8,
    write: bool,
    resolution: Resolution,
};

/// A replacement of `source[start..end]`.
pub const Edit = struct { start: u32, end: u32, text: []const u8 };

pub const Edits = struct {
    edits: []const Edit,
    references: []const Reference,
};

const Names = std.StringHashMapUnmanaged(void);

const Scope = struct {
    parent: ?*const Scope,
    names: Names,

    fn has(scope: *const Scope, name: []const u8) bool {
        var at: ?*const Scope = scope;
        while (at) |current| : (at = current.parent) {
            if (current.names.contains(name)) return true;
        }
        return false;
    }
};

/// The names a pattern binds: `a`, `{ a, b: c }`, `[a, ...b]`, `a = 1`.
pub fn pattern_names(arena: std.mem.Allocator, tree: *const Tree, pattern: u32, out: *Names) !void {
    switch (tree.node(pattern).kind) {
        .identifier, .shorthand_property_identifier_pattern => {
            try out.put(arena, tree.text(pattern), {});
        },
        .object_pattern, .array_pattern => {
            for (tree.children_of(pattern)) |child| {
                switch (tree.node(child).kind) {
                    .pair_pattern => {
                        const value = tree.field_child(child, .value) orelse continue;
                        try pattern_names(arena, tree, value, out);
                    },
                    .token => {},
                    else => try pattern_names(arena, tree, child, out),
                }
            }
        },
        .assignment_pattern, .object_assignment_pattern => {
            const left = tree.field_child(pattern, .left) orelse return;
            try pattern_names(arena, tree, left, out);
        },
        .rest_pattern => {
            for (tree.children_of(pattern)) |child| {
                if (tree.node(child).kind != .token) try pattern_names(arena, tree, child, out);
            }
        },
        else => {},
    }
}

/// The `var` names of a function's body, not entering nested functions.
fn var_names(
    arena: std.mem.Allocator,
    tree: *const Tree,
    index: u32,
    out: *Names,
    top: bool,
) !void {
    const n = tree.node(index);
    if (!top and function_like(n.kind)) return;
    switch (n.kind) {
        .variable_declaration => for (tree.children_of(index)) |child| {
            if (tree.node(child).kind != .variable_declarator) continue;
            const name = tree.field_child(child, .name) orelse continue;
            try pattern_names(arena, tree, name, out);
        },
        .for_in_statement => if (declaration_kind(tree, index)) |kind| {
            if (std.mem.eql(u8, kind, "var")) {
                if (tree.field_child(index, .left)) |left| try pattern_names(
                    arena,
                    tree,
                    left,
                    out,
                );
            }
        },
        else => {},
    }
    for (tree.children_of(index)) |child| try var_names(arena, tree, child, out, false);
}

/// The keyword of a `for (<kind> x of ...)`, or null.
fn declaration_kind(tree: *const Tree, index: u32) ?[]const u8 {
    const kind = tree.field_child(index, .kind) orelse return null;
    return tree.text(kind);
}

/// The block-scoped names of a list of statements: `let`, `const`, a
/// function's and a class's.
fn lexical_names(
    arena: std.mem.Allocator,
    tree: *const Tree,
    statements: []const u32,
    out: *Names,
) !void {
    for (statements) |statement| {
        switch (tree.node(statement).kind) {
            .lexical_declaration => for (tree.children_of(statement)) |child| {
                if (tree.node(child).kind != .variable_declarator) continue;
                const name = tree.field_child(child, .name) orelse continue;
                try pattern_names(arena, tree, name, out);
            },
            .function_declaration, .generator_function_declaration, .class_declaration => {
                if (tree.field_child(statement, .name)) |name| try out.put(
                    arena,
                    tree.text(name),
                    {},
                );
            },
            .export_statement => if (tree.field_child(statement, .declaration)) |declaration| {
                try lexical_names(arena, tree, &.{declaration}, out);
            },
            else => {},
        }
    }
}

fn function_like(kind: Kind) bool {
    return switch (kind) {
        .function_declaration,
        .generator_function_declaration,
        .function_expression,
        .generator_function,
        .arrow_function,
        .method_definition,
        => true,
        else => false,
    };
}

/// The top-level names a program declares.
pub fn top_level_names(arena: std.mem.Allocator, tree: *const Tree, program: u32) !Names {
    var names: Names = .{};
    try var_names(arena, tree, program, &names, true);
    try lexical_names(arena, tree, tree.children_of(program), &names);
    return names;
}

/// The uses of the file's names in the tree at `root`, and the edits
/// that write each as the engine's: `name` is `$ks.name`, a shorthand
/// `{ name }` is `{ name: $ks.name }`. `resolver.resolve(name)` says
/// what a name the code does not bind itself is, or null for a name
/// that is not the file's. Edits are on `tree.source`.
pub fn signal_edits(
    arena: std.mem.Allocator,
    tree: *const Tree,
    root: u32,
    resolver: anytype,
) !Edits {
    var walk: WalkType(@TypeOf(resolver)) = .{
        .arena = arena,
        .tree = tree,
        .resolver = resolver,
    };
    const top: Scope = .{ .parent = null, .names = .{} };
    try walk.visit(root, &top);
    return .{ .edits = walk.edits.items, .references = walk.references.items };
}

fn WalkType(comptime Resolver: type) type {
    return struct {
        arena: std.mem.Allocator,
        tree: *const Tree,
        resolver: Resolver,
        edits: std.ArrayListUnmanaged(Edit) = .{},
        references: std.ArrayListUnmanaged(Reference) = .{},

        const Walk = @This();
        const Error = std.mem.Allocator.Error;

        fn scope_new(walk: *Walk, parent: *const Scope, names: Names) !*const Scope {
            const scope = try walk.arena.create(Scope);
            scope.* = .{ .parent = parent, .names = names };
            return scope;
        }

        fn reference(walk: *Walk, identifier: u32, scope: *const Scope, write: bool) !void {
            const name = walk.tree.text(identifier);
            if (scope.has(name)) return;
            const resolution = walk.resolver.resolve(name) orelse return;
            const n = walk.tree.node(identifier);
            const text = try std.fmt.allocPrint(
                walk.arena,
                "{s}.{s}",
                .{ resolution.prefix(), name },
            );
            try walk.edits.append(walk.arena, .{ .start = n.start, .end = n.end, .text = text });
            try walk.references.append(walk.arena, .{
                .node = identifier,
                .name = name,
                .write = write,
                .resolution = resolution,
            });
        }

        /// A shorthand property, `{ name }` or `{ name } = ...`: written
        /// `{ name: $ks.name }`.
        fn shorthand(walk: *Walk, identifier: u32, scope: *const Scope, write: bool) !void {
            const name = walk.tree.text(identifier);
            if (scope.has(name)) return;
            const resolution = walk.resolver.resolve(name) orelse return;
            const n = walk.tree.node(identifier);
            const text = try std.fmt.allocPrint(walk.arena, "{s}: {s}.{s}", .{
                name, resolution.prefix(), name,
            });
            try walk.edits.append(walk.arena, .{ .start = n.start, .end = n.end, .text = text });
            try walk.references.append(walk.arena, .{
                .node = identifier,
                .name = name,
                .write = write,
                .resolution = resolution,
            });
        }

        fn function(walk: *Walk, index: u32, scope: *const Scope) !void {
            const tree = walk.tree;
            const kind = tree.node(index).kind;
            var names: Names = .{};
            if (kind == .function_expression or kind == .generator_function) {
                if (tree.field_child(index, .name)) |name| try names.put(
                    walk.arena,
                    tree.text(name),
                    {},
                );
            }
            var parameters: std.ArrayListUnmanaged(u32) = .{};
            if (tree.field_child(index, .parameter)) |parameter| try parameters.append(
                walk.arena,
                parameter,
            );
            if (tree.field_child(index, .parameters)) |list| {
                for (tree.children_of(list)) |child| {
                    if (tree.node(child).kind != .token) try parameters.append(walk.arena, child);
                }
            }
            for (parameters.items) |parameter| try pattern_names(
                walk.arena,
                tree,
                parameter,
                &names,
            );
            const body = tree.field_child(index, .body).?;
            const block = tree.node(body).kind == .statement_block;
            if (block) {
                try names.put(walk.arena, "arguments", {});
                try var_names(walk.arena, tree, body, &names, true);
                try lexical_names(walk.arena, tree, tree.children_of(body), &names);
            }
            const inner = try walk.scope_new(scope, names);
            for (parameters.items) |parameter| try walk.pattern(parameter, inner, false);
            if (block) {
                for (tree.children_of(body)) |statement| try walk.visit(statement, inner);
            } else {
                try walk.visit(body, inner);
            }
        }

        /// A pattern: a declaration's (`target` false: its names are
        /// bound, not used) or an assignment's (its names are written).
        fn pattern(walk: *Walk, index: u32, scope: *const Scope, target: bool) Error!void {
            const tree = walk.tree;
            switch (tree.node(index).kind) {
                .identifier => if (target) try walk.reference(index, scope, true),
                .shorthand_property_identifier_pattern => if (target) try walk.shorthand(
                    index,
                    scope,
                    true,
                ),
                .object_pattern => for (tree.children_of(index)) |child| {
                    switch (tree.node(child).kind) {
                        .pair_pattern => {
                            if (tree.field_child(child, .key)) |key| {
                                if (tree.node(key).kind == .computed_property_name) try walk.visit(
                                    key,
                                    scope,
                                );
                            }
                            if (tree.field_child(child, .value)) |value| try walk.pattern(
                                value,
                                scope,
                                target,
                            );
                        },
                        .token => {},
                        else => try walk.pattern(child, scope, target),
                    }
                },
                .array_pattern => for (tree.children_of(index)) |child| {
                    if (tree.node(child).kind != .token) try walk.pattern(child, scope, target);
                },
                .assignment_pattern, .object_assignment_pattern => {
                    if (tree.field_child(index, .left)) |left| try walk.pattern(
                        left,
                        scope,
                        target,
                    );
                    if (tree.field_child(index, .right)) |right| try walk.visit(right, scope);
                },
                .rest_pattern => for (tree.children_of(index)) |child| {
                    if (tree.node(child).kind != .token) try walk.pattern(child, scope, target);
                },
                // `(n) = 1`: the target is the name inside (an object or
                // array in parentheses is no pattern and does not parse).
                .parenthesized_expression => if (target and
                    tree.node(unparenthesized(tree, index)).kind == .identifier)
                {
                    try walk.reference(unparenthesized(tree, index), scope, true);
                } else {
                    try walk.visit(index, scope);
                },
                // A member or anything else as a target: its names are
                // read.
                else => try walk.visit(index, scope),
            }
        }

        fn names_of(walk: *Walk, statements: []const u32) !Names {
            var names: Names = .{};
            try lexical_names(walk.arena, walk.tree, statements, &names);
            return names;
        }

        fn visit(walk: *Walk, index: u32, scope: *const Scope) Error!void {
            const tree = walk.tree;
            const n = tree.node(index);
            switch (n.kind) {
                .program => {
                    const names = try top_level_names(walk.arena, tree, index);
                    const inner = try walk.scope_new(scope, names);
                    for (tree.children_of(index)) |statement| try walk.visit(statement, inner);
                },
                .identifier => try walk.reference(index, scope, false),
                .shorthand_property_identifier => try walk.shorthand(index, scope, false),
                .function_declaration,
                .generator_function_declaration,
                .function_expression,
                .generator_function,
                .arrow_function,
                => try walk.function(index, scope),
                .method_definition => {
                    if (tree.field_child(index, .name)) |name| {
                        if (tree.node(name).kind == .computed_property_name) try walk.visit(
                            name,
                            scope,
                        );
                    }
                    try walk.function(index, scope);
                },
                .class_declaration, .class => {
                    var inner = scope;
                    if (n.kind == .class) {
                        if (tree.field_child(index, .name)) |name| {
                            var names: Names = .{};
                            try names.put(walk.arena, tree.text(name), {});
                            inner = try walk.scope_new(scope, names);
                        }
                    }
                    for (tree.children_of(index)) |child| {
                        switch (tree.node(child).kind) {
                            .class_heritage => try walk.visit(child, inner),
                            .class_body => try walk.class_body(child, inner),
                            else => {},
                        }
                    }
                },
                .statement_block => {
                    const statements = tree.children_of(index);
                    const inner = try walk.scope_new(scope, try walk.names_of(statements));
                    for (statements) |statement| try walk.visit(statement, inner);
                },
                .for_statement => {
                    var names: Names = .{};
                    if (tree.field_child(index, .initializer)) |initializer| {
                        if (tree.node(initializer).kind == .lexical_declaration) {
                            try lexical_names(walk.arena, tree, &.{initializer}, &names);
                        }
                    }
                    const inner = try walk.scope_new(scope, names);
                    for (tree.children_of(index)) |child| try walk.visit(child, inner);
                },
                .for_in_statement => {
                    const kind = declaration_kind(tree, index);
                    var names: Names = .{};
                    const left = tree.field_child(index, .left).?;
                    const lexical = kind != null and !std.mem.eql(u8, kind.?, "var");
                    if (lexical) try pattern_names(walk.arena, tree, left, &names);
                    const inner = try walk.scope_new(scope, names);
                    try walk.pattern(left, inner, kind == null);
                    for (tree.children_of(index)) |child| {
                        const field = tree.node(child).field;
                        if (field == .left or field == .kind) continue;
                        try walk.visit(child, inner);
                    }
                },
                .switch_statement => {
                    if (tree.field_child(index, .value)) |value| try walk.visit(value, scope);
                    const body = tree.field_child(index, .body) orelse return;
                    var statements: std.ArrayListUnmanaged(u32) = .{};
                    for (tree.children_of(body)) |case| {
                        for (tree.children_of(case)) |child| {
                            if (tree.node(child).field == .body) try statements.append(
                                walk.arena,
                                child,
                            );
                        }
                    }
                    const inner = try walk.scope_new(scope, try walk.names_of(statements.items));
                    for (tree.children_of(body)) |case| {
                        for (tree.children_of(case)) |child| try walk.visit(child, inner);
                    }
                },
                .catch_clause => {
                    var names: Names = .{};
                    const parameter = tree.field_child(index, .parameter);
                    if (parameter) |p| try pattern_names(walk.arena, tree, p, &names);
                    const inner = try walk.scope_new(scope, names);
                    if (parameter) |p| try walk.pattern(p, inner, false);
                    if (tree.field_child(index, .body)) |body| try walk.visit(body, inner);
                },
                .variable_declaration, .lexical_declaration => {
                    for (tree.children_of(index)) |child| {
                        if (tree.node(child).kind != .variable_declarator) continue;
                        if (tree.field_child(child, .name)) |name| try walk.pattern(
                            name,
                            scope,
                            false,
                        );
                        if (tree.field_child(child, .value)) |value| try walk.visit(value, scope);
                    }
                },
                .assignment_expression => {
                    if (tree.field_child(index, .left)) |left| try walk.pattern(left, scope, true);
                    if (tree.field_child(index, .right)) |right| try walk.visit(right, scope);
                },
                .augmented_assignment_expression => {
                    const left = unparenthesized(tree, tree.field_child(index, .left).?);
                    if (tree.node(left).kind == .identifier) {
                        try walk.reference(left, scope, true);
                    } else {
                        try walk.visit(left, scope);
                    }
                    if (tree.field_child(index, .right)) |right| try walk.visit(right, scope);
                },
                .update_expression => {
                    const argument = unparenthesized(tree, tree.field_child(index, .argument).?);
                    if (tree.node(argument).kind == .identifier) {
                        try walk.reference(argument, scope, true);
                    } else {
                        try walk.visit(argument, scope);
                    }
                },
                .member_expression => {
                    if (tree.field_child(index, .object)) |object| try walk.visit(object, scope);
                },
                .pair => {
                    if (tree.field_child(index, .key)) |key| {
                        if (tree.node(key).kind == .computed_property_name) try walk.visit(
                            key,
                            scope,
                        );
                    }
                    if (tree.field_child(index, .value)) |value| try walk.visit(value, scope);
                },
                .labeled_statement => {
                    if (tree.field_child(index, .body)) |body| try walk.visit(body, scope);
                },
                .break_statement, .continue_statement, .import_statement => {},
                .export_statement => {
                    if (tree.field_child(index, .declaration)) |declaration| try walk.visit(
                        declaration,
                        scope,
                    );
                },
                else => for (tree.children_of(index)) |child| try walk.visit(child, scope),
            }
        }

        fn class_body(walk: *Walk, index: u32, scope: *const Scope) !void {
            const tree = walk.tree;
            for (tree.children_of(index)) |member| {
                switch (tree.node(member).kind) {
                    .method_definition => try walk.visit(member, scope),
                    .field_definition => {
                        if (tree.field_child(member, .property)) |property| {
                            if (tree.node(property).kind == .computed_property_name) {
                                try walk.visit(property, scope);
                            }
                        }
                        if (tree.field_child(member, .value)) |value| try walk.visit(value, scope);
                    },
                    .class_static_block => {
                        if (tree.field_child(member, .body)) |body| try walk.visit(body, scope);
                    },
                    else => {},
                }
            }
        }
    };
}

/// The expression inside any parentheses around `index`: `n` of `((n))`.
pub fn unparenthesized(tree: *const Tree, index: u32) u32 {
    var at = index;
    var depth: u32 = 0;
    while (tree.node(at).kind == .parenthesized_expression) : (depth += 1) {
        assert(depth < depth_max);
        var inner: ?u32 = null;
        for (tree.children_of(at)) |child| {
            if (tree.node(child).kind == .token) continue;
            // A comment beside the expression: left as written.
            if (inner != null) return at;
            inner = child;
        }
        at = inner orelse return at;
    }
    return at;
}

/// The identifiers a node declares: a declarator's, a function's name
/// and parameters, a catch's parameter, a class's name. For the build's
/// rule that a signal is never declared again in client code.
pub fn binding_identifiers(arena: std.mem.Allocator, tree: *const Tree, index: u32) ![]const u32 {
    var out: std.ArrayListUnmanaged(u32) = .{};
    const n = tree.node(index);
    switch (n.kind) {
        .variable_declarator => if (tree.field_child(index, .name)) |name| {
            try pattern_identifiers(arena, tree, name, &out);
        },
        .catch_clause => if (tree.field_child(index, .parameter)) |parameter| {
            try pattern_identifiers(arena, tree, parameter, &out);
        },
        .class_declaration, .class => if (tree.field_child(index, .name)) |name| {
            try out.append(arena, name);
        },
        .for_in_statement => if (declaration_kind(tree, index) != null) {
            if (tree.field_child(index, .left)) |left| try pattern_identifiers(
                arena,
                tree,
                left,
                &out,
            );
        },
        else => if (function_like(n.kind)) {
            if (n.kind != .method_definition) {
                if (tree.field_child(index, .name)) |name| try out.append(arena, name);
            }
            if (tree.field_child(index, .parameter)) |parameter| {
                try pattern_identifiers(arena, tree, parameter, &out);
            }
            if (tree.field_child(index, .parameters)) |list| {
                for (tree.children_of(list)) |child| {
                    if (tree.node(child).kind != .token) try pattern_identifiers(
                        arena,
                        tree,
                        child,
                        &out,
                    );
                }
            }
        },
    }
    return out.items;
}

fn pattern_identifiers(
    arena: std.mem.Allocator,
    tree: *const Tree,
    pattern: u32,
    out: *std.ArrayListUnmanaged(u32),
) !void {
    switch (tree.node(pattern).kind) {
        .identifier, .shorthand_property_identifier_pattern => try out.append(arena, pattern),
        .object_pattern, .array_pattern, .rest_pattern => for (tree.children_of(pattern)) |child| {
            switch (tree.node(child).kind) {
                .pair_pattern => if (tree.field_child(child, .value)) |value| {
                    try pattern_identifiers(arena, tree, value, out);
                },
                .token => {},
                else => try pattern_identifiers(arena, tree, child, out),
            }
        },
        .assignment_pattern,
        .object_assignment_pattern,
        => if (tree.field_child(pattern, .left)) |left| {
            try pattern_identifiers(arena, tree, left, out);
        },
        else => {},
    }
}

// =====================================================================
// What a function's body does itself
// =====================================================================

/// What the code under `from` does itself, not in a function or a class
/// nested in it: its first `await` (an `await` expression or a
/// `for await`), its first `return`, and its first `return false`.
pub const Own = struct {
    await_first: ?u32 = null,
    return_first: ?u32 = null,
    return_false: ?u32 = null,
};

pub fn own_of(tree: *const Tree, from: u32) Own {
    var own: Own = .{};
    own_walk(tree, from, &own);
    return own;
}

fn own_walk(tree: *const Tree, index: u32, own: *Own) void {
    for (tree.children_of(index)) |child| {
        const n = tree.node(child);
        switch (n.kind) {
            .function_declaration,
            .generator_function_declaration,
            .function_expression,
            .generator_function,
            .arrow_function,
            .method_definition,
            .class_body,
            => continue,
            .await_expression => if (own.await_first == null) {
                own.await_first = child;
            },
            // `for await (x of xs)`: the `await` is a token of the loop.
            .token => if (tree.node(index).kind == .for_in_statement and
                own.await_first == null and std.mem.eql(u8, tree.text(child), "await"))
            {
                own.await_first = child;
            },
            .return_statement => {
                if (own.return_first == null) own.return_first = child;
                if (own.return_false == null) {
                    for (tree.children_of(child)) |value| {
                        if (tree.node(value).kind == .token) continue;
                        if (tree.node(unparenthesized(tree, value)).kind == .false) {
                            own.return_false = child;
                        }
                    }
                }
            },
            else => {},
        }
        own_walk(tree, child, own);
    }
}

// =====================================================================
// Early errors tree-sitter does not report
// =====================================================================

/// An early error of the client file, a module: code tree-sitter parses
/// and a browser refuses before running any of the file.
pub const EarlyError = struct {
    kind: enum {
        /// A name declared twice in one scope where one of the two is
        /// `let`, `const`, `class` or a block's function, or two
        /// parameters of one name: `declared` is the second.
        declared_twice,
        /// `await` outside an async function, or `await` as a name.
        await_not_async,
    },
    /// The identifier declared again, or the `await`.
    node: u32,
};

const Declaration = struct {
    name: []const u8,
    /// Null for a parameter of the function the code is compiled into,
    /// which comes before all of it.
    node: ?u32,
    class: enum { parameter, var_like, lexical },
};

/// The first early error of `tree`, or null. `parameters` are the names
/// the function the code is compiled into binds around the program
/// (a signals script's `$ks`, `$kf` and `operation`); that function is
/// not async. A program's top level is that function's body: its
/// function declarations are `var`s, as in any function's body.
pub fn early_error(
    arena: std.mem.Allocator,
    tree: *const Tree,
    parameters: []const []const u8,
) !?EarlyError {
    var early: Early = .{ .arena = arena, .tree = tree };
    var outer: std.ArrayListUnmanaged(Declaration) = .{};
    for (parameters) |name| {
        try outer.append(arena, .{ .name = name, .node = null, .class = .parameter });
    }
    try early.scope(outer.items, tree.children_of(tree.root), true, tree.root);
    for (tree.children_of(tree.root)) |child| try early.visit(child, false);
    return early.found;
}

const Early = struct {
    arena: std.mem.Allocator,
    tree: *const Tree,
    found: ?EarlyError = null,

    const Error = std.mem.Allocator.Error;

    fn visit(early: *Early, index: u32, in_async: bool) Error!void {
        if (early.found != null) return;
        const tree = early.tree;
        const n = tree.node(index);
        switch (n.kind) {
            .function_declaration,
            .generator_function_declaration,
            .function_expression,
            .generator_function,
            .arrow_function,
            .method_definition,
            => return early.function(index, in_async),
            .statement_block => try early.scope(&.{}, tree.children_of(index), false, index),
            .switch_statement => if (tree.field_child(index, .body)) |body| {
                var statements: std.ArrayListUnmanaged(u32) = .{};
                for (tree.children_of(body)) |case| {
                    for (tree.children_of(case)) |child| {
                        if (tree.node(child).field == .body) try statements.append(
                            early.arena,
                            child,
                        );
                    }
                }
                try early.scope(&.{}, statements.items, false, body);
            },
            .catch_clause => if (tree.field_child(index, .body)) |body| {
                var parameters: std.ArrayListUnmanaged(Declaration) = .{};
                if (tree.field_child(index, .parameter)) |parameter| {
                    try early.identifiers(parameter, .parameter, &parameters);
                }
                // A catch's parameter beside a `var` of its name is
                // allowed (Annex B): `parameter` and `var_like` agree.
                try early.scope(parameters.items, tree.children_of(body), false, body);
            },
            .for_statement, .for_in_statement => try early.loop(index, in_async),
            .class_static_block, .field_definition => {
                for (tree.children_of(index)) |child| try early.visit(child, false);
                return;
            },
            .await_expression => if (!in_async) {
                early.found = .{ .kind = .await_not_async, .node = index };
                return;
            },
            .identifier => if (std.mem.eql(u8, tree.text(index), "await")) {
                early.found = .{ .kind = .await_not_async, .node = index };
                return;
            },
            else => {},
        }
        for (tree.children_of(index)) |child| try early.visit(child, in_async);
    }

    fn function(early: *Early, index: u32, in_async_outer: bool) Error!void {
        const tree = early.tree;
        const in_async = token_child(tree, index, "async") != null;
        var parameters: std.ArrayListUnmanaged(Declaration) = .{};
        if (tree.field_child(index, .parameter)) |parameter| {
            try early.identifiers(parameter, .parameter, &parameters);
        }
        if (tree.field_child(index, .parameters)) |list| {
            for (tree.children_of(list)) |child| {
                if (tree.node(child).kind != .token) {
                    try early.identifiers(child, .parameter, &parameters);
                }
            }
        }
        const body = tree.field_child(index, .body).?;
        const block = tree.node(body).kind == .statement_block;
        try early.scope(parameters.items, if (block) tree.children_of(body) else &.{}, true, body);
        for (tree.children_of(index)) |child| {
            if (child == body) continue;
            // A method's computed name is worked out outside it.
            const name = tree.node(child).field == .name;
            try early.visit(child, if (name) in_async_outer else in_async);
        }
        if (block) {
            for (tree.children_of(body)) |statement| try early.visit(statement, in_async);
        } else {
            try early.visit(body, in_async);
        }
    }

    /// A `for`'s `let` or `const` beside the `var`s of its body, and a
    /// `for await` outside an async function.
    fn loop(early: *Early, index: u32, in_async: bool) Error!void {
        const tree = early.tree;
        if (token_child(tree, index, "await")) |token| {
            if (!in_async) {
                early.found = .{ .kind = .await_not_async, .node = token };
                return;
            }
        }
        var declarations: std.ArrayListUnmanaged(Declaration) = .{};
        if (tree.node(index).kind == .for_statement) {
            if (tree.field_child(index, .initializer)) |initializer| {
                if (tree.node(initializer).kind == .lexical_declaration) {
                    try early.declarations_of(initializer, false, &declarations);
                }
            }
        } else if (declaration_kind(tree, index)) |kind| {
            if (!std.mem.eql(u8, kind, "var")) {
                try early.identifiers(tree.field_child(index, .left).?, .lexical, &declarations);
            }
        }
        if (declarations.items.len > 0) {
            if (tree.field_child(index, .body)) |body| try early.vars(body, &declarations, true);
            try early.conflict(declarations.items);
        }
    }

    /// The declarations of one scope, checked: its parameters, the
    /// declarations of its statements, and the `var`s under `root`
    /// outside nested functions.
    fn scope(
        early: *Early,
        parameters: []const Declaration,
        statements: []const u32,
        function_top: bool,
        root: u32,
    ) Error!void {
        if (early.found != null) return;
        var declarations: std.ArrayListUnmanaged(Declaration) = .{};
        try declarations.appendSlice(early.arena, parameters);
        for (statements) |statement| {
            try early.declarations_of(statement, function_top, &declarations);
        }
        if (statements.len > 0) try early.vars(root, &declarations, true);
        try early.conflict(declarations.items);
    }

    fn declarations_of(
        early: *Early,
        index: u32,
        function_top: bool,
        out: *std.ArrayListUnmanaged(Declaration),
    ) Error!void {
        const tree = early.tree;
        switch (tree.node(index).kind) {
            .lexical_declaration => for (tree.children_of(index)) |child| {
                if (tree.node(child).kind != .variable_declarator) continue;
                const name = tree.field_child(child, .name) orelse continue;
                try early.identifiers(name, .lexical, out);
            },
            .class_declaration => if (tree.field_child(index, .name)) |name| {
                try out.append(early.arena, .{
                    .name = tree.text(name),
                    .node = name,
                    .class = .lexical,
                });
            },
            // At a function's top level a function declaration is a
            // `var`; in a block it is the block's, as `let` is.
            .function_declaration,
            .generator_function_declaration,
            => if (tree.field_child(index, .name)) |name| {
                try out.append(early.arena, .{
                    .name = tree.text(name),
                    .node = name,
                    .class = if (function_top) .var_like else .lexical,
                });
            },
            else => {},
        }
    }

    /// The `var`s under `index`, not entering nested functions.
    fn vars(
        early: *Early,
        index: u32,
        out: *std.ArrayListUnmanaged(Declaration),
        top: bool,
    ) Error!void {
        const tree = early.tree;
        const n = tree.node(index);
        if (!top and function_like(n.kind)) return;
        switch (n.kind) {
            .variable_declaration => for (tree.children_of(index)) |child| {
                if (tree.node(child).kind != .variable_declarator) continue;
                const name = tree.field_child(child, .name) orelse continue;
                try early.identifiers(name, .var_like, out);
            },
            .for_in_statement => if (declaration_kind(tree, index)) |kind| {
                if (std.mem.eql(u8, kind, "var")) {
                    try early.identifiers(tree.field_child(index, .left).?, .var_like, out);
                }
            },
            else => {},
        }
        for (tree.children_of(index)) |child| try early.vars(child, out, false);
    }

    fn identifiers(
        early: *Early,
        pattern: u32,
        class: @FieldType(Declaration, "class"),
        out: *std.ArrayListUnmanaged(Declaration),
    ) Error!void {
        var nodes: std.ArrayListUnmanaged(u32) = .{};
        try pattern_identifiers(early.arena, early.tree, pattern, &nodes);
        for (nodes.items) |node| {
            try out.append(early.arena, .{
                .name = early.tree.text(node),
                .node = node,
                .class = class,
            });
        }
    }

    /// Two declarations of one name conflict when either is lexical or
    /// both are parameters (module code is strict); the later is found.
    fn conflict(early: *Early, declarations: []Declaration) Error!void {
        if (early.found != null) return;
        std.mem.sort(Declaration, declarations, early.tree, declaration_less);
        // What the earlier declarations of each name were.
        const Seen = struct { lexical: bool, parameter: bool };
        var seen: std.StringHashMapUnmanaged(Seen) = .{};
        for (declarations) |later| {
            const entry = try seen.getOrPut(early.arena, later.name);
            if (entry.found_existing) {
                const earlier = entry.value_ptr.*;
                const lexical = earlier.lexical or later.class == .lexical;
                const parameters = earlier.parameter and later.class == .parameter;
                if (lexical or parameters) {
                    // A parameter of the wrapper has no node and sorts
                    // first, so the later one always has a node.
                    early.found = .{ .kind = .declared_twice, .node = later.node.? };
                    return;
                }
            } else {
                entry.value_ptr.* = .{ .lexical = false, .parameter = false };
            }
            if (later.class == .lexical) entry.value_ptr.lexical = true;
            if (later.class == .parameter) entry.value_ptr.parameter = true;
        }
    }
};

fn declaration_less(tree: *const Tree, a: Declaration, b: Declaration) bool {
    const a_start = if (a.node) |node| tree.node(node).start + 1 else 0;
    const b_start = if (b.node) |node| tree.node(node).start + 1 else 0;
    return a_start < b_start;
}

/// The token child of `index` whose text is `text` (`async`, `await`).
fn token_child(tree: *const Tree, index: u32, text: []const u8) ?u32 {
    for (tree.children_of(index)) |child| {
        if (tree.node(child).kind != .token) continue;
        if (std.mem.eql(u8, tree.text(child), text)) return child;
    }
    return null;
}

/// `text` with `edits` made, which do not overlap.
pub fn edits_apply(arena: std.mem.Allocator, text: []const u8, edits: []const Edit) ![]const u8 {
    const sorted = try arena.dupe(Edit, edits);
    std.mem.sort(Edit, sorted, {}, edit_less);
    var out: std.ArrayListUnmanaged(u8) = .{};
    var at: u32 = 0;
    for (sorted) |edit| {
        assert(edit.start >= at);
        assert(edit.end >= edit.start);
        try out.appendSlice(arena, text[at..edit.start]);
        try out.appendSlice(arena, edit.text);
        at = edit.end;
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

fn edit_less(_: void, a: Edit, b: Edit) bool {
    return a.start < b.start;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

const TestResolver = struct {
    signals: []const []const u8,
    functions: []const []const u8 = &.{},

    pub fn resolve(resolver: TestResolver, name: []const u8) ?Resolution {
        for (resolver.signals) |signal| if (std.mem.eql(u8, signal, name)) return .signal;
        for (resolver.functions) |function| if (std.mem.eql(u8, function, name)) return .function;
        return null;
    }
};

fn compiled(arena: std.mem.Allocator, source: []const u8, resolver: TestResolver) ![]const u8 {
    const parsed = try parse(arena, source);
    const tree = parsed.tree;
    const result = try signal_edits(arena, &tree, tree.root, resolver);
    return edits_apply(arena, source, result.edits);
}

test "client_js: a signal read, assigned and in a shorthand; a local of another name left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const resolver: TestResolver = .{ .signals = &.{ "body", "sending" }, .functions = &.{"left"} };
    try testing.expectEqualStrings(
        "$ks.sending = true; f({ body: $ks.body }); x.body = $kf.left(); $ks.body++;",
        try compiled(
            arena.allocator(),
            "sending = true; f({ body }); x.body = left(); body++;",
            resolver,
        ),
    );
}

test "client_js: a name bound by a parameter, a block or a catch is the local" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const resolver: TestResolver = .{ .signals = &.{"a"}, .functions = &.{"f"} };
    try testing.expectEqualStrings(
        "function g(f) { return f + $ks.a; } { let a = 1; a; } try {} catch (a) { a; } $ks.a;",
        try compiled(
            arena.allocator(),
            "function g(f) { return f + a; } { let a = 1; a; } try {} catch (a) { a; } a;",
            resolver,
        ),
    );
    try testing.expectEqualStrings(
        "for (const a of xs) a; for (a of xs) $kf.f(a);",
        try compiled(arena.allocator(), "for (const a of xs) a; for (a of xs) f(a);", .{
            .signals = &.{},
            .functions = &.{"f"},
        }),
    );
    try testing.expectEqualStrings(
        "for (const a of xs) a; for ($ks.a of xs) $ks.a;",
        try compiled(arena.allocator(), "for (const a of xs) a; for (a of xs) a;", resolver),
    );
}

test "client_js: an assignment pattern writes, a declaration binds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const resolver: TestResolver = .{ .signals = &.{ "a", "b" } };
    try testing.expectEqualStrings(
        "({ a: $ks.a, c: $ks.b = 1 } = o); [$ks.a, ...rest] = o;",
        try compiled(arena.allocator(), "({ a, c: b = 1 } = o); [a, ...rest] = o;", resolver),
    );
    const parsed = try parse(arena.allocator(), "const { a, b: [c] } = o;");
    const tree = parsed.tree;
    var declarator: u32 = 0;
    for (tree.nodes, 0..) |n, index| {
        if (n.kind == .variable_declarator) declarator = @intCast(index);
    }
    const identifiers = try binding_identifiers(arena.allocator(), &tree, declarator);
    try testing.expectEqual(@as(usize, 2), identifiers.len);
    try testing.expectEqualStrings("a", tree.text(identifiers[0]));
    try testing.expectEqualStrings("c", tree.text(identifiers[1]));
}

test "client_js: a signal in parentheses assigned or updated is written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const resolver: TestResolver = .{ .signals = &.{"n"} };
    try testing.expectEqualStrings(
        "($ks.n) = 1; ($ks.n)++; --(($ks.n)); ($ks.n) += 1; (o.n) = $ks.n;",
        try compiled(
            arena.allocator(),
            "(n) = 1; (n)++; --((n)); (n) += 1; (o.n) = n;",
            resolver,
        ),
    );
    const source = "(n) = 1; (n)++; ((n)) += 1; m = (n);";
    const parsed = try parse(arena.allocator(), source);
    const tree = parsed.tree;
    const result = try signal_edits(arena.allocator(), &tree, tree.root, resolver);
    try testing.expectEqual(@as(usize, 4), result.references.len);
    for (result.references[0..3]) |reference| try testing.expect(reference.write);
    try testing.expect(!result.references[3].write);
}

fn early_of(
    arena: std.mem.Allocator,
    source: []const u8,
    parameters: []const []const u8,
) !?[]const u8 {
    const parsed = try parse(arena, source);
    const tree = parsed.tree;
    const found = try early_error(arena, &tree, parameters) orelse return null;
    const n = tree.node(found.node);
    return try std.fmt.allocPrint(arena, "{s} {s} at {d}", .{
        @tagName(found.kind),
        tree.text(found.node),
        n.start,
    });
}

test "client_js: a name declared twice in one scope, as a module refuses it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    const refused = [_]struct { []const u8, []const u8 }{
        .{ "let a = 1; let a = 2;", "declared_twice a at 15" },
        .{ "const a = 1; var a;", "declared_twice a at 17" },
        .{ "var a; let a;", "declared_twice a at 11" },
        .{ "function a() {} let a;", "declared_twice a at 20" },
        .{ "class a {} const a = 1;", "declared_twice a at 17" },
        .{ "{ function f() {} function f() {} }", "declared_twice f at 27" },
        .{ "{ let a; { var a; } }", "declared_twice a at 15" },
        .{ "(function (a) { let a; })", "declared_twice a at 20" },
        .{ "(function (a, a) {})", "declared_twice a at 14" },
        .{ "((a, { b: a }) => a)", "declared_twice a at 10" },
        .{ "try {} catch (e) { let e; }", "declared_twice e at 23" },
        .{ "for (let i = 0; ;) { var i; }", "declared_twice i at 25" },
        .{ "for (const [k, k] of xs) {}", "declared_twice k at 15" },
        .{ "switch (x) { case 1: let a; break; case 2: let a; }", "declared_twice a at 47" },
        .{ "let operation = 1;", "declared_twice operation at 4" },
    };
    for (refused) |case| {
        const source, const expected = case;
        const found = try early_of(allocator, source, &.{ "$ks", "$kf", "operation" });
        try testing.expectEqualStrings(expected, found orelse "none");
    }
    const allowed = [_][]const u8{
        "var a; var a; function f() {} function f() {} var f;",
        "(function (a) { var a; function a() {} })",
        "let a; { let a; } (function () { let a; });",
        "try {} catch (e) { var e; }",
        "for (let i = 0; ;) { let i; }",
        "switch (x) { case 1: { let a; } case 2: { let a; } }",
        "const f = function a() { let a; };",
    };
    for (allowed) |source| {
        const found = try early_of(allocator, source, &.{ "$ks", "$kf", "operation" });
        try testing.expect(found == null);
    }
}

test "client_js: await outside an async function" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    const refused = [_]struct { []const u8, []const u8 }{
        .{ "await f();", "await_not_async await f() at 0" },
        .{ "(function () { await f(); })", "await_not_async await f() at 15" },
        .{ "(async function () { [1].map((x) => await x); })", "await_not_async await x at 36" },
        .{ "(function () { for await (const x of xs) {} })", "await_not_async await at 19" },
        .{ "let await = 1;", "await_not_async await at 4" },
        .{
            "(async function () { class A { static { await 1; } } })",
            "await_not_async await 1 at 40",
        },
    };
    for (refused) |case| {
        const source, const expected = case;
        const found = try early_of(allocator, source, &.{});
        try testing.expectEqualStrings(expected, found orelse "none");
    }
    const allowed = [_][]const u8{
        "(async function () { await f(); for await (const x of xs) {} })",
        "(async () => await f())",
        "async function save() { await f(); }",
        "({ async m() { await f(); } })",
        "(async function () { [1].map(async (x) => await x); })",
    };
    for (allowed) |source| try testing.expect(try early_of(allocator, source, &.{}) == null);
}

test "client_js: properties and labels are not names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const resolver: TestResolver = .{ .signals = &.{"a"} };
    try testing.expectEqualStrings(
        "x.a; ({ a: 1 }); a: for (;;) break a; o[$ks.a];",
        try compiled(arena.allocator(), "x.a; ({ a: 1 }); a: for (;;) break a; o[a];", resolver),
    );
}

test "client_js: a syntax error has a place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const parsed = try parse(arena.allocator(), "let a = 1;\nlet = ;");
    try testing.expect(parsed == .syntax_error);
    try testing.expect(parsed.syntax_error >= "let a = 1;\n".len);
}

test "client_js: the top-level names of a program" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const parsed = try parse(
        arena.allocator(),
        "let a = 1; function f() { var inner; } var v; const { c } = o;",
    );
    const tree = parsed.tree;
    const names = try top_level_names(arena.allocator(), &tree, tree.root);
    try testing.expect(names.contains("a"));
    try testing.expect(names.contains("f"));
    try testing.expect(names.contains("v"));
    try testing.expect(names.contains("c"));
    try testing.expect(!names.contains("inner"));
}
