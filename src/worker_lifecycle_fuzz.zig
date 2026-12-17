//! Worker lifecycle fuzzer: dispatches, runs and their ends, through the
//! real server, checked against a model after every tick.
//!
//! A worker's life crosses the whole server: a request's handle
//! dispatches it (a log entry), a worker process runs it (a worker
//! slot, its CALL, the queries it asks), its end submits an operation
//! that runs in the request process (a pipeline slot), and that
//! operation's commit or failure resolves it (another log entry). Any
//! of those processes may die between any two steps, and the server
//! may restart from its log. `worker_dispatch_fuzz.zig` drives the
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
//! included, so the model sees the server between any two ticks.
//!
//! Each step, at random (weights drawn per seed: swarm testing):
//!
//! - a request whose handle dispatches none, one or two workers;
//! - the worker processes that are gone connect again, or one dies;
//! - a worker process writes on its socket what the bus cannot read (a
//!   frame with a wrong checksum, one past the longest): the bus closes
//!   the connection on its own, and the process runs on until the kill
//!   the server asks at the close;
//! - the request process dies, and another takes its place;
//! - the next submitted operation dispatches a worker of its own;
//! - the server restarts from its log (at a rate drawn per seed);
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
//! and every run, submission and terminal entry seen. After every tick,
//! by the names the server's code gives them:
//!
//! - I1: a dispatch is resolved by exactly one terminal entry
//!   (completion, completion_failure, dead_dispatch, run_named_none),
//!   of the kind its answer calls for, and the pending index holds
//!   exactly the dispatches the log has not resolved.
//! - I2: a dispatch's worker runs at most once: never again after a
//!   restart, and never one the restarted server read from its log.
//! - I3: a run's end is what its process answered (or no_answer when
//!   it said nothing in time, died, or the server restarted), and
//!   changes only from named to failed(operation_failed).
//! - I4: at most one pipeline slot serves a dispatch, and what it runs
//!   is the named operation once, or the failure operation at most
//!   once per server (a restart may submit again one that did not
//!   commit), as its second attempt only after the named one failed.
//! - I7, I8: a worker process has at most one entry that is not free,
//!   and while its run's function may still be running (it has not
//!   answered, said it settled, or ended) its entry is not freed nor
//!   given to another run, nor the process another run. A close of its
//!   connection, whoever made it, ends it (its kill is asked) before
//!   its entry is freed.
//!
//! At the end the processes answer at once and nothing more is asked:
//! every dispatch must be resolved and every slot free; a last restart
//! must recover nothing.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const constants = @import("framework/constants.zig");
const wal = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const App = @import("app.zig");
const harness = @import("sim_sidecar_harness.zig");

const TestHarness = harness.TestHarness;
const WorkerAnswer = harness.WorkerAnswer;
const EntryHeader = wal.EntryHeader;

const log = std.log.scoped(.fuzz);

/// The two workers the simulated handle may dispatch.
const worker_names = [_][]const u8{ harness.worker_name, harness.worker_name_second };

/// What a run names, when it names an operation.
const named_data = "{\"charge_id\":\"ch_1\"}";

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
    submitted_dispatches,
    idle,
};

const DispatchCount = enum { none, one, two };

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
        };
        weights.action.request = @max(weights.action.request, 50);
        weights.action.workers_connect = @max(weights.action.workers_connect, 10);
        weights.action.worker_dies = @min(weights.action.worker_dies, 1);
        // As rare as a death, and in every seed: the coverage asks for it.
        weights.action.worker_socket_breaks = 1;
        weights.action.request_process_dies = @min(weights.action.request_process_dies, 5);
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
        weights.run_end.silent = @min(weights.run_end.silent, 3);
        weights.mood.commits = @max(weights.mood.commits, 200);
        weights.mood.silent = @min(weights.mood.silent, 5);
        weights.mood.cut_short = @min(weights.mood.cut_short, 10);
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
    /// Submissions seen: of the named operation, by any server; of the
    /// failure operation, by this server (I4).
    submitted_named: u8 = 0,
    submitted_failure: u8 = 0,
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
    dead: u64 = 0,
    named_none: u64 = 0,
    restarts: u64 = 0,
    kills: u64 = 0,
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
    mood: Mood,
    /// The end: nothing more is asked, and every process answers.
    draining: bool,

    dispatches: [dispatches_max]Dispatch,
    dispatches_count: u8,
    /// The run each worker process of the harness may be in, by index.
    runs: [harness.sim_worker_processes]?Run,
    /// Each process's id when last seen: another means the server had
    /// it killed (`TestHarness.worker_killed`).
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
    dir_buf: [64]u8,
    dir_len: usize,
    wal_path_buf: [96]u8,
    stats: Stats,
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
    env.mood = .commits;
    env.draining = false;
    env.dispatches_count = 0;
    env.runs = [_]?Run{null} ** harness.sim_worker_processes;
    env.request_id_seen = 0;
    env.slot_references = [_]u128{0} ** constants.pipeline_slots_max;
    env.request = .{};
    env.posts = 0;
    env.log_offset = 0;
    env.stats = .{};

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
        "committed_failure={d} dead={d} named_none={d} restarts={d} kills={d}", .{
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
        stats.dead,
        stats.named_none,
        stats.restarts,
        stats.kills,
    });
}

// =====================================================================
// Steps.
// =====================================================================

fn step(env: *Env) void {
    const h = &env.h;
    env.stats.steps += 1;
    if (!h.server.sidecar_any_ready()) request_process_replace(env);
    if (env.prng.chance(PRNG.ratio(1, 100))) {
        env.mood = env.prng.enum_weighted(Mood, env.weights.mood);
    }
    mood_apply(env);
    if (env.prng.chance(env.restart_ratio)) {
        restart(env);
        return;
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
        // Once: the next submitted operation's handle dispatches it.
        .submitted_dispatches => h.sidecar.submitted_dispatch_name = harness.worker_name,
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
    sidecar.write_sql = if (env.mood == .write_fails) row_taken else null;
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
    h.sidecar.restart_as_new_process();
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
    h.restart() catch |err| std.debug.panic("restart: {}", .{err});
    env.stats.restarts += 1;
    generation_begin(env);
    h.connect_sidecar();
    h.connect_http();
}

/// A server has started on the log: whatever the log left unresolved
/// is recovered, ended no_answer, and never run (I2). Nothing of the
/// last server's processes, runs or slots is left.
fn generation_begin(env: *Env) void {
    const h = &env.h;
    log_observe(env);
    const stat = std.posix.fstat(env.log_fd) catch unreachable;
    // A start appends nothing, and sets nothing aside: every entry's
    // transaction committed.
    assert(@as(u64, @intCast(stat.size)) == env.log_offset);

    const index = &h.server.pending_index;
    assert(index.len == env.dispatches_count);
    for (env.dispatches[0..env.dispatches_count]) |*dispatch| {
        const pending = index.find(dispatch.id).?;
        assert(pending.recovered);
        assert(pending.state == .ended);
        assert(pending.end == .failed);
        assert(pending.end.failed == .no_answer);
        dispatch.recovered = true;
        dispatch.end = pending.end;
        dispatch.submitted_failure = 0;
    }
    env.runs = [_]?Run{null} ** harness.sim_worker_processes;
    for (&env.processes, &h.workers) |*process, *worker| process.* = worker.process;
    env.request_id_seen = 0;
    env.slot_references = [_]u128{0} ** constants.pipeline_slots_max;
    env.request = .{};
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

    // A product of its own each time.
    env.posts += 1;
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
/// run's entry, and the kill ends it (`TestHarness.worker_killed`), in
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
    switch (run.plan.end) {
        .none => dispatch.answer = .none,
        .named => {
            const named = App.worker_operations[@intFromEnum(dispatch.worker)];
            if (named.len == 0) {
                dispatch.answer = .none;
            } else {
                dispatch.named = named[env.prng.index(named)];
                dispatch.answer = .named;
                answer = answer_named(dispatch.named);
            }
        },
        .named_unlisted => {
            // Its failure operation, which a worker may not name.
            const operation = App.worker_failure(dispatch.worker);
            answer = answer_named(operation);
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

fn answer_named(operation: App.Operation) WorkerAnswer {
    return .{ .named = .{
        .operation = operation,
        .id = harness.worker_dispatch_id,
        .data = named_data,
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
        mood_apply(env);
        if (!workers_connected(h)) h.connect_workers();
        workers_act(env);
        h.tick_all();
        request_poll(env);
        const settled = !env.request.active and env.dispatches_count == 0 and
            h.worker_lifecycle_settled();
        if (settled) break;
    } else @panic("worker lifecycle fuzz: the dispatches did not settle");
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
}

// =====================================================================
// The model, after every tick.
// =====================================================================

/// The harness's tick observer.
fn observe(h: *TestHarness) void {
    const env: *Env = @alignCast(@fieldParentPtr("h", h));
    kills_observe(env);
    log_observe(env);
    runs_observe(env);
    worker_calls_forget(h);
    runs_check(env);
    model_check(env);
    slots_observe(env);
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

/// The next entry the server appended, by its header; null when there is
/// none. The server appends an entry in one write before it returns to
/// the tick, so an entry is never seen in part.
fn log_next(env: *Env) ?EntryHeader {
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
    env.log_offset += header.entry_len;
    return header;
}

fn log_observe(env: *Env) void {
    while (log_next(env)) |header| {
        // In the order the server applies an entry, and recovery reads
        // it: a submitted operation's completion resolves its dispatch,
        // then adds the ones it carries. With the index full, only that
        // order has room for them.
        if (header.entry_flags != .normal) dispatch_resolved(env, &header);
        for (0..header.dispatch_count) |index| {
            const id: pd.DispatchId = .{ .op = header.op, .index = @intCast(index) };
            dispatch_recorded(env, id);
        }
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
    };
    env.dispatches_count += 1;
    env.stats.dispatches += 1;
}

/// I1: a terminal entry resolves a dispatch the log recorded and has not
/// resolved, of the kind its run's answer calls for.
fn dispatch_resolved(env: *Env, header: *const EntryHeader) void {
    const index = model_index(env, header.completes()).?;
    const dispatch = &env.dispatches[index];
    // A dispatch not read from the log at start ends only after its run.
    if (!dispatch.recovered) assert(dispatch.runs == 1);
    switch (header.entry_flags) {
        .normal => unreachable,
        .run_named_none => {
            assert(!dispatch.recovered);
            assert(dispatch.answer == .none);
            assert(dispatch.submitted_named == 0);
            assert(dispatch.submitted_failure == 0);
            env.stats.named_none += 1;
        },
        .completion => {
            assert(!dispatch.recovered);
            assert(dispatch.answer == .named);
            assert(header.operation == @intFromEnum(dispatch.named));
            assert(dispatch.submitted_failure == 0);
            env.stats.committed_named += 1;
        },
        .completion_failure => {
            assert(dispatch.recovered or dispatch.answer != .none);
            assert(header.operation == @intFromEnum(App.worker_failure(dispatch.worker)));
            env.stats.committed_failure += 1;
        },
        .dead_dispatch => {
            assert(dispatch.recovered or dispatch.answer != .none);
            env.stats.dead += 1;
        },
    }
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
        // I3: only a named end changes, when its operation did not commit.
        assert(seen == .named);
        assert(end == .failed and end.failed == .operation_failed);
        dispatch.end = end;
        return;
    }
    // A recovered dispatch's end is set as the server starts
    // (`generation_begin`).
    assert(!dispatch.recovered);
    assert(dispatch.runs == 1);
    switch (dispatch.answer) {
        .unknown => assert(end == .failed and end.failed == .no_answer),
        .threw => assert(end == .failed and end.failed == .threw),
        .none => assert(end == .none),
        .named => assert(end == .named and end.named.operation == @intFromEnum(dispatch.named)),
    }
    dispatch.end = end;
}

fn end_eql(a: pd.PendingDispatch.End, b: pd.PendingDispatch.End) bool {
    return switch (a) {
        .none => b == .none,
        .named => |named| b == .named and b.named.operation == named.operation and
            b.named.id == named.id,
        .failed => |ended| b == .failed and b.failed == ended,
    };
}

// =====================================================================
// The submitted operations.
// =====================================================================

/// The pipeline slots that took an operation submitted for a dispatch
/// since the last tick.
fn slots_observe(env: *Env) void {
    const slots = env.h.server.pipeline_slots;
    assert(slots.len <= env.slot_references.len);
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
/// the named operation, once; or the failure operation, at most once by
/// this server, the second attempt only after the named one.
fn submitted_begin(env: *Env, slot_index: usize) void {
    const slots = env.h.server.pipeline_slots;
    const sidecar = &slots[slot_index].sidecar;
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
    const dispatch = model_find(env, id).?;
    if (sidecar.worker_failure) {
        assert(sidecar.operation == App.worker_failure(dispatch.worker));
        assert(dispatch.submitted_failure == 0);
        dispatch.submitted_failure = 1;
        assert(pending.end == .failed);
        if (sidecar.worker_attempt == 2) {
            assert(!dispatch.recovered);
            assert(dispatch.submitted_named == 1);
            assert(pending.end.failed == .operation_failed);
        } else {
            assert(sidecar.worker_attempt == 1);
            assert(pending.end.failed != .operation_failed);
        }
        env.stats.submitted_failure += 1;
    } else {
        assert(sidecar.worker_attempt == 1);
        assert(!dispatch.recovered);
        assert(dispatch.answer == .named);
        assert(sidecar.operation == dispatch.named);
        assert(dispatch.submitted_named == 0);
        dispatch.submitted_named = 1;
        env.stats.submitted_named += 1;
    }
}
