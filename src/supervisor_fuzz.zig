//! Supervisor fuzzer: the sidecar processes' lives against a machine
//! that reuses pids at once, through the real server, the real
//! supervisor and the wiring between them (`framework/supervision.zig`),
//! checked at every signal and after every tick.
//!
//! The question it asks is the one worker gap 3 was about
//! (`docs/internal/decision-sidecar-fault-model.md`): can a kill reach a
//! process other than the one meant, and can a worker's slot be freed
//! while its process may still run? A pid names a process only until
//! that process is reaped; a busy machine gives it to the next process
//! in milliseconds. The machine here (`sim_os.zig`) gives it at once,
//! the lowest free first, and starts processes of its own whenever the
//! fuzzer says, so that every window between an exit and a kill is one
//! a stranger can fill.
//!
//! The setup. The sidecar simulation's harness (`sim_sidecar_harness.zig`),
//! with a log: a whole server over `SimIO`, its supervisor
//! (`SupervisorType(SimOS)`) starting the request processes and the
//! worker processes as the server starts, the server told of each start
//! and reap, its kills carried out by the supervisor. In
//! `tiger-fuzz-sidecar`.
//!
//! Each step, at random (weights drawn per seed: swarm testing):
//!
//! - a request whose handle dispatches a worker; a run answered (named
//!   none, threw), or a stopped run's process saying it is free;
//! - a worker process connects, from the supervisor's child or from a
//!   process that child started (`npx` starts `node`), with its READY;
//! - a worker process connects and lies in READY: another place's id,
//!   an id reaped, one never given, the other role, or its own id from a
//!   process that left its group before it connected; each refused;
//! - the process that connected exits (and, at once or not, a stranger
//!   takes its pid); the supervisor's child exits while what it started
//!   runs on; the socket is broken, the bus closes it, the process runs
//!   on;
//! - strangers start and exit; the next spawn fails;
//! - the request process dies; every process is replaced
//!   (`sidecars-restart`); the server restarts.
//!
//! The checks:
//!
//! - K1, at every signal (`SimOS.signal_group`): the group's leader is a
//!   child of the supervisor it has not reaped, and every process the
//!   signal reaches is of the instance that leader was started as.
//! - K2, around every carrying out of the kills the server asked for
//!   (`TestHarness.kills_observer`): each kill asked of a process whose
//!   supervisor's child is not reaped sends exactly one signal, to that
//!   instance's group, and one asked of a process reaped sends none.
//! - K3, after every tick: a worker slot freed, or given to another
//!   process, while its process's connection was not ready (it closed,
//!   or the server gave up on it), is freed only once no process of that
//!   instance runs.
//! - K4, after every tick: a process the server pairs runs in the group
//!   of the instance its id names, so that the kill of that group
//!   reaches it; a READY that lies is refused.
//! - K5, after every tick: no process of a sidecar instance runs past
//!   its leader's reap (a member that outlived its leader was killed
//!   with its group before the reap), but for a process that left its
//!   group.
//!
//! At the end the processes connect and answer, and everything settles.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const fuzz = @import("fuzz_lib.zig");
const protocol = @import("framework/protocol.zig");
const harness = @import("sim_sidecar_harness.zig");
const SimOS = @import("sim_os.zig").SimOS;

const TestHarness = harness.TestHarness;

const log = std.log.scoped(.fuzz);

const Action = enum {
    request,
    worker_answer,
    worker_connect,
    worker_lie,
    worker_exit,
    leader_exit,
    socket_break,
    stranger_start,
    stranger_exit,
    request_process_dies,
    sidecars_restart,
    spawn_fails,
    server_restart,
    idle,
};

const Lie = enum { other_place, reaped, never_given, role, group_left };

const Weights = struct {
    action: PRNG.EnumWeightsType(Action),
    lie: PRNG.EnumWeightsType(Lie),
    /// How often a stranger takes the pid of a process that just
    /// exited, before anything else runs.
    stranger_in_window: PRNG.Ratio,
    /// How often a worker process connects from what its supervisor's
    /// child started, not from the child itself.
    descendant: PRNG.Ratio,

    fn init(prng: *PRNG) Weights {
        var weights: Weights = .{
            .action = fuzz.random_enum_weights(prng, Action),
            .lie = fuzz.random_enum_weights(prng, Lie),
            .stranger_in_window = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
            .descendant = PRNG.ratio(prng.int_inclusive(u64, 4), 4),
        };
        weights.action.request = @max(weights.action.request, 20);
        weights.action.worker_connect = @max(weights.action.worker_connect, 20);
        weights.action.worker_answer = @max(weights.action.worker_answer, 10);
        // Each costs many ticks: rare.
        weights.action.request_process_dies = @min(weights.action.request_process_dies, 2);
        weights.action.sidecars_restart = @min(weights.action.sidecars_restart, 1);
        weights.action.server_restart = @min(weights.action.server_restart, 1);
        weights.action.spawn_fails = @min(weights.action.spawn_fails, 2);
        // In every seed: the coverage asks for them.
        weights.action.worker_exit = @max(weights.action.worker_exit, 3);
        weights.action.worker_lie = @max(weights.action.worker_lie, 2);
        weights.action.leader_exit = @max(weights.action.leader_exit, 2);
        // A kill of a process that runs: the bus closes its connection,
        // and it runs on until the kill the server asks at the close.
        weights.action.socket_break = @max(weights.action.socket_break, 2);
        return weights;
    }
};

const Stats = struct {
    steps: u64 = 0,
    requests: u64 = 0,
    runs_answered: u64 = 0,
    stops_answered: u64 = 0,
    connects: u64 = 0,
    connects_descendant: u64 = 0,
    lies: u64 = 0,
    lies_refused: u64 = 0,
    worker_exits: u64 = 0,
    leader_exits: u64 = 0,
    strangers_in_window: u64 = 0,
    socket_breaks: u64 = 0,
    strangers: u64 = 0,
    request_process_deaths: u64 = 0,
    restarts_all: u64 = 0,
    spawns_failed: u64 = 0,
    server_restarts: u64 = 0,
    kills_asked: u64 = 0,
    kills_signalled: u64 = 0,
    kills_reaped: u64 = 0,
    slots_freed_closed: u64 = 0,
    pairs: u64 = 0,
};

const Env = struct {
    h: TestHarness,
    prng: PRNG,
    weights: Weights,
    stats: Stats,
    /// The strangers started, by serial: the fuzzer's to end.
    strangers: [strangers_max]u64,
    strangers_count: u8,
    /// Ids a place had, and has no more: an id reaped.
    retired: [retired_max]u64,
    retired_count: u8,
    /// The id each place had when last looked at.
    places_seen: [places_max]u64,
    /// The owner each worker slot had when last looked at, 0 for free,
    /// and whether that owner's connection was ready then.
    owners_seen: [worker_slots_max]u64,
    /// K2: the kills asked when they were carried out, and for each
    /// whether its instance's leader was not reaped.
    kills_pending: [kills_pending_max]KillPending,
    kills_pending_count: u8,
    /// K2: the instances signalled while kills were carried out.
    signalled: [kills_pending_max]u64,
    signalled_count: u8,
    signals_watched: bool,
    /// K4: the channels ready when last looked at, by process.
    ready_seen: [connections_max]u64,
    /// A request is out, for this many ticks.
    request_ticks: ?u32,
    posts: u64,
    /// A lie is out on a worker's socket: the connection with this fd
    /// must not pair.
    lie_fd: ?harness.SimIO.fd_t,
    dir_buf: [128]u8,
    dir_len: usize,
    wal_path_buf: [160]u8,

    const strangers_max = 24;
    const retired_max = 64;
    const places_max = harness.supervised_places;
    const WorkerDispatch = @FieldType(harness.Server, "worker_dispatch");
    const worker_slots_max = @typeInfo(@FieldType(WorkerDispatch, "entries")).array.len;
    const kills_pending_max = 32;
    const connections_max = @typeInfo(@FieldType(harness.Server, "sidecar_channels")).array.len;

    const KillPending = struct { id: u64, unreaped: bool };
};

const FuzzArgs = fuzz.FuzzArgs;

/// The steps a smoke run takes, and the most a coverage check needs.
const coverage_steps_min = 3_000;

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const events_max = args.events_max orelse coverage_steps_min;

    const env = try allocator.create(Env);
    defer allocator.destroy(env);

    try env_init(env, allocator, args.seed);
    defer env_deinit(env);

    while (env.stats.steps < events_max) step(env);
    finish(env);
    stats_print(env);

    if (events_max >= coverage_steps_min) {
        assert(env.stats.kills_signalled > 0);
        assert(env.stats.worker_exits > 0);
        assert(env.stats.lies_refused > 0);
        assert(env.stats.pairs > 0);
    }
}

fn env_init(env: *Env, allocator: std.mem.Allocator, seed: u64) !void {
    env.prng = PRNG.from_seed(seed);
    env.weights = Weights.init(&env.prng);
    env.stats = .{};
    env.strangers_count = 0;
    env.retired_count = 0;
    env.places_seen = @splat(0);
    env.owners_seen = @splat(0);
    env.kills_pending_count = 0;
    env.signalled_count = 0;
    env.signals_watched = false;
    env.ready_seen = @splat(0);
    env.lie_fd = null;
    env.request_ticks = null;
    env.posts = 0;

    const dir = try std.fmt.bufPrint(&env.dir_buf, "/tmp/tiger_supervisor_fuzz.{d}.{x}", .{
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
    env.h.tick_observer = &observe;
    env.h.kills_observer = &kills_observe;
    env.h.os.signal_observer = .{ .context = env, .observe = signal_observe };
    places_look(env);

    env.h.connect_sidecar();
    env.h.connect_http();
}

fn env_deinit(env: *Env) void {
    env.h.tick_observer = null;
    env.h.kills_observer = null;
    env.h.os.signal_observer = null;
    env.h.deinit();
    std.fs.cwd().deleteTree(env.dir_buf[0..env.dir_len]) catch {};
}

fn env_of(h: *TestHarness) *Env {
    return @fieldParentPtr("h", h);
}

fn step(env: *Env) void {
    env.stats.steps += 1;
    const h = &env.h;
    switch (env.prng.enum_weighted(Action, env.weights.action)) {
        .request => request(env),
        .worker_answer => worker_answer(env),
        .worker_connect => worker_connect(env),
        .worker_lie => worker_lie(env),
        .worker_exit => worker_exit(env),
        .leader_exit => leader_exit(env),
        .socket_break => socket_break(env),
        .stranger_start => _ = stranger_start(env),
        .stranger_exit => stranger_exit(env),
        .request_process_dies => {
            h.sidecar_replace();
            env.stats.request_process_deaths += 1;
        },
        .sidecars_restart => {
            _ = h.sidecars_restart();
            env.stats.restarts_all += 1;
            request_process_ensure(env);
        },
        .spawn_fails => {
            h.os.spawn_fails = true;
            env.stats.spawns_failed += 1;
        },
        .server_restart => server_restart(env),
        .idle => {},
    }
    for (0..env.prng.range_inclusive(u8, 1, 3)) |_| {
        h.tick_all();
        request_poll(env);
    }
}

// =====================================================================
// The actions.
// =====================================================================

fn request_process_ensure(env: *Env) void {
    const h = &env.h;
    if (h.server.sidecar_any_ready()) return;
    if (h.io.clients[h.sidecar.slot].connected) h.sidecar.disconnect();
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.os.running(h.sidecar.os_serial) != null) break;
        h.tick_all();
    } else @panic("supervisor fuzz: the request process's place was not started again");
    h.connect_sidecar_unsettled();
}

/// A request whose handle dispatches a worker: sent, and answered in
/// the steps after (`request_poll`).
fn request(env: *Env) void {
    const h = &env.h;
    if (env.request_ticks != null) return;
    request_process_ensure(env);
    h.sidecar.dispatch_worker_name = harness.worker_name;
    // A product of its own each time.
    env.posts += 1;
    var body_buf: [128]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buf,
        "{{\"id\":\"{x:0>32}\",\"name\":\"Widget\",\"price_cents\":100}}",
        .{(@as(u128, 0x5eed) << 96) | env.posts},
    ) catch unreachable;
    h.io.inject_post(TestHarness.http_slot, "/products", body);
    env.request_ticks = 0;
    env.stats.requests += 1;
}

/// The request out has its answer, or its connection closed.
fn request_poll(env: *Env) void {
    const ticks = &(env.request_ticks orelse return);
    const h = &env.h;
    const slot = TestHarness.http_slot;
    const answered = h.io.read_response(slot) != null or
        h.io.read_close_response(slot) != null or
        h.io.clients[slot].server_closed;
    if (!answered) {
        ticks.* += 1;
        if (ticks.* > request_ticks_max) @panic("supervisor fuzz: a request was not answered");
        return;
    }
    env.request_ticks = null;
    h.sidecar.dispatch_worker_name = null;
    h.prepare_next_request();
}

/// Past the time limit of the request's CALL (5 s) and its waits for a
/// slot and a process.
const request_ticks_max = 4_000;

/// The worker that runs `process`, if it is one of the harness's and
/// its process runs.
fn worker_of(env: *Env, process: u64) ?usize {
    for (&env.h.workers, 0..) |*worker, index| {
        if (worker.process != process) continue;
        if (env.h.worker_os_process(index) == null) return null;
        return index;
    }
    return null;
}

fn worker_answer(env: *Env) void {
    const h = &env.h;
    const dispatch = &h.server.worker_dispatch;
    if (h.worker_stopping_index()) |index| {
        if (worker_of(env, dispatch.entries[index].owner) != null and env.prng.boolean()) {
            h.worker_stopped_answer(index);
            env.stats.stops_answered += 1;
            return;
        }
    }
    const index = h.worker_unanswered_index() orelse return;
    const entry = &dispatch.entries[index];
    // A process that runs no more answers nothing.
    if (worker_of(env, entry.owner) == null) return;
    const answer: harness.WorkerAnswer = if (env.prng.boolean()) .none else .{ .threw = "no" };
    h.worker_answer_call(index, entry.request_id, answer);
    env.stats.runs_answered += 1;
}

/// A worker process that is not connected and runs.
fn worker_idle_pick(env: *Env) ?usize {
    const start = env.prng.int_inclusive(usize, harness.sim_worker_processes - 1);
    for (0..harness.sim_worker_processes) |offset| {
        const index = (start + offset) % harness.sim_worker_processes;
        if (env.h.worker_connected(index)) continue;
        if (env.h.worker_os_process(index) == null) continue;
        return index;
    }
    return null;
}

fn worker_connected_pick(env: *Env) ?usize {
    const start = env.prng.int_inclusive(usize, harness.sim_worker_processes - 1);
    for (0..harness.sim_worker_processes) |offset| {
        const index = (start + offset) % harness.sim_worker_processes;
        if (!env.h.worker_connected(index)) continue;
        if (env.h.worker_os_process(index) == null) continue;
        return index;
    }
    return null;
}

fn worker_connect(env: *Env) void {
    const h = &env.h;
    const index = worker_idle_pick(env) orelse return;
    if (env.prng.chance(env.weights.descendant) and descendant_room(env)) {
        h.worker_descendant_become(index);
        env.stats.connects_descendant += 1;
    }
    h.worker_connect_ready_sent(index);
    env.stats.connects += 1;
}

fn descendant_room(env: *const Env) bool {
    return env.h.os.running_count() + 4 < SimOS.processes_max;
}

/// A worker process connects and lies in its READY. The server must
/// refuse it: no process it names is the one connected, or the one
/// connected could not be killed with it.
fn worker_lie(env: *Env) void {
    const h = &env.h;
    const index = worker_idle_pick(env) orelse return;
    if (!descendant_room(env)) return;
    const own = h.workers[index].process;
    var role: protocol.ProcessRole = .worker;
    const lie = env.prng.enum_weighted(Lie, env.weights.lie);
    const id: u64 = switch (lie) {
        .other_place => id: {
            const other = (index + 1) % harness.sim_worker_processes;
            break :id h.workers[other].process;
        },
        .reaped => id: {
            if (env.retired_count == 0) return;
            break :id env.retired[env.prng.int_inclusive(u8, env.retired_count - 1)];
        },
        .never_given => env.prng.int(u64) | 1,
        .role => id: {
            role = .requests;
            break :id own;
        },
        .group_left => id: {
            h.worker_descendant_become(index);
            h.os.group_leave(h.worker_os_process(index).?.pid);
            break :id own;
        },
    };
    if (id == 0 or (lie == .other_place and id == own)) return;
    env.stats.lies += 1;
    h.worker_connect_accepted(index);
    const client = h.workers[index].client;
    env.lie_fd = h.io.clients[client].fd;
    h.worker_ready_inject(index, id, role);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.clients[client].server_closed) break;
        h.tick_server();
    } else @panic("supervisor fuzz: a READY that lies was not refused");
    env.lie_fd = null;
    env.stats.lies_refused += 1;
    // A sidecar refused exits as its socket closes.
    h.worker_disconnect(index);
    if (h.worker_os_process(index)) |process| h.os.exit(process.pid);
    h.worker_leader_become(index);
}

fn worker_exit(env: *Env) void {
    const h = &env.h;
    const index = worker_connected_pick(env) orelse worker_idle_pick(env) orelse return;
    const process = h.worker_os_process(index).?;
    h.os.exit(process.pid);
    env.stats.worker_exits += 1;
    // The kernel closes its socket; a stranger may take its pid before
    // the server reads the close.
    h.actors_follow();
    stranger_in_window(env);
}

fn leader_exit(env: *Env) void {
    const h = &env.h;
    const index = env.prng.int_inclusive(usize, harness.sim_worker_processes - 1);
    const place = &h.supervision.supervisor.processes[h.workers[index].place];
    if (place.state != .running) return;
    const leader = h.os.process_of_pid(place.child.?).?;
    if (leader.state != .running) return;
    h.os.exit(leader.pid);
    env.stats.leader_exits += 1;
    h.actors_follow();
    stranger_in_window(env);
}

fn stranger_in_window(env: *Env) void {
    if (!env.prng.chance(env.weights.stranger_in_window)) return;
    if (stranger_start(env)) env.stats.strangers_in_window += 1;
}

fn socket_break(env: *Env) void {
    const h = &env.h;
    const index = worker_connected_pick(env) orelse return;
    const process = h.workers[index].process;
    if (h.worker_channel_index(process) == null) return;
    h.worker_socket_break(process, if (env.prng.boolean()) .crc_error else .oversized);
    env.stats.socket_breaks += 1;
}

fn stranger_start(env: *Env) bool {
    if (env.strangers_count == Env.strangers_max) return false;
    if (!descendant_room(env)) return false;
    const pid = env.h.os.stranger_start();
    env.strangers[env.strangers_count] = env.h.os.process_of_pid(pid).?.serial;
    env.strangers_count += 1;
    env.stats.strangers += 1;
    return true;
}

fn stranger_exit(env: *Env) void {
    if (env.strangers_count == 0) return;
    const index = env.prng.int_inclusive(u8, env.strangers_count - 1);
    const serial = env.strangers[index];
    env.strangers[index] = env.strangers[env.strangers_count - 1];
    env.strangers_count -= 1;
    // Not reached by any kill (K1): it runs until it exits.
    const process = env.h.os.running(serial).?;
    env.h.os.exit(process.pid);
}

fn server_restart(env: *Env) void {
    const h = &env.h;
    // A server that cannot start its processes does not start: not
    // what this fuzzer is about.
    h.os.spawn_fails = false;
    h.restart() catch |err| std.debug.panic("supervisor fuzz: restart: {}", .{err});
    env.request_ticks = null;
    h.sidecar.dispatch_worker_name = null;
    env.stats.server_restarts += 1;
    env.owners_seen = @splat(0);
    env.ready_seen = @splat(0);
    places_look(env);
    h.connect_sidecar();
    h.connect_http();
}

fn finish(env: *Env) void {
    const h = &env.h;
    request_process_ensure(env);
    for (0..request_ticks_max) |_| {
        if (env.request_ticks == null) break;
        h.tick_all();
        request_poll(env);
    }
    h.connect_workers();
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.worker_lifecycle_settled()) break;
        if (h.worker_stopping_index()) |index| h.worker_stopped_answer(index);
        if (h.worker_unanswered_index()) |index| {
            const entry = &h.server.worker_dispatch.entries[index];
            h.worker_answer_call(index, entry.request_id, .none);
        }
        h.tick_all();
    }
}

// =====================================================================
// The checks.
// =====================================================================

/// K1's partner: each signal the supervisor sends, seen as it is sent
/// (K1 itself is asserted by `SimOS.signal_group`).
fn signal_observe(context: *anyopaque, group: std.posix.pid_t, instance: u64) void {
    const env: *Env = @ptrCast(@alignCast(context));
    assert(group > 0);
    assert(instance != 0);
    if (!env.signals_watched) return;
    assert(env.signalled_count < Env.kills_pending_max);
    env.signalled[env.signalled_count] = instance;
    env.signalled_count += 1;
}

/// K2: around the carrying out of the kills.
fn kills_observe(h: *TestHarness, before: bool) void {
    const env = env_of(h);
    if (before) {
        env.kills_pending_count = 0;
        env.signalled_count = 0;
        for (h.server.sidecar_kills) |kill| {
            const id = kill orelse continue;
            env.kills_pending[env.kills_pending_count] = .{
                .id = id,
                .unreaped = instance_unreaped(env, id),
            };
            env.kills_pending_count += 1;
        }
        env.signals_watched = true;
        return;
    }
    env.signals_watched = false;
    for (env.kills_pending[0..env.kills_pending_count]) |pending| {
        var signals: u8 = 0;
        for (env.signalled[0..env.signalled_count]) |instance| {
            if (instance == pending.id) signals += 1;
        }
        env.stats.kills_asked += 1;
        if (pending.unreaped) {
            assert(signals == 1);
            env.stats.kills_signalled += 1;
        } else {
            assert(signals == 0);
            env.stats.kills_reaped += 1;
        }
    }
    // Nothing signalled that was not asked.
    for (env.signalled[0..env.signalled_count]) |instance| {
        const asked = for (env.kills_pending[0..env.kills_pending_count]) |pending| {
            if (pending.id == instance) break true;
        } else false;
        assert(asked);
    }
}

/// Whether the supervisor's child started as `id` is not reaped: it
/// runs, or is a zombie.
fn instance_unreaped(env: *const Env, id: u64) bool {
    for (&env.h.os.processes) |*process| {
        if (process.state == .free) continue;
        if (process.supervised and process.instance == id) return true;
    }
    return false;
}

fn instance_runs(env: *const Env, id: u64) bool {
    for (&env.h.os.processes) |*process| {
        if (process.state != .running) continue;
        if (process.instance == id) return true;
    }
    return false;
}

fn places_look(env: *Env) void {
    for (env.h.supervision.supervisor.processes, 0..) |*process, index| {
        if (env.places_seen[index] != 0 and env.places_seen[index] != process.id) {
            if (env.retired_count < Env.retired_max) {
                env.retired[env.retired_count] = env.places_seen[index];
                env.retired_count += 1;
            }
        }
        env.places_seen[index] = process.id;
    }
}

fn observe(h: *TestHarness) void {
    const env = env_of(h);
    // The harness keeps a bounded record of the kills, for its tests:
    // K2 has seen each. And of the worker CALLs: only those of runs not
    // over are kept.
    h.killed_count = 0;
    worker_calls_forget(h);
    places_look(env);
    slots_check(env);
    pairs_check(env);
    orphans_check(env);
}

/// K3.
fn slots_check(env: *Env) void {
    const h = &env.h;
    for (&h.server.worker_dispatch.entries, &env.owners_seen) |*entry, *seen| {
        const owner: u64 = if (entry.state == .free) 0 else entry.owner;
        defer seen.* = owner;

        if (seen.* == 0 or seen.* == owner) continue;
        // Let go of by a process whose connection is still ready: it
        // answered, or said it is free.
        const ready = for (&h.server.sidecar_channels) |*channel| {
            if (channel.ready and channel.process == seen.*) break true;
        } else false;
        if (ready) continue;
        if (instance_runs(env, seen.*)) {
            std.debug.panic("supervisor fuzz: K3: a worker slot of process 0x{x} was freed " ++
                "while a process of it runs", .{seen.*});
        }
        env.stats.slots_freed_closed += 1;
    }
}

/// K4.
fn pairs_check(env: *Env) void {
    const h = &env.h;
    const connections = &h.server.sidecar_bus.connections;
    for (&h.server.sidecar_channels, &env.ready_seen, connections) |*channel, *seen, *connection| {
        const process: u64 = if (channel.ready) channel.process else 0;
        defer seen.* = process;

        if (process == 0 or process == seen.*) continue;
        // A READY that lies is never paired.
        if (env.lie_fd) |fd| assert(connection.fd != fd);
        env.stats.pairs += 1;
        // Paired from the group of the instance it names: the kill of
        // that group reaches it.
        const supervised = h.server.supervised.of_id(process) orelse continue;
        for (&h.os.processes) |*os_process| {
            if (os_process.state != .running) continue;
            if (os_process.instance != process) continue;
            if (os_process.supervised) continue;
            // A process of the instance outside its group is one the
            // fuzzer made leave, and it never pairs (`worker_lie`).
            assert(os_process.group == supervised.group);
        }
    }
}

/// K5.
fn orphans_check(env: *const Env) void {
    const h = &env.h;
    for (&h.os.processes) |*process| {
        if (process.state != .running) continue;
        if (process.instance == 0 or process.supervised) continue;
        // A process that left its group is out of reach (the stated
        // limit): the fuzzer ends it at once.
        if (process.group == process.pid) continue;
        if (!instance_unreaped(env, process.instance)) {
            std.debug.panic("supervisor fuzz: K5: pid {d} of instance 0x{x} runs, and the " ++
                "leader it was started under was reaped", .{ process.pid, process.instance });
        }
    }
}

/// The harness records every worker CALL for its tests (I2 across their
/// restarts), in a bounded record: only those of runs not over are kept,
/// as `worker_lifecycle_fuzz.zig` keeps them.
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

fn stats_print(env: *const Env) void {
    const stats = &env.stats;
    log.info("supervisor fuzz: steps={d} requests={d} runs_answered={d} stops_answered={d} " ++
        "connects={d} connects_descendant={d} lies={d} lies_refused={d} worker_exits={d} " ++
        "leader_exits={d} strangers={d} strangers_in_window={d} socket_breaks={d} " ++
        "request_process_deaths={d} restarts_all={d} spawns_failed={d} server_restarts={d} " ++
        "kills_asked={d} kills_signalled={d} kills_reaped={d} slots_freed_closed={d} " ++
        "pairs={d} signals={d} reaps={d}", .{
        stats.steps,
        stats.requests,
        stats.runs_answered,
        stats.stops_answered,
        stats.connects,
        stats.connects_descendant,
        stats.lies,
        stats.lies_refused,
        stats.worker_exits,
        stats.leader_exits,
        stats.strangers,
        stats.strangers_in_window,
        stats.socket_breaks,
        stats.request_process_deaths,
        stats.restarts_all,
        stats.spawns_failed,
        stats.server_restarts,
        stats.kills_asked,
        stats.kills_signalled,
        stats.kills_reaped,
        stats.slots_freed_closed,
        stats.pairs,
        env.h.os.signals,
        env.h.os.reaps,
    });
}
