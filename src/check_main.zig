//! `kissly check`'s own program: a project's server simulated in one
//! process, with the project's real handlers behind it and a real
//! database (`sim_project.zig`). The CLI builds it for the project
//! (`cli.zig`, `cmd_check`) and becomes it.
//!
//! A program of its own, not a command of the project's server: the
//! server that ships holds no simulated clock, network or client, and is
//! the same bytes with this file or without it. The two are compiled
//! from the same source and the same project file, so what is simulated
//! is the server that ships.
//!
//! It reads the project's written tests (`tests/*.test`,
//! `check_steps.zig`) and the lists of steps they play (`tests/*.steps`,
//! `check_lists.zig`), and refuses those that ask for what the project
//! does not have (`check_before.zig`): then none is run. It plays each
//! (`check_run.zig`), in the order of their names, on a new database
//! with a handlers' process of its own, and says of each that failed
//! what did not hold (`check_failure.zig`); one that fails stops no
//! other. When all passed, it says which may prove less than they state
//! (`check_notes.zig`).
//!
//! When every test of the project was played and passed, it writes the
//! list an auditor reads, `audit.txt` (`check_audit_list.zig`): the
//! project's rules and what tested each, who writes each column, and the
//! steps the rows took. The list is committed with the project. A step it
//! does not have yet, or what it says was reached and no test reaches now,
//! fails the run until a person has accepted the new one.
//!
//! Then it sends requests of its own (`check_random.zig`), and says what
//! went wrong and what was never reached.
//!
//! The same tests and the same code give the same output: no time taken
//! is in it, and no path of the machine.
//!
//! Last, and whatever came before, it runs the project's own tests of
//! plain functions (`check_units.zig`), but for a run of tests by name.
//!
//! Exit code: 0 when every test of both kinds passed, 1 when one failed,
//! the list waits for a person or a request of its own found a mistake, 2
//! when a test was refused or none could be run, or there is none.

const std = @import("std");
const command_error = @import("command_error.zig");
const working = @import("working.zig");
const assert = std.debug.assert;

const stdx = @import("stdx");
const App = @import("app.zig");
const audit_facts = @import("audit_facts.zig");
const build_diagnostic = @import("build_diagnostic.zig");
const check_again = @import("check_again.zig");
const check_audit = @import("check_audit.zig");
const check_audit_list = @import("check_audit_list.zig");
const check_kept = @import("check_kept.zig");
const check_lists = @import("check_lists.zig");
const check_made = @import("check_made.zig");
const check_folders = @import("check_folders.zig");
const check_none = @import("check_none.zig");
const check_notes = @import("check_notes.zig");
const check_play = @import("check_play.zig");
const check_printed = @import("check_printed.zig");
const check_random = @import("check_random.zig");
const check_random_inputs = @import("check_random_inputs.zig");
const check_refusal = @import("check_refusal.zig");
const check_pages = @import("check_pages.zig");
const check_pages_has = @import("check_pages_has.zig");
const check_run = @import("check_run.zig");
const check_steps = @import("check_steps.zig");
const check_units = @import("check_units.zig");
const check_worker_code = @import("check_worker_code.zig");
const data_folder = @import("data_folder.zig");
const failure_record = @import("dte/failure_record.zig");
const checksum = @import("dte/checksum.zig").checksum;
const repl = @import("repl.zig");
const replay = @import("replay_command.zig");
const sqlite = @import("dte/sqlite.zig");

/// Where the project compiled into this binary finds the framework
/// (it imports this file as `host`).
pub const dte = @import("dte.zig");

pub const panic = stdx.panic_bounded.panic;

/// What the simulated server logs is not shown: a refused request or a
/// handler that throws may be what a test is about. Errors are.
pub const std_options: std.Options = .{ .log_level = .err, .logFn = log_shown };

/// A copy that makes random runs logs nothing: `check_random.lane_process`.
fn log_shown(
    comptime level: std.log.Level,
    comptime scope: @Type(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (check_random.lane_process) return;
    std.log.defaultLog(level, scope, format, args);
}

const Arguments = struct {
    /// How the project's handlers are started, from its directory: the
    /// CLI gives the SDK's command, as it does to `replay`.
    handlers: []const u8,
    /// Where the runs' files are kept: emptied first.
    runs: []const u8,
    /// What the build read of the project (`audit_facts.zig`).
    facts: []const u8,
    /// How the process of the pages is started, for the tests that open
    /// one (`check_pages.zig`): the CLI gives it when a test does.
    pages: ?[]const u8 = null,
    /// How the process that runs a worker's own code is started
    /// (`check_worker_code.zig`): the CLI gives the SDK's command. None,
    /// and no worker's code is run.
    workers: ?[]const u8 = null,
    /// Where the rows that the one test named leaves are written, for a
    /// later test to begin from (`check_kept.zig`).
    keep: ?[]const u8 = null,
    /// The tests to play follow; none, and all of the project's are.
    @"--": void,

    pub const help =
        \\Usage:
        \\  server-check --handlers=<command> --runs=<directory> --facts=<file>
        \\      [--pages=<command>] [--workers=<command>] [--keep=<file>] [-- <test> ...]
        \\
        \\  Started by `kissly check`.
        \\
    ;
};

const language: check_units.Language = if (@import("build_options").actions_rust)
    .rust
else if (@import("build_options").actions_program)
    .zig
else
    .typescript;

const Exit = enum(u8) { passed = 0, failed = 1, refused = 2 };

/// Before the command that starts the handlers.
const handlers_environment = check_units.environment;

/// The list an auditor reads, beside the project's `schema.sql` and
/// committed as it is. The new one, when it waits for a person, is beside
/// what a failed test left, and is accepted by putting it in its place.
const audit_path = "audit.txt";
const audit_waiting_path = "framework/check/" ++ audit_path;
const audit_accept_command = "mv " ++ audit_waiting_path ++ " " ++ audit_path;

/// The most bytes read of `audit.txt`. What it bounds: the memory of the
/// comparison. Why this number: the largest application met has 40 KiB of
/// it, and this is hundreds of times that. A larger one is refused, with
/// its name.
const audit_size_max = 16 * 1024 * 1024;

pub fn main() !u8 {
    stdx.panic_bounded.faults_install();
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer switch (gpa.deinit()) {
        .ok => {},
        .leak => @panic("memory leak"),
    };

    var args = try std.process.argsWithAllocator(gpa.allocator());
    defer args.deinit();

    if (record_command()) {
        const server = @import("main.zig");
        stdx.flags(&args, server.RecordCommand).run();
        return @intFromEnum(Exit.passed);
    }
    // `repl`, played by what plays a test (`repl.zig`).
    if (repl.command()) return repl.main(gpa.allocator(), &args);
    const arguments = stdx.flags(&args, Arguments);
    var names = args;
    const all = names.next() == null;
    const written = run(gpa.allocator(), &arguments, &args) catch |err| exit: {
        // Whoever read it has gone, `kissly check | head -1`: no fault, and
        // nobody to tell. Not every test was played.
        switch (err) {
            error.BrokenPipe => if (check_play.reader_gone()) return @intFromEnum(Exit.refused),
            error.HandlersNeverReady => if (handlers_load_say(gpa.allocator(), &arguments)) {
                break :exit Exit.refused;
            },
            else => {},
        }
        command_error.write(std.io.getStdErr().writer(), .check_failed, "the tests could not be " ++
            "played to their end\n" ++
            "  = cause: {s}\n" ++
            "  = help: when the cause is in the project or on the machine, correct it, and run " ++
            "`kissly check` again; when it is neither, report it with these lines\n", .{
            error_text(err),
        }) catch {};
        break :exit Exit.refused;
    };
    // Whatever the written tests came to: a failure of one kind does not
    // hide the other's.
    const units: Exit = switch (check_units.run_say(gpa.allocator(), all, language)) {
        .passed => .passed,
        .failed => .failed,
        .refused => .refused,
    };
    // The one that says most stands: refused, failed, passed.
    const exit: Exit = @enumFromInt(@max(@intFromEnum(written), @intFromEnum(units)));
    check_units.verdict_say(switch (exit) {
        .passed => .passed,
        .failed => .failed,
        .refused => .refused,
    });
    return @intFromEnum(exit);
}

/// `replay` and `failures`, of the record a failed test left: this is
/// the program that wrote it, and a project that was only checked has no
/// server yet (`cli.zig`, `server_forward`).
fn record_command() bool {
    var args = std.process.args();
    _ = args.next();
    const command = args.next() orelse return false;
    return std.mem.eql(u8, command, "replay") or std.mem.eql(u8, command, "failures");
}

/// Load the handlers once more, with what their process prints shown:
/// the error, at its line in the developer's file, as `dev` shows it.
/// False when this one loaded, or printed nothing we know of: then the
/// general words are said.
fn handlers_load_say(allocator: std.mem.Allocator, arguments: *const Arguments) bool {
    const command = std.mem.concat(allocator, u8, &.{
        handlers_environment, arguments.handlers,
    }) catch return false;
    defer allocator.free(command);

    var deadline = replay.Deadline.start(replay.all_call_timeout_ms) catch return false;
    var process = replay.HandlersProcess.start(allocator, command, .shown) catch return false;
    const ended = if (process.frame_receive(&deadline)) |received| switch (received) {
        .ended => true,
        .frame, .late => false,
    } else |_| false;
    const term = process.end() catch return false;
    // Its own exit code for what could not be loaded.
    return ended and term == .Exited and term.Exited == 2;
}

/// What stopped the program, in a developer's words where one can act.
fn error_text(err: anyerror) []const u8 {
    return switch (err) {
        error.HandlersNeverReady => "the handlers' process ended or said nothing: a handler " ++
            "file throws as it is loaded, or the SDK is not installed (npm install). " ++
            "`kissly dev` shows what it prints",
        error.RandomRunsEnded => "a process that sent random requests ended before it said what " ++
            "it found; how it ended is said above. Killed (signal 9), the machine is out of " ++
            "memory: run `check` again. Anything else is Kissly's mistake, and not yours",
        error.FoundTestRefused => "a test made of a random run was refused: that is Kissly's " ++
            "mistake, and not yours",
        error.TestsTooMany => std.fmt.comptimePrint(
            "tests/, with the plugins', holds more than {d} tests",
            .{check_steps.tests_max},
        ),
        error.ListsTooMany => std.fmt.comptimePrint(
            "tests/, with the plugins', holds more than {d} lists of steps, files that end in " ++
                ".steps",
            .{check_steps.lists_max},
        ),
        error.PluginsTooMany => std.fmt.comptimePrint(
            "plugins/ holds more than {d} folders",
            .{check_folders.plugins_max},
        ),
        error.KeptRowsNotRead => "the rows `--keep` wrote are not read back as they were, so " ++
            "no file was kept. This is a fault of Kissly, not of the project",
        error.LogNotReplayed, error.LogCutShort, error.RowsAlike, error.TableNotRead => "a " ++
            "test's log, replayed, does not give the test's database, so " ++ audit_path ++
            " was not written. This is a fault of Kissly, not of the project",
        else => @errorName(err),
    };
}

/// Plays the tests `names` gives, or all of the project's when it gives
/// none. A test that is refused is said, and does not hold up the others.
fn run(
    allocator: std.mem.Allocator,
    arguments: *const Arguments,
    names: *std.process.ArgIterator,
) !Exit {
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();

    const arena = arena_instance.allocator();
    const named = try tests_named(arena, names) orelse return .refused;
    const paths = named.paths;
    if (arguments.keep) |path| {
        if (!try keep_takes(arena, path, &named)) return .refused;
    }
    if (paths.len == 0) {
        // Said already: a test whose ending is misspelt.
        if (named.misspelt == 0) try check_none.none_write(std.io.getStdErr().writer());
        return .refused;
    }
    // Started by the first test that opens a page, or by the first
    // selector a test looks for an element with (`check_pages_has.zig`).
    var pages: ?check_pages.Process = if (arguments.pages) |command| .{
        .allocator = allocator,
        .command = try std.mem.concat(arena, u8, &.{ handlers_environment, command }),
    } else null;
    defer if (pages) |*process| process.end();

    // The migrations run here, once: every run of this command begins with
    // a copy of what they make.
    var made = try check_made.Made.init(App.Storage);
    defer made.deinit();

    const pages_process = if (pages) |*process| process else null;
    const read = try tests_read(arena, &named, pages_process, &made) orelse return .refused;
    const files = read.files;
    const refused: u32 = @intCast(paths.len + named.misspelt - files.len);
    if (files.len == 0) {
        try std.io.getStdOut().writer().print("{d} of {d} {s} refused, nothing run\n", .{
            refused, refused, tests_word(refused),
        });
        return .refused;
    }

    try std.fs.cwd().deleteTree(arguments.runs);
    try std.fs.cwd().makePath(arguments.runs);
    const facts = try audit_facts.read(arena, arguments.facts);
    // Whose asserts are not a test's.
    const handlers_unseen = try std.mem.concat(arena, u8, &.{
        handlers_environment, arguments.handlers,
    });
    var suite: Suite = .{
        .allocator = allocator,
        .made = &made,
        .runs = arguments.runs,
        .handlers = try handlers_seen(arena, arguments),
        .audit = try check_audit.Audit.init(arena, &facts, &made),
        .notes = .{ .arena = arena },
        .again = .{
            .allocator = allocator,
            .handlers = handlers_unseen,
        },
        .printed = try check_printed.Printed.init(
            allocator,
            arena,
            arguments.runs,
            handlers_unseen,
        ),
        .inputs = .{ .arena = arena },
        .lists = read.lists,
        .ahead = .{ .tests_left = @intCast(files.len) },
        // Megabytes: too large for the stack.
        .sim = try arena.create(check_run.Simulation),
        .frames = try arena.create([failure_record.frames_size]u8),
        .pages = if (pages) |*process| process else null,
        .keep = arguments.keep,
        // Of all the tests or of none: a worker's data is the first
        // test's that ends it, and some of the tests have another first.
        .workers = if (arguments.workers != null and named.all)
            try check_worker_code.Runs.init(arena, try std.mem.concat(arena, u8, &.{
                handlers_environment, arguments.workers.?,
            }), App.build_digest, facts.workers)
        else
            null,
    };
    defer suite.ahead.deinit();
    defer suite.again.deinit();
    defer suite.printed.deinit();

    // It loads the project while the first test is played.
    try suite.again.restart();
    var doing = working.Step.begin(.{
        .doing = "playing the tests",
        .did = null,
    });
    for (files, read.kept, 1..) |*file, rows, number| {
        try suite.play(file, rows);
        doing.count(@intCast(number), @intCast(files.len));
    }
    doing.end();
    try count_write(&suite, &read, refused);
    if (refused > 0 or read.lists_refused) return .refused;
    if (suite.failed > 0) {
        const stderr = std.io.getStdErr().writer();
        if (arguments.keep) |path| try command_error.write(stderr, .keep_failed, "{s} was not " ++
            "written: the test failed\n" ++
            "  = why: the rows of a test that failed are not the ones it means to leave\n" ++
            "  = help: correct what is said above, and give the command again\n", .{path});
        return .failed;
    }
    if (suite.keep_refused) return .refused;
    // Of some of the tests it would say of the others' rules that nothing
    // tests them.
    if (!named.all) return .passed;
    try suite.audit.finish();
    const accepted = try audit_keep(arena, &facts, &suite.audit.seen);
    const workers_right = if (suite.workers) |*workers| right: {
        var stdout = std.io.bufferedWriter(std.io.getStdOut().writer());
        const right = try workers.finish(stdout.writer(), std.io.getStdErr().writer());
        try stdout.flush();
        break :right right;
    } else true;
    const right = try suite.random_check(arena, &facts, files);
    return if (accepted and workers_right and right) .passed else .failed;
}

/// The handlers' command for the tests, which says which asserts held.
fn handlers_seen(arena: std.mem.Allocator, arguments: *const Arguments) ![]const u8 {
    assert(arguments.runs.len > 0);
    assert(arguments.handlers.len > 0);
    return try std.mem.concat(arena, u8, &.{
        handlers_environment,
        // Of its own for each process: the shell becomes it.
        "export FRAMEWORK_ASSERTS_SEEN=",
        arguments.runs,
        "/" ++ check_audit.asserts_seen_prefix ++ "$$; ",
        arguments.handlers,
    });
}

/// How many passed; and when all did, the notes on what may prove
/// nothing.
fn count_write(suite: *Suite, read: *const Read, refused: u32) !void {
    const files = read.files;
    const total = files.len + refused;
    assert(suite.passed + suite.failed == files.len);
    var stdout = std.io.bufferedWriter(std.io.getStdOut().writer());
    if (refused > 0) {
        // The refusals are above, on standard error.
        try stdout.writer().print("{d} of {d} {s} refused, ", .{
            refused, total, tests_word(total),
        });
        if (suite.failed > 0) try stdout.writer().print("{d} failed, ", .{suite.failed});
        try stdout.writer().print("{d} passed\n", .{suite.passed});
    } else if (suite.failed > 0) {
        try stdout.writer().print("{d} of {d} {s} failed\n", .{
            suite.failed, files.len, tests_word(files.len),
        });
    } else {
        try suite.notes.write(stdout.writer(), files, read.lists_unplayed);
        try stdout.writer().print("{d} {s} passed, {d} {s}\n", .{
            files.len,   tests_word(files.len),
            suite.steps, build_diagnostic.plural(suite.steps, "step", "steps"),
        });
    }
    try stdout.flush();
}

/// Write the list, or compare it with the one a person accepted. False
/// when it waits for a person: the list then says what the tests reach
/// now, with each line that waits marked, and the next run finds the same
/// waiting.
fn audit_keep(
    arena: std.mem.Allocator,
    facts: *const audit_facts.Facts,
    seen: *const check_audit_list.Seen,
) !bool {
    const stderr = std.io.getStdErr().writer();
    const cwd = std.fs.cwd();
    const lines = try check_audit_list.lines_make(arena, facts, seen);
    const text = try check_audit_list.text_of(arena, lines);
    const accepted = cwd.readFileAlloc(arena, audit_path, audit_size_max) catch |err| switch (err) {
        error.FileNotFound => {
            try cwd.writeFile(.{ .sub_path = audit_path, .data = text });
            try stderr.writeAll("note: " ++ audit_path ++ " is new: the rules, which tests " ++
                "reach each, and the steps the rows took. Read it and commit it\n");
            return true;
        },
        else => return err,
    };
    const difference = try check_audit_list.compare(arena, facts, accepted, lines);
    if (!difference.none()) {
        try cwd.writeFile(.{ .sub_path = audit_waiting_path, .data = text });
        // What the tests reach now, with what waits marked: left as it was
        // accepted, it says that nothing tests a rule whose test has just
        // passed.
        const waiting = try check_audit_list.text_waiting(arena, lines, &difference);
        if (!std.mem.eql(u8, accepted, waiting)) {
            try cwd.writeFile(.{ .sub_path = audit_path, .data = waiting });
        }
        var buffered = std.io.bufferedWriter(stderr);
        try check_audit_list.difference_write(
            buffered.writer(),
            &difference,
            audit_path,
            audit_accept_command,
        );
        try buffered.flush();
        return false;
    }
    // One that waited, and does no more, would undo this one.
    cwd.deleteFile(audit_waiting_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    if (std.mem.eql(u8, accepted, text)) return true;
    try cwd.writeFile(.{ .sub_path = audit_path, .data = text });
    try stderr.writeAll("note: " ++ audit_path ++ " changed: `git diff " ++ audit_path ++ "`\n");
    return true;
}

fn tests_word(count: usize) []const u8 {
    return build_diagnostic.plural(@intCast(count), "test", "tests");
}

/// The tests of one command, played one after the other.
const Suite = struct {
    allocator: std.mem.Allocator,
    /// What the database of a test with no kept rows begins as.
    made: *const check_made.Made,
    runs: []const u8,
    handlers: []const u8,
    notes: check_notes.Notes,
    audit: check_audit.Audit,
    ahead: check_play.Ahead,
    /// Every CALL of the tests is given again to this process, the same
    /// for them all.
    again: check_again.Again,
    /// What they print, of a test that failed.
    printed: check_printed.Printed,
    /// What the tests teach the requests `check` makes up.
    inputs: check_random_inputs.Inputs,
    lists: []const check_lists.List,
    sim: *check_run.Simulation,
    frames: *[failure_record.frames_size]u8,
    /// The process of the pages, started by the first test that opens one.
    pages: ?*check_pages.Process,
    /// Where the rows the test leaves are written (`--keep`), and that
    /// they were not: said where it was found.
    keep: ?[]const u8 = null,
    keep_refused: bool = false,
    /// What runs each worker's own code, at the first step that ends it.
    workers: ?check_worker_code.Runs = null,
    passed: u32 = 0,
    failed: u32 = 0,
    steps: u32 = 0,

    /// `rows` is the file the test begins from, when it does (`from`).
    fn play(suite: *Suite, file: *const check_notes.File, rows: ?*const check_kept.File) !void {
        // What a test takes is let go after it.
        var arena_instance = std.heap.ArenaAllocator.init(suite.allocator);
        defer arena_instance.deinit();

        const arena = arena_instance.allocator();
        assert((rows != null) == (file.written.from != null));
        if (rows) |kept| if (kept.failed != null) {
            // Not played: the database it begins from cannot be made.
            suite.failed += 1;
            if (suite.ahead.tests_left > 0) suite.ahead.tests_left -= 1;
            var stdout = std.io.bufferedWriter(std.io.getStdOut().writer());
            try check_kept.failed_write(
                stdout.writer(),
                .{ .path = file.path, .content = file.content },
                &file.written,
                kept,
            );
            return stdout.flush();
        };
        // A copy of it is what the test begins with, and its audit.
        const made = if (rows) |found| &found.made.? else suite.made;
        assert(made.kept == (rows != null));
        suite.audit.made = made;

        const name = try check_folders.name_run(arena, file.path);
        // Each run's data is in a folder of its own, as a server's is.
        const data = try std.fs.path.join(arena, &.{ suite.runs, name });
        try std.fs.cwd().makePath(data);
        const db = try data_folder.database_path(arena, data);
        if (suite.workers) |*workers| {
            workers.test_path = file.path;
        }
        var calls: check_run.Calls = .{ .arena = arena };
        const result = try check_run.run(arena, &.{
            .workers = if (suite.workers) |*workers| workers else null,
            .allocator = suite.allocator,
            .db = db,
            .handlers = suite.handlers,
            .handlers_started = try suite.ahead.take(suite.allocator, suite.handlers),
            .sim = suite.sim,
            .frames = suite.frames,
            .calls = &calls,
            .learn = &suite.inputs,
            .pages = suite.pages,
            .made = made,
        }, &file.written);
        // Of a test that failed too, or the next would be given them.
        try suite.audit.asserts_take(
            arena,
            try check_folders.name_short(suite.audit.arena, file.path),
            suite.runs,
            try suite.ahead.numbers(arena),
        );
        const failure_found = result.failure orelse failure: {
            const step = try suite.again.step_differing(&calls) orelse break :failure null;
            break :failure check_again.failure_of(&file.written, step, result.names);
        };
        if (failure_found) |found| {
            suite.failed += 1;
            var failure = found;
            const step = failure.wrote orelse failure.step;
            failure.printed = try suite.printed.of_step(arena, &calls, step);
            // Its files stay, for `replay` and `failures`.
            return check_play.failure_write(arena, file, data, &result, &failure, null);
        }
        suite.passed += 1;
        suite.steps += @intCast(result.steps.len);
        try suite.notes.test_passed(file);
        try suite.audit.test_passed(arena, file, db, &result);
        try suite.inputs.test_add(&file.written);
        if (suite.keep) |path| try suite.keep_write(arena, path, file, db, &result);
        try std.fs.cwd().deleteTree(data);
    }

    /// Write the rows the test left in `db` to `path`, for a later test
    /// to begin from. What stops it is said, and nothing is written.
    fn keep_write(
        suite: *Suite,
        arena: std.mem.Allocator,
        path: []const u8,
        file: *const check_notes.File,
        db: [:0]const u8,
        result: *const check_run.Result,
    ) !void {
        assert(result.failure == null);
        assert(!suite.keep_refused);
        const stderr = std.io.getStdErr().writer();
        if (result.left.len > 0) {
            suite.keep_refused = true;
            return command_error.write(stderr, .keep_worker, "{s} was not written: `{s}` still " ++
                "runs at the end of {s}\n" ++
                "  = why: a worker that runs is no row, so the rows alone would begin a test " ++
                "with work that nobody does\n" ++
                "  = help: end it in the test, `<worker> $id ends <action>`, or let its time " ++
                "pass, `after 10m`, before the rows are kept\n", .{
                path, result.left[0], file.path,
            });
        }
        const newest = App.schema.migrations[App.schema.migrations.len - 1].name;
        const base = std.fs.path.basename(path);
        const head = try std.fmt.allocPrint(arena, "-- Rows kept by `kissly check " ++
            "--keep` from {s},\n-- as migration {s} left the tables.\n" ++
            "-- A test begins from them: `from {s}{s}` under its name,\n-- then an `at`.\n", .{
            file.path, newest, check_steps.kept_folder, base,
        });
        // A plain connection: a server's storage refuses to list tables.
        var own: ?*sqlite.c.sqlite3 = null;
        defer _ = sqlite.c.sqlite3_close(own);

        const flags = sqlite.c.SQLITE_OPEN_READONLY;
        if (sqlite.c.sqlite3_open_v2(db.ptr, &own, flags, null) != sqlite.c.SQLITE_OK) {
            return error.TableNotRead;
        }
        const written = check_kept.rows_write(arena, own.?, head) catch |err| switch (err) {
            error.RowsTooMany => {
                suite.keep_refused = true;
                return command_error.write(stderr, .keep_large, "{s} was not written: the " ++
                    "rows are more than {d} bytes\n" ++
                    "  = why: a kept file is read whole at the start of each test that " ++
                    "begins from it\n" ++
                    "  = help: keep the rows of a shorter test\n", .{
                    path, check_kept.file_size_max,
                });
            },
            else => return err,
        };
        if (written.rows == 0) {
            suite.keep_refused = true;
            return command_error.write(stderr, .keep_empty, "{s} was not written: {s} left " ++
                "no row\n" ++
                "  = help: keep the rows of a test that makes some\n", .{ path, file.path });
        }
        // Pair: what is written is what a test will read.
        var refusals: check_refusal.Refusals = .{};
        const number: u16 = @intCast(App.schema.migrations.len);
        const failed = try check_kept.rows_check(
            arena,
            &App.schema,
            number,
            path,
            written.text,
            &refusals,
        );
        if (failed != null or refusals.total > 0) return error.KeptRowsNotRead;

        try std.fs.cwd().makePath(std.fs.path.dirname(path).?);
        // Never over one that is there (`keep_takes`).
        const kept = try std.fs.cwd().createFile(path, .{ .exclusive = true });
        defer kept.close();

        try kept.writeAll(written.text);
        try std.io.getStdOut().writer().print("kept {d} {s} of {d} {s} in {s}, as migration " ++
            "{s} left them\n", .{
            written.rows,   build_diagnostic.plural(written.rows, "row", "rows"),
            written.tables, build_diagnostic.plural(written.tables, "table", "tables"),
            path,           newest,
        });
    }

    /// The requests of its own. False when they found a mistake.
    fn random_check(
        suite: *Suite,
        arena: std.mem.Allocator,
        facts: *const audit_facts.Facts,
        files: []const check_notes.File,
    ) !bool {
        assert(suite.failed == 0);
        // Of the code and the tests: a change to either is worth other
        // requests, and the same ones give the same.
        var seed: u128 = suite.sim.handlers_fingerprint;
        for (files) |*file| seed = checksum(std.mem.asBytes(&[_]u128{
            seed,
            checksum(file.content),
        }));
        for (suite.lists) |*list| seed = checksum(std.mem.asBytes(&[_]u128{
            seed,
            checksum(list.content),
        }));
        var random: check_random.Random = .{
            .allocator = suite.allocator,
            .arena = arena,
            .runs = suite.runs,
            .handlers = suite.again.handlers,
            .lists = suite.lists,
            .inputs = &suite.inputs,
            .facts = facts,
            .sim = suite.sim,
            .frames = suite.frames,
            .again = &suite.again,
            .made = suite.made,
            .seed = @truncate(seed),
        };
        defer random.deinit();

        var statuses = suite.audit.seen.statuses.keyIterator();
        while (statuses.next()) |key| try random.reached.put(arena, key.*, {});
        return random.check();
    }
};

const Named = struct {
    paths: []const []const u8,
    /// None was named: they are the project's.
    all: bool,
    /// The tests of the project whose endings are misspelt, which are
    /// said and refused (`check_none.left_out_say`).
    misspelt: u32,
};

/// Whether `--keep=<path>` can be done: one test, and a file that says
/// which migration its rows are of and is not there yet. What cannot is
/// said, before anything is run.
fn keep_takes(arena: std.mem.Allocator, path: []const u8, named: *const Named) !bool {
    const stderr = std.io.getStdErr().writer();
    if (named.all or named.paths.len != 1) {
        try command_error.write(stderr, .keep_one_test, "`--keep` takes one test\n" ++
            "  = why: the rows it writes are those one test leaves, on a database of its " ++
            "own\n" ++
            "  = help: name the test whose rows are kept: `kissly check " ++
            "--keep=tests/kept/0001_january.sql tests/ann_books.test`\n", .{});
        return false;
    }
    if (try check_kept.keep_refused(arena, &App.schema, path)) |said| {
        try stderr.writeAll(said);
        return false;
    }
    // The rows of before are written once: a second time they would be
    // today's, under the old name.
    const there = if (std.fs.cwd().statFile(path)) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (there) {
        try command_error.write(stderr, .keep_exists, "`--keep` does not write over {s}\n" ++
            "  = why: a file of kept rows is what a day's code left, and that code may be " ++
            "gone: written again it would hold today's rows under that day's name\n" ++
            "  = help: keep these rows under another name, or delete the file first if it " ++
            "is to be made again\n", .{path});
        return false;
    }
    return true;
}

/// The tests to play: the ones `names` gives, in that order, each once;
/// or all of the project's. Null when one that is named cannot be played,
/// which is said: a part played in silence would read as all of it.
fn tests_named(arena: std.mem.Allocator, names: *std.process.ArgIterator) !?Named {
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    const stderr = std.io.getStdErr().writer();
    next: while (names.next()) |name| {
        // `./tests/a.test` is `tests/a.test`: what a failure says.
        const path = try std.fs.path.resolve(arena, &.{name});
        for (paths.items) |other| {
            if (std.mem.eql(u8, other, path)) continue :next;
            // The files of a run are named by its test.
            const name_run = try check_folders.name_run(arena, path);
            if (!std.mem.eql(u8, try check_folders.name_run(arena, other), name_run)) continue;
            try command_error.write(stderr, .test_twice, "{s} and {s} have one name\n" ++
                "  = why: the files a test's run leaves are named by the test\n" ++
                "  = help: play them one after the other, or name one of them anew\n", .{
                other, path,
            });
            return null;
        }
        const stat = std.fs.cwd().statFile(path) catch |err| {
            try command_error.write(stderr, .test_missing, "{s} cannot be read\n" ++
                "  = cause: {s}\n" ++
                "  = help: `kissly check` alone plays every test, and says each one's name\n", .{
                path,
                switch (err) {
                    error.FileNotFound => "there is no such file here",
                    else => @errorName(err),
                },
            });
            return null;
        };
        if (stat.kind == .directory) {
            try command_error.write(stderr, .test_missing, "{s} is a folder, not a test\n" ++
                "  = help: name the tests in it: `kissly check {s}/<name>.test`\n", .{
                path, path,
            });
            return null;
        }
        if (paths.items.len == check_steps.tests_max) return error.TestsTooMany;
        try paths.append(arena, path);
    }
    if (paths.items.len > 0) return .{ .paths = paths.items, .all = false, .misspelt = 0 };
    const misspelt = try check_none.left_out_say(arena, stderr);
    return .{ .paths = try check_play.tests_list(arena), .all = true, .misspelt = misspelt };
}

/// What was read of `tests/`.
const Read = struct {
    /// The tests that are not refused, in their order.
    files: []const check_notes.File,
    /// As `files`: the kept rows each begins from (`from`), or null.
    kept: []const ?*const check_kept.File,
    lists: []const check_lists.List,
    /// Of a run of all the tests: those no test plays.
    lists_unplayed: []const *const check_lists.List,
    /// One of them was refused, and said.
    lists_refused: bool,
};

/// Read every test and check it against the project, and first the lists
/// of steps they play. What is refused is said on standard error. Null
/// when two lists have one name: which one a test plays is not known.
fn tests_read(
    arena: std.mem.Allocator,
    named: *const Named,
    pages: ?*check_pages.Process,
    made: *const check_made.Made,
) !?Read {
    const paths = named.paths;
    assert(paths.len > 0);
    assert(paths.len <= check_steps.tests_max);
    // The project's tables, and no row.
    var storage = try made.storage(App.Storage);
    defer storage.deinit();

    const lists = try check_play.lists_read(arena, &storage) orelse return null;
    const shown = try check_play.shown_read(arena, paths, lists);
    if (pages) |process| for (lists) |*list| {
        if (list.refusals.total > 0) continue;
        const written = if (list.written) |*written| written else continue;
        try check_pages_has.refuse(arena, process, written.steps, &list.refusals);
    };
    const played = try arena.alloc(std.ArrayListUnmanaged([]const u8), lists.len);
    @memset(played, .empty);

    var files: std.ArrayListUnmanaged(check_notes.File) = .empty;
    var kept: std.ArrayListUnmanaged(?*const check_kept.File) = .empty;
    var kept_files: check_kept.Files = .{ .arena = arena, .schema = &App.schema };
    // The tests that begin from a kept file that is refused.
    var kept_held: std.ArrayListUnmanaged(KeptHeld) = .empty;
    var refused: std.ArrayListUnmanaged(u8) = .empty;
    for (paths) |path| {
        const content = try check_play.file_read(arena, path);
        var refusals: check_refusal.Refusals = .{};
        const read = try check_play.test_read(arena, &storage, lists, content, &refusals);
        for (read.plays) |list| {
            const index = @divExact(@intFromPtr(list) - @intFromPtr(lists.ptr), @sizeOf(
                check_lists.List,
            ));
            const known = played[index].items;
            if (known.len > 0 and std.mem.eql(u8, known[known.len - 1], path)) continue;
            try played[index].append(arena, path);
        }
        if (read.written) |*written| try shown.refuse(written.steps, &refusals);
        // A selector the pages' program does not read.
        if (pages) |process| if (read.written) |*written| {
            try check_pages_has.refuse(arena, process, written.steps, &refusals);
        };
        // Of a test that is right so far: the rows it begins from.
        const rows: ?*const check_kept.File = rows: {
            const written = read.written orelse break :rows null;
            if (refusals.total > 0) break :rows null;
            const from = written.from orelse break :rows null;
            break :rows try kept_files.take(path, from, &refusals);
        };
        const held = rows != null and rows.?.refusals.total > 0;
        if (held) try kept_held.append(arena, .{ .file = rows.?, .path = path });
        if (read.written != null and refusals.total == 0 and !held) {
            const written = read.written.?;
            assert((written.from != null) == (rows != null));
            try files.append(arena, .{ .path = path, .content = content, .written = written });
            try kept.append(arena, rows);
        } else if (refusals.total > 0) {
            const file: build_diagnostic.File = .{ .path = path, .content = content };
            try refusals.write(refused.writer(arena), file);
        }
    }

    var unplayed: std.ArrayListUnmanaged(*const check_lists.List) = .empty;
    var lists_refused = false;
    var stderr = std.io.bufferedWriter(std.io.getStdErr().writer());
    for (lists, played) |*list, *tests| {
        // Of the tests that were named, only what they play.
        if (!named.all and tests.items.len == 0) continue;
        if (tests.items.len == 0) try unplayed.append(arena, list);
        if (list.refusals.total == 0) continue;
        lists_refused = true;
        try list.refusals.write(stderr.writer(), .{ .path = list.path, .content = list.content });
        try list_refused_say(stderr.writer(), list, tests.items);
    }
    for (kept_files.items.items) |file| {
        if (file.refusals.total == 0) continue;
        try file.refusals.write(stderr.writer(), .{ .path = file.path, .content = file.content });
        try kept_refused_say(stderr.writer(), file, kept_held.items);
    }
    try stderr.writer().writeAll(refused.items);
    try stderr.flush();
    assert(files.items.len == kept.items.len);
    return .{
        .files = files.items,
        .kept = kept.items,
        .lists = lists,
        .lists_unplayed = unplayed.items,
        .lists_refused = lists_refused,
    };
}

/// The most tests named that a refused list holds up.
const tests_held_shown_max = 3;

/// A test that is not run because the kept rows it begins from are refused.
const KeptHeld = struct { file: *const check_kept.File, path: []const u8 };

fn kept_refused_say(stderr: anytype, file: *const check_kept.File, held: []const KeptHeld) !void {
    assert(file.refusals.total > 0);
    var count: u32 = 0;
    for (held) |*test_held| count += @intFromBool(test_held.file == file);
    // Read for a test that begins from it.
    assert(count > 0);
    try stderr.print("{s}: not run, as {s} begins from it: ", .{
        file.path,
        if (count == 1) "this test" else "each of these tests",
    });
    var shown: u32 = 0;
    for (held) |*test_held| {
        if (test_held.file != file) continue;
        if (shown == tests_held_shown_max) break;
        try stderr.print("{s}{s}", .{ if (shown == 0) "" else ", ", test_held.path });
        shown += 1;
    }
    if (count > shown) try stderr.print(" and {d} more", .{count - shown});
    try stderr.writeAll("\n\n");
}

fn list_refused_say(
    stderr: anytype,
    list: *const check_lists.List,
    tests: []const []const u8,
) !void {
    assert(list.refusals.total > 0);
    if (tests.len == 0) return;
    try stderr.print("{s}: not run, as {s} plays it: ", .{
        list.path,
        if (tests.len == 1) "this test" else "each of these tests",
    });
    for (tests[0..@min(tests.len, tests_held_shown_max)], 0..) |path, index| {
        try stderr.print("{s}{s}", .{ if (index == 0) "" else ", ", path });
    }
    if (tests.len > tests_held_shown_max) {
        try stderr.print(" and {d} more", .{tests.len - tests_held_shown_max});
    }
    try stderr.writeAll("\n\n");
}
