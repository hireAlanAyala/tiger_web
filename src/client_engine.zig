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
//! the tool's own tests (`join` asserts; bundle.js throws). The table
//! holds a project's code, so neither reads it: it is written as it is,
//! but for its last line, which is the same for every project
//! (`table_exports`) and is taken off by its length.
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

/// What the table gives the engine, in the table's order. The table
/// declares each as a plain `const` and ends with `table_exports`.
pub const table_names = "development, routes, codes, handlers, texts, attrs, scripts";

/// The table's last line: its one line of module syntax, the same for
/// every project. As a module the table is whole with it (node checks
/// it; the engine's tests import it); the joiner takes it off by its
/// length.
pub const table_exports = "export { " ++ table_names ++ " }\n";

/// The engine's file for `table`, the build's (`client_build.zig`).
///
/// The table holds a project's code, so nothing of it is read here: it
/// is one opaque region, written as it is between two texts fixed when
/// this tool was compiled. Only the engine's own modules, which are part
/// of the tool, are read for `import` and `export`. Whatever a project
/// writes in a handler, a binding or a comment, no line of it is taken
/// for module syntax.
pub fn join(arena: std.mem.Allocator, table: []const u8) ![]const u8 {
    assert(table.len > table_exports.len);
    assert(std.mem.endsWith(u8, table, table_exports));
    const region = table[0 .. table.len - table_exports.len];
    var out = std.ArrayList(u8).init(arena);
    try out.appendSlice("\"use strict\";\n(() => {\n");
    for (modules, 0..) |module, index| {
        try out.writer().print("// {s}\nconst module{d} = (() => {{\n", .{ module.name, index });
        if (module.text) |text| {
            try linked(arena, &out, text, index);
        } else {
            try out.appendSlice(region);
            try out.appendSlice("\nreturn { " ++ table_names ++ " };");
        }
        try out.appendSlice("\n})();\n");
    }
    try out.appendSlice("})();\n");
    return out.items;
}

/// An engine module's text, its imports bound to the scopes before it
/// and its exports returned at its end. Every line of it is read or is
/// no module syntax; an import of a module that is not joined before it
/// stops the tool's own tests.
fn linked(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    index: usize,
) !void {
    var exports = std.ArrayList([]const u8).init(arena);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append('\n');
        first = false;
        if (import_read(line)) |import| {
            // Not joined before it: bundle.js throws.
            const scope = scope_of(import.from, index) orelse unreachable;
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
        if (export_read(line)) |name| {
            try exports.append(name);
            try out.appendSlice(line["export ".len..]);
            continue;
        }
        assert(!module_syntax(line));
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

    const region = "const development = false\n" ++
        "const routes = {\n}\n";
    const file = try join(arena.allocator(), region ++ table_exports);
    try testing.expect(std.mem.startsWith(u8, file, "\"use strict\";\n(() => {\n" ++
        "// ./vendor/morph.js\nconst module0 = (() => {\n"));
    try testing.expect(std.mem.endsWith(u8, file, "\n})();\n})();\n"));
    try testing.expect(std.mem.indexOf(u8, file, "// ./project.generated.js\n" ++
        "const module4 = (() => {\n" ++
        region ++
        "\nreturn { " ++ table_names ++ " };\n})();\n" ++
        "// ./engine.js\nconst module5 = (() => {\n") != null);
    // The engine's imports are the scopes before it.
    try testing.expect(std.mem.indexOf(u8, file, "\nconst { morph } = module0;\n") != null);
    try testing.expect(std.mem.indexOf(u8, file, "\nconst arrival = module3;\n") != null);
    try testing.expect(std.mem.indexOf(u8, file, "\nconst { development, routes, handlers, " ++
        "texts, attrs, scripts, codes } = module4;\n") != null);
    try testing.expect(std.mem.indexOf(u8, file, "\nreturn { operation };\n})();\n") != null);

    // The file follows the table.
    const other = try join(arena.allocator(), "const development = true\n" ++ table_exports);
    try testing.expect(!std.mem.eql(u8, file, other));
    try testing.expectEqualStrings(file, try join(arena.allocator(), region ++ table_exports));
}

test "client_engine: the table is one opaque region, whatever it holds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Every line the joiner reads in an engine module, and every way a
    // project's code can hold one: at a line's start in a comment, in a
    // template literal, in a string continued over a line, after white
    // space, and as real syntax (a dynamic import).
    const region =
        \\const handlers = {
        \\  1: function () { /*
        \\export const evil = 1 */ alert(1) },
        \\  2: function () { return `
        \\export function f() {}
        \\export class C {}
        \\export let l
        \\export default 1
        \\export { a }
        \\export * from './x.js'
        \\import { morph } from './vendor/morph.js'
        \\import * as arrival from './arrival.js'
        \\import x from './x.js'
        \\` },
        \\  3: function () { return "\\
        \\export const s = 1" },
        \\  4: function () { // export const c = 1
        \\    <!-- export const h = 1
        \\    return import('./left.js') },
        \\}
        \\
    ;
    const file = try join(arena.allocator(), region ++ table_exports);
    // The region is in the file byte for byte, between the two fixed
    // texts, and what the scope returns is the fixed names.
    const scope = "// ./project.generated.js\nconst module4 = (() => {\n" ++ region ++
        "\nreturn { " ++ table_names ++ " };\n})();\n// ./engine.js\n";
    try testing.expect(std.mem.indexOf(u8, file, scope) != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, file, region));
    try testing.expect(std.mem.indexOf(u8, file, "evil,") == null);
    try testing.expect(std.mem.indexOf(u8, file, ", evil") == null);
    // The same file but for the region: nothing of it moved anything.
    const plain = try join(arena.allocator(), "const handlers = {}\n" ++ table_exports);
    const before = std.mem.indexOf(u8, file, region).?;
    try testing.expectEqualStrings(plain[0..before], file[0..before]);
    try testing.expectEqualStrings(
        plain[before + "const handlers = {}\n".len ..],
        file[before + region.len ..],
    );
}

test "client_engine: a module is bound only to the modules joined before it" {
    for (modules, 0..) |module, index| {
        // Never itself, never one after it.
        try testing.expect(scope_of(module.name, index) == null);
        for (modules[index..]) |later| {
            try testing.expect(scope_of(later.name, index) == null);
        }
        for (modules[0..index], 0..) |earlier, scope| {
            try testing.expectEqual(@as(?usize, scope), scope_of(earlier.name, index));
        }
    }
    try testing.expect(scope_of("./nowhere.js", modules.len) == null);
}

test "client_engine: the names the table gives are the names the engine takes" {
    // The engine's import of the table, the one line that names them.
    const engine = for (modules) |module| {
        if (std.mem.eql(u8, module.name, "./engine.js")) break module.text.?;
    } else unreachable;
    var lines = std.mem.splitScalar(u8, engine, '\n');
    const taken = while (lines.next()) |line| {
        const import = import_read(line) orelse continue;
        if (std.mem.eql(u8, import.from, "./project.generated.js")) break import.names;
    } else return error.TestUnexpectedResult;
    var given_count: u32 = 0;
    var given = std.mem.splitSequence(u8, table_names, ", ");
    while (given.next()) |name| : (given_count += 1) {
        var found = false;
        var names = std.mem.splitSequence(u8, taken, ", ");
        while (names.next()) |candidate| {
            if (std.mem.eql(u8, candidate, name)) found = true;
        }
        try testing.expect(found);
    }
    try testing.expectEqual(std.mem.count(u8, taken, ", ") + 1, given_count);
}
