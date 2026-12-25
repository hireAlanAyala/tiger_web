//! The build's tests of a `[render]` held to its `[handle]`'s statuses
//! (`annotation_render_checks.zig`): which tests of `ctx.status` are the
//! render's own, that each status returned is covered, and that none
//! named is one the handle does not return. A case is a render, what is
//! refused in it, and nothing else.

const std = @import("std");
const scanner = @import("annotation_scanner.zig");
const handle_checks = @import("annotation_handle_checks.zig");
const render_checks = @import("annotation_render_checks.zig");
const build_diagnostic = @import("build_diagnostic.zig");

const Annotation = scanner.Annotation;
const Diagnostics = build_diagnostic.List;
const Kind = build_diagnostic.Kind;

/// A refusal: of the render whole (`at` empty), naming the status it
/// does not cover; or at the literal `at`, saying what to write.
const Refusal = struct { at: []const u8 = "", name: []const u8 };

/// The handle of most cases: `ok` and `not_found`.
const handle_two =
    \\// [handle] .t
    \\export function handle(ctx, db) {
    \\  if (!ctx.prefetched.order) return "not_found";
    \\  return "ok";
    \\}
    \\
;

const missing_ok: Refusal = .{ .name = "ok" };
const missing_not_found: Refusal = .{ .name = "not_found" };
const missing_both = [_]Refusal{ missing_not_found, missing_ok };

/// `content`, a handle and its render, is refused exactly as `expected`
/// says, in order.
fn test_check(content: []const u8, path: []const u8, expected: []const Refusal) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var annotations = std.ArrayList(Annotation).init(arena);
    var diagnostics: Diagnostics = .{};
    const files = [_]scanner.FileRecord{.{ .path = path, .content = content }};
    _ = try scanner.scan_file_content(arena, &diagnostics, 0, content, "//", path, &annotations);
    try build_diagnostic.expect_errors(&files, &diagnostics, &.{});

    const handle = for (annotations.items) |ann| {
        if (ann.phase == .execute) break ann;
    } else unreachable;
    var statuses: scanner.StatusSet = .{};
    var read_whole = true;
    switch (handle.binding) {
        .function => |function| if (std.mem.endsWith(u8, path, ".zig")) {
            const patterns = scanner.zig_adapter.handle_patterns;
            const body = function.body.text(content);
            statuses = scanner.extract_statuses_from_handle(body, patterns);
            read_whole = false;
        } else {
            const code = try handle_checks.handle_read(arena, content, function, "//");
            statuses = handle_checks.handle_statuses(&diagnostics, handle, content, &code);
            read_whole = diagnostics.errors_total == 0;
        },
        .skipped => statuses.add("ok"),
        .none, .refused => unreachable,
    }
    var said: Diagnostics = .{};
    try render_checks.check(arena, &said, annotations.items, &files, .{
        .handle = handle,
        .statuses = &statuses,
        .read_whole = read_whole,
    });

    errdefer {
        std.debug.print("{s}\n", .{content});
        for (said.errors_slice()) |*diagnostic| std.debug.print("said: {s} at {s}: {s}\n", .{
            @tagName(diagnostic.kind), diagnostic.span.text(content), diagnostic.name.slice(),
        });
    }
    try std.testing.expectEqual(expected.len, said.errors_total);
    for (expected, said.errors_slice()) |want, diagnostic| {
        const missing = want.at.len == 0;
        const kind: Kind = if (missing) .render_status_missing else .render_status_unreturned;
        try std.testing.expectEqual(kind, diagnostic.kind);
        try std.testing.expectEqualStrings(want.name, diagnostic.name.slice());
        const at = if (missing) "[render] .t" else want.at;
        try std.testing.expectEqualStrings(at, diagnostic.span.text(content));
        try std.testing.expectEqualStrings("[render] .t", diagnostic.annotation.?.text(content));
        if (missing) {
            // The return it does not cover, unless no code returns it.
            const related = diagnostic.related orelse {
                try std.testing.expectEqualStrings("ok", want.name);
                continue;
            };
            try std.testing.expectEqualStrings(want.name, related.span.text(content));
        } else {
            const related = diagnostic.related.?.span.text(content);
            try std.testing.expectEqualStrings("[handle] .t", related);
        }
    }
}

fn test_render(comptime render: []const u8, expected: []const Refusal) !void {
    try test_check(handle_two ++ "\n// [render] .t\n" ++ render ++ "\n", "src/t.ts", expected);
}

fn test_body(comptime body: []const u8, expected: []const Refusal) !void {
    try test_render(
        "export function render(ctx: RenderContext, page: Page): void {\n" ++ body ++ "\n}",
        expected,
    );
}

test "render: a switch on the status covers its cases" {
    try test_body(
        \\  switch (ctx.status) {
        \\    case "ok": page.html("<p>Yes</p>"); return;
        \\    case 'not_found': { page.html("<p>No</p>"); return; }
        \\  }
        \\  throw new Error("unreachable: " + ctx.status);
    , &.{});
    // Cases that fall through, a comment between, a type after the status.
    try test_body(
        \\  switch (/* what became of it */ ctx.status as Status) {
        \\    // Neither is told apart.
        \\    case "ok": case /* gone */ "not_found": page.html("<p>Done</p>");
        \\  }
    , &.{});
    // A `default` covers nothing.
    try test_body(
        \\  switch (ctx.status) {
        \\    case "ok": page.html("<p>Yes</p>"); return;
        \\    default: page.html("<p>No</p>");
        \\  }
    , &.{missing_not_found});
    // Two switches, and one inside a branch of an `if`.
    try test_body(
        \\  switch (ctx.status) { case "ok": page.html("<p>Yes</p>"); }
        \\  if (ctx.user) { switch (ctx.status) { case "not_found": page.html("<p>No</p>"); } }
    , &.{});
}

test "render: a comparison with the status covers it, either way round" {
    try test_body(
        \\  if (ctx.status === "ok") { page.html("<p>Yes</p>"); return; }
        \\  if ("not_found" === ctx.status && ctx.user !== null) page.html("<p>No</p>");
    , &.{});
    // A ternary, in a call's argument, in an object, in a template.
    try test_body(
        \\  page.html(ctx.status === "ok" ? "Yes" : view({ gone: ctx.status === "not_found" }));
    , &.{});
    try test_body(
        \\  page.html(`<p class="${a}">${ctx.status === "ok" ? `Yes ${b}` : "No"}</p>
        \\    ${"not_found" === ctx.status ? "gone" : ""}`);
    , &.{});
    // Every arm but the last is a test; the last names no status.
    try test_body(
        \\  page.html(ctx.status === "ok" ? "<p>Yes</p>" : "<p>No</p>");
    , &.{missing_not_found});
    // A `switch (true)`'s case is a comparison.
    try test_body(
        \\  switch (true) {
        \\    case ctx.status === "ok": page.html("<p>Yes</p>"); return;
        \\    case ctx.status === "not_found": page.html("<p>No</p>");
        \\  }
    , &.{});
    // Over lines, with comments between.
    try test_body(
        \\  if (ctx
        \\    .status // what became of it
        \\    === "ok") page.html("<p>Yes</p>");
        \\  else if (ctx.status === /* gone */ "not_found") page.html("<p>No</p>");
    , &.{});
}

test "render: `!==` covers nothing, and may name only what is returned" {
    try test_body(
        \\  if (ctx.status !== "ok") { page.html("<p>No</p>"); return; }
        \\  page.html("<p>Yes</p>");
    , &missing_both);
    try test_body(
        \\  switch (ctx.status) { case "ok": case "not_found": page.html("<p>Done</p>"); }
        \\  if (ctx.status !== "ok") page.sig({ failed: true });
        \\  if ("not_foud" !== ctx.status) page.sig({ found: true });
    , &.{.{ .at = "\"not_foud\"", .name = "`not_found`, which the handle returns" }});
    // `==` is neither.
    try test_body(
        \\  if (ctx.status == "ok") page.html("<p>Yes</p>");
        \\  if (ctx.status == "other") page.html("<p>No</p>");
    , &missing_both);
}

test "render: what is not a test of the status is not read" {
    // Comments and strings.
    try test_body(
        \\  // case "ok": ctx.status === "ok"
        \\  /* switch (ctx.status) { case "not_found": } */
        \\  page.html('ctx.status === "ok"');
        \\  page.html(`switch (ctx.status) { case "ok": case "not_found": }`);
        \\  page.html(/ctx.status === "ok"/.source);
    , &missing_both);
    // Another value's comparison, and a switch on another, which may
    // name what it likes.
    try test_body(
        \\  if (ctx.prefetched.order.status === "ok") page.html("<p>Yes</p>");
        \\  if (order.ctx.status === "not_found") page.html("<p>No</p>");
        \\  switch (ctx.prefetched.order.state) { case "ok": case "not_found": case "paid": }
        \\  switch (ctx.status.length) { case "ok": }
    , &missing_both);
    // A switch on another value inside one on the status, and the status
    // again after it.
    try test_body(
        \\  switch (ctx.status) {
        \\    case "ok":
        \\      switch (ctx.prefetched.order.state) {
        \\        case "paid": page.html("<p>Paid</p>"); return;
        \\        case "not_found": page.html("<p>Odd</p>"); return;
        \\      }
        \\      return;
        \\  }
    , &.{missing_not_found});
    try test_body(
        \\  switch (ctx.prefetched.order.state) {
        \\    case "paid": switch (ctx.status) { case "ok": page.html("<p>Paid</p>"); }
        \\    case "open": page.html("<p>Open</p>");
        \\  }
        \\  if (ctx.status === "not_found") page.html("<p>No</p>");
    , &.{});
    // What binds closer than the comparison is what is compared.
    try test_body(
        \\  assert(typeof ctx.status === "string");
        \\  if (ctx.status === "ok" + suffix || "a" + "ok" === ctx.status) page.html("<p>Yes</p>");
        \\  if (ctx.statuses === "ok" || ctx.status() === "ok" || ctx.status.x === "ok") return;
    , &missing_both);
}

test "render: the status under another name is not read" {
    try test_body(
        \\  const { status } = ctx;
        \\  switch (status) { case "ok": case "not_found": page.html("<p>Done</p>"); }
    , &missing_both);
    try test_body(
        \\  const status = ctx.status;
        \\  if (status === "ok" || status === "not_found") page.html("<p>Done</p>");
    , &missing_both);
    try test_render(
        \\export function render({ status }, page) {
        \\  switch (status) { case "ok": case "not_found": page.html("<p>Done</p>"); }
        \\}
    , &missing_both);
    // The context's own name is the render's to give.
    try test_render(
        \\export const render = (c: RenderContext, page: Page): void => {
        \\  switch (c.status) { case "ok": case "not_found": page.html("<p>Done</p>"); }
        \\  if (ctx.status === "nobodys") return;
        \\};
    , &.{});
    // An arrow whose body is an expression is the render itself.
    try test_render(
        \\export const render = (ctx, page) =>
        \\  page.html(ctx.status === "ok" ? "yes" : ctx.status === "not_found" ? "no" : "");
    , &.{});
}

test "render: a function's tests are its own, not the render's" {
    try test_body(
        \\  page.html(message(ctx));
    , &missing_both);
    // A declaration, a function expression, a method, arrows of either
    // body, a class: each inside the render.
    try test_body(
        \\  function a(c: number): string { return ctx.status === "ok" ? "a" : "b"; }
        \\  function b(): Promise<string> { switch (ctx.status) { case "ok": case "x": } }
        \\  const c = function () { return ctx.status === "ok"; };
        \\  const d = { e() { return ctx.status === "ok"; } };
        \\  const f = () => { if (ctx.status === "ok") return 1; };
        \\  const g = (x) => (y) => ctx.status === "ok" && x;
        \\  class H { i = ctx.status === "ok"; }
        \\  page.html(rows.map((row) => ctx.status === "ok" ? row.a : `${ctx.status === "ok"}`));
    , &missing_both);
    // And the render's own go on after each: an arrow's expression ends
    // at its `,`, its `)`, its `;` or its line.
    try test_body(
        \\  const f = (x) => x.a
        \\  if (ctx.status === "ok") page.html("<p>Yes</p>")
        \\  const g = (x) =>
        \\    x.a
        \\      .b
        \\  if (ctx.status === "not_found") page.html("<p>No</p>")
    , &.{});
    try test_body(
        \\  const rows = ctx.prefetched.rows.map((row) => row.name).join("");
        \\  const f = (x) => x.a; const list = [(x) => x, ctx.status === "ok"];
        \\  function a(): { b: number } | "c" { return 1; }
        \\  if (ctx.status === "not_found") page.html(rows);
    , &.{});
    try test_body(
        \\  page.html(`<ul>${rows.map((row) => `<li>${row.name}</li>`).join("")}</ul>`);
        \\  switch (ctx.status) { case "ok": case "not_found": return; }
    , &.{});
}

test "render: a status the handle does not return is refused, where it is named" {
    // A typo: the status meant is not covered either.
    try test_body(
        \\  switch (ctx.status) {
        \\    case "ok": page.html("<p>Yes</p>"); return;
        \\    case "not_fuond": page.html("<p>No</p>"); return;
        \\  }
    , &.{
        missing_not_found,
        .{ .at = "\"not_fuond\"", .name = "`not_found`, which the handle returns" },
    });
    // A dead branch, near none: which there are.
    const there_are = "a status the handle returns (`not_found`, `ok`)";
    try test_body(
        \\  switch (ctx.status) { case "ok": case "not_found": case "already_paid": return; }
        \\  if ("sold-out" === ctx.status || ctx.status === "") return;
    , &.{
        .{ .at = "\"already_paid\"", .name = there_are },
        .{ .at = "\"sold-out\"", .name = there_are },
        .{ .at = "\"\"", .name = there_are },
    });
    // Two as near: neither is guessed.
    try test_check(
        \\// [handle] .t
        \\export const handle = (ctx) => ctx.user ? "paid_a" : "paid_b";
        \\// [render] .t
        \\export function render(ctx, page) {
        \\  switch (ctx.status) { case "paid_a": case "paid_b": case "paid_c": return; }
        \\}
        \\
    , "src/t.ts", &.{.{
        .at = "\"paid_c\"",
        .name = "a status the handle returns (`paid_a`, `paid_b`)",
    }});
    // More than an error has room for.
    const long = "a_status_whose_name_is_as_long_as_forty_eight_chars";
    try test_check(
        "// [handle] .t\nexport const handle = (ctx) => ctx.a ? \"" ++ long ++
            "_1\" : ctx.b ? \"" ++
            long ++ "_2\" : \"ok\";\n// [render] .t\nexport function render(ctx, page) {\n" ++
            "  switch (ctx.status) { case \"ok\": case \"" ++ long ++ "_1\": case \"" ++ long ++
            "_2\": case \"zz\": }\n}\n",
        "src/t.ts",
        &.{.{ .at = "\"zz\"", .name = "a status the handle returns (`" ++ long ++ "_1`, ...)" }},
    );
}

test "render: a handle of one status needs no test, and takes no other" {
    const one = "// [handle] .t\nexport function handle(ctx, db) { return \"added\"; }\n";
    const head = "// [render] .t\nexport function render(ctx, page) {\n";
    try test_check(one ++ head ++ "  page.html(\"<p>Added</p>\");\n}\n", "src/t.ts", &.{});
    try test_check(
        one ++ head ++ "  if (ctx.status === \"added\") page.html(\"<p>Added</p>\");\n}\n",
        "src/t.ts",
        &.{},
    );
    // `ok` is a status like another: not returned, it is not one.
    try test_check(
        one ++ head ++ "  if (ctx.status === \"ok\") page.html(\"<p>Added</p>\");\n}\n",
        "src/t.ts",
        &.{.{ .at = "\"ok\"", .name = "a status the handle returns (`added`)" }},
    );
    // Of a handle of several that returns no `ok`, none is asked for.
    try test_check(
        "// [handle] .t\nexport const handle = (ctx) => ctx.a ? \"added\" : \"kept\";\n" ++ head ++
            "  switch (ctx.status) { case \"added\": case \"kept\": }\n}\n",
        "src/t.ts",
        &.{},
    );
    // A handle with no function answers `ok`, and nothing else.
    try test_check("// [handle] .t\n\n" ++ head ++ "  page.html(\"\");\n}\n", "src/t.ts", &.{});
    try test_check(
        "// [handle] .t\n\n" ++ head ++
            "  switch (ctx.status) { case \"ok\": case \"not_found\": }\n}\n",
        "src/t.ts",
        &.{.{ .at = "\"not_found\"", .name = "a status the handle returns (`ok`)" }},
    );
    // One that only throws answers nothing.
    try test_check(
        "// [handle] .t\nexport function handle() { throw new Error(\"no\"); }\n" ++ head ++
            "  if (ctx.status === \"ok\") page.html(\"\");\n}\n",
        "src/t.ts",
        &.{},
    );
}

test "render: a return the build could not read keeps it from calling a status unreturned" {
    const handle = "// [handle] .t\nexport function handle(ctx) {\n" ++
        "  if (ctx.a) return \"kept\";\n  if (ctx.b) return \"added\";\n  return pick(ctx);\n}\n";
    const head = "// [render] .t\nexport function render(ctx, page) {\n";
    try test_check(
        handle ++ head ++ "  switch (ctx.status) { case \"kept\": case \"gone\": }\n}\n",
        "src/t.ts",
        &.{.{ .name = "added" }},
    );
}

test "render: a Zig render is held to the first rule alone, by its switch's arms" {
    const handle = "// [handle] .t\npub fn handle(ctx: Context, db: *Db) Result {\n" ++
        "    if (ctx.a) return .{ .status = .not_found };\n    return .{};\n}\n";
    const head = "// [render] .t\npub fn render(ctx: Context) []const u8 {\n" ++
        "    return switch (ctx.status) {\n        .ok => \"yes\",\n";
    try test_check(
        handle ++ head ++ "        .not_found, .gone => \"no\",\n" ++
            "        .other => \"\",\n    };\n}\n",
        "src/t.zig",
        &.{missing_not_found},
    );
    try test_check(
        handle ++ head ++ "        .not_found => \"no\",\n        .other => \"\",\n    };\n}\n",
        "src/t.zig",
        &.{},
    );
}
