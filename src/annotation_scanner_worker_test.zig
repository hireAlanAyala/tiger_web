//! The build's tests of workers: a worker's `// failed` directive, and
//! that it has a timeout and a failure operation; where `operation` may
//! be used (`operation_uses_check`), and the SDK's module that it is
//! imported from (`sdk_imports_check`); what a worker reads
//! (`worker_reads_check`); the operations workers name
//! (`worker_targets`) and what each may be (`worker_targets_check`);
//! and the project file's tables of them (`worker_failures`,
//! `worker_operations`). And what a render writes on: its parameter
//! `page` (`render_page_check`) and no import of the list it returned
//! before (`render_list_imports_check`), checks of the same shape as
//! `worker_db_not_named` and `operation_renamed`. In a file of their own because the scanner's
//! tests are near the 256 KiB a file may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const annotation_binding = @import("annotation_binding.zig");
const body_checks = @import("annotation_body_checks.zig");
const build_diagnostic = @import("build_diagnostic.zig");

const Diagnostics = build_diagnostic.List;
const Expected = build_diagnostic.Expected;
const File = build_diagnostic.File;
const Kind = build_diagnostic.Kind;
const Span = build_diagnostic.Span;
const Phase = scanner.Phase;
const Annotation = scanner.Annotation;
const OperationEntry = scanner.OperationEntry;
const WorkerTarget = scanner.WorkerTarget;
const FailedError = scanner.FailedError;
const PendingFailed = scanner.PendingFailed;
const parse_failed_directive = scanner.parse_failed_directive;
const failed_directive_take = scanner.failed_directive_take;
const Function = annotation_binding.Function;
const worker_targets_check = annotation_binding.worker_targets_check;
const operation_uses_check = body_checks.operation_uses_check;
const sdk_imports_check = body_checks.sdk_imports_check;
const worker_reads_check = body_checks.worker_reads_check;
const render_page_check = body_checks.render_page_check;
const render_list_imports_check = body_checks.render_list_imports_check;
const worker_targets = body_checks.worker_targets;

// --- The `// failed .operation` directive ---

test "failed directive: one action's name, with its dot" {
    const accepted = [_]struct { line: []const u8, operation: []const u8 }{
        .{ .line = "// failed .payment_failed", .operation = "payment_failed" },
        .{ .line = "  //   failed   .a  ", .operation = "a" },
        .{ .line = "// failed .retry2\r", .operation = "retry2" },
    };
    for (accepted) |case| {
        const directive = parse_failed_directive(case.line, "//").?;
        try std.testing.expectEqualStrings(case.operation, try directive.operation);
    }

    const refused = [_]struct { line: []const u8, err: FailedError }{
        .{ .line = "// failed", .err = error.NoName },
        .{ .line = "// failed .", .err = error.NoName },
        .{ .line = "// failed payment_failed", .err = error.NoName },
        .{ .line = "// failed ..a", .err = error.NoName },
        .{ .line = "// failed .a .b", .err = error.NotOneName },
        .{ .line = "// failed .a, .b", .err = error.NotOneName },
        .{ .line = "// failed .payment-failed", .err = error.NotOneName },
        .{ .line = "// failed .a()", .err = error.NotOneName },
    };
    for (refused) |case| {
        const directive = parse_failed_directive(case.line, "//").?;
        try std.testing.expectError(case.err, directive.operation);
    }

    // Another word, or not a comment: not the directive.
    for ([_][]const u8{
        "// failedOver .a",
        "// failed_count .a",
        "// the failed .a",
        "failed .a",
        "# failed .a",
    }) |line| {
        try std.testing.expect(parse_failed_directive(line, "//") == null);
    }
}

/// `line` on line 2 of src/charge.ts, under `// [phase] .charge` on line
/// 1, written into `buffer`, given to `failed_directive_take` as the
/// scan's file 0. Returns that file.
fn test_failed_take(
    diagnostics: *Diagnostics,
    buffer: []u8,
    phase: Phase,
    line: []const u8,
    pending: *PendingFailed,
) File {
    diagnostics.* = .{};
    const content = std.fmt.bufPrint(buffer, "// [{s}] .charge\n{s}\n", .{
        scanner.user_phase_name(phase),
        line,
    }) catch unreachable;
    const annotation_end = std.mem.indexOfScalar(u8, content, '\n').?;
    const directive = content[annotation_end + 1 ..][0..line.len];
    failed_directive_take(diagnostics, .{
        .file = 0,
        .content = content,
        .line = directive,
        .phase = phase,
        .annotation = Span.of(content, content["// ".len..annotation_end]),
    }, parse_failed_directive(directive, "//").?, pending);
    return .{ .path = "src/charge.ts", .content = content };
}

test "failed directive: once, and the build says what to write" {
    var diagnostics: Diagnostics = .{};
    var first_buffer: [128]u8 = undefined;
    var buffer: [128]u8 = undefined;

    var pending: PendingFailed = .{};
    const first = test_failed_take(
        &diagnostics,
        &first_buffer,
        .worker,
        "// failed .charge_failed",
        &pending,
    );
    try build_diagnostic.expect_errors(&.{first}, &diagnostics, &.{});
    try std.testing.expect(pending.seen);
    try std.testing.expectEqualStrings("charge_failed", pending.operation.?);

    // A second, refused even when it names the same operation: at the
    // directive.
    const second = test_failed_take(
        &diagnostics,
        &buffer,
        .worker,
        "// failed .charge_failed",
        &pending,
    );
    try build_diagnostic.expect_errors(&.{second}, &diagnostics, &.{.{
        .kind = .worker_failed_repeated,
        .path = "src/charge.ts",
        .line = 2,
        .column = 1,
        .operation = "charge",
    }});
    try std.testing.expectEqualStrings("charge_failed", pending.operation.?);

    // Each refusal: seen, so it is not also missing; no operation. At
    // what follows the word `failed`.
    for ([_]struct { line: []const u8, kind: Kind }{
        .{ .line = "// failed charge_failed", .kind = .worker_failed_names_nothing },
        .{ .line = "// failed .a .b", .kind = .worker_failed_not_one_name },
    }) |case| {
        pending = .{};
        const file = test_failed_take(&diagnostics, &buffer, .worker, case.line, &pending);
        try build_diagnostic.expect_errors(&.{file}, &diagnostics, &.{.{
            .kind = case.kind,
            .path = "src/charge.ts",
            .line = 2,
            .column = 11,
            .operation = "charge",
        }});
        try std.testing.expect(pending.seen);
        try std.testing.expect(pending.operation == null);
    }
}

/// One file through the walk, as the scan's file 0, into `arena`: its
/// annotations, what the walk said, and how many errors.
const TestWalk = struct {
    annotations: []const Annotation,
    diagnostics: *Diagnostics,
    files: []const File,
    errors: u32,

    fn expect_errors(walk: TestWalk, expected: []const Expected) !void {
        try build_diagnostic.expect_errors(walk.files, walk.diagnostics, expected);
        try std.testing.expectEqual(@as(u32, @intCast(expected.len)), walk.errors);
    }
};

fn test_walk(arena: std.mem.Allocator, content: []const u8, path: []const u8) !TestWalk {
    const diagnostics = try arena.create(Diagnostics);
    diagnostics.* = .{};
    const files = try arena.alloc(File, 1);
    files[0] = .{ .path = path, .content = content };
    var annotations = std.ArrayList(Annotation).init(arena);
    const errors = try scanner.file_scan(arena, diagnostics, 0, content, path, &annotations);
    return .{
        .annotations = annotations.items,
        .diagnostics = diagnostics,
        .files = files,
        .errors = errors,
    };
}

test "walk: a worker says how long it may run and what runs when it fails, with no default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    const both = try test_walk(arena,
        \\// [worker] .send
        \\// failed .send_failed
        \\// timeout 2m
        \\export async function send(ctx) {}
    , "t.ts");
    try both.expect_errors(&.{});
    try std.testing.expectEqual(@as(usize, 1), both.annotations.len);
    try std.testing.expectEqualStrings("send_failed", both.annotations[0].failed.?);
    try std.testing.expectEqual(@as(?u32, 120_000), both.annotations[0].timeout_ms);

    // Missing either, or both: each said once, at the annotation; the
    // worker is registered all the same.
    const timeout_missing: Expected = .{
        .kind = .worker_timeout_missing,
        .path = "t.ts",
        .line = 1,
        .column = 4,
        .operation = "send",
    };
    const failed_missing: Expected = .{
        .kind = .worker_failed_missing,
        .path = "t.ts",
        .line = 1,
        .column = 4,
        .operation = "send",
    };
    const cases = [_]struct { content: []const u8, said: []const Expected }{
        .{
            .content = "// [worker] .send\n// failed .send_failed\nexport async function s() {}\n",
            .said = &.{timeout_missing},
        },
        .{
            .content = "// [worker] .send\n// timeout 30s\nexport async function s() {}\n",
            .said = &.{failed_missing},
        },
        .{
            .content = "// [worker] .send\nexport async function s() {}\n",
            .said = &.{ timeout_missing, failed_missing },
        },
        // A `failed` refused is said where it is, and is not missing: at
        // the name it does not write with its dot.
        .{
            .content = "// [worker] .send\n// timeout 30s\n// failed send_failed\n" ++
                "export async function s() {}\n",
            .said = &.{.{
                .kind = .worker_failed_names_nothing,
                .path = "t.ts",
                .line = 3,
                .column = 11,
                .operation = "send",
            }},
        },
        .{
            .content = "// [worker] .send\n// timeout 30s\n// failed .a\n// failed .b\n" ++
                "export async function s() {}\n",
            .said = &.{.{
                .kind = .worker_failed_repeated,
                .path = "t.ts",
                .line = 4,
                .column = 1,
                .operation = "send",
            }},
        },
    };
    for (cases) |case| {
        const walked = try test_walk(arena, case.content, "t.ts");
        try walked.expect_errors(case.said);
        try std.testing.expectEqual(@as(usize, 1), walked.annotations.len);
    }

    // Under any other annotation it is a comment, which it cannot have.
    const handle = try test_walk(
        arena,
        "// [handle] .a\n// failed .b\nexport function handle() {}\n",
        "t.ts",
    );
    try handle.expect_errors(&.{.{
        .kind = .comment_under_annotation,
        .path = "t.ts",
        .line = 2,
        .column = 1,
        .operation = "a",
    }});
}

// --- Where `operation` may be used ---

/// What `operation_uses_check` says of one file, the scan's file 0, with
/// the annotations the walk reads in it: `expected`, and no warning.
fn test_operation_uses(
    arena: std.mem.Allocator,
    content: []const u8,
    path: []const u8,
    expected: []const Expected,
) !void {
    const walked = try test_walk(arena, content, path);
    try walked.expect_errors(&.{});
    var diagnostics: Diagnostics = .{};
    operation_uses_check(&diagnostics, 0, walked.files[0], walked.annotations);
    try build_diagnostic.expect_errors(walked.files, &diagnostics, expected);
}

test "action uses: called in a worker's body, imported, a field of something else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try test_operation_uses(arena,
        \\import { action, type WorkerContext } from "tigerweb-node";
        \\
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx: WorkerContext) {
        \\  // action.refunded(ctx.id, {}) once refunds exist
        \\  const note = "action.refunded(ctx.id)";
        \\  if (ctx.data.kind === ctx.operation) return;
        \\  action.charged (ctx.id, { amount: 5 });
        \\}
        \\
        \\// [handle] .create
        \\export function handle(ctx, db) {
        \\  return ctx.operation === "create" ? "ok" : "invalid";
        \\}
    , "src/charge.ts", &.{});

    // A Zig file is not read: workers are written in TypeScript.
    try test_operation_uses(arena, "const action = 1;\n", "src/charge.zig", &.{});
}

test "action uses: outside a worker's body, renamed, passed on, indexed, in a template" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    // Each at the word `operation`, under the annotation whose function
    // holds it, if any.
    try test_operation_uses(arena,
        \\import { action } from "tigerweb-node";
        \\
        \\// [handle] .create
        \\export function handle(ctx, db) {
        \\  db.execute("INSERT INTO t (id) VALUES (?1)", ctx.id);
        \\  action.charged(ctx.id, {});
        \\  return "ok";
        \\}
        \\
        \\function submit(id) {
        \\  action.charged(id, {});
        \\}
        \\
        \\const operation_later = (action) => action;
    , "src/a.ts", &.{
        .{
            .kind = .action_used_outside_worker,
            .path = "src/a.ts",
            .line = 6,
            .column = 3,
            .operation = "create",
        },
        .{ .kind = .action_used_outside_worker, .path = "src/a.ts", .line = 11, .column = 3 },
        // A parameter of that name, and the name read: the name is taken
        // in these files.
        .{ .kind = .action_used_outside_worker, .path = "src/a.ts", .line = 14, .column = 26 },
        .{ .kind = .action_used_outside_worker, .path = "src/a.ts", .line = 14, .column = 37 },
    });

    // The template at its backtick.
    try test_operation_uses(arena,
        \\import { action as submit } from "tigerweb-node";
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx) {
        \\  action["charged"](ctx.id, {});
        \\  const named = action;
        \\  await log(`sent ${action.charged(ctx.id, {})}`);
        \\}
    , "src/b.ts", &.{
        .{ .kind = .action_not_called, .path = "src/b.ts", .line = 1, .column = 10 },
        .{
            .kind = .action_indexed,
            .path = "src/b.ts",
            .line = 6,
            .column = 3,
            .operation = "charge",
        },
        .{
            .kind = .action_not_called,
            .path = "src/b.ts",
            .line = 7,
            .column = 17,
            .operation = "charge",
        },
        .{
            .kind = .action_call_in_template,
            .path = "src/b.ts",
            .line = 8,
            .column = 13,
            .operation = "charge",
        },
    });
}

test "action uses: a template's text may name a call, the code of its holes may not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    // A page's markup: the handler attribute and the script call the
    // browser's `operation`, and are text to the server.
    try test_operation_uses(arena,
        \\// [handle] .create
        \\export function handle(ctx, db) {
        \\  const note = `call action.create_item({}) from the page`;
        \\  return "ok";
        \\}
        \\
        \\// [render] .create
        \\export function render(ctx) {
        \\  return `<button onclick="action.create_item({ name: 'x' })">Add</button>
        \\<p>${ctx.count} of ${"action.create_item(1)"} // action.x(1)</p>
        \\<p>${ctx.items.map((item) => `<i>${item.operation.name(1)} ${`}`}</i>`)}</p>`;
        \\}
    , "src/a.ts", &.{});

    // The code of a hole runs on the server, in whichever function the
    // template is made: a request's handle, a render, a helper, a
    // template in a hole of another.
    try test_operation_uses(arena,
        \\// [handle] .create
        \\export function handle(ctx, db) {
        \\  const note = `made ${action.create_item(ctx.id, {})}`;
        \\  return "ok";
        \\}
        \\
        \\// [render] .create
        \\export function render(ctx) {
        \\  return `<p onclick="action.create_item({})">${
        \\    ctx.items.map((item) => `<i>${ action.create_item(item.id, {}) }</i>`)
        \\  }</p>`;
        \\}
        \\
        \\const label = (id) => `${"}"}${/* } */ action.create_item(id, {})}`;
    , "src/a.ts", &.{
        .{
            .kind = .action_call_in_template,
            .path = "src/a.ts",
            .line = 3,
            .column = 16,
            .operation = "create",
        },
        // The reader goes into a hole that holds a template: the call
        // is found as code.
        .{
            .kind = .action_used_outside_worker,
            .path = "src/a.ts",
            .line = 10,
            .column = 36,
            .operation = "create",
        },
        .{ .kind = .action_call_in_template, .path = "src/a.ts", .line = 14, .column = 23 },
    });
}

test "action uses: another module's name, renamed or not, is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try test_operation_uses(arena,
        \\import { action } from "./operations.ts";
        \\import { submit as action } from "./operations.ts";
    , "src/c.ts", &.{
        .{ .kind = .name_imported_from_other_module, .path = "src/c.ts", .line = 1, .column = 10 },
        .{ .kind = .name_imported_from_other_module, .path = "src/c.ts", .line = 2, .column = 20 },
    });
}

test "action uses: the SDK's old name `operation`, imported from it, is refused with the new" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try test_operation_uses(arena,
        \\import { operation, type WorkerContext } from "tigerweb-node";
        \\import { operation as submit } from "tigerweb-node";
        \\import { operation as mine } from "./operations.ts";
        \\
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx: WorkerContext) {
        \\  operation.charged(ctx.id, {});
        \\}
        \\
        \\const operation = { kind: "x" };
    , "src/d.ts", &.{
        .{ .kind = .operation_renamed, .path = "src/d.ts", .line = 1, .column = 10 },
        .{ .kind = .operation_renamed, .path = "src/d.ts", .line = 2, .column = 10 },
    });
}

// --- What a render writes on ---

/// What `render_page_check` and `render_list_imports_check` say of one
/// file, the scan's file 0: `expected`, and nothing from the walk.
fn test_render_page(
    arena: std.mem.Allocator,
    content: []const u8,
    path: []const u8,
    expected: []const Expected,
) !void {
    const walked = try test_walk(arena, content, path);
    try walked.expect_errors(&.{});
    var diagnostics: Diagnostics = .{};
    for (walked.annotations) |ann| {
        if (ann.phase != .render) continue;
        render_page_check(&diagnostics, ann, walked.files[0].content);
    }
    render_list_imports_check(&diagnostics, 0, walked.files[0], walked.annotations);
    try build_diagnostic.expect_errors(walked.files, &diagnostics, expected);
}

test "render page: the second parameter named page, in a function, an arrow, with types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    try test_render_page(arena,
        \\import { esc, value, type Page, type RenderContext } from "tigerweb-node";
        \\import { html } from "./markup.ts";
        \\
        \\// [render] .a
        \\export function render(ctx: RenderContext, page: Page): void {
        \\  page.html(html(esc(ctx.status)));
        \\}
        \\
        \\// [render] .b
        \\export const b_render = (_ctx: RenderContext, page: Page) => page.html("<p>b</p>");
        \\
        \\// [render] .c
        \\export function c_render(ctx: { status: string /* , out */ }, page /* : Page */) {
        \\  const note = { html: "x", js: 1, signals: [] };
        \\  page.set({ n: value(1), html: note.html });
        \\}
    , "src/a.ts", &.{});

    // A Zig render takes no page: its answer is its return.
    try test_render_page(arena,
        \\// [render] .a
        \\pub fn render(ctx: Context) []const u8 {
        \\    return "";
        \\}
    , "src/a.zig", &.{});
}

test "render page: another name, none, one parameter; the old list imported" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    try test_render_page(arena,
        \\import { esc, html, signals } from "tigerweb-node";
        \\import { js as code } from "tigerweb-node";
        \\
        \\// [render] .a
        \\export function render(ctx, out) {
        \\  out.html("<p>a</p>");
        \\}
        \\
        \\// [render] .b
        \\export function b_render(ctx) {
        \\  return "<p>b</p>";
        \\}
        \\
        \\// [render] .c
        \\export const c_render = () => "<p>c</p>";
        \\
        \\// [render] .d
        \\export const d_render = (ctx, pages) => pages.html("<p>d</p>");
    , "src/a.ts", &.{
        .{
            .kind = .render_page_not_named,
            .path = "src/a.ts",
            .line = 5,
            .column = 1,
            .operation = "a",
        },
        .{
            .kind = .render_page_not_named,
            .path = "src/a.ts",
            .line = 10,
            .column = 1,
            .operation = "b",
        },
        .{
            .kind = .render_page_not_named,
            .path = "src/a.ts",
            .line = 15,
            .column = 1,
            .operation = "c",
        },
        .{
            .kind = .render_page_not_named,
            .path = "src/a.ts",
            .line = 18,
            .column = 1,
            .operation = "d",
        },
        .{ .kind = .render_list_renamed, .path = "src/a.ts", .line = 1, .column = 15 },
        .{ .kind = .render_list_renamed, .path = "src/a.ts", .line = 1, .column = 21 },
        .{ .kind = .render_list_renamed, .path = "src/a.ts", .line = 2, .column = 10 },
    });
}

// --- The SDK's one door ---

/// What `sdk_imports_check` says of one file, src/a.ts, the scan's file
/// 0: `expected`, and no warning.
fn test_sdk_imports(content: []const u8, expected: []const Expected) !void {
    const files = [_]File{.{ .path = "src/a.ts", .content = content }};
    var diagnostics: Diagnostics = .{};
    sdk_imports_check(&diagnostics, 0, files[0]);
    try build_diagnostic.expect_errors(&files, &diagnostics, expected);
}

test "sdk imports: a static named import is the one door" {
    // The first import after a comment that ends in a full stop: the
    // examples' handlers open that way.
    try test_sdk_imports(
        \\// The order is placed: it is charged.
        \\
        \\import type { HandleContext, WriteDb } from "tigerweb-node";
        \\import {
        \\  // The SDK's two primitives.
        \\  worker, action,
        \\  type WorkerContext,
        \\} from 'tigerweb-node';
        \\import { esc } from "./esc.ts";
        \\// import * as tw from "tigerweb-node", said in a comment.
        \\const note = "tigerweb-node-extra";
        \\export function handle(ctx: HandleContext, db: WriteDb) {
        \\  return ctx.data.from === note ? "ok" : "invalid";
        \\}
    , &.{});
    // A native file imports no SDK: it is given the project's `worker`.
    const files = [_]File{.{ .path = "src/a.zig", .content = "const s = \"tigerweb-node\";" }};
    var diagnostics: Diagnostics = .{};
    sdk_imports_check(&diagnostics, 0, files[0]);
    try build_diagnostic.expect_errors(&files, &diagnostics, &.{});
}

test "sdk imports: every other door is refused, each with its own kind" {
    // Each at the module's string literal, its opening quote.
    const cases = [_]struct { content: []const u8, kind: Kind, line: u32, column: u32 }{
        .{
            .content = "import * as tw from \"tigerweb-node\";",
            .kind = .sdk_imported_as_namespace,
            .line = 1,
            .column = 21,
        },
        .{
            .content = "import type * as tw from \"tigerweb-node\";",
            .kind = .sdk_imported_as_namespace,
            .line = 1,
            .column = 26,
        },
        .{
            .content = "import tw from \"tigerweb-node\";",
            .kind = .sdk_imported_by_default,
            .line = 1,
            .column = 16,
        },
        .{
            .content = "import tw, { worker } from \"tigerweb-node\";",
            .kind = .sdk_imported_by_default,
            .line = 1,
            .column = 28,
        },
        .{
            .content = "const tw = require(\"tigerweb-node\");",
            .kind = .sdk_required,
            .line = 1,
            .column = 20,
        },
        .{
            .content = "import tw = require( /* the SDK */ 'tigerweb-node');",
            .kind = .sdk_required,
            .line = 1,
            .column = 36,
        },
        .{
            .content = "const tw = await import(\"tigerweb-node\");",
            .kind = .sdk_imported_at_run_time,
            .line = 1,
            .column = 25,
        },
        .{
            .content = "export { worker } from \"tigerweb-node\";",
            .kind = .sdk_exported_again,
            .line = 1,
            .column = 24,
        },
        .{
            .content = "import { esc } from \"./esc.ts\";\nexport * from \"tigerweb-node\";",
            .kind = .sdk_exported_again,
            .line = 2,
            .column = 15,
        },
        .{
            .content = "import { worker } from \"tigerweb-node/src/worker.ts\";",
            .kind = .sdk_path_imported,
            .line = 1,
            .column = 24,
        },
        .{
            .content = "const name = \"tigerweb-node\";",
            .kind = .sdk_named_outside_import,
            .line = 1,
            .column = 14,
        },
        .{
            .content = "import \"tigerweb-node\";",
            .kind = .sdk_named_outside_import,
            .line = 1,
            .column = 8,
        },
    };
    for (cases) |case| {
        try test_sdk_imports(case.content, &.{.{
            .kind = case.kind,
            .path = "src/a.ts",
            .line = case.line,
            .column = case.column,
        }});
    }
}

test "sdk imports: an action reached through a namespace is refused at its import" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    const content =
        \\import * as tw from "tigerweb-node";
        \\
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx, db) {
        \\  tw.operation.charged(ctx.id, {});
        \\}
    ;
    // A member is not the SDK's binding, so the word's check passes it
    // by; the namespace import it was reached through is the error.
    try test_operation_uses(arena, content, "src/a.ts", &.{});
    try test_sdk_imports(content, &.{.{
        .kind = .sdk_imported_as_namespace,
        .path = "src/a.ts",
        .line = 1,
        .column = 21,
    }});
}

// --- What a worker reads ---

const test_function: Function = .{
    .name = "f",
    .line = 2,
    .declaration = .{ .start = 0, .end = 0 },
    .header = .{ .start = 0, .end = 0 },
    .body = .{ .start = 0, .end = 0 },
    .body_kind = .block,
};

/// A worker target's site, where the checks under test read none.
const no_site: Span = .{ .start = 0, .end = 0 };

/// The annotation on line `line` of `files[file_index]`, which is
/// `// [phase] .operation`: its span is that text.
fn test_phase(
    files: []const File,
    file_index: u16,
    phase: Phase,
    operation: []const u8,
    line: u32,
) Annotation {
    assert(line > 0);
    const content = files[file_index].content;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_number: u32 = 0;
    const text = while (lines.next()) |text| {
        line_number += 1;
        if (line_number == line) break text;
    } else unreachable;
    const annotation = text[std.mem.indexOfScalar(u8, text, '[').?..];
    var buffer: [128]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "[{s}] .{s}", .{
        scanner.user_phase_name(phase),
        operation,
    }) catch unreachable;
    assert(std.mem.eql(u8, annotation, written));
    return .{
        .phase = phase,
        .operation = operation,
        .file = files[file_index].path,
        .line = line,
        .file_index = file_index,
        .span = Span.of(content, annotation),
        .binding = if (phase == .cron) .none else .{ .function = test_function },
    };
}

/// Where a worker's read is said to be wrong: at the first `at` of its
/// body, or, when null, at its header.
const TestRead = struct { kind: Kind, at: ?[]const u8 };

fn test_reads(body: []const u8, said: []const TestRead) !void {
    try test_reads_of("export async function charge(ctx, db)", body, said);
}

/// `header` and `body` as the function of `// [worker] .charge` on line
/// 1 of src/charge.ts, through `worker_reads_check`: what it says is
/// `said`, in order, and no more.
fn test_reads_of(header: []const u8, body: []const u8, said: []const TestRead) !void {
    assert(body[0] == '{');
    const annotation = "// [worker] .charge\n";
    const content = try std.mem.concat(
        std.testing.allocator,
        u8,
        &.{ annotation, header, " ", body, "\n" },
    );
    defer std.testing.allocator.free(content);

    const header_start: u32 = annotation.len;
    const body_start: u32 = header_start + @as(u32, @intCast(header.len)) + 1;
    const body_end: u32 = body_start + @as(u32, @intCast(body.len));
    const files = [_]File{.{ .path = "src/charge.ts", .content = content }};
    var worker = test_phase(&files, 0, .worker, "charge", 1);
    // As `declaration_parse` binds a block: the header with the space
    // before its `{`, the body after it.
    worker.binding = .{ .function = .{
        .name = "charge",
        .line = 2,
        .declaration = .{ .start = header_start, .end = body_end },
        .header = .{ .start = header_start, .end = body_start },
        .body = .{ .start = body_start + 1, .end = body_end },
        .body_kind = .block,
    } };

    var diagnostics: Diagnostics = .{};
    worker_reads_check(&diagnostics, worker, content, "//");

    var expected_buffer: [4]Expected = undefined;
    for (said, 0..) |read, index| {
        const offset: u32 = if (read.at) |at|
            body_start + @as(u32, @intCast(std.mem.indexOf(u8, body, at).?))
        else
            header_start;
        const location = build_diagnostic.location(content, offset);
        expected_buffer[index] = .{
            .kind = read.kind,
            .path = "src/charge.ts",
            .line = location.line,
            .column = location.column,
            .operation = "charge",
        };
    }
    const expected = expected_buffer[0..said.len];
    try build_diagnostic.expect_errors(&files, &diagnostics, expected);
}

test "worker reads: each a SELECT written out as one string literal" {
    try test_reads(
        \\{
        \\  const order = await db.query("SELECT id, total FROM orders WHERE id = ?1", ctx.id);
        \\  const items = await db.queryAll('SELECT id FROM items WHERE order_id = ?1', ctx.id);
        \\  const note = await db.query( /* the note */ "select note FROM notes" );
        \\  // db.query(sql), said in a comment
        \\  const other = mydb.query(sql);
        \\  return { order, items, note, other };
        \\}
    , &.{});

    // At the first argument: what it is, or the `)` where there is none.
    for ([_]struct { body: []const u8, at: []const u8 }{
        .{ .body = "{ await db.query(sql, ctx.id); }", .at = "sql" },
        .{ .body = "{ await db.query(\"SELECT \" + table); }", .at = "\"SELECT" },
        .{ .body = "{ await db.queryAll(sql_for(ctx.data.kind)); }", .at = "sql_for" },
        .{ .body = "{ await db.query(`SELECT id FROM t WHERE id = ${ctx.id}`); }", .at = "`" },
        .{ .body = "{ await db.query(); }", .at = ")" },
        .{ .body = "{ await db.query(\"SELECT 1\n); }", .at = "\"" },
        .{ .body = "{ await db.query('SELECT 1\" , 1); }", .at = "'" },
    }) |case| {
        try test_reads(case.body, &.{.{ .kind = .worker_sql_not_literal, .at = case.at }});
    }

    for ([_]struct { body: []const u8, at: []const u8 }{
        .{
            .body = "{ await db.query(\"UPDATE orders SET paid = 1 WHERE id = ?1\", ctx.id); }",
            .at = "\"UPDATE",
        },
        .{ .body = "{ await db.queryAll('DELETE FROM orders'); }", .at = "'DELETE" },
        .{ .body = "{ await db.query(\"\"); }", .at = "\"\"" },
    }) |case| {
        try test_reads(case.body, &.{.{ .kind = .worker_sql_not_select, .at = case.at }});
    }

    // One error for each read.
    try test_reads(
        "{ await db.query(a); await db.query(\"SELECT 1\"); await db.query(\"INSERT 1\"); }",
        &.{
            .{ .kind = .worker_sql_not_literal, .at = "a)" },
            .{ .kind = .worker_sql_not_select, .at = "\"INSERT" },
        },
    );

    // A read in a template's `${...}` is code, and read.
    try test_reads(
        "{ log(`deleted ${await db.query(\"DELETE FROM orders\")}`); }",
        &.{.{ .kind = .worker_sql_not_select, .at = "\"DELETE" }},
    );
}

test "worker reads: through a second parameter named db" {
    const body = "{ await db.query(\"SELECT 1\"); }";
    for ([_][]const u8{
        // A worker that reads nothing may take its context alone.
        "export async function charge(ctx)",
        "export const charge = async ctx =>",
        "export async function charge(ctx: WorkerContext<{ a: number, b: string }>, db: ReadDb)",
        "export async function charge(\n  ctx: WorkerContext,\n  db: ReadDb,\n)",
        "export const charge = async (ctx: (a: number, b: number) => void, db) =>",
        "export async function charge(ctx, /* reads */ db?: ReadDb): Promise<void>",
    }) |header| {
        try test_reads_of(header, body, &.{});
    }

    // At the header.
    for ([_][]const u8{
        "export async function charge(ctx, reader)",
        "export async function charge(ctx, { query })",
        "export async function charge(ctx, ...rest)",
        "export async function charge(ctx: WorkerContext<{ a: number }>, database: ReadDb)",
        "export const charge = async (ctx, dbx) =>",
    }) |header| {
        try test_reads_of(header, "{}", &.{.{ .kind = .worker_db_not_named, .at = null }});
    }
}

test "worker reads: db is only called, so every read is one the build sees" {
    // A member is a field of something else.
    try test_reads("{ const a = ctx.data.db; const b = ctx\n  .db; const c = ctx?.db; }", &.{});

    // At the `db` that is not called.
    for ([_][]const u8{
        "{ const read = db.query; await read(sql); }",
        "{ await helper(db); }",
        "{ const reader = db; }",
        "{ await db[\"query\"](sql); }",
        "{ await db.query (sql); }",
        "{ await db?.query(sql); }",
        "{ const { query } = db; }",
        "{ const more = { ...db }; }",
        "{ log(`${db.query}`); }",
    }) |body| {
        try test_reads(body, &.{.{ .kind = .worker_db_not_called, .at = "db" }});
    }
}

// --- The operations workers name ---

test "worker_targets: each worker's failure, then its body's names, once each, in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    const content =
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx) {
        \\  action.charged(ctx.id, {});
        \\  if (ctx.data.retry) action.charged(ctx.id, {});
        \\  // action.refunded(ctx.id, {})
        \\  action.charge_failed(ctx.id, {});
        \\  action.audited (ctx.id, {});
        \\}
        \\
        \\// [worker] .refund
        \\// timeout 1m
        \\// failed .charge_failed
        \\export async function refund(ctx) {
        \\  action.charged(ctx.id, {});
        \\}
    ;
    const walked = try test_walk(arena, content, "src/w.ts");
    try walked.expect_errors(&.{});
    const targets = try worker_targets(arena, walked.annotations, walked.files);

    // Each site: a `// failed` directive's name with its dot, a call's
    // name after `operation.`.
    const expected = [_]struct {
        worker: []const u8,
        operation: []const u8,
        failure: bool,
        line: u32,
        column: u32,
    }{
        .{
            .worker = "charge",
            .operation = "charge_failed",
            .failure = true,
            .line = 3,
            .column = 11,
        },
        .{ .worker = "charge", .operation = "charged", .failure = false, .line = 5, .column = 10 },
        // Named in the body as well: refused (`worker_targets_check`).
        .{
            .worker = "charge",
            .operation = "charge_failed",
            .failure = false,
            .line = 8,
            .column = 10,
        },
        .{ .worker = "charge", .operation = "audited", .failure = false, .line = 9, .column = 10 },
        .{
            .worker = "refund",
            .operation = "charge_failed",
            .failure = true,
            .line = 14,
            .column = 11,
        },
        .{ .worker = "refund", .operation = "charged", .failure = false, .line = 16, .column = 10 },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.worker, got.worker);
        try std.testing.expectEqualStrings(want.operation, got.operation);
        try std.testing.expectEqual(want.failure, got.failure);
        const site = build_diagnostic.location(content, got.site.start);
        try std.testing.expectEqual(want.line, site.line);
        try std.testing.expectEqual(want.column, site.column);
        const name = got.site.text(content);
        if (want.failure) {
            try std.testing.expectEqualStrings(".", name[0..1]);
            try std.testing.expectEqualStrings(want.operation, name[1..]);
        } else {
            try std.testing.expectEqualStrings(want.operation, name);
        }
    }
}

/// Where `// failed .<operation>` names it: its name with its dot.
fn test_failed_site(content: []const u8, operation: []const u8) Span {
    var buffer: [64]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "// failed .{s}\n", .{operation}) catch unreachable;
    const at = std.mem.indexOf(u8, content, written).? + "// failed ".len;
    return Span.of(content, content[at..][0 .. operation.len + 1]);
}

/// Where `operation.<operation>(` names it: its name.
fn test_call_site(content: []const u8, operation: []const u8) Span {
    var buffer: [64]u8 = undefined;
    const written = std.fmt.bufPrint(&buffer, "action.{s}(", .{operation}) catch unreachable;
    const at = std.mem.indexOf(u8, content, written).? + "action.".len;
    return Span.of(content, content[at..][0..operation.len]);
}

test "worker_targets_check: what a worker may name, and why each other is refused" {
    // The places .charge names each operation a case gives it: a
    // `// failed` line for a failure, a call in its body for the rest.
    // More than one `// failed`: the places of the cases' targets, not a
    // worker the walk would take.
    const charge_content =
        \\// [worker] .charge
        \\// failed .nothing
        \\// failed .charge
        \\// failed .purge
        \\// failed .page
        \\// failed .charge_failed
        \\export async function charge(ctx) {
        \\  action.charged(ctx.id, {});
        \\  action.create(ctx.id, {});
        \\  action.nothing(ctx.id, {});
        \\  action.refund(ctx.id, {});
        \\  action.list(ctx.id, {});
        \\  action.native(ctx.id, {});
        \\  action.charge_failed(ctx.id, {});
        \\}
        \\
    ;
    const refund_content =
        \\// [worker] .refund
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function refund(ctx) {
        \\  action.charged(ctx.id, {});
        \\}
        \\
    ;
    const request = "// [route] .{0s}\n\n\n// [prefetch] .{0s}\n\n\n\n// [handle] .{0s}\n" ++
        "\n\n\n// [render] .{0s}\n";
    const submitted = "// [prefetch] .{0s}\n\n\n\n// [handle] .{0s}\n";
    const files = [_]File{
        .{ .path = "src/charge.ts", .content = charge_content },
        .{ .path = "src/refund.ts", .content = refund_content },
        .{
            .path = "src/failed.ts",
            .content = std.fmt.comptimePrint(submitted, .{"charge_failed"}),
        },
        .{ .path = "src/charged.ts", .content = std.fmt.comptimePrint(submitted, .{"charged"}) },
        .{ .path = "src/create.ts", .content = std.fmt.comptimePrint(request, .{"create"}) },
        .{ .path = "src/list.ts", .content = std.fmt.comptimePrint(request, .{"list"}) },
        .{ .path = "src/page.ts", .content = std.fmt.comptimePrint(request, .{"page"}) },
        .{
            .path = "src/purge.ts",
            .content = "// [cron] .purge\n\n// [prefetch] .purge\n\n\n\n// [handle] .purge\n",
        },
        .{ .path = "h/native.zig", .content = std.fmt.comptimePrint(submitted, .{"native"}) },
    };

    var live_route = test_phase(&files, 5, .translate, "list", 1);
    live_route.live = true;
    var page_handle = test_phase(&files, 6, .execute, "page", 8);
    page_handle.binding = .skipped;
    var charge = test_phase(&files, 0, .worker, "charge", 1);
    charge.failed = "charge_failed";
    charge.failed_span = test_failed_site(charge_content, "charge_failed");
    var refund = test_phase(&files, 1, .worker, "refund", 1);
    refund.failed = "charge_failed";
    refund.failed_span = test_failed_site(refund_content, "charge_failed");
    const annotations = [_]Annotation{
        charge,
        refund,
        // Submitted: no [route].
        test_phase(&files, 2, .prefetch, "charge_failed", 1),
        test_phase(&files, 2, .execute, "charge_failed", 5),
        test_phase(&files, 3, .prefetch, "charged", 1),
        test_phase(&files, 3, .execute, "charged", 5),
        // A request, which a worker may name too.
        test_phase(&files, 4, .translate, "create", 1),
        test_phase(&files, 4, .prefetch, "create", 4),
        test_phase(&files, 4, .execute, "create", 8),
        test_phase(&files, 4, .render, "create", 12),
        // A live request, a request with nothing to write, a cron, Zig.
        live_route,
        test_phase(&files, 5, .prefetch, "list", 4),
        test_phase(&files, 5, .execute, "list", 8),
        test_phase(&files, 5, .render, "list", 12),
        test_phase(&files, 6, .translate, "page", 1),
        test_phase(&files, 6, .prefetch, "page", 4),
        page_handle,
        test_phase(&files, 6, .render, "page", 12),
        test_phase(&files, 7, .cron, "purge", 1),
        test_phase(&files, 7, .prefetch, "purge", 3),
        test_phase(&files, 7, .execute, "purge", 7),
        test_phase(&files, 8, .prefetch, "native", 1),
        test_phase(&files, 8, .execute, "native", 5),
    };
    assert(annotations[16].binding == .skipped);

    // Two workers with one failure operation; a submitted and a request
    // operation named.
    var diagnostics: Diagnostics = .{};
    worker_targets_check(&diagnostics, &annotations, &.{
        .{
            .worker = "charge",
            .operation = "charge_failed",
            .failure = true,
            .site = test_failed_site(charge_content, "charge_failed"),
        },
        .{
            .worker = "charge",
            .operation = "charged",
            .failure = false,
            .site = test_call_site(charge_content, "charged"),
        },
        .{
            .worker = "charge",
            .operation = "create",
            .failure = false,
            .site = test_call_site(charge_content, "create"),
        },
        .{
            .worker = "refund",
            .operation = "charge_failed",
            .failure = true,
            .site = test_failed_site(refund_content, "charge_failed"),
        },
        .{
            .worker = "refund",
            .operation = "charged",
            .failure = false,
            .site = test_call_site(refund_content, "charged"),
        },
    });
    try build_diagnostic.expect_errors(&files, &diagnostics, &.{});

    // Each at where .charge names it, under .charge's annotation, with
    // the operation's name.
    const cases = [_]struct { operation: []const u8, failure: bool, kind: Kind, line: u32 }{
        .{
            .operation = "nothing",
            .failure = true,
            .kind = .worker_names_missing_action,
            .line = 2,
        },
        .{
            .operation = "nothing",
            .failure = false,
            .kind = .worker_names_missing_action,
            .line = 10,
        },
        .{ .operation = "refund", .failure = false, .kind = .worker_names_worker, .line = 11 },
        .{ .operation = "charge", .failure = true, .kind = .worker_names_worker, .line = 3 },
        .{ .operation = "purge", .failure = true, .kind = .worker_names_cron, .line = 4 },
        .{ .operation = "list", .failure = false, .kind = .worker_names_live_route, .line = 12 },
        .{
            .operation = "page",
            .failure = true,
            .kind = .worker_names_handle_without_function,
            .line = 5,
        },
        .{
            .operation = "native",
            .failure = false,
            .kind = .worker_names_zig_action,
            .line = 13,
        },
    };
    for (cases) |case| {
        const site = if (case.failure)
            test_failed_site(charge_content, case.operation)
        else
            test_call_site(charge_content, case.operation);
        diagnostics = .{};
        worker_targets_check(&diagnostics, &annotations, &.{.{
            .worker = "charge",
            .operation = case.operation,
            .failure = case.failure,
            .site = site,
        }});
        try build_diagnostic.expect_errors(&files, &diagnostics, &.{.{
            .kind = case.kind,
            .path = "src/charge.ts",
            .line = case.line,
            .column = if (case.failure) 11 else 10,
            .operation = "charge",
        }});
        try std.testing.expectEqualStrings(
            case.operation,
            diagnostics.errors_slice()[0].name.slice(),
        );
    }

    // A worker's body that names a failure operation, its own or
    // another worker's: to fail, a worker throws.
    diagnostics = .{};
    worker_targets_check(&diagnostics, &annotations, &.{
        .{
            .worker = "refund",
            .operation = "charge_failed",
            .failure = true,
            .site = test_failed_site(refund_content, "charge_failed"),
        },
        .{
            .worker = "charge",
            .operation = "charge_failed",
            .failure = false,
            .site = test_call_site(charge_content, "charge_failed"),
        },
    });
    try build_diagnostic.expect_errors(&files, &diagnostics, &.{.{
        .kind = .worker_calls_failure_action,
        .path = "src/charge.ts",
        .line = 14,
        .column = 10,
        .operation = "charge",
    }});
    try std.testing.expectEqualStrings(
        "charge_failed",
        diagnostics.errors_slice()[0].name.slice(),
    );
    // Its second place is the `// failed` that names it: the refund's,
    // the first worker that does.
    const related = diagnostics.errors_slice()[0].related.?;
    try std.testing.expectEqual(@as(u16, 1), related.file);
    try std.testing.expectEqualStrings(
        ".charge_failed",
        related.span.text(refund_content),
    );
}

// --- The project file's tables ---

test "worker tables: each worker's failure action, and what it names in value order" {
    const files = [_]File{
        .{ .path = "src/charge.ts", .content = "// [worker] .charge\n" },
        .{ .path = "src/refund.ts", .content = "// [worker] .refund\n" },
    };
    var charge = test_phase(&files, 0, .worker, "charge", 1);
    charge.timeout_ms = 30_000;
    charge.failed = "charge_failed";
    var refund = test_phase(&files, 1, .worker, "refund", 1);
    refund.timeout_ms = 60_000;
    refund.failed = "charge_failed";
    const annotations = [_]Annotation{ charge, refund };
    // Value 4 is no operation's.
    const registry = [_]OperationEntry{
        .{ .name = "root", .value = 0, .mutation = false },
        .{ .name = "charge", .value = 1, .worker = true },
        .{ .name = "charge_failed", .value = 2, .submitted = true },
        .{ .name = "charged", .value = 3, .submitted = true },
        .{ .name = "refund", .value = 5, .worker = true },
        .{ .name = "audited", .value = 6, .submitted = true },
    };
    // `audited` named before `charged`: the table is in value order. The
    // tables read no site.
    const targets = [_]WorkerTarget{
        .{ .worker = "charge", .operation = "charge_failed", .failure = true, .site = no_site },
        .{ .worker = "charge", .operation = "audited", .failure = false, .site = no_site },
        .{ .worker = "charge", .operation = "charged", .failure = false, .site = no_site },
        .{ .worker = "refund", .operation = "charge_failed", .failure = true, .site = no_site },
        .{ .worker = "refund", .operation = "charged", .failure = false, .site = no_site },
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    var text = std.ArrayList(u8).init(arena);
    try scanner.emit_worker_failures_section(text.writer(), &annotations, &registry);
    try text.appendSlice("\n");
    try scanner.emit_worker_operations_section(text.writer(), &registry, &targets);
    try std.testing.expectEqualStrings(
        \\/// Each worker's failure operation: its `// failed` directive's, the
        \\/// operation the framework submits when a run of it fails. Indexed
        \\/// by operation value. Null: not a worker.
        \\pub const worker_failures = [7]?Operation{
        \\    null, // not a worker: .root
        \\    .charge_failed, // .charge
        \\    null, // not a worker: .charge_failed
        \\    null, // not a worker: .charged
        \\    null, // unused value 4
        \\    .charge_failed, // .refund
        \\    null, // not a worker: .audited
        \\};
        \\
        \\/// The operations each worker's body names, `action.<name>(`, in
        \\/// operation value order: the ones a run of it may submit. Indexed
        \\/// by operation value. Empty: not a worker, or one that names none.
        \\pub const worker_operations = [7][]const Operation{
        \\    &.{}, // not a worker: .root
        \\    &.{ .charged, .audited }, // .charge
        \\    &.{}, // not a worker: .charge_failed
        \\    &.{}, // not a worker: .charged
        \\    &.{}, // unused value 4
        \\    &.{.charged}, // .refund
        \\    &.{}, // not a worker: .audited
        \\};
        \\
    , text.items);

    // As `zig fmt` writes it.
    const source = try arena.dupeZ(u8, text.items);
    var tree = try std.zig.Ast.parse(arena, source, .zig);
    defer tree.deinit(arena);

    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    try std.testing.expectEqualStrings(try tree.render(arena), text.items);

    // And each worker's manifest entry: its body's order.
    var entry = std.ArrayList(u8).init(arena);
    try scanner.emit_manifest_worker(entry.writer(), charge, &targets);
    try std.testing.expectEqualStrings(", \"timeout_ms\": 30000, \"failed\": " ++
        "\"charge_failed\", \"operations\": [\"audited\", \"charged\"]", entry.items);
}
