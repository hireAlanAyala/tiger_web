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
const client_engine_check = @import("client_engine_check.zig");
const diagnostic = @import("build_diagnostic.zig");
const files = @import("framework/files.zig");

const Annotation = scanner.Annotation;
const OperationEntry = scanner.OperationEntry;

/// The engine's file, beside the project file.
pub const engine_file_name = "kissly.generated.js";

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

pub const Directory = struct { kind: diagnostic.Kind, name: []const u8 };

/// A project with no file of its own.
pub const assets_none: Assets = .{ .table = client_assets.empty, .refusals = &.{}, .read = &.{} };

/// Reads the files of `assets/` in the working directory, the
/// project's, and makes their table. No directory: no file. What the
/// system refuses is a refusal of the build's, never an error of this
/// program's: `assets` that is not a directory (a file, or a link,
/// which is not followed), a directory under it that cannot be listed,
/// a file that cannot be read.
pub fn assets_read(arena: std.mem.Allocator) !Assets {
    return assets_read_in(arena, std.fs.cwd());
}

pub fn assets_read_in(arena: std.mem.Allocator, project: std.fs.Dir) !Assets {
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

    var walker = try dir.walk(arena);
    defer walker.deinit();

    var directory: ?Directory = null;
    // One past the most the table holds: the build says there are too
    // many, and reads no further.
    while (read.items.len < files.assets_max + 1) {
        const entry = walker.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // A directory under `assets/` that cannot be listed.
                directory = .{ .kind = .asset_unreadable, .name = @errorName(err) };
                break;
            },
        } orelse break;
        if (entry.kind == .directory) continue;
        const name = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
        if (client_assets.hidden(name)) continue;
        if (entry.kind != .file) {
            try read.append(.{ .name = name, .bytes = "", .size = 0, .other = true });
            continue;
        }
        try read.append(file_read(arena, dir, entry.path, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .{ .name = name, .bytes = "", .size = 0, .unreadable = @errorName(err) },
        });
    }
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
        try scan_files.append(.{ .path = assets_dir, .content = "" });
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

/// The engine's file parsed as a browser parses it, the bytes that are
/// served (`client_engine_check.zig`); a file that is refused is said
/// against the file itself, which joins the scan's files for the
/// report. Not run for a build that is already refused: its file is of
/// pieces the build has said are wrong.
pub fn engine_report(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    scan_files: *std.ArrayList(diagnostic.File),
    client: annotation_client.Result,
) !void {
    const engine = client.output.engine orelse return;
    if (diagnostics.errors_total > 0) return;
    const refusal = switch (try client_engine_check.check(arena, engine)) {
        .parsed => return,
        .refused => |refusal| refusal,
    };
    const span = client_engine_check.span_of(engine, refusal);
    const index: u16 = @intCast(scan_files.items.len);
    try scan_files.append(.{
        .path = try std.fmt.allocPrint(arena, "tigerweb/{s}", .{engine_file_name}),
        .content = engine,
    });
    diagnostics.add(diagnostic.make(
        .engine_file_refused,
        index,
        .{ .start = span.start, .end = span.end },
        .{ .annotation = null, .name = refusal.message },
    ));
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
        assert(client.output.active);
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
            .active = true,
            .table = "export const development = false\n",
            .engine = engine,
            .digest = files.digest_hex(digest),
            .copied = true,
            .copies = &.{},
        },
        .sources = &.{},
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
            .active = false,
            .table = "",
            .engine = null,
            .digest = @splat('0'),
            .copied = false,
            .copies = &.{},
        },
        .sources = &.{},
    }, &client_assets.empty);
    try testing.expectEqual(@as(u128, 0), result.engine_build);
    const registry = [_]OperationEntry{.{ .name = "show_page", .value = 1 }};
    try testing.expectEqualStrings("", try project_text(arena, &.{}, &registry, result));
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
    // The owner's permissions do not bind root.
    if (@import("builtin").os.tag != .linux or std.os.linux.getuid() == 0) return;
    try std.posix.fchmodat(project.fd, "assets/secret.css", 0, 0);
    try std.posix.fchmodat(project.fd, "assets/locked", 0, 0);
    defer std.posix.fchmodat(project.fd, "assets/locked", 0o755, 0) catch {};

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
    try std.testing.expectEqual(diagnostic.Kind.asset_not_file, kinds.get("linked.css").?);
    try std.testing.expectEqual(diagnostic.Kind.asset_unreadable, kinds.get("secret.css").?);
    try std.testing.expect(kinds.get("css/app.css") == null);

    // Said by the build, each against its place: no error of the
    // program's.
    var list: diagnostic.List = .{};
    var scan_files = std.ArrayList(diagnostic.File).init(arena);
    try assets_report(arena, &list, &scan_files, read);
    try std.testing.expectEqual(@as(u32, 3), list.errors_total);
    try std.testing.expectEqualStrings("assets", scan_files.items[0].path);
}
