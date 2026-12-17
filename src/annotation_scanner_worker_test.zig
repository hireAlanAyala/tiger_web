//! The build's tests of workers: a worker's `// failed` directive, and
//! that it has a timeout and a failure operation; where `operation` may
//! be used (`operation_uses_check`), and the SDK's module that it is
//! imported from (`sdk_imports_check`); what a worker reads
//! (`worker_reads_check`); the operations workers name
//! (`worker_targets`) and what each may be (`worker_targets_check`);
//! and the project file's tables of them (`worker_failures`,
//! `worker_operations`) and the body limit they need
//! (`body_max_check`). In a file of their own because the scanner's
//! tests are near the 256 KiB a file may have.

const std = @import("std");
const assert = std.debug.assert;
const scanner = @import("annotation_scanner.zig");
const annotation_binding = @import("annotation_binding.zig");
const body_checks = @import("annotation_body_checks.zig");

const Phase = scanner.Phase;
const Annotation = scanner.Annotation;
const FileRecord = scanner.FileRecord;
const OperationEntry = scanner.OperationEntry;
const WorkerTarget = scanner.WorkerTarget;
const FailedError = scanner.FailedError;
const PendingFailed = scanner.PendingFailed;
const parse_failed_directive = scanner.parse_failed_directive;
const failed_directive_take = scanner.failed_directive_take;
const failed_message = scanner.failed_message;
const Function = annotation_binding.Function;
const worker_targets_check = annotation_binding.worker_targets_check;
const operation_uses_check = body_checks.operation_uses_check;
const sdk_imports_check = body_checks.sdk_imports_check;
const sdk_import_message = body_checks.sdk_import_message;
const SdkImport = body_checks.SdkImport;
const worker_reads_check = body_checks.worker_reads_check;
const worker_read_message = body_checks.worker_read_message;
const worker_targets = body_checks.worker_targets;

// --- The `// failed .operation` directive ---

test "failed directive: one operation's name, with its dot" {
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

fn test_failed_take(
    report: *std.ArrayList(u8),
    phase: Phase,
    line: []const u8,
    pending: *PendingFailed,
) !u32 {
    report.clearRetainingCapacity();
    return failed_directive_take(
        report.writer(),
        "src/charge.ts",
        8,
        phase,
        "charge",
        parse_failed_directive(line, "//").?,
        pending,
    );
}

test "failed directive: once, after a [worker], and the build says what to write" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var pending: PendingFailed = .{};
    try std.testing.expectEqual(@as(u32, 0), try test_failed_take(
        &report,
        .worker,
        "// failed .charge_failed",
        &pending,
    ));
    try std.testing.expect(pending.seen);
    try std.testing.expectEqualStrings("charge_failed", pending.operation.?);
    try std.testing.expectEqualStrings("", report.items);

    // A second, refused even when it names the same operation.
    try std.testing.expectEqual(@as(u32, 1), try test_failed_take(
        &report,
        .worker,
        "// failed .charge_failed",
        &pending,
    ));
    try std.testing.expectEqualStrings("error: src/charge.ts:8: [worker] .charge has a second " ++
        "`failed`. A worker has one\n", report.items);
    try std.testing.expectEqualStrings("charge_failed", pending.operation.?);

    // Each refusal: seen, so it is not also missing; no operation.
    for ([_]struct { line: []const u8, text: []const u8, err: FailedError }{
        .{ .line = "// failed charge_failed", .text = "charge_failed", .err = error.NoName },
        .{ .line = "// failed .a .b", .text = ".a .b", .err = error.NotOneName },
    }) |case| {
        pending = .{};
        try std.testing.expectEqual(@as(u32, 1), try test_failed_take(
            &report,
            .worker,
            case.line,
            &pending,
        ));
        try std.testing.expect(pending.seen);
        try std.testing.expect(pending.operation == null);
        var expected_buffer: [256]u8 = undefined;
        const expected = try std.fmt.bufPrint(
            &expected_buffer,
            "error: src/charge.ts:8: [worker] .charge failed `{s}` {s}\n",
            .{ case.text, failed_message(case.err) },
        );
        try std.testing.expectEqualStrings(expected, report.items);
    }

    // After another annotation.
    for ([_]Phase{ .translate, .prefetch, .execute, .render, .cron }) |phase| {
        pending = .{};
        try std.testing.expectEqual(@as(u32, 1), try test_failed_take(
            &report,
            phase,
            "// failed .charge_failed",
            &pending,
        ));
        try std.testing.expect(!pending.seen);
        try std.testing.expect(std.mem.endsWith(u8, report.items, " .charge cannot have a " ++
            "`failed`: only a [worker] can. What a request's or a cron's [handle] does when " ++
            "it fails is its own status\n"));
    }
}

/// One TypeScript file through the walk, into `arena`: its annotations,
/// what the walk reported, and how many errors.
const TestWalk = struct {
    annotations: []const Annotation,
    report: []const u8,
    errors: u32,
};

fn test_walk(arena: std.mem.Allocator, content: []const u8, path: []const u8) !TestWalk {
    var report = std.ArrayList(u8).init(arena);
    const writer = report.writer();
    var annotations = std.ArrayList(Annotation).init(arena);
    const errors = try scanner.file_scan(
        arena,
        writer.any(),
        content,
        path,
        &annotations,
    );
    return .{ .annotations = annotations.items, .report = report.items, .errors = errors };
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
    try std.testing.expectEqualStrings("", both.report);
    try std.testing.expectEqual(@as(u32, 0), both.errors);
    try std.testing.expectEqual(@as(usize, 1), both.annotations.len);
    try std.testing.expectEqualStrings("send_failed", both.annotations[0].failed.?);
    try std.testing.expectEqual(@as(?u32, 120_000), both.annotations[0].timeout_ms);

    // Missing either, or both: each said once, at the annotation; the
    // worker is registered all the same.
    const timeout_missing = "error: t.ts:1: [worker] .send has no timeout: say how long it " ++
        "may run, `// timeout 30s`\n";
    const failed_missing = "error: t.ts:1: [worker] .send does not say what runs when it " ++
        "fails: `// failed .operation`\n";
    const cases = [_]struct { content: []const u8, said: []const u8 }{
        .{
            .content = "// [worker] .send\n// failed .send_failed\nexport async function s() {}\n",
            .said = timeout_missing,
        },
        .{
            .content = "// [worker] .send\n// timeout 30s\nexport async function s() {}\n",
            .said = failed_missing,
        },
        .{
            .content = "// [worker] .send\nexport async function s() {}\n",
            .said = timeout_missing ++ failed_missing,
        },
        // A `failed` refused is said where it is, and is not missing.
        .{
            .content = "// [worker] .send\n// timeout 30s\n// failed send_failed\n" ++
                "export async function s() {}\n",
            .said = "error: t.ts:3: [worker] .send failed `send_failed` " ++
                comptime failed_message(error.NoName) ++ "\n",
        },
        .{
            .content = "// [worker] .send\n// timeout 30s\n// failed .a\n// failed .b\n" ++
                "export async function s() {}\n",
            .said = "error: t.ts:4: [worker] .send has a second `failed`. A worker has one\n",
        },
    };
    for (cases) |case| {
        const walked = try test_walk(arena, case.content, "t.ts");
        try std.testing.expectEqualStrings(case.said, walked.report);
        try std.testing.expectEqual(std.mem.count(u8, case.said, "\n"), walked.errors);
        try std.testing.expectEqual(@as(usize, 1), walked.annotations.len);
    }

    // Under any other annotation it is a comment, which it cannot have.
    const handle = try test_walk(
        arena,
        "// [handle] .a\n// failed .b\nexport function handle() {}\n",
        "t.ts",
    );
    try std.testing.expectEqualStrings("error: t.ts:2: a comment between [handle] .a (line 1) " ++
        "and its function. Under [handle] comes only its function: write the comment above " ++
        "the annotation\n", handle.report);
    try std.testing.expectEqual(@as(u32, 1), handle.errors);
}

// --- Where `operation` may be used ---

/// What `operation_uses_check` reports for one file, with the
/// annotations the walk reads in it.
fn test_operation_uses(arena: std.mem.Allocator, content: []const u8, path: []const u8) ![]u8 {
    const walked = try test_walk(arena, content, path);
    try std.testing.expectEqual(@as(u32, 0), walked.errors);
    var report = std.ArrayList(u8).init(arena);
    const file: FileRecord = .{ .path = path, .content = content };
    const errors = try operation_uses_check(file, walked.annotations, report.writer());
    try std.testing.expectEqual(std.mem.count(u8, report.items, "\n"), errors);
    return report.items;
}

const outside_worker = "`operation` is used outside the body of a [worker]: only a " ++
    "worker names the operation that records its run, and it does so itself, as " ++
    "operation.<name>(id, data). A helper cannot\n";
const not_a_call = "`operation` can only be called, as operation.<name>(id, data): it " ++
    "cannot be renamed, passed on, stored or reached through something else\n";

test "operation uses: called in a worker's body, imported, a field of something else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("", try test_operation_uses(arena,
        \\import { operation, type WorkerContext } from "tigerweb-node";
        \\
        \\// [worker] .charge
        \\// timeout 30s
        \\// failed .charge_failed
        \\export async function charge(ctx: WorkerContext) {
        \\  // operation.refunded(ctx.id, {}) once refunds exist
        \\  const note = "operation.refunded(ctx.id)";
        \\  if (ctx.data.kind === ctx.operation) return;
        \\  operation.charged (ctx.id, { amount: 5 });
        \\}
        \\
        \\// [handle] .create
        \\export function handle(ctx, db) {
        \\  return ctx.operation === "create" ? "ok" : "invalid";
        \\}
    , "src/charge.ts"));

    // A Zig file is not read: workers are written in TypeScript.
    try std.testing.expectEqualStrings("", try test_operation_uses(
        arena,
        "const operation = 1;\n",
        "src/charge.zig",
    ));
}

test "operation uses: outside a worker's body, renamed, passed on, indexed, in a template" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "error: src/a.ts:6: " ++ outside_worker ++
            "error: src/a.ts:11: " ++ outside_worker ++
            // A parameter of that name, and the name read: the name is
            // taken in these files.
            "error: src/a.ts:14: " ++ outside_worker ++
            "error: src/a.ts:14: " ++ outside_worker,
        try test_operation_uses(arena,
            \\import { operation } from "tigerweb-node";
            \\
            \\// [handle] .create
            \\export function handle(ctx, db) {
            \\  db.execute("INSERT INTO t (id) VALUES (?1)", ctx.id);
            \\  operation.charged(ctx.id, {});
            \\  return "ok";
            \\}
            \\
            \\function submit(id) {
            \\  operation.charged(id, {});
            \\}
            \\
            \\const operation_later = (operation) => operation;
        , "src/a.ts"),
    );

    try std.testing.expectEqualStrings(
        "error: src/b.ts:1: " ++ not_a_call ++
            "error: src/b.ts:6: `operation` is indexed, and the name is written out: " ++
            "operation.<name>(id, data)\n" ++
            "error: src/b.ts:7: " ++ not_a_call ++
            "error: src/b.ts:8: `operation` is called inside a template literal, where the " ++
            "build does not read it: make the call a statement of its own\n",
        try test_operation_uses(arena,
            \\import { operation as submit } from "tigerweb-node";
            \\// [worker] .charge
            \\// timeout 30s
            \\// failed .charge_failed
            \\export async function charge(ctx) {
            \\  operation["charged"](ctx.id, {});
            \\  const named = operation;
            \\  await log(`sent ${operation.charged(ctx.id, {})}`);
            \\}
        , "src/b.ts"),
    );
}

test "operation uses: another module's name, renamed or not, is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    const imported = "`operation` is imported from another module: in these files the " ++
        "name is the SDK's\n";
    try std.testing.expectEqualStrings(
        "error: src/c.ts:1: " ++ imported ++ "error: src/c.ts:2: " ++ imported,
        try test_operation_uses(arena,
            \\import { operation } from "./operations.ts";
            \\import { submit as operation } from "./operations.ts";
        , "src/c.ts"),
    );
}

// --- The SDK's one door ---

/// What `sdk_imports_check` reports for one TypeScript file.
fn test_sdk_imports(arena: std.mem.Allocator, content: []const u8) ![]u8 {
    var report = std.ArrayList(u8).init(arena);
    const file: FileRecord = .{ .path = "src/a.ts", .content = content };
    const errors = try sdk_imports_check(file, report.writer());
    try std.testing.expectEqual(std.mem.count(u8, report.items, "\n"), errors);
    return report.items;
}

/// The line `sdk_imports_check` reports for `module` at `line`.
fn test_sdk_refused(
    arena: std.mem.Allocator,
    line: u32,
    module: []const u8,
    shape: SdkImport,
) ![]u8 {
    return std.fmt.allocPrint(arena, "error: src/a.ts:{d}: \"{s}\" {s}: the SDK is " ++
        "imported by name, as import {{ worker }} from \"tigerweb-node\", so that the " ++
        "build reads every use of `worker` and `operation`\n", .{
        line,
        module,
        sdk_import_message(shape),
    });
}

test "sdk imports: a static named import is the one door" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    // The first import after a comment that ends in a full stop: the
    // examples' handlers open that way.
    try std.testing.expectEqualStrings("", try test_sdk_imports(arena,
        \\// The order is placed: it is charged.
        \\
        \\import type { HandleContext, WriteDb } from "tigerweb-node";
        \\import {
        \\  // The SDK's two primitives.
        \\  worker, operation,
        \\  type WorkerContext,
        \\} from 'tigerweb-node';
        \\import { esc } from "./esc.ts";
        \\// import * as tw from "tigerweb-node", said in a comment.
        \\const note = "tigerweb-node-extra";
        \\export function handle(ctx: HandleContext, db: WriteDb) {
        \\  return ctx.body.from === note ? "ok" : "invalid";
        \\}
    ));
    // A native file imports no SDK: it is given the project's `worker`.
    const file: FileRecord = .{ .path = "src/a.zig", .content = "const s = \"tigerweb-node\";" };
    var report = std.ArrayList(u8).init(arena);
    try std.testing.expectEqual(@as(u32, 0), try sdk_imports_check(file, report.writer()));
}

test "sdk imports: every other door is refused, each with its own message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    const sdk = "tigerweb-node";
    const cases = [_]struct { content: []const u8, module: []const u8, shape: SdkImport }{
        .{
            .content = "import * as tw from \"tigerweb-node\";",
            .module = sdk,
            .shape = .namespace,
        },
        .{
            .content = "import type * as tw from \"tigerweb-node\";",
            .module = sdk,
            .shape = .namespace,
        },
        .{ .content = "import tw from \"tigerweb-node\";", .module = sdk, .shape = .default },
        .{
            .content = "import tw, { worker } from \"tigerweb-node\";",
            .module = sdk,
            .shape = .default,
        },
        .{
            .content = "const tw = require(\"tigerweb-node\");",
            .module = sdk,
            .shape = .require,
        },
        .{
            .content = "import tw = require( /* the SDK */ 'tigerweb-node');",
            .module = sdk,
            .shape = .require,
        },
        .{
            .content = "const tw = await import(\"tigerweb-node\");",
            .module = sdk,
            .shape = .dynamic,
        },
        .{
            .content = "export { worker } from \"tigerweb-node\";",
            .module = sdk,
            .shape = .reexport,
        },
        .{
            .content = "import { esc } from \"./esc.ts\";\nexport * from \"tigerweb-node\";",
            .module = sdk,
            .shape = .reexport,
        },
        .{
            .content = "import { worker } from \"tigerweb-node/src/worker.ts\";",
            .module = "tigerweb-node/src/worker.ts",
            .shape = .subpath,
        },
        .{
            .content = "const name = \"tigerweb-node\";",
            .module = sdk,
            .shape = .other,
        },
        .{ .content = "import \"tigerweb-node\";", .module = sdk, .shape = .other },
    };
    for (cases) |case| {
        const line: u32 = @intCast(1 + std.mem.count(u8, case.content, "\n"));
        try std.testing.expectEqualStrings(
            try test_sdk_refused(arena, line, case.module, case.shape),
            try test_sdk_imports(arena, case.content),
        );
    }
}

test "sdk imports: an operation reached through a namespace is refused at its import" {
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
    try std.testing.expectEqualStrings("", try test_operation_uses(arena, content, "src/a.ts"));
    try std.testing.expectEqualStrings(
        try test_sdk_refused(arena, 1, "tigerweb-node", .namespace),
        try test_sdk_imports(arena, content),
    );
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

fn test_phase(phase: Phase, operation: []const u8, file: []const u8, line: u32) Annotation {
    return .{
        .phase = phase,
        .operation = operation,
        .file = file,
        .line = line,
        .binding = if (phase == .cron) .none else .{ .function = test_function },
    };
}

fn test_reads(body: []const u8, report: *std.ArrayList(u8)) !u32 {
    return test_reads_of("export async function charge(ctx, db)", body, report);
}

fn test_reads_of(header: []const u8, body: []const u8, report: *std.ArrayList(u8)) !u32 {
    report.clearRetainingCapacity();
    const worker = test_phase(.worker, "charge", "src/charge.ts", 3);
    const errors = try worker_reads_check(report.writer(), worker, header, body, "//");
    try std.testing.expectEqual(std.mem.count(u8, report.items, "\n"), errors);
    return errors;
}

test "worker reads: each a SELECT written out as one string literal" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    try std.testing.expectEqual(@as(u32, 0), try test_reads(
        \\{
        \\  const order = await db.query("SELECT id, total FROM orders WHERE id = ?1", ctx.id);
        \\  const items = await db.queryAll('SELECT id FROM items WHERE order_id = ?1', ctx.id);
        \\  const note = await db.query( /* the note */ "select note FROM notes" );
        \\  // db.query(sql), said in a comment
        \\  const other = mydb.query(sql);
        \\  return { order, items, note, other };
        \\}
    , &report));
    try std.testing.expectEqualStrings("", report.items);

    const not_literal = "error: src/charge.ts:3: [worker] .charge " ++
        comptime worker_read_message(error.SqlNotLiteral) ++ "\n";
    for ([_][]const u8{
        "{ await db.query(sql, ctx.id); }",
        "{ await db.query(\"SELECT \" + table); }",
        "{ await db.queryAll(sql_for(ctx.data.kind)); }",
        "{ await db.query(`SELECT id FROM t WHERE id = ${ctx.id}`); }",
        "{ await db.query(); }",
        "{ await db.query(\"SELECT 1\n); }",
        "{ await db.query('SELECT 1\" , 1); }",
    }) |body| {
        try std.testing.expectEqual(@as(u32, 1), try test_reads(body, &report));
        try std.testing.expectEqualStrings(not_literal, report.items);
    }

    const not_select = "error: src/charge.ts:3: [worker] .charge " ++
        comptime worker_read_message(error.SqlNotSelect) ++ "\n";
    for ([_][]const u8{
        "{ await db.query(\"UPDATE orders SET paid = 1 WHERE id = ?1\", ctx.id); }",
        "{ await db.queryAll('DELETE FROM orders'); }",
        "{ await db.query(\"\"); }",
    }) |body| {
        try std.testing.expectEqual(@as(u32, 1), try test_reads(body, &report));
        try std.testing.expectEqualStrings(not_select, report.items);
    }

    // One error for each read.
    try std.testing.expectEqual(@as(u32, 2), try test_reads(
        "{ await db.query(a); await db.query(\"SELECT 1\"); await db.query(\"INSERT 1\"); }",
        &report,
    ));

    // A read in a template's `${...}` is code, and read.
    try std.testing.expectEqual(@as(u32, 1), try test_reads(
        "{ log(`deleted ${await db.query(\"DELETE FROM orders\")}`); }",
        &report,
    ));
    try std.testing.expectEqualStrings(not_select, report.items);
}

test "worker reads: through a second parameter named db" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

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
        try std.testing.expectEqual(@as(u32, 0), try test_reads_of(header, body, &report));
    }

    const not_named = "error: src/charge.ts:3: [worker] .charge " ++
        comptime worker_read_message(error.DbNotNamed) ++ "\n";
    for ([_][]const u8{
        "export async function charge(ctx, reader)",
        "export async function charge(ctx, { query })",
        "export async function charge(ctx, ...rest)",
        "export async function charge(ctx: WorkerContext<{ a: number }>, database: ReadDb)",
        "export const charge = async (ctx, dbx) =>",
    }) |header| {
        try std.testing.expectEqual(@as(u32, 1), try test_reads_of(header, "{}", &report));
        try std.testing.expectEqualStrings(not_named, report.items);
    }
}

test "worker reads: db is only called, so every read is one the build sees" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    // A member is a field of something else.
    try std.testing.expectEqual(@as(u32, 0), try test_reads(
        "{ const a = ctx.data.db; const b = ctx\n  .db; const c = ctx?.db; }",
        &report,
    ));

    const db_not_a_call = "error: src/charge.ts:3: [worker] .charge " ++
        comptime worker_read_message(error.DbNotACall) ++ "\n";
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
        try std.testing.expectEqual(@as(u32, 1), try test_reads(body, &report));
        try std.testing.expectEqualStrings(db_not_a_call, report.items);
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
        \\  operation.charged(ctx.id, {});
        \\  if (ctx.data.retry) operation.charged(ctx.id, {});
        \\  // operation.refunded(ctx.id, {})
        \\  operation.charge_failed(ctx.id, {});
        \\  operation.audited (ctx.id, {});
        \\}
        \\
        \\// [worker] .refund
        \\// timeout 1m
        \\// failed .charge_failed
        \\export async function refund(ctx) {
        \\  operation.charged(ctx.id, {});
        \\}
    ;
    const walked = try test_walk(arena, content, "src/w.ts");
    try std.testing.expectEqual(@as(u32, 0), walked.errors);
    const files = [_]FileRecord{.{ .path = "src/w.ts", .content = content }};
    const targets = try worker_targets(arena, walked.annotations, &files);

    const expected = [_]WorkerTarget{
        .{ .worker = "charge", .operation = "charge_failed", .failure = true },
        .{ .worker = "charge", .operation = "charged", .failure = false },
        // Named in the body as well: refused (`worker_targets_check`).
        .{ .worker = "charge", .operation = "charge_failed", .failure = false },
        .{ .worker = "charge", .operation = "audited", .failure = false },
        .{ .worker = "refund", .operation = "charge_failed", .failure = true },
        .{ .worker = "refund", .operation = "charged", .failure = false },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.worker, got.worker);
        try std.testing.expectEqualStrings(want.operation, got.operation);
        try std.testing.expectEqual(want.failure, got.failure);
    }
}

fn test_targets_check(
    annotations: []const Annotation,
    targets: []const WorkerTarget,
    report: *std.ArrayList(u8),
) !u32 {
    report.clearRetainingCapacity();
    const errors = try worker_targets_check(report.writer(), annotations, targets);
    try std.testing.expectEqual(std.mem.count(u8, report.items, "\n"), errors);
    return errors;
}

test "worker_targets_check: what a worker may name, and why each other is refused" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    var live_route = test_phase(.translate, "list", "src/list.ts", 1);
    live_route.live = true;
    const annotations = [_]Annotation{
        test_phase(.worker, "charge", "src/charge.ts", 1),
        test_phase(.worker, "refund", "src/refund.ts", 1),
        // Submitted: no [route].
        test_phase(.prefetch, "charge_failed", "src/failed.ts", 1),
        test_phase(.execute, "charge_failed", "src/failed.ts", 5),
        test_phase(.prefetch, "charged", "src/charged.ts", 1),
        test_phase(.execute, "charged", "src/charged.ts", 5),
        // A request, which a worker may name too.
        test_phase(.translate, "create", "src/create.ts", 1),
        test_phase(.prefetch, "create", "src/create.ts", 4),
        test_phase(.execute, "create", "src/create.ts", 8),
        test_phase(.render, "create", "src/create.ts", 12),
        // A live request, a request with nothing to write, a cron, Zig.
        live_route,
        test_phase(.prefetch, "list", "src/list.ts", 4),
        test_phase(.execute, "list", "src/list.ts", 8),
        test_phase(.render, "list", "src/list.ts", 12),
        test_phase(.translate, "page", "src/page.ts", 1),
        test_phase(.prefetch, "page", "src/page.ts", 4),
        .{
            .phase = .execute,
            .operation = "page",
            .file = "src/page.ts",
            .line = 8,
            .binding = .skipped,
        },
        test_phase(.render, "page", "src/page.ts", 12),
        test_phase(.cron, "purge", "src/purge.ts", 1),
        test_phase(.prefetch, "purge", "src/purge.ts", 3),
        test_phase(.execute, "purge", "src/purge.ts", 7),
        test_phase(.prefetch, "native", "h/native.zig", 1),
        test_phase(.execute, "native", "h/native.zig", 5),
    };
    assert(annotations[16].binding == .skipped);

    // Two workers with one failure operation; a submitted and a request
    // operation named.
    try std.testing.expectEqual(@as(u32, 0), try test_targets_check(&annotations, &.{
        .{ .worker = "charge", .operation = "charge_failed", .failure = true },
        .{ .worker = "charge", .operation = "charged", .failure = false },
        .{ .worker = "charge", .operation = "create", .failure = false },
        .{ .worker = "refund", .operation = "charge_failed", .failure = true },
        .{ .worker = "refund", .operation = "charged", .failure = false },
    }, &report));

    const failed = "error: src/charge.ts:1: [worker] .charge says `// failed .";
    const calls = "error: src/charge.ts:1: [worker] .charge calls operation.";
    const prefetch_and_handle = "a worker names an operation that has a [prefetch] and a " ++
        "[handle]\n";
    const cases = [_]struct { target: WorkerTarget, said: []const u8 }{
        .{
            .target = .{ .worker = "charge", .operation = "nothing", .failure = true },
            .said = failed ++ "nothing`, and no operation .nothing exists\n",
        },
        .{
            .target = .{ .worker = "charge", .operation = "nothing", .failure = false },
            .said = calls ++ "nothing, and no operation .nothing exists\n",
        },
        .{
            .target = .{ .worker = "charge", .operation = "refund", .failure = false },
            .said = calls ++ "refund, and .refund is a worker: " ++ prefetch_and_handle,
        },
        .{
            .target = .{ .worker = "charge", .operation = "charge", .failure = true },
            .said = failed ++ "charge`, and .charge is a worker: " ++ prefetch_and_handle,
        },
        .{
            .target = .{ .worker = "charge", .operation = "purge", .failure = true },
            .said = failed ++ "purge`, and .purge is a cron: " ++ prefetch_and_handle,
        },
        .{
            .target = .{ .worker = "charge", .operation = "list", .failure = false },
            .said = calls ++ "list, and [route] .list is live: an operation a worker names " ++
                "writes, and a page sent again would run it again\n",
        },
        .{
            .target = .{ .worker = "charge", .operation = "page", .failure = true },
            .said = failed ++ "page`, and [handle] .page has no function under it: an " ++
                "operation a worker names has a [handle] with a function\n",
        },
        .{
            .target = .{ .worker = "charge", .operation = "native", .failure = false },
            .said = calls ++ "native, and .native is written in Zig: an operation a worker " ++
                "names is written in TypeScript, as workers are, for now\n",
        },
    };
    for (cases) |case| {
        try std.testing.expectEqual(@as(u32, 1), try test_targets_check(
            &annotations,
            &.{case.target},
            &report,
        ));
        try std.testing.expectEqualStrings(case.said, report.items);
    }

    // A worker's body that names a failure operation, its own or
    // another worker's: to fail, a worker throws.
    try std.testing.expectEqual(@as(u32, 1), try test_targets_check(&annotations, &.{
        .{ .worker = "refund", .operation = "charge_failed", .failure = true },
        .{ .worker = "charge", .operation = "charge_failed", .failure = false },
    }, &report));
    try std.testing.expectEqualStrings(calls ++ "charge_failed, and .charge_failed is what " ++
        "runs when [worker] .refund fails. To fail, throw: the framework submits " ++
        ".charge_failed\n", report.items);
}

// --- The project file's tables ---

test "worker tables: each worker's failure operation, and what it names in value order" {
    var charge = test_phase(.worker, "charge", "src/charge.ts", 1);
    charge.timeout_ms = 30_000;
    charge.failed = "charge_failed";
    var refund = test_phase(.worker, "refund", "src/refund.ts", 1);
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
    // `audited` named before `charged`: the table is in value order.
    const targets = [_]WorkerTarget{
        .{ .worker = "charge", .operation = "charge_failed", .failure = true },
        .{ .worker = "charge", .operation = "audited", .failure = false },
        .{ .worker = "charge", .operation = "charged", .failure = false },
        .{ .worker = "refund", .operation = "charge_failed", .failure = true },
        .{ .worker = "refund", .operation = "charged", .failure = false },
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
        \\/// The operations each worker's body names, `operation.<name>(`, in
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

test "worker body limit: a project with a worker holds its failure operation's body" {
    var report = std.ArrayList(u8).init(std.testing.allocator);
    defer report.deinit();

    const charge = test_phase(.worker, "charge", "src/charge.ts", 3);
    const handle = test_phase(.execute, "create", "src/create.ts", 1);

    // No worker: any limit in the range, or none.
    for ([_]?u32{ null, 1_024 }) |body_max| {
        const errors = try scanner.body_max_check(report.writer(), &.{handle}, body_max);
        try std.testing.expectEqual(@as(u32, 0), errors);
    }
    for ([_]?u32{ 4_208, 8_192 }) |body_max| {
        const errors = try scanner.body_max_check(report.writer(), &.{ handle, charge }, body_max);
        try std.testing.expectEqual(@as(u32, 0), errors);
    }
    try std.testing.expectEqualStrings("", report.items);

    const said = "error: .tigerweb: body_max ({d}) is less than 4208, the most a worker's " ++
        "failure operation is given (the data it was dispatched with, its name and how it " ++
        "ended), and src/charge.ts:3 has [worker] .charge: set `body_max = 8192` in .tigerweb";
    var expected: [512]u8 = undefined;
    for ([_]?u32{ null, 4_207 }) |body_max| {
        report.clearRetainingCapacity();
        const errors = try scanner.body_max_check(report.writer(), &.{ handle, charge }, body_max);
        try std.testing.expectEqual(@as(u32, 1), errors);
        const line = if (body_max) |limit|
            try std.fmt.bufPrint(&expected, said ++ "\n", .{limit})
        else
            try std.fmt.bufPrint(&expected, said ++ ", which sets none (the default is " ++
                "4096)\n", .{4_096});
        try std.testing.expectEqualStrings(line, report.items);
    }
}
