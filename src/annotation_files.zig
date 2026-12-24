//! The build's side of the files a project's server serves
//! (`framework/files.zig`, `docs/plans/client-travel.md`, section 4):
//! what the project file says of them, and the files written beside it
//! for the server's compile to embed.
//!
//! The engine's file (`client_engine.zig`) is written to
//! `kissly.generated.js` beside the project file, which embeds it: the
//! project file is the root of the project's module, and a file embeds
//! only what is under its module's root. The project file then holds
//!
//!     engine_build   the first 16 bytes of the SHA-256 of that file
//!     engine_pages   by operation value, the engine's pages
//!     files          the table the server serves from
//!
//! and nothing of these when the project writes no client syntax and
//! has no file of its own: its server is the one built before them.
//!
//! A project's own files are those of its `assets/` directory
//! (`client_assets.zig` has the rules): read here, each written under
//! `assets/` beside the project file as it is served (a stylesheet with
//! its addresses rewritten) and embedded from there. What is refused of
//! them is said in the build's words, against the file under `assets/`.
//!
//! The engine's pages are every operation a navigation reaches that a
//! sidecar renders: a GET route, a handler in a sidecar's language. A
//! project that writes the client's syntax is the engine's whole: the
//! build put the engine's script element after every `<head>` it found
//! (`client_build.zig`), so every page loads the engine, and every
//! page's answer is the engine's document. A Zig handler's page is not
//! (`src/app.zig` refuses one: its render makes no list).
//!
//! Its own file because `annotation_scanner.zig` is near the blob limit.

const std = @import("std");
const assert = std.debug.assert;

const scanner = @import("annotation_scanner.zig");
const annotation_client = @import("annotation_client.zig");
const client_assets = @import("client_assets.zig");
const client_build = @import("client_build.zig");
const diagnostic = @import("build_diagnostic.zig");
const files = @import("framework/files.zig");

const Annotation = scanner.Annotation;
const OperationEntry = scanner.OperationEntry;

/// The engine's file, beside the project file.
pub const engine_file_name = client_build.engine_file_name;

/// A project's own files, from the project's directory; and where they
/// are written as served, beside the project file.
pub const assets_dir = "assets";

/// A project's files as read: the table, and what was refused of them.
pub const Assets = struct {
    table: client_assets.Table,
    refusals: []const client_assets.Refusal,
    /// The files as read, in the table's order: what a refusal's span
    /// is in.
    read: []const client_assets.Asset,
    /// What is refused of the directory itself.
    directory: ?Directory = null,
};

pub const Directory = struct {
    kind: diagnostic.Kind,
    name: []const u8,
    /// The directory the refusal is of, by its path under `assets/`:
    /// empty for `assets` itself.
    path: []const u8 = "",

    /// The order in which one refusal is kept of several
    /// (`directory_refuse`): by kind, then path, then name, none of
    /// which depends on the order the system lists a directory in.
    fn before(a: Directory, b: Directory) bool {
        if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        const path_order = std.mem.order(u8, a.path, b.path);
        if (path_order != .eq) return path_order == .lt;
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

/// How much of `assets/` the walk lists before it refuses. Ours, not
/// TigerBeetle's: always `files`' limits but in this file's tests,
/// which pass smaller ones so that a tree past them is made in
/// milliseconds.
const Bounds = struct {
    directories_max: u32 = files.assets_directories_max,
    entries_max: u32 = files.assets_entries_max,
};

/// A project with no file of its own.
pub const assets_none: Assets = .{ .table = client_assets.empty, .refusals = &.{}, .read = &.{} };

/// Reads the files of `assets/` in the working directory, the
/// project's, and makes their table. No directory: no file. What the
/// system refuses is a refusal of the build's, never an error of this
/// program's: `assets` that is not a directory (a file, or a link,
/// which is not followed), a directory under it that cannot be listed,
/// a file that cannot be read, a directory too deep for a file in it
/// to be served, more directories or entries than the walk lists.
pub fn assets_read(arena: std.mem.Allocator) !Assets {
    return assets_read_in(arena, std.fs.cwd());
}

pub fn assets_read_in(arena: std.mem.Allocator, project: std.fs.Dir) !Assets {
    return assets_walk(arena, project, .{});
}

fn assets_walk(arena: std.mem.Allocator, project: std.fs.Dir, bounds: Bounds) !Assets {
    assert(bounds.directories_max > 0);
    assert(bounds.entries_max > bounds.directories_max);
    var read = std.ArrayList(client_assets.Asset).init(arena);
    var dir = project.openDir(assets_dir, .{ .iterate = true, .no_follow = true }) catch |err| {
        switch (err) {
            error.FileNotFound => return assets_none,
            // A link is refused by the system as one or the other.
            error.NotDir, error.SymLinkLoop => {},
            else => return .{
                .table = client_assets.empty,
                .refusals = &.{},
                .read = &.{},
                .directory = .{ .kind = .asset_unreadable, .name = @errorName(err) },
            },
        }
        return .{
            .table = client_assets.empty,
            .refusals = &.{},
            .read = &.{},
            .directory = .{ .kind = .assets_not_directory, .name = "" },
        };
    };
    defer dir.close();

    var directory: ?Directory = null;
    // The directories still to be listed, by their path under
    // `assets/`: the empty path is `assets/` itself. Not the standard
    // library's walker: its walk is left at the first directory that
    // cannot be listed in whatever order the system lists them, so
    // what it had read depended on the filesystem (ext4 lists by a
    // hash seeded per filesystem), and it takes the system's word for
    // what an entry is, which some filesystems do not give.
    //
    // Every loop of the walk is bounded: the directories found (each
    // listed once: no link is followed), the entries the system gives,
    // and the depth, by the length of a directory's path. Past the
    // first two the walk stops and the build refuses, naming the
    // directory it was listing; what it had read is not served.
    var pending = std.ArrayList([]const u8).init(arena);
    try pending.append("");
    var directories_found: u32 = 0;
    var entries_given: u32 = 0;
    // One past the most the table holds: the build says there are too
    // many, and reads no further.
    walk: while (read.items.len < files.assets_max + 1) {
        const prefix = pending.pop() orelse break;
        var listed = if (prefix.len == 0) dir else dir.openDir(prefix, .{
            .iterate = true,
            .no_follow = true,
        }) catch |err| {
            // A directory under `assets/` that cannot be listed: said,
            // and the rest is read all the same.
            directory_refuse(&directory, .{ .kind = .asset_unreadable, .name = @errorName(err) });
            continue;
        };
        defer if (prefix.len != 0) listed.close();

        var entries = listed.iterate();
        while (read.items.len < files.assets_max + 1) {
            const entry = entries.next() catch |err| {
                directory_refuse(&directory, .{
                    .kind = .asset_unreadable,
                    .name = @errorName(err),
                });
                break;
            } orelse break;
            entries_given += 1;
            if (entries_given > bounds.entries_max) {
                directory = .{ .kind = .assets_too_many_entries, .name = "", .path = prefix };
                break :walk;
            }
            const name = if (prefix.len == 0)
                try arena.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.name });
            const kind = entry_kind(listed, entry.name, entry.kind) catch |err| {
                if (client_assets.hidden(name)) continue;
                try read.append(.{
                    .name = name,
                    .bytes = "",
                    .size = 0,
                    .unreadable = @errorName(err),
                });
                continue;
            };
            if (kind == .directory) {
                // Nothing under a hidden directory is served: it is not
                // listed (a `.git` or a cache is often large).
                if (client_assets.hidden(name)) continue;
                if (name.len > files.directory_size_max) {
                    // No file in it could have an address: not listed,
                    // which bounds how deep the walk goes.
                    directory_refuse(&directory, .{
                        .kind = .asset_directory_too_deep,
                        .name = "",
                        .path = name,
                    });
                    continue;
                }
                directories_found += 1;
                if (directories_found > bounds.directories_max) {
                    directory = .{
                        .kind = .assets_too_many_directories,
                        .name = "",
                        .path = prefix,
                    };
                    break :walk;
                }
                try pending.append(name);
                assert(pending.items.len <= bounds.directories_max + 1);
                continue;
            }
            if (client_assets.hidden(name)) continue;
            if (kind != .file) {
                try read.append(.{ .name = name, .bytes = "", .size = 0, .other = true });
                continue;
            }
            try read.append(file_read(arena, dir, name, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .{ .name = name, .bytes = "", .size = 0, .unreadable = @errorName(err) },
            });
        }
    }
    assert(directories_found <= bounds.directories_max + 1);
    assert(entries_given <= bounds.entries_max + 1);
    std.mem.sort(client_assets.Asset, read.items, {}, client_assets.name_before);
    var refusals = std.ArrayList(client_assets.Refusal).init(arena);
    const table = try client_assets.build(arena, read.items, &refusals);
    assert(table.built.len == read.items.len);
    return .{
        .table = table,
        .refusals = refusals.items,
        .read = read.items,
        .directory = directory,
    };
}

/// The one refusal of a directory the build says: of several, the
/// first in `Directory.before`, so that it is the same in whatever
/// order the system listed them. A refusal that stops the walk is not
/// given here: it replaces any other, being the last.
fn directory_refuse(directory: *?Directory, refusal: Directory) void {
    assert(refusal.kind == .asset_unreadable or refusal.kind == .asset_directory_too_deep);
    if (directory.*) |held| {
        if (!refusal.before(held)) return;
    }
    directory.* = refusal;
}

/// What an entry of a directory is. The system says with the entry on
/// most filesystems; where it does not (`unknown`: `d_type` is
/// optional, and some network and older filesystems leave it out) the
/// entry itself is asked, never what a link names. Without this a
/// file there would be refused as no file, and a directory not read.
fn entry_kind(
    dir: std.fs.Dir,
    name: []const u8,
    listed: std.fs.Dir.Entry.Kind,
) !std.fs.Dir.Entry.Kind {
    if (listed != .unknown) return listed;
    const stat = try std.posix.fstatat(dir.fd, name, std.posix.AT.SYMLINK_NOFOLLOW);
    const format = stat.mode & std.posix.S.IFMT;
    return switch (format) {
        std.posix.S.IFREG => .file,
        std.posix.S.IFDIR => .directory,
        std.posix.S.IFLNK => .sym_link,
        else => .unknown,
    };
}

fn file_read(
    arena: std.mem.Allocator,
    dir: std.fs.Dir,
    path: []const u8,
    name: []const u8,
) !client_assets.Asset {
    const stat = try dir.statFile(path);
    const bytes = if (stat.size > files.file_size_max)
        ""
    else
        try dir.readFileAlloc(arena, path, files.file_size_max);
    return .{ .name = name, .bytes = bytes, .size = @max(stat.size, bytes.len) };
}

/// Says what was refused of the project's files: each against its file
/// under `assets/`, which joins the scan's files for the report. A
/// stylesheet is shown where it names what is refused; of any other
/// file nothing is shown, the refusal being of the file itself.
pub fn assets_report(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    scan_files: *std.ArrayList(diagnostic.File),
    assets: Assets,
) !void {
    if (assets.directory) |directory| {
        const path = if (directory.path.len == 0)
            assets_dir
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ assets_dir, directory.path });
        try scan_files.append(.{ .path = path, .content = "" });
        diagnostics.add(diagnostic.make(
            directory.kind,
            @intCast(scan_files.items.len - 1),
            .{ .start = 0, .end = 0 },
            .{ .annotation = null, .name = directory.name },
        ));
    }
    const indexes = try arena.alloc(?u16, assets.read.len);
    @memset(indexes, null);
    for (assets.refusals) |refusal| {
        const asset = assets.read[refusal.asset];
        const placed = refusal.end > refusal.start;
        if (indexes[refusal.asset] == null) {
            indexes[refusal.asset] = @intCast(scan_files.items.len);
            try scan_files.append(.{
                .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ assets_dir, asset.name }),
                .content = if (placed) asset.bytes else "",
            });
        }
        const index = indexes[refusal.asset].?;
        // A file is shown or not: a stylesheet's refusals are all of
        // places in it, or (its size, its name) come before it is read.
        if (placed) assert(scan_files.items[index].content.len == asset.bytes.len);
        if (!placed) assert(scan_files.items[index].content.len == 0);
        diagnostics.add(diagnostic.make(
            refusal.kind,
            index,
            .{ .start = refusal.start, .end = refusal.end },
            .{ .annotation = null, .name = refusal.name },
        ));
    }
}

/// A file the server is to serve.
pub const Served = struct {
    /// Its address.
    path: []const u8,
    content_type: []const u8,
    digest: u128,
    /// The file the project file embeds, from its own directory.
    embed: []const u8,
    bytes: []const u8,

    fn before(_: void, a: Served, b: Served) bool {
        return std.mem.order(u8, a.path, b.path) == .lt;
    }
};

pub const Built = struct {
    /// The engine's file's digest: zero when the project has no engine.
    engine_build: u128,
    /// Every file, sorted by address.
    served: []const Served,
};

/// What the server serves: the engine's file, from what the client's
/// build made, and the project's own.
pub fn built(
    arena: std.mem.Allocator,
    client: annotation_client.Result,
    table: *const client_assets.Table,
) !Built {
    var served = std.ArrayList(Served).init(arena);
    for (table.built) |file| {
        // The build stopped on a refusal before it came here.
        assert(!file.refused);
        assert(file.address.len > 0);
        try served.append(.{
            .path = file.address,
            .content_type = file.content_type,
            .digest = file.digest,
            .embed = try std.fmt.allocPrint(arena, "{s}/{s}", .{ assets_dir, file.name }),
            .bytes = file.bytes,
        });
    }
    var engine_build: u128 = 0;
    if (client.output.engine) |engine| {
        assert(engine.len > 0);
        engine_build = files.digest_of(engine);
        // The address every page's script element names
        // (`client_build.engine_tag`) is this file's.
        assert(std.mem.eql(u8, &client.output.digest, &files.digest_hex(engine_build)));
        try served.append(.{
            .path = try arena.dupe(u8, &files.engine_path(engine_build)),
            .content_type = files.engine_content_type,
            .digest = engine_build,
            .embed = engine_file_name,
            .bytes = engine,
        });
    }
    std.mem.sort(Served, served.items, {}, Served.before);
    return .{ .engine_build = engine_build, .served = served.items };
}

/// Writes the files the project file embeds into `out_dir`, the project
/// file's directory, and removes those of an earlier build that this
/// one does not have.
pub fn write(out_dir: []const u8, result: Built) !void {
    var dir = try std.fs.cwd().openDir(out_dir, .{});
    defer dir.close();

    try dir.deleteTree(assets_dir);
    if (result.engine_build == 0) {
        dir.deleteFile(engine_file_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    for (result.served) |file| {
        if (std.fs.path.dirname(file.embed)) |parent| try dir.makePath(parent);
        try dir.writeFile(.{ .sub_path = file.embed, .data = file.bytes });
    }
}

/// The project file's text for the files: empty when there is none. As
/// `zig fmt` writes it.
pub fn project_text(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    registry: []const OperationEntry,
    result: Built,
) ![]const u8 {
    if (result.served.len == 0) {
        assert(result.engine_build == 0);
        return "";
    }
    var out = std.ArrayList(u8).init(arena);
    const w = out.writer();
    if (result.engine_build != 0) {
        try w.writeAll(
            \\
            \\/// The browser engine's build: the first 16 bytes of the SHA-256 of
            \\/// the engine's file (`kissly.generated.js`, beside this file), which
            \\/// is served at `/kissly-<build>.js`. Every answer to the engine is
            \\/// stamped with it, and every call of the engine states it.
            \\
        );
        try w.print("pub const engine_build: u128 = 0x{x:0>32};\n\n", .{result.engine_build});
        try emit_pages(w, annotations, registry);
    }
    try w.writeAll(
        \\
        \\/// The files the server serves from its own binary, each at an address
        \\/// that holds the digest of its bytes, sorted by address.
        \\pub fn files(comptime File: type) []const File {
        \\    return &.{
        \\
    );
    for (result.served) |file| {
        assert(file.digest == files.digest_of(file.bytes));
        try w.writeAll("        .{\n");
        try w.print("            .path = \"{}\",\n", .{std.zig.fmtEscapes(file.path)});
        try w.print(
            "            .content_type = \"{}\",\n",
            .{std.zig.fmtEscapes(file.content_type)},
        );
        try w.print("            .digest = 0x{x:0>32},\n", .{file.digest});
        try w.print(
            "            .bytes = @embedFile(\"{}\"),\n",
            .{std.zig.fmtEscapes(file.embed)},
        );
        try w.writeAll("        },\n");
    }
    try w.writeAll("    };\n}\n");
    return out.items;
}

/// Whether each operation is a page of the engine, by operation value,
/// as the live table is written (`scanner.emit_live_section`).
fn emit_pages(
    w: anytype,
    annotations: []const Annotation,
    registry: []const OperationEntry,
) !void {
    assert(registry.len > 0);
    const value_count: usize = @as(usize, registry[registry.len - 1].value) + 1;

    try w.writeAll(
        \\/// Whether a navigation to each operation is answered with the engine's
        \\/// document: every operation with a GET route that a sidecar renders.
        \\/// Indexed by operation value.
        \\
    );
    try w.print("pub const engine_pages = [{d}]bool{{\n", .{value_count});
    var registry_next: usize = 0;
    for (0..value_count) |value| {
        if (registry[registry_next].value != value) {
            try w.print("    false, // unused value {d}\n", .{value});
            continue;
        }
        const entry = registry[registry_next];
        registry_next += 1;
        const page = page_is(annotations, entry.name);
        if (page) assert(!entry.worker);
        try w.print("    {}, // .{s}\n", .{ page, entry.name });
    }
    assert(registry_next == registry.len);
    try w.writeAll("};\n");
}

/// A GET route in a sidecar's language.
fn page_is(annotations: []const Annotation, operation: []const u8) bool {
    for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        if (!std.mem.eql(u8, ann.operation, operation)) continue;
        const match = ann.route_match orelse continue;
        if (match.method != .get) continue;
        const adapter = scanner.find_adapter(ann.file) orelse unreachable;
        if (adapter.runtime == .sidecar) return true;
    }
    return false;
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

fn test_route(operation: []const u8, file: []const u8, method: anytype) Annotation {
    return .{
        .phase = .translate,
        .operation = operation,
        .file = file,
        .line = 1,
        .file_index = 0,
        .span = .{ .start = 0, .end = 1 },
        .binding = .none,
        .route_match = .{ .method = method, .pattern = "/", .span = .{ .start = 0, .end = 1 } },
    };
}

test "annotation_files: the project file's text for an engine, as zig fmt writes it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const annotations = [_]Annotation{
        test_route("show_page", "src/page.ts", .get),
        test_route("save_page", "src/page.ts", .post),
        test_route("show_native", "src/native.zig", .get),
    };
    const registry = [_]OperationEntry{
        .{ .name = "show_page", .value = 1 },
        .{ .name = "save_page", .value = 2 },
        .{ .name = "show_native", .value = 4 },
        .{ .name = "gone", .value = 5 },
    };
    const engine = "\"use strict\";\n";
    const digest = files.digest_of(engine);
    const result = try built(arena, .{
        .output = .{
            .table = "const development = false\n",
            .engine = engine,
            .digest = files.digest_hex(digest),
            .copies = &.{},
        },
        .sources = &.{},
        .members = &.{},
        .scan_path = null,
    }, &client_assets.empty);
    try testing.expectEqual(digest, result.engine_build);
    try testing.expectEqual(@as(usize, 1), result.served.len);
    try testing.expectEqualStrings(&files.engine_path(digest), result.served[0].path);

    const text = try project_text(arena, &annotations, &registry, result);
    const expected = try std.fmt.allocPrint(arena,
        \\pub const engine_build: u128 = 0x{x:0>32};
        \\
        \\/// Whether a navigation to each operation is answered with the engine's
        \\/// document: every operation with a GET route that a sidecar renders.
        \\/// Indexed by operation value.
        \\pub const engine_pages = [6]bool{{
        \\    false, // unused value 0
        \\    true, // .show_page
        \\    false, // .save_page
        \\    false, // unused value 3
        \\    false, // .show_native
        \\    false, // .gone
        \\}};
        \\
    , .{digest});
    try testing.expect(std.mem.indexOf(u8, text, expected) != null);
    try testing.expect(std.mem.indexOf(u8, text, "@embedFile(\"kissly.generated.js\")") != null);

    // After a project file's text, it is still what `zig fmt` writes.
    const source = try std.mem.concatWithSentinel(arena, u8, &.{ "const a = 1;\n", text }, 0);
    var tree = try std.zig.Ast.parse(arena, source, .zig);
    defer tree.deinit(arena);

    try testing.expectEqual(@as(usize, 0), tree.errors.len);
    try testing.expectEqualStrings(source, try tree.render(arena));
}

test "annotation_files: a project with no engine and no file adds nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const result = try built(arena, .{
        .output = .{
            .table = "",
            .engine = null,
            .digest = @splat('0'),
            .copies = &.{},
        },
        .sources = &.{},
        .members = &.{},
        .scan_path = null,
    }, &client_assets.empty);
    try testing.expectEqual(@as(u128, 0), result.engine_build);
    const registry = [_]OperationEntry{.{ .name = "show_page", .value = 1 }};
    try testing.expectEqualStrings("", try project_text(arena, &.{}, &registry, result));
}

test "annotation_files: an entry the system does not say the kind of is asked itself" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("directory");
    try tmp.dir.writeFile(.{ .sub_path = "file", .data = "a\n" });
    try tmp.dir.symLink("file", "link", .{});
    try tmp.dir.symLink("directory", "link_directory", .{ .is_directory = true });
    try tmp.dir.symLink("nothing", "link_nowhere", .{});

    const Kind = std.fs.Dir.Entry.Kind;
    try std.testing.expectEqual(Kind.file, try entry_kind(tmp.dir, "file", .unknown));
    try std.testing.expectEqual(Kind.directory, try entry_kind(tmp.dir, "directory", .unknown));
    // A link is a link, whatever it names: it is not followed.
    try std.testing.expectEqual(Kind.sym_link, try entry_kind(tmp.dir, "link", .unknown));
    try std.testing.expectEqual(
        Kind.sym_link,
        try entry_kind(tmp.dir, "link_directory", .unknown),
    );
    try std.testing.expectEqual(Kind.sym_link, try entry_kind(tmp.dir, "link_nowhere", .unknown));
    // What the system said is taken: the entry is not asked again.
    try std.testing.expectEqual(Kind.sym_link, try entry_kind(tmp.dir, "file", .sym_link));
    try std.testing.expectError(error.FileNotFound, entry_kind(tmp.dir, "gone", .unknown));
}

/// The refusal of the file `name`, or the test fails saying which
/// refusals there were.
fn expect_refused(
    kinds: std.StringHashMap(diagnostic.Kind),
    name: []const u8,
    expected: diagnostic.Kind,
) !void {
    if (kinds.get(name)) |kind| return std.testing.expectEqual(expected, kind);
    std.debug.print("no refusal of {s} (expected {s}); refused:", .{ name, @tagName(expected) });
    var names = kinds.iterator();
    while (names.next()) |entry| {
        std.debug.print(" {s} ({s})", .{ entry.key_ptr.*, @tagName(entry.value_ptr.*) });
    }
    std.debug.print("\n", .{});
    return error.TestExpectedEqual;
}

test "annotation_files: what the system refuses of assets/ is the build's refusal" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const project = tmp.dir;
    // No directory: no file, nothing refused.
    const none = try assets_read_in(arena, project);
    try std.testing.expect(none.directory == null);
    try std.testing.expectEqual(@as(usize, 0), none.read.len);

    // A file where the directory goes, then a link to a directory:
    // neither is read, and no link is followed.
    try project.writeFile(.{ .sub_path = "assets", .data = "not a directory\n" });
    const file = try assets_read_in(arena, project);
    try std.testing.expectEqual(diagnostic.Kind.assets_not_directory, file.directory.?.kind);
    try project.deleteFile("assets");

    try project.makePath("elsewhere");
    try project.writeFile(.{ .sub_path = "elsewhere/app.css", .data = "body { margin: 0 }\n" });
    try project.symLink("elsewhere", "assets", .{ .is_directory = true });
    const link = try assets_read_in(arena, project);
    try std.testing.expectEqual(diagnostic.Kind.assets_not_directory, link.directory.?.kind);
    try std.testing.expectEqual(@as(usize, 0), link.read.len);
    try project.deleteFile("assets");

    // A directory: its files, a link in it refused as no file, and a
    // file and a directory the system will not open refused by name.
    try project.makePath("assets/css");
    try project.makePath("assets/locked");
    try project.writeFile(.{ .sub_path = "assets/css/app.css", .data = "body { margin: 0 }\n" });
    try project.writeFile(.{ .sub_path = "assets/secret.css", .data = "a { color: red }\n" });
    try project.writeFile(.{ .sub_path = "assets/locked/in.css", .data = "a { color: red }\n" });
    try project.symLink("../elsewhere/app.css", "assets/linked.css", .{});
    // Several of each: a system lists a directory in an order of its
    // own, and what is refused does not depend on which it lists first.
    const several = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    for (several) |letter| {
        const locked = try std.fmt.allocPrint(arena, "assets/locked_{s}", .{letter});
        const linked = try std.fmt.allocPrint(arena, "assets/linked_{s}.css", .{letter});
        try project.makePath(locked);
        try project.symLink("../elsewhere/app.css", linked, .{});
    }
    // The owner's permissions do not bind root.
    if (@import("builtin").os.tag != .linux or std.os.linux.getuid() == 0) return;
    try std.posix.fchmodat(project.fd, "assets/secret.css", 0, 0);
    try std.posix.fchmodat(project.fd, "assets/locked", 0, 0);
    defer std.posix.fchmodat(project.fd, "assets/locked", 0o755, 0) catch {};

    for (several) |letter| {
        const locked = try std.fmt.allocPrint(arena, "assets/locked_{s}", .{letter});
        try std.posix.fchmodat(project.fd, locked, 0, 0);
    }
    defer for (several) |letter| {
        var locked_buffer: [32]u8 = undefined;
        const locked = std.fmt.bufPrint(&locked_buffer, "assets/locked_{s}", .{letter}) catch
            unreachable;
        std.posix.fchmodat(project.fd, locked, 0o755, 0) catch {};
    };

    const read = try assets_read_in(arena, project);
    try std.testing.expectEqual(diagnostic.Kind.asset_unreadable, read.directory.?.kind);
    try std.testing.expectEqualStrings("AccessDenied", read.directory.?.name);
    var kinds = std.StringHashMap(diagnostic.Kind).init(arena);
    for (read.refusals) |refusal| {
        try kinds.put(read.table.built[refusal.asset].name, refusal.kind);
        if (refusal.kind == .asset_unreadable) {
            try std.testing.expectEqualStrings("AccessDenied", refusal.name);
        }
    }
    try expect_refused(kinds, "linked.css", .asset_not_file);
    for (several) |letter| {
        const linked = try std.fmt.allocPrint(arena, "linked_{s}.css", .{letter});
        try expect_refused(kinds, linked, .asset_not_file);
    }
    try expect_refused(kinds, "secret.css", .asset_unreadable);
    try std.testing.expect(kinds.get("css/app.css") == null);
    // Every file that can be listed was: the nine links, the file
    // that cannot be read, and the one that can.
    try std.testing.expectEqual(@as(usize, several.len + 3), read.read.len);

    // Said by the build, each against its place: no error of the
    // program's.
    var list: diagnostic.List = .{};
    var scan_files = std.ArrayList(diagnostic.File).init(arena);
    try assets_report(arena, &list, &scan_files, read);
    try std.testing.expectEqual(@as(u32, several.len + 3), list.errors_total);
    try std.testing.expectEqualStrings("assets", scan_files.items[0].path);
}

/// `assets/` a chain of `depth` directories `a/a/...`, with the file
/// `f.js` in the deepest; returns the deepest's path under `assets/`.
fn chain_make(arena: std.mem.Allocator, project: std.fs.Dir, depth: u32) ![]const u8 {
    assert(depth > 0);
    var path = std.ArrayList(u8).init(arena);
    for (0..depth) |level| {
        if (level > 0) try path.append('/');
        try path.append('a');
    }
    const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ assets_dir, path.items });
    try project.makePath(full);
    const file = try std.fmt.allocPrint(arena, "{s}/f.js", .{full});
    try project.writeFile(.{ .sub_path = file, .data = "export {};\n" });
    return path.items;
}

test "annotation_files: a directory too deep for a file in it to be served is not listed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const project = tmp.dir;
    // `a/` a level: the deepest directory whose path is no longer than
    // the most is read, and its file with it, an address of the most
    // bytes or one fewer.
    const depth_max: u32 = @intCast((files.directory_size_max + 1) / 2);
    const deepest = try chain_make(arena, project, depth_max);
    try std.testing.expect(deepest.len <= files.directory_size_max);
    try std.testing.expect(deepest.len + 2 > files.directory_size_max);
    const within = try assets_read_in(arena, project);
    try std.testing.expect(within.directory == null);
    try std.testing.expectEqual(@as(usize, 1), within.read.len);
    try std.testing.expectEqual(@as(usize, 0), within.refusals.len);

    // The chain eight levels deeper, a file at its end: the first
    // directory past the most is refused by its path, and nothing
    // under it is listed or read.
    const deeper = try chain_make(arena, project, depth_max + 8);
    const too_deep = deeper[0 .. deepest.len + 2];
    const past = try assets_read_in(arena, project);
    try std.testing.expectEqual(diagnostic.Kind.asset_directory_too_deep, past.directory.?.kind);
    try std.testing.expectEqualStrings(too_deep, past.directory.?.path);
    try std.testing.expectEqual(@as(usize, 1), past.read.len);

    var list: diagnostic.List = .{};
    var scan_files = std.ArrayList(diagnostic.File).init(arena);
    try assets_report(arena, &list, &scan_files, past);
    try std.testing.expectEqual(@as(u32, 1), list.errors_total);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ assets_dir, too_deep }),
        scan_files.items[0].path,
    );
}

/// `count` empty files in `directory`, each named by its index between
/// `prefix` and `suffix`.
fn files_make(
    project: std.fs.Dir,
    directory: []const u8,
    affixes: struct { prefix: []const u8 = "", suffix: []const u8 = "" },
    count: u32,
) !void {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (0..count) |index| {
        const path = try std.fmt.bufPrint(
            &path_buffer,
            "{s}/{s}{d}{s}",
            .{ directory, affixes.prefix, index, affixes.suffix },
        );
        try project.writeFile(.{ .sub_path = path, .data = "" });
    }
}

test "annotation_files: the walk lists at most its directories and entries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const bounds: Bounds = .{ .directories_max = 4, .entries_max = 16 };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Just within both: four directories, sixteen entries. A hidden
    // directory is one entry, and nothing in it is given.
    const within = tmp.dir;
    const within_directories = [_][]const u8{
        "assets/css",
        "assets/fonts/inter",
        "assets/images",
        "assets/.git",
    };
    for (within_directories) |path| try within.makePath(path);
    try within.writeFile(.{ .sub_path = "assets/.DS_Store", .data = "" });
    try within.writeFile(.{ .sub_path = "assets/css/app.css", .data = "body { margin: 0 }\n" });
    try within.writeFile(.{ .sub_path = "assets/css/.DS_Store", .data = "" });
    try within.writeFile(.{ .sub_path = "assets/fonts/inter/a.woff2", .data = "a" });
    try within.writeFile(.{ .sub_path = "assets/fonts/inter/b.woff2", .data = "b" });
    try files_make(within, "assets/images", .{ .suffix = ".png" }, 6);
    try files_make(within, "assets/.git", .{ .prefix = "object_" }, 64);
    const read = try assets_walk(arena, within, bounds);
    try std.testing.expect(read.directory == null);
    try std.testing.expectEqual(@as(usize, 9), read.read.len);
    try std.testing.expectEqual(@as(usize, 0), read.refusals.len);

    // One directory more, found while listing `outer`.
    var directories_tmp = std.testing.tmpDir(.{});
    defer directories_tmp.cleanup();

    for ([_][]const u8{ "a", "b", "c", "d" }) |name| {
        const path = try std.fmt.allocPrint(arena, "assets/outer/{s}", .{name});
        try directories_tmp.dir.makePath(path);
    }
    const directories = try assets_walk(arena, directories_tmp.dir, bounds);
    try std.testing.expectEqual(
        diagnostic.Kind.assets_too_many_directories,
        directories.directory.?.kind,
    );
    try std.testing.expectEqualStrings("outer", directories.directory.?.path);

    // One entry more, given while listing `cache`: hidden files count.
    var entries_tmp = std.testing.tmpDir(.{});
    defer entries_tmp.cleanup();

    try entries_tmp.dir.makePath("assets/cache");
    try files_make(entries_tmp.dir, "assets/cache", .{ .prefix = ".entry_" }, 16);
    const entries = try assets_walk(arena, entries_tmp.dir, bounds);
    try std.testing.expectEqual(diagnostic.Kind.assets_too_many_entries, entries.directory.?.kind);
    try std.testing.expectEqualStrings("cache", entries.directory.?.path);

    var list: diagnostic.List = .{};
    var scan_files = std.ArrayList(diagnostic.File).init(arena);
    try assets_report(arena, &list, &scan_files, entries);
    try std.testing.expectEqual(@as(u32, 1), list.errors_total);
    try std.testing.expectEqualStrings("assets/cache", scan_files.items[0].path);
}
