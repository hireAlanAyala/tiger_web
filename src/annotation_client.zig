//! The build's side of the client (`client_build.zig`) in the scan:
//! what the scan knows that the client's checks need (the operations a
//! page may call, the renders of reads, which handler files hold a
//! render), and what the build writes for every project whose handlers
//! are in a sidecar's language: the copy of the handlers that runs, and
//! the client file the engine is joined with.
//!
//! The copy that runs. The developer's files are never written: the
//! build writes `tigerweb/run/`, and the generated module imports the
//! handlers from it (the manifest's `run`). It holds, each under its
//! path from the project's directory:
//!
//! - every file the build read (`client_closure.zig`: the handler files
//!   and the closure of their relative imports, in or out of the
//!   scanned directory), from the bytes it read; a file a render
//!   reaches with its literals rewritten on their own lines;
//! - every file of the scanned directory that is not code (a `.sql`, a
//!   `.json` a handler reads at run time), as it is now;
//! - the `package.json` of each directory a copied file is in, which
//!   tells the loader what kind of module a `.js` is.
//!
//! And nothing else: no file of code the build did not read, and no
//! link back into the project. So an import that the loader resolves
//! otherwise than the build did finds a file the build read or finds
//! none, and the server does not start; it never loads code the build
//! did not check. What that costs: a file that is not code and is
//! outside the scanned directory (a template beside a helper in
//! `lib/`) is not in the copy, and a helper that reads one by a path
//! relative to itself does not find it. Such a file belongs in the
//! handlers' directory. A package is found as from the project
//! (`node_modules/` is above `tigerweb/run/`).
//!
//! The sidecar, `replay` and the handlers' fingerprint all start from
//! the generated module, so all three run and hash the copies, the
//! code that answers. Every project is built this way, whether or not
//! it writes the client's syntax: the build does not judge that, so
//! no refusal depends on it.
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
const closure_reader = @import("client_closure.zig");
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
    /// The files a render reaches, by index into the files:
    /// `output.copies` is in this order.
    sources: []const u16,
    /// Every file the build read: what the copy holds of code.
    members: []const closure_reader.Member,
    /// The scanned directory from the project's. Null: the scan read
    /// no file in a sidecar's language, and there is no copy.
    scan_path: ?[]const u8,
};

/// The client's checks on the scan's files and on what they import,
/// which is read here and added to `files`: each refusal is added to
/// `diagnostics`, which the scan reports with its own.
pub fn check(
    arena: std.mem.Allocator,
    diagnostics: *diagnostic.List,
    annotations: []const Annotation,
    files: *std.ArrayList(FileRecord),
    scan_dir: []const u8,
    options: Options,
) !Result {
    var roots = std.ArrayList(closure_reader.Root).init(arena);
    for (files.items, 0..) |file, index| {
        if (!source_is(file.path)) continue;
        const page = for (annotations) |ann| {
            if (ann.phase == .render and ann.file_index == index) break true;
        } else false;
        try roots.append(.{ .file = @intCast(index), .page = page });
    }
    const operations = try operations_of(arena, annotations, files.items);
    const renders = try renders_of(arena, annotations, files.items);
    // Where the copy is laid out: known only for a directory that
    // exists, and one that holds no source is refused by the scan.
    const scan_path: ?[]const u8 = if (roots.items.len > 0)
        try scan_path_of(arena, scan_dir)
    else
        null;
    const stderr = std.io.getStdErr().writer();
    var disk: DiskTree = .{};
    const closed = client_build.build_closed(arena, diagnostics, files, roots.items, disk.tree(), .{
        .operations = operations,
        .renders = renders,
        .development = options.development,
        .closure = .{
            .given = if (scan_path != null) scan_dir_trimmed(scan_dir) else null,
            .project = scan_path orelse "",
        },
        .assets = options.assets,
    }, stderr) catch |err| switch (err) {
        error.ClosureRefused => return error.ClientFileNotChecked,
        else => return err,
    };
    assert(closed.output.copies.len == closed.sources.len);
    assert(closed.members.len >= roots.items.len);
    // The client file, parsed as a browser parses it: on every build.
    try client_build.module_check(arena, diagnostics, files, &closed.output, stderr);
    return .{
        .output = closed.output,
        .sources = closed.sources,
        .members = closed.members,
        .scan_path = scan_path,
    };
}

/// The project's directory, which the build runs in.
const DiskTree = struct {
    fn tree(disk: *DiskTree) closure_reader.Tree {
        return .{ .context = disk, .kind_fn = kind_of, .read_fn = read_of };
    }

    fn kind_of(context: *anyopaque, path: []const u8) closure_reader.EntryKind {
        _ = context;
        // What cannot be looked at is not there for the build: the
        // import is then refused as one that finds no file.
        const stat = std.fs.cwd().statFile(if (path.len == 0) "." else path) catch return .none;
        return switch (stat.kind) {
            .file => .file,
            .directory => .directory,
            else => .none,
        };
    }

    fn read_of(
        context: *anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
    ) closure_reader.Tree.ReadError![]const u8 {
        _ = context;
        return std.fs.cwd().readFileAlloc(
            arena,
            path,
            closure_reader.file_size_max,
        ) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileTooBig => error.FileTooBig,
            else => error.Unreadable,
        };
    }
};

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
    // `params` is the annotation's own list of names, in the scan's
    // arena: it outlives any copy of the annotation.
    for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        const match = ann.route_match orelse continue;
        const method = try std.ascii.allocUpperString(arena, @tagName(match.method));
        try operations.append(.{
            .name = ann.operation,
            .method = method,
            .path = match.pattern,
            .params = match.query_params,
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

fn next_path_of(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}.next", .{path});
}

/// Writes the copy and the client file beside the ones that run
/// (`<run_dir>.next`, `<table_path>.next`); leaves neither when the
/// scan read no file in a sidecar's language. `swap` puts them in
/// place.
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
    const scan_path = result.scan_path orelse return;
    try cwd.makePath(next_path);
    var next = try cwd.openDir(next_path, .{});
    defer next.close();

    try copy_write(arena, next, scan_dir, scan_path, files, result);
    try cwd.writeFile(.{ .sub_path = table_next_path, .data = result.output.table });
}

/// Puts the copy and the client file `write` made in the place of the
/// ones that ran, or removes those when `write` made none (no handler
/// is in a sidecar's language). Called once everything that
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

/// The copy: what the header says it holds. A file the build read is
/// written from the bytes it read: as the build rewrote it when a
/// render reaches it, as it was otherwise. The scanned directory is
/// then read for what is not code (a `.json`, a `.sql`), copied as it
/// is now. Between the scan and this an editor may have saved (by a
/// rename), a branch may have changed: a file of code that came is
/// left for the next build, which reads it; one that is not code and
/// went is not copied; a link is followed to a file that is not code
/// and is otherwise left out (one that leads nowhere, an editor's lock
/// file; one to a directory or to code, which the build did not read
/// under that name unless it is in the files above).
fn copy_write(
    arena: std.mem.Allocator,
    next: std.fs.Dir,
    scan_dir: []const u8,
    scan_path: []const u8,
    files: []const FileRecord,
    result: Result,
) !void {
    var written: std.StringHashMapUnmanaged(void) = .{};
    for (result.members) |member| {
        const destination = member.project_path;
        assert(destination.len > 0);
        assert(!std.fs.path.isAbsolute(destination));
        assert(!std.mem.startsWith(u8, destination, "../"));
        if (std.fs.path.dirname(destination)) |directory| try next.makePath(directory);
        const copy = copy_of(result, member.file) orelse files[member.file].content;
        try next.writeFile(.{ .sub_path = destination, .data = copy });
        // Each file once: the closure gave a path one member.
        try written.putNoClobber(arena, destination, {});
    }

    var source_dir = try std.fs.cwd().openDir(scan_dir, .{ .iterate = true });
    defer source_dir.close();

    var walker = try source_dir.walk(arena);
    defer walker.deinit();

    while (try walker.next()) |entry| {
        const destination = try path_join(arena, scan_path, entry.path);
        switch (entry.kind) {
            .directory => try next.makePath(destination),
            .file, .sym_link => {
                // Code: written above if the build read it, and
                // otherwise not in the copy.
                if (closure_reader.code_name(entry.basename)) continue;
                if (scanner.find_adapter(entry.basename) != null) continue;
                if (entry.kind == .sym_link) {
                    const stat = source_dir.statFile(entry.path) catch continue;
                    if (stat.kind != .file) continue;
                }
                assert(!written.contains(destination));
                if (std.fs.path.dirname(destination)) |directory| try next.makePath(directory);
                source_dir.copyFile(entry.path, next, destination, .{}) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            },
            else => {},
        }
    }

    // The `package.json` of each directory a copied file is in, below
    // the project's own (which the loader finds above the copy).
    const cwd = std.fs.cwd();
    for (result.members) |member| {
        var directory = std.fs.path.dirname(member.project_path);
        while (directory) |path| : (directory = std.fs.path.dirname(path)) {
            const package = try path_join(arena, path, "package.json");
            if (written.contains(package)) break;
            try written.put(arena, package, {});
            cwd.copyFile(package, next, package, .{}) catch |err| switch (err) {
                error.FileNotFound, error.IsDir => {},
                else => return err,
            };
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
fn test_files(
    arena: std.mem.Allocator,
    paths: []const []const u8,
) !std.ArrayList(FileRecord) {
    var files = std.ArrayList(FileRecord).init(arena);
    for (paths) |path| {
        const content = try std.fs.cwd().readFileAlloc(arena, path, 1 << 20);
        try files.append(.{ .path = path, .content = content });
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
    // A render's file imports a helper outside the handlers' directory,
    // which imports another; `more.mts` is code beside the handlers
    // that nothing imports.
    const page_v1 = "import { layout } from \"../lib/layout.mjs\";\nexport const page = " ++
        "`<script type=\"kissly\">sig n = 1;</script><p>{{n}}</p>`;\n";
    const layout = "import \"./deep/base.js\";\n" ++
        "export const layout = `<button onclick=\"n++\">x</button>`;\n";
    const more = "export const more = (name) => `<p class=${name} onclick=\"n++\">{{n}}</p>`;\n";
    const page_v2 = "export const page = " ++
        "`<script type=\"kissly\">sig n = 2;</script><p>{{n}}</p>`;\n";
    try cwd.makePath("handlers/deep");
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = page_v1 });
    try cwd.writeFile(.{ .sub_path = "handlers/deep/gone.ts", .data = "export const gone = 1;\n" });
    try cwd.writeFile(.{ .sub_path = "handlers/data.json", .data = "{}\n" });
    try cwd.writeFile(.{ .sub_path = "package.json", .data = "{}\n" });
    try cwd.writeFile(.{ .sub_path = "handlers/more.mts", .data = more });
    try cwd.makePath("lib/deep");
    try cwd.writeFile(.{ .sub_path = "lib/layout.mts", .data = layout });
    try cwd.writeFile(.{ .sub_path = "lib/package.json", .data = "{\"type\":\"module\"}\n" });
    try cwd.writeFile(.{ .sub_path = "lib/unread.ts", .data = more });
    try cwd.writeFile(.{ .sub_path = "lib/notes.txt", .data = "not in the copy\n" });
    try cwd.writeFile(.{ .sub_path = "lib/deep/base.ts", .data = "export {};\n" });
    try cwd.symLink("../lib", "handlers/linked", .{ .is_directory = true });

    // The first build. The scan gives the handler files; the render's
    // (here: every file of a sidecar's language with a `[render]`) is
    // named by an annotation.
    var list: diagnostic.List = .{};
    const paths = [_][]const u8{ "handlers/page.ts", "handlers/deep/gone.ts" };
    var files_first = try test_files(arena, &paths);
    const render = [_]Annotation{test_render(0)};
    const first = try check(arena, &list, &render, &files_first, "handlers/", options);
    const files = files_first.items;
    try testing.expectEqual(@as(u32, 0), list.errors_total);
    // The two helpers were read, and added to the scan's files.
    try testing.expectEqual(@as(usize, 4), files.len);
    try testing.expectEqualStrings("lib/layout.mts", files[2].path);
    try testing.expectEqualStrings("lib/deep/base.ts", files[3].path);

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
    // What the page's file imports is in the copy, rewritten as a
    // page's file; its directory's `package.json` with it.
    const helper = try cwd.readFileAlloc(arena, "tigerweb/run/lib/layout.mts", 1 << 20);
    try testing.expect(std.mem.indexOf(u8, helper, "data-k-h-click=\"0\"") != null);
    try testing.expectEqualStrings(
        "export {};\n",
        try cwd.readFileAlloc(arena, "tigerweb/run/lib/deep/base.ts", 1 << 20),
    );
    try testing.expectEqualStrings(
        "{\"type\":\"module\"}\n",
        try cwd.readFileAlloc(arena, "tigerweb/run/lib/package.json", 1 << 20),
    );
    // Code the build did not read is not in the copy, in the handlers'
    // directory or outside it, nor is a way back into the project.
    const absent = [_][]const u8{
        "tigerweb/run/handlers/more.mts", "tigerweb/run/lib/unread.ts",
        "tigerweb/run/lib/notes.txt",     "tigerweb/run/handlers/linked",
        "tigerweb/run/package.json",      "tigerweb/run/tigerweb",
    };
    for (absent) |path| try testing.expectError(error.FileNotFound, cwd.access(path, .{}));
    var link_buffer: [64]u8 = undefined;
    try testing.expectError(
        error.FileNotFound,
        cwd.readLink("tigerweb/run/handlers/.#page.ts", &link_buffer),
    );
    const data = try cwd.readFileAlloc(arena, "tigerweb/run/handlers/data.json", 1 << 20);
    try testing.expectEqualStrings("{}\n", data);
    const table_v1 = try cwd.readFileAlloc(arena, table_path_default, 1 << 20);
    try testing.expectEqualStrings(first.output.table, table_v1);

    // A second build that stops before the hook is done (no `swap`)
    // leaves the copy and the client file that ran.
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = page_v2 });
    var files_second = try test_files(arena, &.{"handlers/page.ts"});
    const second = try check(arena, &list, &render, &files_second, "handlers", options);
    try testing.expectEqual(@as(u32, 0), list.errors_total);
    try write(arena, "handlers", files_second.items, second, options);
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

    // A project that writes none of the client's syntax is built the
    // same way: its copy is its files as they are, and its client file
    // holds no piece.
    const page_plain = "export const page = `<p>x</p>`;\n";
    try cwd.writeFile(.{ .sub_path = "handlers/page.ts", .data = page_plain });
    var files_third = try test_files(arena, &.{"handlers/page.ts"});
    const third = try check(arena, &list, &render, &files_third, "handlers", options);
    try testing.expectEqual(@as(u32, 0), list.errors_total);
    try testing.expectEqual(@as(usize, 0), third.output.pieces.len);
    try write(arena, "handlers", files_third.items, third, options);
    try swap(arena, options);
    try testing.expectEqualStrings(
        page_plain,
        try cwd.readFileAlloc(arena, "tigerweb/run/handlers/page.ts", 1 << 20),
    );
    try testing.expectEqualStrings(
        third.output.table,
        try cwd.readFileAlloc(arena, table_path_default, 1 << 20),
    );

    // A scan that read no file in a sidecar's language has neither.
    var files_none = std.ArrayList(FileRecord).init(arena);
    const none = try check(arena, &list, &.{}, &files_none, "handlers", options);
    try testing.expect(none.scan_path == null);
    try write(arena, "handlers", files_none.items, none, options);
    try swap(arena, options);
    try testing.expectError(error.FileNotFound, cwd.access("tigerweb/run", .{}));
    try testing.expectError(error.FileNotFound, cwd.access(table_path_default, .{}));
}

/// A `[render]` in the scan's file `file`, as far as `check` reads one.
fn test_render(file: u16) Annotation {
    return .{
        .phase = .render,
        .operation = "page",
        .file = "",
        .line = 1,
        .file_index = file,
        .span = .{ .start = 0, .end = 0 },
        .binding = .none,
    };
}
