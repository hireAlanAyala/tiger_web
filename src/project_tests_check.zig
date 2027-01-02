//! Project tests: `kissly check`, end to end, on a project as
//! `kissly new` writes it: the CLI under test generates the project's
//! files, compiles its simulated server from the source it carries and
//! becomes it, with the project's own handlers behind it.
//!
//! In a file of its own, imported by `project_tests.zig`: it uses its
//! helpers, and so is in its binary.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const check_units = @import("check_units.zig");
const project_tests = @import("project_tests.zig");
const Shell = @import("shell.zig");
const working = @import("working.zig");

/// Run `kissly check` in the project, and hold it to its exit code
/// and to text of its output.
pub fn check_expect(
    shell: *Shell,
    project: []const u8,
    exit: u8,
    expected: Expected,
) !void {
    try check_tests_expect(shell, project, &.{}, exit, expected);
}

const audit_new = "note: audit.txt is new: the rules, which tests reach each, and the steps the " ++
    "rows took. Read it and commit it\n";

pub const Expected = struct {
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// A line that may be there: of a status that few random requests
    /// reach. They are drawn from the code's fingerprint, the SDK's too,
    /// so any change of the SDK makes others.
    by_chance: ?[]const u8 = null,
};

const items_passed: Expected = .{
    .stdout = "1 test passed, 3 steps\n" ++
        "6400 random requests in 32 runs: nothing went wrong\n",
};

/// The last line of `check` in a project from the scaffold, which has no
/// test of a function; and when the tests to play were named.
pub const units_none = "no unit test ran: `node --import tsx --test --test-reporter=spec " ++
    "\"src/**/*.test.ts\"` found none\n";
pub const units_named = "unit tests not run: `kissly check` with no test named runs them\n";

/// What `check` printed without that line, which it ends with however the
/// written tests came out. Not when the build was refused: then nothing is
/// on standard output.
pub fn units_left_out(stdout: []const u8, line: []const u8) ![]const u8 {
    if (stdout.len == 0) return stdout;
    try std.testing.expect(std.mem.endsWith(u8, stdout, line));
    return stdout[0 .. stdout.len - line.len];
}

/// `check_expect` of a check that has four cores, as a small machine has:
/// what this process may run on, its children may.
fn cores_few_expect(shell: *Shell, project: []const u8, expected: Expected) !void {
    if (builtin.os.tag != .linux) return;
    const cores = try std.posix.sched_getaffinity(0);
    var few = std.mem.zeroes(std.posix.cpu_set_t);
    var kept: u32 = 0;
    for (cores, &few) |word, *word_few| {
        var left = word;
        while (left != 0 and kept < 4) : (kept += 1) {
            const lowest = left & (~left +% 1);
            word_few.* |= lowest;
            left ^= lowest;
        }
    }
    assert(kept > 0);
    try std.os.linux.sched_setaffinity(0, &few);
    defer std.os.linux.sched_setaffinity(0, &cores) catch unreachable;

    try check_expect(shell, project, 0, expected);
}

/// What `check` prints, without the actions it says nothing sent, the
/// statuses it says nothing reached and the ends it says no worker had.
/// Which these are is the luck of the
/// random requests, and any change of the SDK's source draws others: no
/// test may state them. What is certain is held here: they stand right
/// before the line that counts the requests, and are cut at twenty of
/// each kind, which says how many more.
pub fn missed_left_out(arena: std.mem.Allocator, stdout: []const u8) ![]const u8 {
    const shown_max = 20;
    const more_audit = " more: grep \"NOT REACHED\" audit.txt\n";
    const at = missed_find(stdout) orelse return stdout;
    var rest = stdout[at..];
    for (missed_kinds) |kind| {
        // The ends no run gave a worker are in no list to look in.
        const more = if (kind.ptr == missed_kinds[2].ptr) " more\n" else more_audit;
        var count: u32 = 0;
        while (std.mem.startsWith(u8, rest, kind)) : (count += 1) {
            const end = std.mem.indexOfScalar(u8, rest, '\n').? + 1;
            const line = rest[kind.len..end];
            rest = rest[end..];
            if (!std.mem.endsWith(u8, line, more)) continue;
            try std.testing.expectEqual(shown_max, count);
            const left = try std.fmt.parseInt(u32, line[0 .. line.len - more.len], 10);
            try std.testing.expect(left > 0);
            break;
        }
        try std.testing.expect(count <= shown_max);
    }
    // Nothing else is said among them, and the count of requests follows.
    try std.testing.expect(rest.len > 0);
    try std.testing.expect(std.ascii.isDigit(rest[0]));
    try std.testing.expectEqual(null, missed_find(rest));
    return std.mem.concat(arena, u8, &.{ stdout[0..at], rest });
}

const missed_kinds = [_][]const u8{ "never sent     ", "never reached  ", "never ended    " };

/// Where the first line of what was missed begins. A line begins with its
/// kind: a note may say "never answered" in its middle.
fn missed_find(stdout: []const u8) ?usize {
    var at: usize = 0;
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| : (at += line.len + 1) {
        for (missed_kinds) |kind| {
            if (std.mem.startsWith(u8, line, kind)) return at;
        }
    }
    return null;
}

/// The same of the tests named, or of all of them.
pub fn check_tests_expect(
    shell: *Shell,
    project: []const u8,
    tests: []const []const u8,
    exit: u8,
    expected: Expected,
) !void {
    try shell.pushd(project);
    defer shell.popd();

    // The tests of a project here come and go, which is what its list is
    // there to notice (`audit_kept`): each run begins with none.
    shell.cwd.deleteFile("audit.txt") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const result = try shell.exec_raw("{cli} check {tests}", .{
        .cli = project_tests.cli_exe,
        .tests = tests,
    });
    errdefer std.debug.print("exit: {}\nstdout: {s}\nstderr: {s}\n", .{
        result.term,
        result.stdout,
        result.stderr,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = exit }, result.term);
    const arena = shell.arena.allocator();
    const stderr = try verdict_left_out(result.stderr, exit, result.stdout.len > 0);
    // A page of the guide shows all of it, and so does the file it is in.
    const said_all = if (std.mem.endsWith(u8, expected.stdout, units_none))
        result.stdout
    else
        try units_left_out(result.stdout, if (tests.len == 0) units_none else units_named);
    const said = try workers_left_out(arena, said_all);
    if (expected.stderr.len == 0) {
        const stdout = try missed_left_out(arena, try again_left_out(arena, said));
        try std.testing.expectEqualStrings(expected.stdout, stdout);
        // Only a run of all the tests, all of which passed, writes one.
        const audit = exit == 0 and tests.len == 0;
        try std.testing.expectEqualStrings(
            if (audit) audit_new else "",
            try workers_left_out(arena, machine_first_left_out(stderr)),
        );
        return;
    }
    const stdout = try missed_left_out(arena, said);
    try std.testing.expectEqualStrings(expected.stdout, stdout);
    try std.testing.expect(std.mem.indexOf(u8, stderr, expected.stderr) != null);
}

/// What `check` said on standard error without its last line, which says what
/// it came to. Not when the build was refused: then that is its last.
fn verdict_left_out(stderr: []const u8, exit: u8, built: bool) ![]const u8 {
    const line = check_units.verdict(switch (exit) {
        0 => .passed,
        1 => .failed,
        2 => .refused,
        else => unreachable,
    });
    const said = std.mem.endsWith(u8, stderr, line);
    try std.testing.expectEqual(built, said);
    return if (said) stderr[0 .. stderr.len - line.len] else stderr;
}

/// What `check` said, without what it says of the workers' own code
/// (`check_worker_code.zig`): one line when it ran them, a note when their
/// list is new or changed, and another note where the machine does not let
/// it hold a process, as GitHub's does not. Which of these a run says is the
/// machine's, and `project_tests_check_workers.zig` holds each.
pub fn workers_left_out(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const ours = [_][]const u8{
        " run on its own code, against a service that fails: ",
        " run on their own code, against a service that fails: ",
        "note: workers.txt is new: ",
        "note: workers.txt changed: ",
        "note: no worker's own code was run, ",
    };
    var kept: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    next: while (lines.next()) |line| {
        for (ours) |words| {
            if (std.mem.indexOf(u8, line, words) != null) continue :next;
        }
        try kept.appendSlice(arena, line);
        if (lines.index != null) try kept.append(arena, '\n');
    }
    return kept.items;
}

test "workers_left_out: the lines of the workers' own code, and no other" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const passed = "1 test passed, 2 steps\n";
    const requests = "6400 random requests in 32 runs: nothing went wrong\n";
    const ran = "1 worker run on its own code, against a service that fails: nothing failed " ++
        "(workers.txt)\n";
    const both = "3 workers run on their own code, against a service that fails: 1 failed\n";
    try std.testing.expectEqualStrings(
        passed ++ requests,
        try workers_left_out(arena, passed ++ ran ++ requests),
    );
    try std.testing.expectEqualStrings(
        passed ++ requests,
        try workers_left_out(arena, passed ++ both ++ requests),
    );
    try std.testing.expectEqualStrings(
        audit_new,
        try workers_left_out(arena, audit_new ++ "note: workers.txt is new: read it\n" ++
            "note: workers.txt changed: `git diff workers.txt`\n" ++
            "note: no worker's own code was run, and workers.txt is as it was: why\n"),
    );
    // A failure of a worker is no such line: a test that meets one fails.
    const failed = "failed: charge: its time was up, and it did not stop\n";
    try std.testing.expectEqualStrings(failed, try workers_left_out(arena, failed));
    try std.testing.expectEqualStrings("", try workers_left_out(arena, ""));
}

/// What `check` said, without what comes before it the first time on a
/// machine: whichever test is the first there is told that this build takes
/// minutes (each run of these tests has a cache of its own), and of the
/// compiler. On GitHub, where each part has a machine of its own, that is
/// any of them. Nor the steps that took long enough to be said (`working.zig`):
/// which they are is the machine's to say. Nor the note that another command
/// builds the project: a test that changes a file under a running `dev` meets
/// that build or does not, by which of the two is first.
pub fn machine_first_left_out(text: []const u8) []const u8 {
    const lines_first = [_][]const u8{
        "note: another kissly command is building this project ",
        "note: the first build on this machine compiles everything: ",
        "info(toolchain): compiler archive: downloaded ",
        working.goes_on,
        working.ended,
    };
    var rest = text;
    // Ends at the first line that is none of them.
    while (true) {
        for (lines_first) |line| {
            if (std.mem.startsWith(u8, rest, line)) break;
        } else return rest;
        rest = rest[std.mem.indexOfScalar(u8, rest, '\n').? + 1 ..];
    }
}

test "machine_first_left_out: what a machine's first compile says, and nothing else" {
    const downloaded = "working: downloading the Zig 0.14.1 compiler, 49 MB\n" ++
        "info(toolchain): compiler archive: downloaded https://a/zig.tar.xz\n" ++
        "done: downloaded the compiler in 9 s\n" ++
        "working: compiling the server, 10 s so far\n" ++
        "done: compiled the server in 21 s\n";
    try std.testing.expectEqualStrings("", machine_first_left_out(downloaded));
    try std.testing.expectEqualStrings(
        audit_new,
        machine_first_left_out(downloaded ++ audit_new),
    );
    // The line before the compile, where the compiler is there already and
    // where it is not.
    const first = "note: the first build on this machine compiles everything: " ++
        "1 to 7 minutes\n";
    inline for ([_][]const u8{ first, first ++ downloaded }) |said| {
        try std.testing.expectEqualStrings("", machine_first_left_out(said));
        try std.testing.expectEqualStrings(audit_new, machine_first_left_out(said ++ audit_new));
    }
    const waited = "note: another kissly command is building this project (process 7): " ++
        "waiting for it to end\n";
    inline for ([_][]const u8{ waited, waited ++ first ++ downloaded }) |said| {
        try std.testing.expectEqualStrings("", machine_first_left_out(said));
        try std.testing.expectEqualStrings(audit_new, machine_first_left_out(said ++ audit_new));
    }
    // A source that failed is said, and is no part of a run that is expected.
    const failed = "warning(toolchain): compiler archive: could not download https://a: X\n";
    try std.testing.expectEqualStrings(failed, machine_first_left_out(failed));
    // Only before the rest.
    try std.testing.expectEqualStrings(
        audit_new ++ downloaded,
        machine_first_left_out(audit_new ++ downloaded),
    );
}

/// The output of `check` without the commands that run a call again: a
/// reference in one is made of everything the simulated server drew from
/// its random source before. `tests_failing` runs one.
pub fn again_left_out(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var kept: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "= again: kissly replay ") != null) continue;
        try kept.appendSlice(arena, line);
        if (lines.index != null) try kept.append(arena, '\n');
    }
    return kept.items;
}

/// `source` with the first `from` in it, which is there, made `to`.
pub fn replaced(
    arena: std.mem.Allocator,
    source: []const u8,
    from: []const u8,
    to: []const u8,
) ![]const u8 {
    const at = std.mem.indexOf(u8, source, from) orelse return error.TextNotFound;
    return std.mem.concat(arena, u8, &.{ source[0..at], to, source[at + from.len ..] });
}

test "scaffolded project: check runs its handlers in the simulated server, twice the same" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));

    // Nothing but the scaffold and its packages: no build came before.
    try check_expect(shell, project, 2, .{
        .stderr = "error[tests_missing]: nothing was played: the project has no .test file\n",
    });
    // Its one test misspelt: that is said, and not that there is none.
    try dir.makeDir("tests");
    try dir.writeFile(.{ .sub_path = "tests/items.tset", .data = items_test });
    try check_expect(shell, project, 2, .{ .stderr = ending_refused });
    try dir.deleteFile("tests/items.tset");
    // Nor by it: it says so without compiling the program that plays tests.
    try std.testing.expectError(error.FileNotFound, dir.access("framework/check/bin", .{}));
    try dir.writeFile(.{ .sub_path = "tests/items.test", .data = items_test });
    // Requests of its own too, and the same twice, the second time with
    // fewer cores than the lanes they are made in.
    try check_expect(shell, project, 0, items_passed);
    try cores_few_expect(shell, project, items_passed);
    try handlers_write(dir);
    try tests_passing(shell, project, dir);
    try tests_failing(shell, project, dir, &failing);
}

test "scaffolded project: check plays a worker's ends, the clock and crons" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try items_write(dir);
    try tests_workers(shell, project, dir);
}

test "scaffolded project: a test may end while the clock's workers run, and the list names them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try items_write(dir);
    try tests_left(shell, project, dir);
}

test "scaffolded project: check refuses a wrong test, and runs the handlers as they are now" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try items_write(dir);
    try tests_refused(shell, project, dir);
    try handlers_changed(shell, project, dir);
}

test "scaffolded project: a test makes a cron late, and a line that cannot is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try dir.makeDir("tests");
    try dir.writeFile(.{ .sub_path = "src/count.ts", .data = count_handlers });

    try dir.writeFile(.{ .sub_path = "tests/late.test", .data = late_test });
    for (0..2) |_| try check_tests_expect(shell, project, &.{"tests/late.test"}, 0, .{
        .stdout = "1 test passed, 23 steps\n",
    });

    try shell.pushd(project);
    defer shell.popd();

    for (late_refused) |refused| {
        const text = try replaced(shell.arena.allocator(), late_test, late_line, refused[0]);
        try dir.writeFile(.{ .sub_path = "tests/late.test", .data = text });
        const result = try shell.exec_raw("{cli} check tests/late.test", .{
            .cli = project_tests.cli_exe,
        });
        errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(std.process.Child.Term{ .Exited = 2 }, result.term);
        try std.testing.expectEqualStrings(
            "1 of 1 test refused, nothing run\n",
            try units_left_out(result.stdout, units_named),
        );
        for (refused[1..]) |said| {
            try std.testing.expect(std.mem.indexOf(u8, result.stderr, said) != null);
        }
    }
}

/// A test of the scaffold's actions, and three actions more.
pub fn items_write(dir: std.fs.Dir) !void {
    try dir.makeDir("tests");
    try dir.writeFile(.{ .sub_path = "tests/items.test", .data = items_test });
    try handlers_write(dir);
}

fn handlers_write(dir: std.fs.Dir) !void {
    try dir.writeFile(.{ .sub_path = "src/keep_item.ts", .data = keep_item });
    try dir.writeFile(.{ .sub_path = "src/drop_item.ts", .data = drop_item });
    try dir.writeFile(.{ .sub_path = "src/list_kept.ts", .data = list_kept });
}

fn handlers_changed(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    const arena = shell.arena.allocator();
    // The handler that runs is the project's, as it is now: one that
    // throws fails, and one the build refuses is not run.
    const path = "src/list_items.ts";
    const source = try dir.readFileAlloc(arena, path, 1 << 20);
    try dir.writeFile(.{ .sub_path = path, .data = try replaced(
        arena,
        source,
        "  return \"ok\";\n",
        "  if (_ctx.now > 0) throw new Error(\"planted\");\n  return \"ok\";\n",
    ) });
    try check_expect(shell, project, 1, .{ .stdout = 
        \\failed: an item made is listed
        \\ --> tests/items.test:6:19
        \\  |
        \\5 | ann GET /
        \\6 |     -> list_items ok
        \\  |                   ^^ `list_items` gave no status: it stopped with an error
        \\  |
        \\  = list_items: [handle] .list_items: planted (at src/list_items.ts:20:27)
        \\
        \\1 of 1 test failed
        \\
    });
    try dir.writeFile(.{ .sub_path = path, .data = source });

    // An id that is undefined is no id: nothing runs on id zero.
    const create = "src/create_item.ts";
    const created = try dir.readFileAlloc(arena, create, 1 << 20);
    try dir.writeFile(.{ .sub_path = create, .data = try replaced(
        arena,
        created,
        "id: req.params.id",
        "id: req.params.item_id",
    ) });
    try check_expect(shell, project, 1, .{
        .stdout = "failed: an item made is listed\n" ++
            " --> tests/items.test:4:20\n" ++
            "  |\n" ++
            "3 | ann POST /items/$item {\"name\": \"Lamp\"}\n" ++
            "4 |     -> create_item ok\n" ++
            "  |                    ^^ `create_item` gave no status: it stopped with an error\n" ++
            "  |\n" ++
            "  = create_item: [route] .create_item: id is undefined: this path's parameters are " ++
            "`id`, and a field the body does not have is undefined; the action did not run. " ++
            "Leave id out if the action has none (at src/create_item.ts:15:12)\n" ++
            "\n" ++
            "1 of 1 test failed\n",
    });
    try dir.writeFile(.{ .sub_path = create, .data = created });
    try dir.writeFile(.{ .sub_path = path, .data = try replaced(
        arena,
        source,
        "export function handle",
        "function handle",
    ) });
    try check_expect(shell, project, 1, .{ .stderr = "error[function_not_exported]" });

    // A file that throws as it is loaded: nothing was tried, and the
    // throw is shown at its line.
    try dir.writeFile(.{ .sub_path = path, .data = try std.mem.concat(arena, u8, &.{
        source, "throw new Error(\"no key\");\n",
    }) });
    const line = std.mem.count(u8, source, "\n") + 1;
    for ([_][]const u8{
        "error[handlers_threw]: a handler file threw as it loaded: Error: no key\n",
        try shell.fmt(" --> {s}:{d}:7\n", .{ path, line }),
    }) |text| try check_expect(shell, project, 2, .{ .stderr = text });
}

test "scaffolded project: check plays lists of steps" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_new(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));
    try dir.makeDir("tests");
    try dir.writeFile(.{ .sub_path = "tests/items.test", .data = items_test });
    try lists_refused(shell, project, dir);
    try dir.writeFile(.{ .sub_path = "src/keep_item.ts", .data = keep_item });
    try dir.writeFile(.{ .sub_path = "src/list_kept.ts", .data = list_kept });
    try lists_played(shell, project, dir);
}

test "example shop: its rules, as its own tests state them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_tests.project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const arena = shell.arena.allocator();
    try shell.env.put("KISSLY_ZIG", project_tests.zig_exe);
    try shell.env.put("KISSLY_CACHE", try project_tests.toolchain_cache(shell));

    try dir.makeDir("tests");
    var tests = try std.fs.cwd().openDir("examples/ecommerce-ts/tests", .{ .iterate = true });
    defer tests.close();

    var steps_tests: u32 = 0;
    var entries = tests.iterate();
    while (try entries.next()) |entry| {
        // `kept/`, the rows a test starts from: copied below.
        if (entry.kind == .directory) continue;
        const target = try shell.fmt("tests/{s}", .{entry.name});
        try tests.copyFile(entry.name, dir, target, .{});
        if (std.mem.endsWith(u8, entry.name, ".test")) steps_tests += 1;
    }
    assert(steps_tests > 0);
    try dir.makeDir("tests/kept");
    var kept = try tests.openDir("kept", .{ .iterate = true });
    defer kept.close();

    var kept_entries = kept.iterate();
    while (try kept_entries.next()) |entry| {
        const target = try shell.fmt("tests/kept/{s}", .{entry.name});
        try kept.copyFile(entry.name, dir, target, .{});
    }
    const audit = try std.fs.cwd().readFileAlloc(arena, "examples/ecommerce-ts/audit.txt", 1 << 20);
    try dir.writeFile(.{ .sub_path = "audit.txt", .data = audit });

    try shell.pushd(project);
    defer shell.popd();

    // All of them pass, and none with a note: each may prove what it says.
    const passed = try shell.exec_raw("{cli} check", .{ .cli = project_tests.cli_exe });
    const expected = try shell.fmt("{d} tests passed, ", .{steps_tests});
    errdefer std.debug.print("{s}\n{s}\n", .{ passed.stdout, passed.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, passed.term);
    // Two of its tests open a page: what runs one is installed, this
    // once.
    try std.testing.expect(std.mem.indexOf(
        u8,
        passed.stderr,
        working.goes_on ++ "installing what runs a page under `check` (jsdom, 23 MB, once)\n",
    ) != null);
    try std.testing.expect(std.mem.startsWith(u8, passed.stdout, expected));
    // Its test of a function runs with them.
    try std.testing.expect(std.mem.endsWith(u8, passed.stdout, "\n1 unit test passed\n"));
    // The list committed with the shop is that of its code and its tests:
    // when it is not, `kissly check` there writes it again.
    try audit_expect(arena, dir, audit);
    // So is the list of what its workers' own code did, where this machine
    // lets `check` run them (`project_tests_check_workers.zig`).
    if (std.mem.indexOf(u8, passed.stderr, "note: no worker's own code was run") == null) {
        try std.testing.expectEqualStrings(
            try std.fs.cwd().readFileAlloc(arena, "examples/ecommerce-ts/workers.txt", 1 << 20),
            try dir.readFileAlloc(arena, "workers.txt", 1 << 20),
        );
    }

    // A rule broken in a handler is found, by the test that states it.
    const path = "src/cancel_order.ts";
    const source = try dir.readFileAlloc(arena, path, 1 << 20);
    try dir.writeFile(.{ .sub_path = path, .data = try replaced(
        arena,
        source,
        "inventory = inventory + ?2",
        "inventory = inventory + 0 * ?2",
    ) });
    const failed = try shell.exec_raw("{cli} check", .{ .cli = project_tests.cli_exe });
    errdefer std.debug.print("{s}\n{s}\n", .{ failed.stdout, failed.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 1 }, failed.term);
    const place = "failed: a cancelled order's stock goes back, once\n  --> tests/cancel_returns";
    try std.testing.expect(std.mem.startsWith(u8, failed.stdout, place));
    const count = try shell.fmt("\n1 of {d} tests failed\n1 unit test passed\n", .{
        steps_tests,
    });
    try std.testing.expect(std.mem.endsWith(u8, failed.stdout, count));
    try audit_expect(arena, dir, audit);
    try dir.writeFile(.{ .sub_path = path, .data = source });
    try audit_kept(shell, dir);
}

fn audit_expect(arena: std.mem.Allocator, dir: std.fs.Dir, expected: []const u8) !void {
    const text = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    try std.testing.expectEqualStrings(expected, text);
}

/// `kissly check` in the shell's directory, held to its exit code.
/// What it says on standard error, without what it says once on a machine:
/// which of these tests builds first is chance.
fn audit_run(shell: *Shell, exit: u8, arguments: []const []const u8) ![]const u8 {
    const result = try shell.exec_raw("{cli} check {arguments}", .{
        .cli = project_tests.cli_exe,
        .arguments = arguments,
    });
    errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = exit }, result.term);
    // Nor what it says of the workers' list, which changes with the tests
    // that end them.
    return workers_left_out(shell.arena.allocator(), machine_first_left_out(result.stderr));
}

/// A step a test takes for the first time, and what a test no longer
/// reaches, wait for a person. In the shop, with two of its tests.
fn audit_kept(shell: *Shell, dir: std.fs.Dir) !void {
    const arena = shell.arena.allocator();
    const image = try dir.readFileAlloc(arena, "tests/image_of_another.test", 1 << 20);
    try dir.deleteTree("tests");
    try dir.deleteFile("audit.txt");
    try dir.makeDir("tests");
    try dir.writeFile(.{ .sub_path = "tests/image_of_another.test", .data = image });
    try std.testing.expectEqualStrings(audit_new, try audit_run(shell, 0, &.{}));
    try std.testing.expectEqualStrings("", try audit_run(shell, 0, &.{}));
    const first = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    const step = "step     products.image_status processing -> failed image_failed";
    try std.testing.expect(std.mem.indexOf(u8, first, step) == null);

    // Its worker's end, in place of what the test says of another's.
    const at = std.mem.indexOf(u8, image, "process_image $lamp").?;
    try dir.writeFile(.{ .sub_path = "tests/image_lost.test", .data = try std.mem.concat(
        arena,
        u8,
        &.{
            image[0..at],
            "process_image $lamp ends threw\n" ++
                "    given {\"url\": \"https://example.com/new.jpg\"}\n" ++
                "    -> image_failed ok\n",
        },
    ) });
    // Named, it is played and nothing is said of the list.
    const named = try audit_run(shell, 0, &.{"tests/image_lost.test"});
    try std.testing.expectEqualStrings("", named);
    try audit_expect(arena, dir, first);

    const refused = try audit_run(shell, 1, &.{});
    try std.testing.expectEqualStrings("error[step_new]: the tests took 1 step that audit.txt " ++
        "does not have\n  " ++ step ++ " " ** 8 ++ "seen in image_lost.test, once\n" ++
        "  = why: rows now go where none was seen to go: a person says whether they may\n" ++
        "  = help: if they may: `mv framework/check/audit.txt audit.txt`; if not, correct the " ++
        "action\n", refused);
    // While it waits the list says what the tests reach now: of the status
    // the new test reached, no longer that nothing tests it; and of the
    // step, that nobody has accepted it. Somebody looked for tests that
    // were there.
    const status = "rule     image_failed ok  src/image_failed.ts";
    const untested = status ++ " " ** 27 ++ "NOT REACHED\n";
    try std.testing.expect(std.mem.indexOf(u8, first, untested) != null);
    const waits = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    try std.testing.expect(std.mem.indexOf(u8, waits, status ++ " " ** 27 ++
        "reached by image_lost.test, once\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, waits, step ++ " " ** 8 ++
        "NOT ACCEPTED: seen in image_lost.test, once\n") != null);
    // Nobody accepted it by running `check` again.
    try std.testing.expectEqualStrings(refused, try audit_run(shell, 1, &.{}));
    try audit_expect(arena, dir, waits);
    try dir.rename("framework/check/audit.txt", "audit.txt");
    try std.testing.expectEqualStrings("", try audit_run(shell, 0, &.{}));
    const second = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    try std.testing.expect(std.mem.indexOf(u8, second, step) != null);

    // The test gone, what only it reached is lost: the status and the step.
    try dir.deleteFile("tests/image_lost.test");
    const lost = try audit_run(shell, 1, &.{});
    try std.testing.expect(std.mem.startsWith(u8, lost, "error[reach_lost]: no test reaches 2 " ++
        "lines of audit.txt that one reached\n  rule     image_failed ok "));
    try std.testing.expect(std.mem.indexOf(u8, lost, "\n  " ++ step) != null);
    // The list says of both that no test gets there now, and what did.
    const gone = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    const was = "NOT ACCEPTED: no test gets there now. It was ";
    try std.testing.expect(std.mem.indexOf(u8, gone, status ++ " " ** 27 ++ was ++
        "reached by image_lost.test, once\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, gone, step ++ " " ** 8 ++ was ++
        "seen in image_lost.test, once\n") != null);
    try std.testing.expectEqualStrings(lost, try audit_run(shell, 1, &.{}));
    try audit_expect(arena, dir, gone);

    // With the list as it was, nothing waits any more.
    try dir.writeFile(.{ .sub_path = "audit.txt", .data = first });
    try std.testing.expectEqualStrings("", try audit_run(shell, 0, &.{}));
    const waiting = dir.access("framework/check/audit.txt", .{});
    try std.testing.expectError(error.FileNotFound, waiting);
}

/// Three actions beside the scaffold's: an item that is its maker's, by
/// the cookie; its end, on any other shelf; and the page that lists
/// only a person's own.
const keep_item =
    \\import type { RouteRequest, HandleContext, WriteDb, RenderContext, Page } from "kissly";
    \\
    \\// [route] .keep_item
    \\// match POST /kept/:id
    \\export function route(req: RouteRequest) {
    \\  const { sure, exit, left } = JSON.parse(req.body);
    \\  return sure === true ? { id: req.params.id, data: { exit, left } } : null;
    \\}
    \\
    \\// [prefetch] .keep_item
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .keep_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  if (ctx.data.exit) process.kill(process.pid, "SIGKILL");
    \\  if (ctx.data.left) void Promise.reject(new Error("no card"));
    \\  db.execute(
    \\    "INSERT INTO items (id, name, created_at) VALUES (?1, ?2, ?3)",
    \\    [ctx.id, ctx.visitor, ctx.now], { rows: 1 });
    \\  return "ok";
    \\}
    \\
    \\// [render] .keep_item
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  if (ctx.status === "ok") page.html(`<p>Kept at ${new Date(ctx.now).toLocaleString()}</p>`, {});
    \\}
    \\
;
const drop_item =
    \\import type { RouteRequest, HandleContext, WriteDb, RenderContext, Page } from "kissly";
    \\
    \\// [route] .drop_item
    \\// match POST /:shelf/:item
    \\export function route(req: RouteRequest) {
    \\  return JSON.parse(req.body).drop === true ? { id: req.params.item } : null;
    \\}
    \\
    \\// [prefetch] .drop_item
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .drop_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("DELETE FROM items WHERE id = ?1 AND name = ?2",
    \\      [ctx.id, ctx.visitor], { rows: "any" });
    \\  return "ok";
    \\}
    \\
    \\// [render] .drop_item
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.remove("#item");
    \\}
    \\
;
const list_kept =
    \\import type { PrefetchContext, PrefetchDb, RenderContext, Page } from "kissly";
    \\
    \\// [route] .list_kept
    \\// match GET /kept
    \\export function route() {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .list_kept
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { kept: db.queryAll("SELECT id FROM items WHERE name = ?1 LIMIT 5", [ctx.visitor]) };
    \\}
    \\
    \\// [handle] .list_kept
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .list_kept
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  if (ctx.status === "ok") page.html(`<p>You keep ${ctx.prefetched.kept.length}</p>`, {});
    \\}
    \\
;

const items_test =
    \\test: an item made is listed
    \\
    \\ann POST /items/$item {"name": "Lamp"}
    \\    -> create_item ok
    \\ann GET /
    \\    -> list_items ok
    \\    shows "Lamp"
    \\expect SELECT name FROM items WHERE id = $item
    \\    -> Lamp
    \\
;

/// What holds passes, and is the same twice; and what may prove nothing
/// is said, and fails nothing.
fn tests_passing(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    // Not a test, by its name.
    try dir.writeFile(.{ .sub_path = "tests/notes.md", .data = "nothing\n" });

    // A person is a browser, with a cookie of its own; a database and a
    // process of handlers are one test's; the clock stands, in UTC.
    try dir.writeFile(.{ .sub_path = "tests/kept.test", .data = 
        \\test: what a person keeps is theirs
        \\
        \\expect SELECT count(*) FROM items
        \\    -> 0
        \\ann POST /kept/$ours {"sure": true}
        \\    -> keep_item ok
        \\    shows "Kept at 1/1/2026, 12:00:00 AM"
        \\ann POST /kept/$second {"sure": true}
        \\    -> keep_item ok
        \\bob POST /kept/$other {"sure": true}
        \\    -> keep_item ok
        \\ann GET /kept
        \\    -> list_kept ok
        \\    shows "You keep 2"
        \\    hides "You keep 1"
        \\bob GET /kept
        \\    -> list_kept ok
        \\    shows "You keep 1"
        \\    hides "You keep 2"
        \\cat GET /kept
        \\    -> list_kept ok
        \\    shows "You keep 0"
        \\cat POST /shelf/$other {"drop": true}
        \\    -> drop_item ok
        \\bob GET /kept
        \\    -> list_kept ok
        \\    shows "You keep 1"
        \\let visitor = SELECT name FROM items WHERE id = $other
        \\expect SELECT id = $other, 1.5, name = $visitor, NULL FROM items WHERE name = $visitor
        \\    -> 1, 1.5, 1, null
        \\
    });
    defer dir.deleteFile("tests/kept.test") catch {};

    const both = [_][]const u8{ "tests/items.test", "tests/kept.test" };
    for (0..2) |_| try check_tests_expect(shell, project, &both, 0, .{
        .stdout = "2 tests passed, 14 steps\n",
    });

    try dir.writeFile(.{ .sub_path = "tests/slips.test", .data = 
        \\test: slips that pass
        \\
        \\ann POST /items/$lamp {"nam": "Lamp"}
        \\    -> create_item name_missing
        \\    hides "Added Lamp"
        \\ann POST /items/$lamp {"name": "Lamp"}
        \\    -> create_item ok
        \\    shows "Added Lamp"
        \\expect SELECT count(*) FROM items WHERE id = $lamp
        \\    -> 1
        \\ann POST /items/$lmap {"name": "Lamp"}
        \\    -> create_item ok
        \\
    });
    defer dir.deleteFile("tests/slips.test") catch {};

    try hides_refused(shell, project, dir);
    const all = both ++ [_][]const u8{"tests/slips.test"};
    try check_tests_expect(shell, project, &all, 0, .{ .stdout = "note: tests/slips.test:3: " ++
        "`create_item` never answered `ok` to a request with " ++
        "\"nam\": misspelt, it would be refused too\n" ++
        "note: tests/slips.test:11: `$lmap` is written once, and is a letter from `$lamp`: a " ++
        "name first seen in a request is a new id\n" ++
        "3 tests passed, 18 steps\n" });
}

/// A `hides` whose text no test shows is refused, in the test and in a
/// list it plays, and the same when the test is run by its name; once a
/// file that is not played shows the text, neither is.
fn hides_refused(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    const names = [_][]const u8{ "tests/sold.steps", "tests/sold.test", "tests/shows.test" };
    defer for (names) |name| dir.deleteFile(name) catch {};

    try dir.writeFile(.{ .sub_path = names[0], .data = 
        \\steps: a look at what is there
        \\
        \\they GET /
        \\    -> list_items ok
        \\    hides "Sold out"
        \\
    });
    // The text of a list no test plays is nobody's.
    try check_tests_expect(shell, project, &.{"tests/items.test"}, 0, .{
        .stdout = "1 test passed, 3 steps\n",
    });
    const test_hides =
        \\test: nothing is gone
        \\
        \\ann GET /
        \\    -> list_items ok
        \\    hides "Gone  now"
        \\
    ;
    try dir.writeFile(.{ .sub_path = names[1], .data = test_hides });
    const nothing = "1 of 1 test refused, nothing run\n";
    try check_tests_expect(shell, project, &.{names[1]}, 2, .{ .stdout = nothing, .stderr = 
        \\error[hides_unshown]: a `hides` looks for a text no test shows
        \\ --> tests/sold.test:5:11
        \\  |
        \\4 |     -> list_items ok
        \\5 |     hides "Gone  now"
        \\  |           ^^^^^^^^^^^ no test shows this
        \\
    });
    try dir.writeFile(.{ .sub_path = names[1], .data = test_hides ++ "ann plays sold\n" });
    for ([_][]const u8{
        " --> tests/sold.steps:5:11\n",
        "tests/sold.steps: not run, as this test plays it: tests/sold.test\n",
    }) |said| {
        try check_tests_expect(shell, project, &.{names[1]}, 2, .{
            .stdout = nothing,
            .stderr = said,
        });
    }
    try dir.writeFile(.{ .sub_path = names[2], .data = 
        \\test: a page of what is gone, and of what is sold
        \\
        \\ann GET /
        \\    -> list_items ok
        \\    shows "Lamp: gone now, sold out"
        \\    shows "Gone now. Sold out."
        \\
    });
    try check_tests_expect(shell, project, &.{names[1]}, 0, .{
        .stdout = "1 test passed, 2 steps\n",
    });
}

/// A list of steps is played by whoever a line names, as often as it
/// likes, and leaves nothing behind but the person's cookie and the rows;
/// and what goes wrong in one is shown there, with the line that played it.
fn lists_played(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    // Its `kept` is not the test's; `they` has the cookie of the person.
    try dir.writeFile(.{ .sub_path = "tests/keep.steps", .data = 
        \\steps: something is kept, and is the first
        \\
        \\they POST /kept/$item {"sure": true}
        \\    -> keep_item ok
        \\let kept = SELECT id FROM items WHERE id = $item
        \\expect SELECT count(*) FROM items WHERE id = $kept
        \\    -> 1
        \\they GET /kept
        \\    -> list_kept ok
        \\    shows "You keep 1"
        \\
    });
    defer dir.deleteFile("tests/keep.steps") catch {};

    try dir.writeFile(.{ .sub_path = "tests/two.test", .data = 
        \\test: two people keep one each
        \\
        \\let kept = SELECT 'the test''s'
        \\ann plays keep {"item": "$ours"}
        \\bob plays keep {"item": "$theirs"}
        \\expect SELECT $kept, count(*) FROM items WHERE id IN ($ours, $theirs)
        \\    -> "the test's", 2
        \\
    });
    defer dir.deleteFile("tests/two.test") catch {};

    // Counted as if they were written out.
    try check_tests_expect(shell, project, &.{"tests/two.test"}, 0, .{
        .stdout = "1 test passed, 10 steps\n",
    });

    try dir.writeFile(.{ .sub_path = "tests/twice.test", .data = 
        \\test: one person keeps two
        \\
        \\ann plays keep {"item": "$ours"}
        \\ann plays keep {"item": "$second"}
        \\
    });
    defer dir.deleteFile("tests/twice.test") catch {};

    try dir.writeFile(.{ .sub_path = "tests/wrote.test", .data = 
        \\test: what a list wrote
        \\
        \\ann plays keep {"item": "$ours"}
        \\expect SELECT count(*) FROM items
        \\    -> 2
        \\
    });
    defer dir.deleteFile("tests/wrote.test") catch {};

    try check_tests_expect(shell, project, &.{"tests/twice.test"}, 1, .{ .stdout = 
        \\failed: one person keeps two
        \\  --> tests/keep.steps:10:11
        \\   |
        \\ 8 | they GET /kept
        \\ 9 |     -> list_kept ok
        \\10 |     shows "You keep 1"
        \\   |           ^^^^^^^^^^^^ the page does not say it
        \\   |
        \\   = played: tests/twice.test:4: ann plays keep {"item": "$second"}
        \\   = page: You keep 2
        \\
        \\1 of 1 test failed
        \\
    });

    try shell.pushd(project);
    defer shell.popd();

    const wrote = try shell.exec_raw("{cli} check tests/wrote.test", .{
        .cli = project_tests.cli_exe,
    });
    errdefer std.debug.print("{s}\n{s}\n", .{ wrote.stdout, wrote.stderr });
    for ([_][]const u8{
        "\n --> tests/wrote.test:5:8\n",
        "\n  = wrote: tests/keep.steps:3, played at tests/wrote.test:3, was the last to write " ++
            "what this reads:\n      INSERT INTO items (id, name, created_at) VALUES ($ours, ",
    }) |text| try std.testing.expect(std.mem.indexOf(u8, wrote.stdout, text) != null);
}

const unplayed_make = "note: tests/make.steps:1: no test plays `make`: `ann plays make` does, " ++
    "and a list nobody needs is deleted\n";

/// A list that is wrong is refused once, however many tests play it, and
/// none of them is run; one that nobody plays is said.
fn lists_refused(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    try dir.writeFile(.{ .sub_path = "tests/make.steps", .data = 
        \\steps: an item is made
        \\
        \\they POST /items/$item {"name": "$name"}
        \\    -> create_item ok
        \\
    });
    defer dir.deleteFile("tests/make.steps") catch {};
    // Of the tests that are named, nobody asked.
    try check_expect(shell, project, 0, .{
        .stdout = unplayed_make ++ "1 test passed, 3 steps\n" ++
            "6400 random requests in 32 runs: nothing went wrong\n",
    });
    try check_tests_expect(shell, project, &.{"tests/items.test"}, 0, .{
        .stdout = "1 test passed, 3 steps\n",
    });

    try lists_audit(shell, project, dir);

    try dir.writeFile(.{ .sub_path = "tests/made.test", .data = 
        \\test: a list that is not there, a value short, and one too many
        \\
        \\ann plays maek {"item": "$lamp", "name": "Lamp"}
        \\ann plays make {"item": "$lamp"}
        \\ann plays make {"item": "$lamp", "name": "Lamp", "price": 5}
        \\
    });
    defer dir.deleteFile("tests/made.test") catch {};

    try lists_refused_expect(shell, project, &.{
        " --> tests/made.test:3:11\n",
        "= help: did you mean `make`? The project's lists: make\n",
        "error[list_value_missing]",
        " --> tests/made.test:4:11\n",
        "error[list_value_unused]",
        " --> tests/made.test:5:51\n",
    });

    try dir.writeFile(.{ .sub_path = "tests/make.steps", .data = 
        \\steps: an item is made
        \\
        \\they POST /items/$item {"name": "$name"}
        \\    -> create_item made
        \\
    });
    try lists_refused_expect(shell, project, &.{
        "error[status_never]",
        " --> tests/make.steps:4:20\n",
        "tests/make.steps: not run, as this test plays it: tests/made.test\n",
    });
}

/// `tests/made.test` is refused, with each of these said.
fn lists_refused_expect(
    shell: *Shell,
    project: []const u8,
    said: []const []const u8,
) !void {
    try shell.pushd(project);
    defer shell.popd();

    const result = try shell.exec_raw("{cli} check tests/made.test", .{
        .cli = project_tests.cli_exe,
    });
    errdefer std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 2 }, result.term);
    try std.testing.expectEqualStrings(
        "1 of 1 test refused, nothing run\n",
        try units_left_out(result.stdout, units_named),
    );
    for (said) |text| try std.testing.expect(std.mem.indexOf(u8, result.stderr, text) != null);
}

/// What only a list reaches is said of the list, once, and not of each
/// test that plays it. What a test reaches itself is said of the test.
fn lists_audit(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    const arena = shell.arena.allocator();
    try dir.writeFile(.{ .sub_path = "tests/slip.steps", .data = 
        \\steps: a name is forgotten, then given
        \\
        \\they POST /items/$item {"name": ""}
        \\    -> create_item name_missing
        \\they POST /items/$item {"name": "Lamp"}
        \\    -> create_item ok
        \\
    });
    defer dir.deleteFile("tests/slip.steps") catch {};

    const names = [_][]const u8{ "tests/slip_a.test", "tests/slip_b.test" };
    for (names) |name| try dir.writeFile(.{ .sub_path = name, .data = 
        \\test: a slip is put right
        \\
        \\ann plays slip {"item": "$lamp"}
        \\
    });
    defer for (names) |name| dir.deleteFile(name) catch {};

    try check_expect(shell, project, 0, .{ .stderr = audit_new, .stdout = unplayed_make ++
        "3 tests passed, 7 steps\n6400 random requests in 32 runs: nothing went wrong\n" });
    const audit = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    var found: u32 = 0;
    var lines = std.mem.splitScalar(u8, audit, '\n');
    while (lines.next()) |line| {
        const tested = for ([_][2][]const u8{
            .{ " create_item name_missing ", "reached by slip.steps, once" },
            .{ " create_item ok ", "reached by items.test, slip.steps" },
        }) |rule| {
            if (std.mem.indexOf(u8, line, rule[0]) != null) break rule[1];
        } else continue;
        try std.testing.expect(std.mem.endsWith(u8, line, tested));
        found += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), found);
}

/// Every way a step fails, each on its line and with what was found; and
/// one that fails stops no other.
pub fn tests_failing(
    shell: *Shell,
    project: []const u8,
    dir: std.fs.Dir,
    comptime cases: []const Failing,
) !void {
    const arena = shell.arena.allocator();
    var expected: std.ArrayListUnmanaged(u8) = .empty;
    for (cases, 0..) |case, index| {
        const name = try shell.fmt("tests/f{d:0>2}.test", .{index});
        try dir.writeFile(.{ .sub_path = name, .data = case.written });
        const shown = try std.mem.replaceOwned(u8, arena, case.shown, "{file}", name);
        try expected.appendSlice(arena, shown);
        try expected.appendSlice(arena, "\n");
    }
    defer for (0..cases.len) |index| {
        dir.deleteFile(shell.fmt("tests/f{d:0>2}.test", .{index}) catch unreachable) catch {};
    };

    try expected.writer(arena).print("{d} of {d} tests failed\n", .{
        cases.len, cases.len + 1,
    });
    try check_expect(shell, project, 1, .{ .stdout = expected.items });
    // Another process, another time: the same to the byte.
    try shell.pushd(project);
    defer shell.popd();

    const cli = project_tests.cli_exe;
    const first = try shell.exec_raw("{cli} check", .{ .cli = cli });
    const second = try shell.exec_raw("{cli} check", .{ .cli = cli });
    try std.testing.expectEqualStrings(first.stdout, second.stdout);

    // The command a failure ends with runs that call again, in a project
    // no server was built for.
    const again = "again: kissly replay ";
    const start = std.mem.indexOf(u8, first.stdout, again).? + again.len;
    const line = first.stdout[start..std.mem.indexOfScalarPos(u8, first.stdout, start, '\n').?];
    var words = std.mem.splitScalar(u8, line, ' ');
    const replayed = try shell.exec_raw("{cli} replay {db} {reference}", .{
        .cli = cli,
        .db = words.next().?,
        .reference = words.next().?,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .Exited = 0 }, replayed.term);
    try std.testing.expect(std.mem.indexOf(u8, replayed.stdout, "byte for byte") != null);
}

pub const Failing = struct { written: []const u8, shown: []const u8 };

const failing = [_]Failing{
    .{
        .written =
        \\test: a wrong status
        \\
        \\ann POST /items/$item {"name": ""}
        \\    -> create_item ok
        \\    shows "Added"
        \\
        ,
        .shown =
        \\failed: a wrong status
        \\ --> {file}:4:20
        \\  |
        \\3 | ann POST /items/$item {"name": ""}
        \\4 |     -> create_item ok
        \\  |                    ^^ it answered `name_missing`
        \\  |
        \\  = page: { message : Give the item a name. }
        \\
        ,
    },
    .{
        .written =
        \\test: hides what the page says
        \\
        \\ann POST /items/$item {"name": "Lamp"}
        \\    -> create_item ok
        \\ann GET /
        \\    -> list_items ok
        \\    shows "Lamp"
        \\    hides "No items yet."
        \\    hides "Items"
        \\ann GET /
        \\    -> list_items ok
        \\    shows "Items No items yet."
        \\
        ,
        .shown =
        \\failed: hides what the page says
        \\ --> {file}:9:11
        \\  |
        \\5 | ann GET /
        \\6 |     -> list_items ok
        \\7 |     shows "Lamp"
        \\8 |     hides "No items yet."
        \\9 |     hides "Items"
        \\  |           ^^^^^^^ the page says it
        \\  |
        \\  = page:
        \\      Items
        \\      Items
        \\      Name
        \\      Add
        \\      Lamp
        \\
        ,
    },
    .{
        .written =
        \\test: shows what the page does not say
        \\
        \\ann GET /
        \\    -> list_items ok
        \\    shows "Lamp"
        \\
        ,
        .shown =
        \\failed: shows what the page does not say
        \\ --> {file}:5:11
        \\  |
        \\3 | ann GET /
        \\4 |     -> list_items ok
        \\5 |     shows "Lamp"
        \\  |           ^^^^^^ the page does not say it
        \\  |
        \\  = page:
        \\      Items
        \\      Items
        \\      Name
        \\      Add
        \\      No items yet.
        \\
        ,
    },
    .{
        .written =
        \\test: another first row
        \\
        \\ann POST /items/$b {"name": "Bed"}
        \\    -> create_item ok
        \\ann POST /items/$a {"name": "Arc"}
        \\    -> create_item ok
        \\expect SELECT name, length(name) FROM items ORDER BY name
        \\    -> Arc, 4
        \\    -> Bed, 3
        \\
        ,
        .shown =
        \\failed: another first row
        \\ --> {file}:8:8
        \\  |
        \\7 | expect SELECT name, length(name) FROM items ORDER BY name
        \\8 |     -> Arc, 4
        \\  |        ^^^^^^ the row holds Arc, 3
        \\  |
        \\  = wrote: line 5 was the last to write what this reads:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($a, 'Arc', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: another second row
        \\
        \\ann POST /items/$b {"name": "Bed"}
        \\    -> create_item ok
        \\ann POST /items/$a {"name": "Arc"}
        \\    -> create_item ok
        \\ann GET /
        \\    -> list_items ok
        \\expect SELECT name, length(name) FROM items ORDER BY name
        \\    -> Arc, 3
        \\    -> Bed, 4
        \\
        ,
        .shown =
        \\failed: another second row
        \\  --> {file}:11:8
        \\   |
        \\ 9 | expect SELECT name, length(name) FROM items ORDER BY name
        \\10 |     -> Arc, 3
        \\11 |     -> Bed, 4
        \\   |        ^^^^^^ the row holds Bed, 3
        \\   |
        \\   = wrote: line 5 was the last to write what this reads:
        \\       INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($a, 'Arc', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: a row too many
        \\
        \\ann POST /items/$b {"name": "Bed"}
        \\    -> create_item ok
        \\ann POST /items/$a {"name": "Arc"}
        \\    -> create_item ok
        \\expect SELECT name FROM items ORDER BY name
        \\    -> Arc
        \\
        ,
        .shown =
        \\failed: a row too many
        \\ --> {file}:7:8
        \\  |
        \\7 | expect SELECT name FROM items ORDER BY name
        \\  |        ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ 2 rows are found, 1 expected: the next holds Bed
        \\  |
        \\  = wrote: line 5 was the last to write what this reads:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($a, 'Arc', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: a row too few
        \\
        \\ann POST /items/$b {"name": "Bed"}
        \\    -> create_item ok
        \\expect SELECT id, name FROM items ORDER BY name
        \\    -> 0, Bed
        \\
        ,
        .shown =
        \\failed: a row too few
        \\ --> {file}:6:8
        \\  |
        \\5 | expect SELECT id, name FROM items ORDER BY name
        \\6 |     -> 0, Bed
        \\  |        ^^^^^^ the row holds "5c9aed15d449afa3ec6758c9d6ceca88" ($b), Bed
        \\  |
        \\  = wrote: line 3 was the last to write what this reads:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($b, 'Bed', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: a row that is not there
        \\
        \\ann POST /items/$b {"name": "Bed"}
        \\    -> create_item ok
        \\expect SELECT name FROM items ORDER BY name
        \\    -> Bed
        \\    -> Cot
        \\
        ,
        .shown =
        \\failed: a row that is not there
        \\ --> {file}:7:8
        \\  |
        \\5 | expect SELECT name FROM items ORDER BY name
        \\6 |     -> Bed
        \\7 |     -> Cot
        \\  |        ^^^ 1 row is found, and no more
        \\  |
        \\  = wrote: line 3 was the last to write what this reads:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($b, 'Bed', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: no row
        \\
        \\expect SELECT name FROM items
        \\    -> Bed
        \\
        ,
        .shown =
        \\failed: no row
        \\ --> {file}:4:8
        \\  |
        \\3 | expect SELECT name FROM items
        \\4 |     -> Bed
        \\  |        ^^^ no row is found
        \\  |
        \\  = wrote: nothing in this test has written what this reads
        \\
        ,
    },
    .{
        .written =
        \\test: a text is not a number
        \\
        \\ann POST /items/$five {"name": "5"}
        \\    -> create_item ok
        \\expect SELECT name FROM items
        \\    -> 5
        \\
        ,
        .shown =
        \\failed: a text is not a number
        \\ --> {file}:6:8
        \\  |
        \\5 | expect SELECT name FROM items
        \\6 |     -> 5
        \\  |        ^ the row holds "5"
        \\  |
        \\  = wrote: line 3 was the last to write what this reads:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($five, '5', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: a blob
        \\
        \\expect SELECT x'0102'
        \\    -> 1
        \\
        ,
        .shown =
        \\failed: a blob
        \\ --> {file}:4:8
        \\  |
        \\3 | expect SELECT x'0102'
        \\4 |     -> 1
        \\  |        ^ the row holds a blob of 2 bytes, which a row cannot say: select `hex(...)` of it
        \\  |
        \\
        ,
    },
    .{
        .written =
        \\test: let of no row
        \\
        \\let name = SELECT name FROM items
        \\
        ,
        .shown =
        \\failed: let of no row
        \\ --> {file}:3:12
        \\  |
        \\3 | let name = SELECT name FROM items
        \\  |            ^^^^^^^^^^^^^^^^^^^^^^ no row is found: `let` takes the value of one
        \\  |
        \\  = wrote: nothing in this test has written what this reads
        \\
        ,
    },
    .{
        .written =
        \\test: let of two rows
        \\
        \\ann POST /items/$b {"name": "Bed"}
        \\    -> create_item ok
        \\ann POST /items/$a {"name": "Arc"}
        \\    -> create_item ok
        \\let name = SELECT name FROM items
        \\
        ,
        .shown =
        \\failed: let of two rows
        \\ --> {file}:7:12
        \\  |
        \\7 | let name = SELECT name FROM items
        \\  |            ^^^^^^^^^^^^^^^^^^^^^^ more than one row is found: `let` takes the value of one
        \\  |
        \\  = wrote: line 5 was the last to write what this reads:
        \\      INSERT OR IGNORE INTO items (id, name, created_at) VALUES ($a, 'Arc', 1767225600000)
        \\
        ,
    },
    .{
        .written =
        \\test: let of null
        \\
        \\let last = SELECT max(name) FROM items
        \\
        ,
        .shown =
        \\failed: let of null
        \\ --> {file}:3:12
        \\  |
        \\3 | let last = SELECT max(name) FROM items
        \\  |            ^^^^^^^^^^^^^^^^^^^^^^^^^^^ the value is null, which is equal to nothing
        \\  |
        \\  = wrote: nothing in this test has written what this reads
        \\
        ,
    },
    .{
        .written =
        \\test: SQL that fails as it runs
        \\
        \\expect SELECT abs(-9223372036854775807 - 1)
        \\    -> 1
        \\
        ,
        .shown =
        \\failed: SQL that fails as it runs
        \\ --> {file}:3:8
        \\  |
        \\3 | expect SELECT abs(-9223372036854775807 - 1)
        \\  |        ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ integer overflow
        \\  |
        \\
        ,
    },
    .{
        .written =
        \\test: SQL with no end
        \\
        \\expect SELECT max(i) FROM (WITH n(i) AS (SELECT 1 UNION ALL SELECT i FROM n) SELECT i FROM n)
        \\    -> 1
        \\
        ,
        .shown = 
        \\failed: SQL with no end
        \\ --> {file}:3:8
        \\  |
        \\3 | expect SELECT max(i) FROM (WITH n(i) AS (SELECT 1 UNION ALL SELECT i FROM n) SELECT i FROM n)
        \\
    ++
        "  |        ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^" ++
        "^^^^^^^^^^^^^^^^^^^^^^^^^^^ stopped: it runs on and on\n" ++
        \\  |
        \\
        ,
    },
    .{
        .written =
        \\test: a route that refuses
        \\
        \\ann POST /kept/$item {"shure": true}
        \\    -> keep_item ok
        \\
        ,
        .shown = 
        \\failed: a route that refuses
        \\ --> {file}:4:8
        \\  |
        \\3 | ann POST /kept/$item {"shure": true}
        \\4 |     -> keep_item ok
        \\  |        ^^^^^^^^^ no action took it
        \\  |
        \\
    ++
        "  = keep_item: its route returned null: the page sent the wrong shape, or a rule " ++
        "about typed input belongs in the handle\n" ++
        \\
        ,
    },
    .{
        .written =
        \\test: a write the schema refuses
        \\
        \\ann POST /kept/$item {"sure": true}
        \\    -> keep_item ok
        \\bob POST /kept/$item {"sure": true}
        \\    -> keep_item ok
        \\
        ,
        .shown = 
        \\failed: a write the schema refuses
        \\ --> {file}:6:18
        \\  |
        \\5 | bob POST /kept/$item {"sure": true}
        \\6 |     -> keep_item ok
        \\
    ++
        "  |                  ^^ `keep_item` gave no status: a rule of the " ++
        "table refused a write, and nothing of it is saved\n" ++
        \\  |
        \\
    ++
        "  = keep_item: UNIQUE constraint failed: items.id, in write 1: INSERT " ++
        "INTO items (id, name, created_at) VALUES (?1, ?2, ?3) (at src/keep_item.ts:19:3)\n" ++
        \\
        ,
    },
    // The handler answered `ok`; a promise it left failed.
    .{
        .written =
        \\test: a promise nobody waits for
        \\
        \\ann POST /kept/$item {"sure": true, "left": true}
        \\    -> keep_item ok
        \\
        ,
        .shown = 
        \\failed: a promise nobody waits for
        \\ --> {file}:4:18
        \\  |
        \\3 | ann POST /kept/$item {"sure": true, "left": true}
        \\4 |     -> keep_item ok
        \\  |                  ^^ `keep_item` gave no status: it stopped with an error
        \\  |
        \\
    ++
        "  = keep_item: [action] .keep_item: a promise failed that nobody waits for: no card " ++
        "(at src/keep_item.ts:18:42)\n" ++
        \\
        ,
    },
    .{
        .written =
        \\test: a handler that ends its process
        \\
        \\ann POST /kept/$item {"sure": true, "exit": true}
        \\    -> keep_item ok
        \\expect SELECT 1
        \\    -> 2
        \\
        ,
        .shown = 
        \\failed: a handler that ends its process
        \\ --> {file}:4:8
        \\  |
        \\3 | ann POST /kept/$item {"sure": true, "exit": true}
        \\4 |     -> keep_item ok
        \\  |        ^^^^^^^^^ a handler ended the process it runs in
        \\  |
        \\
    ++
        "  = note: `keep_item` ran: `process.exit`, or a callback of its own that threw; " ++
        "what the handlers print is not shown here, and `kissly dev` shows it\n" ++
        \\
        ,
    },
    .{
        .written =
        \\test: a path too long
        \\
        \\let long = SELECT hex(zeroblob(3000))
        \\ann GET /kept?name=$long
        \\    -> list_kept ok
        \\
        ,
        .shown =
        \\failed: a path too long
        \\ --> {file}:4:9
        \\  |
        \\4 | ann GET /kept?name=$long
        \\  |         ^^^^^^^^^^^^^^^^ longer than the server reads, with the values of its `$names`
        \\  |
        \\
        ,
    },
    .{
        .written =
        \\test: data too long
        \\
        \\let long = SELECT hex(zeroblob(40000))
        \\ann POST /items/$item {"name": "$long"}
        \\    -> create_item name_too_long
        \\
        ,
        .shown = 
        \\failed: data too long
        \\ --> {file}:4:23
        \\  |
        \\4 | ann POST /items/$item {"name": "$long"}
        \\
    ++
        "  |                       ^^^^^^^^^^^^^^^^^ longer than the server rea" ++
        "ds, with the values of its `$names`\n" ++
        \\  |
        \\
        ,
    },
    .{
        .written =
        \\test: another action on the path
        \\
        \\let shelf = SELECT 'kept'
        \\ann POST /$shelf/$item {"sure": true}
        \\    -> drop_item ok
        \\
        ,
        .shown = 
        \\failed: another action on the path
        \\ --> {file}:5:8
        \\  |
        \\4 | ann POST /$shelf/$item {"sure": true}
        \\5 |     -> drop_item ok
        \\  |        ^^^^^^^^^ `keep_item` answered: ok
        \\  |
        \\
    ++
        "  = note: with the values of its `$names`, this address is `keep_item`" ++
        "'s\n" ++
        \\  = page: Kept at 1/1/2026, 12:00:00 AM
        \\  = this step wrote:
        \\
    ++
        "      INSERT INTO items (id, name, created_at) VALUES ($item, '61da6f3" ++
        "dc380d50753175d61490b23df', 1767225600000)\n" ++
        \\
        ,
    },
};

/// Workers' ends, the clock and crons: what a test says of them, twice
/// the same, and each way such a step fails.
fn tests_workers(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    const handlers = [_][2][]const u8{
        .{ "src/ask.ts", ask_handlers },
        .{ "src/answer.ts", answer_handlers },
        .{ "src/count.ts", count_handlers },
    };
    for (handlers) |file| try dir.writeFile(.{ .sub_path = file[0], .data = file[1] });
    defer for (handlers) |file| dir.deleteFile(file[0]) catch {};

    try dir.writeFile(.{ .sub_path = "tests/time.test", .data = time_test });
    const both = [_][]const u8{ "tests/items.test", "tests/time.test" };
    for (0..2) |_| try check_tests_expect(shell, project, &both, 0, .{
        .stdout = "2 tests passed, 27 steps\n",
    });
    try dir.deleteFile("tests/time.test");
    const list = "tests/asked.steps";
    try dir.writeFile(.{ .sub_path = list, .data = asked_steps });
    try tests_failing(shell, project, dir, &failing_workers);

    // The lines the first of them was shown, pasted where it was told.
    const arena = shell.arena.allocator();
    try dir.writeFile(.{ .sub_path = list, .data = try replaced(
        arena,
        asked_steps,
        "ends no answer\n",
        "ends no answer\n    given {\"key\": \"$id\", \"why\": \"list\"}\n",
    ) });
    const two_said = try replaced(arena, asked_test, "}\n    -> ok\n", "}\n    given {}\n" ++
        "    -> ok\n");
    try dir.writeFile(.{ .sub_path = "tests/asked.test", .data = try replaced(
        arena,
        two_said,
        "ends timed out\n",
        "ends timed out\n    given {\"key\": \"$one\", \"pence\": 1000}\n",
    ) });
    try check_tests_expect(shell, project, &.{"tests/asked.test"}, 0, .{
        .stdout = "1 test passed, 8 steps\n",
    });
}

/// The end of a test, and the workers that still run then. One that the
/// clock asked for, by a cron's run or by the action of a worker that
/// timed out while time passed, fails nothing and is in the list of the
/// rules. One that a step asked for, by the action its end of a worker
/// ran too, fails the test.
fn tests_left(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    const arena = shell.arena.allocator();
    for ([_][2][]const u8{
        .{ "src/ask.ts", ask_handlers },
        .{ "src/answer.ts", answer_handlers },
        .{ "src/sweep.ts", sweep_handlers },
    }) |file| try dir.writeFile(.{ .sub_path = file[0], .data = file[1] });

    try dir.writeFile(.{ .sub_path = "tests/left_step.test", .data = left_step_test });
    try check_tests_expect(shell, project, &.{"tests/left_step.test"}, 1, .{
        .stdout = left_step_shown,
    });
    try dir.deleteFile("tests/left_step.test");

    const tests = [_][2][]const u8{
        .{ "tests/left_cron.test", left_cron_test },
        .{ "tests/left_again.test", left_again_test },
    };
    for (tests) |file| try dir.writeFile(.{ .sub_path = file[0], .data = file[1] });
    defer for (tests) |file| dir.deleteFile(file[0]) catch {};

    try check_tests_expect(shell, project, &.{ tests[0][0], tests[1][0] }, 0, .{
        .stdout = "2 tests passed, 8 steps\n",
    });

    try shell.pushd(project);
    defer shell.popd();

    shell.cwd.deleteFile("audit.txt") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    _ = try audit_run(shell, 0, &.{});
    const audit = try dir.readFileAlloc(arena, "audit.txt", 1 << 20);
    var found: u32 = 0;
    var lines = std.mem.splitScalar(u8, audit, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, " left running ") == null) continue;
        try std.testing.expect(std.mem.startsWith(u8, line, "rule "));
        try std.testing.expect(std.mem.indexOf(u8, line, " answer left running  src/") != null);
        const tested = "at the end of left_again.test, left_cron.test";
        try std.testing.expect(std.mem.endsWith(u8, line, tested));
        found += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), found);
}

/// A cron that asks for a worker, whose failure action asks once more.
const sweep_handlers =
    \\import type { HandleContext, WriteDb } from "kissly";
    \\import { worker } from "kissly";
    \\
    \\// [cron] .sweep
    \\// every 1m
    \\
    \\// [prefetch] .sweep
    \\export function sweep_prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .sweep
    \\export function sweep(ctx: HandleContext, db: WriteDb): string {
    \\  const id = ctx.random.id("swept");
    \\  db.execute(
    \\    "INSERT INTO items (id, name, created_at) VALUES (?1, 'swept', ?2)",
    \\    [id, ctx.now], { rows: 1 },
    \\  );
    \\  worker.answer(id, { again: true });
    \\  return "ok";
    \\}
    \\
;
const left_cron_test =
    \\test: a cron's worker runs at the end
    \\
    \\at 2026-12-26 10:00
    \\ann POST /asks/$mine {}
    \\    -> ask ok
    \\answer $mine ends threw
    \\    given {}
    \\    -> answer_failed ok
    \\after 1m
    \\expect SELECT count(*) FROM items WHERE name = 'swept'
    \\    -> 1
    \\
;
const left_again_test =
    \\test: what a worker that timed out asked for runs at the end
    \\
    \\at 2026-12-26 10:00
    \\after 91s
    \\expect SELECT name FROM items
    \\    -> no_answer
    \\
;
const left_step_test =
    \\test: what the end a step gave asked for is the step's
    \\
    \\at 2026-12-26 10:00
    \\after 1m
    \\ann POST /asks/$one {"again": true}
    \\    -> ask ok
    \\answer $one ends threw
    \\    given {"again": true}
    \\    -> answer_failed ok
    \\
;
const left_step_shown =
    \\failed: what the end a step gave asked for is the step's
    \\ --> tests/left_step.test:7:1
    \\  |
    \\7 | answer $one ends threw
    \\  | ^^^^^^^^^^^^^^^^^^^^^^ `answer $one` still runs at the end of the test
    \\  |
    \\  = note:
    \\      say how it ends, one of:
    \\      answer $one ends answered {...}
    \\      answer $one ends threw   (or: timed out, no answer), which runs answer_failed
    \\      under it, `given {...}`: what your rule says the worker was told; then its `->`
    \\      running here: answer ba16b4838e9963bcb57b945cdf972f14, answer $one
    \\
    \\1 of 1 test failed
    \\
;

/// A worker, the action that asks for it and those it runs, and a cron.
pub const ask_handlers =
    \\import type { RouteRequest, HandleContext, WriteDb, RenderContext, Page } from "kissly";
    \\import { worker } from "kissly";
    \\
    \\// [route] .ask
    \\// match POST /asks/:id
    \\export function route(req: RouteRequest) {
    \\  return { id: req.params.id, data: { told: JSON.parse(req.body) } };
    \\}
    \\
    \\// [prefetch] .ask
    \\export function prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .ask
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute(
    \\
++
    "    \"INSERT OR IGNORE INTO items (id, name, created_at) VALUES (?1, 'a" ++
    "sked', ?2)\", [ctx.id, ctx.now],\n" ++
    \\    { rows: "any" });
    \\  worker.answer(ctx.id, ctx.data.told);
    \\  return "ok";
    \\}
    \\
    \\// [render] .ask
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html("<p>Asked</p>", {});
    \\}
    \\
;
pub const answer_handlers =
    \\import type { WorkerContext, HandleContext, WriteDb, WorkerFailure } from "kissly";
    \\import { action, worker } from "kissly";
    \\
    \\// [worker] .answer
    \\// timeout 30s
    \\// failed .answer_failed
    \\export async function answer(ctx: WorkerContext<{}>) {
    \\  action.answered(ctx.id, { text: "never run by a test" });
    \\}
    \\
    \\// [prefetch] .answered
    \\export function answered_prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .answered
    \\export function answered(ctx: HandleContext, db: WriteDb): string {
    \\  if (ctx.data.text === "boom") throw new Error("boom");
    \\  if (ctx.data.text === "") return "empty";
    \\  db.execute("UPDATE items SET name = ?2 WHERE id = ?1", [ctx.id, ctx.data.text], { rows: 1 });
    \\  return "ok";
    \\}
    \\
    \\// [prefetch] .answer_failed
    \\export function answer_failed_prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .answer_failed
    \\export function answer_failed(ctx: HandleContext, db: WriteDb): string {
    \\  const failure = ctx.data as WorkerFailure<{}, {}>;
    \\  db.execute("UPDATE items SET name = ?2 WHERE id = ?1", [ctx.id, failure.ended], { rows: 1 });
    \\  if (failure.data.again) worker.answer(ctx.id, {});
    \\  return "ok";
    \\}
    \\
;
pub const count_handlers =
    \\import type { HandleContext, WriteDb } from "kissly";
    \\
    \\// [cron] .count
    \\// every 1m
    \\
    \\// [prefetch] .count
    \\export function count_prefetch() {
    \\  return {};
    \\}
    \\
    \\// [handle] .count
    \\export function count(ctx: HandleContext, db: WriteDb): string {
    \\  if (new Date(ctx.now).getUTCHours() === 13) throw new Error("not at one");
    \\  db.execute(
    \\    "INSERT INTO items (id, name, created_at) VALUES (?1, 'counted', ?2)",
    \\    [ctx.random.id("item"), ctx.now], { rows: 1 },
    \\  );
    \\  return "ok";
    \\}
    \\
;
pub const time_test =
    \\test: time passes only when it is let, and what falls due runs then
    \\
    \\at 2026-12-26 10:00
    \\ann POST /asks/$slow {}
    \\    -> ask ok
    \\expect SELECT created_at / 1000 = unixepoch('2026-12-26 10:00') FROM items WHERE id = $slow
    \\    -> 1
    \\after 29s
    \\ann POST /asks/$next {}
    \\    -> ask ok
    \\expect SELECT count(*) FROM items WHERE name = 'counted'
    \\    -> 0
    \\answer $slow ends timed out
    \\    given {}
    \\    -> answer_failed ok
    \\expect SELECT name FROM items WHERE id = $slow
    \\    -> no_answer
    \\answer $next ends timed out
    \\    given {}
    \\    -> answer_failed ok
    \\after 1s
    \\expect SELECT created_at / 1000 - unixepoch('2026-12-26 10:00') FROM items WHERE name = 'counted'
    \\    -> 60
    \\at 2026-12-26 10:10
    \\
++
    "expect SELECT count(*), max(created_at) / 1000 - unixepoch('2026-12-26" ++
    " 10:00') FROM items WHERE name = 'counted'\n" ++
    \\    -> 10, 600
    \\ann POST /asks/$left {"to": "$gone", "items": [{"n": 1, "of": "$left"}, 2.5], "note": null}
    \\    -> ask ok
    \\ann POST /asks/$gone {"n": 5, "text": "5"}
    \\    -> ask ok
    \\answer $gone ends no answer
    \\    given {"text": "5", "n": 5}
    \\    -> answer_failed ok
    \\answer $left ends threw
    \\    given {"note": null, "items": [{"of": "$left", "n": 1}, 2.5], "to": "$gone"}
    \\    -> answer_failed ok
    \\expect SELECT name FROM items WHERE id IN ($left, $gone, $next) ORDER BY name
    \\    -> no_answer
    \\    -> no_answer
    \\    -> threw
    \\ann POST /asks/$left {}
    \\    -> ask ok
    \\answer $left ends answered {"text": "$gone"}
    \\    given {}
    \\    -> ok
    \\expect SELECT name = $gone FROM items WHERE id = $left
    \\    -> 1
    \\ann POST /asks/$left {}
    \\    -> ask ok
    \\after 1h
    \\expect SELECT name FROM items WHERE id = $left
    \\    -> no_answer
    \\
;

/// The cron is every minute: 20 seconds late it runs at 80 seconds, and
/// the next a minute after that, so it stays behind. A second line for
/// a run that has not come takes the first one's place.
const late_test =
    \\test: a cron runs late when a step says so, and the ones after it stay behind
    \\
    \\at 2026-12-26 10:00
    \\count runs 20s late
    \\after 1m
    \\expect SELECT count(*) FROM items WHERE name = 'counted'
    \\    -> 0
    \\after 19s
    \\expect SELECT count(*) FROM items WHERE name = 'counted'
    \\    -> 0
    \\after 1s
    \\expect SELECT created_at / 1000 - unixepoch('2026-12-26 10:00') FROM items WHERE name = 'counted'
    \\    -> 80
    \\after 59s
    \\expect SELECT count(*) FROM items WHERE name = 'counted'
    \\    -> 1
    \\after 1s
    \\expect SELECT max(created_at) / 1000 - unixepoch('2026-12-26 10:00') FROM items
    \\    -> 140
    \\count runs 5m late
    \\count runs 10s late
    \\after 69s
    \\expect SELECT count(*) FROM items WHERE name = 'counted'
    \\    -> 2
    \\after 1s
    \\expect SELECT max(created_at) / 1000 - unixepoch('2026-12-26 10:00') FROM items
    \\    -> 210
    \\count runs 5m late
    \\after 359s
    \\expect SELECT count(*) FROM items WHERE name = 'counted'
    \\    -> 3
    \\after 1s
    \\expect SELECT max(created_at) / 1000 - unixepoch('2026-12-26 10:00') FROM items
    \\    -> 570
    \\
;
const late_line = "count runs 20s late\n";

/// The first line in the place of the test's, and what the refusal says.
const late_refused = [_][]const []const u8{
    &.{
        "counts runs 20s late\n",
        "error[cron_unknown]: a step makes a cron late that the project does not have\n",
        " --> tests/late.test:4:1\n",
        "^^^^^^ not a cron\n",
        "the project's crons: count\n",
    },
    &.{
        "ask runs 20s late\n",
        "error[cron_unknown]",
        "^^^ not a cron\n",
    },
    &.{
        "count runs 6m late\n",
        "error[late_range]: a step makes a cron later than a server does\n",
        " --> tests/late.test:4:12\n",
        "more than 5m",
        "`count` is `// every 1m`: write at most `count runs 5m late`",
    },
    &.{
        "count runs late\n",
        "error[time_form]",
        " --> tests/late.test:4:12\n",
        "no time before it",
        "`end_overdue runs 20s late`, a number and `s`, `m` or `h`",
    },
    &.{
        "count runs 20s\n",
        "error[time_form]",
        "no `late`",
    },
    &.{
        "count runs 0s late\n",
        "error[time_form]",
        "not a length of time",
    },
    &.{
        "count runs 25h late\n",
        "error[limit]",
        "a cron runs at most 24h late",
    },
};

/// The steps that ask for the worker `count` times, each for an id of
/// its own: `$i1` and on.
fn asks(comptime count: u8) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (1..count + 1) |number| {
            text = text ++ std.fmt.comptimePrint(
                "ann POST /asks/$i{d} {{}}\n    -> ask ok\n",
                .{number},
            );
        }
        return text;
    }
}

/// A list whose worker's end, and a test whose own, do not say what the
/// workers were told.
const asked_steps =
    \\steps: a question is asked, and gets no answer
    \\
    \\they POST /asks/$id {"key": "$id", "why": "list"}
    \\    -> ask ok
    \\answer $id ends no answer
    \\    -> answer_failed ok
    \\
;
const asked_test =
    \\test: what workers were told is not said
    \\
    \\ann POST /asks/$one {"key": "$one", "pence": 1000}
    \\    -> ask ok
    \\ann POST /asks/$two {}
    \\    -> ask ok
    \\answer $two ends answered {"text": "yes"}
    \\    -> ok
    \\ann plays asked {"id": "$three"}
    \\bob plays asked {"id": "$four"}
    \\answer $one ends timed out
    \\    -> answer_failed ok
    \\
;

const given_unsaid = " it does not say what the worker was told: no `given` under it";
const given_note = " a wrong amount told to a worker would pass here. Below is what it was " ++
    "told: if that is what your rule says, add the line, above the `->`";
const given_note_id = ". An id in it that no `$name` stands for gets one first: " ++
    "`let key = SELECT ...`, then `\"$key\"`";

const failing_workers = [_]Failing{
    .{
        .written = asked_test,
        .shown = 
        \\failed: what workers were told is not said
        \\ --> {file}:7:1
        \\  |
        \\7 | answer $two ends answered {"text": "yes"}
        \\  | ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    ++ given_unsaid ++
        \\
        \\  |
        \\  = note:
    ++ given_note ++
        \\
        \\  = add: under {file}:7
        \\      given {}
        \\  = add: under tests/asked.steps:5
        \\      given {"key": "$id", "why": "list"}
        \\  = add: under {file}:11
        \\      given {"key": "$one", "pence": 1000}
        \\
        ,
    },
    .{
        .written =
        \\test: a worker is told an id no name stands for
        \\
        \\ann POST /asks/$one {"key": "00000000000000000000000000000abc"}
        \\    -> ask ok
        \\answer $one ends threw
        \\    -> answer_failed ok
        \\
        ,
        .shown = 
        \\failed: a worker is told an id no name stands for
        \\ --> {file}:5:1
        \\  |
        \\5 | answer $one ends threw
        \\  | ^^^^^^^^^^^^^^^^^^^^^^
    ++ given_unsaid ++
        \\
        \\  |
        \\  = note:
    ++ given_note ++ given_note_id ++
        \\
        \\  = add: under {file}:5
        \\      given {"key": "00000000000000000000000000000abc"}
        \\
        ,
    },
    .{
        .written =
        \\test: a worker is left running
        \\
        \\ann GET /
        \\    -> list_items ok
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\ann POST /asks/$two {}
        \\    -> ask ok
        \\ann GET /
        \\    -> list_items ok
        \\
        ,
        .shown =
        \\failed: a worker is left running
        \\ --> {file}:5:1
        \\  |
        \\5 | ann POST /asks/$one {}
        \\  | ^^^^^^^^^^^^^^^^^^^^^^ `answer $one` still runs at the end of the test
        \\  |
        \\  = note:
        \\      say how it ends, one of:
        \\      answer $one ends answered {...}
        \\      answer $one ends threw   (or: timed out, no answer), which runs answer_failed
        \\      under it, `given {...}`: what your rule says the worker was told; then its `->`
        \\      running here: answer $one, answer $two
        \\
        ,
    },
    .{
        .written =
        \\test: no worker runs
        \\
        \\ann POST /items/$one {"name": "Lamp"}
        \\    -> create_item ok
        \\answer $one ends threw
        \\    -> answer_failed ok
        \\
        ,
        .shown = 
        \\failed: no worker runs
        \\ --> {file}:5:1
        \\  |
        \\5 | answer $one ends threw
        \\  | ^^^^^^ it does not run for this id
        \\  |
        \\
    ++
        "  = note: no worker runs here: its action asks for one with `worker.<n" ++
        "ame>(id, data)`, and one that has ended does not end again\n" ++
        \\
        ,
    },
    .{
        .written =
        \\test: a worker for another id runs
        \\
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\ann POST /items/$two {"name": "Lamp"}
        \\    -> create_item ok
        \\answer $two ends threw
        \\    -> answer_failed ok
        \\
        ,
        .shown =
        \\failed: a worker for another id runs
        \\ --> {file}:7:1
        \\  |
        \\7 | answer $two ends threw
        \\  | ^^^^^^ it does not run for this id
        \\  |
        \\  = note: running here: answer $one
        \\
        ,
    },
    .{
        .written =
        \\test: two run for one id
        \\
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\answer $one ends threw
        \\    -> answer_failed ok
        \\
        ,
        .shown =
        \\failed: two run for one id
        \\ --> {file}:7:1
        \\  |
        \\7 | answer $one ends threw
        \\  | ^^^^^^ it runs more than once for this id
        \\  |
        \\  = note: which of them would end is not said: end the first before the second is asked for
        \\
        ,
    },
    .{
        .written =
        \\test: another status than the one expected
        \\
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\answer $one ends answered {"text": "yes"}
        \\    -> empty
        \\
        ,
        .shown =
        \\failed: another status than the one expected
        \\ --> {file}:6:8
        \\  |
        \\5 | answer $one ends answered {"text": "yes"}
        \\6 |     -> empty
        \\  |        ^^^^^ it answered `ok`
        \\  |
        \\  = this step wrote:
        \\      UPDATE items SET name = 'yes' WHERE id = $one
        \\
        ,
    },
    .{
        .written =
        \\test: an action of a worker throws
        \\
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\answer $one ends answered {"text": "boom"}
        \\    -> ok
        \\
        ,
        .shown =
        \\failed: an action of a worker throws
        \\ --> {file}:6:8
        \\  |
        \\5 | answer $one ends answered {"text": "boom"}
        \\6 |     -> ok
        \\  |        ^^ `answered` gave no status: it stopped with an error
        \\  |
        \\  = answered: [handle] .answered: boom (at src/answer.ts:18:39)
        \\  = this step wrote:
        \\      UPDATE items SET name = 'operation_failed' WHERE id = $one
        \\  = ran: answered (it stopped with an error), then answer_failed (ok)
        \\
        ,
    },
    .{
        .written =
        \\test: a worker was given another value
        \\
        \\ann POST /asks/$one {"key": "$one", "pence": 1000}
        \\    -> ask ok
        \\answer $one ends answered {"text": "yes"}
        \\    given {"pence": 4000, "key": "$one"}
        \\    -> ok
        \\
        ,
        .shown =
        \\failed: a worker was given another value
        \\ --> {file}:6:11
        \\  |
        \\5 | answer $one ends answered {"text": "yes"}
        \\6 |     given {"pence": 4000, "key": "$one"}
        \\  |           ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^ it was given {"key": "$one", "pence": 1000}
        \\  |
        \\  = note: `pence` is another value
        \\
        ,
    },
    .{
        .written =
        \\test: a worker was given one field more
        \\
        \\ann POST /asks/$one {"to": {"email": "a", "name": "b"}}
        \\    -> ask ok
        \\answer $one ends threw
        \\    given {"to": {"email": "a"}}
        \\    -> answer_failed ok
        \\
        ,
        .shown =
        \\failed: a worker was given one field more
        \\ --> {file}:6:11
        \\  |
        \\5 | answer $one ends threw
        \\6 |     given {"to": {"email": "a"}}
        \\  |           ^^^^^^^^^^^^^^^^^^^^^^ it was given {"to": {"email": "a", "name": "b"}}
        \\  |
        \\  = note: `to.name` was given, and is not in the test
        \\
        ,
    },
    .{
        .written =
        \\test: a worker was given one field less
        \\
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\answer $one ends timed out
        \\    given {"n": 1}
        \\    -> answer_failed ok
        \\
        ,
        .shown =
        \\failed: a worker was given one field less
        \\ --> {file}:6:11
        \\  |
        \\5 | answer $one ends timed out
        \\6 |     given {"n": 1}
        \\  |           ^^^^^^^^ it was given {}
        \\  |
        \\  = note: `n` is in the test, and was not given
        \\
        ,
    },
    .{
        .written =
        \\test: a worker's id is not one
        \\
        \\ann POST /items/$one {"name": "Lamp"}
        \\    -> create_item ok
        \\let name = SELECT name FROM items
        \\answer $name ends threw
        \\    -> answer_failed ok
        \\
        ,
        .shown =
        \\failed: a worker's id is not one
        \\ --> {file}:6:9
        \\  |
        \\6 | answer $name ends threw
        \\  |         ^^^^ its value is not an id, which is 32 lowercase hex digits
        \\  |
        \\
        ,
    },
    .{
        .written =
        \\test: a cron throws
        \\
        \\at 2026-12-26 12:58
        \\after 10m
        \\
        ,
        .shown = 
        \\failed: a cron throws
        \\ --> {file}:4:1
        \\  |
        \\4 | after 10m
        \\  | ^^^^^^^^^ `count` gave no status: it stopped with an error
        \\  |
        \\  = count: [handle] .count: not at one (at src/count.ts:13:53)
        \\  = this step wrote:
        \\
    ++
        "      INSERT INTO items (id, name, created_at) VALUES ('8247a8d218ad88" ++
        "327984f5dc49ec6f08', 'counted', 1798289940000)\n" ++
        \\  = ran: count (ok), then count (it stopped with an error) 4 times
        \\
        ,
    },
    .{
        .written =
        \\test: a time that is past
        \\
        \\ann POST /asks/$one {}
        \\    -> ask ok
        \\after 40s
        \\ann POST /asks/$two {}
        \\    -> ask ok
        \\answer $two ends timed out
        \\    -> answer_failed ok
        \\at 2026-01-01 00:01
        \\
        ,
        .shown =
        \\failed: a time that is past
        \\  --> {file}:10:1
        \\   |
        \\10 | at 2026-01-01 00:01
        \\   | ^^^^^^^^^^^^^^^^^^^ before the time it is here: a worker timed out above
        \\   |
        \\
        ,
    },
    .{
        .written =
        \\test: what ran is said
        \\
        \\after 3m
        \\expect SELECT count(*) FROM items
        \\    -> 4
        \\
        ,
        .shown = 
        \\failed: what ran is said
        \\ --> {file}:5:8
        \\  |
        \\4 | expect SELECT count(*) FROM items
        \\5 |     -> 4
        \\  |        ^ the row holds 3
        \\  |
        \\  = wrote: line 3 was the last to write what this reads:
        \\
    ++
        "      INSERT INTO items (id, name, created_at) VALUES ('8247a8d218ad88" ++
        "327984f5dc49ec6f08', 'counted', 1767225660000)\n" ++
        "      INSERT INTO items (id, name, created_at) VALUES ('6765e698d97d54" ++
        "63434625eac9a483de', 'counted', 1767225720000)\n" ++
        "      INSERT INTO items (id, name, created_at) VALUES ('43b826de9696ae" ++
        "da0306226787139d1e', 'counted', 1767225780000)\n" ++
        \\  = ran: count (ok) 3 times
        \\
        ,
    },
    .{
        .written = "test: one more than a worker has places\n\n" ++ asks(17),
        .shown = 
        \\failed: one more than a worker has places
        \\  --> {file}:36:12
        \\   |
        \\35 | ann POST /asks/$i17 {}
        \\36 |     -> ask ok
        \\
    ++
        "   |            ^^ `ask` gave no status: there was no room for what it asked " ++
        "for, and nothing of it is saved\n   |\n" ++
        "   = ask: worker.answer, 1 more, and its 16 places are taken: 16 wait, run or " ++
        "are being recorded. A place is free when one of them has ended. If they are " ++
        "slow to end, what the worker calls is slow or silent: give it a shorter " ++
        "`// timeout`, or have the handle refuse before it asks\n",
    },
    .{
        .written = "test: a worker that waits\n\n" ++ asks(15) ++
            "answer $i15 ends threw\n    -> answer_failed ok\n",
        .shown = 
        \\failed: a worker that waits
        \\  --> {file}:33:1
        \\   |
        \\33 | answer $i15 ends threw
        \\
    ++
        "   | ^^^^^^ it waits to run: 14 of the 16 processes here are in a run, and what is " ++
        "free is kept for the other workers\n" ++
        \\   |
        \\   = note:
        \\       say how one asked for before it ends, first
        \\
    ++
        "       running here: answer $i1, answer $i2, answer $i3, answer $i4, " ++
        "answer $i5, answer $i6, answer $i7, answer $i8, answer $i9, answer $i10, " ++
        "answer $i11, answer $i12, answer $i13, answer $i14, answer $i15 (waits)\n",
    },
};

/// What `check` says of `tests/items.tset`.
const ending_refused = "error[test_ending]: a test is not played: its name does not end in " ++
    ".test\n  --> tests/items.tset\n";

/// Tests refused before a run, each file's mistakes, and the others are
/// played; and the tests that are played when some are named.
fn tests_refused(shell: *Shell, project: []const u8, dir: std.fs.Dir) !void {
    // A name nothing plays (`items.tset`): once passed over, and `check`
    // said that everything passed.
    try dir.writeFile(.{ .sub_path = "tests/items.tset", .data = items_test });
    try check_expect(shell, project, 2, .{
        .stdout = "1 of 2 tests refused, 1 passed\n",
        .stderr = ending_refused,
    });
    try dir.deleteFile("tests/items.tset");

    const wrong =
        \\test: what the project does not have
        \\
        \\ann POST /items/$item {"name": "Lamp"}
        \\    -> create_item made
        \\expect SELECT nmae FROM items
        \\    -> Lamp
        \\
    ;
    try dir.writeFile(.{ .sub_path = "tests/wrong.test", .data = wrong });
    defer dir.deleteFile("tests/wrong.test") catch {};

    for ([_][]const u8{
        "error[status_never]",
        " --> tests/wrong.test:4:20\n",
        "`create_item` does not answer `made`",
        " --> tests/wrong.test:5:15\n",
        "no such column: nmae",
    }) |text| try check_expect(shell, project, 2, .{
        .stdout = "1 of 2 tests refused, 1 passed\n",
        .stderr = text,
    });

    // Named, a test is played alone, one in a folder of tests/ too. All of
    // them asked for, what is left out is said.
    try dir.makeDir("tests/later");
    defer dir.deleteTree("tests/later") catch {};

    const home =
        \\test: the home page opens
        \\
        \\ann GET /
        \\    -> list_items ok
        \\
    ;
    try dir.writeFile(.{ .sub_path = "tests/later/home.test", .data = home });
    try dir.writeFile(.{ .sub_path = "tests/later/sum.test.ts", .data = "" });
    try check_tests_expect(shell, project, &.{"tests/wrong.test"}, 2, .{
        .stdout = "1 of 1 test refused, nothing run\n",
        .stderr = "error[status_never]",
    });
    try check_tests_expect(shell, project, &.{"./tests/later/home.test"}, 0, .{
        .stdout = "1 test passed, 1 step\n",
    });
    try check_tests_expect(shell, project, &.{"tests/hoem.test"}, 2, .{
        .stderr = "error[test_missing]: tests/hoem.test cannot be read\n",
    });
    for ([_][]const u8{
        "note: not played: tests/later/home.test\n",
        "note: not played: tests/later/sum.test.ts\n" ++
            "  = `check` plays files that end in .test; a test of a function goes beside it " ++
            "under src/, where the command `unit_tests` of .framework finds it\n",
    }) |text| try check_expect(shell, project, 2, .{
        .stdout = "1 of 2 tests refused, 1 passed\n",
        .stderr = text,
    });
}
