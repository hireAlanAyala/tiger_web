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
const files = @import("framework/files.zig");

const Annotation = scanner.Annotation;
const OperationEntry = scanner.OperationEntry;

/// The engine's file, beside the project file.
pub const engine_file_name = "kissly.generated.js";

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

/// What the server serves, from what the client's build made.
pub fn built(arena: std.mem.Allocator, client: annotation_client.Result) !Built {
    var served = std.ArrayList(Served).init(arena);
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
/// file's directory, and removes the engine's file of an earlier build
/// when this one has none.
pub fn write(out_dir: []const u8, result: Built) !void {
    var dir = try std.fs.cwd().openDir(out_dir, .{});
    defer dir.close();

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
            .copies = &.{},
        },
        .sources = &.{},
    });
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
            .copies = &.{},
        },
        .sources = &.{},
    });
    try testing.expectEqual(@as(u128, 0), result.engine_build);
    const registry = [_]OperationEntry{.{ .name = "show_page", .value = 1 }};
    try testing.expectEqualStrings("", try project_text(arena, &.{}, &registry, result));
}
