//! Project tests: a CALL as text, end to end (`call_text.zig`).
//!
//! A recorded CALL is written as JSON (`failures --export=<file>.json`),
//! with its answer, read and edited as a developer would, and run
//! (`replay <file>.json`): the server binary encodes it with the
//! builders it sends CALLs with, and the SDK's replay process answers it
//! through the dispatch the live sidecar uses. Run unchanged, the answer
//! is the recorded one, and replay says so (`same`, exit 0); with its
//! body edited, its status changes; with a row edited, its page; told to
//! throw, the error and its stack are shown: each `different` from the
//! answer the text carries (exit 1). Every CALL a session
//! recorded is written as text, which `export_text` checks encodes back
//! to its bytes. What is not a CALL is refused, naming the field.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const project_tests = @import("project_tests.zig");
const failure_record = @import("framework/failure_record.zig");
const http = @import("framework/http.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;
const replay_expect = project_tests.replay_expect;

/// A handler whose status is decided by its body: `passed` for a score
/// of 50 or more, `low` under it; told `throw`, its handle throws. It
/// writes a row, so that a decoded answer shows a write, and keeps it
/// (`keep: true`): either status is a refusal. Run by
/// `project_tests_replay_folder.zig` too.
pub const grade_item_source =
    \\import type {
    \\  RouteRequest, RouteResult, HandleContext, WriteDb, RenderContext, Page,
    \\} from "tigerweb-node";
    \\
    \\// [route] .grade_item
    \\// match POST /grade
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const score = Number(parsed.score || 0);
    \\  return { id: "0".repeat(32), data: { score, mode: String(parsed.mode || "") } };
    \\}
    \\
    \\// [prefetch] .grade_item
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .grade_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  if (ctx.data.mode === "throw") throw new Error("grade_item: told to throw");
    \\  const id = "f".repeat(32);
    \\  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", id, "graded")
    \\    .expectRows("any");
    \\  if (ctx.data.score >= 50) return { status: "passed", keep: true };
    \\  return { status: "low", keep: true };
    \\}
    \\
    \\// [render] .grade_item
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  switch (ctx.status) {
    \\    case "passed":
    \\    case "low":
    \\      page.html(`<p>grade=${ctx.status}</p>`); return;
    \\  }
    \\  page.html("");
    \\}
    \\
;

const item_id = "0123456789abcdef0123456789abcdef";

test "scaffolded project: a recorded CALL is written as text, edited and run" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/grade_item.ts", .data = grade_item_source });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // A CALL of each kind: one trip with a write, one trip with rows,
    // two trips (a route_prefetch, then a handle_render), a dispatch and
    // the operation its worker named, submitted (a submitted_prefetch,
    // then a handle_render with no request and no visitor).
    const graded = try dev.request(.POST, "/grade", "{\"score\":80}");
    try graded.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, graded.body, "<p>grade=passed</p>") != null);
    const created = try dev.request(.POST, "/", "{\"id\":\"" ++ item_id ++ "\",\"name\":\"kept\"}");
    try created.expect_ok();
    const listed = try dev.request(.GET, "/", null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "<li>kept</li>") != null);
    const found = try dev.request(.GET, "/find?q=kep", null);
    try found.expect_ok();
    const stamped = try dev.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    const item_stamped = try project_tests.registry_value(shell, project, "item_stamped");
    try submitted_wait(shell, project, item_stamped);
    dev.stop();
    const stamped_record = try project_tests.record_newest(
        shell,
        project,
        item_stamped,
        .submitted,
        true,
    );

    const grade_item = try project_tests.registry_value(shell, project, "grade_item");
    const list_items = try project_tests.registry_value(shell, project, "list_items");
    const grade = try project_tests.record_newest(shell, project, grade_item, .request, true);
    const list = try project_tests.record_newest(shell, project, list_items, .request, true);

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const arena = shell.arena.allocator();
    const grade_hex = try shell.fmt("{x:0>32}", .{grade.reference});
    try shell.exec("{cli} failures --export=grade.json tiger_web.db {reference}", .{
        .cli = cli_exe,
        .reference = grade_hex,
    });
    const grade_text = try dir.readFileAlloc(arena, "grade.json", 1 << 20);
    for ([_][]const u8{
        "\"kind\": \"handle_render\"",
        "\"operation\": \"grade_item\"",
        "\"method\": \"POST\"",
        "\"path\": \"/grade\"",
        "\"body\": {\"score\":80}",
        "\"rows\": []",
    }) |expected| try text_expect(grade_text, expected);

    // Unchanged, the handlers answer as recorded: each part of the
    // recorded answer, decoded, is the answer now.
    {
        const shown = try shell.exec_stdout("{cli} failures tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = grade_hex,
        });
        const replay = try shell.exec_raw("{cli} replay grade.json", .{ .cli = cli_exe });
        var answer_lines: u32 = 0;
        var lines = std.mem.splitScalar(u8, shown, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "answer ")) continue;
            // The record's own lines about the answer: its size.
            if (std.mem.startsWith(u8, line, "answer frame")) continue;
            if (std.mem.startsWith(u8, line, "answer  ")) continue;
            if (std.mem.indexOf(u8, replay.stdout, line) == null) {
                std.debug.print("recorded \"{s}\" not in the replay of the text:\n{s}\n", .{
                    line,
                    replay.stdout,
                });
                return error.TestUnexpectedResult;
            }
            answer_lines += 1;
        }
        try std.testing.expect(answer_lines >= 4);
        try replay_expect(replay, 0, &.{
            "replay grade.json\n",
            "handlers          ",
            " now (the same)\n",
            "call function     handle_render",
            "answer status     \"passed\"",
            "answer write 1    \"INSERT OR IGNORE INTO items",
            "<p>grade=passed</p>",
            "same: the answer is the text's, byte for byte (",
        }, &.{});
    }
    // The body edited: another status, which differs from the answer the
    // text carries.
    {
        const edited = try replace_one(arena, grade_text, "{\"score\":80}", "{\"score\":10}");
        try dir.writeFile(.{ .sub_path = "grade_low.json", .data = edited });
        const replay = try shell.exec_raw("{cli} replay grade_low.json", .{ .cli = cli_exe });
        try replay_expect(replay, 1, &.{
            "answer status     \"low\"",
            "<p>grade=low</p>",
            "different: the answer is not the text's.\n",
            "  status\n    recorded      \"passed\"\n    now           \"low\"\n",
            "The handlers are the ones that gave the text's answer: its CALL was edited since",
        }, &.{});
    }
    // Told to throw: exit 1, the error and its stack in the handler's
    // source.
    {
        const edited = try replace_one(
            arena,
            grade_text,
            "{\"score\":80}",
            "{\"score\":80,\"mode\":\"throw\"}",
        );
        try dir.writeFile(.{ .sub_path = "grade_throw.json", .data = edited });
        const replay = try shell.exec_raw("{cli} replay grade_throw.json", .{ .cli = cli_exe });
        try replay_expect(replay, 1, &.{
            "answer flag       failure",
            "grade_item: told to throw\n    at handle (",
            "src/grade_item.ts:",
            "different: the answer is not the text's.\n",
        }, &.{});
    }
    // A row edited: another page.
    {
        try shell.exec("{cli} failures --export=list.json tiger_web.db {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{list.reference}),
        });
        const list_text = try dir.readFileAlloc(arena, "list.json", 1 << 20);
        try text_expect(list_text, "\"key\": \"items\"");
        try text_expect(list_text, "\"columns\": [\"id\", \"name\"]");
        const replay_same = try shell.exec_raw("{cli} replay list.json", .{ .cli = cli_exe });
        try replay_expect(replay_same, 0, &.{ "<li>kept</li>", "same: the answer is" }, &.{});
        const edited = try replace_one(arena, list_text, "\"kept\"]", "\"edited by hand\"]");
        try dir.writeFile(.{ .sub_path = "list_edited.json", .data = edited });
        const replay = try shell.exec_raw("{cli} replay list_edited.json", .{ .cli = cli_exe });
        try replay_expect(replay, 1, &.{
            "<li>edited by hand</li>",
            "different: the answer is not the text's.\n",
            "page differs from line 1",
        }, &.{});
    }

    try submitted_expect(shell, dir, stamped_record.reference);
    try refusals_expect(shell, dir, grade_text, grade_hex);
    try session_export_all(shell, project);
}

/// The first trip of the operation the worker named, as text: no
/// request, no visitor; run again, its recorded answer. With a visitor
/// it is refused: one operation has two roles, told apart by the
/// visitor, and a submitted_prefetch is the one with none.
fn submitted_expect(shell: *Shell, dir: std.fs.Dir, reference: u128) !void {
    const arena = shell.arena.allocator();
    try shell.exec("{cli} failures --export=stamped.json --call=1 tiger_web.db {reference}", .{
        .cli = cli_exe,
        .reference = try shell.fmt("{x:0>32}", .{reference}),
    });
    const text = try dir.readFileAlloc(arena, "stamped.json", 1 << 20);
    for ([_][]const u8{
        "\"kind\": \"submitted_prefetch\"",
        "\"operation\": \"item_stamped\"",
        "\"id\": \"" ++ item_id ++ "\"",
        "\"visitor\": null",
        "\"user\": null",
    }) |expected| try text_expect(text, expected);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"route\"") == null);

    const replay = try shell.exec_raw("{cli} replay stamped.json", .{ .cli = cli_exe });
    try replay_expect(replay, 0, &.{
        "call function     submitted_prefetch",
        "same: the answer is the text's",
    }, &.{});

    const visitor = "\"visitor\": \"" ++ item_id ++ "\"";
    const edited = try replace_one(arena, text, "\"visitor\": null", visitor);
    try dir.writeFile(.{ .sub_path = "stamped_visitor.json", .data = edited });
    const refused = try shell.exec_raw("{cli} replay stamped_visitor.json", .{ .cli = cli_exe });
    try replay_expect(refused, 2, &.{
        "context.visitor: a submitted_prefetch is of an action the server submits",
    }, &.{"--- the handlers' output ---"});
}

/// Each refusal: exit 2, the field and the reason said, nothing run.
fn refusals_expect(
    shell: *Shell,
    dir: std.fs.Dir,
    grade_text: []const u8,
    grade_hex: []const u8,
) !void {
    const arena = shell.arena.allocator();
    // Past the highest limit a project can set (`http.body_max_ceiling`),
    // so past this one's, whatever its `.tigerweb` says (a project with a
    // worker is sized for `protocol.worker_failure_body_max`).
    const body_long = try std.mem.concat(arena, u8, &.{
        "\"body_text\": \"",
        "x" ** (http.body_max_ceiling + 1),
        "\"",
    });
    comptime assert(http.body_max_ceiling + 1 == 65_536); // The 65536 the case expects.
    // The request's visitor, 32 hex digits: written null, the operation
    // would be a submitted one's, and no worker names it.
    const visitor_start = std.mem.indexOf(u8, grade_text, "\"visitor\": \"").?;
    const visitor_field = grade_text[visitor_start..][0 .. "\"visitor\": \"".len + 32 + 1];
    assert(visitor_field[visitor_field.len - 1] == '"');
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{
            "\"operation\": \"grade_item\"",
            "\"operation\": \"grade_items\"",
            "operation: \"grade_items\": no action of this build has that name",
        },
        .{
            "\"operation\": \"grade_item\"",
            "\"operation\": \"stamp_item\"",
            "operation: .stamp_item is a worker: its function runs in a worker process",
        },
        .{
            visitor_field,
            "\"visitor\": null",
            "context.visitor: .grade_item is a request's action, and a request has a visitor",
        },
        .{ "\"kind\": \"handle_render\"", "\"kind\": \"handle\"", "kind: \"handle\": one of" },
        .{ "\"request_id\"", "\"extra\": 1, \"request_id\"", "extra: not a field of this CALL" },
        .{ "\"body\": {\"score\":80}", body_long, "body: 65536 bytes; the most is" },
        .{ "\"seed\": \"", "\"seed\": \"0", "context.seed: 64 hex digits" },
        .{ "\"method\": \"POST\"", "\"method\": \"post\"", "route.method: \"post\"" },
        .{ "\"tiger_web_call\": 3,", "\"tiger_web_call\": 3", "not JSON, at line 3" },
        .{
            "\"dispatch\": null",
            "\"dispatch\": {\"page\": \"" ++ "0" ** 32 ++ "\", \"order\": 1}",
            "context.dispatch.page: zeros",
        },
    };
    for (cases, 0..) |case, index| {
        const edited = try replace_one(arena, grade_text, case[0], case[1]);
        const name = try shell.fmt("refused_{d}.json", .{index});
        try dir.writeFile(.{ .sub_path = name, .data = edited });
        const replay = try shell.exec_raw("{cli} replay {name}", .{ .cli = cli_exe, .name = name });
        try replay_expect(replay, 2, &.{case[2]}, &.{"--- the handlers' output ---"});
    }
    // A text is one CALL: no reference, no --call.
    const called = try shell.exec_raw("{cli} replay --call=1 grade.json", .{ .cli = cli_exe });
    try replay_expect(called, 2, &.{"a CALL as text is one CALL"}, &.{});
    // An export does not write over a file.
    const again = try shell.exec_raw("{cli} failures --export=grade.json tiger_web.db {ref}", .{
        .cli = cli_exe,
        .ref = grade_hex,
    });
    try std.testing.expectEqual(@as(u8, 1), again.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, again.stderr, "a file is there already") != null);
}

/// Every CALL the session recorded, written as text: each export checks
/// that its text encodes back to the CALL's bytes, and would stop there.
/// At least one of each kind of CALL.
fn session_export_all(shell: *Shell, project: []const u8) !void {
    const path = try shell.fmt("{s}/tiger_web.db.failures", .{project});
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = failure_record.file_header_read(source).?.slot_count;
    var kinds = std.StringHashMap(u32).init(shell.arena.allocator());
    var exported: u32 = 0;
    var header: failure_record.SlotHeader = undefined;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        if (header.slot_kind == @intFromEnum(failure_record.SlotKind.worker_run)) continue;
        if (header.call_len == 0) continue;
        const name = try shell.fmt("session_{d}.json", .{index});
        const result = try shell.exec_raw("{cli} failures --export={name} --call={call} " ++
            "tiger_web.db {reference}", .{
            .cli = cli_exe,
            .name = name,
            .call = try shell.fmt("{d}", .{header.call_number}),
            .reference = try shell.fmt("{x:0>32}", .{header.reference}),
        });
        if (result.term != .Exited or result.term.Exited != 0) {
            std.debug.print("export of {x:0>32} CALL {d}: {}\n{s}\n", .{
                header.reference,
                header.call_number,
                result.term,
                result.stderr,
            });
            return error.TestUnexpectedResult;
        }
        const text_path = try shell.fmt("{s}/{s}", .{ project, name });
        const text = try std.fs.cwd().readFileAlloc(shell.arena.allocator(), text_path, 1 << 22);
        const kind_start = std.mem.indexOf(u8, text, "\"kind\": \"").? + "\"kind\": \"".len;
        const kind_end = std.mem.indexOfScalarPos(u8, text, kind_start, '"').?;
        const entry = try kinds.getOrPutValue(text[kind_start..kind_end], 0);
        entry.value_ptr.* += 1;
        exported += 1;
    }
    try std.testing.expect(exported >= 6);
    for ([_][]const u8{ "route_prefetch", "handle_render", "submitted_prefetch" }) |kind| {
        try std.testing.expect((kinds.get(kind) orelse 0) > 0);
    }
}

/// Until `operation`, submitted for a worker's run, is recorded answered.
fn submitted_wait(shell: *Shell, project: []const u8, operation: u16) !void {
    for (0..1200) |_| {
        if (project_tests.record_newest(shell, project, operation, .submitted, true)) |_| {
            return;
        } else |_| {}
        std.time.sleep(100 * std.time.ns_per_ms);
    }
    return error.SubmittedNeverRecorded;
}

pub fn replace_one(
    arena: std.mem.Allocator,
    text: []const u8,
    before: []const u8,
    after: []const u8,
) ![]const u8 {
    assert(std.mem.count(u8, text, before) == 1);
    return std.mem.replaceOwned(u8, arena, text, before, after);
}

pub fn text_expect(text: []const u8, expected: []const u8) !void {
    if (std.mem.indexOf(u8, text, expected) != null) return;
    std.debug.print("missing {s} in\n{s}\n", .{ expected, text });
    return error.TestUnexpectedResult;
}
