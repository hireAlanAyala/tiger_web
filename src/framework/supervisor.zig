//! Sidecar process supervisor — spawn, monitor, restart.
//!
//! Owns N sidecar child processes. The server owns the connections.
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
//! in. Either way the exit is reaped here and another is started.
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

const log = std.log.scoped(.supervisor);

pub const Supervisor = struct {
    processes: []Process,
    argv: []const []const u8,
    /// The environment every sidecar is started with: the server's own,
    /// plus what tells a sidecar which server it belongs to (`SHM`, the
    /// name of the shared memory, and `SOCK`, the path of the socket;
    /// set by main.zig). The command is run as given, with no shell in
    /// between, so the environment is how the two values reach it.
    env: *const std.process.EnvMap,
    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        count: u8,
    ) !Supervisor {
        assert(count >= 1);
        assert(argv.len > 0);
        const processes = try allocator.alloc(Process, count);
        for (processes) |*p| p.* = Process.init();
        return .{
            .processes = processes,
            .argv = argv,
            .env = env,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Supervisor) void {
        self.allocator.free(self.processes);
    }

    /// Spawn all processes.
    pub fn spawn_all(self: *Supervisor) !void {
        for (self.processes) |*p| try p.spawn(self.argv, self.env, self.allocator);
    }

    /// One tick — reap and restart, for all processes. A process is
    /// killed between ticks, by `kill_sidecar`, and reaped here.
    pub fn tick(self: *Supervisor, tick_count: u64) void {
        for (self.processes) |*p| p.tick(tick_count, self.argv, self.env, self.allocator);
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

/// Kill the sidecar process `pid`, which the server gave up on
/// (`Server.sidecar_kill_take`). With a supervisor that started it:
/// its whole process group, which the supervisor then reaps and
/// starts again. Otherwise (no supervisor, as under `tiger-web dev`,
/// or a sidecar this one did not start): `pid` itself, and whoever
/// started it notices the exit.
///
/// SIGKILL, not SIGTERM: a process stuck in a loop handles no signal,
/// and a sidecar holds no state of its own to save.
///
/// The pid was read from the kernel when the sidecar connected
/// (`IO.peer_pid`), and the server asks for the kill while that
/// connection is still open from its side; main.zig calls this in the
/// same turn of its loop. A pid is reused only once its process has
/// exited and been reaped. So the limit: a sidecar whose connecting
/// process exited while another process kept the socket open could
/// have its pid reused in between, and the kill would reach whatever
/// took it. Through the supervisor that is narrowed to a process in a
/// group the supervisor started.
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
    log.warn("sidecar pid={d}: killed (SIGKILL): the server gave up on it", .{pid});
}

/// getpgid(2), which the standard library does not declare.
extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;

/// Per-process state. One sidecar child process.
pub const Process = struct {
    child: ?std.process.Child,
    state: State,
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

    pub fn init() Process {
        return .{
            .child = null,
            .state = .idle,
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

        log.info("spawned sidecar pid={d}", .{child.id});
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
                    log.info("sidecar exited, will restart after backoff", .{});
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
        log.warn("sidecar group={d}: killed (SIGKILL): the server gave up on it", .{self.group});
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
        var p = init();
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
    var p = Process.init();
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
    var processes = [_]Process{ Process.init_running(), Process.init_running(), Process.init() };
    processes[0].group = 4100;
    processes[1].group = 4200;
    // Exited: what it started may still run in its group.
    processes[1].state = .exited;
    var supervisor: Supervisor = .{
        .processes = &processes,
        .argv = &.{"sidecar"},
        .env = undefined,
        .allocator = std.testing.allocator,
    };
    try std.testing.expectEqual(&processes[0], supervisor.process_of_group(4100).?);
    try std.testing.expectEqual(&processes[1], supervisor.process_of_group(4200).?);
    // A group no process of this supervisor started: a sidecar it did
    // not start, or a process inside another group.
    try std.testing.expectEqual(@as(?*Process, null), supervisor.process_of_group(4101));
    try std.testing.expectEqual(@as(?*Process, null), supervisor.process_of_group(1));
}

test "notify_connected resets backoff after recovery" {
    var p = Process.init_running();
    p.restart_count = 5;

    p.notify_connected();
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);

    _ = p.step(100, true);
    try std.testing.expectEqual(@as(u64, 101), p.restart_at);
}
