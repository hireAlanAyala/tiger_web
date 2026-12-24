//! Project tests: an annotation binds the function under it, end to end.
//!
//! The build reads the name of the function declared under each
//! annotation, and the sidecar runs that function, whatever it is
//! called and whichever file it is in. Under `tiger-web dev`, with the
//! real sidecar: an operation whose phases are named otherwise than
//! `route`, `prefetch`, `handle` and `render`, two operations in one
//! file, and one operation across two files each answer with their own
//! page and make their own write. A handle that is not run writes
//! nothing and says nothing, so each write is waited for in the list.
//! And the build refuses, saying why, what it cannot bind, and leaves
//! what it generated before as it was.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;

/// Each phase under a name of its own, the page a constant's function.
const save_note_source =
    \\import type { RouteRequest, RouteResult, HandleContext, WriteDb } from "tigerweb-node";
    \\import type { RenderContext, Page } from "tigerweb-node";
    \\
    \\const hex32 = /^[0-9a-f]{32}$/;
    \\
    \\// [route] .save_note
    \\// match POST /notes
    \\export function accept(req: RouteRequest): RouteResult | null {
    \\  const id = String(JSON.parse(req.body || "{}").id || "");
    \\  if (!hex32.test(id)) return null;
    \\  return { id, data: {} };
    \\}
    \\
    \\// [prefetch] .save_note
    \\export function reads() { return {}; }
    \\
    \\// [handle] .save_note
    \\export function save(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", ctx.id, "by-save")
    \\    .expectRows("any");
    \\  return "ok";
    \\}
    \\
    \\// [render] .save_note
    \\export const page = (_ctx: RenderContext, page: Page): void => {
    \\  page.html("<p>note page</p>");
    \\};
    \\
;

/// Two operations in one file, the second's render an arrow whose body
/// is one expression, the call that writes its page.
const pair_source =
    \\import type { RouteRequest, RouteResult, HandleContext, WriteDb, Page } from "tigerweb-node";
    \\
    \\const hex32 = /^[0-9a-f]{32}$/;
    \\
    \\// [route] .pair_first
    \\// match POST /pair/first
    \\export function first_accept(req: RouteRequest): RouteResult | null {
    \\  const id = String(JSON.parse(req.body || "{}").id || "");
    \\  if (!hex32.test(id)) return null;
    \\  return { id, data: {} };
    \\}
    \\
    \\// [prefetch] .pair_first
    \\export function first_reads() { return {}; }
    \\
    \\// [handle] .pair_first
    \\export function first_save(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", ctx.id, "by-first")
    \\    .expectRows("any");
    \\  return "ok";
    \\}
    \\
    \\// [render] .pair_first
    \\export function first_page(_ctx: unknown, page: Page): void {
    \\  page.html("<p>first page</p>");
    \\}
    \\
    \\// [route] .pair_second
    \\// match POST /pair/second
    \\export function second_accept(req: RouteRequest): RouteResult | null {
    \\  const id = String(JSON.parse(req.body || "{}").id || "");
    \\  if (!hex32.test(id)) return null;
    \\  return { id, data: {} };
    \\}
    \\
    \\// [prefetch] .pair_second
    \\export function second_reads() { return {}; }
    \\
    \\// [handle] .pair_second
    \\export function second_save(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", ctx.id, "by-second")
    \\    .expectRows("any");
    \\  return "ok";
    \\}
    \\
    \\// [render] .pair_second
    \\export const second_page = (_ctx: unknown, page: Page): void =>
    \\  page.html("<p>second page</p>");
    \\
;

/// One operation across two files, its phases under the usual names:
/// `split_b.ts` exports a `handle` and a `render`, as the scaffold's
/// `create_item.ts` does for another operation.
const split_a_source =
    \\import type { RouteRequest, RouteResult } from "tigerweb-node";
    \\
    \\const hex32 = /^[0-9a-f]{32}$/;
    \\
    \\// [route] .split_item
    \\// match POST /split
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const id = String(JSON.parse(req.body || "{}").id || "");
    \\  if (!hex32.test(id)) return null;
    \\  return { id, data: {} };
    \\}
    \\
    \\// [prefetch] .split_item
    \\export function prefetch() { return {}; }
    \\
;

const split_b_source =
    \\import type { HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
    \\
    \\// [handle] .split_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", ctx.id, "by-split")
    \\    .expectRows("any");
    \\  return "ok";
    \\}
    \\
    \\// [render] .split_item
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html("<p>split page</p>");
    \\}
    \\
;

const SourceFile = struct { path: []const u8, source: []const u8 };

const bound_files = [_]SourceFile{
    .{ .path = "src/save_note.ts", .source = save_note_source },
    .{ .path = "src/pair.ts", .source = pair_source },
    .{ .path = "src/split_a.ts", .source = split_a_source },
    .{ .path = "src/split_b.ts", .source = split_b_source },
};

const BoundOperation = struct {
    /// Where its route takes a POST.
    path: []const u8,
    /// The request: the id of the item its handle writes.
    body: []const u8,
    /// The page its render answers with.
    page: []const u8,
    /// The name its handle writes the item under, which the list shows.
    written: []const u8,
};

const bound_operations = [_]BoundOperation{
    .{
        .path = "/notes",
        .body = "{\"id\":\"000000000000000000000000000000b1\"}",
        .page = "<p>note page</p>",
        .written = "<li>by-save</li>",
    },
    .{
        .path = "/pair/first",
        .body = "{\"id\":\"000000000000000000000000000000b2\"}",
        .page = "<p>first page</p>",
        .written = "<li>by-first</li>",
    },
    .{
        .path = "/pair/second",
        .body = "{\"id\":\"000000000000000000000000000000b3\"}",
        .page = "<p>second page</p>",
        .written = "<li>by-second</li>",
    },
    .{
        .path = "/split",
        .body = "{\"id\":\"000000000000000000000000000000b4\"}",
        .page = "<p>split page</p>",
        .written = "<li>by-split</li>",
    },
};

/// Handlers the build refuses, each for one reason, and what it says
/// of each.
const refused_name_source =
    \\// [handle] .refused_name
    \\export default function (): string {
    \\  return "ok";
    \\}
    \\
;
const refused_name_said: Said = .{
    .kind = "declaration_not_a_function",
    .place = "src/refused_name.ts:2:1",
};

const refused_export_source =
    \\// [handle] .refused_export
    \\function save(): string {
    \\  return "ok";
    \\}
    \\
;
const refused_export_said: Said = .{
    .kind = "function_not_exported",
    .place = "src/refused_export.ts:2:10",
};

const refused_comment_source =
    \\// [handle] .refused_comment
    \\// saves nothing
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
;
const refused_comment_said: Said = .{
    .kind = "comment_under_annotation",
    .place = "src/refused_comment.ts:2:1",
};

/// A comment under a route's directives that is none of them.
const refused_route_comment_source =
    \\// [route] .refused_route_comment
    \\// match POST /refused
    \\// the route
    \\export function route(): null {
    \\  return null;
    \\}
    \\
;
const refused_route_comment_said: Said = .{
    .kind = "comment_under_annotation",
    .place = "src/refused_route_comment.ts:3:1",
};

/// An overload signature, its function after it.
const refused_overload_source =
    \\// [handle] .refused_overload
    \\export function handle(): string;
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
;
const refused_overload_said: Said = .{
    .kind = "function_without_body",
    .place = "src/refused_overload.ts:2:17",
};

/// A constant whose value is what a call returns.
const refused_wrap_source =
    \\// [handle] .refused_wrap
    \\export const handle = wrap((): string => "ok");
    \\
;
const refused_wrap_said: Said = .{
    .kind = "constant_not_a_function",
    .place = "src/refused_wrap.ts:2:14",
};

/// An arrow with no `;`, a function after it.
const refused_arrow_source =
    \\// [handle] .refused_arrow
    \\export const handle = (): string => "ok"
    \\
    \\export function other(): string {
    \\  return "other";
    \\}
    \\
;
const refused_arrow_said: Said = .{
    .kind = "arrow_without_semicolon",
    .place = "src/refused_arrow.ts:2:14",
};

/// A worker's failure operation, its [handle] with no function.
const refused_skip_source =
    \\// [worker] .refused_skip
    \\// timeout 1s
    \\// failed .refused_skip_failed
    \\export async function refused_skip() {}
    \\
    \\// [prefetch] .refused_skip_failed
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .refused_skip_failed
    \\
;
const refused_skip_said: Said = .{
    .kind = "submitted_handle_without_function",
    .place = "src/refused_skip.ts:11:4",
};

/// One phase of an operation in two files.
const refused_twice_source =
    \\// [handle] .refused_twice
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
;
/// The second the build read is said: either file, by the order the
/// directory is walked in.
const refused_twice_said: Said = .{
    .kind = "phase_repeated",
    .place = "src/refused_twice_a.ts:1:4",
    .place_other = "src/refused_twice_b.ts:1:4",
};

const refused_files = [_]SourceFile{
    .{ .path = "src/refused_name.ts", .source = refused_name_source },
    .{ .path = "src/refused_export.ts", .source = refused_export_source },
    .{ .path = "src/refused_comment.ts", .source = refused_comment_source },
    .{ .path = "src/refused_route_comment.ts", .source = refused_route_comment_source },
    .{ .path = "src/refused_overload.ts", .source = refused_overload_source },
    .{ .path = "src/refused_wrap.ts", .source = refused_wrap_source },
    .{ .path = "src/refused_arrow.ts", .source = refused_arrow_source },
    .{ .path = "src/refused_skip.ts", .source = refused_skip_source },
    .{ .path = "src/refused_twice_a.ts", .source = refused_twice_source },
    .{ .path = "src/refused_twice_b.ts", .source = refused_twice_source },
};

/// A diagnostic the build says: its kind and where it first points
/// (`path:line:column`), or the other place when there are two it may
/// point at.
const Said = struct { kind: []const u8, place: []const u8, place_other: ?[]const u8 = null };

const refused_said = [_]Said{
    refused_name_said,
    refused_export_said,
    refused_comment_said,
    refused_route_comment_said,
    refused_overload_said,
    refused_wrap_said,
    refused_arrow_said,
    refused_skip_said,
    refused_twice_said,
};

test "scaffolded project: each annotation binds the function under it, by its name" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    for (bound_files) |file| {
        try dir.writeFile(.{ .sub_path = file.path, .data = file.source });
    }

    // What it cannot bind stops the build, each saying why.
    try build_refused_expect(shell, project, dir);

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // Each operation is answered by its own render, and its own handle
    // wrote its item.
    for (bound_operations) |operation| {
        const answer = try dev.request(.POST, operation.path, operation.body);
        try answer.expect_ok();
        if (std.mem.indexOf(u8, answer.body, operation.page) == null) {
            std.debug.print("POST {s} answered: {s}\n", .{ operation.path, answer.body });
            return error.TestUnexpectedResult;
        }
        try dev.wait_until_body(.GET, "/", operation.written);
    }
}

/// What the build writes for the server and the sidecar: a refused
/// build leaves each as it was, or absent.
const generated_paths = [_][]const u8{
    "tigerweb/manifest.json",
    "tigerweb/project.generated.zig",
    "tigerweb/handlers.generated.ts",
};

/// The file at `path` in `dir`, or null where there is none.
fn generated_read(shell: *Shell, dir: std.fs.Dir, path: []const u8) !?[]const u8 {
    return dir.readFileAlloc(shell.arena.allocator(), path, 64 << 20) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
}

/// `tiger-web build` of the project with `refused_files` added fails,
/// says each of `refused_said`, and leaves what it generates as it
/// was. The files are removed after.
fn build_refused_expect(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    var generated: [generated_paths.len]?[]const u8 = undefined;
    for (generated_paths, &generated) |path, *before| {
        before.* = try generated_read(shell, dir, path);
    }

    for (refused_files) |file| {
        try dir.writeFile(.{ .sub_path = file.path, .data = file.source });
    }
    defer {
        for (refused_files) |file| {
            dir.deleteFile(file.path) catch @panic("a refused handler could not be removed");
        }
    }

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const build = try shell.exec_raw("{cli} build src/", .{ .cli = cli_exe });
    try std.testing.expect(build.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), build.term.Exited);
    for (refused_said) |said| {
        const other_said = if (said.place_other) |other|
            project_tests.build_said(build.stderr, said.kind, other)
        else
            false;
        if (!project_tests.build_said(build.stderr, said.kind, said.place) and !other_said) {
            std.debug.print("not said: {s} at {s}\nstderr: {s}\n", .{
                said.kind,
                said.place,
                build.stderr,
            });
            return error.TestUnexpectedResult;
        }
    }
    for (generated_paths, generated) |path, before| {
        const after = try generated_read(shell, dir, path);
        if (before) |bytes| {
            try std.testing.expect(after != null);
            try std.testing.expectEqualStrings(bytes, after.?);
        } else {
            try std.testing.expect(after == null);
        }
    }
}
