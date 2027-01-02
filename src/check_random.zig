//! The requests of its own that `kissly check` sends, once every
//! written test has passed (`docs/plans/check.md`): random ones, from
//! one seed, in runs on a new database each, against the project's own
//! handlers in the simulated server.
//!
//! What it can know is wrong, without a rule of the application's:
//!
//!   - an action that gave no status for a reason of its own code's: it
//!     threw, an `assert` in it did not hold, the database refused a
//!     write by a constraint, it went over a limit;
//!   - a handler that ended its process or never answered;
//!   - the same CALL answered otherwise when it is given again
//!     (`check_again.zig`);
//!   - at the end of a run, a row that names a file that is gone, or a
//!     file that is kept and that no row names (`check_packs.zig`).
//!
//! That a page or a row is wrong it cannot know: an `assert` or a
//! constraint has to say so.
//!
//! A run that finds one is shortened, each step taken out that it fails
//! without, and written as a test (`found_path`), which is then played as
//! any written test is, on a new process, and shown as one that failed.
//! It is kept by moving it to `tests/`. Those found before and not yet
//! kept are played first at the next check: still failing, they are
//! shown again; and once they do not, that is said, and what one still
//! needs before it passes as a test (`held_write`).
//!
//! The seed is made of the project's code and its tests: the same ones
//! give the same requests and the same words, on any machine, and a
//! change to either gives others.

const std = @import("std");
const command_error = @import("command_error.zig");
const working = @import("working.zig");
const assert = std.debug.assert;

const App = @import("app.zig");
const audit_facts = @import("audit_facts.zig");
const build_diagnostic = @import("build_diagnostic.zig");
const check_again = @import("check_again.zig");
const check_lists = @import("check_lists.zig");
const check_made = @import("check_made.zig");
const check_failure = @import("check_failure.zig");
const check_notes = @import("check_notes.zig");
const check_packs = @import("check_packs.zig");
const check_play = @import("check_play.zig");
const check_random_endings = @import("check_random_endings.zig");
const check_random_inputs = @import("check_random_inputs.zig");
const check_random_less = @import("check_random_less.zig");
const check_random_steps = @import("check_random_steps.zig");
const check_random_tables = @import("check_random_tables.zig");
const check_refusal = @import("check_refusal.zig");
const check_run = @import("check_run.zig");
const check_steps = @import("check_steps.zig");
const constants = @import("dte/constants.zig");
const data_folder = @import("data_folder.zig");
const failure_record = @import("dte/failure_record.zig");
const http = @import("dte/http.zig");
const replay = @import("replay_command.zig");
const stdx = @import("stdx");

const json = std.json;
const Inputs = check_random_inputs.Inputs;
const PRNG = stdx.PRNG;
const Step = check_steps.Step;
const StepRun = check_failure.StepRun;

/// The requests of a run. A run of 200, on a database of its own and with
/// its own choice of actions, reached every bug the generator was
/// measured on; one long run did not (`docs/plans/check.md`).
const run_requests = 200;

/// The project's crons, as a run makes them late by their names.
const crons: [App.crons.len]check_random_steps.Cron = crons: {
    var list: [App.crons.len]check_random_steps.Cron = undefined;
    for (App.crons, &list) |operation, *cron| cron.* = .{
        .name = @tagName(operation),
        .interval_ms = App.cron_intervals_ms[@intFromEnum(operation)].?,
    };
    break :crons list;
};

/// The most steps of a run's quiet end: an end for each worker that may
/// run at once, the crons' time, and as many again for what those ask
/// for. What is left after them is left.
const quiet_steps_max = 16;

/// The runs of one `check`: in lanes, each a process of its own that
/// makes its runs one after the other, on handlers' processes of its own.
/// Why these numbers: a run takes a third of a second, and so does the
/// start of Node, so a lane has several; and with as many lanes as a
/// developer's machine has cores, all of it is the few seconds one waits
/// for. They are the same on every machine, for the same requests: one
/// with fewer cores takes longer.
const lanes_count = 8;
const lane_runs = 4;
const runs_count = lanes_count * lane_runs;

/// The most bytes of what a lane says of its runs: their mistakes, each
/// with its steps, which are a test's.
const lane_size_max = 64 * 1024 * 1024;
/// Of them, the bytes of steps past which a mistake is said of one run
/// only: far from the limit, though each byte is written as two.
const lane_again_size_max = lane_size_max / 8;

/// The mistakes shown of one `check`, each with its test: more than a
/// person works on at once. Those past it are named, on a line each: the
/// next check shows them.
const findings_shown_max = 5;

/// The plays that shorten one mistake: each takes some hundredths of a
/// second, so a few seconds for the longest run. When they are used up,
/// the test is as short as it got.
const shorten_plays_max = 200;

/// The same, when each play needs new handlers' processes
/// (`check_again.zig`): a few tenths of a second each.
const shorten_plays_fresh_max = 24;

/// The runs played again for one mistake that does not come a second time,
/// before it is said to have come once: each of them on new processes, as
/// long as a run is, takes up to a second.
const once_plays_max = 8;

/// The tests found before that are played again: as many as four checks
/// can leave. The first of them, by name.
const found_files_max = 20;

/// The most bytes shown of a line that says what a test needs before it
/// passes: two lines of a screen. The test shows it whole once it is kept.
const held_line_max = 160;

/// The lines of what was never reached, and of the actions never sent: a
/// screen together. The rest are in `audit.txt`.
const unreached_shown_max = 20;

/// Where the tests it makes wait for a person: beside the list that
/// waits (`check_main.zig`), and not emptied by a check.
const found_path = "framework/check/found";
/// A copy of each test in `found_path` as `check` wrote it, under the same
/// name. A test there that is not its copy, byte for byte, is a person's
/// work: they edit one to mend it into a test to keep. `check` deletes
/// and writes over only what it wrote (`found_own`).
const found_written_path = "framework/check/found_written";
const tests_path = "tests";

/// What went wrong, so that the same mistake found twice is shown once:
/// the action, why it gave no status, and what it said, without the
/// digits, which differ from run to run.
const Mistake = struct {
    action: []const u8,
    kind: Kind,
    words: []const u8,

    const Kind = union(enum) {
        failed: failure_record.Cause,
        /// It ended its process, or never answered.
        stopped,
        /// It answered otherwise when it was asked again.
        differs,
        /// What it did with a file is wrong at the end of the run.
        file: check_packs.Kind,
    };

    /// It is known once every step is played, and whether a shorter run
    /// makes it too is known at that run's end.
    fn at_end(mistake: *const Mistake) bool {
        return mistake.kind == .differs or mistake.kind == .file;
    }

    fn same(a: *const Mistake, b: *const Mistake) bool {
        if (!std.meta.eql(a.kind, b.kind)) return false;
        if (a.kind == .differs) return true;
        return std.mem.eql(u8, a.action, b.action) and std.mem.eql(u8, a.words, b.words);
    }

    /// As the end of a file's name.
    fn kind_name(mistake: *const Mistake) []const u8 {
        return switch (mistake.kind) {
            .failed => |cause| switch (cause) {
                .sidecar_failed => "threw",
                .sidecar_assertion => "assert",
                .sidecar_limit => "limit",
                else => |other| @tagName(other),
            },
            .stopped => "stopped",
            .differs => "differs",
            .file => |kind| @tagName(kind),
        };
    }

    fn sentence(mistake: *const Mistake) []const u8 {
        return switch (mistake.kind) {
            .failed => |cause| check_failure.cause_words(cause),
            .stopped => "it ended its process, or gave no answer",
            .differs => check_again.label,
            .file => |kind| check_packs.sentence(kind),
        };
    }
};

/// What the runs of a lane came to, for the process that began it.
const Lane = struct {
    requests: u32,
    /// The statuses reached, `<action> <status>`.
    reached: []const []const u8,
    /// The workers its requests asked for, and how each was ended:
    /// `<worker> <ending>`, as a step says it.
    asked: []const []const u8,
    ended: []const []const u8,
    findings: []const Finding,

    /// A mistake and the run that made it, as a test's text.
    const Finding = struct { mistake: Mistake, step: u32, steps: []const u8 };
};

/// What a run came to.
const Played = struct {
    /// Only those that mean something played again: a request some action
    /// took, a `let` that found its row.
    steps: []const Step,
    runs: []const StepRun,
    /// The first of each mistake of it, and the place in `steps` of the
    /// step that made it.
    mistakes: []const Found,

    const Found = struct { mistake: Mistake, step: u32 };

    /// The steps that made it, as far as is known: of a run that a
    /// handler ended, an answer that differs came before that step, and
    /// its test is not to end the handlers too.
    fn steps_of(played: *const Played, found: *const Found) []const Step {
        assert(found.step < played.steps.len);
        if (found.mistake.kind != .differs) return played.steps;
        const last: u32 = @intCast(played.steps.len - 1);
        if (found.step == last) return played.steps;
        for (played.mistakes) |*other| {
            if (other.mistake.kind == .stopped and other.step == last) return played.steps[0..last];
        }
        return played.steps;
    }
};

pub const Random = struct {
    allocator: std.mem.Allocator,
    /// The command's.
    arena: std.mem.Allocator,
    /// The folder of the runs.
    runs: []const u8,
    handlers: []const u8,
    /// The project's lists of steps.
    lists: []const check_lists.List,
    inputs: *Inputs,
    facts: *const audit_facts.Facts,
    sim: *check_run.Simulation,
    frames: *[failure_record.frames_size]u8,
    again: *check_again.Again,
    /// What each run's database begins as.
    made: *const check_made.Made,
    seed: u64,

    /// Each worker's endings, and the run each is dealt to.
    endings: check_random_endings.Endings = .{ .workers = &.{} },
    /// `<action> <status>`, by the tests and by the runs.
    reached: std.StringHashMapUnmanaged(void) = .empty,
    /// The workers the runs asked for, and `<worker> <ending>` of each
    /// end they gave one.
    asked: std.StringHashMapUnmanaged(void) = .empty,
    ended: std.StringHashMapUnmanaged(void) = .empty,
    /// The actions no test sends, in the order of the routes, but those
    /// that answered a request without data.
    untested: std.StringArrayHashMapUnmanaged(http.Method) = .empty,
    known: std.ArrayListUnmanaged(Mistake) = .empty,
    /// Those whose run did not make them a second time, once for each run
    /// that was tried (`mistake_take`).
    once: std.ArrayListUnmanaged(Mistake) = .empty,
    requests: u32 = 0,
    shown: u32 = 0,
    /// The tests in `found_path` that a person changed and that cannot be
    /// read (`found_refused`). `check` fails while there is one.
    refused: u32 = 0,
    /// The process that plays while a mistake is shortened.
    kept: ?check_run.Simulation.HandlersKept = null,

    pub fn deinit(random: *Random) void {
        if (random.kept) |*kept| _ = kept.process.end() catch {};
        random.kept = null;
    }

    /// Send them, and say what they found. False when that is a mistake.
    pub fn check(random: *Random) !bool {
        try random.found_files_play();
        try random.routes_add();
        if (random.inputs.actions.count() == 0) return random.shown == 0 and random.refused == 0;
        try random.endings_make();
        try random.lanes_run();
        try random.once_take();
        try random.report_write();
        assert(random.known.items.len >= random.shown);
        return random.known.items.len == 0 and random.refused == 0;
    }

    /// What no test sends is sent too, with no data: enough for a GET,
    /// and for a button that says nothing but its id. The actions that
    /// need more are the ones named in the report (`report_write`).
    fn routes_add(random: *Random) !void {
        for (App.routes) |*route| {
            const name = @tagName(route.operation);
            if (random.inputs.actions.getPtr(name)) |action| {
                if (action.templates.items.len > 0) continue;
            }
            try random.inputs.route_add(name, route.method, route.pattern);
            try random.untested.put(random.arena, name, route.method);
        }
    }

    /// Every worker of the build, with the ends the tests show of it.
    fn endings_make(random: *Random) !void {
        const arena = random.arena;
        assert(random.endings.workers.len == 0);
        var built: std.ArrayListUnmanaged(check_random_endings.Built) = .empty;
        for (App.worker_failures, App.worker_operations, 0..) |failure_maybe, named, index| {
            const failure = failure_maybe orelse continue;
            const worker: App.Operation = @enumFromInt(index);
            const names = try arena.alloc([]const u8, named.len);
            for (names, named) |*name, action| name.* = @tagName(action);
            try built.append(arena, .{
                .name = @tagName(worker),
                .failure = @tagName(failure),
                .named = names,
            });
        }
        random.endings = try check_random_endings.Endings.make(
            arena,
            built.items,
            random.inputs.worker_ends.items,
        );
    }

    // =================================================================
    // The lanes
    // =================================================================

    /// Run them all, as many at once as there are cores, and take what
    /// each found, in their order: which was done first is not seen.
    fn lanes_run(random: *Random) !void {
        const cores = std.Thread.getCpuCount() catch 1;
        var doing = working.Step.begin(.{
            .doing = "sending random requests",
            .did = null,
        });
        doing.unit = " runs";
        var pids: [lanes_count]std.posix.pid_t = undefined;
        var begun: u32 = 0;
        var ended: u32 = 0;
        // One that fails is said by its own process. The others end with
        // it: a check that could not look is no check.
        errdefer for (pids[ended..begun]) |pid| {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            _ = std.posix.waitpid(pid, 0);
        };
        while (ended < lanes_count) {
            if (begun < lanes_count and begun - ended < cores) {
                pids[begun] = try random.lane_begin(begun);
                begun += 1;
                continue;
            }
            const status = std.posix.waitpid(pids[ended], 0).status;
            ended += 1;
            if (!std.posix.W.IFEXITED(status) or std.posix.W.EXITSTATUS(status) != 0) {
                var buffer: [64]u8 = undefined;
                std.io.getStdErr().writer().print("note: a process of the random runs {s}\n", .{
                    lane_ended_text(&buffer, status),
                }) catch {};
                return error.RandomRunsEnded;
            }
            doing.count(ended * lane_runs, lanes_count * lane_runs);
        }
        doing.end();
        // Only now: a lane begun after another was taken, on a machine
        // with fewer cores than lanes, would be a copy with its counts.
        // Of what went wrong, the fewest steps that show it are looked for.
        var shortening = working.Step.begin(.{
            .doing = "shortening what went wrong",
            .did = null,
        });
        for (0..lanes_count) |number| {
            try random.lane_take(@intCast(number));
            shortening.say_due();
        }
        shortening.end();
    }

    /// A copy of this process, with all that the tests taught it. Its
    /// files are in a folder of its own.
    fn lane_begin(random: *Random, number: u32) !std.posix.pid_t {
        const runs = try std.fmt.allocPrint(random.arena, "{s}/random_{d}", .{
            random.runs, number,
        });
        try std.fs.cwd().makePath(runs);
        const pid = try std.posix.fork();
        if (pid != 0) return pid;

        assert(random.requests == 0);
        lane_process = true;
        random.runs = runs;
        // The processes there are are the first one's to ask and to end.
        assert(random.kept == null);
        random.again.process = null;
        random.lane_make(number) catch |err| {
            command_error.write(std.io.getStdErr().writer(), .random_failed, "the random " ++
                "requests could not be sent\n" ++
                "  = cause: {s}\n" ++
                "  = help: run `kissly check` again; if it comes again, report it with these " ++
                "lines\n", .{
                @errorName(err),
            }) catch {};
            std.posix.exit(1);
        };
        std.posix.exit(0);
    }

    fn lane_make(random: *Random, number: u32) !void {
        assert(number < lanes_count);
        const arena = random.arena;
        var ahead: check_play.Ahead = .{ .tests_left = 1 };
        // Both load the project at the same time.
        try random.again.restart();
        defer random.again.deinit();

        var process: ?replay.HandlersProcess = try ahead.take(random.allocator, random.handlers);
        defer random.deinit();

        random.reached = .empty;
        assert(random.asked.count() == 0);
        assert(random.ended.count() == 0);
        var findings: std.ArrayListUnmanaged(Lane.Finding) = .empty;
        var findings_size: usize = 0;
        for (0..lane_runs) |index| {
            const run_number = number * lane_runs + @as(u32, @intCast(index));
            // The one of the run before ended with it: its own doing.
            if (process == null and random.kept == null) {
                ahead.tests_left = 1;
                process = try ahead.take(random.allocator, random.handlers);
            }
            const played = try random.run_make(arena, process, run_number);
            process = null;
            // Of every run that made it: one run's may not come again
            // where another's does (`mistake_take`).
            for (played.mistakes) |*found| {
                if (random.data_missing(&found.mistake)) continue;
                const again = for (findings.items) |*known| {
                    if (known.mistake.same(&found.mistake)) break true;
                } else false;
                if (again and findings_size > lane_again_size_max) continue;
                const steps = try steps_text(arena, "random", played.steps_of(found));
                findings_size += steps.len;
                try findings.append(arena, .{
                    .mistake = found.mistake,
                    .step = found.step,
                    .steps = steps,
                });
            }
        }
        const text = try json.stringifyAlloc(arena, Lane{
            .requests = random.requests,
            .reached = try keys_of(arena, &random.reached),
            .asked = try keys_of(arena, &random.asked),
            .ended = try keys_of(arena, &random.ended),
            .findings = findings.items,
        }, .{});
        const path = try lane_path(arena, random.runs);
        try std.fs.cwd().writeFile(.{ .sub_path = path, .data = text });
    }

    fn keys_of(
        arena: std.mem.Allocator,
        set: *const std.StringHashMapUnmanaged(void),
    ) ![]const []const u8 {
        var found: std.ArrayListUnmanaged([]const u8) = .empty;
        var keys = set.keyIterator();
        while (keys.next()) |key| try found.append(arena, key.*);
        return found.items;
    }

    /// An action no test sends, sent without its data, threw: that its
    /// data is needed is all this says, and the report names the action.
    fn data_missing(random: *const Random, mistake: *const Mistake) bool {
        const method = random.untested.get(mistake.action) orelse return false;
        if (method == .get) return false;
        return mistake.kind == .failed and mistake.kind.failed == .sidecar_failed;
    }

    fn lane_path(arena: std.mem.Allocator, runs: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ runs, "found.json" });
    }

    fn lane_take(random: *Random, number: u32) !void {
        var arena_instance = std.heap.ArenaAllocator.init(random.allocator);
        defer arena_instance.deinit();

        const arena = arena_instance.allocator();
        const runs = try std.fmt.allocPrint(arena, "{s}/random_{d}", .{ random.runs, number });
        const path = try lane_path(arena, runs);
        const text = try std.fs.cwd().readFileAlloc(arena, path, lane_size_max);
        const lane = try json.parseFromSliceLeaky(Lane, arena, text, .{});
        random.requests += lane.requests;
        for (lane.reached) |key| {
            const action = key[0..std.mem.indexOfScalar(u8, key, ' ').?];
            try random.reached_add(action, key[action.len + 1 ..]);
        }
        for (lane.asked) |key| {
            try random.asked.put(random.arena, try random.arena.dupe(u8, key), {});
        }
        for (lane.ended) |key| {
            try random.ended.put(random.arena, try random.arena.dupe(u8, key), {});
        }
        for (lane.findings) |*found| {
            var refusals: check_refusal.Refusals = .{};
            const written = (try check_steps.parse(arena, found.steps, &refusals)).?;
            assert(found.step < written.steps.len);
            try random.mistake_take(arena, written.steps, &.{
                .mistake = found.mistake,
                .step = found.step,
            });
        }
        try std.fs.cwd().deleteTree(runs);
    }

    fn steps_text(
        arena: std.mem.Allocator,
        name: []const u8,
        steps: []const Step,
    ) ![]const u8 {
        var text: std.ArrayListUnmanaged(u8) = .empty;
        try check_steps.write(text.writer(arena), &.{
            .name = .{ .text = name[0..@min(name.len, check_steps.test_name_size_max)] },
            .steps = steps,
        });
        return text.items;
    }

    // =================================================================
    // One run
    // =================================================================

    fn setup_of(random: *Random, db: [:0]const u8) check_run.Setup {
        return .{
            .allocator = random.allocator,
            .db = db,
            .handlers = random.handlers,
            .sim = random.sim,
            .frames = random.frames,
            .made = random.made,
            .expects = false,
        };
    }

    /// A new folder for a run, in the place of the last one's.
    fn data_new(random: *Random, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        const data = try std.fs.path.join(arena, &.{ random.runs, name });
        try std.fs.cwd().deleteTree(data);
        try std.fs.cwd().makePath(data);
        return data;
    }

    /// Make the steps of a run, each played as soon as it is made. On
    /// `process`, or on the one the run before it left.
    fn run_make(
        random: *Random,
        arena: std.mem.Allocator,
        process: ?replay.HandlersProcess,
        number: u32,
    ) !Played {
        const data = try random.data_new(arena, "random");
        var calls: check_run.Calls = .{ .arena = arena };
        var setup = random.setup_of(try data_folder.database_path(arena, data));
        setup.handlers_started = process;
        setup.handlers_kept = &random.kept;
        setup.calls = &calls;

        var run: Run = undefined;
        var tables: check_random_tables.Tables = undefined;
        var generator: check_random_steps.Generator = .{
            .arena = arena,
            .prng = PRNG.from_seed(random.seed +% number),
            .inputs = random.inputs,
            .tables = &tables,
            .request_body_max = App.request_body_max,
            .crons = &crons,
            .endings = &random.endings,
            .run = number,
            .runs_count = runs_count,
        };
        const stories = try generator.stories();
        // Its first step may say when it begins: the run is opened with it.
        const begins = stories.len > 0 and stories[0].action == .at;
        const first = stories[0..@intFromBool(begins)];
        try run.open(arena, &setup, first);
        {
            defer run.close();

            tables = try check_random_tables.Tables.open(arena, setup.db);
            defer tables.close();

            try generator.begin();
            for (first) |_| _ = try random.step_play(&run, &generator);
            // How late the crons are comes before all but the time the
            // run begins at, and so holds for the whole of it.
            for (try generator.crons_late()) |*made| {
                try run.steps.append(arena, made.*);
                if (!try random.step_play(&run, &generator)) break;
            }
            stories: for (stories[first.len..]) |*step| {
                if (run.stopped) break;
                // A worker's end says what this run's rows are, and no
                // charge another test's end said: `story_end`.
                const own: []const Step = if (step.action == .worker_end) own: {
                    const names = run.play.runner.values.names.const_slice();
                    break :own try generator.story_end(names, &step.action.worker_end);
                } else step[0..1];
                for (own) |*made| {
                    try run.steps.append(arena, made.*);
                    // The database is not the one its test had: what
                    // follows may stand on what this step did not find.
                    if (!try random.step_play(&run, &generator)) break :stories;
                }
            }
            while (run.goes_on()) {
                const names = run.play.runner.values.names.const_slice();
                const running = try run.running(arena);
                for (running) |*asked| {
                    const place = random.endings.index_of(asked.worker).?;
                    try random.asked.put(random.arena, random.endings.workers[place].name, {});
                }
                for (try generator.next(names, running)) |*step| {
                    try run.steps.append(arena, step.*);
                    if (!try random.step_play(&run, &generator)) break;
                }
            }
            // The quiet end: no more requests. What still runs is ended,
            // and the crons run once more. A step for each worker that
            // may run at once, and as many again for what their ends and
            // the crons ask for.
            for (0..quiet_steps_max) |_| {
                if (run.stopped) break;
                // One of them is an end, with the `let`s and the files that its
                // data needs: past the limit it could not be kept as a test.
                if (run.steps.items.len + 64 > check_steps.steps_max) break;
                const names = run.play.runner.values.names.const_slice();
                const steps = try generator.quiet(names, try run.running(arena));
                if (steps.len == 0) break;
                for (steps) |*step| {
                    try run.steps.append(arena, step.*);
                    if (!try random.step_play(&run, &generator)) break;
                }
            }
            try run.packs_look(setup.db);
        }
        random.requests += run.requests;
        // Of a run that a handler ended too: what it answered before that
        // is held to the same. Most runs of a project with such a handler
        // are ended by it, and it would hide the other.
        if (try random.again.step_differing(&calls)) |step| {
            try run.mistakes.append(arena, .{ .step = step, .mistake = .{
                .action = check_run.Runner.step_at(&run.steps.items[step]).text,
                .kind = .differs,
                .words = "",
            } });
        }
        return run.played(arena);
    }

    /// Play the last step of `run`. False when it did nothing, or the
    /// run is over.
    fn step_play(
        random: *Random,
        run: *Run,
        generator: *check_random_steps.Generator,
    ) !bool {
        const commits_before = random.sim.storage.commits.counter;
        const good = try run.step_play();
        const index = run.steps.items.len - 1;
        for (run.play.runner.steps.items[index].operations) |*operation| {
            if (operation.answer != .status) continue;
            try random.reached_add(operation.action, operation.answer.status);
        }
        if (!good or run.stopped) return false;
        const step = &run.steps.items[index];
        if (step.action == .worker_end) try random.ended_add(&step.action.worker_end);
        if (step.action != .request) return true;
        if (random.sim.storage.commits.counter == commits_before) return true;
        const sent = &run.play.runner.sent.?;
        const operation = run.answer_of(index).?;
        try generator.observe(step.action.request.who.text, operation.action, sent.path, sent.body);
        return true;
    }

    fn ended_add(random: *Random, end: *const check_steps.WorkerEnd) !void {
        const how: check_random_endings.How = switch (end.ending) {
            .threw => .threw,
            .no_answer => .no_answer,
            .timed_out => .timed_out,
            .named => |named| .{ .named = named.action.text },
        };
        const key = try std.mem.concat(random.arena, u8, &.{ end.worker.text, " ", how.words() });
        try random.ended.put(random.arena, key, {});
    }

    fn reached_add(random: *Random, action: []const u8, status: []const u8) !void {
        const key = try std.mem.concat(random.arena, u8, &.{ action, " ", status });
        try random.reached.put(random.arena, key, {});
        _ = random.untested.orderedRemove(action);
    }

    // =================================================================
    // A mistake
    // =================================================================

    /// Shorten the run to what makes this mistake, write it as a test and
    /// show it, unless it is one that was shown. One that the run does not
    /// make a second time is left to the other runs that made it: what an
    /// earlier run left in memory made it in this one, perhaps, and a run
    /// that asks for the same action twice makes it alone.
    fn mistake_take(
        random: *Random,
        arena: std.mem.Allocator,
        steps_all: []const Step,
        found: *const Played.Found,
    ) !void {
        for (random.known.items) |*known| if (known.same(&found.mistake)) return;
        const mistake: Mistake = .{
            .action = try random.arena.dupe(u8, found.mistake.action),
            .kind = found.mistake.kind,
            .words = try random.arena.dupe(u8, found.mistake.words),
        };
        if (random.shown == findings_shown_max) return random.also_write(&mistake);
        var tried: u32 = 0;
        for (random.once.items) |*once| tried += @intFromBool(once.same(&mistake));
        assert(tried <= once_plays_max);
        if (tried == once_plays_max) return;
        // What another CALL left in memory may come from any step, and so
        // may what became of a file.
        const steps_made = if (mistake.at_end()) steps_all else steps_all[0 .. found.step + 1];
        if (try random.shortest(arena, &mistake, steps_made)) |shorter| {
            const steps = try random.expected_fill(arena, shorter.steps, shorter.played.?.runs);
            const path = try random.file_write(arena, &mistake, steps);
            if (try random.file_show(arena, path)) {
                try random.known.append(random.arena, mistake);
                random.shown += 1;
                return;
            }
            // It fails nowhere: no test of the mistake.
            try found_delete(arena, path);
        }
        try random.once.append(random.arena, mistake);
    }

    /// The fewest steps that make the mistake on a new process; null when
    /// these do not. They are played on the process that is kept, which is
    /// quicker. But it remembers what the steps left out did: a handler
    /// that ends its process the third time it is asked would end it in one
    /// step. So what is left is played on new ones, as its test will be,
    /// and when it does not make the mistake there, all of it is.
    fn shortest(
        random: *Random,
        arena: std.mem.Allocator,
        mistake: *const Mistake,
        steps: []const Step,
    ) !?Shorter {
        assert(steps.len > 0);
        var fresh: Shorter = .{
            .random = random,
            .arena = arena,
            .mistake = mistake.*,
            .fresh = true,
            .plays_left = shorten_plays_fresh_max,
            .steps = steps,
        };
        // Two processes differ in what they remember: both are new.
        if (mistake.kind != .differs) {
            var kept = fresh;
            kept.fresh = false;
            kept.plays_left = shorten_plays_max;
            if (try kept.shorten() and try fresh.holds(kept.steps)) return fresh;
        }
        return if (try fresh.shorten()) fresh else null;
    }

    /// One past those that are shown, named.
    fn also_write(random: *Random, mistake: *const Mistake) !void {
        assert(random.shown == findings_shown_max);
        try random.known.append(random.arena, mistake.*);
        try std.io.getStdOut().writer().print("also failed    {s}: {s}\n", .{
            mistake.action, mistake.sentence(),
        });
    }

    /// The mistakes that no run made a second time, once all were tried.
    fn once_take(random: *Random) !void {
        for (random.once.items) |*mistake| {
            for (random.known.items) |*known| {
                if (known.same(mistake)) break;
            } else if (random.shown == findings_shown_max) {
                try random.also_write(mistake);
            } else {
                try random.known.append(random.arena, mistake.*);
                random.shown += 1;
                try random.once_write(mistake);
            }
        }
    }

    /// The steps with the action and the status each came to. The last
    /// one's is what a test of it would expect: `ok`, when it has that.
    fn expected_fill(
        random: *Random,
        arena: std.mem.Allocator,
        steps: []const Step,
        runs: []const StepRun,
    ) ![]const Step {
        assert(runs.len <= steps.len);
        const filled = try arena.dupe(Step, steps);
        for (filled, 0..) |*step, index| {
            const run: ?*const StepRun = if (index < runs.len) &runs[index] else null;
            switch (step.action) {
                .request => |*request| {
                    const operation = if (run) |known| request_answer(known) else null;
                    if (operation) |known| {
                        request.expected.action = .{ .text = known.action };
                    }
                    const action = request.expected.action.text;
                    request.expected.status = .{ .text = random.status_of(action, operation) };
                },
                .worker_end => |*end| {
                    const action = switch (end.ending) {
                        .named => |named| named.action.text,
                        .threw, .timed_out, .no_answer => |action| action.text,
                    };
                    const operation = if (run) |known| for (known.operations) |*operation| {
                        if (std.mem.eql(u8, operation.action, action)) break operation;
                    } else null else null;
                    end.status = .{ .text = random.status_of(action, operation) };
                    // As each of its answers, what the application told the
                    // worker, for a person to read. A step that was not
                    // played says none, and is one its test must complete.
                    const given = if (run) |known| known.given else null;
                    end.given = if (given) |known| .{ .text = known.text } else null;
                },
                .let, .at, .after, .packs, .runs_late, .expect => {},
                .plays, .page => unreachable,
            }
        }
        return filled;
    }

    fn status_of(
        random: *const Random,
        action: []const u8,
        operation: ?*const check_failure.Operation,
    ) []const u8 {
        if (operation) |known| if (known.answer == .status) return known.answer.status;
        var first: ?[]const u8 = null;
        for (random.facts.statuses) |*known| {
            if (!std.mem.eql(u8, known.action, action)) continue;
            if (std.mem.eql(u8, known.status, "ok")) return known.status;
            if (first == null) first = known.status;
        }
        // Every action has one: the build refuses it otherwise.
        return first.?;
    }

    /// Write the test under a name that neither a test of the project nor
    /// another of these has; its path.
    fn file_write(
        random: *Random,
        arena: std.mem.Allocator,
        mistake: *const Mistake,
        steps: []const Step,
    ) ![]const u8 {
        const cwd = std.fs.cwd();
        try cwd.makePath(found_path);
        const name = try std.fmt.allocPrint(random.arena, "{s}: {s}", .{
            mistake.action, mistake.sentence(),
        });
        const text = try steps_text(arena, name, steps);
        for (1..check_steps.tests_max + found_files_max) |number| {
            const file = if (number == 1)
                try std.fmt.allocPrint(arena, "{s}_{s}.test", .{
                    mistake.action, mistake.kind_name(),
                })
            else
                try std.fmt.allocPrint(arena, "{s}_{s}_{d}.test", .{
                    mistake.action, mistake.kind_name(), number,
                });
            const path = try std.fs.path.join(arena, &.{ found_path, file });
            const test_path = try std.fs.path.join(arena, &.{ tests_path, file });
            if (exists(path) or exists(test_path)) continue;
            try found_write(arena, path, text);
            return path;
        } else return error.TestsTooMany;
    }

    fn exists(path: []const u8) bool {
        std.fs.cwd().access(path, .{}) catch return false;
        return true;
    }

    /// Play a test it made as the project's own are, on new processes,
    /// and show it as one that failed. False when it does not fail so.
    fn file_show(random: *Random, arena: std.mem.Allocator, path: []const u8) !bool {
        const file = try random.file_read(arena, path) orelse return error.FoundTestRefused;
        const data = try random.data_new(arena, std.fs.path.stem(path));
        var calls: check_run.Calls = .{ .arena = arena };
        const result = try random.file_run(arena, &file, data, &calls);
        const failure = result.failure orelse failure: {
            const step = try random.again.step_differing(&calls) orelse return false;
            break :failure check_again.failure_of(&file.written, step, result.names);
        };
        const keep = try std.fmt.allocPrint(arena, "mv {s} {s}/", .{ path, tests_path });
        try check_play.failure_write(arena, &file, data, &result, &failure, keep);
        return true;
    }

    /// Play a test it made, in `data`, on new processes, and hold it to
    /// what it says, as one in `tests/` is.
    fn file_run(
        random: *Random,
        arena: std.mem.Allocator,
        file: *const check_notes.File,
        data: []const u8,
        calls: *check_run.Calls,
    ) !check_run.Result {
        var setup = random.setup_of(try data_folder.database_path(arena, data));
        setup.expects = true;
        setup.calls = calls;
        var ahead: check_play.Ahead = .{ .tests_left = 1 };
        setup.handlers_started = try ahead.take(random.allocator, random.handlers);
        try random.again.restart();
        return check_run.run(arena, &setup, &file.written);
    }

    /// Null when the project is no longer what the test was made for.
    fn file_read(
        random: *Random,
        arena: std.mem.Allocator,
        path: []const u8,
    ) !?check_notes.File {
        const content = try std.fs.cwd().readFileAlloc(arena, path, check_steps.file_size_max);
        var storage = try random.made.storage(App.Storage);
        defer storage.deinit();

        var refusals: check_refusal.Refusals = .{};
        // A person may have edited it, and played a list in it.
        const read = try check_play.test_read(
            arena,
            &storage,
            random.lists,
            content,
            &refusals,
        );
        const written = read.written orelse return null;
        assert(refusals.total == 0);
        return .{ .path = path, .content = content, .written = written };
    }

    /// One that does not come again on a new process: what the handlers
    /// kept in memory made it, and no test can show that.
    fn once_write(random: *Random, mistake: *const Mistake) !void {
        _ = random;
        try std.io.getStdOut().writer().print("failed: {s}: {s}\n" ++
            "  = {s}\n" ++
            "  = it came once, and not when the same requests were sent to a new process: " ++
            "look for\n    a variable outside the functions that a request changes\n\n", .{
            mistake.action, mistake.sentence(), mistake.words,
        });
    }

    // =================================================================
    // Those found before
    // =================================================================

    fn found_files_play(random: *Random) !void {
        var dir = std.fs.cwd().openDir(found_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close();

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var entries = dir.iterate();
        while (try entries.next()) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".test")) continue;
            try names.append(random.arena, try random.arena.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, name_before);
        for (names.items[0..@min(names.items.len, found_files_max)]) |name| {
            var arena_instance = std.heap.ArenaAllocator.init(random.allocator);
            defer arena_instance.deinit();

            const arena = arena_instance.allocator();
            try random.found_file_play(arena, try std.fs.path.join(arena, &.{
                found_path, name,
            }));
        }
    }

    fn name_before(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    fn found_file_play(random: *Random, arena: std.mem.Allocator, path: []const u8) !void {
        const stderr = std.io.getStdErr().writer();
        const own = try found_own(arena, path);
        const file = try random.file_read(arena, path) orelse {
            if (!own) return random.found_refused(arena, path);
            // Its actions or its tables are gone, and the mistake with
            // them.
            try found_delete(arena, path);
            try stderr.print("note: {s} no longer fits the project, and is removed\n", .{path});
            return;
        };
        var shorter: Shorter = .{
            .random = random,
            .arena = arena,
            .mistake = null,
            .fresh = true,
            .plays_left = 1,
            .steps = file.written.steps,
        };
        const played = try shorter.play(arena, file.written.steps);
        if (played.mistakes.len > 0) {
            const mistake = &played.mistakes[0].mistake;
            try random.known.append(random.arena, .{
                .action = try random.arena.dupe(u8, mistake.action),
                .kind = mistake.kind,
                .words = try random.arena.dupe(u8, mistake.words),
            });
            random.shown += 1;
            // What an action tells a worker may have changed since: held to
            // the old, the test would fail for that and not for its mistake.
            if (own and played.steps.len == file.written.steps.len) {
                try random.found_write_filled(arena, path, &file, &played);
            }
            if (!try random.file_show(arena, path)) try random.once_write(mistake);
            return;
        }
        // It holds now. What its last step came to is what a test of it
        // says from here on. One a person has changed says what they wrote.
        if (own and played.steps.len == file.written.steps.len) {
            try random.found_write_filled(arena, path, &file, &played);
        }
        try random.held_write(arena, path);
    }

    /// The test at `path`, with what each of its steps came to now.
    fn found_write_filled(
        random: *Random,
        arena: std.mem.Allocator,
        path: []const u8,
        file: *const check_notes.File,
        played: *const Played,
    ) !void {
        const steps = try random.expected_fill(arena, played.steps, played.runs);
        const text = try steps_text(arena, file.written.name.text, steps);
        try found_write(arena, path, text);
    }

    /// Write a test in `found_path`, and the copy that says it is ours.
    fn found_write(arena: std.mem.Allocator, path: []const u8, text: []const u8) !void {
        const cwd = std.fs.cwd();
        try cwd.makePath(found_written_path);
        // The copy first: a file with no copy is taken for a person's, and
        // kept, where a copy of what was never written would give a
        // person's file of that name away.
        try cwd.writeFile(.{ .sub_path = try found_written_of(arena, path), .data = text });
        try cwd.writeFile(.{ .sub_path = path, .data = text });
    }

    /// Delete a test that `check` wrote, and its copy.
    fn found_delete(arena: std.mem.Allocator, path: []const u8) !void {
        try std.fs.cwd().deleteFile(path);
        try std.fs.cwd().deleteFile(try found_written_of(arena, path));
    }

    fn found_written_of(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
        assert(std.mem.startsWith(u8, path, found_path));
        return std.fs.path.join(arena, &.{ found_written_path, std.fs.path.basename(path) });
    }

    /// Whether the test at `path` is as `check` wrote it: the same bytes
    /// as its copy. With no copy, or another's, it is a person's: in doubt
    /// it is kept.
    fn found_own(arena: std.mem.Allocator, path: []const u8) !bool {
        const cwd = std.fs.cwd();
        const size_max = check_steps.file_size_max;
        const copy_path = try found_written_of(arena, path);
        const copy = cwd.readFileAlloc(arena, copy_path, size_max) catch |err| switch (err) {
            error.FileNotFound, error.FileTooBig => return false,
            else => return err,
        };
        const text = cwd.readFileAlloc(arena, path, size_max) catch |err| switch (err) {
            error.FileTooBig => return false,
            else => return err,
        };
        return std.mem.eql(u8, copy, text);
    }

    /// A test in `found_path` that a person changed, and that cannot be
    /// read as a test: a slip of the hand, or an action that is gone. It
    /// is their work, so it stays as it is, and is refused as a test of
    /// `tests/` is, with each line that is wrong. `check` fails until it is
    /// mended or deleted.
    fn found_refused(random: *Random, arena: std.mem.Allocator, path: []const u8) !void {
        const content = try std.fs.cwd().readFileAlloc(arena, path, check_steps.file_size_max);
        var storage = try random.made.storage(App.Storage);
        defer storage.deinit();

        var refusals: check_refusal.Refusals = .{};
        const read = try check_play.test_read(arena, &storage, random.lists, content, &refusals);
        assert(read.written == null);
        var buffered = std.io.bufferedWriter(std.io.getStdErr().writer());
        const writer = buffered.writer();
        try refusals.write(writer, .{ .path = path, .content = content });
        try command_error.write(writer, .test_damaged, "{s} is not as `check` wrote it, and " ++
            "cannot be read as a test: it is kept as it is, and was not played\n" ++
            "  = help: mend the line above; or, if you do not want it, `rm {s}`\n", .{
            path, path,
        });
        try buffered.flush();
        random.refused += 1;
    }

    /// Say that a test no longer fails, and to keep it. Played first as it
    /// is when it is kept: that its mistake is gone is not that it passes.
    /// A worker it asked for may still run at its end, or a route refuse
    /// now what it sends. What it needs is said in the words of a test
    /// that fails so, and is the person's to write.
    fn held_write(random: *Random, arena: std.mem.Allocator, path: []const u8) !void {
        const file = try random.file_read(arena, path) orelse return error.FoundTestRefused;
        const data = try random.data_new(arena, std.fs.path.stem(path));
        var calls: check_run.Calls = .{ .arena = arena };
        const result = try random.file_run(arena, &file, data, &calls);

        var buffered = std.io.bufferedWriter(std.io.getStdErr().writer());
        const writer = buffered.writer();
        if (result.failure) |failure| {
            const place = build_diagnostic.location(file.content, failure.at.at);
            try writer.print("note: {s} no longer fails as it did, and does not pass as a test " ++
                "yet:\n  line {d}: ", .{ path, place.line });
            try held_line_write(writer, failure.label);
            var lines = std.mem.splitScalar(u8, failure.note orelse "", '\n');
            while (lines.next()) |line| {
                if (line.len == 0) continue;
                try writer.writeAll("  ");
                try held_line_write(writer, line);
            }
            try held_additions_write(writer, &file, failure.additions);
            try writer.print("  Keep it, and mend that in it: mv {s} {s}/\n", .{
                path, tests_path,
            });
        } else {
            try writer.print("note: {s} no longer fails. Keep it as a test: mv {s} {s}/\n", .{
                path, path, tests_path,
            });
        }
        try buffered.flush();
    }

    /// The lines it lacks, each whole: to be pasted.
    fn held_additions_write(
        writer: anytype,
        file: *const check_notes.File,
        additions: []const check_failure.Addition,
    ) !void {
        for (additions) |*addition| {
            const step = &file.written.steps[addition.step];
            const played = step.played;
            const line = build_diagnostic.location(
                if (played) |list| list.content else file.content,
                step.line.at,
            ).line;
            const path = if (played) |list| list.path else file.path;
            try writer.print("  add under {s}:{d}\n    ", .{ path, line });
            try build_diagnostic.printable_write(writer, addition.text, std.math.maxInt(u32));
            try writer.writeAll("\n");
        }
    }

    fn held_line_write(writer: anytype, line: []const u8) !void {
        try build_diagnostic.printable_write(writer, line, held_line_max);
        try writer.writeAll("\n");
    }

    // =================================================================
    // The report
    // =================================================================

    /// The endings no run gave a worker: an action it names that no test
    /// ends it with, which has no data to be played with; and those the
    /// runs did not come to, because none asked for the worker, or too
    /// few of them for every ending's turn to come.
    fn report_endings(random: *Random, writer: anytype) !void {
        var lines: u32 = 0;
        for (random.endings.workers) |*worker| {
            for (worker.unshown) |action| {
                lines += 1;
                if (lines > unreached_shown_max) continue;
                try ending_line(writer, worker.name, action, "a test that ends it so says " ++
                    "what its data is");
            }
            if (!random.asked.contains(worker.name)) {
                lines += 1;
                if (lines > unreached_shown_max) continue;
                try ending_line(writer, worker.name, "", "no run asked for it");
                continue;
            }
            for (worker.endings) |how| {
                const key = try std.mem.concat(random.arena, u8, &.{
                    worker.name, " ", how.words(),
                });
                if (random.ended.contains(key)) continue;
                lines += 1;
                if (lines > unreached_shown_max) continue;
                try ending_line(writer, worker.name, how.words(), "too few runs asked for it");
            }
        }
        if (lines > unreached_shown_max) {
            try writer.print("never ended    {d} more\n", .{lines - unreached_shown_max});
        }
    }

    fn report_write(random: *Random) !void {
        var buffered = std.io.bufferedWriter(std.io.getStdOut().writer());
        const writer = buffered.writer();
        var unreached: std.ArrayListUnmanaged([]const u8) = .empty;
        for (random.facts.statuses) |*known| {
            const key = try std.mem.concat(random.arena, u8, &.{ known.action, " ", known.status });
            if (random.reached.contains(key)) continue;
            // Said above, of all its statuses.
            if (random.untested.contains(known.action)) continue;
            try unreached.append(random.arena, key);
        }
        try missed_write(writer, random.untested.keys(), unreached.items);
        try random.report_endings(writer);
        try writer.print("{d} random requests in {d} runs: ", .{ random.requests, runs_count });
        const count = random.known.items.len;
        if (count == 0) {
            try writer.writeAll("nothing went wrong");
        } else {
            try writer.print("{d} {s} found", .{
                count, if (count == 1) "mistake" else "mistakes",
            });
        }
        // `check` fails for it (`found_refused`): the last line, which is
        // the one that is read, does not say that all is well.
        if (random.refused > 0) {
            try writer.print("; {d} {s} in " ++ found_path ++ "/ refused, see above", .{
                random.refused, if (random.refused == 1) "test" else "tests",
            });
        }
        try writer.writeAll("\n");
        try buffered.flush();
    }
};

/// Whether this process is a copy that makes random runs. What goes wrong
/// in one comes back as a finding, and the first process shows it once,
/// with the server's own line when it plays the found test: a copy that
/// printed the server's errors would print one for each of the hundred
/// times its runs came to the same mistake (`check_main.zig`'s log).
pub var lane_process: bool = false;

/// How a process ended that did not end well, from what `waitpid` said
/// of it: the error that follows can only guess.
fn lane_ended_text(buffer: *[64]u8, status: u32) []const u8 {
    if (std.posix.W.IFSIGNALED(status)) {
        return std.fmt.bufPrint(buffer, "was ended by signal {d}", .{
            std.posix.W.TERMSIG(status),
        }) catch unreachable;
    }
    assert(std.posix.W.IFEXITED(status));
    return std.fmt.bufPrint(buffer, "ended with exit code {d}", .{
        std.posix.W.EXITSTATUS(status),
    }) catch unreachable;
}

test "random: how a process of the runs ended is said" {
    var buffer: [64]u8 = undefined;
    // What `waitpid` gives for a kill, an abort and an exit of 1.
    try std.testing.expectEqualStrings("was ended by signal 9", lane_ended_text(&buffer, 9));
    try std.testing.expectEqualStrings("was ended by signal 6", lane_ended_text(&buffer, 6 | 0x80));
    try std.testing.expectEqualStrings("ended with exit code 1", lane_ended_text(&buffer, 0x100));
}

/// The line of an ending no run gave, and why.
fn ending_line(writer: anytype, worker: []const u8, how: []const u8, why: []const u8) !void {
    try writer.print("never ended    {s}{s}{s}: {s}\n", .{
        worker, if (how.len > 0) " " else "", how, why,
    });
}

/// What a status no request reached is: the line is read by somebody who
/// has not read the guide. Every status but `ok` is a refusal.
const unreached_refusal = "a refusal nobody has seen work, or one that cannot happen";
const unreached_ok = "nobody has seen this action work";

fn unreached_why(key: []const u8) []const u8 {
    assert(key.len > 0);
    return if (std.mem.endsWith(u8, key, " ok")) unreached_ok else unreached_refusal;
}

/// The actions nothing sent and the statuses nothing reached: of each the
/// first `unreached_shown_max`, and how many more.
fn missed_write(
    writer: anytype,
    untested: []const []const u8,
    unreached: []const []const u8,
) !void {
    const max = unreached_shown_max;
    for (untested[0..@min(untested.len, max)]) |action| {
        try writer.print("never sent     {s}: a test that sends it says what its data is\n", .{
            action,
        });
    }
    if (untested.len > max) {
        try writer.print("never sent     {d} more: grep \"NOT REACHED\" audit.txt\n", .{
            untested.len - max,
        });
    }
    for (unreached[0..@min(unreached.len, max)]) |key| {
        try writer.print("never reached  {s}: {s}\n", .{ key, unreached_why(key) });
    }
    if (unreached.len > max) {
        try writer.print("never reached  {d} more: grep \"NOT REACHED\" audit.txt\n", .{
            unreached.len - max,
        });
    }
}

/// The operation that answered a request; null when no action took it.
fn request_answer(run: *const StepRun) ?*const check_failure.Operation {
    return for (run.operations) |*operation| {
        if (operation.kind != .request) continue;
        // Turned away by its route: nothing of it is left.
        break if (operation.refused()) null else operation;
    } else null;
}

/// A run being played, whether its steps are made as it goes or known.
const Run = struct {
    arena: std.mem.Allocator,
    play: check_run.Play,
    written: check_steps.Test,
    steps: std.ArrayListUnmanaged(Step),
    good: std.ArrayListUnmanaged(bool),
    mistakes: std.ArrayListUnmanaged(Played.Found),
    requests: u32,
    /// Nothing more can be asked of it.
    stopped: bool,
    /// What each step came to, once it is over.
    runs: []const StepRun,

    fn open(
        run: *Run,
        arena: std.mem.Allocator,
        setup: *const check_run.Setup,
        first: []const Step,
    ) !void {
        assert(!setup.expects);
        run.* = .{
            .arena = arena,
            .play = undefined,
            .written = .{ .name = .{ .text = "random" }, .steps = &.{} },
            .steps = .empty,
            .good = .empty,
            .mistakes = .empty,
            .requests = 0,
            .stopped = false,
            .runs = &.{},
        };
        try run.steps.appendSlice(arena, first);
        run.written.steps = run.steps.items;
        try run.play.open(arena, setup, &run.written);
    }

    fn close(run: *Run) void {
        run.runs = run.play.runner.steps.items;
        run.play.close();
        assert(run.runs.len == run.good.items.len);
    }

    /// The most steps, and names, are a test's: it may be kept as one.
    fn goes_on(run: *const Run) bool {
        if (run.stopped) return false;
        // Room for the `let`s and the files of one more request.
        if (run.steps.items.len + 64 > check_steps.steps_max) return false;
        return run.requests < run_requests;
    }

    /// Play the step after the last one played. False when it did
    /// nothing that another run of it would do.
    fn step_play(run: *Run) !bool {
        const index = run.play.runner.steps.items.len;
        assert(index < run.steps.items.len);
        run.written.steps = run.steps.items;
        const step = &run.steps.items[index];
        const failure = try run.play.step(@intCast(index));
        const runner = &run.play.runner;
        var good = failure == null;
        if (step.action == .request) {
            run.requests += 1;
            if (run.answer_of(index) == null) good = false;
        }
        if (runner.stopped) |err| {
            run.stopped = true;
            // More crons than a step may run are nobody's mistake.
            good = switch (err) {
                error.StepTooLong => false,
                else => true,
            };
            if (good) try run.mistakes.append(run.arena, .{ .step = @intCast(index), .mistake = .{
                .action = if (runner.sim.call_operation) |operation|
                    @tagName(operation)
                else
                    check_run.Runner.step_at(step).text,
                .kind = .stopped,
                .words = failure.?.label,
            } });
        }
        for (runner.steps.items[index].operations) |*operation| {
            const mistake = try mistake_of(run.arena, operation) orelse continue;
            if (!run.made(&mistake)) try run.mistakes.append(run.arena, .{
                .step = @intCast(index),
                .mistake = mistake,
            });
        }
        try run.good.append(run.arena, good);
        return good;
    }

    /// The run has come to its end: what of its files is wrong.
    fn packs_look(run: *Run, db: [:0]const u8) !void {
        if (run.stopped) return;
        const found = try check_packs.look(&run.play.runner, db) orelse return;
        try run.mistakes.append(run.arena, .{ .step = found.step, .mistake = .{
            .action = found.action,
            .kind = .{ .file = found.kind },
            .words = "",
        } });
    }

    fn made(run: *const Run, mistake: *const Mistake) bool {
        for (run.mistakes.items) |*found| if (found.mistake.same(mistake)) return true;
        return false;
    }

    fn answer_of(run: *const Run, index: usize) ?*const check_failure.Operation {
        return request_answer(&run.play.runner.steps.items[index]);
    }

    /// The workers that run and that a step can end.
    fn running(run: *Run, arena: std.mem.Allocator) ![]const check_random_steps.Running {
        const sim = run.play.runner.sim;
        var found: std.ArrayListUnmanaged(check_random_steps.Running) = .empty;
        for (&sim.server.worker_dispatch.entries, 0..) |*entry, index| {
            if (entry.state != .in_flight) continue;
            const dispatch = sim.server.pending_index.find(entry.dispatch_id()).?;
            // A step names a worker by its kind and id: of two alike it
            // could not say which ends.
            const alone = run.play.runner.run_of(dispatch.name_slice(), dispatch.entity_id());
            if (alone != .one) continue;
            const ticks = sim.worker_ticks_left(index).?;
            try found.append(arena, .{
                .worker = try arena.dupe(u8, dispatch.name_slice()),
                .id = dispatch.entity_id(),
                .seconds_left = @as(u64, ticks) * constants.tick_ms / std.time.ms_per_s + 1,
            });
        }
        return found.items;
    }

    /// What it came to, without the steps that did nothing.
    fn played(run: *Run, arena: std.mem.Allocator) !Played {
        assert(run.good.items.len <= run.steps.items.len);
        var steps: std.ArrayListUnmanaged(Step) = .empty;
        var runs: std.ArrayListUnmanaged(StepRun) = .empty;
        const places = try arena.alloc(u32, run.good.items.len);
        for (run.good.items, places, 0..) |good, *place, index| {
            place.* = @intCast(steps.items.len);
            if (!good) continue;
            try steps.append(arena, run.steps.items[index]);
            try runs.append(arena, run.runs[index]);
        }
        var mistakes: std.ArrayListUnmanaged(Played.Found) = .empty;
        for (run.mistakes.items) |*found| {
            // Made by a step that is left out: a cron's, beside a request
            // no action took.
            if (!run.good.items[found.step]) continue;
            try mistakes.append(arena, .{
                .mistake = found.mistake,
                .step = places[found.step],
            });
        }
        return .{ .steps = steps.items, .runs = runs.items, .mistakes = mistakes.items };
    }
};

/// What is wrong with an operation, when that is the application's.
fn mistake_of(arena: std.mem.Allocator, operation: *const check_failure.Operation) !?Mistake {
    if (operation.answer != .failed) return null;
    // Most of what is made up is what no page sends: a `route` that
    // refuses it does right. One that returns nothing is a mistake.
    if (operation.refused()) return null;
    const failed = &operation.answer.failed;
    // The server had no room, or the simulation no time: production's to
    // hold, and nothing of the code's.
    if (failure_record.kind_of(failed.cause) == .infrastructure) return null;
    // A file named long after it was added, or one that another request
    // saved: what is made up does both, and the server refuses it of a
    // visitor too, whatever the code does.
    if (failed.cause.of_pack()) return null;
    const end = std.mem.indexOfScalar(u8, failed.text, '\n') orelse failed.text.len;
    return .{
        .action = operation.action,
        .kind = .{ .failed = failed.cause },
        .words = try words_of(arena, failed.text[0..end]),
    };
}

/// A line without what differs from one run to the next: each number and
/// id is `#`, and so is what is in quotes.
fn words_of(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    var made: std.ArrayListUnmanaged(u8) = .empty;
    var pos: usize = 0;
    while (pos < line.len) {
        const byte = line[pos];
        if (byte == '"') {
            const close = std.mem.indexOfScalarPos(u8, line, pos + 1, '"') orelse line.len - 1;
            try made.appendSlice(arena, "\"#\"");
            pos = close + 1;
            continue;
        }
        var end = pos;
        var digits = false;
        while (end < line.len and std.ascii.isHex(line[end])) : (end += 1) {
            if (std.ascii.isDigit(line[end])) digits = true;
        }
        if (digits) {
            try made.append(arena, '#');
            pos = end;
        } else {
            end = @max(end, pos + 1);
            try made.appendSlice(arena, line[pos..end]);
            pos = end;
        }
    }
    return made.items;
}

/// A mistake's run being made shorter: steps are left out, and then
/// parts of what the requests say, as long as the mistake comes.
const Shorter = struct {
    random: *Random,
    arena: std.mem.Allocator,
    /// Null when what a run comes to is to be seen (`found_file_play`).
    mistake: ?Mistake,
    /// Each play on new processes, and each CALL given again (`play`).
    fresh: bool,
    plays_left: u32,
    /// The shortest that makes it, and what it came to.
    steps: []const Step,
    played: ?Played = null,

    /// False when the run does not make it a second time.
    fn shorten(shorter: *Shorter) !bool {
        if (!try shorter.holds(shorter.steps)) return false;
        switch (shorter.mistake.?.kind) {
            .differs => try shorter.action_follow(),
            // No one step of it is the one to follow.
            .file => {},
            .failed, .stopped => try shorter.names_follow(),
        }
        var size = @max(1, shorter.steps.len / 2);
        // Bounded by the plays: each turn makes one at least, or ends.
        while (shorter.plays_left > 0) {
            const before = shorter.steps.len;
            try shorter.steps_remove(size);
            if (size > 1) {
                size = @max(1, size / 2);
            } else if (shorter.steps.len == before) break;
        }
        try shorter.bodies_shorten();
        return true;
    }

    /// Try the steps that share a `$name` with the last one, then those
    /// that share one with these: most often the first few of all that
    /// is needed, found in one play.
    fn names_follow(shorter: *Shorter) !void {
        const steps = shorter.steps;
        // A third round takes nearly all of a run.
        for ([_]u32{ 1, 2 }) |rounds| {
            const left = try check_random_less.steps_sharing(shorter.arena, steps, rounds);
            if (left.len > 0 and try shorter.holds(left)) return;
        }
    }

    /// Try the requests of the action that answers otherwise, alone: most
    /// often what it remembers is what it was asked itself. There are few
    /// plays to find that with (`shorten_plays_fresh_max`).
    fn action_follow(shorter: *Shorter) !void {
        const mistake = &shorter.mistake.?;
        assert(mistake.kind == .differs);
        const runs = shorter.played.?.runs;
        assert(runs.len >= shorter.steps.len);
        var asked: std.ArrayListUnmanaged(Step) = .empty;
        for (shorter.steps, runs[0..shorter.steps.len]) |*step, *run| {
            const operation = request_answer(run) orelse continue;
            if (!std.mem.eql(u8, operation.action, mistake.action)) continue;
            try asked.append(shorter.arena, step.*);
        }
        const left = try check_random_less.steps_standing(
            shorter.arena,
            shorter.steps,
            asked.items,
        );
        if (left.len > 0) _ = try shorter.holds(left);
    }

    /// Leave out each part of so many steps, from the last to the first.
    fn steps_remove(shorter: *Shorter, size: usize) !void {
        assert(size > 0);
        // What comes last makes the mistake.
        const last: usize = if (shorter.mistake.?.at_end()) 0 else 1;
        var end = shorter.steps.len - last;
        while (end > 0 and shorter.plays_left > 0) {
            const start = end -| size;
            var fewer: std.ArrayListUnmanaged(Step) = .empty;
            try fewer.appendSlice(shorter.arena, shorter.steps[0..start]);
            try fewer.appendSlice(shorter.arena, shorter.steps[end..]);
            const left = try check_random_less.steps_standing(
                shorter.arena,
                shorter.steps,
                fewer.items,
            );
            if (left.len > 0) _ = try shorter.holds(left);
            end = @min(start, shorter.steps.len - last);
        }
    }

    /// Leave out fields of the requests, elements of their lists, and
    /// the ends of their long texts.
    fn bodies_shorten(shorter: *Shorter) !void {
        for (0..shorter.steps.len) |index| {
            if (index >= shorter.steps.len) return;
            const step = &shorter.steps[index];
            if (step.action != .request) continue;
            const text = step.action.request.body orelse continue;
            const body = try check_random_inputs.json_read(shorter.arena, text.text);
            // Bounded by the plays.
            var place: u32 = 0;
            var current = body;
            while (shorter.plays_left > 0) {
                var counter = place;
                const less = try check_random_less.json_less(
                    shorter.arena,
                    current,
                    &counter,
                ) orelse break;
                const steps = try shorter.arena.dupe(Step, shorter.steps);
                steps[index].action.request.body = .{
                    .text = try check_random_steps.data_text(shorter.arena, less),
                };
                const count = shorter.steps.len;
                if (try shorter.holds(steps)) current = less else place += 1;
                if (shorter.steps.len != count) return;
            }
        }
    }

    /// Whether these steps make the mistake; they are then the shortest
    /// known, to the step that makes it.
    fn holds(shorter: *Shorter, steps: []const Step) !bool {
        assert(steps.len > 0);
        if (shorter.plays_left == 0) return false;
        shorter.plays_left -= 1;
        const mistake = &shorter.mistake.?;
        const played = try shorter.play(shorter.arena, steps);
        for (played.mistakes) |*found| {
            if (!found.mistake.same(mistake)) continue;
            const count = if (mistake.at_end()) steps.len else found.step + 1;
            // Each step before it did what it is there for.
            if (played.steps.len < count) return false;
            for (steps[0..count], played.steps[0..count]) |*a, *b| {
                if (!std.meta.eql(a.action, b.action)) return false;
            }
            shorter.steps = steps[0..count];
            shorter.played = played;
            return true;
        }
        return false;
    }

    /// Play steps that are known, to their end: when `fresh`, on processes
    /// that were asked nothing before, and each CALL is given again.
    fn play(
        shorter: *Shorter,
        arena: std.mem.Allocator,
        steps: []const Step,
    ) !Played {
        const random = shorter.random;
        const data = try random.data_new(arena, "shorter");
        var calls: check_run.Calls = .{ .arena = arena };
        var setup = random.setup_of(try data_folder.database_path(arena, data));
        var ahead: check_play.Ahead = .{ .tests_left = 1 };
        if (shorter.fresh) {
            // Both load the project at the same time.
            try random.again.restart();
            setup.handlers_started = try ahead.take(random.allocator, random.handlers);
            setup.calls = &calls;
        } else {
            setup.handlers_kept = &random.kept;
        }
        var run: Run = undefined;
        try run.open(arena, &setup, steps);
        {
            defer run.close();

            for (steps) |_| {
                if (!try run.step_play() or run.stopped) break;
                const wanted = shorter.mistake orelse continue;
                if (run.made(&wanted)) break;
            }
            try run.packs_look(setup.db);
        }
        if (shorter.fresh) {
            if (try random.again.step_differing(&calls)) |step| {
                try run.mistakes.append(arena, .{ .step = step, .mistake = .{
                    .action = check_run.Runner.step_at(&run.steps.items[step]).text,
                    .kind = .differs,
                    .words = "",
                } });
            }
        }
        return run.played(arena);
    }
};

// =====================================================================
// Tests
// =====================================================================

const testing = std.testing;

test "random: what was missed is a screen: twenty of each kind, and how many more" {
    const sent = "never sent     pay: a test that sends it says what its data is\n";
    const reached = "never reached  pay refused: a refusal nobody has seen work, or one that " ++
        "cannot happen\n";
    const sent_more = "never sent     {d} more: grep \"NOT REACHED\" audit.txt\n";
    const reached_more = "never reached  {d} more: grep \"NOT REACHED\" audit.txt\n";
    const max = unreached_shown_max;

    for ([_][2]u32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ max, max }, .{
        max + 1, max,
    }, .{ max, max + 1 }, .{ 3 * max, 2 * max } }) |counts| {
        var expected = std.ArrayList(u8).init(testing.allocator);
        defer expected.deinit();

        var written = std.ArrayList(u8).init(testing.allocator);
        defer written.deinit();

        for (0..@min(counts[0], max)) |_| try expected.appendSlice(sent);
        if (counts[0] > max) try expected.writer().print(sent_more, .{counts[0] - max});
        for (0..@min(counts[1], max)) |_| try expected.appendSlice(reached);
        if (counts[1] > max) try expected.writer().print(reached_more, .{counts[1] - max});

        const actions: [3 * max][]const u8 = @splat("pay");
        const keys: [3 * max][]const u8 = @splat("pay refused");
        try missed_write(written.writer(), actions[0..counts[0]], keys[0..counts[1]]);
        try testing.expectEqualStrings(expected.items, written.items);
    }

    // `ok` is no refusal.
    var written = std.ArrayList(u8).init(testing.allocator);
    defer written.deinit();

    try missed_write(written.writer(), &.{}, &.{ "pay ok", "pay look" });
    try testing.expectEqualStrings(
        "never reached  pay ok: nobody has seen this action work\n" ++
            "never reached  pay look: a refusal nobody has seen work, or one that cannot " ++
            "happen\n",
        written.items,
    );
}

test "random: a mistake is known again by its words, whatever its ids" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const pairs = [_][3][]const u8{
        .{
            "no row 00ab4f1e for \"zoe\" at handlers/buy.ts:45:3",
            "no row 7 for \"ann\" at handlers/buy.ts:51:9",
            "no row # for \"#\" at handlers/buy.ts:#:#",
        },
        // A word of letters a to f is a word, and a quote may not close.
        .{ "a bad face", "a bad face", "a bad face" },
        .{ "cut \"at the en", "cut \"at", "cut \"#\"" },
        .{ "", "", "" },
    };
    for (pairs) |pair| {
        try testing.expectEqualStrings(pair[2], try words_of(arena, pair[0]));
        try testing.expectEqualStrings(pair[2], try words_of(arena, pair[1]));
    }
    const unique = try words_of(arena, "UNIQUE constraint failed: orders.id");
    const check = try words_of(arena, "CHECK constraint failed: total >= 0");
    try testing.expect(!std.mem.eql(u8, unique, check));
}

test "random: what the server had no room or time for, or refused as a route does, is no mistake" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var mistakes: u32 = 0;
    for (std.enums.values(failure_record.Cause)) |cause| {
        const operation: check_failure.Operation = .{
            .kind = .request,
            .action = "buy",
            .reference = 1,
            .answer = .{ .failed = .{ .cause = cause, .text = "said\nat x.ts:1" } },
        };
        const mistake = try mistake_of(arena, &operation);
        const known = failure_record.kind_of(cause) != .infrastructure and
            !cause.of_visitor() and !cause.of_pack();
        try testing.expectEqual(known, mistake != null);
        if (mistake) |found| {
            mistakes += 1;
            try testing.expectEqualStrings("said", found.words);
            try testing.expect(found.same(&found));
        }
    }
    try testing.expect(mistakes > 0);

    // A route that refused it is no action's answer; one that returned
    // nothing is.
    for ([_]failure_record.Cause{ .route_null, .route_id_malformed, .route_nothing }) |cause| {
        const operations = [_]check_failure.Operation{.{
            .kind = .request,
            .action = "buy",
            .reference = 1,
            .answer = .{ .failed = .{ .cause = cause, .text = "said" } },
        }};
        const answered = request_answer(&.{
            .operations = &operations,
            .ran = operations.len,
            .log_end = 0,
            .log_op_next = 0,
            .commits_end = 0,
        });
        try testing.expectEqual(cause == .route_nothing, answered != null);
    }
}
