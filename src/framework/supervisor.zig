//! Sidecar process supervisor — spawn, monitor, restart.
//!
//! Owns N sidecar child processes, each of a role (`protocol.ProcessRole`):
//! the processes that answer requests, then the worker processes, each
//! of which runs one worker's run at a time and no request handler
//! (`docs/internal/lifecycles.md`). Both run the same command; the role
//! reaches it as `TIGERWEB_ROLE` in its environment. The server owns the
//! connections.
//! Neither knows the other exists. main.zig (composition root) wires
//! them by reading public state from both:
//!
//!   server.sidecar_any_ready() becomes true → supervisor.notify_connected()
//!   server.sidecar_kill_take() gives a pid  → kill_sidecar(supervisor, pid)
//!
//! A sidecar exits by itself when its control connection closes. One
//! the server gave up on (no answer in time, an answer that breaks the
//! protocol) may be stuck where it never sees the close: the server
//! names its pid, and `kill_sidecar` kills the process group it runs
//! in. Either way the exit is reaped here and another of its role is
//! started. That is how the server stops a worker's run that is past its
//! deadline and its grace: the run's process is killed, and nothing else.
//! It is also how it replaces a worker process whose run did not end
//! cleanly (`Server.Processes.worker_process_replace`): killed, and started fresh.
//!
//! TB pattern (Vortex LoggedProcess): std.process.Child for spawn,
//! waitpid(WNOHANG) for non-blocking reap, no signal handlers.
//!
//! Testing: the state machine (step) is unit tested below.
//! The syscall wrappers (spawn, waitpid, kill) are trivial one-liners.
//! See docs/plans/message-bus.md "Phase 4.5" for the full rationale.

const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix;

const protocol = @import("protocol.zig");
const ProcessRole = protocol.ProcessRole;

const log = std.log.scoped(.supervisor);

pub const Supervisor = struct {
    /// The processes that answer requests first, then the worker
    /// processes (`init`).
    processes: []Process,
    argv: []const []const u8,
    /// The environments the sidecars are started with, one per role:
    /// the server's own, plus what tells a sidecar which server it
    /// belongs to (`SHM`, the name of the shared memory, and `SOCK`, the
    /// path of the socket) and which role it has (`TIGERWEB_ROLE`, `env_role_put`;
    /// all set by main.zig). The command is run as given, with no shell
    /// in between, so the environment is how the values reach it.
    env_requests: *const std.process.EnvMap,
    env_workers: *const std.process.EnvMap,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        argv: []const []const u8,
        env_requests: *const std.process.EnvMap,
        env_workers: *const std.process.EnvMap,
        requests: u8,
        workers: u8,
    ) !Supervisor {
        assert(requests >= 1);
        assert(workers <= protocol.worker_processes_max);
        assert(argv.len > 0);
        assert(env_requests != env_workers);
        const processes = try allocator.alloc(Process, @as(usize, requests) + workers);
        for (processes, 0..) |*p, index| {
            p.* = Process.init(if (index < requests) .requests else .worker);
        }
        return .{
            .processes = processes,
            .argv = argv,
            .env_requests = env_requests,
            .env_workers = env_workers,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Supervisor) void {
        self.allocator.free(self.processes);
    }

    /// Spawn all processes.
    pub fn spawn_all(self: *Supervisor) !void {
        for (self.processes) |*p| try p.spawn(self.argv, self.env_of(p), self.allocator);
    }

    /// One tick — reap and restart, for all processes. A process is
    /// killed between ticks, by `kill_sidecar`, and reaped here; the
    /// one started in its place has its role.
    pub fn tick(self: *Supervisor, tick_count: u64) void {
        for (self.processes) |*p| p.tick(tick_count, self.argv, self.env_of(p), self.allocator);
    }

    /// The environment of a process's role. Pure: testable without
    /// processes.
    pub fn env_of(self: *const Supervisor, process: *const Process) *const std.process.EnvMap {
        assert(self.env_requests != self.env_workers);
        return switch (process.role) {
            .requests => self.env_requests,
            .worker => self.env_workers,
        };
    }

    /// Reset backoff for all processes. Called by main.zig when
    /// a sidecar completes the READY handshake.
    pub fn notify_connected(self: *Supervisor) void {
        for (self.processes) |*p| p.notify_connected();
    }

    /// Graceful shutdown of all processes.
    pub fn shutdown(self: *Supervisor) void {
        for (self.processes) |*p| p.shutdown();
    }

    /// The process that started process group `group`, the group a
    /// sidecar runs in: what is killed to stop that sidecar and all it
    /// started. Null when no process of this supervisor's started it.
    /// Pure: no syscall, testable without processes.
    pub fn process_of_group(self: *Supervisor, group: posix.pid_t) ?*Process {
        assert(group > 0);
        for (self.processes) |*p| {
            if (p.group != group) continue;
            // Never spawned: its group is 0.
            assert(p.state != .idle);
            // Shut down, not to be started again.
            if (p.state == .stopped) continue;
            return p;
        }
        return null;
    }
};

/// Kill the sidecar process `pid`, which the server gave up on or
/// replaces (`Server.sidecar_kill_take`). With a supervisor that started it:
/// its whole process group, which the supervisor then reaps and
/// starts again. Otherwise (no supervisor, as under `tiger-web dev`,
/// or a sidecar this one did not start): `pid` itself, and whoever
/// started it notices the exit.
///
/// SIGKILL, not SIGTERM: a process stuck in a loop handles no signal,
/// and a sidecar holds no state of its own to save.
///
/// The pid was read from the kernel when the sidecar connected
/// (`IO.peer_pid`). The server asks for the kill as it gives up on the
/// connection, while it is still open from its side, or, for a worker
/// process, as it reads the connection's close, whatever closed it
/// (`Server.Processes.sidecar_worker_closed`); main.zig calls this in the same
/// turn of its loop, before the supervisor's tick reaps. A pid is
/// reused only once its process has exited and been reaped. So the
/// limit: a sidecar whose connecting process exited, and was reaped by
/// a parent of its own (`npx` starts `node`) before the server read the
/// close, could have its pid reused in between, and the kill would
/// reach whatever took it. Through the supervisor that is narrowed to a
/// process in a group the supervisor started.
pub fn kill_sidecar(supervisor: ?*Supervisor, pid: posix.pid_t) void {
    assert(pid > 0);
    if (supervisor) |sup| {
        const group = getpgid(pid);
        if (group < 0) switch (posix.errno(group)) {
            .SRCH => return log.debug("sidecar pid={d}: already gone", .{pid}),
            else => |errno| log.warn("sidecar pid={d}: its process group cannot be read " ++
                "({s}): only it is killed", .{ pid, @tagName(errno) }),
        };
        if (group > 0) {
            if (sup.process_of_group(group)) |process| {
                process.kill_group();
                return;
            }
        }
        // Not a process this supervisor started (`--sidecar` without
        // `--`): its own pid, as with no supervisor.
    }
    posix.kill(pid, posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound => return log.debug("sidecar pid={d}: already gone", .{pid}),
        else => return log.warn("sidecar pid={d}: kill failed: {}", .{ pid, err }),
    };
    log.warn("sidecar pid={d}: killed (SIGKILL), as the server asked", .{pid});
}

/// Put the role a sidecar is started in into its environment: `TIGERWEB_ROLE`,
/// the role's name, `requests` or `worker`, which the SDK's sidecar
/// reads (`packages/ts/src/bin/tigerweb-sidecar.ts`). The name, and not
/// the number READY carries, because the environment is text a shell
/// and a person read too (`tiger-web dev` writes the same line).
pub fn env_role_put(env: *std.process.EnvMap, role: ProcessRole) !void {
    try env.put(env_role_name, @tagName(role));
    assert(std.mem.eql(u8, env.get(env_role_name).?, @tagName(role)));
}

/// The name of the environment variable that carries a sidecar's role.
pub const env_role_name = "TIGERWEB_ROLE";

/// getpgid(2), which the standard library does not declare.
extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;

/// Per-process state. One sidecar child process.
pub const Process = struct {
    child: ?std.process.Child,
    state: State,
    /// What the process is started for, every time: a process that
    /// exits is started again in the same role, so the counts of each
    /// stay as `Supervisor.init` set them.
    role: ProcessRole,
    /// The process group of the last child started: its pid
    /// (`pgid = 0` at spawn). 0 before the first. Kept after the child
    /// exits: what it started may still run in the group.
    group: posix.pid_t,

    // Restart backoff.
    restart_at: u64,
    restart_count: u32,

    pub const State = enum {
        idle,
        running,
        exited,
        stopped,
    };

    const max_backoff_ticks: u64 = 100;

    pub fn init(role: ProcessRole) Process {
        return .{
            .child = null,
            .state = .idle,
            .role = role,
            .group = 0,
            .restart_at = 0,
            .restart_count = 0,
        };
    }

    pub fn spawn(
        self: *Process,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !void {
        assert(self.state == .idle or self.state == .exited);

        var child = std.process.Child.init(argv, allocator);
        child.env_map = env;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Inherit;
        child.stderr_behavior = .Inherit;
        // New process group — kill(-pgid) kills the entire tree
        // (npx → node → tsx → handler). Prevents orphaned processes.
        child.pgid = 0; // 0 = child's PID becomes the group ID

        try child.spawn();

        log.info("spawned sidecar pid={d} role={s}", .{ child.id, @tagName(self.role) });
        assert(child.id > 0);
        self.group = child.id;
        self.child = child;
        self.state = .running;
    }

    /// One tick. Bridges IO with the pure state machine (step).
    pub fn tick(
        self: *Process,
        tick_count: u64,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) void {
        const child_exited = if (self.state == .running) self.wait_nonblocking() else false;
        const action = self.step(tick_count, child_exited);
        switch (action) {
            .none => {},
            .do_spawn => self.spawn(argv, env, allocator) catch |err| {
                log.warn("sidecar spawn failed: {}, retrying", .{err});
                self.restart_count += 1;
                self.restart_at = tick_count + self.backoff_ticks();
            },
        }
    }

    /// Pure state machine — no IO. Testable without real processes.
    /// Phase 1 (reap): child exited → schedule restart with backoff.
    /// Phase 2 (restart): backoff expired → spawn.
    /// No kill phase here: a sidecar exits on its own when its control
    /// connection closes (`packages/ts/src/sidecar.ts`), and one the
    /// server gave up on is killed by `kill_sidecar`, outside `step`.
    /// Either way its exit is reaped like any other (both held end to
    /// end by `zig build test-project`).
    pub const Action = enum { none, do_spawn };

    pub fn step(self: *Process, tick_count: u64, child_exited: bool) Action {
        switch (self.state) {
            .running => {
                if (child_exited) {
                    log.info("sidecar exited (role={s}), will restart after backoff", .{
                        @tagName(self.role),
                    });
                    self.state = .exited;
                    self.restart_at = tick_count + self.backoff_ticks();
                    return .none;
                }
            },
            .exited => {
                if (tick_count >= self.restart_at) {
                    return .do_spawn;
                }
            },
            .idle, .stopped => {},
        }
        return .none;
    }

    pub fn notify_connected(self: *Process) void {
        self.restart_count = 0;
    }

    /// Kill the process group this process started (SIGKILL; why, at
    /// `kill_sidecar`). Its exit is reaped by `tick` and the process is
    /// started again after its backoff, as for any exit.
    pub fn kill_group(self: *Process) void {
        assert(self.group > 0);
        assert(self.state == .running or self.state == .exited);
        posix.kill(-self.group, posix.SIG.KILL) catch |err| switch (err) {
            error.ProcessNotFound => {
                return log.debug("sidecar group={d}: already gone", .{self.group});
            },
            else => return log.warn("sidecar group={d}: kill failed: {}", .{ self.group, err }),
        };
        log.warn("sidecar group={d}: killed (SIGKILL), as the server asked", .{self.group});
    }

    pub fn shutdown(self: *Process) void {
        if (self.state != .running) {
            self.state = .stopped;
            return;
        }
        if (self.child) |*child| {
            log.info("shutting down sidecar pid={d}", .{child.id});
            // Kill the entire process group — not just the direct child.
            // npx spawns node → tsx → handler. Killing only the direct
            // child (npx) leaves grandchildren orphaned.
            // Negate PID to kill process group (POSIX: kill(-pgid, sig))
            const pgid: posix.pid_t = -child.id;
            _ = posix.kill(pgid, posix.SIG.TERM) catch {};
            _ = child.wait() catch {};
        }
        self.child = null;
        self.state = .stopped;
    }

    // --- Private ---

    fn backoff_ticks(self: *const Process) u64 {
        const shift: u6 = @intCast(@min(self.restart_count, 7));
        return @min(@as(u64, 1) << shift, max_backoff_ticks);
    }

    fn wait_nonblocking(self: *Process) bool {
        assert(self.state == .running);
        const child = &(self.child.?);
        const result = posix.waitpid(child.id, posix.W.NOHANG);
        if (result.pid == 0) return false;
        self.child = null;
        return true;
    }

    /// Create a Process in .running state without spawning a real
    /// process. For state machine tests only.
    fn init_running() Process {
        var p = init(.requests);
        p.state = .running;
        return p;
    }
};

// =====================================================================
// Tests — exercise the pure state machine (step) without real processes.
// =====================================================================

test "backoff: exponential growth capped at max" {
    var p = Process.init_running();
    const expected = [_]u64{ 1, 2, 4, 8, 16, 32, 64, 100, 100 };
    for (expected) |exp| {
        try std.testing.expectEqual(exp, p.backoff_ticks());
        p.restart_count += 1;
    }
}

test "notify_connected resets backoff" {
    var p = Process.init_running();
    p.restart_count = 5;
    p.notify_connected();
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);
    try std.testing.expectEqual(@as(u64, 1), p.backoff_ticks());
}

test "step: child exited → state .exited, schedule restart" {
    var p = Process.init_running();
    const action = p.step(1000, true);
    try std.testing.expectEqual(Process.Action.none, action);
    try std.testing.expectEqual(Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 1000 + 1), p.restart_at);
}

test "step: child still running, no deadline → none" {
    var p = Process.init_running();
    const action = p.step(1000, false);
    try std.testing.expectEqual(Process.Action.none, action);
    try std.testing.expectEqual(Process.State.running, p.state);
}

test "step: exited, backoff expired → do_spawn" {
    var p = Process.init_running();
    p.state = .exited;
    p.restart_at = 500;
    const action = p.step(500, false);
    try std.testing.expectEqual(Process.Action.do_spawn, action);
}

test "step: exited, backoff not expired → none" {
    var p = Process.init_running();
    p.state = .exited;
    p.restart_at = 500;
    const action = p.step(499, false);
    try std.testing.expectEqual(Process.Action.none, action);
}

test "step: idle and stopped are no-ops" {
    var p = Process.init(.requests);
    try std.testing.expectEqual(Process.Action.none, p.step(0, false));
    p.state = .stopped;
    try std.testing.expectEqual(Process.Action.none, p.step(0, false));
}

test "full cycle: running → exited → backoff → spawn" {
    var p = Process.init_running();

    const a1 = p.step(100, true);
    try std.testing.expectEqual(Process.Action.none, a1);
    try std.testing.expectEqual(Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 101), p.restart_at);

    const a2 = p.step(100, false);
    try std.testing.expectEqual(Process.Action.none, a2);

    const a3 = p.step(101, false);
    try std.testing.expectEqual(Process.Action.do_spawn, a3);
}

test "backoff increases across consecutive crashes" {
    var p = Process.init_running();

    _ = p.step(0, true);
    try std.testing.expectEqual(@as(u64, 1), p.restart_at);

    p.state = .running;
    p.restart_count += 1;

    _ = p.step(10, true);
    try std.testing.expectEqual(@as(u64, 12), p.restart_at);

    p.state = .running;
    p.restart_count += 1;

    _ = p.step(20, true);
    try std.testing.expectEqual(@as(u64, 24), p.restart_at);
}

test "process_of_group: the process that started the group, and only it" {
    var processes = [_]Process{
        Process.init_running(),
        Process.init(.worker),
        Process.init(.worker),
        Process.init(.worker),
    };
    processes[0].group = 4100;
    processes[1].state = .running;
    processes[1].group = 4200;
    // Exited: what it started may still run in its group.
    processes[2].state = .exited;
    processes[2].group = 4300;
    var supervisor: Supervisor = .{
        .processes = &processes,
        .argv = &.{"sidecar"},
        .env_requests = undefined,
        .env_workers = undefined,
        .allocator = std.testing.allocator,
    };
    try std.testing.expectEqual(&processes[0], supervisor.process_of_group(4100).?);
    // A worker's group is its own process's: the kill of a run past its
    // deadline takes that one group, not a process that answers
    // requests, and not another worker's.
    try std.testing.expectEqual(&processes[1], supervisor.process_of_group(4200).?);
    try std.testing.expectEqual(&processes[2], supervisor.process_of_group(4300).?);
    // A group no process of this supervisor started: a sidecar it did
    // not start, or a process inside another group.
    try std.testing.expectEqual(@as(?*Process, null), supervisor.process_of_group(4101));
    try std.testing.expectEqual(@as(?*Process, null), supervisor.process_of_group(1));
}

test "init: the processes that answer requests, then the workers, each in its role's environment" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    try env_role_put(&env_requests, .requests);
    try env_role_put(&env_workers, .worker);

    var supervisor = try Supervisor.init(
        std.testing.allocator,
        &.{"sidecar"},
        &env_requests,
        &env_workers,
        2,
        3,
    );
    defer supervisor.deinit();

    try std.testing.expectEqual(@as(usize, 5), supervisor.processes.len);
    for (supervisor.processes, 0..) |*process, index| {
        const worker = index >= 2;
        try std.testing.expectEqual(Process.State.idle, process.state);
        try std.testing.expectEqual(
            if (worker) ProcessRole.worker else ProcessRole.requests,
            process.role,
        );
        const env = supervisor.env_of(process);
        try std.testing.expectEqualStrings(
            if (worker) "worker" else "requests",
            env.get(env_role_name).?,
        );
        // A worker is never started in the environment of the processes
        // that answer requests, and the other way round.
        const env_workers_const: *const std.process.EnvMap = &env_workers;
        const env_requests_const: *const std.process.EnvMap = &env_requests;
        try std.testing.expectEqual(worker, env == env_workers_const);
        try std.testing.expectEqual(!worker, env == env_requests_const);
    }
}

test "init: no worker processes for a project with no worker" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var supervisor = try Supervisor.init(
        std.testing.allocator,
        &.{"sidecar"},
        &env_requests,
        &env_workers,
        1,
        0,
    );
    defer supervisor.deinit();

    try std.testing.expectEqual(@as(usize, 1), supervisor.processes.len);
    try std.testing.expectEqual(ProcessRole.requests, supervisor.processes[0].role);
}

test "env_role_put: the role's name, written over one the server's environment had" {
    var env = std.process.EnvMap.init(std.testing.allocator);
    defer env.deinit();

    try env.put(env_role_name, "requests");
    try env_role_put(&env, .worker);
    try std.testing.expectEqualStrings("worker", env.get(env_role_name).?);
    try env_role_put(&env, .requests);
    try std.testing.expectEqualStrings("requests", env.get(env_role_name).?);
}

test "a killed worker process is started again, as a worker" {
    var p = Process.init(.worker);
    p.state = .running;
    p.group = 4300;

    // The kill of its group (`kill_group`) is reaped as any exit.
    try std.testing.expectEqual(Process.Action.none, p.step(200, true));
    try std.testing.expectEqual(Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 201), p.restart_at);
    // Kept after the exit: what it started may still run in the group.
    try std.testing.expectEqual(@as(posix.pid_t, 4300), p.group);

    try std.testing.expectEqual(Process.Action.none, p.step(200, false));
    try std.testing.expectEqual(Process.Action.do_spawn, p.step(201, false));
    try std.testing.expectEqual(ProcessRole.worker, p.role);
}

test "notify_connected resets backoff after recovery" {
    var p = Process.init_running();
    p.restart_count = 5;

    p.notify_connected();
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);

    _ = p.step(100, true);
    try std.testing.expectEqual(@as(u64, 101), p.restart_at);
}
