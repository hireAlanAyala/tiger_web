//! Sidecar process supervisor — spawn, monitor, restart.
//!
//! Owns N sidecar child processes, each of a role (`protocol.ProcessRole`):
//! the processes that answer requests, then the worker processes, each
//! of which runs one worker's run at a time and no request handler
//! (`docs/internal/lifecycles.md`). Both run the same command; the role
//! reaches it as `TIGERWEB_ROLE` in its environment. The server owns the
//! connections.
//! Neither knows the other exists. main.zig (composition root) wires
//! them by reading public state from both (`supervision.zig`, which the
//! simulation's harness runs too):
//!
//!   a process started or reaped            → the server is told
//!                                             (`Server.Processes.supervised_*`)
//!   a channel of the server's becomes ready → supervisor.notify_paired(id)
//!   server.sidecar_kill_take() gives an id  → supervisor.kill_process(id)
//!   the admin socket's sidecars-restart     → supervisor.restart()
//!   SIGTERM or SIGINT                       → supervisor.shutdown()
//!
//! Only a process's parent can signal it with no risk of reaching
//! another: until the parent reaps it, a child's pid, and the number of
//! the process group it leads, belong to no one else. So every signal
//! here goes to the group of a child of this supervisor that it has not
//! reaped (`Process.kill_group`, `Process.reap_try`), and to nothing
//! else; no pid read from anywhere is ever a target. Each child is given
//! an id at its start (`TIGERWEB_PROCESS`), which it says in READY; the
//! server checks it against the kernel (the group of the process on the
//! connection must be that child's), and asks for a kill by it
//! (`kill_process`). A kill asked for a child already reaped signals
//! nothing: its group was killed as it was reaped.
//!
//! A sidecar exits by itself when its control connection closes. One
//! the server gave up on (no answer in time, an answer that breaks the
//! protocol) may be stuck where it never sees the close: the server
//! asks its kill, by its id, and its process group is killed. Either
//! way the exit is reaped here and another of its role is started. That
//! is how the server stops a worker's run that is past its deadline and
//! its grace: the run's process is killed, and nothing else. It is also
//! how it replaces a worker process whose run did not end cleanly
//! (`Server.Processes.worker_process_replace`): killed, and started fresh.
//!
//! Every process is replaced at once on `restart` (`tiger-web dev`,
//! after a handler changed: the admin socket's `sidecars-restart`), and
//! killed with its group on `shutdown`, as the server stops. A process
//! that exits before it ever paired with the server, unasked, failed to
//! start (a start hook that does not run, handlers that do not load): it
//! is started again after a backoff that doubles, up to 5 s, so that a
//! start that fails at once does not spin.
//!
//! The limits: a process that leaves its group (`setsid`, a start hook
//! that daemonizes) after it paired is not reached by a kill of the
//! group; one that left before is refused by the server, as is one in
//! another pid namespace (`docker run`), whose group the kernel cannot
//! name here.
//!
//! TB pattern (Vortex LoggedProcess): the parent signals only its own
//! unreaped child, no signal handlers. Ours: the start is a fork and an
//! exec of our own, not std.process.Child (`OS.spawn` says why);
//! the exit is looked at before it is reaped (`OS.exit_peek`, waitid
//! with `WNOWAIT`), so that the group is killed while its leader's
//! zombie still holds its number: LoggedProcess signals only its child,
//! never a group, and reaps with `waitpid(WNOHANG)` at once.
//!
//! The process calls go through an OS (`SupervisorType(OS)`): `OS`, the
//! real one, makes them; a test's makes none, and keeps a table of
//! processes instead, so that what the supervisor signals can be
//! checked against what runs (`OSTest` below; `sim_os.zig`, the
//! simulation's, which reuses pids at once). Ours, not TB's:
//! LoggedProcess makes its calls itself, and Vortex runs real processes
//! only.
//!
//! Testing: the state machine (step) is unit tested below, and the
//! kills against a table of processes (`OSTest`); the seam with the
//! server, against a simulated OS, by `supervisor_fuzz.zig`.
//! See docs/plans/message-bus.md "Phase 4.5" for the full rationale.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;

const protocol = @import("protocol.zig");
const constants = @import("constants.zig");
const ProcessRole = protocol.ProcessRole;

const log = std.log.scoped(.supervisor);

/// The process calls a supervisor makes, made on the system. No state:
/// a supervisor's calls name their process.
pub const OS = struct {
    /// A child whose parent ignores SIGCHLD (`SIG_IGN`, or
    /// `SA_NOCLDWAIT`) is reaped by the kernel as it exits: no zombie
    /// holds its pid or its group's number, and either could be
    /// another's by the time it is signalled. An ignored signal stays
    /// ignored across exec, so a server whose parent ignores it would
    /// inherit that: it is set to the default here, and checked, before
    /// the first child.
    pub fn children_wait_ensure(os: *OS) void {
        _ = os;
        const default = posix.Sigaction{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.empty_sigset,
            .flags = 0,
        };
        posix.sigaction(posix.SIG.CHLD, &default, null);
        var current: posix.Sigaction = undefined;
        posix.sigaction(posix.SIG.CHLD, null, &current);
        assert(current.handler.handler == posix.SIG.DFL);
        assert(current.flags & posix.SA.NOCLDWAIT == 0);
    }

    /// Start `argv` in `env` as a child of the server: the leader of a
    /// process group of its own (so that a kill of the group takes its
    /// whole tree: npx, node, tsx, the handlers), no input, the
    /// server's output and error, none of its other descriptors, and,
    /// on Linux, killed by the kernel when the server dies
    /// (`PR_SET_PDEATHSIG`). Its pid.
    ///
    /// Why the kernel: the server has no shutdown procedure, it is
    /// killed. A process that is connected exits when its control
    /// socket closes, but one that has not connected yet (still loading
    /// its handlers, or a command that never connects) has nothing to
    /// notice the death by. It lived on, held the server's output open,
    /// and, when it was the SDK's, connected later to whichever server
    /// next listened on the socket's path. The signal reaches the
    /// process started here; a tree under it goes when that process's
    /// death takes it (a node process started directly, as the CLI
    /// starts it, is the whole tree).
    ///
    /// Not `std.process.Child` (TB's LoggedProcess uses it): it has no
    /// place for a call between the fork and the exec. Everything that
    /// allocates is done before the fork; between it and the exec only
    /// system calls are made. A command that cannot be executed is a
    /// child that exits at once with 127: the supervisor sees an exit
    /// and starts it again after its backoff, as for any other.
    pub fn spawn(
        os: *OS,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !posix.pid_t {
        _ = os;
        assert(argv.len > 0);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, argv_z) |argument, *argument_z| argument_z.* = try arena.dupeZ(u8, argument);
        const env_z = try std.process.createNullDelimitedEnvMap(arena, env);

        const server = std.c.getpid();
        const child = try posix.fork();
        if (child == 0) {
            if (builtin.os.tag == .linux) {
                _ = posix.prctl(.SET_PDEATHSIG, .{posix.SIG.KILL}) catch posix.exit(127);
                // The server died between the fork and the call above:
                // no signal comes for a death that is past.
                if (std.c.getppid() != server) posix.exit(127);
            }
            posix.setpgid(0, 0) catch posix.exit(127);
            // Nothing of the server's but its output: every descriptor
            // from 3 up is closed here, whatever opened it and with
            // whatever flags (the listening sockets, the database, the
            // log, the ring), so that none is inherited by a flag
            // forgotten at an open. Close-on-exec on each open is the
            // second lock, and the only one where there is no
            // `close_range`.
            if (builtin.os.tag == .linux) {
                const linux = std.os.linux;
                // `close_range(first, last, flags)`: no wrapper in this
                // compiler's library. Linux 5.9; an older kernel
                // refuses the call, and the process is not started
                // without it.
                const closed = linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0);
                if (linux.E.init(closed) != .SUCCESS) posix.exit(127);
            }
            const input = posix.openZ("/dev/null", .{ .ACCMODE = .RDONLY }, 0) catch
                posix.exit(127);
            posix.dup2(input, posix.STDIN_FILENO) catch posix.exit(127);
            if (input != posix.STDIN_FILENO) posix.close(input);
            posix.execvpeZ(argv_z[0].?, argv_z.ptr, env_z.ptr) catch {};
            posix.exit(127);
        }
        assert(child > 0);
        // In the parent too, so that the group is there before anything
        // here signals it; the child's own call may not have run yet.
        // Refused once the child has executed its command: it is in its
        // group by then, by its own call.
        posix.setpgid(child, child) catch {};
        return child;
    }

    /// Whether the child `pid` has exited, without reaping it
    /// (waitid(2), `WEXITED | WNOHANG | WNOWAIT`): until it is reaped,
    /// its zombie keeps its pid, and the number of the group it leads,
    /// from being anyone else's.
    pub fn exit_peek(os: *OS, pid: posix.pid_t) bool {
        _ = os;
        assert(pid > 0);
        // Zeroed: with `WNOHANG` and no exit, some systems leave it as
        // it was (POSIX says that its signo and pid read 0 then).
        var info = std.mem.zeroes(posix.siginfo_t);
        const result = waitid(
            waitid_pid,
            @intCast(pid),
            &info,
            wait_exited | posix.W.NOHANG | wait_no_wait,
        );
        switch (posix.errno(result)) {
            .SUCCESS => {},
            // A signal came (the stop signals' handler): looked at again
            // at the next tick.
            .INTR => return false,
            // Our own child, not reaped: there is one to wait for.
            else => |errno| std.debug.panic("waitid({d}): {s}", .{ pid, @tagName(errno) }),
        }
        if (info.signo == 0) return false;
        assert(info.signo == posix.SIG.CHLD);
        assert(siginfo_pid(&info) == pid);
        return true;
    }

    /// Reap the child `pid`, which has exited (`exit_peek`) or been
    /// killed: waitpid(2), which returns when it has exited.
    pub fn reap(os: *OS, pid: posix.pid_t) void {
        _ = os;
        assert(pid > 0);
        const result = posix.waitpid(pid, 0);
        assert(result.pid == pid);
    }

    /// kill(2) to the process group `group`, whose leader is a child of
    /// the caller it has not reaped.
    pub fn signal_group(os: *OS, group: posix.pid_t, signal: u8) posix.KillError!void {
        _ = os;
        assert(group > 1);
        return posix.kill(-group, signal);
    }

    /// The id the next process is started with (`TIGERWEB_PROCESS`):
    /// random, so that a process that is not that child's cannot know
    /// it. Not the safety of a kill, which the kernel's group gives
    /// (`Server.Processes.sidecar_ready_attested`), but what a process
    /// that left its group after it connected, and before it paired,
    /// would have to guess to pair as another.
    pub fn id_draw(os: *OS) u64 {
        _ = os;
        return std.crypto.random.int(u64);
    }

    /// waitid(2), which the standard library does not declare for both
    /// systems. Its `idtype_t` is an int, its `id_t` 32 bits, on Linux
    /// and macOS.
    extern "c" fn waitid(
        idtype: c_int,
        id: u32,
        info: *posix.siginfo_t,
        options: c_int,
    ) c_int;

    /// `P_PID`, the same on Linux and macOS.
    const waitid_pid: c_int = 1;
    /// `WEXITED` and `WNOWAIT`, which the standard library does not
    /// declare for macOS: `<sys/wait.h>`.
    const wait_exited: c_int = switch (builtin.target.os.tag) {
        .linux => posix.W.EXITED,
        .macos, .ios, .tvos, .watchos, .visionos => 0x0000_0004,
        else => unreachable,
    };
    const wait_no_wait: c_int = switch (builtin.target.os.tag) {
        .linux => posix.W.NOWAIT,
        .macos, .ios, .tvos, .watchos, .visionos => 0x0000_0020,
        else => unreachable,
    };

    fn siginfo_pid(info: *const posix.siginfo_t) posix.pid_t {
        return switch (builtin.target.os.tag) {
            .linux => info.fields.common.first.piduid.pid,
            .macos, .ios, .tvos, .watchos, .visionos => info.pid,
            else => comptime unreachable,
        };
    }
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
        /// path of the socket) and which role it has (`TIGERWEB_ROLE`,
        /// `env_role_put`; all set by main.zig), and its id
        /// (`TIGERWEB_PROCESS`, put in at each start: `process_spawn`).
        /// The command is run as given, with no shell in between, so the
        /// environment is how the values reach it.
        env_requests: *std.process.EnvMap,
        env_workers: *std.process.EnvMap,
        allocator: std.mem.Allocator,

        /// How many ids are drawn, at most, for one start: a draw that is
        /// 0 or another process's is drawn again. From a random u64 a
        /// second draw is as good as never needed; eight that fail are a
        /// source that is broken.
        const id_draws_max = 8;

        pub fn init(
            allocator: std.mem.Allocator,
            os: *OSType,
            argv: []const []const u8,
            env_requests: *std.process.EnvMap,
            env_workers: *std.process.EnvMap,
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
            // Before the first child: each is reaped by this supervisor,
            // never by the kernel.
            os.children_wait_ensure();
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
            for (self.processes) |*p| try self.process_spawn(p);
            self.invariants();
        }

        /// One tick — reap and restart, for all processes. A process is
        /// killed between ticks, by `kill_process`, and reaped here; the
        /// one started in its place has its role, and an id of its own.
        pub fn tick(self: *Supervisor, tick_count: u64) void {
            for (self.processes) |*p| {
                const child_exited = if (p.state == .running) p.reap_try(self.os) else false;
                switch (p.step(tick_count, child_exited)) {
                    .none => {},
                    .do_spawn => self.process_spawn(p) catch |err| {
                        log.warn("sidecar spawn failed: {}, retrying", .{err});
                        p.restart_count +|= 1;
                        p.restart_at = tick_count + p.backoff_ticks();
                    },
                }
            }
            self.invariants();
        }

        /// The environment of a process's role. Pure: testable without
        /// processes.
        pub fn env_of(self: *const Supervisor, process: *const Process) *std.process.EnvMap {
            assert(self.env_requests != self.env_workers);
            return switch (process.role) {
                .requests => self.env_requests,
                .worker => self.env_workers,
            };
        }

        /// The sidecar process with id `id` has paired with the server:
        /// it started, and its backoff is reset. Nothing for an id whose
        /// process was replaced already: its exit was reaped as any.
        /// Called by main.zig once for each READY the server pairs,
        /// which names a process this supervisor started
        /// (`Server.Processes.sidecar_ready_attested`).
        pub fn notify_paired(self: *Supervisor, id: u64) void {
            assert(id != 0);
            const process = self.process_of_id(id) orelse return;
            switch (process.state) {
                .running, .exited => process.paired_notify(),
                .stopped => {},
                .idle => unreachable,
            }
        }

        /// Kill the sidecar process with id `id`, which the server gave
        /// up on or replaces (`Server.sidecar_kill_take`): its whole
        /// process group, while its leader, this supervisor's child, is
        /// not reaped. It is reaped at the next `tick` and started again.
        /// One reaped already has its group killed already
        /// (`Process.reap_try`): nothing is signalled. No other number
        /// is ever signalled.
        ///
        /// SIGKILL, not SIGTERM: a process stuck in a loop handles no signal,
        /// and a sidecar holds no state of its own to save.
        pub fn kill_process(self: *Supervisor, id: u64, reason: Process.KillReason) void {
            assert(id != 0);
            const process = self.process_of_id(id) orelse {
                // Its place started another since: reaped.
                return log.debug("sidecar process 0x{x}: reaped already, its group " ++
                    "killed as it was", .{id});
            };
            switch (process.state) {
                .running => process.kill_group(self.os, reason),
                .exited, .stopped => log.debug("sidecar process 0x{x}: reaped already, its " ++
                    "group killed as it was", .{id}),
                // Never started: it has no id.
                .idle => unreachable,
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

        /// The process this supervisor started last with id `id`: the
        /// child it names, running or reaped. Null when its place has
        /// started another since, or no process had it. Pure: no
        /// syscall, testable without processes.
        pub fn process_of_id(self: *Supervisor, id: u64) ?*Process {
            assert(id != 0);
            for (self.processes) |*p| {
                if (p.id == id) {
                    assert(p.state != .idle);
                    return p;
                }
            }
            return null;
        }

        /// Start `process`, with an id drawn for it in its environment.
        fn process_spawn(self: *Supervisor, process: *Process) !void {
            assert(process.state == .idle or process.state == .exited);
            const id = self.process_id_draw();
            const env = self.env_of(process);
            try env_process_put(env, id);
            // New process group — kill(-pgid) kills the entire tree
            // (npx → node → tsx → handler). Prevents orphaned processes.
            const pid = try self.os.spawn(self.argv, env, self.allocator);
            process.spawned(pid, id);
        }

        /// An id for the next process: not 0, which is no process, and
        /// none another process of this supervisor's has, running or
        /// last started, so that a kill or a pairing by an id names one
        /// process only.
        fn process_id_draw(self: *Supervisor) u64 {
            for (0..id_draws_max) |_| {
                const id = self.os.id_draw();
                if (id == 0) continue;
                if (self.process_of_id(id) != null) continue;
                return id;
            }
            @panic("supervisor: every process id drawn was 0 or another process's");
        }

        fn invariants(self: *const Supervisor) void {
            for (self.processes, 0..) |*p, index| {
                p.invariants();
                if (p.id == 0) continue;
                for (self.processes[index + 1 ..]) |*other| assert(other.id != p.id);
            }
        }

        /// Per-process state. One sidecar child process.
        pub const Process = struct {
            /// The pid of the child last started, until it is reaped:
            /// while it is not, neither its pid nor the number of the
            /// group it leads can be another process's. Null before the
            /// first and once reaped.
            child: ?posix.pid_t,
            /// The id the child last started was given
            /// (`TIGERWEB_PROCESS`), which it says in READY and which
            /// the server asks its kill by; 0 before the first. Kept
            /// after its reap, until the next start: a kill asked by it
            /// then finds the process reaped, and signals nothing.
            id: u64,
            state: State,
            /// What the process is started for, every time: a process that
            /// exits is started again in the same role, so the counts of each
            /// stay as `Supervisor.init` set them.
            role: ProcessRole,
            /// The process group of the child last started: its pid
            /// (`pgid = 0` at spawn), while it is not reaped; 0 otherwise.
            /// A group is signalled only while this is set
            /// (`kill_group`, `reap_try`, `shutdown`).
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
                    .id = 0,
                    .state = .idle,
                    .role = role,
                    .group = 0,
                    .paired = false,
                    .kill_sent = false,
                    .restart_at = 0,
                    .restart_count = 0,
                };
            }

            pub fn invariants(self: *const Process) void {
                // Running exactly while its child is not reaped, and its
                // group is the child's own exactly then.
                assert((self.state == .running) == (self.child != null));
                if (self.child) |pid| {
                    assert(pid > 0);
                    assert(self.group == pid);
                } else {
                    assert(self.group == 0);
                }
                // An id from the first start on.
                if (self.state == .running) assert(self.id != 0);
                if (self.state == .exited) assert(self.id != 0);
                if (self.state == .idle) assert(self.id == 0);
            }

            /// The child `pid`, started with id `id` in its own group.
            fn spawned(self: *Process, pid: posix.pid_t, id: u64) void {
                assert(self.state == .idle or self.state == .exited);
                assert(self.child == null);
                assert(pid > 0);
                assert(id != 0);
                assert(id != self.id);
                log.info("spawned sidecar pid={d} role={s} process=0x{x}", .{
                    pid,
                    @tagName(self.role),
                    id,
                });
                self.child = pid;
                self.group = pid;
                self.id = id;
                self.state = .running;
                self.paired = false;
                self.kill_sent = false;
                self.invariants();
            }

            /// Pure state machine — no IO. Testable without real processes.
            /// Phase 1 (reap): child exited → schedule restart with backoff.
            /// Phase 2 (restart): backoff expired → spawn.
            /// No kill phase here: a sidecar exits on its own when its control
            /// connection closes (`packages/ts/src/sidecar.ts`), and one the
            /// server gave up on is killed by `kill_process`, outside `step`.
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
            /// or replaces it (`kill_process`), or every process is
            /// replaced (`restart`; the server asks those of the processes
            /// on its connections first, which `kill_process` carries out
            /// with this reason too). Only the first is logged as a
            /// warning.
            pub const KillReason = enum { server_asked, restart };

            /// Kill the process group this process started (SIGKILL; why, at
            /// `kill_process`), while its leader is not reaped, so that the
            /// group's number is still this process's. Its exit is reaped by
            /// `tick` and the process is started again after its backoff, as
            /// for any exit.
            pub fn kill_group(self: *Process, os: *OSType, reason: KillReason) void {
                assert(self.state == .running);
                assert(self.group > 0);
                assert(self.group == self.child.?);
                // Asked for, whatever comes of the signal: the exit that
                // follows is no failed start.
                self.kill_sent = true;
                if (!self.group_signal(os)) return;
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
            /// which starts what runs the handlers. Killed before the
            /// wait, while the child holds the group's number.
            pub fn shutdown(self: *Process, os: *OSType) void {
                if (self.state != .running) {
                    self.state = .stopped;
                    return;
                }
                const pid = self.child.?;
                log.info("shutting down sidecar pid={d}", .{pid});
                assert(pid == self.group);
                _ = self.group_signal(os);
                os.reap(pid);
                self.child = null;
                self.group = 0;
                self.state = .stopped;
                self.invariants();
            }

            // --- Private ---

            /// Reap the child if it has exited, in the order that keeps
            /// its group's number its own: its exit looked at without
            /// reaping it (`exit_peek`), its group killed while its
            /// zombie holds that number, then reaped. What it started and
            /// left in its group (a member that outlives its leader) is
            /// killed with it, so that no group runs on once no one can
            /// signal it with certainty. Whether it had exited.
            fn reap_try(self: *Process, os: *OSType) bool {
                assert(self.state == .running);
                const pid = self.child.?;
                assert(self.group == pid);
                if (!os.exit_peek(pid)) return false;
                _ = self.group_signal(os);
                os.reap(pid);
                self.child = null;
                self.group = 0;
                return true;
            }

            /// SIGKILL to this process's group, whose leader is not
            /// reaped. Whether a process received it: none did when
            /// every one in it had exited already.
            fn group_signal(self: *const Process, os: *OSType) bool {
                assert(self.state == .running);
                assert(self.group > 0);
                os.signal_group(self.group, posix.SIG.KILL) catch |err| switch (err) {
                    error.ProcessNotFound => {
                        log.debug("sidecar group={d}: already gone", .{self.group});
                        return false;
                    },
                    else => {
                        log.warn("sidecar group={d}: kill failed: {}", .{ self.group, err });
                        return false;
                    },
                };
                return true;
            }

            fn backoff_ticks(self: *const Process) u64 {
                // 2^9 = 512, the first power past the most.
                comptime assert(max_backoff_ticks < 1 << 9);
                comptime assert(max_backoff_ticks > 1 << 8);
                const shift: u6 = @intCast(@min(self.restart_count, 9));
                return @min(@as(u64, 1) << shift, max_backoff_ticks);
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

/// Put the id a sidecar process is started with into its environment:
/// `TIGERWEB_PROCESS`, the id in decimal, which the SDK says as READY's
/// `process` (`packages/ts/src/bin/tigerweb-sidecar.ts`). Written over the
/// last process's, at each start.
pub fn env_process_put(env: *std.process.EnvMap, id: u64) !void {
    assert(id != 0);
    var text_buffer: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buffer, "{d}", .{id}) catch unreachable;
    try env.put(env_process_name, text);
    if (constants.verify) assert(std.mem.eql(u8, env.get(env_process_name).?, text));
}

/// The name of the environment variable that carries a sidecar's id.
pub const env_process_name = "TIGERWEB_PROCESS";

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

test "process_of_id: the process last started with the id, running or reaped, and only it" {
    var processes = [_]SupervisorOS.Process{
        SupervisorOS.Process.init_running(),
        SupervisorOS.Process.init(.worker),
        SupervisorOS.Process.init(.worker),
        SupervisorOS.Process.init(.worker),
    };
    processes[0].id = 0x41;
    processes[1].state = .running;
    processes[1].id = 0x42;
    // Reaped, and not started again yet: a kill asked by its id finds
    // it, and signals nothing.
    processes[2].state = .exited;
    processes[2].id = 0x43;
    var supervisor: SupervisorOS = .{
        .os = undefined,
        .processes = &processes,
        .argv = &.{"sidecar"},
        .env_requests = undefined,
        .env_workers = undefined,
        .allocator = std.testing.allocator,
    };
    try std.testing.expectEqual(&processes[0], supervisor.process_of_id(0x41).?);
    try std.testing.expectEqual(&processes[1], supervisor.process_of_id(0x42).?);
    try std.testing.expectEqual(&processes[2], supervisor.process_of_id(0x43).?);
    // An id no process of this supervisor's was last started with: one
    // whose place started another since, or one never given.
    const none: ?*SupervisorOS.Process = null;
    try std.testing.expectEqual(none, supervisor.process_of_id(0x44));
    try std.testing.expectEqual(none, supervisor.process_of_id(1));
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

    // The kill of its group (`kill_group`) is reaped as any exit.
    try std.testing.expectEqual(SupervisorOS.Process.Action.none, p.step(200, true));
    try std.testing.expectEqual(SupervisorOS.Process.State.exited, p.state);
    try std.testing.expectEqual(@as(u64, 201), p.restart_at);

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
/// signal is recorded, so that a test can see who a kill reached. A
/// group is signalled only while its leader is a child of the
/// supervisor's that it has not reaped: asserted, as `sim_os.zig`
/// checks it under the fuzzer.
const OSTest = struct {
    processes: [processes_max]Entry = undefined,
    processes_count: u8 = 0,
    signals: [signals_max]Signal = undefined,
    signals_count: u8 = 0,
    pid_next: posix.pid_t = 100,
    id_next: u64 = 0x51_00,
    /// The environment each child was started with said its id.
    children_wait_ensured: bool = false,

    const processes_max = 16;
    const signals_max = 16;

    const Entry = struct {
        pid: posix.pid_t,
        group: posix.pid_t,
        /// Started by the supervisor, with this id in its environment;
        /// 0 for a process it did not start.
        id: u64,
        exited: bool,
        reaped: bool,
    };

    const Signal = struct { group: posix.pid_t, signal: u8 };

    fn children_wait_ensure(os: *OSTest) void {
        os.children_wait_ensured = true;
    }

    fn spawn(
        os: *OSTest,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !posix.pid_t {
        assert(argv.len > 0);
        assert(os.children_wait_ensured);
        _ = allocator;
        const id = std.fmt.parseInt(u64, env.get(env_process_name).?, 10) catch unreachable;
        const pid = os.pid_next;
        os.pid_next += 1;
        os.add(pid, pid, id);
        return pid;
    }

    /// A process outside the supervisor's children: a descendant of one
    /// of them (in its group), or a stranger (a group of its own).
    fn add(os: *OSTest, pid: posix.pid_t, group: posix.pid_t, id: u64) void {
        assert(os.processes_count < processes_max);
        os.processes[os.processes_count] = .{
            .pid = pid,
            .group = group,
            .id = id,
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

    fn child(os: *OSTest, pid: posix.pid_t) *Entry {
        const process = os.entry(pid).?;
        assert(process.id != 0);
        return process;
    }

    fn exit_peek(os: *OSTest, pid: posix.pid_t) bool {
        return os.child(pid).exited;
    }

    fn reap(os: *OSTest, pid: posix.pid_t) void {
        const process = os.child(pid);
        assert(process.exited);
        process.reaped = true;
    }

    fn signal_group(os: *OSTest, group: posix.pid_t, signal: u8) posix.KillError!void {
        // The leader is a child the supervisor has not reaped: the
        // group's number is its own.
        assert(os.child(group).group == group);
        var reached = false;
        for (os.processes[0..os.processes_count]) |*process| {
            if (process.exited or process.group != group) continue;
            reached = true;
            if (signal == posix.SIG.KILL) process.exited = true;
        }
        if (!reached) return error.ProcessNotFound;
        assert(os.signals_count < signals_max);
        os.signals[os.signals_count] = .{ .group = group, .signal = signal };
        os.signals_count += 1;
    }

    fn id_draw(os: *OSTest) u64 {
        os.id_next += 1;
        return os.id_next;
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
        try std.testing.expectEqual(@as(u64, 0x51_01) + index, process.id);
    }
    return supervisor;
}

test "spawn: each process started with an id of its own, in its environment" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    for (supervisor.processes) |*process| {
        try std.testing.expectEqual(process.id, os.child(process.child.?).id);
    }
    // Started again: another id, never one a process had.
    const process = &supervisor.processes[1];
    const id_before = process.id;
    supervisor.kill_process(process.id, .server_asked);
    supervisor.tick(1);
    supervisor.tick(process.restart_at);
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.running, process.state);
    try std.testing.expect(process.id != id_before);
    try std.testing.expectEqual(process.id, os.child(process.child.?).id);
    const none: ?*SupervisorType(OSTest).Process = null;
    try std.testing.expectEqual(none, supervisor.process_of_id(id_before));

    // An id drawn that another process has is drawn again.
    os.id_next = supervisor.processes[0].id - 1;
    supervisor.kill_process(process.id, .server_asked);
    supervisor.tick(10);
    supervisor.tick(process.restart_at);
    try std.testing.expectEqual(supervisor.processes[0].id + 1, process.id);
}

test "kill_process: the group of the process with that id, reaped and started again" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    // What the worker started (`npx` starts `node`), in its group.
    const process = &supervisor.processes[1];
    os.add(150, 101, 0);
    supervisor.kill_process(process.id, .server_asked);
    try std.testing.expectEqual(@as(u8, 1), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, 101), os.signals[0].group);
    try std.testing.expectEqual(posix.SIG.KILL, os.signals[0].signal);
    try std.testing.expect(os.entry(150).?.exited);
    try std.testing.expect(process.kill_sent);

    supervisor.tick(1);
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.exited, process.state);
    try std.testing.expectEqual(@as(?posix.pid_t, null), process.child);
    try std.testing.expectEqual(@as(posix.pid_t, 0), process.group);
    // Reaped: what was killed is not counted as a start that failed.
    try std.testing.expectEqual(@as(u32, 0), process.restart_count);
    supervisor.tick(process.restart_at);
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.running, process.state);
    try std.testing.expectEqual(ProcessRole.worker, process.role);
    // The other processes were not reached.
    try std.testing.expect(!os.entry(100).?.exited);
    try std.testing.expect(!os.entry(102).?.exited);
}

test "kill_process: an id reaped already, or replaced, or never given: nothing is signalled" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    // Exited by itself, and reaped: its group was killed as it was.
    const process = &supervisor.processes[2];
    const id = process.id;
    os.child(process.child.?).exited = true;
    supervisor.tick(5);
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.exited, process.state);
    // Nothing was left in it to reach.
    try std.testing.expectEqual(@as(u8, 0), os.signals_count);
    supervisor.kill_process(id, .server_asked);
    try std.testing.expectEqual(@as(u8, 0), os.signals_count);

    // Started again: the old id names nothing.
    supervisor.tick(process.restart_at);
    try std.testing.expect(process.id != id);
    supervisor.kill_process(id, .server_asked);
    // Never given.
    supervisor.kill_process(0x9999, .server_asked);
    try std.testing.expectEqual(@as(u8, 0), os.signals_count);
    for (supervisor.processes) |*each| {
        try std.testing.expect(!os.child(each.child.?).exited);
    }
}

test "reap: the group is killed before its leader is reaped, a member that outlives it too" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    // The leader exits, and what it started runs on in its group.
    const process = &supervisor.processes[0];
    os.add(160, 100, 0);
    os.child(100).exited = true;
    // `OSTest.signal_group` asserts the leader unreaped when signalled.
    supervisor.tick(3);
    try std.testing.expectEqual(@as(u8, 1), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, 100), os.signals[0].group);
    try std.testing.expect(os.entry(160).?.exited);
    try std.testing.expectEqual(@as(?*OSTest.Entry, null), os.entry(100));
    try std.testing.expectEqual(SupervisorType(OSTest).Process.State.exited, process.state);
    try std.testing.expectEqual(@as(posix.pid_t, 0), process.group);
    // Exited before it paired, unasked: a start that failed.
    try std.testing.expectEqual(@as(u32, 1), process.restart_count);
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
        try std.testing.expectEqual(group, signal.group);
        try std.testing.expectEqual(posix.SIG.KILL, signal.signal);
    }
    for (supervisor.processes) |*process| {
        try std.testing.expectEqual(SupervisorType(OSTest).Process.State.stopped, process.state);
        try std.testing.expectEqual(@as(?posix.pid_t, null), process.child);
        try std.testing.expectEqual(@as(posix.pid_t, 0), process.group);
    }
}

test "notify_paired: the process with the id, and only it" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    for (supervisor.processes) |*process| process.restart_count = 3;
    supervisor.notify_paired(supervisor.processes[1].id);
    try std.testing.expect(supervisor.processes[1].paired);
    try std.testing.expectEqual(@as(u32, 0), supervisor.processes[1].restart_count);
    for ([_]usize{ 0, 2 }) |index| {
        try std.testing.expect(!supervisor.processes[index].paired);
        try std.testing.expectEqual(@as(u32, 3), supervisor.processes[index].restart_count);
    }
    // An id never given: nothing.
    supervisor.notify_paired(0x9999);
    try std.testing.expect(!supervisor.processes[0].paired);
    try std.testing.expect(!supervisor.processes[2].paired);
    try std.testing.expectEqual(@as(u8, 0), os.signals_count);

    // A new child of the process has not paired yet, and the old id,
    // told late, reaches it not.
    const process = &supervisor.processes[1];
    const id_old = process.id;
    process.kill_group(&os, .server_asked);
    supervisor.tick(1);
    supervisor.tick(process.restart_at);
    supervisor.notify_paired(id_old);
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
    os.child(failing.child.?).exited = true;
    supervisor.tick(10);
    try std.testing.expectEqual(Process.State.exited, failing.state);
    try std.testing.expectEqual(@as(u32, 1), failing.restart_count);
    // The reap killed its group, and nothing was left in it.
    try std.testing.expectEqual(@as(u8, 0), os.signals_count);
    failing.restart_count = 8;
    failing.restart_at = 10 + 256;
    supervisor.notify_paired(supervisor.processes[0].id);
    supervisor.kill_process(supervisor.processes[0].id, .server_asked);
    try std.testing.expectEqual(@as(u8, 1), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, 100), os.signals[0].group);

    supervisor.restart(20);
    // Killed: the one still starting. Not again: the one the server's
    // kill reached. The exited one is signalled nothing.
    try std.testing.expectEqual(@as(u8, 2), os.signals_count);
    try std.testing.expectEqual(@as(posix.pid_t, 101), os.signals[1].group);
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

test "env_process_put: the id in decimal, written over the last" {
    var env = std.process.EnvMap.init(std.testing.allocator);
    defer env.deinit();

    try env_process_put(&env, 1);
    try std.testing.expectEqualStrings("1", env.get(env_process_name).?);
    try env_process_put(&env, std.math.maxInt(u64));
    try std.testing.expectEqualStrings("18446744073709551615", env.get(env_process_name).?);
}

test "OS: a child's exit looked at without reaping it, then reaped; its group killed before" {
    // On each system a server runs on: waitid with `WNOWAIT`, the
    // siginfo it fills, and a group with only a zombie in it, as they
    // are, not as their manual pages say.
    switch (builtin.target.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    var os: OS = .{};
    os.children_wait_ensure();
    var env = try std.process.getEnvMap(std.testing.allocator);
    defer env.deinit();

    const pid = try os.spawn(&.{ "sh", "-c", "exit 0" }, &env, std.testing.allocator);
    for (0..1_000) |_| {
        if (os.exit_peek(pid)) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    // Looked at, not reaped: looked at again, it is still there.
    try std.testing.expect(os.exit_peek(pid));
    // The zombie holds the group's number: a group with only it in it
    // is signalled with no error, or none is reached.
    os.signal_group(pid, posix.SIG.KILL) catch |err| {
        try std.testing.expectEqual(error.ProcessNotFound, err);
    };
    os.reap(pid);
}
