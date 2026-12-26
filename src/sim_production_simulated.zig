//! The simulated side of `sim_production.zig`: the server compiled with
//! the example's project, on `SimIO`, on a database, log and failure
//! record of its own, driven tick by tick through the steps the
//! production run recorded.
//!
//! A harness of its own and not `sim_sidecar_harness.zig`: that one's
//! project is a changed example (`sim_sidecar_project.zig`), and its
//! sidecar answers what a test says. Here every CALL is answered by the
//! example's handlers (`replay_command.HandlersProcess`), and nothing of
//! this file names the shop.
//!
//! What it plays in the place of a process or of the machine: the
//! client (`request_run`), the request process (`calls_answer`), the
//! worker process (`worker_play`: no worker function runs, each run ends
//! as it did in production), the supervisor (`kills_take`), the clock
//! (`Clock`) and the random source (`draw_give`).

const std = @import("std");
const assert = std.debug.assert;

const stdx = @import("stdx");
const App = @import("app.zig");
const constants = @import("framework/constants.zig");
const cron = @import("framework/cron.zig");
const failure_record = @import("framework/failure_record.zig");
const protocol = @import("framework/protocol.zig");
const replay = @import("replay_command.zig");
const shm_process = @import("framework/shm_process.zig");
const sim_production = @import("sim_production.zig");
const Shell = @import("shell.zig");
const SimIO = @import("sim_io.zig").SimIO;
const Time = @import("framework/time.zig").Time;
const Trace = @import("trace.zig");
const Response = sim_production.Response;
const Run = sim_production.Run;
const Script = sim_production.Script;
const Step = sim_production.Step;

const Server = @import("framework/server.zig").ServerType(App, SimIO, App.Storage);
const StateMachine = @import("state_machine.zig").StateMachineType(App.Storage);

const registry_checksum = protocol.registry_checksum(App.Operation);

const http_listen_fd = 1;
const sidecar_listen_fd = 2;

const client_http = 0;
const client_requests = 1;
const client_worker = 2;

/// The supervisor's places (`Supervisor.processes`): the request
/// processes, then the workers'. One of each here.
const place_requests = 0;
const place_worker = App.sidecar_count;

const tick_ns = 10 * std.time.ns_per_ms;
/// More than any step takes when nothing is wrong.
const ticks_max = 2_000;
/// How long a CALL may take: a handler that never answers fails here.
const call_timeout_ms = 30_000;

/// The example's handlers, as `tiger-web replay` runs them.
const handlers_command = "cd " ++ sim_production.project_path ++ " && exec node --import tsx " ++
    "node_modules/tigerweb-node/src/bin/tigerweb-replay.ts";

/// A difference put on this side on purpose, to show it is found.
pub const Plant = union(enum) {
    none,
    /// The handlers' first answer that holds `from` holds `to`.
    answer: struct { from: []const u8, to: []const u8 },
    /// The first run of a worker does not answer.
    outcome,
    /// The last step's clock is a millisecond ahead.
    clock,
    /// The last step's reference has another low bit.
    reference,
    /// The database is changed once the server is stopped.
    database: []const u8,
};

/// The time the server is given: the wall clock is set, the monotonic
/// clock counts ticks.
const Clock = struct {
    ticks: u64 = 0,
    now_ms: i64,

    fn time(clock: *Clock) Time {
        return .{ .context = clock, .vtable = &.{
            .monotonic = monotonic,
            .realtime = realtime,
            .tick = tick,
        } };
    }

    fn monotonic(context: *anyopaque) u64 {
        const clock: *Clock = @ptrCast(@alignCast(context));
        return clock.ticks * tick_ns;
    }

    fn realtime(context: *anyopaque) i64 {
        const clock: *Clock = @ptrCast(@alignCast(context));
        return clock.now_ms * std.time.ns_per_ms;
    }

    fn tick(context: *anyopaque) void {
        const clock: *Clock = @ptrCast(@alignCast(context));
        clock.ticks += 1;
    }
};

/// A process of the simulation: what its supervisor told the server.
const Process = struct { id: u64 = 0, group: std.posix.pid_t = 0 };

pub const Simulated = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    db: [:0]const u8,
    plant: Plant,
    clock: Clock,

    io: SimIO,
    storage: App.Storage,
    sm: StateMachine,
    tracer: Trace.Tracer,
    wal: App.Wal,
    failures: failure_record.Writer,
    server: Server,
    handlers: replay.HandlersProcess,
    handlers_fingerprint: u128,
    running: bool,

    requests: Process,
    worker: Process,
    processes_started: u32,
    call_holders: [constants.pipeline_slots_max]shm_process.Holder,
    worker_holders: [constants.in_flight_workers_max]shm_process.Holder,
    call_buf: [protocol.frame_max]u8,

    /// What production did in the step under way, and how much of it
    /// was given.
    script: Script,
    draws_given: usize,
    /// The random source as it was set for the next draw: changed, the
    /// draw was made.
    prng_set: ?[4]u64,
    outcomes_given: usize,
    step_last: bool,

    record_next: u64,
    log_read: usize,

    /// Play the steps of `production`'s run, and return what the
    /// simulated server did with each.
    pub fn run(
        shell: *Shell,
        db: [:0]const u8,
        production: *const Run,
        plant: Plant,
    ) !Run {
        const arena = shell.arena.allocator();
        // Megabytes: too large for the stack.
        const sim = try arena.create(Simulated);
        sim.allocator = std.testing.allocator;
        sim.arena = arena;
        sim.db = db;
        sim.plant = plant;
        sim.clock = .{ .now_ms = production.migrated_ms };
        sim.running = false;
        sim.processes_started = 0;
        sim.record_next = 0;
        sim.log_read = 0;
        defer sim.stop();

        const steps = try arena.alloc(Step, production.steps.len);
        for (steps, production.steps, 0..) |*done, *recorded, index| {
            errdefer std.debug.print("simulated: step {d}: {}\n", .{ index, recorded.input });
            sim.step_last = index == production.steps.len - 1;
            done.* = try sim.step(recorded, production.lineage);
        }
        sim.stop();
        if (plant == .database) try sim_production.database_change(arena, db, plant.database);
        return .{
            .steps = steps,
            .database = try sim_production.database_dump(arena, db),
            .lineage = production.lineage,
            .migrated_ms = production.migrated_ms,
        };
    }

    fn step(sim: *Simulated, recorded: *const Step, lineage: u128) !Step {
        sim.script = try Script.init(sim.arena, recorded);
        sim.draws_given = 0;
        sim.prng_set = null;
        sim.outcomes_given = 0;
        var response: Response = .{};
        switch (recorded.input) {
            .start => |start_input| {
                sim.stop();
                try sim_production.database_change(sim.arena, sim.db, start_input.sql);
                try sim.start(lineage);
            },
            .request => |bytes| {
                if (sim.script.time_ms) |time_ms| sim.clock.now_ms = time_ms;
                response = try sim.request_run(bytes);
            },
        }
        try sim.settle();
        const log_path = try sim.path(".wal");
        const log = try std.fs.cwd().readFileAlloc(sim.arena, log_path, 64 * 1024 * 1024);
        defer sim.log_read = log.len;

        return .{
            .input = recorded.input,
            .response = response,
            .records = try sim_production.records_read(
                sim.arena,
                try sim.path(".failures"),
                &sim.record_next,
            ),
            .log = log[sim.log_read..],
        };
    }

    fn path(sim: *const Simulated, suffix: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintZ(sim.arena, "{s}{s}", .{ sim.db, suffix });
    }

    // ----- the server's start and stop -----

    /// In `main.zig`'s order (`server_run`).
    fn start(sim: *Simulated, lineage: u128) !void {
        assert(!sim.running);
        sim.storage = try App.Storage.open(sim.db);
        if (sim.storage.check() != null) return error.DatabaseRefused;
        if (sim.storage.settings_begin() != null) return error.DatabaseRefused;
        var pending_index = App.Wal.PendingIndex{};
        const wal_path = try sim.path(".wal");
        sim.wal = try App.Wal.open(wal_path, &pending_index, &sim.storage, lineage);
        const refusal = sim.storage.migrate(&.{
            .writer = std.io.null_writer.any(),
            .db_path = sim.db,
            .now_ms = sim.clock.now_ms,
        });
        if (refusal != null) return error.DatabaseRefused;
        sim.storage.ready();
        sim.wal.migration = @intCast(App.schema.migrations.len);

        sim.sm = StateMachine.init(&sim.storage, 0, sim_production.secret_key);
        sim.failures = try failure_record.Writer.open(try sim.path(".failures"), .{
            .slot_count = sim_production.record_slots,
            .inputs = true,
            .calls = true,
            .registry_checksum = registry_checksum,
        });
        sim.io.init_in_place(1);
        sim.io.peer_groups = .{
            .context = sim,
            .group_of_client = client_group,
            .pid_of_client = client_group,
        };
        sim.tracer = try Trace.Tracer.init(sim.allocator, sim.clock.time(), .{});
        sim.server = try Server.init(
            sim.allocator,
            &sim.io,
            &sim.sm,
            &sim.tracer,
            http_listen_fd,
            sim.clock.time(),
            &sim.wal,
            pending_index,
        );
        sim.server.wire_connections();
        sim.server.failures = &sim.failures;
        try sim.server.wire_sidecar_test(sim.allocator);
        sim.server.sidecar_bus.listen_fd = sidecar_listen_fd;
        try sim.handlers_start();
        sim.processes_start();
        sim.running = true;
    }

    fn handlers_start(sim: *Simulated) !void {
        const Handlers = replay.HandlersProcess;
        sim.handlers = try Handlers.start(sim.allocator, handlers_command, .held_back);
        var deadline = try replay.Deadline.start(call_timeout_ms);
        const ready = switch (try sim.handlers.frame_receive(&deadline)) {
            .frame => |frame| protocol.parse_ready_frame(frame) orelse return error.NotReady,
            .ended, .late => return error.HandlersNeverReady,
        };
        assert(ready.version == protocol.protocol_version);
        assert(ready.registry_checksum == registry_checksum);
        assert(ready.build_digest == App.build_digest);
        sim.handlers_fingerprint = ready.handlers_fingerprint;
    }

    fn processes_start(sim: *Simulated) void {
        Server.Processes.supervised_enable(&sim.server);
        sim.call_holders = @splat(.{});
        sim.process_start(&sim.requests, .requests);
        sim.process_start(&sim.worker, .worker);
    }

    /// Start a process in its place, connect it, and have it say READY.
    fn process_start(sim: *Simulated, process: *Process, role: protocol.ProcessRole) void {
        sim.processes_started += 1;
        process.* = .{
            .id = sim.processes_started,
            .group = 1_000 + @as(std.posix.pid_t, @intCast(sim.processes_started)),
        };
        const place: u8, const client: usize = switch (role) {
            .requests => .{ place_requests, client_requests },
            .worker => .{ place_worker, client_worker },
        };
        if (role == .worker) sim.worker_holders = @splat(.{});
        Server.Processes.supervised_started(&sim.server, place, .{
            .id = process.id,
            .role = role,
            .group = process.group,
        });
        sim.io.connect_client(client, sidecar_listen_fd);
        var ready: [protocol.ready_frame_size]u8 = undefined;
        protocol.build_ready_frame(
            &ready,
            registry_checksum,
            process.id,
            sim.handlers_fingerprint,
            App.build_digest,
            role,
        );
        var wire_buf: [8 + protocol.ready_frame_size]u8 = undefined;
        const wire = @import("sim_io.zig").build_wire_frame(&wire_buf, &ready);
        sim.io.inject_bytes(client, wire);
    }

    /// The pid of the process on a client, which leads its group
    /// (`SimIO.peer_groups`).
    fn client_group(context: *anyopaque, client: usize) ?std.posix.pid_t {
        const sim: *Simulated = @ptrCast(@alignCast(context));
        return switch (client) {
            client_requests => sim.requests.group,
            client_worker => sim.worker.group,
            else => null,
        };
    }

    fn stop(sim: *Simulated) void {
        if (!sim.running) return;
        sim.running = false;
        for (0..SimIO.clients_large) |client| {
            if (sim.io.clients[client].connected) sim.io.disconnect_client(client);
        }
        // The closes are read, and every kill they ask is dropped: the
        // processes end with their server.
        for (0..8) |_| {
            sim.io.run_for_ns(tick_ns);
            while (sim.server.sidecar_kill_take() != null) {}
        }
        sim.server.deinit(sim.allocator);
        sim.tracer.deinit(sim.allocator);
        sim.failures.deinit();
        sim.wal.deinit();
        sim.storage.deinit();
        _ = sim.handlers.end() catch {};
    }

    // ----- one step -----

    fn request_run(sim: *Simulated, request: []const u8) !Response {
        const client = &sim.io.clients[client_http];
        if (!client.connected) {
            sim.io.connect_client(client_http, http_listen_fd);
        }
        for (0..ticks_max) |_| {
            // Once at least: the server reads the step's clock.
            try sim.tick();
            if (client.accepted) break;
        } else return error.ClientNeverAccepted;
        sim.io.inject_bytes(client_http, request);
        for (0..ticks_max) |_| {
            try sim.tick();
            const bytes = client.recv_buf[0..client.recv_len];
            const closed = client.server_closed;
            const length = sim_production.response_length(bytes, closed) orelse continue;
            assert(length == bytes.len);
            const response = Response{ .bytes = try sim.arena.dupe(u8, bytes), .closed = closed };
            client.recv_len = 0;
            if (closed) sim.io.disconnect_client(client_http);
            return response;
        }
        return error.NoResponse;
    }

    /// Until nothing is left to do, as production was let settle.
    fn settle(sim: *Simulated) !void {
        for (0..ticks_max) |_| {
            try sim.tick();
            const slots_idle = for (sim.server.pipeline_slots) |*slot| {
                if (slot.stage != .idle) break false;
            } else true;
            const crons_wait = for (sim.crons()) |*entry| {
                if (entry.state != .waiting) break false;
            } else true;
            if (sim.server.pending_index.len == 0 and slots_idle and crons_wait) return;
        }
        std.debug.print("simulated: {d} of {d} draws, {d} of {d} runs\n", .{
            sim.draws_given,    sim.script.draws.len,
            sim.outcomes_given, sim.script.outcomes.len,
        });
        return error.NeverSettled;
    }

    fn tick(sim: *Simulated) !void {
        sim.draw_give();
        sim.crons_hold();
        sim.server.tick();
        sim.draw_give();
        try sim.kills_take();
        try sim.calls_answer();
        try sim.worker_play();
        sim.io.run_for_ns(tick_ns);
        sim.draw_give();
        try sim.kills_take();
    }

    /// Set the server's random source so that its next `int(u128)` is
    /// the one production drew, and the clock to that operation's time.
    ///
    /// The source's next two outputs can be chosen (`prng_state`), not
    /// its next four: of two draws made one after the other, with no
    /// turn of the loop between them, the second is the server's own.
    /// One place makes two: a new visitor, and the reference of the
    /// request that made it (`sim_production.reference_map`).
    fn draw_give(sim: *Simulated) void {
        if (sim.prng_set) |set| {
            if (std.meta.eql(set, sim.sm.prng.s)) return;
            sim.prng_set = null;
            sim.draws_given += 1;
        }
        if (sim.draws_given == sim.script.draws.len) return;
        const draw = &sim.script.draws[sim.draws_given];
        var value = draw.value;
        sim.clock.now_ms = draw.time_ms;
        switch (sim.plant) {
            .clock => sim.clock.now_ms += @intFromBool(sim.step_last),
            .reference => value ^= @intFromBool(sim.step_last),
            else => {},
        }
        sim.sm.prng.s = prng_state(value);
        sim.prng_set = sim.sm.prng.s;
    }

    fn crons(sim: *Simulated) []cron.Schedule.Entry {
        return sim.server.cron_schedule.entries[0..sim.server.cron_schedule.count];
    }

    /// A cron is due when production ran it, and only then.
    fn crons_hold(sim: *Simulated) void {
        const draws = sim.script.draws[sim.draws_given..];
        const due = draws.len > 0 and draws[0].cron;
        for (sim.crons()) |*entry| {
            if (entry.state == .running) continue;
            entry.late_ticks = 0;
            entry.state = if (due) .due else .waiting;
            entry.wait_ticks = if (due) 0 else entry.interval_ticks;
        }
    }

    /// The request process: each CALL the server published to it, given
    /// to the handlers, and their answer written in its slot.
    fn calls_answer(sim: *Simulated) !void {
        const region = sim.server.shm_bus.region orelse return;
        for (&region.slots, &sim.call_holders) |*slot, *holder| {
            const taken = shm_process.call_take(slot, holder, sim.requests.id, &sim.call_buf);
            const call = switch (taken) {
                .call => |call| call,
                .none, .other, .finished => continue,
            };
            var deadline = try replay.Deadline.start(call_timeout_ms);
            const sent = try sim.handlers.call_send(call.frame, &deadline);
            if (sent == .late) return error.HandlersStuck;
            const answer = switch (try sim.handlers.frame_receive(&deadline)) {
                .frame => |frame| frame,
                .ended, .late => return error.HandlersNeverAnswered,
            };
            stdx.copy_disjoint(.exact, u8, slot.response[0..answer.len], answer);
            if (sim.plant == .answer) {
                const from = sim.plant.answer.from;
                assert(from.len == sim.plant.answer.to.len);
                if (std.mem.indexOf(u8, slot.response[0..answer.len], from)) |at| {
                    const target = slot.response[at..][0..from.len];
                    stdx.copy_disjoint(.exact, u8, target, sim.plant.answer.to);
                    sim.plant = .none;
                }
            }
            const process = sim.requests.id;
            shm_process.call_answer(slot, call.assignment, process, @intCast(answer.len));
        }
    }

    /// The worker process: it takes a run, and the run ends as
    /// production's did.
    fn worker_play(sim: *Simulated) !void {
        const dispatch = &sim.server.worker_dispatch;
        for (&dispatch.entries, &sim.worker_holders, 0..) |*entry, *holder, index| {
            if (entry.state != .in_flight or entry.owner != sim.worker.id) continue;
            if (!sim.io.clients[client_worker].connected) continue;
            const slot = &dispatch.region.?.slots[index];
            const taken = shm_process.call_take(slot, holder, sim.worker.id, &sim.call_buf);
            const call = switch (taken) {
                .call => |call| call,
                .none, .other, .finished => continue,
            };
            if (sim.outcomes_given == sim.script.outcomes.len) return error.RunNotInProduction;
            const outcome = &sim.script.outcomes[sim.outcomes_given];
            sim.outcomes_given += 1;
            const planted = sim.plant == .outcome;
            if (planted) sim.plant = .none;
            const result: protocol.WorkerResult = if (planted)
                .none
            else switch (outcome.end) {
                .none => .none,
                .named => |named| .{ .named = .{
                    .operation = named.operation,
                    .id = named.id,
                    .data = outcome.data,
                } },
                .failed => |failed| switch (failed.ended) {
                    .threw => .{ .failed = .{ .class = .threw, .text = outcome.failed.?.text() } },
                    .no_answer => {
                        // It was killed. Its connection closes, which
                        // the server reads in this tick's IO.
                        sim.sm.now_ms = outcome.failed.?.time_ms;
                        sim.io.disconnect_client(client_worker);
                        continue;
                    },
                    .operation_failed => return error.OutcomeNotPlayed,
                },
            };
            var payload: [protocol.worker_result_payload_max]u8 = undefined;
            const len = protocol.build_worker_result(&payload, result);
            const tag = @intFromEnum(protocol.CallTag.result);
            const process = sim.worker.id;
            const bytes = payload[0..len];
            shm_process.worker_finish(slot, call.assignment, process, tag, call.request_id, bytes);
        }
    }

    /// The supervisor: a process the server gives up on is killed and
    /// reaped, and another started in its place.
    fn kills_take(sim: *Simulated) error{RequestProcessLost}!void {
        while (sim.server.sidecar_kill_take()) |id| {
            if (id != sim.worker.id) return error.RequestProcessLost;
            Server.Processes.supervised_reaped(&sim.server, place_worker);
            const client = &sim.io.clients[client_worker];
            if (client.connected) sim.io.disconnect_client(client_worker);
            sim.process_start(&sim.worker, .worker);
        }
    }
};

/// A state of xoshiro256++ whose next two outputs are the low and then
/// the high half of `value`: what `PRNG.int(u128)` draws. `next`, with
/// its rotations undone.
fn prng_state(value: u128) [4]u64 {
    const first: u64 = @truncate(value);
    const second: u64 = @truncate(value >> 64);
    // s[0] after the first output: free. So is s[2] before it.
    const after: u64 = 0x9e37_79b9_7f4a_7c15;
    const rotr = std.math.rotr;
    const mixed = rotr(u64, rotr(u64, second -% after, 23) -% after, 45);
    const s0 = after ^ mixed;
    const s3 = rotr(u64, first -% s0, 23) -% s0;
    const state = [4]u64{ s0, s3 ^ mixed, after, s3 };
    // Pair: the source itself draws it.
    var prng = stdx.PRNG{ .s = state };
    assert(prng.int(u128) == value);
    return state;
}
