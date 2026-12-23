//! The build's side of the client (`client_build.zig`) in the scan:
//! what the scan knows that the client's checks need (the operations a
//! page may call, the renders of reads), and what the build writes when
//! the project writes the client's syntax: the copy of the handlers
//! that runs, and the client file the engine is joined with.
//!
//! The copy that runs. The developer's files are never written: the
//! build copies the scanned directory to `tigerweb/run/`, under the same
//! path from the project's directory, with each handler file's literals
//! rewritten on their own lines, and the generated module imports the
//! copies (the manifest's `run`). Every other entry of the directories
//! above the copy is a link to the project's own, so that an import that
//! leaves the scanned directory, a `package.json` or a `tsconfig.json`
//! is found where it is found from the original: a copy differs from its
//! file only in its literals. The sidecar, `replay` and the handlers'
//! fingerprint all start from the generated module, so all three run
//! and hash the copies, the code that answers. A project that does not
//! write the client's syntax runs its own files, as before, and has no
//! copy.
//!
//! Its own file because `annotation_scanner.zig` is near the blob limit.

const std = @import("std");
const assert = std.debug.assert;

const scanner = @import("annotation_scanner.zig");
const client_build = @import("client_build.zig");
const client_assets = @import("client_assets.zig");
const diagnostic = @import("build_diagnostic.zig");

const Annotation = scanner.Annotation;
const FileRecord = scanner.FileRecord;

pub const Options = struct {
    /// Where the copy is written, from the project's directory.
    run_dir: []const u8 = run_dir_default,
    /// The client file: the table of the compiled pieces and routes.
    table_path: []const u8 = table_path_default,
    /// `dev`: the engine says more when a page breaks a rule.
    development: bool,
    /// The project's own files, which the scan reads before the client's
    /// checks (`annotation_files.zig`): the paths that name them are
    /// rewritten in the copy.
    assets: ?*const client_assets.Table = null,
};

pub const run_dir_default = "tigerweb/run";
pub const table_path_default = "tigerweb/project.generated.js";

/// What the client's checks found and what the build writes of it.
pub const Result = struct {
    output: client_build.Output,
    /// The files the client read, by index into the scan's files.
    sources: []const u16,
};

/// The client's checks on the scan's files: each refusal is added to
/// `diagnostics`, which the scan reports with its own.
pub fn check(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    annotations: []const Annotation,
    files: []const FileRecord,
    options: Options,
) !Result {
    var sources = std.ArrayList(u16).init(arena);
    for (files, 0..) |file, index| {
        if (!source_is(file.path)) continue;
        try sources.append(@intCast(index));
    }
    const operations = try operations_of(arena, annotations, files);
    const renders = try renders_of(arena, annotations, files);
    const output = try client_build.build(arena, diagnostics, .{
        .files = files,
        .sources = sources.items,
        .operations = operations,
        .renders = renders,
        .development = options.development,
        .assets = options.assets,
    });
    assert(output.copies.len == sources.items.len);
    if (!output.active) assert(output.table.len == 0);
    return .{ .output = output, .sources = sources.items };
}

/// A file whose literals the client reads: the sidecar's languages.
fn source_is(path: []const u8) bool {
    const adapter = scanner.find_adapter(path) orelse return false;
    return adapter.runtime == .sidecar;
}

/// Every operation with a route, as the engine calls it: its method,
/// its path, the query parameters its route declares, whether it is
/// live and whether it is a read.
fn operations_of(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    files: []const FileRecord,
) ![]const client_build.Operation {
    var operations = std.ArrayList(client_build.Operation).init(arena);
    for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        const match = ann.route_match orelse continue;
        const method = try std.ascii.allocUpperString(arena, @tagName(match.method));
        try operations.append(.{
            .name = ann.operation,
            .method = method,
            .path = match.pattern,
            .params = match.query_params.names[0..match.query_params.len],
            .live = ann.live,
            .read = !scanner.operation_may_write(annotations, files, ann.operation),
        });
    }
    return operations.items;
}

/// Every `[render]` with a body, and whether its operation is a read.
fn renders_of(
    arena: std.mem.Allocator,
    annotations: []const Annotation,
    files: []const FileRecord,
) ![]const client_build.Render {
    var renders = std.ArrayList(client_build.Render).init(arena);
    for (annotations) |ann| {
        if (ann.phase != .render) continue;
        const function = switch (ann.binding) {
            .function => |function| function,
            .none, .skipped, .refused => continue,
        };
        try renders.append(.{
            .file = ann.file_index,
            .body = function.body,
            .read = !scanner.operation_may_write(annotations, files, ann.operation),
        });
    }
    return renders.items;
}

/// The manifest's text with the copy's directory as its first field,
/// which the codegen imports the handlers from. Unchanged when the
/// project has no copy.
pub fn manifest_run_add(
    arena: std.mem.Allocator,
    manifest: []const u8,
    run_dir: ?[]const u8,
) ![]const u8 {
    assert(std.mem.startsWith(u8, manifest, "{\n"));
    const dir = run_dir orelse return manifest;
    assert(dir.len > 0);
    var text = std.ArrayList(u8).init(arena);
    try text.appendSlice("{\n  \"run\": ");
    try std.json.stringify(dir, .{}, text.writer());
    try text.appendSlice(",\n");
    try text.appendSlice(manifest[2..]);
    return text.items;
}

// =====================================================================
// Writing the copy
// =====================================================================

pub const WriteError = error{ScanDirectoryRefused};

/// Writes the copy of `scan_dir` under `options.run_dir`, and the client
/// file, when the project writes the client's syntax; removes both when
/// it does not. The copy is made whole beside the old one and put in its
/// place after: a copy that stops half-way is never the one that runs.
pub fn write(
    arena: std.mem.Allocator,
    scan_dir: []const u8,
    files: []const FileRecord,
    result: Result,
    options: Options,
) !void {
    const cwd = std.fs.cwd();
    const next_path = try std.fmt.allocPrint(arena, "{s}.next", .{options.run_dir});
    const old_path = try std.fmt.allocPrint(arena, "{s}.old", .{options.run_dir});
    try cwd.deleteTree(next_path);
    try cwd.deleteTree(old_path);
    if (!result.output.active) {
        cwd.deleteFile(options.table_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
    if (!result.output.copied) {
        try cwd.deleteTree(options.run_dir);
        return;
    }
    const scan_path = try scan_path_of(arena, scan_dir);
    try cwd.makePath(next_path);
    var next = try cwd.openDir(next_path, .{});
    defer next.close();

    try links_write(arena, next, scan_path, options.run_dir);
    try copy_write(arena, next, scan_dir, scan_path, files, result);

    cwd.rename(options.run_dir, old_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try cwd.rename(next_path, options.run_dir);
    try cwd.deleteTree(old_path);
    if (result.output.active) {
        try cwd.writeFile(.{ .sub_path = options.table_path, .data = result.output.table });
    }
}

/// The scanned directory as a path from the project's directory, `/`
/// between its parts, without `.` parts: `src`, `app/handlers`. Refused
/// when it is the project's directory itself (the copy would hold
/// `tigerweb/`), outside it, or under `tigerweb/`.
fn scan_path_of(arena: std.mem.Allocator, scan_dir: []const u8) ![]const u8 {
    const cwd_real = try std.fs.cwd().realpathAlloc(arena, ".");
    const scan_real = try std.fs.cwd().realpathAlloc(arena, scan_dir);
    const relative = try std.fs.path.relative(arena, cwd_real, scan_real);
    const refused = relative.len == 0 or
        std.mem.eql(u8, relative, "..") or
        std.mem.startsWith(u8, relative, "../") or
        std.mem.eql(u8, relative, "tigerweb") or
        std.mem.startsWith(u8, relative, "tigerweb/");
    if (refused) {
        const stderr = std.io.getStdErr().writer();
        try stderr.print("error: the handlers' directory '{s}' is not a directory " ++
            "inside the project's, apart from tigerweb/: the build copies it to {s}/ " ++
            "to rewrite its pages, and runs the copy. Give the directory that holds " ++
            "the handlers, such as `src/`.\n", .{ scan_dir, run_dir_default });
        return error.ScanDirectoryRefused;
    }
    assert(!std.fs.path.isAbsolute(relative));
    return relative;
}

/// For each directory from the project's down to the scanned one's
/// parent: every entry but the next directory on the way is linked to
/// the project's own (`../../src/lib` for `tigerweb/run/src/lib`), and
/// the next is a directory of the copy. `tigerweb/` is not linked.
fn links_write(
    arena: std.mem.Allocator,
    next: std.fs.Dir,
    scan_path: []const u8,
    run_dir: []const u8,
) !void {
    const run_depth = std.mem.count(u8, run_dir, "/") + 1;
    var parts = std.mem.splitScalar(u8, scan_path, '/');
    var prefix: []const u8 = "";
    var depth: usize = 0;
    while (parts.next()) |part| : (depth += 1) {
        assert(part.len > 0);
        assert(!std.mem.eql(u8, part, "."));
        assert(!std.mem.eql(u8, part, ".."));
        const source_dir_path = if (prefix.len == 0) "." else prefix;
        var source_dir = try std.fs.cwd().openDir(source_dir_path, .{ .iterate = true });
        defer source_dir.close();

        var entries = source_dir.iterate();
        while (try entries.next()) |entry| {
            if (std.mem.eql(u8, entry.name, part)) continue;
            if (depth == 0 and std.mem.eql(u8, entry.name, "tigerweb")) continue;
            const link_path = try path_join(arena, prefix, entry.name);
            var target = std.ArrayList(u8).init(arena);
            try target.appendNTimes('.', 0);
            for (0..run_depth + depth) |_| try target.appendSlice("../");
            try target.appendSlice(link_path);
            try next.symLink(target.items, link_path, .{
                .is_directory = entry.kind == .directory,
            });
        }
        prefix = try path_join(arena, prefix, part);
        try next.makePath(prefix);
    }
    assert(std.mem.eql(u8, prefix, scan_path));
}

/// Every file of the scanned directory, under the same path in the
/// copy: a file the client read as the build rewrote it, any other as
/// it is.
fn copy_write(
    arena: std.mem.Allocator,
    next: std.fs.Dir,
    scan_dir: []const u8,
    scan_path: []const u8,
    files: []const FileRecord,
    result: Result,
) !void {
    var source_dir = try std.fs.cwd().openDir(scan_dir, .{ .iterate = true });
    defer source_dir.close();

    var walker = try source_dir.walk(arena);
    defer walker.deinit();

    var copied: usize = 0;
    while (try walker.next()) |entry| {
        const destination = try path_join(arena, scan_path, entry.path);
        switch (entry.kind) {
            .directory => try next.makePath(destination),
            .file => {
                const scanned = try path_join(arena, scan_dir_trimmed(scan_dir), entry.path);
                if (copy_of(files, result, scanned)) |copy| {
                    try next.writeFile(.{ .sub_path = destination, .data = copy });
                    copied += 1;
                } else {
                    try source_dir.copyFile(entry.path, next, destination, .{});
                }
            },
            // A link in the handlers' directory is linked to where it
            // leads, from the copy.
            .sym_link => {
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const real = try source_dir.realpath(entry.path, &buffer);
                try next.symLink(real, destination, .{});
            },
            else => {},
        }
    }
    // Every file the client read was found in the directory and
    // written: the scan read them from it.
    assert(copied == result.sources.len);
}

fn scan_dir_trimmed(scan_dir: []const u8) []const u8 {
    if (scan_dir.len > 1 and scan_dir[scan_dir.len - 1] == '/') {
        return scan_dir[0 .. scan_dir.len - 1];
    }
    return scan_dir;
}

/// The copy of the file the scan read at `path`, if the client read it.
fn copy_of(files: []const FileRecord, result: Result, path: []const u8) ?[]const u8 {
    for (result.sources, result.output.copies) |index, copy| {
        if (std.mem.eql(u8, files[index].path, path)) return copy;
    }
    return null;
}

fn path_join(arena: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (a.len == 0) return b;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ a, b });
}

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "annotation_client: the manifest's run is its first field, and only with a copy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const manifest = "{\n  \"annotations\": []\n}\n";
    try testing.expectEqualStrings(
        manifest,
        try manifest_run_add(arena.allocator(), manifest, null),
    );
    try testing.expectEqualStrings(
        "{\n  \"run\": \"tigerweb/run\",\n  \"annotations\": []\n}\n",
        try manifest_run_add(arena.allocator(), manifest, "tigerweb/run"),
    );
}
