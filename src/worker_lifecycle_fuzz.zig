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
//! - the server restarts from its log (at a rate drawn per seed), or
//!   dies at its next COMMIT, or right after a run's end is recorded;
//! - the machine fails, between two ticks or at a COMMIT (`machine_fail`):
//!   each file keeps what a machine failure may leave of it, and the
//!   model is rebuilt from what the next start recovered, checked against
//!   what it knew (no work lost, no run whose dispatch is gone, every end
//!   the server had synced kept);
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
//!   leaves a cause behind (a counted loss, a hold, a wait for room,
//!   the end failing, the log off); none follows a commit; a held
//!   dispatch is never submitted.
//! - I5: exactly once in the database: each dispatch resolved by its
//!   failure operation has exactly one row of its failure, and one
//!   entry 4; one resolved otherwise has none; and there are no other
//!   rows. Process deaths, restarts, deaths at COMMIT, the log off and
//!   machine failures included (`decision-wal-dispatch-crash.md`).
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
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const constants = @import("framework/constants.zig");
const wal = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const protocol = @import("framework/protocol.zig");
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

/// A row every mutation's handle writes in the seeds that ask for it
/// (`Env.rows_written`): a request that dispatches nothing is then an
/// entry of its own in the log, which is not synced (only a worker's
/// are), and a machine failure can take it.
const rows_table = "CREATE TABLE fuzz_rows (n INTEGER);";
const row_plain = "INSERT INTO fuzz_rows (n) VALUES (1);";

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

/// What ends the server's process at random (`Env.crash_ratio`): it dies
/// at its next COMMIT; the machine fails now, between two ticks; the
/// machine fails at the next COMMIT, in the middle of a tick.
const Crash = enum { process_at_commit, machine, machine_at_commit };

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
    crash: PRNG.EnumWeightsType(Crash),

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
            .crash = fuzz.random_enum_weights(prng, Crash),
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
        // Every kind in every seed: the coverage asks for machine failures.
        weights.crash.process_at_commit = @max(weights.crash.process_at_commit, 1);
        weights.crash.machine = @max(weights.crash.machine, 1);
        weights.crash.machine_at_commit = @max(weights.crash.machine_at_commit, 1);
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
    /// Every end the log took for it (entries 5), each with where its
    /// entry ends in the file: a machine failure keeps every one the
    /// server synced (`Env.log_safe`).
    ends: [ends_max]LoggedEnd = undefined,
    ends_count: u8 = 0,
    /// Submissions seen, by any server.
    submitted_named: u32 = 0,
    submitted_failure: u32 = 0,
    /// A pipeline slot serves it now (I4): which, by its reference, and
    /// what the dispatch was when it was taken.
    submission: ?Submission = null,
};

/// Its first end, its named operation failing for good, and the end a
/// start gives one whose end a machine failure took.
const ends_max = 3;

const LoggedEnd = struct {
    end: pd.PendingDispatch.End,
    /// Where its entry ends in the log; 0 once it is known to be on the
    /// disk (read back after a machine failure).
    offset: u64,
};

/// A dispatch the log resolved, as it was when its terminal entry was
/// read: a machine failure can take the entry (with the transaction of
/// a submitted operation the database lost), and the dispatch is then
/// unresolved again.
const Resolved = struct {
    dispatch: Dispatch,
    flags: wal.EntryFlags,
    /// Where its terminal entry ends in the log; 0 once on the disk.
    offset: u64,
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
    /// It answered the stop with a QUERY or with nothing: it waits for
    /// its kill.
    stop_answered: bool = false,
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
    waits_room: u64 = 0,
    operation_failed: u64 = 0,
    /// Failure operations given `named` (I6).
    named_given: u64 = 0,
    deploys: u64 = 0,
    released_unseen: u64 = 0,
    deaths_at_commit: u64 = 0,
    log_offs: u64 = 0,
    /// Machine failures, at a COMMIT among them; what they took.
    machine_failures: u64 = 0,
    machine_failures_at_commit: u64 = 0,
    /// The database went back to its copy at a sync or a COMMIT since.
    database_rolled_back: u64 = 0,
    /// The log lost bytes past its last sync.
    log_cut: u64 = 0,
    /// Starts that kept entries of a tail they set aside (`Wal.tail_kept`).
    tails_kept: u64 = 0,
    /// Dispatches a machine failure took before their run, and ends of
    /// runs and resolutions it took in the tick it struck.
    dispatches_lost: u64 = 0,
    resolutions_lost: u64 = 0,
    ends_lost: u64 = 0,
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
    /// How often the server's process or its machine ends at random.
    crash_ratio: PRNG.Ratio,
    /// The death armed at the next COMMIT is the machine's.
    machine_at_death: bool,
    /// A step at which the machine fails whatever the ratio drew, so
    /// that every seed long enough for the coverage has one.
    machine_fail_step: u64,
    /// Every mutation's handle writes a row (`row_plain`).
    rows_written: bool,
    mood: Mood,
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
    /// A place in the pending index came free since the last look: a
    /// dispatch was resolved or held (`PendingIndex.room_freed`).
    room_freed: bool,
    /// The dispatches held at the last look.
    held_seen: u8,
    /// The bodies of the dispatches the next request makes, and of the
    /// one the next submitted operation makes: each its own.
    args_first: [128]u8,
    args_second: [128]u8,
    args_submitted: [128]u8,
    dir_buf: [64]u8,
    dir_len: usize,
    wal_path_buf: [96]u8,
    stats: Stats,
    allocator: std.mem.Allocator,
    /// Every dispatch the log resolved (`Resolved`).
    resolved: std.ArrayListUnmanaged(Resolved),
    /// What a machine failure would leave of the database (`Durability`).
    durability: Durability,
    /// Where the log ended when the server last went back to its event
    /// loop with every run's end synced (`Wal.ends_sync`): a machine
    /// failure keeps every end and resolution before it.
    log_safe: u64,
};

/// What a machine failure may leave of the database, which is in memory
/// here (`Storage.TestObserver`): SQLite keeps a prefix of its commits,
/// at least those up to its last sync (`Storage.journal_sync`). Kept:
/// a copy at that sync, and one at a COMMIT since, drawn uniformly
/// among them (a reservoir of one); the database as it is stands for
/// the last.
const Durability = struct {
    allocator: std.mem.Allocator,
    prng: PRNG,
    storage: *App.Storage,
    synced: []u8,
    sampled: ?[]u8,
    commits_since: u64,
    syncs: u64,

    fn init(
        durability: *Durability,
        allocator: std.mem.Allocator,
        seed: u64,
        storage: *App.Storage,
    ) void {
        durability.* = .{
            .allocator = allocator,
            .prng = PRNG.from_seed(seed),
            .storage = storage,
            .synced = storage.test_image_take(allocator),
            .sampled = null,
            .commits_since = 0,
            .syncs = 0,
        };
        storage.test_observer = .{
            .context = durability,
            .committed = on_committed,
            .synced = on_synced,
        };
    }

    fn deinit(durability: *Durability) void {
        durability.storage.test_observer = null;
        durability.allocator.free(durability.synced);
        if (durability.sampled) |sampled| durability.allocator.free(sampled);
    }

    fn on_committed(context: *anyopaque) void {
        const durability: *Durability = @ptrCast(@alignCast(context));
        durability.commits_since += 1;
        if (!durability.prng.chance(PRNG.ratio(1, durability.commits_since))) return;
        if (durability.sampled) |sampled| durability.allocator.free(sampled);
        durability.sampled = durability.storage.test_image_take(durability.allocator);
    }

    fn on_synced(context: *anyopaque) void {
        const durability: *Durability = @ptrCast(@alignCast(context));
        durability.synced_now();
        durability.syncs += 1;
    }

    /// The database as it is is on the disk.
    fn synced_now(durability: *Durability) void {
        durability.allocator.free(durability.synced);
        durability.synced = durability.storage.test_image_take(durability.allocator);
        if (durability.sampled) |sampled| durability.allocator.free(sampled);
        durability.sampled = null;
        durability.commits_since = 0;
    }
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
        // A machine failure, and what it is for: the server started on
        // what it left, and the checks after it ran.
        assert(env.stats.machine_failures > 0);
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
    // and a crash ends every run: at the most, one in about 600 steps lets
    // enough of them live. Every seed has one machine failure besides
    // (`machine_fail_step`).
    env.crash_ratio = switch (env.prng.int_inclusive(u8, 2)) {
        0 => PRNG.ratio(1, 3_000),
        1 => PRNG.ratio(1, 1_500),
        2 => PRNG.ratio(1, 600),
        else => unreachable,
    };
    env.machine_at_death = false;
    env.machine_fail_step = env.prng.range_inclusive(u64, 1, coverage_steps_min / 2);
    env.rows_written = env.prng.boolean();
    env.mood = .commits;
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
    env.room_freed = false;
    env.held_seen = 0;
    env.stats = .{};
    env.allocator = allocator;
    env.resolved = .{};
    env.log_safe = 0;

    // A directory of its own: seeds run side by side.
    const dir = try std.fmt.bufPrint(&env.dir_buf, "/tmp/tiger_worker_lifecycle_fuzz.{d}.{x}", .{
        std.os.linux.getpid(),
        seed,
    });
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
    env.h.storage.script_execute(rows_table);
    env.h.sidecar.submitted_failure_rows = true;
    env.durability.init(allocator, env.prng.int(u64), &env.h.storage);
    env.log_fd = try std.posix.open(wal_path, .{ .ACCMODE = .RDONLY }, 0);
    for (&env.processes, &env.h.workers) |*process, *worker| process.* = worker.process;
    env.h.tick_observer = &observe;

    env.h.connect_sidecar();
    env.h.connect_http();
}

fn env_deinit(env: *Env) void {
    env.durability.deinit();
    env.resolved.deinit(env.allocator);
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
        "runs_ended={d} restarts_after_run_ended={d} lost={d} held={d} waits_room={d} " ++
        "operation_failed={d} named_given={d} deploys={d} released_unseen={d} " ++
        "deaths_at_commit={d} log_offs={d}", .{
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
        stats.lost,
        stats.held,
        stats.waits_room,
        stats.operation_failed,
        stats.named_given,
        stats.deploys,
        stats.released_unseen,
        stats.deaths_at_commit,
        stats.log_offs,
    });
    log.info("worker lifecycle fuzz: machine_failures={d} at_commit={d} " ++
        "database_rolled_back={d} " ++
        "log_cut={d} tails_kept={d} dispatches_lost={d} resolutions_lost={d} ends_lost={d} " ++
        "database_syncs={d}", .{
        stats.machine_failures,
        stats.machine_failures_at_commit,
        stats.database_rolled_back,
        stats.log_cut,
        stats.tails_kept,
        stats.dispatches_lost,
        stats.resolutions_lost,
        stats.ends_lost,
        env.durability.syncs,
    });
}

// =====================================================================
// Steps.
// =====================================================================

fn step(env: *Env) void {
    const h = &env.h;
    env.stats.steps += 1;
    if (h.storage.test_died) {
        died(env);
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
    mood_apply(env);
    if (env.prng.chance(env.restart_ratio)) {
        restart(env);
        return;
    }
    if (env.stats.steps == env.machine_fail_step) {
        machine_fail(env);
        return;
    }
    if (env.prng.chance(env.crash_ratio)) {
        switch (env.prng.enum_weighted(Crash, env.weights.crash)) {
            .process_at_commit, .machine_at_commit => |crash| {
                if (!h.storage.test_die_at_commit) env.stats.deaths_at_commit += 1;
                h.storage.test_die_at_commit = true;
                env.machine_at_death = crash == .machine_at_commit;
            },
            .machine => {
                machine_fail(env);
                return;
            },
        }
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
    sidecar.write_sql = if (env.mood == .write_fails)
        row_taken
    else if (env.rows_written) row_plain else null;
    sidecar.writes_mutations_only = env.mood != .write_fails and env.rows_written;
    sidecar.submitted_silent = env.mood == .silent;
    sidecar.handle_result_cut_short = env.mood == .cut_short;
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

/// The server died at a COMMIT: its process alone, or the machine with
/// it (`Crash`).
fn died(env: *Env) void {
    assert(env.h.storage.test_died);
    if (env.machine_at_death) {
        env.machine_at_death = false;
        env.stats.machine_failures_at_commit += 1;
        machine_fail(env);
    } else {
        restart_after_death(env);
    }
}

/// The machine fails: now, between two ticks, or at the COMMIT where the
/// server died, in the middle of its tick. Each file keeps what a machine
/// failure may leave of it (`TestHarness.machine_fail`): the log, its
/// bytes up to a point at or past its last sync (`Wal.size_synced`); the
/// database, its commits up to one at or past its last sync
/// (`Durability`). Then a server starts on them, and the model is what
/// it recovered, checked against what the model knew:
///
/// - LOST: no transaction the database kept dispatched a worker, or
///   resolved a dispatch, that the log lost (`Recovery.marker_missing`).
/// - ORPHAN: no dispatch the start no longer holds had its worker run:
///   none acted outside for a transaction the database lost.
/// - DUP: a dispatch resolved by its failure operation in the database
///   is resolved in the log too, and is not submitted again (the I5
///   checks after it, at every resolution and at the end).
/// - Ends kept: a run's end, and a resolution of no transaction (entry
///   3), that the server wrote before it last went back to its event
///   loop (`Env.log_safe`) is what the start holds: kept by the sync
///   that came before (`Wal.ends_sync`), and not set aside behind a
///   transaction the database lost (`Wal.tail_kept`).
fn machine_fail(env: *Env) void {
    const h = &env.h;
    log_observe(env);
    const size: u64 = @intCast((std.posix.fstat(env.log_fd) catch unreachable).size);
    assert(size == env.log_offset);
    const synced = h.wal.?.size_synced;
    assert(synced <= size);
    const log_keep = if (env.prng.boolean()) size else env.prng.range_inclusive(u64, synced, size);
    if (log_keep < size) env.stats.log_cut += 1;
    const durability = &env.durability;
    const image: ?[]const u8 = switch (env.prng.int_inclusive(u8, 2)) {
        0 => durability.synced,
        1 => durability.sampled,
        2 => null,
        else => unreachable,
    };
    if (image != null) env.stats.database_rolled_back += 1;
    h.machine_fail(log_keep, image) catch |err| std.debug.panic("machine_fail: {}", .{err});
    // What is left is all on the disk now.
    durability.synced_now();
    env.stats.machine_failures += 1;
    env.stats.restarts += 1;
    machine_recovered_check(env);
}

fn dispatch_key(id: pd.DispatchId) u128 {
    return (@as(u128, id.op) << 8) | id.index;
}

/// What the log holds after a start's recovery, before the start's own
/// entries (`TestHarness.wal_size_opened`): the dispatches its entries
/// made, which of them have an end (entry 5) and which are resolved, and
/// the terminal entries of each kind.
const Walk = struct {
    made: std.AutoHashMapUnmanaged(u128, void) = .{},
    ended: std.AutoHashMapUnmanaged(u128, void) = .{},
    resolved: std.AutoHashMapUnmanaged(u128, void) = .{},
    completions: u64 = 0,
    completions_failure: u64 = 0,
    named_none: u64 = 0,

    fn deinit(walk: *Walk, allocator: std.mem.Allocator) void {
        walk.made.deinit(allocator);
        walk.ended.deinit(allocator);
        walk.resolved.deinit(allocator);
    }

    fn read(walk: *Walk, allocator: std.mem.Allocator, fd: std.posix.fd_t, size: u64) void {
        var offset: u64 = @sizeOf(App.Wal.RootEntry);
        while (offset < size) {
            var bytes: [@sizeOf(EntryHeader)]u8 = undefined;
            const read_len = std.posix.pread(fd, &bytes, offset) catch unreachable;
            assert(read_len == bytes.len);
            const header = std.mem.bytesToValue(EntryHeader, &bytes);
            assert(header.entry_len >= @sizeOf(EntryHeader));
            offset += header.entry_len;
            for (0..header.dispatch_count) |index| {
                const id: pd.DispatchId = .{ .op = header.op, .index = @intCast(index) };
                walk.made.put(allocator, dispatch_key(id), {}) catch @panic("OOM");
            }
            switch (header.entry_flags) {
                .normal => {},
                .run_ended => walk.ended.put(allocator, dispatch_key(header.completes()), {}) catch
                    @panic("OOM"),
                .completion, .completion_failure, .run_named_none, .dead_dispatch => {
                    walk.resolved.put(allocator, dispatch_key(header.completes()), {}) catch
                        @panic("OOM");
                    switch (header.entry_flags) {
                        .completion => walk.completions += 1,
                        .completion_failure => walk.completions_failure += 1,
                        .run_named_none => walk.named_none += 1,
                        else => unreachable,
                    }
                },
            }
        }
        assert(offset == size);
    }
};

/// After a machine failure: the checks `machine_fail` names, then the
/// model made what the start holds, as `generation_begin` expects it.
fn machine_recovered_check(env: *Env) void {
    const h = &env.h;
    const recovery = h.wal.?.recovery;
    // LOST.
    assert(!recovery.marker_missing);
    if (recovery.tail_kept > 0) env.stats.tails_kept += 1;

    var walk: Walk = .{};
    defer walk.deinit(env.allocator);

    walk.read(env.allocator, env.log_fd, h.wal_size_opened);

    var kept: [dispatches_max]Dispatch = undefined;
    var kept_count: u8 = 0;
    for (env.dispatches[0..env.dispatches_count]) |*dispatch| {
        if (!dispatch_kept_check(env, &walk, dispatch, null)) continue;
        kept[kept_count] = dispatch.*;
        kept_count += 1;
    }
    var resolved_kept: usize = 0;
    for (env.resolved.items) |*resolved| {
        if (!dispatch_kept_check(env, &walk, &resolved.dispatch, resolved)) continue;
        if (walk.resolved.contains(dispatch_key(resolved.dispatch.id))) {
            // Its resolution is on the disk now.
            resolved.offset = 0;
            env.resolved.items[resolved_kept] = resolved.*;
            resolved_kept += 1;
        } else {
            // Unresolved again: the start holds it.
            kept[kept_count] = resolved.dispatch;
            kept_count += 1;
        }
    }
    env.resolved.shrinkRetainingCapacity(resolved_kept);

    // The model is the start's pending index.
    const index = &h.server.pending_index;
    assert(index.len == kept_count);
    for (kept[0..kept_count]) |*dispatch| {
        const pending = index.find(dispatch.id).?;
        const ended = walk.ended.contains(dispatch_key(dispatch.id));
        dispatch.end_logged = if (ended) pending.end else null;
        dispatch.ends_count = 0;
        if (ended) {
            dispatch.ends[0] = .{ .end = pending.end, .offset = 0 };
            dispatch.ends_count = 1;
        }
    }
    env.dispatches_count = kept_count;
    stdx.copy_disjoint(.exact, Dispatch, env.dispatches[0..kept_count], kept[0..kept_count]);
    env.stats.committed_named = walk.completions;
    env.stats.committed_failure = walk.completions_failure;
    env.stats.named_none = walk.named_none;
    env.log_offset = h.wal_size_opened;
    env.log_safe = h.wal_size_opened;
    env.entry_last = null;
    generation_begin(env);
    h.connect_sidecar();
    h.connect_http();
}

/// One dispatch the model knew before the machine failed, `resolved`
/// when the log had resolved it: true when the start keeps it, and what
/// it keeps of it is what the server had made durable.
fn dispatch_kept_check(
    env: *Env,
    walk: *const Walk,
    dispatch: *const Dispatch,
    resolved: ?*const Resolved,
) bool {
    const key = dispatch_key(dispatch.id);
    if (!walk.made.contains(key)) {
        // ORPHAN: its transaction is gone, and its worker never ran.
        assert(dispatch.runs == 0);
        // One a start ended unrun may have had its failure operation
        // commit after it: that went with it, as the database keeps a
        // prefix of its commits.
        if (resolved) |terminal| assert(terminal.flags == .completion_failure);
        env.stats.dispatches_lost += 1;
        return false;
    }
    const pending = env.h.server.pending_index.find(dispatch.id);
    if (resolved) |terminal| {
        if (walk.resolved.contains(key)) {
            assert(pending == null);
            return true;
        }
        // Lost: the entry of a transaction the database lost (it is
        // submitted again), or one of no transaction the server wrote in
        // the tick the machine failed in, never synced.
        const of_transaction = terminal.flags == .completion or
            terminal.flags == .completion_failure;
        assert(of_transaction or terminal.offset > env.log_safe);
        env.stats.resolutions_lost += 1;
    } else {
        assert(!walk.resolved.contains(key));
    }
    // The start ended it with the last end the server synced, or one it
    // wrote after it; with none synced, maybe `no_answer`.
    const end = pending.?.end;
    var safe: ?pd.PendingDispatch.End = null;
    var matched = false;
    for (dispatch.ends[0..dispatch.ends_count]) |logged| {
        if (logged.offset <= env.log_safe) {
            safe = logged.end;
            matched = false;
        }
        if (end_eql(logged.end, end)) matched = true;
    }
    if (safe) |safe_end| {
        assert(matched or end_eql(safe_end, end));
    } else if (!matched) {
        assert(end == .failed and end.failed.ended == .no_answer);
    }
    if (dispatch.ends_count > 0) {
        if (!end_eql(dispatch.ends[dispatch.ends_count - 1].end, end)) env.stats.ends_lost += 1;
    }
    return true;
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
            // The last resolution the model took.
            const taken = env.resolved.pop().?;
            assert(taken.dispatch.id.eql(dispatch.id));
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
    env.room_freed = false;
    env.held_seen = 0;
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

/// The server waits for the process: it has written nothing since the
/// server's last frame in the slot.
fn worker_turn(h: *TestHarness, slot: u8) bool {
    const dispatch = &h.server.worker_dispatch;
    const header = &dispatch.region.?.slots[slot].header;
    return @atomicLoad(u32, &header.sidecar_seq, .acquire) < dispatch.server_seqs[slot];
}

/// The slot names the process: its run is not over. A stopped run's
/// slot no longer does (`WorkerDispatch.stop`), and that is how its
/// process learns of the stop.
fn worker_owns(h: *TestHarness, slot: u8, process: u64) bool {
    const header = &h.server.worker_dispatch.region.?.slots[slot].header;
    return @atomicLoad(u64, &header.owner, .acquire) == process;
}

fn run_act(env: *Env, index: usize) void {
    const run = &env.runs[index].?;
    // A QUERY past the most ends the run in the poll that reads it: the
    // slot no longer names the process by its next turn.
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

/// The process sees the slot no longer names it: the server stopped
/// its run. Nothing it writes now is read as the run's (I8).
fn stopped_act(env: *Env, index: usize) void {
    const h = &env.h;
    const run = &env.runs[index].?;
    if (run.stop_answered) return;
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
            // is killed when the grace passes.
            harness.worker_query_write(h, run.slot, run.queries_done, "SELECT 1");
            run.stop_answered = true;
        },
        .nothing => run.stop_answered = true,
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
    env.pace = PRNG.ratio(1, 1);
    h.sidecar.submitted_dispatch_name = null;
    h.storage.test_die_at_commit = false;
    if (h.storage.test_died) died(env);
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
/// not over until its supervisor has started its place
/// (`kills_observe`).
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
    if (h.storage.test_died) {
        log_observe(env);
        return;
    }
    kills_observe(env);
    log_observe(env);
    // At the end of a tick every run's end the server wrote is on the
    // disk (`Workers.ends_sync`), unless the log went off (its ends
    // before that were never synced, and a restart ends them
    // `no_answer`). A machine failure keeps every end before the point
    // where nothing waited for a sync (`log_safe`).
    const log_file = &h.wal.?;
    if (h.observing_tick_end and !log_file.disabled) assert(!log_file.sync_wanted);
    if (!log_file.disabled and !log_file.sync_wanted) env.log_safe = env.log_offset;
    runs_observe(env);
    worker_calls_forget(h);
    runs_check(env);
    model_check(env);
    slots_observe(env);
    env.log_was_off = h.wal.?.disabled;
    env.room_freed = false;
    env.held_seen = h.server.pending_index.held_count();
}

/// The kills the server asked since the last tick, and the processes
/// they ended: a process ended so ends its run.
fn kills_observe(env: *Env) void {
    const h = &env.h;
    env.stats.kills += h.killed_count;
    // The harness keeps a bounded record of them, for its tests.
    h.killed_count = 0;
    for (&env.processes, &h.workers, &env.runs) |*process, *worker, *run| {
        if (process.* == worker.process) continue;
        process.* = worker.process;
        run.* = null;
        env.stats.worker_kills += 1;
    }
}

/// The harness records every worker CALL for its tests (I2 across their
/// restarts), in a bounded record: only those of runs not over are kept
/// (`worker_calls_take` adds each once while its entry is not free).
/// This fuzzer counts runs itself (`Dispatch.runs`).
fn worker_calls_forget(h: *TestHarness) void {
    var kept: u32 = 0;
    for (h.worker_calls[0..h.worker_calls_count]) |call| {
        if (call.server_generation != h.server_generation) continue;
        const live = for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state != .free and entry.request_id == call.request_id) break true;
        } else false;
        if (!live) continue;
        h.worker_calls[kept] = call;
        kept += 1;
    }
    h.worker_calls_count = kept;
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
        if (header.entry_flags != .normal) dispatch_resolved(env, header);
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
    assert(dispatch.ends_count < ends_max);
    dispatch.ends[dispatch.ends_count] = .{
        .end = ended.end,
        .offset = env.entry_last.?.offset + header.entry_len,
    };
    dispatch.ends_count += 1;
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
    env.room_freed = true;
    env.resolved.append(env.allocator, .{
        .dispatch = dispatch.*,
        .flags = header.entry_flags,
        .offset = env.entry_last.?.offset + header.entry_len,
    }) catch @panic("worker lifecycle fuzz: out of memory");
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
    assert(!pending.waits_room);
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
    const body = slot.msg.?.body[0..sidecar.body_len];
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
        assert(slot.msg.?.id == named_id);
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
/// the dispatch is held, its named end failed for good, it waits for
/// room, a loss was counted, or the log takes no writes (it is owed to
/// the next start).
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
    } else if (pending.waits_room) {
        env.stats.waits_room += 1;
    } else if (pending.lost > submission.lost) {
        assert(pending.lost < constants.submitted_lost_max);
        env.stats.lost += 1;
    } else if (submission.failure and h.sidecar.handlers_fingerprint != submission.fingerprint) {
        // Held, and released in the same tick by a request process
        // with other code, which may have taken it again already.
        env.stats.held += 1;
        env.stats.released_unseen += 1;
    } else if (pending.in_slot) {
        // It waited for room, and a place came free in the same tick:
        // it was taken again.
        env.stats.waits_room += 1;
    } else if (env.room_freed or h.server.pending_index.held_count() > env.held_seen) {
        // It waited for room, and a place came free in the same tick:
        // it is owed, and taken again when a slot is.
        env.stats.waits_room += 1;
    } else {
        assert(h.wal.?.disabled);
    }
}
