//! Worker lifecycle fuzzer: dispatches, runs and their ends, through the
//! real server, checked against a model after every tick.
//!
//! A worker's life crosses the whole server: a request's handle
//! dispatches it (a log entry), a worker process runs it (a worker
//! slot, its CALL, the queries it asks), its end is recorded (entry 5)
//! and submits an operation that runs in the request process (a
//! pipeline slot), and that operation's commit resolves it (another log
//! entry). Any of those processes may die between any two steps, the
//! log may stop taking writes, and the server may restart from its log,
//! between ticks or at a COMMIT. `worker_dispatch_fuzz.zig` drives the
//! worker slots alone and `sidecar_answer_fuzz.zig` the bytes of each
//! answer; the scripted tests (`sim_sidecar_workers.zig`) walk each
//! path once. This fuzzer interleaves them at random.
//!
//! The setup. The sidecar simulation's harness (`sim_sidecar_harness.zig`),
//! as its tests use it: a whole server over `SimIO`, SQLite in memory,
//! a log on disk, the simulated request process and two worker
//! processes. In `tiger-fuzz-sidecar`, compiled with the sidecar
//! simulation's project. The harness calls this fuzzer after every
//! tick (`TestHarness.tick_observer`), the ticks its own helpers run
//! included, so the model sees the server between any two ticks. The
//! failure operation's handle records the failure as an application
//! does: a row of its body, in its transaction
//! (`SimSidecar.submitted_failure_rows`), in a table with no unique
//! constraint. Each dispatch's data names it (`post`, `i`).
//!
//! Each step, at random (weights drawn per seed: swarm testing):
//!
//! - a request whose handle dispatches none, one or two workers;
//! - the worker processes that are gone connect again, or one dies;
//! - a worker process writes on its socket what the bus cannot read (a
//!   frame with a wrong checksum, one past the longest): the bus closes
//!   the connection on its own, and the process runs on until the kill
//!   the server asks at the close;
//! - the request process dies, and another takes its place, with the
//!   same code or, now and then, other code (a deploy, which releases
//!   the dispatches held);
//! - the next submitted operation dispatches a worker of its own;
//! - for a stretch, every submitted operation dispatches one worker (a
//!   chain) or two (a fan-out, which the server refuses: it takes its
//!   dispatch's place, and has room for one); the first stretch fans
//!   out;
//! - the server restarts from its log (at a rate drawn per seed), or
//!   dies at its next COMMIT, or right after a run's end is recorded;
//! - the log stops taking writes (a failed write), and the server is
//!   restarted some steps later;
//! - the request process's mood changes: its submitted operations
//!   commit, throw in their handle or their prefetch, write a row that
//!   is taken, never answer (the time limit ends them), or answer with
//!   bytes the server refuses.
//!
//! Each worker process plays its run as a plan drawn when the run
//! starts: some queries (none, a few, many, exactly the most, or one
//! past it), then an end (it names an operation, names none, names one
//! it may not, throws, answers bytes no worker host writes, says
//! nothing until its deadline, or dies), and, if the server stops the
//! run, an answer to the stop (it says its function settled, its late
//! RESULT, a QUERY it began, nothing until its kill, or it dies).
//!
//! The model: every dispatch the log records, what its run answered,
//! the end the log holds for it (entry 5), and every run, submission
//! and terminal entry seen. After every tick, by the names the server's
//! code gives them:
//!
//! - I1: a dispatch is resolved by exactly one terminal entry
//!   (completion, completion_failure, run_named_none; dead_dispatch is
//!   never written), of the kind its end calls for, and the pending
//!   index holds exactly the dispatches the log has not resolved.
//! - I2: a dispatch's worker runs at most once: never again after a
//!   restart, and never one the restarted server read from its log.
//! - I3: a run's end is what its process answered (or no_answer when
//!   it said nothing in time, died, or the server restarted before its
//!   end was recorded), and changes only from named to
//!   failed(operation_failed), keeping what it named. An end the log
//!   holds is the end after any number of restarts, its data byte for
//!   byte.
//! - I4: at most one pipeline slot serves a dispatch at a time, and it
//!   runs what the dispatch's end calls for: the named operation, or
//!   the failure operation. A submission let go without its commit
//!   leaves a cause behind (a counted loss, a hold, the end failing,
//!   the log off), never a wait for room; none follows a commit; a
//!   held dispatch is never submitted. An entry that resolves a
//!   dispatch records at most one of its own.
//! - Liveness: never does every unresolved dispatch that is not held
//!   wait, ended, for anything but a slot and a request process.
//! - I5: exactly once in the database: each dispatch resolved by its
//!   failure operation has exactly one row of its failure, and one
//!   entry 4; one resolved otherwise has none; and there are no other
//!   rows. Process deaths, restarts, deaths at COMMIT and the log off
//!   included; a machine's failure is not (`decision-wal-dispatch-crash.md`).
//! - I6: the `named` a failure operation is given is what the run named,
//!   its operation, its id and its data, byte for byte.
//! - I7, I8: a worker process has at most one entry that is not free,
//!   and while its run's function may still be running (it has not
//!   answered, said it settled, or ended) its entry is not freed nor
//!   given to another run, nor the process another run. A close of its
//!   connection, whoever made it, ends it (its kill is asked) before
//!   its entry is freed.
//!
//! At the end the processes answer at once, the request process commits,
//! the log is working and other code pairs: every dispatch must be
//! resolved and every slot free; a last restart must recover nothing.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const constants = @import("framework/constants.zig");
const wal = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const protocol = @import("framework/protocol.zig");
const shm_process = @import("framework/shm_process.zig");
const shm_layout = @import("framework/shm_layout.zig");
const App = @import("app.zig");
const harness = @import("sim_sidecar_harness.zig");

const TestHarness = harness.TestHarness;
const WorkerAnswer = harness.WorkerAnswer;
const EntryHeader = wal.EntryHeader;

const log = std.log.scoped(.fuzz);

/// The two workers the simulated handle may dispatch.
const worker_names = [_][]const u8{ harness.worker_name, harness.worker_name_second };

/// The data a run names its operation with: its dispatch's own, so that
/// what a failure operation is given can be told for whose it is (I6).
fn named_data(buf: *[64]u8, id: pd.DispatchId) []const u8 {
    return std.fmt.bufPrint(buf, "{{\"charge_id\":\"ch_{d}_{d}\"}}", .{
        id.op,
        id.index,
    }) catch unreachable;
}

/// The id a run names its operation with.
const named_id: u128 = 0x0e0d_0c0b_0a09_0807_0605_0403_0201_00ff;

/// The table the failure operation's handle writes its body into
/// (`SimSidecar.submitted_failure_rows`): no unique constraint, so that
/// a second record of one failure is a second row (I5).
const failures_table = "CREATE TABLE worker_failures_seen (body TEXT NOT NULL);";

/// The rows of one dispatch's failure, by the data it was dispatched
/// with.
const failure_rows_sql = "SELECT count(*) AS n FROM worker_failures_seen " ++
    "WHERE json_extract(body, '$.data.post') = ?1 AND json_extract(body, '$.data.i') = ?2;";
const Count = struct { n: i64 };

/// The row the `write_fails` mood writes, inserted at the start: every
/// write of it fails.
const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('t', 'x', 1);";

/// Answers no worker host writes (`protocol.parse_worker_result`
/// refuses each): the run fails as if it threw.
const answers_malformed = [_][]const u8{ "\x02", "\x00\x00", "\x00\x00\x00{}" };

/// As many dispatches as the server can hold unresolved.
const dispatches_max = entries: {
    const Entries = std.meta.fieldInfo(App.Wal.PendingIndex, .entries).type;
    break :entries @typeInfo(Entries).array.len;
};

/// A request waits at most this long for its answer: past the time
/// limit of a submitted operation that holds the mutation turn, and the
/// request process's replacement, several times over.
const request_ticks_max: u32 = 4 * (constants.sidecar_response_timeout_ticks +
    @as(u32, TestHarness.max_wait_ticks));

/// The end waits at most this long for every dispatch to resolve.
const drain_ticks_max = 20_000;

/// From this many steps on, the run must have reached each path the
/// coverage counts name.
const coverage_steps_min = 10_000;

const Action = enum {
    request,
    workers_connect,
    worker_dies,
    worker_socket_breaks,
    request_process_dies,
    /// The request process is replaced by one with other code.
    deploy,
    submitted_dispatches,
    /// From the next write on, the log takes none (a full disk).
    log_breaks,
    idle,
};

const DispatchCount = enum { none, one, two };

/// How many workers every operation submitted for a dispatch
/// dispatches, while it holds (`SimSidecar.submitted_fan_out`): none,
/// one (a chain), or two (a fan-out).
const FanOut = enum(u8) { none = 0, chain = 1, two = 2 };

const QueryCount = enum { zero, few, many, at_most, past_most };

const RunEnd = enum { none, named, named_unlisted, threw, malformed, silent, dies };

const StopAnswer = enum { settled, result_late, query, nothing, dies };

/// How the request process answers the operations a worker's end
/// submits.
const Mood = enum { commits, handle_throws, prefetch_throws, write_fails, silent, cut_short };

const Weights = struct {
    action: PRNG.EnumWeightsType(Action),
    dispatch_count: PRNG.EnumWeightsType(DispatchCount),
    query_count: PRNG.EnumWeightsType(QueryCount),
    run_end: PRNG.EnumWeightsType(RunEnd),
    stop_answer: PRNG.EnumWeightsType(StopAnswer),
    mood: PRNG.EnumWeightsType(Mood),
    fan_out: PRNG.EnumWeightsType(FanOut),

    /// Drawn per seed, then bounded so that every seed reaches commits,
    /// stops and kills: a floor under what the coverage needs, a cap on
    /// what holds a process or the request process for long (a silent
    /// run for its deadline, a silent or refused submission for the time
    /// limit and a replacement).
    ///
    /// A run stops when it asks one query past its most, which takes it
    /// 65 turns of its process (about 200 steps at the slow pace), and
    /// its process must live through them: a process dies at random at
    /// most once in about a hundred steps, and a plan goes past the most
    /// often enough that some do. (At a cap of 10 and a floor of 10,
    /// seed 123 stopped none in 728 runs.)
    fn init(prng: *PRNG) Weights {
        var weights: Weights = .{
            .action = fuzz.random_enum_weights(prng, Action),
            .dispatch_count = fuzz.random_enum_weights(prng, DispatchCount),
            .query_count = fuzz.random_enum_weights(prng, QueryCount),
            .run_end = fuzz.random_enum_weights(prng, RunEnd),
            .stop_answer = fuzz.random_enum_weights(prng, StopAnswer),
            .mood = fuzz.random_enum_weights(prng, Mood),
            .fan_out = fuzz.random_enum_weights(prng, FanOut),
        };
        weights.action.request = @max(weights.action.request, 50);
        weights.action.workers_connect = @max(weights.action.workers_connect, 10);
        weights.action.worker_dies = @min(weights.action.worker_dies, 1);
        // As rare as a death, and in every seed: the coverage asks for it.
        weights.action.worker_socket_breaks = 1;
        weights.action.request_process_dies = @max(@min(weights.action.request_process_dies, 5), 1);
        weights.action.deploy = @max(@min(weights.action.deploy, 2), 1);
        // Each costs a restart some steps later: rare.
        weights.action.log_breaks = @min(weights.action.log_breaks, 1);
        weights.action.submitted_dispatches = @min(weights.action.submitted_dispatches, 20);
        weights.action.idle = @min(weights.action.idle, 50);
        weights.dispatch_count.none = @min(weights.dispatch_count.none, 20);
        weights.dispatch_count.one = @max(weights.dispatch_count.one, 20);
        weights.query_count.zero = @max(weights.query_count.zero, 30);
        weights.query_count.many = @min(weights.query_count.many, 20);
        weights.query_count.at_most = @min(weights.query_count.at_most, 20);
        weights.query_count.past_most = @max(weights.query_count.past_most, 20);
        weights.run_end.named = @max(weights.run_end.named, 30);
        weights.run_end.threw = @max(weights.run_end.threw, 10);
        weights.run_end.silent = @max(@min(weights.run_end.silent, 3), 1);
        weights.mood.commits = @max(weights.mood.commits, 200);
        // A failure operation that throws is held: in every seed.
        weights.mood.handle_throws = @max(weights.mood.handle_throws, 50);
        weights.mood.silent = @min(weights.mood.silent, 5);
        weights.mood.cut_short = @min(weights.mood.cut_short, 10);
        // Most of the time a submitted operation dispatches nothing of
        // its own, so that its dispatch resolves; in every seed, now
        // and then, each dispatches one or two.
        weights.fan_out.none = @max(weights.fan_out.none, 50);
        weights.fan_out.chain = @max(weights.fan_out.chain, 20);
        weights.fan_out.two = @max(weights.fan_out.two, 20);
        return weights;
    }
};

/// What a run's process said, as far as the server may read it.
const Answer = enum {
    /// Nothing the server read in time: it ends no_answer.
    unknown,
    none,
    named,
    /// It threw, named what it may not, wrote what no worker host
    /// writes, or asked past its most queries.
    threw,
};

/// A dispatch the log recorded and has not resolved.
const Dispatch = struct {
    id: pd.DispatchId,
    worker: App.Operation,
    /// What its data names it by (`post`, `i`): its failure's row (I5).
    post: u64,
    sub: u64,
    /// Read from the log by a server that started after it was
    /// recorded: never run by that server or any later (I2).
    recovered: bool = false,
    /// Runs seen, by every server (I2).
    runs: u8 = 0,
    answer: Answer = .unknown,
    /// With `answer` named.
    named: App.Operation = .root,
    /// The run's end, once the server has set it (I3).
    end: ?pd.PendingDispatch.End = null,
    /// The end the log holds for it (entry 5), which a restart keeps.
    end_logged: ?pd.PendingDispatch.End = null,
    /// Submissions seen, by any server.
    submitted_named: u32 = 0,
    submitted_failure: u32 = 0,
    /// A pipeline slot serves it now (I4): which, by its reference, and
    /// what the dispatch was when it was taken.
    submission: ?Submission = null,
};

const Submission = struct {
    slot: u8,
    reference: u128,
    failure: bool,
    lost: u8,
    /// The request process's code when it was taken.
    fingerprint: u128,
};

const Plan = struct {
    queries: u8,
    end: RunEnd,
    stop: StopAnswer,
};

/// A run whose function may still be running in its process.
const Run = struct {
    slot: u8,
    request_id: u64,
    process: u64,
    dispatch: pd.DispatchId,
    plan: Plan,
    queries_done: u8 = 0,
    /// The server stopped it, and the stop was counted.
    stopped_seen: bool = false,
    /// It met the stop with a QUERY or with nothing, and does not
    /// finish: it waits for its kill.
    kill_awaited: bool = false,
};

const Request = struct {
    active: bool = false,
    ticks: u32 = 0,
};

const Stats = struct {
    steps: u64 = 0,
    requests: u64 = 0,
    requests_answered: u64 = 0,
    dispatches: u64 = 0,
    runs: u64 = 0,
    queries: u64 = 0,
    answers_none: u64 = 0,
    answers_named: u64 = 0,
    answers_threw: u64 = 0,
    runs_stopped: u64 = 0,
    worker_kills: u64 = 0,
    worker_deaths: u64 = 0,
    worker_socket_breaks: u64 = 0,
    request_process_deaths: u64 = 0,
    submitted_named: u64 = 0,
    submitted_failure: u64 = 0,
    committed_named: u64 = 0,
    committed_failure: u64 = 0,
    named_none: u64 = 0,
    restarts: u64 = 0,
    kills: u64 = 0,
    /// Entries 5 seen, and restarts made right after one.
    runs_ended: u64 = 0,
    restarts_after_run_ended: u64 = 0,
    /// Submissions let go without a commit, by what they left behind.
    lost: u64 = 0,
    held: u64 = 0,
    operation_failed: u64 = 0,
    /// Entries that resolve a dispatch and record one of their own (a
    /// chain), and answers of a submitted operation that dispatch two,
    /// which the server refuses (`submitted_dispatches_max`).
    chained: u64 = 0,
    fan_outs: u64 = 0,
    /// Failure operations given `named` (I6).
    named_given: u64 = 0,
    deploys: u64 = 0,
    released_unseen: u64 = 0,
    deaths_at_commit: u64 = 0,
    log_offs: u64 = 0,
};

const Env = struct {
    /// The observer finds the fuzzer from the harness it is given
    /// (`observe`).
    h: TestHarness,
    prng: PRNG,
    weights: Weights,
    /// How often a process acts when it may: at once, or now and then.
    pace: PRNG.Ratio,
    restart_ratio: PRNG.Ratio,
    /// How often the server dies at its next COMMIT.
    death_ratio: PRNG.Ratio,
    mood: Mood,
    fan_out: FanOut,
    /// The next `post` of a fan-out's data (`submitted_fan_out_post`),
    /// carried across the harness's restarts, which start its count
    /// again: no two dispatches name the same data (I5).
    fan_out_post: u64,
    /// The end: nothing more is asked, and every process answers.
    draining: bool,

    dispatches: [dispatches_max]Dispatch,
    dispatches_count: u8,
    /// The run each worker process of the harness may be in, by index.
    runs: [harness.sim_worker_processes]?Run,
    /// Each process's id when last seen: another means it ended (the
    /// server had it killed, or it died) and its supervisor started its
    /// place again (`TestHarness.actors_follow`).
    processes: [harness.sim_worker_processes]u64,
    /// The newest worker CALL seen of this server (request ids are a
    /// server's own and only grow).
    request_id_seen: u64,
    /// The reference of the operation each pipeline slot ran when last
    /// seen: another is another operation.
    slot_references: [constants.pipeline_slots_max]u128,
    request: Request,
    posts: u64,

    /// The log, opened to read what the server appends.
    log_fd: std.posix.fd_t,
    log_offset: u64,
    /// The last entry seen, where it began, and the dispatch it resolved
    /// (for a death at its COMMIT, which sets it aside: `restart_after_death`).
    entry_last: ?EntryLast,
    /// An entry 5 was just seen, and the next step restarts the server.
    restart_due: bool,
    /// The log was broken: the step at which the server is restarted.
    log_off_restart_step: ?u64,
    /// The log took no writes as the last tick ended.
    log_was_off: bool,
    /// The bodies of the dispatches the next request makes, and of the
    /// one the next submitted operation makes: each its own.
    args_first: [128]u8,
    args_second: [128]u8,
    args_submitted: [128]u8,
    dir_buf: [paths.path_max]u8,
    dir_len: usize,
    wal_path_buf: [96]u8,
    stats: Stats,
};

const EntryLast = struct {
    offset: u64,
    header: EntryHeader,
    resolved: ?Dispatch,
};

const FuzzArgs = fuzz.FuzzArgs;

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse coverage_steps_min;

    const env = try allocator.create(Env);
    defer allocator.destroy(env);

    try env_init(env, allocator, args.seed);
    defer env_deinit(env);

    while (env.stats.steps < events_max) step(env);
    drain(env);
    settled_check(env);
    stats_print(env);

    if (events_max >= coverage_steps_min) {
        // The paths this fuzzer is for were taken: runs, the operation
        // a run named committed, a run stopped, a process killed, a
        // connection the bus closed on its own.
        assert(env.stats.dispatches > 0);
        assert(env.stats.runs > 0);
        assert(env.stats.committed_named > 0);
        assert(env.stats.runs_stopped > 0);
        assert(env.stats.worker_kills > 0);
        assert(env.stats.worker_socket_breaks > 0);
        // The gaps' paths: every run's end recorded, a failure recorded
        // once in the database, a failure operation held and released.
        assert(env.stats.runs_ended > 0);
        assert(env.stats.committed_failure > 0);
        assert(env.stats.held > 0);
        assert(env.stats.deploys > 0);
        // A chain of workers, and a fan-out refused.
        assert(env.stats.chained > 0);
        assert(env.stats.fan_outs > 0);
    }
}

fn env_init(env: *Env, allocator: std.mem.Allocator, seed: u64) !void {
    env.prng = PRNG.from_seed(seed);
    env.weights = Weights.init(&env.prng);
    env.pace = if (env.prng.boolean()) PRNG.ratio(1, 1) else PRNG.ratio(1, 3);
    env.restart_ratio = switch (env.prng.int_inclusive(u8, 2)) {
        0 => PRNG.ratio(0, 1),
        1 => PRNG.ratio(1, 4_000),
        2 => PRNG.ratio(1, 1_000),
        else => unreachable,
    };
    // A run is stopped only after some 200 steps of its process (`Weights`),
    // and a death ends every run: at the most, one in about 600 steps lets
    // enough of them live.
    env.death_ratio = switch (env.prng.int_inclusive(u8, 2)) {
        0 => PRNG.ratio(1, 3_000),
        1 => PRNG.ratio(1, 1_500),
        2 => PRNG.ratio(1, 600),
        else => unreachable,
    };
    env.mood = .commits;
    env.fan_out = .two;
    env.fan_out_post = harness.SimSidecar.submitted_fan_out_post_first;
    env.draining = false;
    env.dispatches_count = 0;
    env.runs = [_]?Run{null} ** harness.sim_worker_processes;
    env.request_id_seen = 0;
    env.slot_references = [_]u128{0} ** constants.pipeline_slots_max;
    env.request = .{};
    env.posts = 0;
    env.log_offset = 0;
    env.entry_last = null;
    env.restart_due = false;
    env.log_off_restart_step = null;
    env.log_was_off = false;
    env.stats = .{};

    // A directory of its own: seeds run side by side.
    const dir = paths.temporary_seeded(&env.dir_buf, "worker_lifecycle_fuzz", seed, "");
    env.dir_len = dir.len;
    std.fs.cwd().deleteTree(dir) catch {};
    try std.fs.cwd().makePath(dir);
    const wal_path = try std.fmt.bufPrintZ(&env.wal_path_buf, "{s}/app.db.wal", .{dir});

    try env.h.init_with(allocator, .{
        .wal = true,
        .wal_path = wal_path,
        .seed = env.prng.int(u64),
    });
    assert(env.h.storage.execute(row_taken, .{}));
    env.h.storage.script_execute(failures_table);
    env.h.sidecar.submitted_failure_rows = true;
    env.log_fd = try std.posix.open(wal_path, .{ .ACCMODE = .RDONLY }, 0);
    for (&env.processes, &env.h.workers) |*process, *worker| process.* = worker.process;
    env.h.tick_observer = &observe;

    env.h.connect_sidecar();
    env.h.connect_http();
}

fn env_deinit(env: *Env) void {
    env.h.tick_observer = null;
    env.h.deinit();
    std.posix.close(env.log_fd);
    std.fs.cwd().deleteTree(env.dir_buf[0..env.dir_len]) catch {};
}

fn stats_print(env: *const Env) void {
    const stats = &env.stats;
    log.info("worker lifecycle fuzz: steps={d} requests={d} answered={d} dispatches={d} " ++
        "runs={d} queries={d} answers_none={d} answers_named={d} answers_threw={d} " ++
        "runs_stopped={d} worker_kills={d} worker_deaths={d} worker_socket_breaks={d} " ++
        "request_process_deaths={d} " ++
        "submitted_named={d} submitted_failure={d} committed_named={d} " ++
        "committed_failure={d} named_none={d} restarts={d} kills={d} " ++
        "runs_ended={d} restarts_after_run_ended={d}", .{
        stats.steps,
        stats.requests,
        stats.requests_answered,
        stats.dispatches,
        stats.runs,
        stats.queries,
        stats.answers_none,
        stats.answers_named,
        stats.answers_threw,
        stats.runs_stopped,
        stats.worker_kills,
        stats.worker_deaths,
        stats.worker_socket_breaks,
        stats.request_process_deaths,
        stats.submitted_named,
        stats.submitted_failure,
        stats.committed_named,
        stats.committed_failure,
        stats.named_none,
        stats.restarts,
        stats.kills,
        stats.runs_ended,
        stats.restarts_after_run_ended,
    });
    log.info("worker lifecycle fuzz: lost={d} held={d} operation_failed={d} chained={d} " ++
        "fan_outs={d} named_given={d} deploys={d} released_unseen={d} " ++
        "deaths_at_commit={d} log_offs={d}", .{
        stats.lost,
        stats.held,
        stats.operation_failed,
        stats.chained,
        stats.fan_outs,
        stats.named_given,
        stats.deploys,
        stats.released_unseen,
        stats.deaths_at_commit,
        stats.log_offs,
    });
}

// =====================================================================
// Steps.
// =====================================================================

fn step(env: *Env) void {
    const h = &env.h;
    env.stats.steps += 1;
    if (h.storage.test_died) {
        restart_after_death(env);
        return;
    }
    if (env.restart_due) {
        env.restart_due = false;
        env.stats.restarts_after_run_ended += 1;
        restart(env);
        return;
    }
    if (env.log_off_restart_step) |restart_step| {
        if (env.stats.steps >= restart_step) {
            restart(env);
            return;
        }
    }
    if (!h.server.sidecar_any_ready()) request_process_replace(env);
    if (env.prng.chance(PRNG.ratio(1, 100))) {
        env.mood = env.prng.enum_weighted(Mood, env.weights.mood);
    }
    // The first stretch fans out until an answer with two was sent:
    // every seed has one refused.
    if (env.prng.chance(PRNG.ratio(1, 100)) and env.stats.fan_outs > 0) {
        env.fan_out = env.prng.enum_weighted(FanOut, env.weights.fan_out);
    }
    mood_apply(env);
    if (env.prng.chance(env.restart_ratio)) {
        restart(env);
        return;
    }
    if (env.prng.chance(env.death_ratio)) {
        if (!h.storage.test_die_at_commit) env.stats.deaths_at_commit += 1;
        h.storage.test_die_at_commit = true;
    }
    switch (env.prng.enum_weighted(Action, env.weights.action)) {
        .request => if (!env.request.active) request_send(env),
        .workers_connect => h.connect_workers(),
        .worker_dies => {
            const index = env.prng.int_inclusive(usize, harness.sim_worker_processes - 1);
            if (worker_connected(h, index)) worker_die(env, index);
        },
        .worker_socket_breaks => {
            const index = env.prng.int_inclusive(usize, harness.sim_worker_processes - 1);
            if (worker_connected(h, index)) worker_socket_break(env, index);
        },
        .request_process_dies => request_process_replace(env),
        .deploy => {
            h.sidecar.handlers_fingerprint +%= 1;
            request_process_replace(env);
            env.stats.deploys += 1;
        },
        // Once: the next submitted operation's handle dispatches it.
        .submitted_dispatches => {
            env.posts += 1;
            h.sidecar.submitted_dispatch_args = dispatch_args(&env.args_submitted, env.posts, 0);
            h.sidecar.submitted_dispatch_name = harness.worker_name;
        },
        .log_breaks => if (env.log_off_restart_step == null) {
            h.wal_break() catch unreachable;
            env.log_off_restart_step = env.stats.steps + env.prng.range_inclusive(u64, 20, 400);
            env.stats.log_offs += 1;
        },
        .idle => {},
    }
    // The server died at a COMMIT in this step's own ticks (a request
    // process replaced, a socket broken): the model stopped following
    // its processes there (`observe`), and the next step starts it
    // again (`restart_after_death`).
    if (h.storage.test_died) return;
    workers_act(env);
    h.tick_all();
    request_poll(env);
}

/// The request process answers the submitted operations as `env.mood`
/// says. `write_fails` and `cut_short` fail its other answers too: a
/// request's handle, a cron's.
fn mood_apply(env: *Env) void {
    const sidecar = &env.h.sidecar;
    sidecar.submitted_fails = env.mood == .handle_throws;
    sidecar.submitted_prefetch_fails = env.mood == .prefetch_throws;
    sidecar.write_sql = if (env.mood == .write_fails) row_taken else null;
    sidecar.submitted_silent = env.mood == .silent;
    sidecar.handle_result_cut_short = env.mood == .cut_short;
    sidecar.submitted_fan_out = @intFromEnum(env.fan_out);
}

/// The request process ends (or the server gave up on it), and its
/// supervisor starts another. It starts in the mood that commits, so
/// that the crons due at its READY settle (`connect_sidecar`); the next
/// step applies the mood again.
fn request_process_replace(env: *Env) void {
    const h = &env.h;
    if (h.io.clients[h.sidecar.slot].connected) {
        h.sidecar.disconnect();
    } else {
        h.sidecar.enabled = false;
    }
    if (!request_process_closed(h)) h.run_server_until(request_process_closed);
    h.sidecar_restart_as_new_process(&h.sidecar);
    const mood = env.mood;
    env.mood = .commits;
    mood_apply(env);
    env.mood = mood;
    h.connect_sidecar();
    env.stats.request_process_deaths += 1;
}

/// The server has no channel of the request process, nor a connection.
fn request_process_closed(h: *TestHarness) bool {
    if (h.server.sidecar_any_ready()) return false;
    const fd = h.io.clients[h.sidecar.slot].fd;
    for (&h.server.sidecar_bus.connections) |*connection| {
        if (connection.state != .closed and connection.fd == fd) return false;
    }
    return true;
}

fn restart(env: *Env) void {
    const h = &env.h;
    assert(!h.storage.test_died);
    // The process ends: nothing more of it reaches the log
    // (`TestHarness.server_stop`).
    log_observe(env);
    const size: u64 = @intCast((std.posix.fstat(env.log_fd) catch unreachable).size);
    assert(size == env.log_offset);
    h.restart() catch |err| std.debug.panic("restart: {}", .{err});
    // A process that ends between ticks left no entry uncommitted.
    assert(h.wal.?.recovery.aside_bytes == 0);
    env.stats.restarts += 1;
    generation_begin(env);
    h.connect_sidecar();
    h.connect_http();
}

/// The server died at a COMMIT (`Storage.test_die_at_commit`): its
/// transaction rolled back, and nothing it did after reached the log
/// (`Storage.test_log_fd`). The entry of that transaction, the last in
/// the log and a worker's, is set aside by the next start: the model
/// takes it back.
fn restart_after_death(env: *Env) void {
    const h = &env.h;
    assert(h.storage.test_died);
    log_observe(env);
    const size: u64 = @intCast((std.posix.fstat(env.log_fd) catch unreachable).size);
    assert(size == env.log_offset);
    h.restart_after_death() catch |err| std.debug.panic("restart: {}", .{err});
    const aside = h.wal.?.recovery.aside_bytes;
    if (aside > 0) {
        const last = env.entry_last.?;
        // The entry of the transaction that died, and nothing after it.
        assert(last.offset + last.header.entry_len == env.log_offset);
        assert(aside == last.header.entry_len);
        assert(last.header.worker_related());
        entry_undo(env, last);
        env.log_offset = last.offset;
    }
    env.entry_last = null;
    env.stats.restarts += 1;
    generation_begin(env);
    h.connect_sidecar();
    h.connect_http();
}

/// Take back what the model learned from an entry set aside: its
/// dispatches never were, and the dispatch it resolved is not resolved.
fn entry_undo(env: *Env, last: EntryLast) void {
    const header = &last.header;
    for (0..header.dispatch_count) |index| {
        const id: pd.DispatchId = .{ .op = header.op, .index = @intCast(index) };
        const at = model_index(env, id).?;
        env.dispatches[at] = env.dispatches[env.dispatches_count - 1];
        env.dispatches_count -= 1;
        env.stats.dispatches -= 1;
    }
    switch (header.entry_flags) {
        .normal => assert(last.resolved == null),
        .completion, .completion_failure => {
            const dispatch = last.resolved.?;
            assert(model_find(env, dispatch.id) == null);
            assert(env.dispatches_count < dispatches_max);
            env.dispatches[env.dispatches_count] = dispatch;
            env.dispatches_count += 1;
            if (header.entry_flags == .completion) {
                env.stats.committed_named -= 1;
            } else {
                env.stats.committed_failure -= 1;
            }
        },
        .dead_dispatch, .run_named_none, .run_ended => unreachable,
    }
}

/// A server has started on the log: whatever the log left unresolved
/// is recovered, ended no_answer, and never run (I2). Nothing of the
/// last server's processes, runs or slots is left.
fn generation_begin(env: *Env) void {
    const h = &env.h;
    // A new simulated request process: it records failures as before.
    h.sidecar.submitted_failure_rows = true;
    h.sidecar.submitted_fan_out_post = env.fan_out_post;
    const index = &h.server.pending_index;
    assert(index.len == env.dispatches_count);
    for (env.dispatches[0..env.dispatches_count]) |*dispatch| {
        const pending = index.find(dispatch.id).?;
        assert(pending.recovered);
        assert(pending.state == .ended);
        assert(!pending.held);
        assert(!pending.in_slot);
        // I3: the end the log holds, byte for byte; with none there, it
        // ended with the server that ran it.
        if (dispatch.end_logged) |logged| {
            assert(end_eql(logged, pending.end));
            if (pending.end_carries_data()) {
                var buf: [64]u8 = undefined;
                assert(std.mem.eql(u8, pending.end_data_slice(), named_data(&buf, dispatch.id)));
            }
        } else {
            assert(pending.end == .failed);
            assert(pending.end.failed.ended == .no_answer);
        }
        dispatch.recovered = true;
        dispatch.end = pending.end;
        dispatch.submission = null;
    }
    // The start's own entries: an entry 5 for each it ended no_answer.
    log_observe(env);
    const stat = std.posix.fstat(env.log_fd) catch unreachable;
    assert(@as(u64, @intCast(stat.size)) == env.log_offset);
    for (env.dispatches[0..env.dispatches_count]) |*dispatch| assert(dispatch.end_logged != null);

    env.runs = [_]?Run{null} ** harness.sim_worker_processes;
    for (&env.processes, &h.workers) |*process, *worker| process.* = worker.process;
    env.request_id_seen = 0;
    env.slot_references = [_]u128{0} ** constants.pipeline_slots_max;
    env.request = .{};
    env.log_off_restart_step = null;
    env.log_was_off = false;
    env.restart_due = false;
}

/// A dispatch's args: the id, and data that names it (`post`, `i`),
/// in `buf`.
fn dispatch_args(buf: *[128]u8, post: u64, sub: u64) []const u8 {
    const id_bytes = harness.worker_dispatch_args[0..pd.dispatch_args_id_size];
    stdx.copy_disjoint(.exact, u8, buf[0..id_bytes.len], id_bytes);
    const data = std.fmt.bufPrint(
        buf[id_bytes.len..],
        "{{\"amount\":1299,\"post\":{d},\"i\":{d}}}",
        .{ post, sub },
    ) catch unreachable;
    return buf[0 .. id_bytes.len + data.len];
}

/// A number of a dispatch's data, by its key (`dispatch_args`).
fn data_number(data: []const u8, comptime key: []const u8) u64 {
    const at = std.mem.indexOf(u8, data, "\"" ++ key ++ "\":").? + key.len + 3;
    var end = at;
    while (end < data.len and std.ascii.isDigit(data[end])) end += 1;
    return std.fmt.parseInt(u64, data[at..end], 10) catch unreachable;
}

/// The rows of `dispatch`'s failure in the database (I5).
fn failure_rows(env: *Env, dispatch: *const Dispatch) i64 {
    const row = env.h.storage.query(Count, failure_rows_sql, .{
        @as(i64, @intCast(dispatch.post)),
        @as(i64, @intCast(dispatch.sub)),
    }).?;
    return row.n;
}

// =====================================================================
// The request.
// =====================================================================

fn request_send(env: *Env) void {
    assert(!env.request.active);
    assert(!env.draining);
    const sidecar = &env.h.sidecar;
    const count = env.prng.enum_weighted(DispatchCount, env.weights.dispatch_count);
    sidecar.dispatch_worker_name = switch (count) {
        .none => null,
        .one, .two => worker_names[env.prng.index(&worker_names)],
    };
    sidecar.dispatch_worker_name_second = switch (count) {
        .none, .one => null,
        .two => worker_names[env.prng.index(&worker_names)],
    };

    // A product of its own each time, and dispatches of their own.
    env.posts += 1;
    sidecar.dispatch_args_override = dispatch_args(&env.args_first, env.posts, 0);
    sidecar.dispatch_args_second_override = dispatch_args(&env.args_second, env.posts, 1);
    var body_buf: [128]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buf,
        "{{\"id\":\"{x:0>32}\",\"name\":\"Widget\",\"price_cents\":100}}",
        .{(@as(u128, 0xaabbccdd) << 96) | env.posts},
    ) catch unreachable;
    env.h.io.inject_post(TestHarness.http_slot, "/products", body);
    env.request = .{ .active = true };
    env.stats.requests += 1;
}

/// The request has its answer, or the server closed its connection:
/// whatever it was answered, the model follows the log.
fn request_poll(env: *Env) void {
    if (!env.request.active) return;
    const h = &env.h;
    const slot = TestHarness.http_slot;
    const answered = h.io.read_response(slot) != null or
        h.io.read_close_response(slot) != null or
        h.io.clients[slot].server_closed;
    if (!answered) {
        env.request.ticks += 1;
        if (env.request.ticks > request_ticks_max) {
            @panic("worker lifecycle fuzz: a request was not answered");
        }
        return;
    }
    env.request = .{};
    env.stats.requests_answered += 1;
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.dispatch_worker_name_second = null;
    h.prepare_next_request();
}

// =====================================================================
// The worker processes.
// =====================================================================

fn worker_connected(h: *const TestHarness, index: usize) bool {
    return h.io.clients[h.workers[index].client].connected;
}

fn workers_connected(h: *const TestHarness) bool {
    for (0..harness.sim_worker_processes) |index| {
        if (!worker_connected(h, index)) return false;
    }
    return true;
}

/// The worker process `index` ends: the server sees its close, and its
/// supervisor starts another (`TestHarness.worker_process_close`). Its
/// run, if any, ended with it.
fn worker_die(env: *Env, index: usize) void {
    const h = &env.h;
    assert(worker_connected(h, index));
    h.worker_process_close(h.workers[index].process);
    env.runs[index] = null;
    env.processes[index] = h.workers[index].process;
    env.stats.worker_deaths += 1;
}

/// The worker process `index` writes on its socket what the bus cannot
/// read. The bus closes the connection with no word of the server's,
/// and the process, which wrote it, runs on, in its run if it is in
/// one: the server, seeing the close, asks its kill before it frees the
/// run's entry, and the kill ends it (`TestHarness.actors_follow`), in
/// the tick that read the close. Until then the process keeps its run's
/// entry (`runs_check`, after every tick); after, the run ended with it
/// (`kills_observe`).
fn worker_socket_break(env: *Env, index: usize) void {
    const h = &env.h;
    assert(worker_connected(h, index));
    const process = h.workers[index].process;
    h.worker_socket_break(process, env.prng.enum_uniform(TestHarness.SocketBreak));
    env.stats.worker_socket_breaks += 1;
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (h.workers[index].process != process) return;
    }
    @panic("worker lifecycle fuzz: a worker process the bus closed was not killed");
}

/// Each process in a run takes its next step, if it is its turn (the
/// server waits for it) and its pace allows.
fn workers_act(env: *Env) void {
    const h = &env.h;
    for (0..harness.sim_worker_processes) |index| {
        const run = if (env.runs[index]) |*live| live else continue;
        if (!worker_connected(h, index)) continue;
        assert(h.workers[index].process == run.process);
        if (!worker_turn(h, run.slot)) continue;
        if (!env.prng.chance(env.pace)) continue;
        if (worker_owns(h, run.slot, run.process)) {
            run_act(env, index);
        } else {
            stopped_act(env, index);
        }
    }
}

/// The process holds the turn in its run (rule H): it has not finished
/// (`done = g`), and no QUERY of it stands unanswered while the run is
/// out. A stopped run's process is not held by its QUERY: its wait ends
/// on `cancel`.
fn worker_turn(h: *TestHarness, slot: u8) bool {
    const dispatch = &h.server.worker_dispatch;
    const entry = &dispatch.entries[slot];
    const header = &dispatch.region.?.slots[slot].header;
    const g = entry.assignment;
    assert(g != 0);
    if (@atomicLoad(u64, &header.done, .seq_cst) == g) return false;
    if (entry.state == .stopping) return true;
    const turn = @atomicLoad(u64, &header.turn, .seq_cst);
    const reply = @atomicLoad(u64, &header.reply, .seq_cst);
    const query_stands = turn > g and turn < g + shm_layout.assignment_step and reply != turn;
    return !query_stands;
}

/// The run is not stopped: no `cancel = g` (`WorkerDispatch.stop`),
/// which is how its process learns of the stop. The slot is its own
/// either way, until it finishes.
fn worker_owns(h: *TestHarness, slot: u8, process: u64) bool {
    const dispatch = &h.server.worker_dispatch;
    const entry = &dispatch.entries[slot];
    assert(entry.owner == process);
    return !shm_process.call_cancelled(&dispatch.region.?.slots[slot], entry.assignment);
}

fn run_act(env: *Env, index: usize) void {
    const run = &env.runs[index].?;
    // A QUERY past the most ends the run in the poll that reads it: the
    // run is stopped (`cancel = g`) by its next turn.
    assert(run.queries_done <= constants.worker_queries_max);
    if (run.queries_done < run.plan.queries) {
        harness.worker_query_write(&env.h, run.slot, run.queries_done, "SELECT 1");
        run.queries_done += 1;
        env.stats.queries += 1;
        if (run.queries_done > constants.worker_queries_max) {
            // Past its most: the server ends the run, failed, on reading
            // it, before any deadline (`take_cut_short`).
            model_find(env, run.dispatch).?.answer = .threw;
        }
        return;
    }
    switch (run.plan.end) {
        // Its deadline stops it.
        .silent => {},
        .dies => worker_die(env, index),
        .none, .named, .named_unlisted, .threw, .malformed => {
            run_end_write(env, run.*);
            // Its function has returned: the process is free.
            env.runs[index] = null;
        },
    }
}

/// The run's RESULT, written while the slot names its process: the
/// server reads it in its next poll, before it looks at any deadline.
fn run_end_write(env: *Env, run: Run) void {
    const dispatch = model_find(env, run.dispatch).?;
    var answer: WorkerAnswer = .none;
    var data_buf: [64]u8 = undefined;
    const data = named_data(&data_buf, run.dispatch);
    switch (run.plan.end) {
        .none => dispatch.answer = .none,
        .named => {
            const named = App.worker_operations[@intFromEnum(dispatch.worker)];
            if (named.len == 0) {
                dispatch.answer = .none;
            } else {
                dispatch.named = named[env.prng.index(named)];
                dispatch.answer = .named;
                answer = answer_named(dispatch.named, data);
            }
        },
        .named_unlisted => {
            // Its failure operation, which a worker may not name.
            const operation = App.worker_failure(dispatch.worker);
            answer = answer_named(operation, data);
            if (App.worker_names(dispatch.worker, operation)) {
                dispatch.named = operation;
                dispatch.answer = .named;
            } else {
                dispatch.answer = .threw;
            }
        },
        .threw => {
            answer = .{ .threw = "fuzz" };
            dispatch.answer = .threw;
        },
        .malformed => {
            answer = .{ .raw = answers_malformed[env.prng.index(&answers_malformed)] };
            dispatch.answer = .threw;
        },
        .silent, .dies => unreachable,
    }
    env.h.worker_answer_call(run.slot, run.request_id, answer);
    switch (dispatch.answer) {
        .unknown => unreachable,
        .none => env.stats.answers_none += 1,
        .named => env.stats.answers_named += 1,
        .threw => env.stats.answers_threw += 1,
    }
}

fn answer_named(operation: App.Operation, data: []const u8) WorkerAnswer {
    return .{ .named = .{
        .operation = operation,
        .id = named_id,
        .data = data,
    } };
}

/// The process sees `cancel = g`: the server stopped its run. Nothing it
/// writes now is read as the run's (I8).
fn stopped_act(env: *Env, index: usize) void {
    const h = &env.h;
    const run = &env.runs[index].?;
    if (run.kill_awaited) return;
    switch (run.plan.stop) {
        .settled => {
            h.worker_stopped_answer(run.slot);
            env.runs[index] = null;
        },
        .result_late => {
            // Written as it read the slot as its own, just before the stop.
            h.worker_answer_call(run.slot, run.request_id, .none);
            env.runs[index] = null;
        },
        .query => {
            // Begun before it saw the stop: it waits for the answer, and
            // is killed when the grace passes. A run that has had all
            // its exchanges has no turn left to hand over (a process
            // side refuses the next): it waits all the same.
            if (run.queries_done < shm_layout.exchanges_max) {
                harness.worker_query_write(h, run.slot, run.queries_done, "SELECT 1");
            }
            run.kill_awaited = true;
        },
        .nothing => run.kill_awaited = true,
        .dies => worker_die(env, index),
    }
}

fn plan_draw(env: *Env) Plan {
    if (env.draining) return .{ .queries = 0, .end = .none, .stop = .settled };
    const queries: u8 = switch (env.prng.enum_weighted(QueryCount, env.weights.query_count)) {
        .zero => 0,
        .few => env.prng.range_inclusive(u8, 1, 4),
        .many => env.prng.range_inclusive(u8, 5, constants.worker_queries_max - 1),
        .at_most => constants.worker_queries_max,
        .past_most => constants.worker_queries_max + 1,
    };
    return .{
        .queries = queries,
        .end = env.prng.enum_weighted(RunEnd, env.weights.run_end),
        .stop = env.prng.enum_weighted(StopAnswer, env.weights.stop_answer),
    };
}

// =====================================================================
// The end.
// =====================================================================

/// Nothing more is asked, and every process answers at once and
/// cleanly: every dispatch must resolve, and every slot be let go.
fn drain(env: *Env) void {
    const h = &env.h;
    env.draining = true;
    env.mood = .commits;
    env.fan_out = .none;
    env.pace = PRNG.ratio(1, 1);
    h.sidecar.submitted_dispatch_name = null;
    h.storage.test_die_at_commit = false;
    if (h.storage.test_died) restart_after_death(env);
    env.restart_due = false;
    // The log working again: a restart.
    if (env.log_off_restart_step != null) restart(env);
    for (&env.runs) |*run_or_null| {
        const run = if (run_or_null.*) |*live| live else continue;
        run.plan.end = switch (run.plan.end) {
            .silent, .dies => .none,
            .none, .named, .named_unlisted, .threw, .malformed => run.plan.end,
        };
        run.plan.stop = switch (run.plan.stop) {
            .query, .nothing, .dies => .settled,
            .settled, .result_late => run.plan.stop,
        };
    }
    for (0..drain_ticks_max) |_| {
        if (!h.server.sidecar_any_ready()) request_process_replace(env);
        // What is held is sent again once other code pairs.
        if (h.server.pending_index.held_count() > 0) {
            h.sidecar.handlers_fingerprint +%= 1;
            request_process_replace(env);
            env.stats.deploys += 1;
        }
        mood_apply(env);
        if (!workers_connected(h)) h.connect_workers();
        workers_act(env);
        h.tick_all();
        request_poll(env);
        const settled = !env.request.active and env.dispatches_count == 0 and
            runs_none(env) and h.worker_lifecycle_settled();
        if (settled) break;
    } else @panic("worker lifecycle fuzz: the dispatches did not settle");
}

/// No worker process is in a run the model knows of: one killed is
/// not over until its process runs no more (`kills_observe`).
fn runs_none(env: *const Env) bool {
    for (env.runs) |run| {
        if (run != null) return false;
    }
    return true;
}

/// Everything is resolved, and a server started on the log finds
/// nothing to recover.
fn settled_check(env: *Env) void {
    const h = &env.h;
    assert(env.dispatches_count == 0);
    for (env.runs) |run| assert(run == null);
    h.restart() catch |err| std.debug.panic("restart: {}", .{err});
    generation_begin(env);
    assert(h.server.pending_index.len == 0);
    // I5: no failure recorded but by an entry 4, each once.
    const rows = h.storage.query(Count, "SELECT count(*) AS n FROM worker_failures_seen;", .{});
    assert(rows.?.n == @as(i64, @intCast(env.stats.committed_failure)));
}

// =====================================================================
// The model, after every tick.
// =====================================================================

/// The harness's tick observer. A server that died at a COMMIT ran on
/// in memory to the end of its tick, with nothing more reaching its log
/// or database (`Storage.test_log_fd`): only what its log holds counts.
fn observe(h: *TestHarness) void {
    const env: *Env = @alignCast(@fieldParentPtr("h", h));
    env.fan_out_post = @max(env.fan_out_post, h.sidecar.submitted_fan_out_post);
    env.stats.fan_outs += h.sidecar.submitted_fan_outs;
    h.sidecar.submitted_fan_outs = 0;
    if (h.storage.test_died) {
        log_observe(env);
        return;
    }
    kills_observe(env);
    log_observe(env);
    runs_observe(env);
    h.worker_calls_forget();
    runs_check(env);
    model_check(env);
    slots_observe(env);
    liveness_check(env);
    env.log_was_off = h.wal.?.disabled;
}

/// The kills the server asked since the last tick, and the processes
/// they ended: a process ended so ends its run.
///
/// A process ends when the kill reaches it, in the turn of the loop
/// that asked it (`TestHarness.kills_take`); its place is started again,
/// with a new id, only once its supervisor has reaped it and waited out
/// its backoff, ticks later (`Supervisor.tick`). So its run ends when
/// its process runs no more, not when its place's id changes: a server
/// that frees the run's entry in the tick that asked the kill may settle
/// before the place is started again (`drain`).
fn kills_observe(env: *Env) void {
    const h = &env.h;
    env.stats.kills += h.killed_count;
    // The harness keeps a bounded record of them, for its tests.
    h.killed_count = 0;
    for (&env.processes, &h.workers, &env.runs) |*process, *worker, *run| {
        if (process.* == worker.process) {
            // Ended, and its place not yet started again.
            if (run.* != null and h.process_gone(process.*)) run.* = null;
            continue;
        }
        // Its place was started again: the process it held ended. A
        // process this fuzzer ended itself is not seen here
        // (`worker_die` takes the new id).
        process.* = worker.process;
        run.* = null;
        env.stats.worker_kills += 1;
    }
}

// =====================================================================
// The log.
// =====================================================================

/// The next entry the server appended, by its header, with its body when
/// it is an entry 5 (in `body`); null when there is none. The server
/// appends an entry in one write before it returns to the tick, so an
/// entry is never seen in part.
fn log_next(env: *Env, body: *[wal.RunEnded.size_max]u8) ?struct {
    header: EntryHeader,
    offset: u64,
    body_len: usize,
} {
    const stat = std.posix.fstat(env.log_fd) catch unreachable;
    const size: u64 = @intCast(stat.size);
    assert(size >= env.log_offset);
    if (size == env.log_offset) return null;
    assert(size - env.log_offset >= @sizeOf(EntryHeader));
    var bytes: [@sizeOf(EntryHeader)]u8 = undefined;
    const read = std.posix.pread(env.log_fd, &bytes, env.log_offset) catch unreachable;
    assert(read == bytes.len);
    const header = std.mem.bytesToValue(EntryHeader, &bytes);
    assert(header.entry_len >= @sizeOf(EntryHeader));
    assert(env.log_offset + header.entry_len <= size);
    const offset = env.log_offset;
    var body_len: usize = 0;
    if (header.entry_flags == .run_ended) {
        body_len = header.entry_len - @sizeOf(EntryHeader);
        assert(body_len <= body.len);
        const read_body = std.posix.pread(
            env.log_fd,
            body[0..body_len],
            offset + @sizeOf(EntryHeader),
        ) catch unreachable;
        assert(read_body == body_len);
    }
    env.log_offset += header.entry_len;
    return .{ .header = header, .offset = offset, .body_len = body_len };
}

fn log_observe(env: *Env) void {
    var body: [wal.RunEnded.size_max]u8 = undefined;
    while (log_next(env, &body)) |next| {
        const header = &next.header;
        // Kind 2 is no longer written.
        assert(header.entry_flags != .dead_dispatch);
        env.entry_last = .{ .offset = next.offset, .header = header.*, .resolved = null };
        if (header.entry_flags == .run_ended) {
            run_ended_seen(env, header, body[0..next.body_len]);
            continue;
        }
        // In the order the server applies an entry, and recovery reads
        // it: a submitted operation's completion resolves its dispatch,
        // then adds the ones it carries. With the index full, only that
        // order has room for them.
        if (header.entry_flags != .normal) {
            dispatch_resolved(env, header);
            // It records at most the one that takes the place it
            // resolved (`submitted_dispatches_max`).
            assert(header.dispatch_count <= constants.submitted_dispatches_max);
            env.stats.chained += header.dispatch_count;
        }
        for (0..header.dispatch_count) |index| {
            const id: pd.DispatchId = .{ .op = header.op, .index = @intCast(index) };
            dispatch_recorded(env, id);
        }
    }
}

/// An entry 5: how a run ended, recorded as the end was set (I3). The
/// first is what the run answered (or no_answer, for one the server
/// ended at its start); a later one only its named operation failing
/// for good, what it named kept; the data byte for byte.
fn run_ended_seen(env: *Env, header: *const EntryHeader, body: []const u8) void {
    const dispatch = model_find(env, header.completes()).?;
    const ended = wal.RunEnded.read(body).?;
    // Its reference, while the index holds it (an entry that resolves
    // it may follow in the same tick).
    if (env.h.server.pending_index.find(dispatch.id)) |pending| {
        assert(ended.reference == pending.reference);
    }
    if (dispatch.end_logged) |logged| {
        assert(logged == .named);
        assert(ended.end == .failed);
        assert(ended.end.failed.ended == .operation_failed);
        assert(ended.end.failed.named.?.eql(logged.named));
    } else if (dispatch.recovered) {
        assert(ended.end == .failed);
        assert(ended.end.failed.ended == .no_answer);
    } else {
        assert(dispatch.runs == 1);
        switch (dispatch.answer) {
            .unknown => assert(ended.end == .failed and ended.end.failed.ended == .no_answer),
            .threw => assert(ended.end == .failed and ended.end.failed.ended == .threw),
            .named => {
                assert(ended.end == .named);
                assert(ended.end.named.operation == @intFromEnum(dispatch.named));
                assert(ended.end.named.id == named_id);
            },
            .none => unreachable,
        }
    }
    if (ended.data.len > 0) {
        var buf: [64]u8 = undefined;
        assert(std.mem.eql(u8, ended.data, named_data(&buf, dispatch.id)));
    }
    dispatch.end_logged = ended.end;
    env.stats.runs_ended += 1;
    // A restart right after it, now and then.
    if (!env.draining and !env.h.storage.test_died and env.prng.chance(PRNG.ratio(1, 16))) {
        env.restart_due = true;
    }
}

fn dispatch_recorded(env: *Env, id: pd.DispatchId) void {
    // Recorded once: an op is never reused.
    assert(model_find(env, id) == null);
    const pending = env.h.server.pending_index.find(id).?;
    assert(!pending.recovered);
    assert(env.dispatches_count < dispatches_max);
    env.dispatches[env.dispatches_count] = .{
        .id = id,
        .worker = @enumFromInt(pending.operation),
        .post = data_number(pending.body_slice(), "post"),
        .sub = data_number(pending.body_slice(), "i"),
    };
    env.dispatches_count += 1;
    env.stats.dispatches += 1;
}

/// I1: a terminal entry resolves a dispatch the log recorded and has not
/// resolved, of the kind its end calls for. I5: its failure is in the
/// database once if it is resolved by its failure operation, and not at
/// all otherwise (but in the tick a death at COMMIT rolled it back).
fn dispatch_resolved(env: *Env, header: *const EntryHeader) void {
    const index = model_index(env, header.completes()).?;
    const dispatch = &env.dispatches[index];
    // A dispatch not read from the log at start ends only after its run.
    if (!dispatch.recovered) assert(dispatch.runs == 1);
    switch (header.entry_flags) {
        .normal, .dead_dispatch, .run_ended => unreachable,
        .run_named_none => {
            // No entry 5: it is resolved as its end is set, maybe in the
            // tick that set it.
            assert(!dispatch.recovered);
            assert(dispatch.answer == .none);
            assert(dispatch.end_logged == null);
            assert(dispatch.end == null or dispatch.end.? == .none);
            assert(dispatch.submitted_named == 0);
            assert(dispatch.submitted_failure == 0);
            env.stats.named_none += 1;
        },
        .completion => {
            // Submitted only once the log holds its end.
            const end = dispatch.end_logged.?;
            assert(dispatch.answer == .named);
            assert(end == .named);
            assert(header.operation == @intFromEnum(dispatch.named));
            assert(dispatch.submitted_failure == 0);
            env.stats.committed_named += 1;
        },
        .completion_failure => {
            const end = dispatch.end_logged.?;
            assert(end == .failed);
            assert(header.operation == @intFromEnum(App.worker_failure(dispatch.worker)));
            env.stats.committed_failure += 1;
        },
    }
    if (!env.h.storage.test_died) {
        const rows = failure_rows(env, dispatch);
        assert(rows == @intFromBool(header.entry_flags == .completion_failure));
    }
    env.entry_last.?.resolved = dispatch.*;
    env.dispatches[index] = env.dispatches[env.dispatches_count - 1];
    env.dispatches_count -= 1;
}

fn model_index(env: *const Env, id: pd.DispatchId) ?usize {
    for (env.dispatches[0..env.dispatches_count], 0..) |*dispatch, index| {
        if (dispatch.id.eql(id)) return index;
    }
    return null;
}

fn model_find(env: *Env, id: pd.DispatchId) ?*Dispatch {
    const index = model_index(env, id) orelse return null;
    return &env.dispatches[index];
}

// =====================================================================
// The runs.
// =====================================================================

/// The worker CALLs sent since the last tick: each is the first and
/// only run of its dispatch (I2), given to a process in no run (I7).
fn runs_observe(env: *Env) void {
    const entries = &env.h.server.worker_dispatch.entries;
    var seen = env.request_id_seen;
    for (entries, 0..) |*entry, slot| {
        if (entry.state == .free) continue;
        if (entry.request_id <= env.request_id_seen) continue;
        seen = @max(seen, entry.request_id);
        run_begin(env, @intCast(slot));
    }
    env.request_id_seen = seen;
}

fn run_begin(env: *Env, slot: u8) void {
    const h = &env.h;
    const entry = &h.server.worker_dispatch.entries[slot];
    // A CALL is sent in a tick and read in a later one.
    assert(entry.state == .in_flight);
    const id = entry.dispatch_id();
    const dispatch = model_find(env, id).?;
    assert(!dispatch.recovered);
    assert(dispatch.runs == 0);
    dispatch.runs = 1;
    assert(h.server.pending_index.find(id).?.state == .running);

    // The process the CALL is given to is one of the harness's.
    const index = for (&h.workers, 0..) |*worker, worker_index| {
        if (worker.process == entry.owner) break worker_index;
    } else unreachable;
    assert(env.runs[index] == null);
    env.runs[index] = .{
        .slot = slot,
        .request_id = entry.request_id,
        .process = entry.owner,
        .dispatch = id,
        .plan = plan_draw(env),
    };
    env.stats.runs += 1;
}

/// I7, I8: a process has at most one entry that is not free; one whose
/// run's function may still be running keeps its entry, which names it
/// and is in flight or stopping.
fn runs_check(env: *Env) void {
    const h = &env.h;
    const entries = &h.server.worker_dispatch.entries;
    for (entries, 0..) |*a, index| {
        if (a.state == .free) continue;
        for (entries[index + 1 ..]) |*b| {
            if (b.state != .free) assert(a.owner != b.owner);
        }
    }
    for (&env.runs, 0..) |*run_or_null, index| {
        const run = if (run_or_null.*) |*live| live else continue;
        if (!worker_connected(h, index)) continue;
        assert(h.workers[index].process == run.process);
        const entry = &entries[run.slot];
        assert(entry.state == .in_flight or entry.state == .stopping);
        assert(entry.request_id == run.request_id);
        assert(entry.owner == run.process);
        if (entry.state == .stopping and !run.stopped_seen) {
            run.stopped_seen = true;
            env.stats.runs_stopped += 1;
        }
    }
}

// =====================================================================
// The pending index.
// =====================================================================

/// The pending index holds exactly the dispatches the log has not
/// resolved, each run at most once (I2), each end as its run answered
/// (I3).
fn model_check(env: *Env) void {
    const index = &env.h.server.pending_index;
    assert(index.len == env.dispatches_count);
    for (index.entries[0..index.len]) |*pending| {
        const dispatch = model_find(env, pending.id).?;
        assert(pending.recovered == dispatch.recovered);
        assert(dispatch.runs <= 1);
        switch (pending.state) {
            .pending => assert(dispatch.runs == 0),
            .running => assert(dispatch.runs == 1),
            .ended => end_check(dispatch, pending.end),
        }
    }
}

/// Liveness: not every unresolved dispatch that is not held waits,
/// ended and in no slot, for something other than a slot and a request
/// process (`PendingDispatch.owed`). Such a wait could only end by
/// another dispatch's end: were they all to wait, none would ever
/// resolve, until a restart. Before an operation submitted for a
/// dispatch took the place it resolves (`submitted_dispatches_max`),
/// one refused for room waited so: 41 of seeds 1 to 300 ended here
/// (seed 4: all 16 waiting, each operation dispatching two; seed 9: all
/// 19, held dispatches released past the sixteen).
fn liveness_check(env: *Env) void {
    const index = &env.h.server.pending_index;
    var waiting: u8 = 0;
    var others: u8 = 0;
    for (index.entries[0..index.len]) |*pending| {
        if (pending.held) continue;
        if (pending.state == .ended and !pending.in_slot and !pending.owed()) {
            waiting += 1;
        } else {
            others += 1;
        }
    }
    if (waiting > 0 and others == 0) {
        std.debug.panic("worker lifecycle fuzz: all {d} unresolved dispatches that are not " ++
            "held wait, and none can free a place ({d} held)", .{
            waiting,
            index.held_count(),
        });
    }
}

fn end_check(dispatch: *Dispatch, end: pd.PendingDispatch.End) void {
    if (dispatch.end) |seen| {
        if (end_eql(seen, end)) return;
        // I3: only a named end changes, when its operation did not
        // commit, and what it named is kept.
        assert(seen == .named);
        assert(end == .failed);
        assert(end.failed.ended == .operation_failed);
        assert(end.failed.named.?.eql(seen.named));
        dispatch.end = end;
        return;
    }
    // A recovered dispatch's end is set as the server starts
    // (`generation_begin`).
    assert(!dispatch.recovered);
    assert(dispatch.runs == 1);
    switch (dispatch.answer) {
        .unknown => assert(end == .failed and end.failed.ended == .no_answer),
        .threw => assert(end == .failed and end.failed.ended == .threw),
        .none => assert(end == .none),
        .named => {
            assert(end == .named);
            assert(end.named.operation == @intFromEnum(dispatch.named));
            assert(end.named.id == named_id);
        },
    }
    dispatch.end = end;
}

fn end_eql(a: pd.PendingDispatch.End, b: pd.PendingDispatch.End) bool {
    return switch (a) {
        .none => b == .none,
        .named => |named| b == .named and b.named.eql(named),
        .failed => |failed| b == .failed and b.failed.ended == failed.ended and
            (failed.named == null) == (b.failed.named == null) and
            (failed.named == null or failed.named.?.eql(b.failed.named.?)),
    };
}

// =====================================================================
// The submitted operations.
// =====================================================================

/// The pipeline slots that took an operation submitted for a dispatch
/// since the last tick, and the submissions let go.
fn slots_observe(env: *Env) void {
    const slots = env.h.server.pipeline_slots;
    assert(slots.len <= env.slot_references.len);
    for (env.dispatches[0..env.dispatches_count]) |*dispatch| {
        const submission = dispatch.submission orelse continue;
        const slot = &slots[submission.slot];
        const serves = slot.stage != .idle and slot.kind == .submitted and
            slot.reference == submission.reference;
        if (!serves) submission_ended(env, dispatch);
    }
    for (slots, 0..) |*slot, index| {
        if (slot.stage == .idle) {
            env.slot_references[index] = 0;
            continue;
        }
        if (slot.kind != .submitted) continue;
        if (slot.reference == env.slot_references[index]) continue;
        env.slot_references[index] = slot.reference;
        submitted_begin(env, index);
    }
}

/// I4: one slot serves the dispatch, and runs what its end calls for:
/// the operation it named, or its failure operation, given what it
/// named (I6). A held dispatch is never submitted.
fn submitted_begin(env: *Env, slot_index: usize) void {
    const slots = env.h.server.pipeline_slots;
    const slot = &slots[slot_index];
    const sidecar = &slot.sidecar;
    const id: pd.DispatchId = .{
        .op = sidecar.worker_completes_op,
        .index = sidecar.worker_completes_index,
    };
    assert(id.op != 0);
    for (slots, 0..) |*other, index| {
        if (index == slot_index or other.stage == .idle or other.kind != .submitted) continue;
        assert(!id.eql(.{
            .op = other.sidecar.worker_completes_op,
            .index = other.sidecar.worker_completes_index,
        }));
    }
    const pending = env.h.server.pending_index.find(id).?;
    assert(pending.state == .ended);
    assert(pending.in_slot);
    assert(!pending.held);
    assert(sidecar.worker_attempt >= 1);
    assert(sidecar.worker_attempt == pending.submissions);
    const dispatch = model_find(env, id).?;
    assert(dispatch.submission == null);
    // Never while the log takes no writes (as the tick began: it may
    // stop taking them later in the tick).
    assert(!env.log_was_off);
    dispatch.submission = .{
        .slot = @intCast(slot_index),
        .reference = slot.reference,
        .failure = sidecar.worker_failure,
        .lost = pending.lost,
        .fingerprint = env.h.sidecar.handlers_fingerprint,
    };
    const body = slot.msg().body[0..sidecar.body_len];
    var data_buf: [64]u8 = undefined;
    const data = named_data(&data_buf, id);
    if (sidecar.worker_failure) {
        assert(sidecar.operation == App.worker_failure(dispatch.worker));
        assert(pending.end == .failed);
        failure_body_check(dispatch, pending, body, data);
        if (pending.end.failed.ended == .operation_failed) env.stats.named_given += 1;
        dispatch.submitted_failure += 1;
        env.stats.submitted_failure += 1;
    } else {
        assert(dispatch.answer == .named);
        assert(pending.end == .named);
        assert(sidecar.operation == dispatch.named);
        assert(slot.msg().id == named_id);
        assert(std.mem.eql(u8, body, data));
        dispatch.submitted_named += 1;
        env.stats.submitted_named += 1;
    }
}

/// I6: the failure operation's body, byte for byte: the worker, how its
/// run ended, the data it was dispatched with and, when the operation
/// it named did not commit, what it named.
fn failure_body_check(
    dispatch: *const Dispatch,
    pending: *const pd.PendingDispatch,
    body: []const u8,
    data: []const u8,
) void {
    const failed = pending.end.failed;
    var args_buf: [128]u8 = undefined;
    const args = dispatch_args(&args_buf, dispatch.post, dispatch.sub);
    const dispatched = args[pd.dispatch_args_id_size..];
    var expected_buf: [protocol.worker_failure_body_max]u8 = undefined;
    var expected = std.fmt.bufPrint(
        &expected_buf,
        "{{\"worker\":\"{s}\",\"ended\":\"{s}\",\"data\":{s}",
        .{ @tagName(dispatch.worker), @tagName(failed.ended), dispatched },
    ) catch unreachable;
    if (failed.ended == .operation_failed) {
        const named = failed.named.?;
        assert(named.operation == @intFromEnum(dispatch.named));
        assert(named.id == named_id);
        const tail = std.fmt.bufPrint(
            expected_buf[expected.len..],
            ",\"named\":{{\"operation\":\"{s}\",\"id\":\"{x:0>32}\",\"data\":{s}}}",
            .{ @tagName(dispatch.named), named_id, data },
        ) catch unreachable;
        expected = expected_buf[0 .. expected.len + tail.len];
    } else {
        assert(failed.named == null);
    }
    expected_buf[expected.len] = '}';
    expected = expected_buf[0 .. expected.len + 1];
    assert(std.mem.eql(u8, body, expected));
}

/// A submission let go with no commit (I4) leaves its cause behind:
/// the dispatch is held, its named end failed for good, a loss was
/// counted, or the log takes no writes (it is owed to the next start).
/// Never a wait for room: its operation takes the place it resolves
/// (`submitted_dispatches_max`), so each cause leads on to a commit.
fn submission_ended(env: *Env, dispatch: *Dispatch) void {
    const submission = dispatch.submission.?;
    dispatch.submission = null;
    const h = &env.h;
    // A death at COMMIT rolled back the commit: the next start decides.
    if (h.storage.test_died) return;
    const pending = h.server.pending_index.find(dispatch.id).?;
    assert(!pending.in_slot or pending.reference != submission.reference);
    if (pending.held) {
        assert(submission.failure);
        env.stats.held += 1;
    } else if (!submission.failure and pending.end == .failed) {
        assert(pending.end.failed.ended == .operation_failed);
        env.stats.operation_failed += 1;
    } else if (pending.lost > submission.lost) {
        assert(pending.lost < constants.submitted_lost_max);
        env.stats.lost += 1;
    } else if (submission.failure and h.sidecar.handlers_fingerprint != submission.fingerprint) {
        // Held, and released in the same tick by a request process
        // with other code, which may have taken it again already.
        env.stats.held += 1;
        env.stats.released_unseen += 1;
    } else {
        assert(h.wal.?.disabled);
    }
}
