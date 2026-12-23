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
//! file only in its literals. An import that leaves the project's
//! directory cannot be found so, and is refused by the build
//! (`client_import_leaves_project`). The sidecar, `replay` and the
//! handlers' fingerprint all start from the generated module, so all
//! three run and hash the copies, the code that answers. A project that
//! does not write the client's syntax runs its own files, as before,
//! and has no copy.
//!
//! The copy is written in two steps, around the project's build hook
//! (its codegen, which writes the module that imports the copies):
//! `write` makes it whole beside the one that runs (`tigerweb/run.next`),
//! from the bytes the scan read, never from the directory read a second
//! time; `swap`, after the hook succeeded, puts it in the place of the
//! old one in one step. A build that stops anywhere before leaves the
//! copy and the module that ran before, which agree.
//!
//! Its own file because `annotation_scanner.zig` is near the blob limit.

const std = @import("std");
const builtin = @import("builtin");
const stdx = @import("stdx");
const assert = std.debug.assert;

const scanner = @import("annotation_scanner.zig");
const client_build = @import("client_build.zig");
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
    scan_dir: []const u8,
    options: Options,
) !Result {
    var sources = std.ArrayList(u16).init(arena);
    for (files, 0..) |file, index| {
        if (!source_is(file.path)) continue;
        try sources.append(@intCast(index));
    }
    const operations = try operations_of(arena, annotations, files);
    const renders = try renders_of(arena, annotations, files);
    // Where the copy is laid out: known only for a directory that
    // exists, and one that holds no source is refused by the scan.
    const scan_path: ?[]const u8 = if (sources.items.len > 0)
        try scan_path_of(arena, scan_dir)
    else
        null;
    const output = try client_build.build(arena, diagnostics, .{
        .files = files,
        .sources = sources.items,
        .operations = operations,
        .renders = renders,
        .development = options.development,
        .source_dir = if (scan_path) |path| .{
            .given = scan_dir_trimmed(scan_dir),
            .project = path,
        } else null,
    });
    assert(output.copies.len == sources.items.len);
    if (!output.active) assert(output.table.len == 0);
    // The client file, parsed as a browser parses it: on every build.
    if (output.active) {
        const stderr = std.io.getStdErr().writer();
        try client_build.module_check(arena, diagnostics, &output, stderr);
    }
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
    // By pointer: `params` is a slice of the annotation's own names,
    // which a copy of the annotation on the stack would not outlive.
    for (annotations) |*ann| {
        if (ann.phase != .translate) continue;
        if (ann.route_match == null) continue;
        const match = &ann.route_match.?;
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

fn next_path_of(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.next", .{path});
}

/// Writes the copy of the scanned directory and the client file beside
/// the ones that run (`<run_dir>.next`, `<table_path>.next`), when the
/// project writes the client's syntax; leaves neither when it does not.
/// `swap` puts them in place.
pub fn write(
    arena: std.mem.Allocator,
    scan_dir: []const u8,
    files: []const FileRecord,
    result: Result,
    options: Options,
) !void {
    const cwd = std.fs.cwd();
    const next_path = try next_path_of(arena, options.run_dir);
    const table_next_path = try next_path_of(arena, options.table_path);
    try cwd.deleteTree(next_path);
    try cwd.deleteTree(table_next_path);
    if (!result.output.active) return;
    const scan_path = try scan_path_of(arena, scan_dir);
    try cwd.makePath(next_path);
    var next = try cwd.openDir(next_path, .{});
    defer next.close();

    try links_write(arena, next, scan_path, options.run_dir);
    try copy_write(arena, next, scan_dir, scan_path, files, result);
    try cwd.writeFile(.{ .sub_path = table_next_path, .data = result.output.table });
}

/// Puts the copy and the client file `write` made in the place of the
/// ones that ran, or removes those when `write` made none (the project
/// writes none of the client's syntax). Called once everything that
/// names the copy is written (the project's build hook has run): the
/// copy and the module that imports it change together, or not at all.
/// The copy changes places with the old one in one step where the
/// system has it (Linux's `renameat2` with `RENAME_EXCHANGE`), so that
/// `tigerweb/run/` is at no moment absent or half of each; elsewhere
/// the old one is moved aside first.
pub fn swap(arena: std.mem.Allocator, options: Options) !void {
    const cwd = std.fs.cwd();
    const next_path = try next_path_of(arena, options.run_dir);
    const table_next_path = try next_path_of(arena, options.table_path);
    const old_path = try std.fmt.allocPrint(arena, "{s}.old", .{options.run_dir});
    try cwd.deleteTree(old_path);
    const made = if (cwd.access(next_path, .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (!made) {
        try cwd.deleteTree(options.run_dir);
        cwd.deleteFile(options.table_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    }
    try cwd.rename(table_next_path, options.table_path);
    if (try exchange(arena, next_path, options.run_dir)) {
        // The old copy is where the new one was made.
        try cwd.deleteTree(next_path);
        return;
    }
    cwd.rename(options.run_dir, old_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try cwd.rename(next_path, options.run_dir);
    try cwd.deleteTree(old_path);
}

/// The two paths change places in one step: true when done; false when
/// `b` does not exist yet or the system cannot (not Linux, a file system
/// without it), and nothing was changed.
fn exchange(arena: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
    if (builtin.os.tag != .linux) return false;
    const linux = std.os.linux;
    const a_z = try arena.dupeZ(u8, a);
    const b_z = try arena.dupeZ(u8, b);
    // RENAME_EXCHANGE of <linux/fs.h>, which Zig's library does not name.
    const rename_exchange: u32 = 1 << 1;
    const result = linux.renameat2(linux.AT.FDCWD, a_z, linux.AT.FDCWD, b_z, rename_exchange);
    return switch (linux.E.init(result)) {
        .SUCCESS => true,
        .NOENT, .INVAL, .NOSYS => false,
        else => |errno| return stdx.unexpected_errno("renameat2", errno),
    };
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
/// copy. A file the scan read is written from the bytes it read: as
/// the build rewrote it when the client read it, as it was otherwise.
/// The directory is then read for what the scan does not read (a
/// `.json`, a `.sql`), copied as it is now. Between the scan and this
/// an editor may have saved (by a rename), a branch may have changed:
/// a file that went is not copied, a source file that came is left for
/// the next build, which reads it, and a link that leads nowhere (an
/// editor's lock file) is left out, as the scan leaves it out.
fn copy_write(
    arena: std.mem.Allocator,
    next: std.fs.Dir,
    scan_dir: []const u8,
    scan_path: []const u8,
    files: []const FileRecord,
    result: Result,
) !void {
    const given = scan_dir_trimmed(scan_dir);
    for (files, 0..) |file, index| {
        assert(std.mem.startsWith(u8, file.path, given));
        assert(file.path[given.len] == '/');
        const destination = try path_join(arena, scan_path, file.path[given.len + 1 ..]);
        if (std.fs.path.dirname(destination)) |directory| try next.makePath(directory);
        const copy = copy_of(result, @intCast(index)) orelse file.content;
        try next.writeFile(.{ .sub_path = destination, .data = copy });
    }

    var source_dir = try std.fs.cwd().openDir(scan_dir, .{ .iterate = true });
    defer source_dir.close();

    var walker = try source_dir.walk(arena);
    defer walker.deinit();

    while (try walker.next()) |entry| {
        const destination = try path_join(arena, scan_path, entry.path);
        switch (entry.kind) {
            .directory => try next.makePath(destination),
            .file => {
                // A source file: written above, or new since the scan.
                if (scanner.find_adapter(entry.basename) != null) continue;
                if (std.fs.path.dirname(destination)) |directory| try next.makePath(directory);
                source_dir.copyFile(entry.path, next, destination, .{}) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            },
            // A link in the handlers' directory is linked to where it
            // leads, from the copy.
            .sym_link => {
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const real = source_dir.realpath(entry.path, &buffer) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                if (std.fs.path.dirname(destination)) |directory| try next.makePath(directory);
                try next.symLink(real, destination, .{});
            },
            else => {},
        }
    }
}

fn scan_dir_trimmed(scan_dir: []const u8) []const u8 {
    if (scan_dir.len > 1 and scan_dir[scan_dir.len - 1] == '/') {
        return scan_dir[0 .. scan_dir.len - 1];
    }
    return scan_dir;
}

/// The copy of the scan's file `file`, if the client read it.
fn copy_of(result: Result, file: u16) ?[]const u8 {
    for (result.sources, result.output.copies) |index, copy| {
        if (index == file) return copy;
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

/// The files a scan of `handlers/` read, for `check` and `write`.
fn test_files(arena: std.mem.Allocator, paths: []const []const u8) ![]const FileRecord {
    const files = try arena.alloc(FileRecord, paths.len);
    for (paths, files) |path, *file| {
        const content = try std.fs.cwd().readFileAlloc(arena, path, 1 << 20);
        file.* = .{ .path = path, .content = content };
    }
    return files;
}

test "annotation_client: the copy is what the scan read, and changes places after the hook" {
    var arena_instance = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The functions name paths from the project's directory, as the
    // build does: the test's directory is the project's while it runs.
    var before = try std.fs.cwd().openDir(".", .{});
    defer before.close();

    try tmp.dir.setAsCwd();
    defer before.setAsCwd() catch unreachable;

    const cwd = std.fs.cwd();
    const options: Options = .{ .development = false };
    const page_v1 = "export const page = " ++
        "`<script type=\"kissly\">sig n = 1;</script><p>{{n}}</p>`;\n";
    const page_v2 = "export const page = " ++
        "`<script type=\"kissly\">sig n = 2;</script><p>{{n}}</p>`;\n";
    try cwd.makePath("handlers/deep");
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = page_v1 });
    try cwd.writeFile(.{ .sub_path = "handlers/deep/gone.ts", .data = "export const gone = 1;\n" });
    try cwd.writeFile(.{ .sub_path = "handlers/data.json", .data = "{}\n" });
    try cwd.writeFile(.{ .sub_path = "package.json", .data = "{}\n" });

    // The first build.
    var list: diagnostic.List = .{};
    const paths = [_][]const u8{ "handlers/page.ts", "handlers/deep/gone.ts" };
    const files = try test_files(arena, &paths);
    const first = try check(arena, &list, &.{}, files, "handlers/", options);
    try testing.expectEqual(@as(u32, 0), list.errors_total);
    try testing.expect(first.output.active);

    // Between the scan and the copy: a file the scan read is saved
    // again and another goes, a source file comes, an editor leaves a
    // link that leads nowhere, and a data file goes.
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = "not what was checked" });
    try cwd.deleteFile("handlers/deep/gone.ts");
    try cwd.writeFile(.{ .sub_path = "handlers/new.ts", .data = "export const late = 1;\n" });
    try cwd.symLink("walker@host.1234", "handlers/.#page.ts", .{});
    try write(arena, "handlers/", files, first, options);

    // Nothing runs from it yet.
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run", .{}));
    try testing.expectError(error.FileNotFound, cwd.access(table_path_default, .{}));
    try swap(arena, options);
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run.next", .{}));
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run.old", .{}));

    const copied = try cwd.readFileAlloc(arena, "tigerweb/run/handlers/page.ts", 1 << 20);
    try testing.expectEqualStrings(first.output.copies[0], copied);
    try testing.expect(std.mem.indexOf(u8, copied, "<!--k:0-->") != null);
    const gone = try cwd.readFileAlloc(arena, "tigerweb/run/handlers/deep/gone.ts", 1 << 20);
    try testing.expectEqualStrings("export const gone = 1;\n", gone);
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run/handlers/new.ts", .{}));
    var link_buffer: [64]u8 = undefined;
    try testing.expectError(
        error.FileNotFound,
        cwd.readLink("tigerweb/run/handlers/.#page.ts", &link_buffer),
    );
    const data = try cwd.readFileAlloc(arena, "tigerweb/run/handlers/data.json", 1 << 20);
    try testing.expectEqualStrings("{}\n", data);
    // What is beside the handlers' directory is reached through a link.
    const linked = try cwd.readFileAlloc(arena, "tigerweb/run/package.json", 1 << 20);
    try testing.expectEqualStrings("{}\n", linked);
    const table_v1 = try cwd.readFileAlloc(arena, table_path_default, 1 << 20);
    try testing.expectEqualStrings(first.output.table, table_v1);

    // A second build that stops before the hook is done (no `swap`)
    // leaves the copy and the client file that ran.
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = page_v2 });
    const files_second = try test_files(arena, &.{"handlers/page.ts"});
    const second = try check(arena, &list, &.{}, files_second, "handlers", options);
    try testing.expectEqual(@as(u32, 0), list.errors_total);
    try write(arena, "handlers", files_second, second, options);
    const still = try cwd.readFileAlloc(arena, "tigerweb/run/handlers/page.ts", 1 << 20);
    try testing.expectEqualStrings(copied, still);
    try testing.expectEqualStrings(
        table_v1,
        try cwd.readFileAlloc(arena, table_path_default, 1 << 20),
    );

    // With `swap` the new ones are in place, whole.
    try swap(arena, options);
    try testing.expectEqualStrings(
        second.output.copies[0],
        try cwd.readFileAlloc(arena, "tigerweb/run/handlers/page.ts", 1 << 20),
    );
    try testing.expectError(
        error.FileNotFound,
        cwd.access("tigerweb/run/handlers/deep/gone.ts", .{}),
    );
    try testing.expectEqualStrings(
        second.output.table,
        try cwd.readFileAlloc(arena, table_path_default, 1 << 20),
    );
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run.next", .{}));

    // A project that no longer writes the client's syntax has no copy.
    const page_plain = "export const page = `<p>x</p>`;\n";
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = page_plain });
    const files_third = try test_files(arena, &.{"handlers/page.ts"});
    const third = try check(arena, &list, &.{}, files_third, "handlers", options);
    try testing.expect(!third.output.active);
    try write(arena, "handlers", files_third, third, options);
    try testing.expectEqualStrings(
        second.output.table,
        try cwd.readFileAlloc(arena, table_path_default, 1 << 20),
    );
    try swap(arena, options);
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run", .{}));
    try testing.expectError(error.FileNotFound, cwd.access(table_path_default, .{}));
}
