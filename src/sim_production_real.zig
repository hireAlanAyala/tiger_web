//! The production side of `sim_production.zig`: the example's server,
//! built with the CLI and started as a deployment starts it, given the
//! sequence over TCP by one client, a request at a time, and what it
//! did read from its files: its log, its failure record with every CALL
//! and its database.

const std = @import("std");
const assert = std.debug.assert;

const App = @import("app.zig");
const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const c = @import("framework/sqlite.zig").c;
const paths = @import("framework/testing/paths.zig");
const shm_layout = @import("framework/shm_layout.zig");
const test_options = @import("test_options");
const sim_production = @import("sim_production.zig");
const Shell = @import("shell.zig");
const Input = sim_production.Input;
const Line = sim_production.Line;
const Response = sim_production.Response;
const Run = sim_production.Run;
const Step = sim_production.Step;

const poll_ms = 2;
/// Two minutes: a start of node on a machine that builds beside this.
const polls_max = 60_000;
/// How long a server runs before it is started again between two
/// steps, however slow the machine: half its shortest cron's interval,
/// which it waits after the run it makes at its start. A cron's run is
/// then never beside a request, where its place would be the clock's.
const server_life_ms: u64 = life: {
    var life: u64 = std.math.maxInt(u32);
    for (App.cron_intervals_ticks) |ticks| life = @min(life, ticks * constants.tick_ms / 2);
    break :life life;
};
const file_size_max = 64 * 1024 * 1024;

/// Where the workers' shared memory (`WorkerDispatchType.Region`) keeps
/// each slot's assignment.
const WorkerRegion = struct {
    const slots_max = constants.in_flight_workers_max;
    const SlotPair = shm_layout.HandoffSlotType(constants.frame_max);

    fn assignment_offset(index: usize) u64 {
        assert(index < slots_max);
        return shm_layout.handoff_block_size + index * @sizeOf(SlotPair) +
            @offsetOf(SlotPair, "header") + @offsetOf(shm_layout.HandoffSlotHeader, "assignment");
    }
};

pub const Production = struct {
    shell: *Shell,
    arena: std.mem.Allocator,
    /// The database; its log and failure record are beside it.
    db: [:0]const u8,
    child: ?std.process.Child = null,
    /// Since the server was started.
    life: std.time.Timer,
    port: u16 = 0,
    connection: ?std.net.Stream = null,
    /// The cookie each `who` was given last.
    jars: std.StringHashMapUnmanaged([]const u8) = .{},
    record_next: u64 = 0,
    log_read: usize = 0,

    /// Build the example in its place, as `npm run build` does. What it
    /// writes there is what is committed (the gates' "example"), but
    /// for the server.
    pub fn build(shell: *Shell) !void {
        const cache = "./.zig-cache/tmp/tigerweb-cache";
        try std.fs.cwd().makePath(cache);
        const arena = shell.arena.allocator();
        var environment = try std.process.getEnvMap(arena);
        try environment.put("TIGERWEB_ZIG", test_options.zig_exe);
        try environment.put("TIGERWEB_CACHE", try std.fs.cwd().realpathAlloc(arena, cache));
        const built = try std.process.Child.run(.{
            .allocator = arena,
            .argv = &.{ test_options.cli_exe, "build", "handlers/" },
            .cwd = sim_production.project_path,
            .env_map = &environment,
            .max_output_bytes = file_size_max,
        });
        if (built.term == .Exited and built.term.Exited == 0) return;
        std.debug.print("{s}\n{s}\n", .{ built.stdout, built.stderr });
        return error.ExampleBuildFailed;
    }

    /// Send every line, and return what the server did with each.
    pub fn run(shell: *Shell, db: [:0]const u8, lines: []const Line) !Run {
        const arena = shell.arena.allocator();
        var production = Production{
            .shell = shell,
            .arena = arena,
            .db = db,
            .life = try std.time.Timer.start(),
        };
        defer production.stop();

        var steps = std.ArrayList(Step).init(arena);
        try steps.append(try production.step(.{ .start = .{ .sql = "" } }, false));
        for (lines, 0..) |*line, index| {
            if (production.life.read() >= server_life_ms * std.time.ns_per_ms) {
                try steps.append(try production.step(.{ .start = .{ .sql = "" } }, false));
            }
            const input: Input = if (line.restart) |sql|
                .{ .start = .{ .sql = sql } }
            else
                .{ .request = try production.request_text(line) };
            var done = try production.step(input, line.kill_worker);
            done.line = index;
            if (line.who) |who| {
                if (sim_production.cookie_value(done.response.bytes, "Set-Cookie")) |cookie| {
                    try production.jars.put(arena, who, cookie);
                }
            }
            try steps.append(done);
        }
        production.stop();
        const log = try std.fs.cwd().openFile(try production.path(".wal"), .{});
        defer log.close();

        const opened = try sim_production.database_open(db);
        defer _ = c.sqlite3_close(opened);

        const recorded = "SELECT recorded_at_ms FROM tiger_web_migrations";
        const migrated = try sim_production.rows_read(arena, opened, recorded);
        return .{
            .steps = steps.items,
            .database = try sim_production.database_dump(arena, db),
            .lineage = App.Wal.root_read(log.handle).?,
            .migrated_ms = try std.fmt.parseInt(i64, migrated[0][0], 10),
        };
    }

    fn step(production: *Production, input: Input, kill_worker: bool) !Step {
        const arena = production.arena;
        var response: Response = .{};
        switch (input) {
            .start => |start_input| {
                production.stop();
                try sim_production.database_change(arena, production.db, start_input.sql);
                try production.start();
                // Its cron, due at a start, runs once a sidecar is ready.
                try production.records_wait();
            },
            .request => |bytes| {
                if (kill_worker) {
                    const pid = try production.worker_pid();
                    try std.posix.kill(pid, std.posix.SIG.STOP);
                    try production.worker_stopped_wait(pid);
                    const runs = try production.worker_runs();
                    response = try production.exchange(bytes);
                    try production.worker_run_wait(runs);
                    try std.posix.kill(pid, std.posix.SIG.KILL);
                } else response = try production.exchange(bytes);
            },
        }
        try production.settle();
        const log_path = try production.path(".wal");
        const log = try std.fs.cwd().readFileAlloc(arena, log_path, file_size_max);
        defer production.log_read = log.len;

        return .{
            .input = input,
            .response = response,
            .records = try sim_production.records_read(
                arena,
                try production.path(".failures"),
                &production.record_next,
            ),
            .log = log[production.log_read..],
        };
    }

    fn path(production: *const Production, suffix: []const u8) ![]const u8 {
        return std.fmt.allocPrint(production.arena, "{s}{s}", .{ production.db, suffix });
    }

    /// The bytes of the line's request.
    fn request_text(production: *Production, line: *const Line) ![]const u8 {
        const arena = production.arena;
        var text = std.ArrayList(u8).init(arena);
        const out = text.writer();
        try out.print("{s} {s} HTTP/1.1\r\nHost: localhost\r\n", .{ line.method, line.path });
        const cookie = line.cookie orelse
            if (line.who) |who| production.jars.get(who) else null;
        if (cookie) |value| {
            try out.print("Cookie: {s}={s}\r\n", .{
                auth.cookie_name,
                value,
            });
        }
        var digest: [32]u8 = undefined;
        _ = std.fmt.bufPrint(&digest, "{x:0>32}", .{App.engine_build}) catch unreachable;
        try out.writeAll(try std.mem.replaceOwned(u8, arena, line.headers, "$build", &digest));
        const given = line.body orelse {
            try out.writeAll("\r\n");
            return text.items;
        };
        var body = switch (given) {
            .string => |string| string,
            else => try std.json.stringifyAlloc(arena, given, .{}),
        };
        body = try std.mem.replaceOwned(u8, arena, body, "$fill", sim_production.fill);
        if (std.mem.indexOf(u8, body, "$code") != null) {
            body = try std.mem.replaceOwned(u8, arena, body, "$code", try production.login_code());
        }
        try out.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        return text.items;
    }

    fn login_code(production: *Production) ![]const u8 {
        const db = try sim_production.database_open(production.db);
        defer _ = c.sqlite3_close(db);

        const sql = "SELECT code FROM login_codes ORDER BY expires_at DESC LIMIT 1";
        const rows = try sim_production.rows_read(production.arena, db, sql);
        if (rows.len == 0) return error.NoLoginCode;
        return rows[0][0];
    }

    fn start(production: *Production) !void {
        assert(production.child == null);
        production.life.reset();
        const arena = production.arena;
        const port_path = try production.path(".port");
        std.fs.cwd().deleteFile(port_path) catch {};
        var environment = try std.process.getEnvMap(arena);
        try environment.put("SECRET_KEY", sim_production.secret_key);
        var socket_buf: [paths.path_max]u8 = undefined;
        var child = std.process.Child.init(&.{
            "sh",
            "-c",
            "exec \"$0\" start --port=0 --db=\"$1\" --sidecar=\"$2\" --workers=1 " ++
                std.fmt.comptimePrint("--failures={d} ", .{sim_production.record_slots}) ++
                "--failures-calls -- sh -c 'exec node --import tsx " ++
                "node_modules/tigerweb-node/src/bin/tigerweb-sidecar.ts \"$SHM\" \"$SOCK\"' " ++
                ">\"$1.port\" 2>>\"$1.server.log\"",
            test_options.cli_exe,
            production.db,
            try arena.dupe(u8, paths.temporary(&socket_buf, "sim_production", ".sock")),
        }, arena);
        child.cwd = sim_production.project_path;
        child.env_map = &environment;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Inherit;
        try child.spawn();
        production.child = child;
        for (0..polls_max) |_| {
            const text = std.fs.cwd().readFileAlloc(arena, port_path, 16) catch "";
            if (std.mem.indexOfScalar(u8, text, '\n')) |end| {
                production.port = try std.fmt.parseInt(u16, text[0..end], 10);
                return;
            }
            std.time.sleep(poll_ms * std.time.ns_per_ms);
        }
        return error.ServerNeverListened;
    }

    /// Stop the server, and what it started with it: a SIGTERM takes
    /// its processes too. Nothing of it is left on the machine.
    fn stop(production: *Production) void {
        const child = if (production.child) |*child| child else return;
        if (production.connection) |connection| connection.close();
        production.connection = null;
        std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
        _ = child.wait() catch {};
        production.child = null;
        var path_buf: [paths.path_max]u8 = undefined;
        for ([_]paths.SharedMemory{ .requests, .workers }) |region| {
            const name = paths.shared_memory(&path_buf, production.port, region);
            std.fs.deleteFileAbsolute(name) catch {};
        }
        const socket = paths.temporary(&path_buf, "sim_production", ".sock");
        std.fs.deleteFileAbsolute(socket) catch {};
    }

    /// Send one request, and read its response whole: on the connection
    /// of the last, or on a new one when the server closed that.
    fn exchange(production: *Production, request: []const u8) !Response {
        if (production.connection == null) {
            const address = try std.net.Address.parseIp4("127.0.0.1", production.port);
            production.connection = try std.net.tcpConnectToAddress(address);
        }
        const connection = production.connection.?;
        try connection.writeAll(request);
        var bytes = std.ArrayList(u8).init(production.arena);
        var buffer: [64 * 1024]u8 = undefined;
        while (true) {
            // One that closes with bytes of the request unread resets
            // the connection: closed, all the same.
            const count = connection.read(&buffer) catch |err| switch (err) {
                error.ConnectionResetByPeer => 0,
                else => return err,
            };
            try bytes.appendSlice(buffer[0..count]);
            const closed = count == 0;
            const length = sim_production.response_length(bytes.items, closed) orelse continue;
            assert(length == bytes.items.len);
            if (closed) {
                connection.close();
                production.connection = null;
            }
            return .{ .bytes = bytes.items, .closed = closed };
        }
    }

    /// Wait until the server is at rest: no dispatch is left without
    /// its end in the log, and a tick has passed since (`tick_wait`).
    fn settle(production: *Production) !void {
        const log_path = try production.arena.dupeZ(u8, try production.path(".wal"));
        const pending = try production.arena.create(App.Wal.PendingIndex);
        for (0..polls_max) |_| {
            pending.* = .{};
            _ = try App.Wal.inspect(log_path, pending);
            if (pending.len == 0) break;
            std.time.sleep(poll_ms * std.time.ns_per_ms);
        } else return error.WorkersNeverSettled;
        try production.tick_wait();
    }

    /// Wait until the server has finished what it was doing, and one
    /// whole tick more: a tick accepts a connection, and only a later
    /// turn of its one thread reads what came on it. So the records of
    /// the operation whose log entry was just read are written, and
    /// those of the next step are counted from zero
    /// (`failure_records_per_tick_max`). What is sent is no HTTP: the
    /// server closes the connection, and takes no slot, draws nothing
    /// and records nothing.
    fn tick_wait(production: *Production) !void {
        const address = try std.net.Address.parseIp4("127.0.0.1", production.port);
        const connection = try std.net.tcpConnectToAddress(address);
        defer connection.close();

        try connection.writeAll("not HTTP\r\n\r\n");
        var buffer: [1024]u8 = undefined;
        while (true) {
            const count = connection.read(&buffer) catch |err| switch (err) {
                error.ConnectionResetByPeer => return,
                else => return err,
            };
            if (count == 0) return;
        }
    }

    fn records_wait(production: *Production) !void {
        const failures_path = try production.path(".failures");
        for (0..polls_max) |_| {
            var next = production.record_next;
            _ = try sim_production.records_read(production.arena, failures_path, &next);
            if (next > production.record_next) return;
            std.time.sleep(poll_ms * std.time.ns_per_ms);
        }
        return error.CronNeverRan;
    }

    /// Wait until every thread of the process has stopped: a signal is
    /// sent before it is acted on.
    fn worker_stopped_wait(production: *Production, pid: std.posix.pid_t) !void {
        const stat_path = try std.fmt.allocPrint(production.arena, "/proc/{d}/stat", .{pid});
        for (0..polls_max) |_| {
            const stat = try std.fs.cwd().readFileAlloc(production.arena, stat_path, 4096);
            const name_end = std.mem.lastIndexOfScalar(u8, stat, ')').?;
            if (stat[name_end + 2] == 'T') return;
            std.time.sleep(poll_ms * std.time.ns_per_ms);
        }
        return error.WorkerNeverStopped;
    }

    /// The assignment of each slot of the workers' shared memory: a run
    /// given to a process changes one (`shm_layout.zig`, rule H).
    fn worker_runs(production: *Production) ![WorkerRegion.slots_max]u64 {
        var path_buf: [paths.path_max]u8 = undefined;
        const name = paths.shared_memory(&path_buf, production.port, .workers);
        const region = try std.fs.openFileAbsolute(name, .{});
        defer region.close();

        var runs: [WorkerRegion.slots_max]u64 = undefined;
        for (&runs, 0..) |*run_assignment, index| {
            const at = WorkerRegion.assignment_offset(index);
            const count = try region.preadAll(std.mem.asBytes(run_assignment), at);
            assert(count == @sizeOf(u64));
        }
        return runs;
    }

    /// Wait until the server has given a process a run since `before`.
    fn worker_run_wait(production: *Production, before: [WorkerRegion.slots_max]u64) !void {
        for (0..polls_max) |_| {
            if (!std.meta.eql(before, try production.worker_runs())) return;
            std.time.sleep(poll_ms * std.time.ns_per_ms);
        }
        return error.WorkerNeverGivenARun;
    }

    /// The server's one worker process, by the role it was started with.
    fn worker_pid(production: *Production) !std.posix.pid_t {
        const arena = production.arena;
        const server = production.child.?.id;
        const children_path = "/proc/{d}/task/{d}/children";
        const children = try std.fmt.allocPrint(arena, children_path, .{ server, server });
        const text = try std.fs.cwd().readFileAlloc(arena, children, 4096);
        var pids = std.mem.tokenizeAny(u8, text, " \n");
        while (pids.next()) |pid| {
            const environ_path = try std.fmt.allocPrint(arena, "/proc/{s}/environ", .{pid});
            const environ = try std.fs.cwd().readFileAlloc(arena, environ_path, file_size_max);
            if (std.mem.indexOf(u8, environ, "\x00TIGERWEB_ROLE=worker\x00") == null and
                !std.mem.startsWith(u8, environ, "TIGERWEB_ROLE=worker\x00")) continue;
            return std.fmt.parseInt(std.posix.pid_t, pid, 10);
        }
        return error.NoWorkerProcess;
    }
};
