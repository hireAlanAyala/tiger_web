//! Which files the client's build reads: the import closure of the
//! handler files, resolved by the build itself.
//!
//! The copy that runs (`annotation_client.zig`) holds the files this
//! closure reached and no other code. So what a render can call is in a
//! file the build read, and a file the build never read is not there to
//! be loaded: the loader's own resolution, where it differs from this
//! one, finds a file that was read or finds none and stops the start.
//!
//! The rule. Every import a read file names (`import`, `export ...
//! from`, `import()`, `require()`, `import x = require()`; never an
//! `import type`) is one of:
//!
//! - a package: a bare name (`tigerweb-node`, `node:fs`, `@scope/x/y`).
//!   The one exception to "the build read it": a package is not the
//!   project's code, and its files are not copied.
//! - a relative path (`./x`, `../lib/y.ts`) that resolves, by the rules
//!   below, to a file of the project in a language the build has a
//!   grammar for. That file is read in its turn.
//! - refused at the specifier: a path that resolves to nothing
//!   (`client_import_not_found`), to a file the build has no grammar
//!   for (`client_import_no_grammar`: `.tsx`, `.jsx`, `.json`, any
//!   other), outside the project or into `node_modules/` or `tigerweb/`
//!   (`client_import_leaves_project`); an alias, which the loader
//!   resolves from configuration the build does not read (`#name`, an
//!   absolute path, a URL: `client_import_alias`); and an `import()` or
//!   `require()` of anything but one plain string
//!   (`client_import_not_literal`).
//!
//! How a relative path resolves is what `tsx` 4.21.0 does under node
//! 22, measured (`packages/vectors/import_resolution.json`, written and
//! checked by `packages/ts/test/import_resolution_test.ts` against the
//! real loader; this file's test reads the same vectors). In the order
//! tried, the first that is a file:
//!
//!   `X.ts` `X.mts` `X.cts` `X.tsx`   that file
//!   `X.js`                           `X.ts`, `X.tsx`, `X.js`, `X.jsx`
//!   `X.jsx`                          `X.tsx`, `X.ts`, `X.jsx`, `X.js`
//!   `X.mjs`                          `X.mts`, `X.mjs`
//!   `X.cjs`                          `X.cts`, `X.cjs`
//!   anything else `P`                `P`, `P.ts`, `P.tsx`, `P.jsx`,
//!                                    `P.js`, `P.json`, then for a
//!                                    directory `P` its `index` by the
//!                                    same five
//!   `P/`                             the directory's `index` only
//!
//! `.tsx`, `.jsx` and `.json` are in the lists because the loader
//! tries them: where one is the first that exists the import is
//! refused, since the build has no grammar for them (a `.tsx` grammar
//! exists and is not linked: no handler file is one). `.mts`, `.cts`, `.mjs` and `.cjs`
//! are read with the TypeScript and JavaScript grammars.
//!
//! Limits, each with what an excess gets (a refusal on `stderr` and no
//! build; checked here):
//!
//! - `files_max`: the files of the scan and of the closure together,
//!   `build_diagnostic.files_max` (65,536): a diagnostic names its file
//!   in 16 bits.
//! - `file_size_max`, 1 MiB: the scan's own limit for a handler file; a
//!   helper is the same kind of file.
//! - `bytes_max`, 64 MiB: every file is held in memory once, with its
//!   tree; a project's own source is far below it, and a closure that
//!   reaches it has wandered into generated or vendored code, which
//!   belongs in a package.
//!
//! Each file is read once: `paths` holds every path given a file index,
//! and `close` asserts a path is never read again.

const std = @import("std");
const assert = std.debug.assert;

const diagnostic = @import("build_diagnostic.zig");
const literals_reader = @import("client_literals.zig");

const File = diagnostic.File;
const Kind = diagnostic.Kind;
const Literals = literals_reader.Literals;

pub const file_size_max = 1024 * 1024;
pub const bytes_max = 64 * 1024 * 1024;

comptime {
    assert(file_size_max <= bytes_max);
    assert(diagnostic.files_max <= std.math.maxInt(u16) + 1);
}

pub const EntryKind = enum { none, file, directory };

/// The project's directory, as the closure asks of it: paths from the
/// project's directory, `/` between their parts, no `.` or `..` part.
pub const Tree = struct {
    context: *anyopaque,
    kind_fn: *const fn (context: *anyopaque, path: []const u8) EntryKind,
    read_fn: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
    ) ReadError![]const u8,

    pub const ReadError = error{ OutOfMemory, FileTooBig, Unreadable };

    fn kind(tree: Tree, path: []const u8) EntryKind {
        return tree.kind_fn(tree.context, path);
    }

    fn read(tree: Tree, arena: std.mem.Allocator, path: []const u8) ReadError![]const u8 {
        return tree.read_fn(tree.context, arena, path);
    }
};

/// A file the closure starts from: a handler file, and whether it
/// holds a render (its closure is then read as pages).
pub const Root = struct { file: u16, page: bool };

pub const Member = struct {
    file: u16,
    /// From the project's directory: where its copy is laid out.
    project_path: []const u8,
    /// A file that holds a render reaches it: its literals are pieces
    /// of pages.
    page: bool,
    /// Its literals and calls, read once.
    read: Literals,
};

pub const Closure = struct {
    /// In the order reached: the roots first, in their order.
    members: []const Member,
};

pub const Error = error{ OutOfMemory, ClosureRefused };

/// What a specifier is.
pub const Resolution = union(enum) {
    package,
    /// A file of the project, by its path from the project's directory.
    file: []const u8,
    refused: struct { kind: Kind, name: []const u8 },
};

const implicit = [_][]const u8{ ".ts", ".tsx", ".jsx", ".js", ".json" };

const Rule = struct { extension: []const u8, tried: []const []const u8 };

const rules = [_]Rule{
    .{ .extension = ".ts", .tried = &.{".ts"} },
    .{ .extension = ".mts", .tried = &.{".mts"} },
    .{ .extension = ".cts", .tried = &.{".cts"} },
    .{ .extension = ".tsx", .tried = &.{".tsx"} },
    .{ .extension = ".js", .tried = &.{ ".ts", ".tsx", ".js", ".jsx" } },
    .{ .extension = ".jsx", .tried = &.{ ".tsx", ".ts", ".jsx", ".js" } },
    .{ .extension = ".mjs", .tried = &.{ ".mts", ".mjs" } },
    .{ .extension = ".cjs", .tried = &.{ ".cts", ".cjs" } },
};

/// The languages the build reads a file in, by its name.
pub fn grammar_of(path: []const u8) ?literals_reader.Language {
    const typescript = [_][]const u8{ ".ts", ".mts", ".cts" };
    const javascript = [_][]const u8{ ".js", ".mjs", ".cjs" };
    for (typescript) |extension| {
        if (std.mem.endsWith(u8, path, extension)) return .typescript;
    }
    for (javascript) |extension| {
        if (std.mem.endsWith(u8, path, extension)) return .javascript;
    }
    return null;
}

/// Whether a file of this name is code a loader runs: a file of the
/// handlers' directory that is, and that the closure did not reach, is
/// not copied (`annotation_client.zig`).
pub fn code_name(path: []const u8) bool {
    const extensions = [_][]const u8{
        ".ts", ".mts", ".cts", ".tsx", ".js", ".mjs", ".cjs", ".jsx", ".node", ".wasm",
    };
    for (extensions) |extension| {
        if (std.mem.endsWith(u8, path, extension)) return true;
    }
    return false;
}

/// `specifier`, written in the file at `importer` (a path from the
/// project's directory).
pub fn resolve(
    arena: std.mem.Allocator,
    tree: Tree,
    importer: []const u8,
    specifier: []const u8,
) error{OutOfMemory}!Resolution {
    const relative = std.mem.eql(u8, specifier, ".") or std.mem.eql(u8, specifier, "..") or
        std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../");
    if (!relative) {
        if (specifier.len == 0) return refused(.client_import_alias, "an empty name");
        if (specifier[0] == '#') return refused(.client_import_alias, "a `#` import");
        if (specifier[0] == '/') return refused(.client_import_alias, "an absolute path");
        if (std.mem.startsWith(u8, specifier, "node:")) return .package;
        const slash = std.mem.indexOfScalar(u8, specifier, '/') orelse specifier.len;
        if (std.mem.indexOfScalar(u8, specifier[0..slash], ':') != null) {
            return refused(.client_import_alias, "a URL");
        }
        return .package;
    }
    if (std.mem.indexOfAny(u8, specifier, "?#\\") != null) {
        return refused(.client_import_alias, "a path with `?`, `#` or `\\`");
    }
    const directory_only = specifier[specifier.len - 1] == '/' or
        std.mem.eql(u8, specifier, ".") or std.mem.eql(u8, specifier, "..") or
        std.mem.endsWith(u8, specifier, "/.") or std.mem.endsWith(u8, specifier, "/..");
    const path = try joined(arena, importer, specifier) orelse
        return refused(.client_import_leaves_project, "outside the project");
    if (outside(path)) |name| return refused(.client_import_leaves_project, name);

    if (!directory_only) {
        assert(path.len > 0);
        const rule: ?Rule = for (rules) |rule| {
            if (std.mem.endsWith(u8, path, rule.extension)) break rule;
        } else null;
        if (rule) |found| {
            const stem = path[0 .. path.len - found.extension.len];
            for (found.tried) |extension| {
                const candidate = try std.mem.concat(arena, u8, &.{ stem, extension });
                if (tree.kind(candidate) == .file) return file_found(candidate);
            }
            return refused(.client_import_not_found, path);
        }
        if (tree.kind(path) == .file) return file_found(path);
        for (implicit) |extension| {
            const candidate = try std.mem.concat(arena, u8, &.{ path, extension });
            if (tree.kind(candidate) == .file) return file_found(candidate);
        }
    }
    const directory = if (path.len == 0) "." else path;
    if (tree.kind(directory) == .directory) {
        for (implicit) |extension| {
            const candidate = if (path.len == 0)
                try std.mem.concat(arena, u8, &.{ "index", extension })
            else
                try std.mem.concat(arena, u8, &.{ path, "/index", extension });
            if (tree.kind(candidate) == .file) return file_found(candidate);
        }
    }
    return refused(.client_import_not_found, directory);
}

fn refused(kind: Kind, name: []const u8) Resolution {
    return .{ .refused = .{ .kind = kind, .name = name } };
}

fn file_found(path: []const u8) Resolution {
    if (grammar_of(path) == null) return refused(.client_import_no_grammar, path);
    return .{ .file = path };
}

/// A path that is not the project's own code, and why.
fn outside(path: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    const first = parts.first();
    if (std.mem.eql(u8, first, "tigerweb")) return "in tigerweb/, which the build writes";
    parts.reset();
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "node_modules")) return "in node_modules/";
    }
    return null;
}

/// The directory of `importer` and `specifier`, as one path from the
/// project's directory without `.` or `..` parts. Null: it leaves the
/// project's directory.
fn joined(
    arena: std.mem.Allocator,
    importer: []const u8,
    specifier: []const u8,
) error{OutOfMemory}!?[]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .{};
    var importer_parts = std.mem.tokenizeScalar(u8, importer, '/');
    while (importer_parts.next()) |part| {
        assert(!std.mem.eql(u8, part, "."));
        assert(!std.mem.eql(u8, part, ".."));
        try parts.append(arena, part);
    }
    // The importer's own name is no directory.
    assert(parts.items.len > 0);
    _ = parts.pop();
    var specifier_parts = std.mem.tokenizeScalar(u8, specifier, '/');
    while (specifier_parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
            continue;
        }
        try parts.append(arena, part);
    }
    return try std.mem.join(arena, "/", parts.items);
}

/// A path as `Tree` takes it: no `.` part, no empty part.
pub fn normalised(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .{};
    var given = std.mem.tokenizeScalar(u8, path, '/');
    while (given.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        assert(!std.mem.eql(u8, part, ".."));
        try parts.append(arena, part);
    }
    return std.mem.join(arena, "/", parts.items);
}

pub const Options = struct {
    /// The scanned directory as the scan's paths begin with it, and as
    /// a path from the project's directory. Null: the scan's paths are
    /// from the project's directory already.
    given: ?[]const u8 = null,
    project: []const u8 = "",
};

/// The closure of `roots`. A file it reaches that the scan did not
/// read is read from `tree` and added to `files`; a refusal is added
/// to `list` at the specifier. `error.ClosureRefused`: a limit was
/// passed or a file could not be read, said on `stderr`.
pub fn close(
    arena: std.mem.Allocator,
    list: *diagnostic.List,
    files: *std.ArrayList(File),
    roots: []const Root,
    tree: Tree,
    options: Options,
    stderr: anytype,
) (Error || @TypeOf(stderr).Error)!Closure {
    var paths: std.StringHashMapUnmanaged(u16) = .{};
    // A file of the scan is read from the bytes the scan read, under
    // the index the scan gave it.
    for (files.items, 0..) |file, index| {
        const path = try project_path_of(arena, file.path, options);
        try paths.put(arena, path, @intCast(index));
    }
    var members: std.ArrayListUnmanaged(Member) = .{};
    var member_of: std.AutoHashMapUnmanaged(u16, u32) = .{};
    var bytes: u64 = 0;
    for (roots) |root| {
        if (member_of.contains(root.file)) continue;
        const path = try project_path_of(arena, files.items[root.file].path, options);
        try member_of.put(arena, root.file, @intCast(members.items.len));
        try members.append(arena, try member_read(arena, files.items, root.file, path, false));
        bytes += files.items[root.file].content.len;
    }
    // Every member's imports, in the order reached. `members` grows as
    // the loop runs: bounded by `files_max`, each file a member once.
    var next: usize = 0;
    while (next < members.items.len) : (next += 1) {
        assert(members.items.len <= diagnostic.files_max);
        const member = members.items[next];
        for (imports_of(member.read)) |import| {
            const text = import.text orelse {
                list.add(diagnostic.make(.client_import_not_literal, member.file, import.span, .{
                    .annotation = null,
                    .name = "",
                }));
                continue;
            };
            const found = switch (try resolve(arena, tree, member.project_path, text)) {
                .package => continue,
                .file => |path| path,
                .refused => |refusal| {
                    list.add(diagnostic.make(refusal.kind, member.file, import.span, .{
                        .annotation = null,
                        .name = refusal.name,
                    }));
                    continue;
                },
            };
            const file: u16 = paths.get(found) orelse added: {
                if (files.items.len == diagnostic.files_max) {
                    try stderr.print("error: the handlers and the files they import are more " ++
                        "than {d} files\n", .{diagnostic.files_max});
                    return error.ClosureRefused;
                }
                const content = tree.read(arena, found) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.FileTooBig => {
                        try stderr.print("error: '{s}', which '{s}' imports, is larger than " ++
                            "{d} bytes: the build reads no larger file\n", .{
                            found, member.project_path, file_size_max,
                        });
                        return error.ClosureRefused;
                    },
                    error.Unreadable => {
                        try stderr.print("error: cannot read '{s}', which '{s}' imports\n", .{
                            found, member.project_path,
                        });
                        return error.ClosureRefused;
                    },
                };
                assert(content.len <= file_size_max);
                try files.append(.{ .path = found, .content = content });
                const index: u16 = @intCast(files.items.len - 1);
                // Read once: the path had no index until now.
                try paths.putNoClobber(arena, found, index);
                break :added index;
            };
            if (member_of.contains(file)) continue;
            bytes += files.items[file].content.len;
            if (bytes > bytes_max) {
                try stderr.print("error: the handlers and the files they import are more " ++
                    "than {d} bytes; the last reached is '{s}'\n", .{ bytes_max, found });
                return error.ClosureRefused;
            }
            try member_of.put(arena, file, @intCast(members.items.len));
            try members.append(arena, try member_read(arena, files.items, file, found, false));
        }
    }
    pages_mark(arena, members.items, &member_of, &paths, roots, tree) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    try configuration_check(arena, list, files, &paths, tree, stderr);
    return .{ .members = members.items };
}

/// The `tsconfig.json` files read: the project's and what it extends
/// by a relative path, one after the other. A chain is a handful; a
/// longer one is refused.
const configurations_max = 8;

/// The loader reads the project's `tsconfig.json` (from the directory
/// the server is started in, so for the copy too), and its `paths` and
/// `baseUrl` give a name that reads as a package's (`@lib/x`, `lib/x`)
/// to a file of the project: a file this closure, which follows
/// relative paths only, never read. Both are refused, in the project's
/// file and in each it extends by a relative path. One it extends by a
/// package's name is not read: its `paths` are relative to the package
/// and name the package's files, which are not the project's code.
fn configuration_check(
    arena: std.mem.Allocator,
    list: *diagnostic.List,
    files: *std.ArrayList(File),
    paths: *std.StringHashMapUnmanaged(u16),
    tree: Tree,
    stderr: anytype,
) (Error || @TypeOf(stderr).Error)!void {
    var queue: std.ArrayListUnmanaged([]const u8) = .{};
    try queue.append(arena, "tsconfig.json");
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const path = queue.items[next];
        if (tree.kind(path) != .file) continue;
        if (next == configurations_max or files.items.len == diagnostic.files_max) {
            try stderr.print("error: tsconfig.json extends more than {d} files, one after " ++
                "the other: the build reads each for `paths`, and reads no more\n", .{
                configurations_max,
            });
            return error.ClosureRefused;
        }
        const file: u16 = paths.get(path) orelse added: {
            const content = tree.read(arena, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileTooBig, error.Unreadable => {
                    try stderr.print("error: cannot read '{s}' (at most {d} bytes): the " ++
                        "build reads it for `paths`\n", .{ path, file_size_max });
                    return error.ClosureRefused;
                },
            };
            try files.append(.{ .path = path, .content = content });
            const index: u16 = @intCast(files.items.len - 1);
            try paths.putNoClobber(arena, path, index);
            break :added index;
        };
        const content = files.items[file].content;
        var strings: ConfigurationStrings = .{ .content = content };
        while (strings.next()) |string| {
            const text = content[string.start + 1 .. string.end - 1];
            if (!string.key) {
                if (!string.extends) continue;
                // A relative path names a file; anything else a package.
                if (!std.mem.startsWith(u8, text, "./") and
                    !std.mem.startsWith(u8, text, "../")) continue;
                const base = try joined(arena, path, text) orelse continue;
                const extended = if (std.mem.endsWith(u8, base, ".json"))
                    base
                else
                    try std.mem.concat(arena, u8, &.{ base, ".json" });
                const seen = for (queue.items) |queued| {
                    if (std.mem.eql(u8, queued, extended)) break true;
                } else false;
                if (!seen) try queue.append(arena, extended);
                continue;
            }
            const refused_key = std.mem.eql(u8, text, "paths") or
                std.mem.eql(u8, text, "baseUrl");
            if (!refused_key) continue;
            list.add(diagnostic.make(.client_tsconfig_paths, file, .{
                .start = string.start,
                .end = string.end,
            }, .{ .annotation = null, .name = text }));
        }
    }
}

/// The strings of a `tsconfig.json`, which is JSON with comments: each
/// with whether it is a key (a `:` follows it) and whether it is a
/// value of `extends` (the key's own value, or in its list).
const ConfigurationStrings = struct {
    content: []const u8,
    offset: u32 = 0,
    /// The last key was `extends`, and no other key came since.
    extends: bool = false,

    const String = struct { start: u32, end: u32, key: bool, extends: bool };

    fn next(strings: *ConfigurationStrings) ?String {
        const content = strings.content;
        while (strings.offset < content.len) {
            const at = strings.offset;
            const rest = content[at..];
            if (std.mem.startsWith(u8, rest, "//")) {
                const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                strings.offset = at + @as(u32, @intCast(end));
                continue;
            }
            if (std.mem.startsWith(u8, rest, "/*")) {
                const end = std.mem.indexOf(u8, rest[2..], "*/") orelse rest.len - 2;
                strings.offset = at + @as(u32, @intCast(@min(end + 4, rest.len)));
                continue;
            }
            if (content[at] != '"') {
                strings.offset = at + 1;
                continue;
            }
            var end: u32 = at + 1;
            while (end < content.len and content[end] != '"') {
                end += if (content[end] == '\\') 2 else 1;
            }
            end = @min(end + 1, @as(u32, @intCast(content.len)));
            strings.offset = end;
            const after = std.mem.trimLeft(u8, content[end..], " \t\r\n");
            const key = after.len > 0 and after[0] == ':';
            const string: String = .{
                .start = at,
                .end = end,
                .key = key,
                .extends = !key and strings.extends,
            };
            if (key) {
                assert(end - at >= 2);
                strings.extends = std.mem.eql(u8, content[at + 1 .. end - 1], "extends");
            }
            if (end - at < 2) return null;
            return string;
        }
        return null;
    }
};

/// Every member a root that holds a render reaches is a page's file.
fn pages_mark(
    arena: std.mem.Allocator,
    members: []Member,
    member_of: *const std.AutoHashMapUnmanaged(u16, u32),
    paths: *const std.StringHashMapUnmanaged(u16),
    roots: []const Root,
    tree: Tree,
) error{OutOfMemory}!void {
    var queue: std.ArrayListUnmanaged(u32) = .{};
    for (roots) |root| {
        if (!root.page) continue;
        const index = member_of.get(root.file).?;
        if (members[index].page) continue;
        members[index].page = true;
        try queue.append(arena, index);
    }
    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        assert(queue.items.len <= members.len);
        const member = members[queue.items[next]];
        for (imports_of(member.read)) |import| {
            const text = import.text orelse continue;
            const found = switch (try resolve(arena, tree, member.project_path, text)) {
                .file => |path| path,
                .package, .refused => continue,
            };
            // `close` gave every file a member; one it could not is a
            // limit it stopped at, and it did not come here.
            const index = member_of.get(paths.get(found).?).?;
            if (members[index].page) continue;
            members[index].page = true;
            try queue.append(arena, index);
        }
    }
}

fn imports_of(read: Literals) []const literals_reader.Import {
    return read.imports;
}

fn member_read(
    arena: std.mem.Allocator,
    files: []const File,
    file: u16,
    project_path: []const u8,
    page: bool,
) error{OutOfMemory}!Member {
    // A file the scan read in a language the client does not (a Zig
    // handler) has no imports the loader follows.
    const language = grammar_of(files[file].path) orelse return .{
        .file = file,
        .project_path = project_path,
        .page = page,
        .read = .{ .items = &.{}, .calls = &.{}, .imports = &.{}, .failure = null },
    };
    return .{
        .file = file,
        .project_path = project_path,
        .page = page,
        .read = try literals_reader.read(arena, files[file].content, language),
    };
}

/// A scanned file's path from the project's directory.
pub fn project_path_of(
    arena: std.mem.Allocator,
    path: []const u8,
    options: Options,
) error{OutOfMemory}![]const u8 {
    const given = options.given orelse return normalised(arena, path);
    if (!std.mem.startsWith(u8, path, given)) return normalised(arena, path);
    if (path.len == given.len or path[given.len] != '/') return normalised(arena, path);
    const rest = path[given.len + 1 ..];
    return normalised(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ options.project, rest }));
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

/// A project's directory in memory: its files by path.
pub const TestTree = struct {
    files: []const File,

    pub fn tree(test_tree: *TestTree) Tree {
        return .{ .context = test_tree, .kind_fn = kind_of, .read_fn = read_of };
    }

    fn kind_of(context: *anyopaque, path: []const u8) EntryKind {
        const test_tree: *TestTree = @ptrCast(@alignCast(context));
        for (test_tree.files) |file| {
            if (std.mem.eql(u8, file.path, path)) return .file;
        }
        for (test_tree.files) |file| {
            const inside = std.mem.eql(u8, path, ".") or
                (std.mem.startsWith(u8, file.path, path) and file.path[path.len] == '/');
            if (inside) return .directory;
        }
        return .none;
    }

    fn read_of(
        context: *anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
    ) Tree.ReadError![]const u8 {
        _ = arena;
        const test_tree: *TestTree = @ptrCast(@alignCast(context));
        for (test_tree.files) |file| {
            if (std.mem.eql(u8, file.path, path)) return file.content;
        }
        return error.Unreadable;
    }
};

const Vectors = struct {
    loader: []const u8,
    files: []const []const u8,
    cases: []const struct { specifier: []const u8, loads: ?[]const u8 },
};

test "client_closure: a relative import resolves as the loader's does (the measured vectors)" {
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const text = try std.fs.cwd().readFileAlloc(
        arena,
        "packages/vectors/import_resolution.json",
        1 << 20,
    );
    const vectors = try std.json.parseFromSliceLeaky(Vectors, arena, text, .{});
    try testing.expect(vectors.cases.len >= 40);
    const files = try arena.alloc(File, vectors.files.len);
    for (files, vectors.files) |*file, path| file.* = .{ .path = path, .content = "" };
    var test_tree: TestTree = .{ .files = files };
    for (vectors.cases) |case| {
        const found = try resolve(arena, test_tree.tree(), "src/importer.ts", case.specifier);
        const loads = case.loads orelse {
            if (found != .refused or found.refused.kind != .client_import_not_found) {
                std.debug.print("{s}: the loader finds nothing\n", .{case.specifier});
                return error.TestUnexpectedResult;
            }
            continue;
        };
        const agrees = switch (found) {
            .file => |path| std.mem.eql(u8, path, loads),
            .refused => |refusal| refusal.kind == .client_import_no_grammar and
                std.mem.eql(u8, refusal.name, loads) and grammar_of(loads) == null,
            .package => false,
        };
        if (!agrees) {
            std.debug.print("{s}: the loader loads {s}\n", .{ case.specifier, loads });
            return error.TestUnexpectedResult;
        }
    }
}

test "client_closure: what is a package, and what is refused before any file is asked for" {
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var test_tree: TestTree = .{ .files = &.{
        .{ .path = "src/a.ts", .content = "" },
        .{ .path = "lib/b.ts", .content = "" },
        .{ .path = "node_modules/p/index.js", .content = "" },
        .{ .path = "tigerweb/run/src/a.ts", .content = "" },
    } };
    const tree = test_tree.tree();
    const packages = [_][]const u8{ "tigerweb-node", "node:fs", "@scope/name/file.js", "a.b/c" };
    for (packages) |specifier| {
        try testing.expect(try resolve(arena, tree, "src/a.ts", specifier) == .package);
    }
    const cases = [_]struct { []const u8, Kind }{
        .{ "#lib/x", .client_import_alias },
        .{ "/etc/passwd", .client_import_alias },
        .{ "file:///x.js", .client_import_alias },
        .{ "data:text/javascript,1", .client_import_alias },
        .{ "", .client_import_alias },
        .{ "./a.ts?v=1", .client_import_alias },
        .{ "./a.ts#x", .client_import_alias },
        .{ "../../x.ts", .client_import_leaves_project },
        .{ "../node_modules/p/index.js", .client_import_leaves_project },
        .{ "../tigerweb/run/src/a.ts", .client_import_leaves_project },
        .{ "./missing.ts", .client_import_not_found },
        .{ "./", .client_import_not_found },
    };
    for (cases) |case| {
        const found = try resolve(arena, tree, "src/a.ts", case[0]);
        try testing.expect(found == .refused);
        try testing.expectEqual(case[1], found.refused.kind);
    }
    const there = try resolve(arena, tree, "src/a.ts", "../lib/b.js");
    try testing.expectEqualStrings("lib/b.ts", there.file);
}

test "client_closure: the closure reads each file once, and marks what a render reaches" {
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const on_disk = [_]File{
        .{ .path = "src/page.ts", .content = "import { card } from \"./views/card.ts\";\n" },
        .{ .path = "src/job.ts", .content = "import { mail } from \"../lib/mail.mts\";\n" },
        .{ .path = "src/views/card.ts", .content = "import \"../../lib/shared.js\";\n" ++
            "export * from \"./card.ts\";\n" },
        .{ .path = "lib/mail.mts", .content = "import \"./shared.js\";\n" },
        .{ .path = "lib/shared.js", .content = "import x from \"node:fs\";\n" },
        .{ .path = "lib/never.ts", .content = "" },
    };
    var test_tree: TestTree = .{ .files = &on_disk };
    var files = std.ArrayList(File).init(arena);
    try files.append(on_disk[0]);
    try files.append(on_disk[1]);
    var list: diagnostic.List = .{};
    const closure = try close(arena, &list, &files, &.{
        .{ .file = 0, .page = true },
        .{ .file = 1, .page = false },
    }, test_tree.tree(), .{}, std.io.null_writer);

    try testing.expectEqual(@as(u32, 0), list.errors_total);
    const expected = [_]struct { []const u8, bool }{
        .{ "src/page.ts", true },       .{ "src/job.ts", false },
        .{ "src/views/card.ts", true }, .{ "lib/mail.mts", false },
        .{ "lib/shared.js", true },
    };
    try testing.expectEqual(expected.len, closure.members.len);
    for (expected, closure.members) |want, member| {
        try testing.expectEqualStrings(want[0], member.project_path);
        try testing.expectEqualStrings(want[0], files.items[member.file].path);
        try testing.expectEqual(want[1], member.page);
    }
    try testing.expectEqual(expected.len, files.items.len);
}

test "client_closure: `paths` and `baseUrl` are refused, in what tsconfig.json extends too" {
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const on_disk = [_]File{
        .{ .path = "src/page.ts", .content = "import { card } from \"@lib/card\";\n" },
        .{ .path = "tsconfig.json", .content = "{\n  // \"paths\": in a comment\n" ++
            "  /* \"baseUrl\": \".\" */\n" ++
            "  \"extends\": [\"@tsconfig/node22/tsconfig.json\", \"./config/base\"],\n" ++
            "  \"compilerOptions\": { \"strict\": true, \"types\": [\"paths\"] }\n}\n" },
        .{ .path = "config/base.json", .content = "{ \"extends\": \"../tsconfig.json\",\n" ++
            "\"compilerOptions\": { \"baseUrl\": \"..\", \"paths\": {} } }\n" },
    };
    var test_tree: TestTree = .{ .files = &on_disk };
    var files = std.ArrayList(File).init(arena);
    try files.append(on_disk[0]);
    var list: diagnostic.List = .{};
    _ = try close(arena, &list, &files, &.{
        .{ .file = 0, .page = true },
    }, test_tree.tree(), .{}, std.io.null_writer);

    try testing.expectEqual(@as(u32, 2), list.errors_total);
    for (list.errors_slice(), [_][]const u8{ "baseUrl", "paths" }) |found, name| {
        try testing.expectEqual(Kind.client_tsconfig_paths, found.kind);
        try testing.expectEqualStrings("config/base.json", files.items[found.file].path);
        try testing.expectEqualStrings(name, found.name.slice());
    }
}
