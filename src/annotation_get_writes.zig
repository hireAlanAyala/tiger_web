//! A GET only reads: a route whose match is GET, and whose `[handle]`
//! writes, dispatches a worker or changes the session, is refused
//! (`get_writes`; `docs/plans/audit-build-1.md`, section 4). A browser
//! sends a GET by itself (a link followed, a tab restored, a preview, a
//! retry), another site can make it send one with the user's cookie (the
//! server's cross-site refusal lets a GET through), and a live page's
//! runs again on every change. A live route's is this rule, not one of
//! its own.
//!
//! The server holds a sidecar's answer to the same at run time, for what
//! no reading of the code sees (`get_refusal` in
//! `framework/sidecar_answer.zig`). In a file of its own because the
//! scanner is near the 256 KiB a file may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const body_checks = @import("annotation_body_checks.zig");
const handle_checks = @import("annotation_handle_checks.zig");
const diagnostic = @import("build_diagnostic.zig");

const Annotation = scanner.Annotation;
const HandleCode = handle_checks.HandleCode;
const Diagnostics = diagnostic.List;
const Span = diagnostic.Span;

/// Refuse `handle` where it writes, when its operation's route matches a
/// GET. `code` is what was read of a sidecar's handle; null for a Zig
/// one, which is read by its words alone.
pub fn check(
    diagnostics: *Diagnostics,
    annotations: []const Annotation,
    handle: Annotation,
    content: []const u8,
    code: ?*const HandleCode,
    line_comment: []const u8,
) void {
    assert(handle.phase == .execute);
    assert(line_comment.len > 0);
    const route = for (annotations) |ann| {
        if (ann.phase != .translate) continue;
        if (std.mem.eql(u8, ann.operation, handle.operation)) break ann;
    } else return; // A cron's or a submitted operation's: no browser asks for it.
    const match = route.route_match orelse return;
    if (match.method != .get) return;
    const at = write_find(handle, content, code, line_comment) orelse return;
    diagnostics.add(diagnostic.make(.get_writes, handle.file_index, at, .{
        .annotation = handle.span,
        .name = at.text(content),
        .related = .{ .file = route.file_index, .span = match.span },
    }));
}

/// Where the handle writes: its first write or dispatch, or else the
/// `session` it returns, or else the word for which it is taken to write
/// (`handle_may_write`: a `db` given to a helper).
fn write_find(
    handle: Annotation,
    content: []const u8,
    code_maybe: ?*const HandleCode,
    line_comment: []const u8,
) ?Span {
    const body = handle.binding.function.body;
    if (code_maybe) |code| {
        if (code.writes.items.len > 0) return code.writes.items[0].call;
        for (code.returns.items) |returned| {
            if (handle_checks.session_returned(content, returned)) |session| return session;
        }
    }
    const word = body_checks.handle_write_word(body.text(content), line_comment) orelse
        return null;
    return .{
        .start = @intCast(body.start + word.start),
        .end = @intCast(body.start + word.end),
    };
}

// =====================================================================
// Tests
// =====================================================================

/// `content`, scanned as `path`, with each of its handles checked.
fn test_check(
    path: []const u8,
    content: []const u8,
    expected: []const diagnostic.Expected,
    related_line: u32,
) !void {
    const allocator = std.testing.allocator;
    var annotations = std.ArrayList(Annotation).init(allocator);
    defer {
        for (annotations.items) |ann| {
            allocator.free(ann.operation);
            allocator.free(ann.file);
            if (ann.route_match) |match| match.deinit(allocator);
        }
        annotations.deinit();
    }

    const files = [_]diagnostic.File{.{ .path = path, .content = content }};
    var diagnostics: Diagnostics = .{};
    _ = try scanner.scan_file_content(
        allocator,
        &diagnostics,
        0,
        content,
        "//",
        path,
        &annotations,
    );
    for (annotations.items) |ann| {
        if (ann.phase != .execute) continue;
        if (std.mem.endsWith(u8, path, ".zig")) {
            check(&diagnostics, annotations.items, ann, content, null, "//");
            continue;
        }
        var code = try handle_checks.handle_read(allocator, content, ann.binding.function, "//");
        defer code.deinit();

        check(&diagnostics, annotations.items, ann, content, &code, "//");
    }
    try diagnostic.expect_errors(&files, &diagnostics, expected);
    for (diagnostics.errors_slice()) |refused| {
        const at = diagnostic.location(content, refused.related.?.span.start);
        try std.testing.expectEqual(related_line, at.line);
    }
}

fn test_route(comptime method: []const u8, comptime body: []const u8) []const u8 {
    return "// [route] .t\n// match " ++ method ++ " /t\nexport function route() {}\n" ++
        "// [handle] .t\nexport function handle(ctx, db) {\n" ++ body ++ "}\n";
}

test "get_writes: a GET's handle refused where it writes, its match beside" {
    const Case = struct { body: []const u8, line: u32, column: u32 };
    const cases = [_]Case{
        .{
            .body = "  db.execute(\"DELETE FROM t\").expectRows(\"any\");\n  return \"ok\";\n",
            .line = 6,
            .column = 3,
        },
        .{ .body = "  ctx.write([\"X\"]);\n  return \"ok\";\n", .line = 6, .column = 3 },
        .{ .body = "  worker.charge(ctx.id, {});\n  return \"ok\";\n", .line = 6, .column = 3 },
        // Any change of the session, also in one branch.
        .{
            .body = "  return { status: \"ok\", session: \"signOut\" };\n",
            .line = 6,
            .column = 26,
        },
        .{
            .body = "  if (ctx.id) return \"no\";\n" ++
                "  return ctx.now ? \"ok\" : { status: \"in\", session: { signIn: 1n } };\n",
            .line = 7,
            .column = 43,
        },
        // Given to a helper: taken to write (`handle_may_write`).
        .{ .body = "  save(db, ctx);\n  return \"ok\";\n", .line = 6, .column = 8 },
    };
    inline for (cases) |case| {
        try test_check("src/t.ts", test_route("GET", case.body), &.{.{
            .kind = .get_writes,
            .path = "src/t.ts",
            .line = case.line,
            .column = case.column,
            .operation = "t",
        }}, 2);
        try test_check("src/t.ts", test_route("POST", case.body), &.{}, 0);
    }
    // A Zig handle, by its words; the `db` it discards is none.
    const zig_head = "// [route] .t\n// match GET /t\npub fn route() void {}\n// [handle] .t\n" ++
        "pub fn handle(ctx: Context, db: anytype) R {\n";
    try test_check("h/t.zig", zig_head ++ "    save(db);\n    return .{};\n}\n", &.{.{
        .kind = .get_writes,
        .path = "h/t.zig",
        .line = 6,
        .column = 10,
        .operation = "t",
    }}, 2);
    try test_check("h/t.zig", zig_head ++ "    _ = db;\n    return .{};\n}\n", &.{}, 0);
}

test "get_writes: a GET that reads, and a handle no route asks for, are not refused" {
    try test_check("src/t.ts", test_route("GET", "  return \"ok\";\n"), &.{}, 0);
    // In a string or a comment it is no write; nor is an object that is
    // not returned.
    try test_check("src/t.ts", test_route("GET",
        \\  // db.execute("DELETE FROM t")
        \\  const shown = { session: "worker.charge()" };
        \\  return shown ? "ok" : "no";
        \\
    ), &.{}, 0);
    try test_check(
        "src/t.ts",
        "// [handle] .t\nexport function handle(ctx, db) {\n  worker.charge(ctx.id, {});\n" ++
            "  return \"ok\";\n}\n",
        &.{},
        0,
    );
}
