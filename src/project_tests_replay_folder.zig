//! Project tests: a folder of CALLs as text, each carrying its answer,
//! replayed as a whole (`tiger-web replay <folder>`, piece 16.3 and 16.5
//! of `docs/plans/syntax-audit.md`).
//!
//! A session's requests are recorded under `dev` (one that throws among
//! them), each exported as text with the answer its record holds, into a
//! folder of their own. Replayed as they are, every text gives its
//! answer, the failure too: exit 0. One edited, it differs and the rest
//! stay the same: exit 1, with what differs. A text with no answer (one
//! written by hand) is not compared and changes no verdict; a text that
//! is refused refuses the run before anything runs: exit 2. So does a
//! folder whose texts carry no answer.
//!
//! In a file of its own (`project_tests.zig` is near the size past which
//! a file is split), imported by that file: it uses its helpers, and so
//! is in its binary.

const std = @import("std");
const builtin = @import("builtin");
const project_tests = @import("project_tests.zig");
const project_tests_call_text = @import("project_tests_call_text.zig");
const failure_record = @import("framework/failure_record.zig");
const Shell = @import("shell.zig");

const ProjectServer = project_tests.ProjectServer;
const cli_exe = project_tests.cli_exe;
const zig_exe = project_tests.zig_exe;
const replay_expect = project_tests.replay_expect;
const replace_one = project_tests_call_text.replace_one;
const text_expect = project_tests_call_text.text_expect;

const item_id = "0123456789abcdef0123456789abcdef";

test "scaffolded project: a folder of recorded CALLs as text replays; one edited differs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{
        .sub_path = "src/grade_item.ts",
        .data = project_tests_call_text.grade_item_source,
    });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // Three of one action, in order: `passed`, `low`, and one that
    // throws, which fails; then a page with a row.
    const passed = try dev.request(.POST, "/grade", "{\"score\":80}");
    try passed.expect_ok();
    _ = try dev.request(.POST, "/grade", "{\"score\":10}");
    // Under `dev` its page says what it threw (`--failures-on-page`).
    const threw = try dev.request(.POST, "/grade", "{\"score\":80,\"mode\":\"throw\"}");
    try std.testing.expect(std.mem.indexOf(u8, threw.body, "grade_item: told to throw") != null);
    const created = try dev.request(.POST, "/", "{\"id\":\"" ++ item_id ++ "\",\"name\":\"kept\"}");
    try created.expect_ok();
    const listed = try dev.request(.GET, "/", null);
    try std.testing.expect(std.mem.indexOf(u8, listed.body, "<li>kept</li>") != null);
    dev.stop();

    const grade_item = try project_tests.registry_value(shell, project, "grade_item");
    const list_items = try project_tests.registry_value(shell, project, "list_items");
    const grades = try records_of(shell, project, grade_item);
    try std.testing.expectEqual(@as(usize, 3), grades.len);
    // The third failed: its record holds the failure's answer.
    try std.testing.expect(grades[0].answered());
    try std.testing.expect(grades[1].answered());
    try std.testing.expect(!grades[2].answered());
    try std.testing.expect(grades[2].answer_len > 0);
    const list = try project_tests.record_newest(shell, project, list_items, .request, true);

    try shell.env.put("TIGERWEB_ZIG", zig_exe);
    try shell.env.put("TIGERWEB_CACHE", try project_tests.toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    try dir.makeDir("cases");
    const cases = [_]struct { []const u8, u128 }{
        .{ "cases/1_passed.json", grades[0].reference },
        .{ "cases/2_low.json", grades[1].reference },
        .{ "cases/3_threw.json", grades[2].reference },
        .{ "cases/4_list.json", list.reference },
    };
    for (cases) |case| {
        const exported = try shell.exec_stdout("{cli} failures --export={path} tiger_web.db " ++
            "{reference}", .{
            .cli = cli_exe,
            .path = case[0],
            .reference = try shell.fmt("{x:0>32}", .{case[1]}),
        });
        try text_expect(exported, "as text, with its answer");
        try text_expect(exported, "holds the request's data, its users' data in production");
        const text = try dir.readFileAlloc(shell.arena.allocator(), case[0], 1 << 20);
        try text_expect(text, "\"tiger_web_call\": 3,\n");
        // `dev`'s sidecar names its handlers: the answer says which.
        try text_expect(text, "\n  \"answer\": {\n    \"handlers\": \"");
        try text_expect(text, ",\n    \"hex\": \"11");
    }

    // As exported: every text gives its answer, the failure too.
    {
        const replay = try shell.exec_raw("{cli} replay cases", .{ .cli = cli_exe });
        try replay_expect(replay, 0, &.{
            "same: cases/1_passed.json\n",
            "same: cases/2_low.json\n",
            "same: cases/3_threw.json\n",
            "same: cases/4_list.json\n",
            "replayed 4 texts of cases: 4 same, 0 different; 0 not compared, carrying no " ++
                "answer\n",
        }, &.{ "different:", "grade_item: told to throw" });
        try order_expect(replay.stdout, &.{ "1_passed", "2_low", "3_threw", "4_list" });
    }
    // The failure alone: it fails again, with its stack, as it did.
    {
        const replay = try shell.exec_raw("{cli} replay cases/3_threw.json", .{ .cli = cli_exe });
        try replay_expect(replay, 0, &.{
            "grade_item: told to throw\n    at handle (",
            "answer flag       failure",
            "same: it fails as the text's answer did, with the same text.\n",
        }, &.{});
    }
    try edited_expect(shell, dir);
    try refusals_expect(shell, dir);
}

/// One text edited: it differs, the rest stay the same; alone, it
/// differs too. A text with no answer beside them is not run.
fn edited_expect(shell: *Shell, dir: std.fs.Dir) !void {
    const arena = shell.arena.allocator();
    const low = try dir.readFileAlloc(arena, "cases/2_low.json", 1 << 20);
    const edited = try replace_one(arena, low, "{\"score\":10}", "{\"score\":90}");
    try dir.writeFile(.{ .sub_path = "cases/2_low.json", .data = edited });
    // A case written by hand, as an experiment: no answer.
    const passed = try dir.readFileAlloc(arena, "cases/1_passed.json", 1 << 20);
    const answer_start = std.mem.indexOf(u8, passed, ",\n  \"answer\": {").?;
    const answer_end = std.mem.indexOfPos(u8, passed, answer_start, "\n  }").? + "\n  }".len;
    const tried = try std.mem.concat(arena, u8, &.{
        passed[0..answer_start],
        passed[answer_end..],
    });
    try std.testing.expect(std.mem.indexOf(u8, tried, "\"answer\"") == null);
    try dir.writeFile(.{ .sub_path = "cases/5_tried.json", .data = tried });

    const replay = try shell.exec_raw("{cli} replay cases", .{ .cli = cli_exe });
    try replay_expect(replay, 1, &.{
        "same: cases/1_passed.json\n",
        "different: cases/2_low.json\n" ++
            "  the handlers are the ones that gave the text's answer: its CALL was edited " ++
            "since, or a handler depends on something it was not given\n" ++
            "  status\n    recorded      \"low\"\n    now           \"passed\"\n",
        "same: cases/3_threw.json\n",
        "same: cases/4_list.json\n",
        "not compared: cases/5_tried.json: it carries no answer (replay it alone to run it)\n",
        "replayed 4 texts of cases: 3 same, 1 different (1 with the text's handlers, 0 with " ++
            "handlers changed since); 1 not compared, carrying no answer\n",
        "Replay one alone to see its handlers' output\nand what its answer is now: " ++
            "tiger-web replay cases/<file>.json\n",
    }, &.{"grade_item: told to throw"});
    try order_expect(replay.stdout, &.{ "1_passed", "2_low", "3_threw", "4_list", "5_tried" });

    // Alone, the edited text differs too, and shows its answer now.
    const alone = try shell.exec_raw("{cli} replay cases/2_low.json", .{ .cli = cli_exe });
    try replay_expect(alone, 1, &.{
        "answer status     \"passed\"",
        "different: the answer is not the text's.\n",
    }, &.{});
    // The experiment alone is run, and compared with nothing.
    const tried_alone = try shell.exec_raw("{cli} replay cases/5_tried.json", .{
        .cli = cli_exe,
    });
    const tried_lacks = [_][]const u8{ "same:", "different:" };
    try replay_expect(tried_alone, 0, &.{"answer status     \"passed\""}, &tried_lacks);
}

/// What refuses a folder: a text that is not one, before anything runs;
/// a folder with no answer to compare; a reference, `--call` or `--all`
/// beside it.
fn refusals_expect(shell: *Shell, dir: std.fs.Dir) !void {
    try dir.writeFile(.{ .sub_path = "cases/6_bad.json", .data = "{\"tiger_web_call\": 3," });
    const refused = try shell.exec_raw("{cli} replay cases", .{ .cli = cli_exe });
    try replay_expect(refused, 2, &.{
        "refused: cases/6_bad.json: not JSON",
        "error: 1 of the 6 texts refused: nothing was replayed\n",
    }, &.{ "same:", "different:", "not compared:" });

    try dir.makeDir("tried");
    try dir.copyFile("cases/5_tried.json", dir, "tried/tried.json", .{});
    const none = try shell.exec_raw("{cli} replay tried", .{ .cli = cli_exe });
    try replay_expect(none, 2, &.{
        "not compared: tried/tried.json",
        "error: nothing was compared: no text of tried carries an answer",
    }, &.{});

    try dir.makeDir("empty");
    const empty = try shell.exec_raw("{cli} replay empty", .{ .cli = cli_exe });
    try replay_expect(empty, 2, &.{"error: empty: no CALL text in it"}, &.{});

    const all = try shell.exec_raw("{cli} replay --all cases", .{ .cli = cli_exe });
    try replay_expect(all, 2, &.{"a folder is replayed text by text"}, &.{});
}

/// Every record of `operation` a request made, oldest first, that holds
/// its CALL.
fn records_of(
    shell: *Shell,
    project: []const u8,
    operation: u16,
) ![]const failure_record.SlotHeader {
    const path = try shell.fmt("{s}/tiger_web.db.failures", .{project});
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = failure_record.file_header_read(source).?.slot_count;
    var records = std.ArrayList(failure_record.SlotHeader).init(shell.arena.allocator());
    var header: failure_record.SlotHeader = undefined;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        if (header.slot_kind != @intFromEnum(failure_record.SlotKind.request)) continue;
        if (header.operation != operation or header.call_len == 0) continue;
        try records.append(header);
    }
    std.mem.sort(failure_record.SlotHeader, records.items, {}, struct {
        fn older(_: void, a: failure_record.SlotHeader, b: failure_record.SlotHeader) bool {
            return a.sequence < b.sequence;
        }
    }.older);
    return records.items;
}

/// Each of `names` is in `output`, in this order.
fn order_expect(output: []const u8, names: []const []const u8) !void {
    var at: usize = 0;
    for (names) |name| {
        at = std.mem.indexOfPos(u8, output, at, name) orelse {
            std.debug.print("\"{s}\" not after byte {d} in\n{s}\n", .{ name, at, output });
            return error.TestUnexpectedResult;
        };
    }
}
