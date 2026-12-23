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
//!   a channel of the server's becomes ready → supervisor.notify_paired(pid)
//!   server.sidecar_kill_take() gives a pid  → kill_sidecar(supervisor, pid)
//!   the admin socket's sidecars-restart     → supervisor.restart()
//!   SIGTERM or SIGINT                       → supervisor.shutdown()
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
//! Every process is replaced at once on `restart` (`tiger-web dev`,
//! after a handler changed: the admin socket's `sidecars-restart`), and
//! killed with its group on `shutdown`, as the server stops. A process
//! that exits before it ever paired with the server, unasked, failed to
//! start (a start hook that does not run, handlers that do not load): it
//! is started again after a backoff that doubles, up to 5 s, so that a
//! start that fails at once does not spin.
//!
//! TB pattern (Vortex LoggedProcess): std.process.Child for spawn,
//! waitpid(WNOHANG) for non-blocking reap, no signal handlers.
//!
//! The process calls go through an OS (`SupervisorType(OS)`): `OS`, the
//! real one, makes them; a test's makes none, and keeps a table of
//! processes instead, so that what the supervisor signals can be
//! checked against what runs. Ours, not TB's: LoggedProcess makes its
//! calls itself, and Vortex runs real processes only.
//!
//! Testing: the state machine (step) is unit tested below, and the
//! kill against a table of processes (`OSTest`).
//! See docs/plans/message-bus.md "Phase 4.5" for the full rationale.
const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix;

const protocol = @import("protocol.zig");
const constants = @import("constants.zig");
const ProcessRole = protocol.ProcessRole;

const log = std.log.scoped(.supervisor);

/// The process calls a supervisor makes, made on the system. Each is
/// the one call the supervisor made itself before it took an OS, with
/// the same arguments and the same handling of its errors; the
/// supervisor logs. No state: a supervisor's calls name their process.
pub const OS = struct {
    /// Start `argv` in `env` as a child in a new process group of its
    /// own (`pgid = 0`: the child's pid becomes the group's), so that a
    /// kill of the group kills the whole tree (npx → node → tsx →
    /// handler) and leaves no orphan. Its pid.
    pub fn spawn(
        os: *OS,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !posix.pid_t {
        _ = os;
        var child = std.process.Child.init(argv, allocator);
        child.env_map = env;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Inherit;
        child.stderr_behavior = .Inherit;
        child.pgid = 0; // 0 = child's PID becomes the group ID

        try child.spawn();
        assert(child.id > 0);
        // Nothing of the child is kept but its pid: with no pipes
        // (stdin ignored, stdout and stderr inherited), waiting for it
        // is waitpid on its pid, as `Child.wait` does.
        assert(child.stdin == null);
        assert(child.stdout == null);
        assert(child.stderr == null);
        return child.id;
    }

    /// Reap the child `pid` if it has exited (waitpid, `WNOHANG`):
    /// whether it was.
    pub fn reap(os: *OS, pid: posix.pid_t) bool {
        _ = os;
        assert(pid > 0);
        const result = posix.waitpid(pid, posix.W.NOHANG);
        if (result.pid == 0) return false;
        assert(result.pid == pid);
        return true;
    }

    /// Wait for the child `pid` to exit, and reap it.
    pub fn wait(os: *OS, pid: posix.pid_t) void {
        _ = os;
        assert(pid > 0);
        const result = posix.waitpid(pid, 0);
        assert(result.pid == pid);
    }

    /// The process group of `pid` (getpgid(2)): the group, or the errno.
    pub fn group_of(os: *OS, pid: posix.pid_t) GroupOf {
        _ = os;
        assert(pid > 0);
        const group = getpgid(pid);
        if (group > 0) return .{ .group = group };
        return .{ .errno = posix.errno(group) };
    }

    /// kill(2) to `pid`: a process when positive, the group `-pid`
    /// when negative.
    pub fn kill(os: *OS, pid: posix.pid_t, signal: u8) posix.KillError!void {
        _ = os;
        assert(pid != 0);
        assert(pid != -1);
        return posix.kill(pid, signal);
    }

    /// getpgid(2), which the standard library does not declare.
    extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;
};

/// What `OS.group_of` read: the group, or why there is none.
pub const GroupOf = union(enum) {
    group: posix.pid_t,
    errno: posix.E,
};

/// A supervisor whose process calls are `OSType`'s: `OS` in a server,
/// a table of processes in a test.
pub fn SupervisorType(comptime OSType: type) type {
    return struct {
        const Supervisor = @This();

        os: *OSType,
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
            os: *OSType,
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
                .os = os,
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
            for (self.processes) |*p| {
                try p.spawn(self.os, self.argv, self.env_of(p), self.allocator);
            }
        }

        /// One tick — reap and restart, for all processes. A process is
        /// killed between ticks, by `kill_sidecar`, and reaped here; the
        /// one started in its place has its role.
        pub fn tick(self: *Supervisor, tick_count: u64) void {
            for (self.processes) |*p| {
                p.tick(self.os, tick_count, self.argv, self.env_of(p), self.allocator);
            }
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

        /// The sidecar process `pid` (the kernel's, for its connection)
        /// has paired with the server: the process of this supervisor's
        /// whose group it runs in started, and its backoff is reset.
        /// Nothing for a pid in no group of its, or gone already: its
        /// exit is reaped as any. Called by main.zig once for each READY
        /// the server pairs.
        pub fn notify_paired(self: *Supervisor, pid: posix.pid_t) void {
            assert(pid > 0);
            switch (self.os.group_of(pid)) {
                .group => |group| {
                    const process = self.process_of_group(group) orelse return;
                    process.paired_notify();
                },
                .errno => |errno| log.debug("sidecar pid={d}: paired, and its group cannot " ++
                    "be read ({s})", .{ pid, @tagName(errno) }),
            }
        }

        /// Replace every process with one started now, from the command
        /// as it is on the disk: the admin socket's `sidecars-restart`
        /// (`tiger-web dev`, after a handler changed). The server has
        /// given up on every connection first, and the kills it asked
        /// for were carried out (`Server.Processes.sidecars_restart`):
        /// what is left is each running process not killed yet (one
        /// still starting, with no connection), killed here, and each
        /// that exited and waits out its backoff. Each starts again at
        /// the first tick after its reap, with no backoff: what failed
        /// to start may start now.
        pub fn restart(self: *Supervisor, tick_count: u64) void {
            for (self.processes) |*p| p.restart(self.os, tick_count);
        }

        /// Stop every process, and wait for each: the server is
        /// stopping (main.zig, at SIGTERM or SIGINT).
        pub fn shutdown(self: *Supervisor) void {
            for (self.processes) |*p| p.shutdown(self.os);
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

        /// Kill the sidecar process `pid`, which the server gave up on or
        /// replaces (`Server.sidecar_kill_take`). With a supervisor that started it:
        /// its whole process group, which the supervisor then reaps and
        /// starts again. Otherwise (no supervisor: `--sidecar` without
        /// `--`, or a sidecar this one did not start): `pid` itself, and
        /// whoever started it notices the exit.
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
        pub fn kill_sidecar(
            os: *OSType,
            supervisor: ?*Supervisor,
            pid: posix.pid_t,
            reason: Process.KillReason,
        ) void {
            assert(pid > 0);
            // Every process is replaced only by a supervisor of its own.
            if (reason == .restart) assert(supervisor != null);
            if (supervisor) |sup| {
                assert(sup.os == os);
                switch (os.group_of(pid)) {
                    .group => |group| {
                        if (sup.process_of_group(group)) |process| {
                            process.kill_group(os, reason);
                            return;
                        }
                    },
                    .errno => |errno| switch (errno) {
                        .SRCH => return log.debug("sidecar pid={d}: already gone", .{pid}),
                        else => log.warn("sidecar pid={d}: its process group cannot be read " ++
                            "({s}): only it is killed", .{ pid, @tagName(errno) }),
                    },
                }
                // Not a process this supervisor started (`--sidecar` without
                // `--`): its own pid, as with no supervisor.
            }
            os.kill(pid, posix.SIG.KILL) catch |err| switch (err) {
                error.ProcessNotFound => return log.debug("sidecar pid={d}: already gone", .{pid}),
                else => return log.warn("sidecar pid={d}: kill failed: {}", .{ pid, err }),
            };
            log.warn("sidecar pid={d}: killed (SIGKILL), as the server asked", .{pid});
        }

        /// Per-process state. One sidecar child process.
        pub const Process = struct {
            /// The pid of the child last started, until it is reaped;
            /// null before the first and once reaped.
            child: ?posix.pid_t,
            state: State,
            /// What the process is started for, every time: a process that
            /// exits is started again in the same role, so the counts of each
            /// stay as `Supervisor.init` set them.
            role: ProcessRole,
            /// The process group of the last child started: its pid
            /// (`pgid = 0` at spawn). 0 before the first. Kept after the child
            /// exits: what it started may still run in the group.
            group: posix.pid_t,
            /// The child last started has paired with the server
            /// (`notify_paired`): it started. False from its spawn.
            paired: bool,
            /// The group of the child last started was killed
            /// (`kill_group`), so its exit was asked for. False from its
            /// spawn.
            kill_sent: bool,

            // Restart backoff: the starts that failed in a row
            // (`restart_count`: a spawn that failed, an exit before
            // pairing that no one asked for).
            restart_at: u64,
            restart_count: u32,

            pub const State = enum {
                idle,
                running,
                exited,
                stopped,
            };

            /// 5 s, in the server's ticks: as long as `tiger-web dev`
            /// waited before it started a sidecar again, when it ran
            /// them.
            pub const max_backoff_ticks: u64 = 5_000 / constants.tick_ms;

            comptime {
                assert(max_backoff_ticks * constants.tick_ms == 5_000);
            }

            pub fn init(role: ProcessRole) Process {
                return .{
                    .child = null,
                    .state = .idle,
                    .role = role,
                    .group = 0,
                    .paired = false,
                    .kill_sent = false,
                    .restart_at = 0,
                    .restart_count = 0,
                };
            }

            pub fn spawn(
                self: *Process,
                os: *OSType,
                argv: []const []const u8,
                env: *const std.process.EnvMap,
                allocator: std.mem.Allocator,
            ) !void {
                assert(self.state == .idle or self.state == .exited);
                assert(self.child == null);

                // New process group — kill(-pgid) kills the entire tree
                // (npx → node → tsx → handler). Prevents orphaned processes.
                const pid = try os.spawn(argv, env, allocator);

                log.info("spawned sidecar pid={d} role={s}", .{ pid, @tagName(self.role) });
                assert(pid > 0);
                self.group = pid;
                self.child = pid;
                self.state = .running;
                self.paired = false;
                self.kill_sent = false;
            }

            /// One tick. Bridges IO with the pure state machine (step).
            pub fn tick(
                self: *Process,
                os: *OSType,
                tick_count: u64,
                argv: []const []const u8,
                env: *const std.process.EnvMap,
                allocator: std.mem.Allocator,
            ) void {
                const child_exited =
                    if (self.state == .running) self.wait_nonblocking(os) else false;
                const action = self.step(tick_count, child_exited);
                switch (action) {
                    .none => {},
                    .do_spawn => self.spawn(os, argv, env, allocator) catch |err| {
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
                            // Never paired, and not killed: it did not
                            // start, and the next waits longer.
                            if (!self.paired and !self.kill_sent) {
                                self.restart_count +|= 1;
                                log.warn("sidecar (role={s}) exited before it paired with the " ++
                                    "server: started again in {d} ms", .{
                                    @tagName(self.role),
                                    (self.restart_at - tick_count) * constants.tick_ms,
                                });
                            }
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

            /// The child last started paired with the server: it
            /// started, and the starts that failed before it are
            /// forgotten.
            pub fn paired_notify(self: *Process) void {
                assert(self.state == .running or self.state == .exited);
                self.paired = true;
                self.restart_count = 0;
            }

            /// Why a group is killed: the server gave up on its process,
            /// or replaces it (`kill_sidecar`), or every process is
            /// replaced (`restart`; the server asks those of the processes
            /// on its connections first, which `kill_sidecar` carries out
            /// with this reason too). Only the first is logged as a
            /// warning.
            pub const KillReason = enum { server_asked, restart };

            /// Kill the process group this process started (SIGKILL; why, at
            /// `kill_sidecar`). Its exit is reaped by `tick` and the process is
            /// started again after its backoff, as for any exit.
            pub fn kill_group(self: *Process, os: *OSType, reason: KillReason) void {
                assert(self.group > 0);
                assert(self.state == .running or self.state == .exited);
                // Asked for, whatever comes of the signal: the exit that
                // follows is no failed start.
                if (self.state == .running) self.kill_sent = true;
                os.kill(-self.group, posix.SIG.KILL) catch |err| switch (err) {
                    error.ProcessNotFound => {
                        return log.debug("sidecar group={d}: already gone", .{self.group});
                    },
                    else => return log.warn("sidecar group={d}: kill failed: {}", .{
                        self.group,
                        err,
                    }),
                };
                switch (reason) {
                    .server_asked => log.warn("sidecar group={d}: killed (SIGKILL), as the " ++
                        "server asked", .{self.group}),
                    .restart => log.info("sidecar group={d}: killed (SIGKILL), to be " ++
                        "started again", .{self.group}),
                }
            }

            /// Replaced now (`Supervisor.restart`): killed, unless it was
            /// already, and started again at the first tick after its
            /// exit; with no backoff, whatever failed before.
            pub fn restart(self: *Process, os: *OSType, tick_count: u64) void {
                assert(self.state == .running or self.state == .exited);
                self.restart_count = 0;
                switch (self.state) {
                    .running => if (!self.kill_sent) self.kill_group(os, .restart),
                    .exited => self.restart_at = tick_count,
                    .idle, .stopped => unreachable,
                }
                if (self.state == .running) assert(self.kill_sent);
            }

            /// Kill the process group and wait for the child: SIGKILL, as
            /// TigerBeetle's Vortex stops a process (`LoggedProcess.terminate`),
            /// since a sidecar holds no state of its own to save, and a process
            /// in a loop, or one that ignores SIGTERM, would be waited for
            /// forever. The group, not the child alone: npx starts node,
            /// which starts what runs the handlers.
            pub fn shutdown(self: *Process, os: *OSType) void {
                if (self.state != .running) {
                    self.state = .stopped;
                    return;
                }
                if (self.child) |pid| {
                    log.info("shutting down sidecar pid={d}", .{pid});
                    assert(pid == self.group);
                    _ = os.kill(-pid, posix.SIG.KILL) catch {};
                    os.wait(pid);
                }
                self.child = null;
                self.state = .stopped;
            }

            // --- Private ---

            fn backoff_ticks(self: *const Process) u64 {
                // 2^9 = 512, the first power past the most.
                comptime assert(max_backoff_ticks < 1 << 9);
                comptime assert(max_backoff_ticks > 1 << 8);
                const shift: u6 = @intCast(@min(self.restart_count, 9));
                return @min(@as(u64, 1) << shift, max_backoff_ticks);
            }

            fn wait_nonblocking(self: *Process, os: *OSType) bool {
                assert(self.state == .running);
                const pid = self.child.?;
                if (!os.reap(pid)) return false;
                self.child = null;
                return true;
            }

            /// Create a Process in .running state without spawning a real
            /// process. For state machine tests only.
            fn init_running() Process {
                var p = Process.init(.requests);
                p.state = .running;
                return p;
            }
        };
    };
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

// =====================================================================
// Tests — exercise the pure state machine (step) without real processes.
// =====================================================================

/// The supervisor of a server: its process calls are the system's.
const SupervisorOS = SupervisorType(OS);

test "backoff: exponential growth capped at max" {
    var p = SupervisorOS.Process.init_running();
    const expected = [_]u64{ 1, 2, 4, 8, 16, 32, 64, 128, 256, 500, 500 };
    for (expected) |exp| {
        try std.testing.expectEqual(exp, p.backoff_ticks());
        p.restart_count += 1;
    }
}

test "paired_notify resets backoff" {
    var p = SupervisorOS.Process.init_running();
    p.restart_count = 5;
    p.paired_notify();
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);
    try std.testing.expectEqual(@as(u64, 1), p.backoff_ticks());
    try std.testing.expect(p.paired);
}

test "step: child exited → state .exited, schedule restart" {
    var p = SupervisorOS.Process.init_running();
    const action = p.step(1000, true);
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, action);
    try std.testing.expectEqual(SupervisorOS.Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 1000 + 1), p.restart_at);
}

test "step: child still running, no deadline → none" {
    var p = SupervisorOS.Process.init_running();
    const action = p.step(1000, false);
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, action);
    try std.testing.expectEqual(SupervisorOS.Process.State.running, p.state);
}

test "step: exited, backoff expired → do_spawn" {
    var p = SupervisorOS.Process.init_running();
    p.state = .exited;
    p.restart_at = 500;
    const action = p.step(500, false);
    try std.testing.expectEqual(SupervisorOS.Process.Action.do_spawn, action);
}

test "step: exited, backoff not expired → none" {
    var p = SupervisorOS.Process.init_running();
    p.state = .exited;
    p.restart_at = 500;
    const action = p.step(499, false);
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, action);
}

test "step: idle and stopped are no-ops" {
    var p = SupervisorOS.Process.init(.requests);
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, p.step(0, false));
    p.state = .stopped;
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, p.step(0, false));
}

test "full cycle: running → exited → backoff → spawn" {
    var p = SupervisorOS.Process.init_running();

    const a1 = p.step(100, true);
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, a1);
    try std.testing.expectEqual(SupervisorOS.Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 101), p.restart_at);

    const a2 = p.step(100, false);
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, a2);

    const a3 = p.step(101, false);
    try std.testing.expectEqual(SupervisorOS.Process.Action.do_spawn, a3);
}

test "backoff increases across starts that fail: exits before pairing, unasked" {
    // A start hook that does not run, or handlers that do not load: the
    // process exits before it pairs, and nobody killed it. Each such
    // exit doubles the wait before the next start.
    var p = SupervisorOS.Process.init_running();

    _ = p.step(0, true);
    try std.testing.expectEqual(@as(u64, 1), p.restart_at);
    try std.testing.expectEqual(@as(u32, 1), p.restart_count);

    p.state = .running;
    _ = p.step(10, true);
    try std.testing.expectEqual(@as(u64, 12), p.restart_at);

    p.state = .running;
    _ = p.step(20, true);
    try std.testing.expectEqual(@as(u64, 24), p.restart_at);
    try std.testing.expectEqual(@as(u32, 3), p.restart_count);
}

test "backoff: an exit after pairing, or one asked for, is no failed start" {
    var p = SupervisorOS.Process.init_running();
    p.restart_count = 4;

    // It paired: it started; its exit later is restarted at once.
    p.paired_notify();
    _ = p.step(100, true);
    try std.testing.expectEqual(@as(u64, 101), p.restart_at);
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);

    // Killed before it paired (the server gave up on it, or every
    // process is replaced): its exit was asked for.
    p.state = .running;
    p.paired = false;
    p.kill_sent = true;
    _ = p.step(200, true);
    try std.testing.expectEqual(@as(u64, 201), p.restart_at);
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);
}

test "process_of_group: the process that started the group, and only it" {
    var processes = [_]SupervisorOS.Process{
        SupervisorOS.Process.init_running(),
        SupervisorOS.Process.init(.worker),
        SupervisorOS.Process.init(.worker),
        SupervisorOS.Process.init(.worker),
    };
    processes[0].group = 4100;
    processes[1].state = .running;
    processes[1].group = 4200;
    // Exited: what it started may still run in its group.
    processes[2].state = .exited;
    processes[2].group = 4300;
    var supervisor: SupervisorOS = .{
        .os = undefined,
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
    const none: ?*SupervisorOS.Process = null;
    try std.testing.expectEqual(none, supervisor.process_of_group(4101));
    try std.testing.expectEqual(none, supervisor.process_of_group(1));
}

test "init: the processes that answer requests, then the workers, each in its role's environment" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    try env_role_put(&env_requests, .requests);
    try env_role_put(&env_workers, .worker);

    var os: OS = .{};
    var supervisor = try SupervisorOS.init(
        std.testing.allocator,
        &os,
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
        try std.testing.expectEqual(SupervisorOS.Process.State.idle, process.state);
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

    var os: OS = .{};
    var supervisor = try SupervisorOS.init(
        std.testing.allocator,
        &os,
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
    var p = SupervisorOS.Process.init(.worker);
    p.state = .running;
    p.group = 4300;

    // The kill of its group (`kill_group`) is reaped as any exit.
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, p.step(200, true));
    try std.testing.expectEqual(SupervisorOS.Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 201), p.restart_at);
    // Kept after the exit: what it started may still run in the group.
    try std.testing.expectEqual(@as(posix.pid_t, 4300), p.group);

    try std.testing.expectEqual(SupervisorOS.Process.Action.none, p.step(200, false));
    try std.testing.expectEqual(SupervisorOS.Process.Action.do_spawn, p.step(201, false));
    try std.testing.expectEqual(ProcessRole.worker, p.role);
}

test "paired_notify resets backoff after recovery" {
    var p = SupervisorOS.Process.init_running();
    p.restart_count = 5;

    p.paired_notify();
    try std.testing.expectEqual(@as(u32, 0), p.restart_count);

    _ = p.step(100, true);
    try std.testing.expectEqual(@as(u64, 101), p.restart_at);
}

/// A table of processes, for the tests: nothing is started and no
/// signal is sent. Each call reads or changes the table, and every
/// signal is recorded, so that a test can see who a kill reached.
const OSTest = struct {
    processes: [processes_max]Entry = undefined,
    processes_count: u8 = 0,
    signals: [signals_max]Signal = undefined,
    signals_count: u8 = 0,
    pid_next: posix.pid_t = 100,

    const processes_max = 16;
    const signals_max = 16;

    const Entry = struct {
        pid: posix.pid_t,
        group: posix.pid_t,
        exited: bool,
        reaped: bool,
    };

    const Signal = struct { pid: posix.pid_t, signal: u8 };

    fn spawn(
        os: *OSTest,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !posix.pid_t {
        assert(argv.len > 0);
        _ = env;
        _ = allocator;
        const pid = os.pid_next;
        os.pid_next += 1;
        os.add(pid, pid);
        return pid;
    }

    /// A process outside the supervisor's children: a descendant of one
    /// of them (in its group), or a stranger (a group of its own).
    fn add(os: *OSTest, pid: posix.pid_t, group: posix.pid_t) void {
        assert(os.processes_count < processes_max);
        os.processes[os.processes_count] = .{
            .pid = pid,
            .group = group,
            .exited = false,
            .reaped = false,
        };
        os.processes_count += 1;
    }

    fn entry(os: *OSTest, pid: posix.pid_t) ?*Entry {
        for (os.processes[0..os.processes_count]) |*process| {
            if (process.pid == pid and !process.reaped) return process;
        }
        return null;
    }

    fn reap(os: *OSTest, pid: posix.pid_t) bool {
        const process = os.entry(pid).?;
        if (!process.exited) return false;
        process.reaped = true;
        return true;
    }

    fn wait(os: *OSTest, pid: posix.pid_t) void {
        const process = os.entry(pid).?;
        process.exited = true;
        process.reaped = true;
    }

    fn group_of(os: *OSTest, pid: posix.pid_t) GroupOf {
        const process = os.entry(pid) orelse return .{ .errno = .SRCH };
        return .{ .group = process.group };
    }

    fn kill(os: *OSTest, pid: posix.pid_t, signal: u8) posix.KillError!void {
        assert(pid != 0);
        var reached = false;
        for (os.processes[0..os.processes_count]) |*process| {
            if (process.exited) continue;
            const named = if (pid > 0) process.pid == pid else process.group == -pid;
            if (!named) continue;
            reached = true;
            if (signal == posix.SIG.KILL) process.exited = true;
        }
        if (!reached) return error.ProcessNotFound;
        assert(os.signals_count < signals_max);
        os.signals[os.signals_count] = .{ .pid = pid, .signal = signal };
        os.signals_count += 1;
    }
};

fn supervisor_test_init(
    os: *OSTest,
    env_requests: *std.process.EnvMap,
    env_workers: *std.process.EnvMap,
) !SupervisorType(OSTest) {
    var supervisor = try SupervisorType(OSTest).init(
        std.testing.allocator,
        os,
        &.{"sidecar"},
        env_requests,
        env_workers,
        1,
        2,
    );
    errdefer supervisor.deinit();

    try supervisor.spawn_all();
    for (supervisor.processes, 0..) |*process, index| {
        try std.testing.expectEqual(SupervisorType(OSTest).Process.State.running, process.state);
        const group: posix.pid_t = 100 + @as(posix.pid_t, @intCast(index));
        try std.testing.expectEqual(group, process.group);
    }
    return supervisor;
}

test "kill_sidecar: a pid in a group the supervisor started: that group, reaped and started again" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    // The process on the socket is what the worker started (`npx` starts
    // `node`): in its group, not the group's leader.
    os.add(150, 101);
    SupervisorType(OSTest).kill_sidecar(&os, &supervisor, 150, .server_asked);
    try std.testing.expectEqual(@as(u8, 1), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, -101), os.signals[0].pid);
    try std.testing.expectEqual(posix.SIG.KILL, os.signals[0].signal);

    supervisor.tick(1);
    const process = &supervisor.processes[1];
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.exited, process.state);
    try std.testing.expectEqual(@as(?posix.pid_t, null), process.child);
    supervisor.tick(process.restart_at);
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.running, process.state);
    try std.testing.expectEqual(ProcessRole.worker, process.role);
    // The other processes were not reached.
    try std.testing.expect(!os.entry(100).?.exited);
    try std.testing.expect(!os.entry(102).?.exited);
}

test "kill_sidecar: a pid in no group of the supervisor's, or with no supervisor: the pid itself" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    // A sidecar the supervisor did not start (`--sidecar` without `--`).
    os.add(300, 300);
    SupervisorType(OSTest).kill_sidecar(&os, &supervisor, 300, .server_asked);
    try std.testing.expectEqual(@as(u8, 1), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, 300), os.signals[0].pid);

    os.add(301, 301);
    SupervisorType(OSTest).kill_sidecar(&os, null, 301, .server_asked);
    try std.testing.expectEqual(@as(u8, 2), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, 301), os.signals[1].pid);

    // Gone already: no group to read, nothing is signalled.
    SupervisorType(OSTest).kill_sidecar(&os, &supervisor, 999, .server_asked);
    SupervisorType(OSTest).kill_sidecar(&os, null, 999, .server_asked);
    try std.testing.expectEqual(@as(u8, 2), os.signals_count);
    for (supervisor.processes) |*process| {
        try std.testing.expect(!os.entry(process.child.?).?.exited);
    }
}

test "shutdown: each group killed, and each child waited for" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    supervisor.shutdown();
    try std.testing.expectEqual(@as(u8, 3), os.signals_count);
    for (os.signals[0..3], 0..) |signal, index| {
        const group: posix.pid_t = 100 + @as(posix.pid_t, @intCast(index));
        try std.testing.expectEqual(-group, signal.pid);
        try std.testing.expectEqual(posix.SIG.KILL, signal.signal);
    }
    for (supervisor.processes) |*process| {
        try std.testing.expectEqual(SupervisorType(OSTest).Process.State.stopped, process.state);
        try std.testing.expectEqual(@as(?posix.pid_t, null), process.child);
    }
}

test "notify_paired: the process whose group the pid runs in, and only it" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    for (supervisor.processes) |*process| process.restart_count = 3;
    // The process on the socket is what the worker started.
    os.add(150, 101);
    supervisor.notify_paired(150);
    try std.testing.expect(supervisor.processes[1].paired);
    try std.testing.expectEqual(@as(u32, 0), supervisor.processes[1].restart_count);
    for ([_]usize{ 0, 2 }) |index| {
        try std.testing.expect(!supervisor.processes[index].paired);
        try std.testing.expectEqual(@as(u32, 3), supervisor.processes[index].restart_count);
    }
    // A stranger, and a process gone: nothing.
    os.add(300, 300);
    supervisor.notify_paired(300);
    supervisor.notify_paired(999);
    try std.testing.expect(!supervisor.processes[0].paired);
    try std.testing.expect(!supervisor.processes[2].paired);
    try std.testing.expectEqual(@as(u8, 0), os.signals_count);

    // A new child of the process has not paired yet.
    const process = &supervisor.processes[1];
    process.kill_group(&os, .server_asked);
    supervisor.tick(1);
    supervisor.tick(process.restart_at);
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.running, process.state);
    try std.testing.expect(!process.paired);
    try std.testing.expect(!process.kill_sent);
}

test "restart: each process replaced once, at once, whatever failed before" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    const Process = SupervisorType(OSTest).Process;

    // Process 0 paired, and the server gave up on it (its kill carried
    // out before the restart: `Server.Processes.sidecars_restart`).
    // Process 1 is still starting: no connection, no kill. Process 2
    // failed to start, again and again, and waits out its backoff.
    const failing = &supervisor.processes[2];
    os.entry(failing.child.?).?.exited = true;
    supervisor.tick(10);
    try std.testing.expectEqual(Process.State.exited, failing.state);
    try std.testing.expectEqual(@as(u32, 1), failing.restart_count);
    failing.restart_count = 8;
    failing.restart_at = 10 + 256;
    os.add(150, 100);
    supervisor.notify_paired(150);
    SupervisorType(OSTest).kill_sidecar(&os, &supervisor, 150, .server_asked);
    try std.testing.expectEqual(@as(u8, 1), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, -100), os.signals[0].pid);

    supervisor.restart(20);
    // Killed: the one still starting. Not again: the one the server's
    // kill reached. The exited one is signalled nothing.
    try std.testing.expectEqual(@as(u8, 2), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, -101), os.signals[1].pid);
    try std.testing.expectEqual(posix.SIG.KILL, os.signals[1].signal);
    for (supervisor.processes) |*process| {
        try std.testing.expectEqual(@as(u32, 0), process.restart_count);
    }
    try std.testing.expectEqual(@as(u64, 20), failing.restart_at);

    // Reaped, then started again: the killed ones one tick after their
    // reap, with no failed start counted, and the one that waited at
    // once.
    supervisor.tick(20);
    for (supervisor.processes[0..2]) |*process| {
        try std.testing.expectEqual(Process.State.exited, process.state);
        try std.testing.expectEqual(@as(u32, 0), process.restart_count);
        try std.testing.expectEqual(@as(u64, 21), process.restart_at);
    }
    try std.testing.expectEqual(Process.State.running, failing.state);
    supervisor.tick(21);
    for (supervisor.processes, 0..) |*process, index| {
        try std.testing.expectEqual(Process.State.running, process.state);
        try std.testing.expect(!process.paired);
        try std.testing.expect(!process.kill_sent);
        try std.testing.expectEqual(
            if (index < 1) ProcessRole.requests else ProcessRole.worker,
            process.role,
        );
    }
    try std.testing.expectEqual(@as(u8, 2), os.signals_count);
}
