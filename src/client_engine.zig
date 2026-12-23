//! The engine's file: the one file a browser loads
//! (`docs/plans/client-travel.md`, section 3). The engine's modules
//! (`packages/client/src/`), compiled into the build tool, joined with a
//! project's table (`client_build.zig`'s `project.generated.js`) into
//! one classic script. No bundler, no minifier and no node: each module
//! becomes a function scope that returns its exports, in an order where
//! every module comes after what it imports. The file depends on the
//! modules' bytes and the table's alone, so its digest names it: the
//! build's stamp (`engine_build`) and the file's address.
//!
//! The form is `packages/client/bundle.js`'s, byte for byte: the
//! engine's own tests join the same modules with it in node, with no
//! build tool at hand, and `test-project` compares the two on a real
//! project's table (`project_tests_client.zig`). Both read the same
//! small subset of module syntax, each on a line of its own:
//!
//!     import { a, b } from './x.js'      import * as x from './x.js'
//!     export const | let | function | class <name>
//!
//! An engine module that writes any other `import` or `export` stops
//! the tool's own tests (`join` asserts; bundle.js throws). The table is
//! the build's own text and holds a project's code: a line of it that
//! begins with `import` (a dynamic import) is left as it is.
//!
//! The modules reach this file as a module of the binary that is
//! compiled (`packages/client/kissly_engine_sources.zig`,
//! `client_engine_add` in `build.zig`): they are outside `src/`, and a
//! file embeds only what is under its module's root.

const std = @import("std");
const assert = std.debug.assert;
const sources = @import("kissly_engine_sources");

pub const Module = struct {
    /// As an import names it.
    name: []const u8,
    /// Null: the project's table.
    text: ?[]const u8,
};

/// Every module, after the ones it imports: bundle.js's list.
pub const modules = [_]Module{
    .{ .name = "./vendor/morph.js", .text = sources.vendor_morph },
    .{ .name = "./signals_script.js", .text = sources.signals_script },
    .{ .name = "./wire.js", .text = sources.wire },
    .{ .name = "./arrival.js", .text = sources.arrival },
    .{ .name = "./project.generated.js", .text = null },
    .{ .name = "./engine.js", .text = sources.engine },
};

comptime {
    var tables: u32 = 0;
    for (modules) |module| {
        if (module.text == null) tables += 1;
    }
    assert(tables == 1);
}

/// The engine's file for `table`.
pub fn join(arena: std.mem.Allocator, table: []const u8) ![]const u8 {
    assert(table.len > 0);
    var out = std.ArrayList(u8).init(arena);
    try out.appendSlice("\"use strict\";\n(() => {\n");
    for (modules, 0..) |module, index| {
        try out.writer().print("// {s}\nconst module{d} = (() => {{\n", .{ module.name, index });
        try linked(arena, &out, module.text orelse table, index, module.text != null);
        try out.appendSlice("\n})();\n");
    }
    try out.appendSlice("})();\n");
    return out.items;
}

/// A module's text, its imports bound to the scopes before it and its
/// exports returned at its end. `strict`: an engine's module, every
/// line of which is read or is no module syntax.
fn linked(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    index: usize,
    strict: bool,
) !void {
    var exports = std.ArrayList([]const u8).init(arena);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append('\n');
        first = false;
        if (import_read(line)) |import| {
            if (scope_of(import.from, index)) |scope| {
                switch (import.form) {
                    .named => try out.writer().print(
                        "const {{ {s} }} = module{d};",
                        .{ import.names, scope },
                    ),
                    .all => try out.writer().print(
                        "const {s} = module{d};",
                        .{ import.names, scope },
                    ),
                }
                continue;
            }
            // Not bundled before it: bundle.js throws.
            assert(!strict);
        } else if (export_read(line)) |name| {
            try exports.append(name);
            try out.appendSlice(line["export ".len..]);
            continue;
        } else if (strict) {
            assert(!module_syntax(line));
        }
        try out.appendSlice(line);
    }
    assert(exports.items.len > 0);
    try out.appendSlice("\nreturn { ");
    for (exports.items, 0..) |name, position| {
        if (position > 0) try out.appendSlice(", ");
        try out.appendSlice(name);
    }
    try out.appendSlice(" };");
}

/// The module named `from`, if it is joined before the one at `index`.
fn scope_of(from: []const u8, index: usize) ?usize {
    for (modules[0..index], 0..) |module, scope| {
        if (std.mem.eql(u8, module.name, from)) return scope;
    }
    return null;
}

const Import = struct {
    form: enum { named, all },
    /// The names between the braces, or the one name after `* as`.
    names: []const u8,
    from: []const u8,
};

fn word_char(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

/// `import { a, b } from './x.js'` or `import * as x from './x.js'`, the
/// whole line.
fn import_read(line: []const u8) ?Import {
    const named = "import { ";
    const all = "import * as ";
    if (std.mem.startsWith(u8, line, named)) {
        var end = named.len;
        while (end < line.len) : (end += 1) {
            const char = line[end];
            if (!word_char(char) and char != ',' and char != ' ') break;
        }
        // The names end at the space before the brace.
        if (end < named.len + 2) return null;
        if (line[end - 1] != ' ') return null;
        const from = from_read(line[end..], "} from '") orelse return null;
        return .{ .form = .named, .names = line[named.len .. end - 1], .from = from };
    }
    if (std.mem.startsWith(u8, line, all)) {
        var end = all.len;
        while (end < line.len and word_char(line[end])) end += 1;
        if (end == all.len) return null;
        const from = from_read(line[end..], " from '") orelse return null;
        return .{ .form = .all, .names = line[all.len..end], .from = from };
    }
    return null;
}

/// `rest` is `prefix`, a path that begins with a dot, a quote, and
/// nothing more.
fn from_read(rest: []const u8, prefix: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest, prefix)) return null;
    const path = rest[prefix.len..];
    const quote = std.mem.indexOfScalar(u8, path, '\'') orelse return null;
    if (quote != path.len - 1) return null;
    if (quote < 2) return null;
    if (path[0] != '.') return null;
    return path[0..quote];
}

/// `export const|let|function|class <name>` at the line's start: the
/// name.
fn export_read(line: []const u8) ?[]const u8 {
    const prefix = "export ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    for ([_][]const u8{ "const ", "let ", "function ", "class " }) |keyword| {
        if (!std.mem.startsWith(u8, rest, keyword)) continue;
        var end = keyword.len;
        while (end < rest.len and word_char(rest[end])) end += 1;
        if (end == keyword.len) return null;
        return rest[keyword.len..end];
    }
    return null;
}

/// A line that begins, after white space, with the word `import` or
/// `export`.
fn module_syntax(line: []const u8) bool {
    const trimmed = std.mem.trimLeft(u8, line, " \t\r\x0b\x0c");
    for ([_][]const u8{ "import", "export" }) |word| {
        if (!std.mem.startsWith(u8, trimmed, word)) continue;
        if (trimmed.len == word.len) return true;
        const next = trimmed[word.len];
        if (!std.ascii.isAlphanumeric(next) and next != '_') return true;
    }
    return false;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "client_engine: the lines of module syntax the joiner reads" {
    const named = import_read("import { a, $b } from './x.js'").?;
    try testing.expectEqualStrings("a, $b", named.names);
    try testing.expectEqualStrings("./x.js", named.from);
    try testing.expect(named.form == .named);
    const all = import_read("import * as arrival from './arrival.js'").?;
    try testing.expectEqualStrings("arrival", all.names);
    try testing.expectEqualStrings("./arrival.js", all.from);
    try testing.expect(all.form == .all);
    for ([_][]const u8{
        "import { a } from 'x.js'",
        "import { a } from './x.js';",
        "import {a} from './x.js'",
        "import { } from './x.js'",
        "import { a } from '.'",
        " import { a } from './x.js'",
        "import x from './x.js'",
        "import * as  from './x.js'",
        "import('./x.js')",
    }) |line| {
        try testing.expect(import_read(line) == null);
    }
    try testing.expectEqualStrings("a", export_read("export const a = 1").?);
    try testing.expectEqualStrings("B$", export_read("export class B$ extends Error {}").?);
    try testing.expectEqualStrings("f", export_read("export function f(a) {").?);
    try testing.expectEqualStrings("l", export_read("export let l").?);
    for ([_][]const u8{
        "export default 1",
        "export { a }",
        " export const a = 1",
        "export const  a = 1",
        "export async function f() {}",
    }) |line| {
        try testing.expect(export_read(line) == null);
    }
    try testing.expect(module_syntax("export default 1"));
    try testing.expect(module_syntax("  import('./x.js')"));
    try testing.expect(module_syntax("\timport"));
    try testing.expect(!module_syntax("imports.push(1)"));
    try testing.expect(!module_syntax("const a = import_x"));
    try testing.expect(!module_syntax("// import { a } from './x.js'"));
}

test "client_engine: the file is the modules in order, each a scope, around the table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const table = "export const development = false\n" ++
        "export const routes = {\n}\n" ++
        "  import('./left.js')\n";
    const file = try join(arena.allocator(), table);
    try testing.expect(std.mem.startsWith(u8, file, "\"use strict\";\n(() => {\n" ++
        "// ./vendor/morph.js\nconst module0 = (() => {\n"));
    try testing.expect(std.mem.endsWith(u8, file, "\n})();\n})();\n"));
    // The table: its exports returned, its other lines as they are.
    try testing.expect(std.mem.indexOf(u8, file, "// ./project.generated.js\n" ++
        "const module4 = (() => {\n" ++
        "const development = false\n" ++
        "const routes = {\n}\n" ++
        "  import('./left.js')\n" ++
        "\nreturn { development, routes };\n})();\n" ++
        "// ./engine.js\nconst module5 = (() => {\n") != null);
    // The engine's imports are the scopes before it.
    try testing.expect(std.mem.indexOf(u8, file, "\nconst { morph } = module0;\n") != null);
    try testing.expect(std.mem.indexOf(u8, file, "\nconst arrival = module3;\n") != null);
    try testing.expect(std.mem.indexOf(u8, file, "\nconst { development, routes, handlers, " ++
        "texts, attrs, scripts, codes } = module4;\n") != null);
    try testing.expect(std.mem.indexOf(u8, file, "\nreturn { operation };\n})();\n") != null);
    // No line of module syntax is left but the table's own.
    var lines = std.mem.splitScalar(u8, file, '\n');
    var left: u32 = 0;
    while (lines.next()) |line| {
        if (module_syntax(line)) left += 1;
    }
    try testing.expectEqual(@as(u32, 1), left);

    // The file follows the table.
    const other = try join(arena.allocator(), "export const development = true\n");
    try testing.expect(!std.mem.eql(u8, file, other));
    try testing.expectEqualStrings(file, try join(arena.allocator(), table));
}
