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
//! reaped, and to that child (`Process.kill_group`, `Process.reap_try`),
//! or to the watcher the supervisor started beside it (`OS.reap`), and
//! to nothing else; no pid read from anywhere is ever a target. Each child is given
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
//! start that fails at once does not spin. Why it failed is said once,
//! not once for each start: when it changes, and once a minute in a line
//! (`Supervisor.failure_say`; `start_failure.zig`, how the process tells
//! it).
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

const stdx = @import("stdx");

const protocol = @import("protocol.zig");
const constants = @import("constants.zig");
const start_failure = @import("start_failure.zig");
const ProcessRole = protocol.ProcessRole;

const log = std.log.scoped(.supervisor);

/// A process an OS started: its pid, and what the OS keeps to learn how
/// it ended and to reap what it forked for it (`OS.Link`; nothing,
/// `void`, in a test's table of processes).
pub fn StartedType(comptime Link: type) type {
    return struct { pid: posix.pid_t, link: Link };
}

/// How a started command ended, as the supervisor learns it at the reap
/// (`OS.reap`): logged with its command when it exited before it paired
/// (`Supervisor.exit_log`).
pub const Exit = union(enum) {
    /// It could not be executed: execvp's errno.
    exec_failed: u32,
    /// It exited, with this status.
    exited: u8,
    /// A signal ended it.
    signalled: u8,
    /// No word of it: a test's table of processes, which keeps none.
    unreported,

    pub fn format(
        exit: Exit,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;
        _ = options;
        switch (exit) {
            .exec_failed => |errno| {
                const name = if (std.math.cast(u16, errno)) |value|
                    std.enums.tagName(posix.E, @enumFromInt(value))
                else
                    null;
                try writer.print("could not be executed: {s} (errno {d})", .{
                    name orelse "unknown",
                    errno,
                });
            },
            .exited => |status| try writer.print("exited with status {d}", .{status}),
            .signalled => |signal| try writer.print("was ended by signal {d}", .{signal}),
            .unreported => try writer.writeAll("was killed with its group"),
        }
    }
};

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

    /// What the server keeps of a process it started (`spawn`), to learn
    /// how it ended and to reap everything it forked for it.
    pub const Link = struct {
        /// The server's end of a socket pair, close-on-exec, whose other
        /// end the watcher holds (and the command, until its exec). The
        /// server never writes on it. The watcher reads its closing as
        /// the server's death; the command writes on it execvp's errno
        /// when it cannot be executed (`Report`), which `reap` reads.
        socket: posix.fd_t,
        /// The watcher: the server's second child for this process, in
        /// the command's group (`watcher_run`). Reaped with the command
        /// (`reap`), and looked at alone (`watcher_exit_peek`).
        watcher: posix.pid_t,
    };
    pub const link_none: Link = .{ .socket = -1, .watcher = 0 };
    pub const Started = StartedType(Link);

    /// Start `argv` in `env` as the server's own child: the child is the
    /// leader of a process group of its own and executes the command
    /// itself, so the process the server waits for (`reap`) is the
    /// command, and a command started with no wrapper around it (a
    /// start line that `exec`s) is the process that maps the shared
    /// memory and connects. A kill of the group takes the whole tree
    /// (the command, what it started, and the watcher). The command has
    /// no input, the server's output and error, and none of its other
    /// descriptors. The command's pid, which is the group's number, and
    /// the link (`Link`).
    ///
    /// Why a watcher: the server has no shutdown procedure, it is
    /// killed, and nothing of it runs after a SIGKILL, so what it
    /// started must see the death by itself. A process that has not
    /// connected yet (still loading its handlers, or a command that
    /// never connects) has no closed socket to see it by. It lived on,
    /// held the server's output open, and, when it was the SDK's,
    /// connected later to whichever server next listened on the
    /// socket's path. So the server forks, beside the command, a
    /// watcher, which joins the command's group and holds the other end
    /// of a socket pair whose first end only the server holds: the
    /// kernel closes that end at the server's death, however it dies.
    /// The watcher waits on its end and on the command at once (a pidfd
    /// on Linux, kqueue on macOS), and at either (the server's end
    /// closed, the command exited) kills the group (SIGKILL), itself
    /// with it: what the command left in the group goes too, even when
    /// the server dies before it reaps the command.
    ///
    /// Why the command is the server's child, and not a guard around it
    /// (the server's child, with the command below it, as it was at
    /// first): the server's reap is `waitpid` on its own child, the one
    /// process whose death it proves. A slot of shared memory whose
    /// process ended is given out again only at that reap, so the
    /// reaped process must be the one that maps the region. Under a
    /// guard it was not: a SIGKILL of the group reaches the guard and
    /// the command at once, and the guard's reap says nothing of the
    /// command, which may still run on another processor
    /// (`docs/internal/decision-sidecar-fault-model.md`, "The process
    /// the server reaps is the command").
    ///
    /// Why the watcher is the server's child too, and not the
    /// command's: everything the server forks, it reaps. A watcher the
    /// command forked was reparented, at the command's exit, to the pid
    /// namespace's reaper: when that is the server itself (PID 1, as in
    /// a container whose `CMD` execs it), nothing ever reaped it, and
    /// each restart of a process left one zombie. And a watcher that is
    /// the server's child is seen when it ends alone (`reap_try`: the
    /// group is killed then, so no command runs unwatched); the command
    /// has no child it did not start.
    ///
    /// The order, so that no command runs unwatched: the server forks
    /// the command, which makes its group and waits, before its exec,
    /// for a byte on a pipe; opens a pidfd of it (Linux: the command is
    /// its child, not reaped, so the pidfd is the command's and no
    /// other's); forks the watcher, which joins the command's group,
    /// arms itself (its end of the link, the pidfd or the kqueue
    /// filters) and only then writes that byte. The server holds no
    /// end of the pipe after it forked the watcher: a watcher that
    /// cannot join the group, or a server that dies before the watcher
    /// is forked, leaves the pipe closed with no byte in it, and the
    /// command exits before its exec. The server waits for neither.
    ///
    /// `PR_SET_PDEATHSIG`, which the watcher replaces, reached only the
    /// process it was set in: what that process started (`sh -c 'sleep
    /// 3000' &`) lived on after a SIGKILL of the server.
    ///
    /// The limits: a descendant that leaves the group (`setsid`,
    /// `setpgid`: a daemon) is reached by no kill of the group, the
    /// watcher's nor the server's: it left its parent's lifetime on
    /// purpose. The command itself is killed by its pid too
    /// (`signal_group`). A process the command started that outlives it
    /// is reparented to the namespace's reaper, not to the server: when
    /// the server is PID 1 its zombie is not reaped (a start line that
    /// execs `node` starts none).
    ///
    /// Between the fork and the exec, in the command and in the
    /// watcher, only async-signal-safe libc calls are made: no
    /// allocation (all is built before the fork), no logging, no lock,
    /// and every exit is `_exit`, which runs no atexit handler and
    /// flushes nothing of the server's (`posix.exit` is libc's `exit` in
    /// a binary that links libc, as the server does for SQLite).
    ///
    /// Not `std.process.Child` (TB's LoggedProcess uses it): it has no
    /// place for a call between the fork and the exec.
    ///
    /// The cost: two pids for each process; the watcher is a fork of
    /// the server that does not exec, so it shares the server's memory
    /// copy-on-write while it lives; and one more `waitid` for each
    /// process at each tick (`watcher_exit_peek`).
    pub fn spawn(
        os: *OS,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !Started {
        _ = os;
        assert(argv.len > 0);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const argv_z = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, argv_z) |argument, *argument_z| argument_z.* = try arena.dupeZ(u8, argument);
        const env_z = try std.process.createNullDelimitedEnvMap(arena, env);

        var link_pair: [2]posix.fd_t = undefined;
        try link_pair_open(&link_pair);
        // The watcher's end, and the command's until its exec: never the
        // server's to keep.
        defer posix.close(link_pair[1]);
        errdefer posix.close(link_pair[0]);

        // The command reads, the watcher writes: `start_pipe[0]`, then
        // `start_pipe[1]`.
        var start_pipe: [2]posix.fd_t = undefined;
        try start_pipe_open(&start_pipe);
        var start_pipe_open_count: u8 = 2;
        defer for (start_pipe[2 - start_pipe_open_count ..]) |fd| posix.close(fd);

        const command = try posix.fork();
        if (command == 0) command_run(argv_z, env_z, link_pair[1], link_pair[0], start_pipe);
        assert(command > 0);
        // In the parent too, so that the group is there before anything
        // here signals it, or the watcher joins it; the command's own
        // call may not have run yet. Refused only when the command has
        // exited already (it calls nothing before, so not for want of a
        // group).
        posix.setpgid(command, command) catch {};
        // From here a failure leaves no command behind: it waits for its
        // start, and is killed and reaped.
        errdefer {
            posix.kill(command, posix.SIG.KILL) catch {};
            _ = posix.waitpid(command, 0);
        }
        // The command's end: the watcher gets no copy.
        posix.close(start_pipe[0]);
        start_pipe_open_count = 1;

        const pidfd = try command_pidfd_open(command);
        defer if (pidfd >= 0) posix.close(pidfd);

        const watcher = try posix.fork();
        if (watcher == 0) watcher_run(command, link_pair[1], link_pair[0], start_pipe[1], pidfd);
        assert(watcher > 0);
        assert(watcher != command);
        // As for the command: in its group before anything signals it.
        // Refused only when it has exited already.
        posix.setpgid(watcher, command) catch {};
        return .{ .pid = command, .link = .{ .socket = link_pair[0], .watcher = watcher } };
    }

    /// A pidfd of the command (Linux 5.3; the `close_range` the command
    /// calls needs 5.9 already), opened while it is the server's child
    /// and not reaped: no other process can have its pid. -1 on macOS,
    /// whose watcher names the command to kqueue by its pid, which its
    /// group (the watcher is in it) keeps from being anyone else's.
    fn command_pidfd_open(command: posix.pid_t) !posix.fd_t {
        if (builtin.os.tag != .linux) return -1;
        const linux = std.os.linux;
        const result = linux.pidfd_open(command, 0);
        switch (linux.E.init(result)) {
            .SUCCESS => {},
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOMEM => return error.SystemResources,
            else => |errno| return stdx.unexpected_errno("pidfd_open", errno),
        }
        const pidfd: posix.fd_t = @intCast(result);
        assert(pidfd >= 0);
        return pidfd;
    }

    /// A socket pair, both ends close-on-exec (set apart from the
    /// socket call: macOS has no `SOCK_CLOEXEC`; the server forks from
    /// its one thread, so no exec runs between the two).
    fn link_pair_open(pair: *[2]posix.fd_t) !void {
        const result = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, pair);
        switch (posix.errno(result)) {
            .SUCCESS => {},
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |errno| return stdx.unexpected_errno("socketpair", errno),
        }
        assert(pair[0] >= 0);
        assert(pair[1] >= 0);
        assert(pair[0] != pair[1]);
        errdefer for (pair) |fd| posix.close(fd);
        for (pair) |fd| _ = try posix.fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
    }

    /// The pipe the watcher tells the command to execute on, both ends
    /// close-on-exec (set apart, as for the link: macOS has no `pipe2`).
    fn start_pipe_open(pipe: *[2]posix.fd_t) !void {
        if (std.c.pipe(pipe) != 0) switch (posix.errno(@as(c_int, -1))) {
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            else => |errno| return stdx.unexpected_errno("pipe", errno),
        };
        assert(pipe[0] >= 0);
        assert(pipe[1] >= 0);
        assert(pipe[0] != pipe[1]);
        errdefer for (pipe) |fd| posix.close(fd);
        for (pipe) |fd| _ = try posix.fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
    }

    /// What the command writes on the link when it cannot be executed:
    /// 8 bytes, one write, which a stream socket delivers whole. Nothing
    /// else writes on it: the command after its exec does not hold it,
    /// and the watcher only reads its closing.
    pub const Report = extern struct {
        kind: u32,
        value: u32,

        pub const Kind = enum(u32) {
            /// `value`: execvp's errno. The command exits with 127
            /// after it.
            exec_failed = 1,
        };

        comptime {
            assert(@sizeOf(Report) == 8);
            assert(stdx.no_padding(Report));
        }
    };

    /// The descriptors the command until its exec, and the watcher,
    /// hold what they keep at: the first after input, output and error,
    /// so that everything above is closed with one call. The command
    /// holds its end of the link and its end of the start pipe; the
    /// watcher its end of the link and the pidfd.
    const child_link_fd: posix.fd_t = 3;
    const command_start_fd: posix.fd_t = 4;
    const watcher_pidfd_fd: posix.fd_t = 4;
    /// Above every descriptor a child keeps: where each is copied first,
    /// so that no copy to its place writes over another it keeps.
    const child_fds_above: posix.fd_t = 5;

    /// The server's first child, until its exec: the command. Never
    /// returns.
    fn command_run(
        argv_z: [:null]const ?[*:0]const u8,
        env_z: [:null]const ?[*:0]const u8,
        link: posix.fd_t,
        link_server: posix.fd_t,
        start_pipe: [2]posix.fd_t,
    ) noreturn {
        // Its own group, which it leads: the command, the watcher and
        // all the command starts are in it.
        if (std.c.setpgid(0, 0) != 0) child_exit();
        // The pipe's writer is the watcher's: one held here would keep
        // the pipe open, and the command would wait on it for ever.
        _ = std.c.close(start_pipe[1]);
        // The server's end, which only the server may hold.
        _ = std.c.close(link_server);
        // A copy made by dup2 is not close-on-exec, and both must close
        // at the exec: each is set again.
        fd_place(&.{ link, start_pipe[0] }, &.{ child_link_fd, command_start_fd });
        for ([_]posix.fd_t{ child_link_fd, command_start_fd }) |fd| {
            if (std.c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0) child_exit();
        }
        // Nothing of the server's but its output: every descriptor above
        // the two is closed here, whatever opened it and with whatever
        // flags (the listening sockets, the database, the log, the ring,
        // the links of the other children), so that none is inherited by
        // a flag forgotten at an open. Close-on-exec on each open is the
        // second lock, and the only one where there is no `close_range`
        // (macOS).
        fds_above_close(command_start_fd + 1);
        const input = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
        if (input < 0) child_exit();
        if (input != posix.STDIN_FILENO) {
            if (std.c.dup2(input, posix.STDIN_FILENO) < 0) child_exit();
            _ = std.c.close(input);
        }
        // Executed only once its watcher is in its group and watching
        // (`spawn`): its byte. The pipe closed with none in it is a
        // watcher that could not watch, or a server that died before it
        // forked one: no command runs unwatched.
        var byte: u8 = 0;
        while (true) {
            const count = std.c.read(command_start_fd, @ptrCast(&byte), 1);
            if (count == 1) break;
            if (count < 0 and posix.errno(@as(c_int, -1)) == .INTR) continue;
            child_exit();
        }
        command_exec(argv_z, env_z);
    }

    /// The command, in the server's child: executed, or its errno told
    /// on the link. Never returns.
    fn command_exec(
        argv_z: [:null]const ?[*:0]const u8,
        env_z: [:null]const ?[*:0]const u8,
    ) noreturn {
        // execvp gives the new image `environ`, and searches the `PATH`
        // there (the server's own, `env` is built from it). Not Zig's
        // `execvpeZ`: it returns an error set, and the errno is lost.
        std.c.environ = @constCast(@ptrCast(env_z.ptr));
        _ = execvp(argv_z[0].?, argv_z.ptr);
        const report: Report = .{
            .kind = @intFromEnum(Report.Kind.exec_failed),
            .value = @intFromEnum(posix.errno(@as(c_int, -1))),
        };
        _ = std.c.write(child_link_fd, std.mem.asBytes(&report), @sizeOf(Report));
        child_exit();
    }

    /// The watcher, the server's second child: joins the command's
    /// group, arms itself, tells the command to execute, then waits for
    /// the server's end of the link to close or for the command to
    /// exit, whichever is first, and kills the group. Never returns.
    fn watcher_run(
        command: posix.pid_t,
        link: posix.fd_t,
        link_server: posix.fd_t,
        start_writer: posix.fd_t,
        pidfd: posix.fd_t,
    ) noreturn {
        // In the command's group, or nothing: a watcher outside it would
        // kill the server's own group (`group_kill`). Refused only when
        // the command is gone and reaped; its pipe then closes with no
        // byte, and the server sees the watcher end.
        if (std.c.setpgid(0, command) != 0) child_exit();
        if (getpgrp() != command) child_exit();
        // The server's end, which only the server may hold: held here,
        // the server's death would not close it.
        _ = std.c.close(link_server);
        switch (builtin.os.tag) {
            .linux => {
                const start_at = std.c.fcntl(start_writer, posix.F.DUPFD, child_fds_above);
                if (start_at < 0) child_exit();
                fd_place(&.{ link, pidfd }, &.{ child_link_fd, watcher_pidfd_fd });
                // Armed: its end of the link, and the pidfd, which is the
                // command's (opened by the server before the command
                // could be reaped). An event from here on is kept for
                // the poll.
                command_start(start_at);
                // Nothing of the server's is held while it watches, but
                // its output.
                fds_above_close(watcher_pidfd_fd + 1);
                watcher_wait_linux();
            },
            .macos, .ios, .tvos, .watchos, .visionos => {
                assert(pidfd == -1);
                fd_place(&.{link}, &.{child_link_fd});
                const queue = watcher_kqueue_arm(command) orelse group_kill();
                command_start(start_writer);
                watcher_wait_kqueue(queue);
            },
            else => comptime unreachable,
        }
        group_kill();
    }

    /// Tell the command to execute: its byte on the start pipe, whose
    /// writer is then closed. A command gone already reads nothing
    /// (the server ignores SIGPIPE, and so the watcher does).
    fn command_start(start_writer: posix.fd_t) void {
        const byte: u8 = 1;
        _ = std.c.write(start_writer, @ptrCast(&byte), 1);
        _ = std.c.close(start_writer);
    }

    /// Wait for the command's exit, or the server's end closing (the
    /// server never writes on it: whatever the poll says of it is its
    /// end gone), on Linux: the pidfd the server opened.
    fn watcher_wait_linux() void {
        var fds = [2]posix.pollfd{
            .{ .fd = child_link_fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = watcher_pidfd_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        // Ends by a return; only a signal's interruption goes round.
        while (true) {
            if (std.c.poll(&fds, fds.len, -1) < 0) {
                if (posix.errno(@as(c_int, -1)) == .INTR) continue;
                return;
            }
            if (fds[0].revents != 0 or fds[1].revents != 0) return;
        }
    }

    /// The watcher's kqueue on macOS: a read filter on its end of the
    /// link and a process filter on the command, which is named by its
    /// pid: the command's group, which the watcher is in, keeps the pid
    /// from being another's. Null when a filter could not be added: a
    /// command that exited already is `ESRCH`, and either way the group
    /// is killed. Not tested on macOS: it is compiled for it (`zig build
    /// -Dtarget=aarch64-macos`).
    fn watcher_kqueue_arm(command: posix.pid_t) ?posix.fd_t {
        const queue = std.c.kqueue();
        if (queue < 0) return null;
        const flags = std.c.EV.ADD | std.c.EV.RECEIPT;
        const changes = [2]std.c.Kevent{
            .{
                .ident = child_link_fd,
                .filter = std.c.EVFILT.READ,
                .flags = flags,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            },
            .{
                .ident = @intCast(command),
                .filter = std.c.EVFILT.PROC,
                .flags = flags,
                .fflags = std.c.NOTE.EXIT,
                .data = 0,
                .udata = 0,
            },
        };
        var events: [2]std.c.Kevent = undefined;
        // With `EV_RECEIPT` each change is answered with its error, 0
        // when it was added.
        if (std.c.kevent(queue, &changes, changes.len, &events, events.len, null) != 2) {
            return null;
        }
        for (events) |event| {
            if (event.data != 0) return null;
        }
        return queue;
    }

    /// `watcher_wait_linux`, on macOS: the kqueue armed.
    fn watcher_wait_kqueue(queue: posix.fd_t) void {
        var events: [2]std.c.Kevent = undefined;
        while (true) {
            const count = std.c.kevent(queue, &[0]std.c.Kevent{}, 0, &events, events.len, null);
            if (count < 0) {
                if (posix.errno(@as(c_int, -1)) == .INTR) continue;
                return;
            }
            if (count > 0) return;
        }
    }

    /// Put each of `from` at its place in `to`, in a child before its
    /// exec, or in the watcher. Each is copied above every place first,
    /// so that a descriptor already at another's place is not written
    /// over before it is copied. The originals are left open: the
    /// caller closes what is above the places (`fds_above_close`), or,
    /// where it cannot, they are close-on-exec.
    fn fd_place(from: []const posix.fd_t, to: []const posix.fd_t) void {
        assert(from.len == to.len);
        assert(from.len <= 2);
        var above: [2]posix.fd_t = undefined;
        for (from, 0..) |fd, index| {
            assert(to[index] < child_fds_above);
            above[index] = std.c.fcntl(fd, posix.F.DUPFD, child_fds_above);
            if (above[index] < 0) child_exit();
        }
        for (to, 0..) |fd, index| {
            if (std.c.dup2(above[index], fd) < 0) child_exit();
            _ = std.c.close(above[index]);
        }
    }

    /// Close every descriptor from `first` up, in a child: `close_range`
    /// on Linux (5.9; an older kernel refuses the call, and the process
    /// is not started without it: no wrapper in this compiler's
    /// library). Nothing on macOS, where close-on-exec on each open is
    /// the only lock for the command, and the watcher, which does not
    /// exec, holds what the server held: so a watcher holds the server's
    /// ends of the links of the processes started before it, and at
    /// the server's death the watchers end newest first, each as the
    /// last one started before it ends.
    fn fds_above_close(first: posix.fd_t) void {
        assert(first > 2);
        if (builtin.os.tag != .linux) return;
        const linux = std.os.linux;
        const closed = linux.syscall3(.close_range, @intCast(first), std.math.maxInt(u32), 0);
        if (linux.E.init(closed) != .SUCCESS) child_exit();
    }

    /// SIGKILL to the watcher's own group, the command's: the command,
    /// all it left in the group, and the watcher. Never returns.
    fn group_kill() noreturn {
        // Pair: the watcher checked its group is the command's
        // (`watcher_run`) before anything here could kill it.
        _ = std.c.kill(0, posix.SIG.KILL);
        // Never refused for the caller's own group.
        child_exit();
    }

    /// The exit of a forked child that did not exec: `_exit`, never
    /// libc's `exit` (atexit handlers and stdio buffers are the
    /// server's).
    fn child_exit() noreturn {
        std.c._exit(127);
    }

    /// getpgrp(2), which the standard library does not declare.
    extern "c" fn getpgrp() posix.pid_t;

    /// execvp(3), which the standard library does not declare.
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

    /// Whether the child `pid` has exited, without reaping it
    /// (waitid(2), `WEXITED | WNOHANG | WNOWAIT`): until it is reaped,
    /// its zombie keeps its pid, and the number of the group it leads,
    /// from being anyone else's.
    pub fn exit_peek(os: *OS, pid: posix.pid_t) bool {
        _ = os;
        return child_exited(pid);
    }

    /// Whether the watcher of the command `pid` has exited while the
    /// command runs: killed alone (the OOM killer picks a fork of the
    /// server, which holds its resident memory). Looked at as the
    /// command is (`exit_peek`), and not reaped: its zombie is reaped
    /// with the command (`reap`).
    pub fn watcher_exit_peek(os: *OS, pid: posix.pid_t, link: Link) bool {
        _ = os;
        assert(pid > 0);
        assert(link.watcher > 0);
        assert(link.watcher != pid);
        return child_exited(link.watcher);
    }

    fn child_exited(pid: posix.pid_t) bool {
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

    /// Reap the child `pid`, the command itself, which has exited
    /// (`exit_peek`) or been killed, and its watcher: waitpid(2), which
    /// returns when a child has exited, every thread of it. The watcher
    /// first, killed by its pid (it is the server's child, not reaped:
    /// the pid is its own), so that the wait for it is bounded whatever
    /// it was doing. How the command ended is its status, or execvp's
    /// errno when it could not be executed, from the report on its
    /// link, which is closed. Its one writer, the command before its
    /// exec, is gone by then.
    pub fn reap(os: *OS, pid: posix.pid_t, link: Link) Exit {
        _ = os;
        assert(pid > 0);
        assert(link.socket >= 0);
        assert(link.watcher > 0);
        assert(link.watcher != pid);
        posix.kill(link.watcher, posix.SIG.KILL) catch {};
        const watcher = posix.waitpid(link.watcher, 0);
        assert(watcher.pid == link.watcher);
        const result = posix.waitpid(pid, 0);
        assert(result.pid == pid);
        defer posix.close(link.socket);

        var report: Report = undefined;
        const report_bytes = std.mem.asBytes(&report);
        const size = posix.recv(link.socket, report_bytes, message_dont_wait) catch |err|
            switch (err) {
                error.WouldBlock => 0,
                else => std.debug.panic("supervisor: the link of {d}: {}", .{ pid, err }),
            };
        if (size > 0) assert(size == @sizeOf(Report));
        return exit_of(result.status, if (size > 0) report else null);
    }

    /// How a command ended, from its wait status and the report its
    /// link held, if any. Pure: tested on statuses no run can force.
    fn exit_of(status: u32, report: ?Report) Exit {
        if (report) |exec_report| {
            assert(exec_report.kind == @intFromEnum(Report.Kind.exec_failed));
            // The command exits with 127 after its report, unless a kill
            // of its group (a restart, a stop, its watcher) lands between
            // the write and the exit: the report says how it ended
            // either way.
            if (posix.W.IFEXITED(status)) {
                assert(posix.W.EXITSTATUS(status) == 127);
            } else {
                assert(posix.W.IFSIGNALED(status));
                assert(posix.W.TERMSIG(status) == posix.SIG.KILL);
            }
            return .{ .exec_failed = exec_report.value };
        }
        if (posix.W.IFEXITED(status)) {
            return .{ .exited = posix.W.EXITSTATUS(status) };
        }
        assert(posix.W.IFSIGNALED(status));
        return .{ .signalled = @intCast(posix.W.TERMSIG(status)) };
    }

    /// kill(2) to the process group `group`, whose leader is a child of
    /// the caller it has not reaped, and to that leader by its pid: a
    /// leader may move itself to another group of its session
    /// (`setpgid`; only `setsid` is refused it), and the kill of its old
    /// group would not reach it. Both numbers are the leader's while it
    /// is not reaped. `ProcessNotFound` when neither reached anyone.
    pub fn signal_group(os: *OS, group: posix.pid_t, signal: u8) posix.KillError!void {
        _ = os;
        assert(group > 1);
        var reached = true;
        posix.kill(-group, signal) catch |err| switch (err) {
            error.ProcessNotFound => reached = false,
            else => return err,
        };
        posix.kill(group, signal) catch |err| switch (err) {
            error.ProcessNotFound => if (!reached) return err,
            else => return err,
        };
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

    /// `MSG_DONTWAIT`, which the standard library does not declare for
    /// macOS: `<sys/socket.h>`.
    const message_dont_wait: u32 = switch (builtin.target.os.tag) {
        .linux => posix.MSG.DONTWAIT,
        .macos, .ios, .tvos, .watchos, .visionos => 0x0000_0080,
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
        /// The sidecar's socket, beside which each process that starts is
        /// given a file to say in why it could not (`start_failure.zig`).
        /// Null: no file, and the process prints it. Set by main.zig; a
        /// test whose processes are a table makes no files.
        socket_path: ?[]const u8,
        /// When a failure that goes on is said again, in one line.
        failure_remind_at: u64,

        /// How often a failure that goes on is said again: a minute, in
        /// ticks. Seldom enough that a mistake being fixed does not fill
        /// the screen; often enough that the end of a log, opened hours
        /// after the start, says why nothing is answered.
        const failure_remind_ticks: u64 = 60_000 / constants.tick_ms;

        comptime {
            assert(failure_remind_ticks * constants.tick_ms == 60_000);
        }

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
                .socket_path = null,
                .failure_remind_at = 0,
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
                const exit = if (p.state == .running) p.reap_try(self.os) else null;
                switch (p.step(tick_count, exit != null)) {
                    .none => {},
                    .do_spawn => self.process_spawn(p) catch |err| {
                        log.warn("sidecar spawn failed: {}, retrying", .{err});
                        p.restart_count +|= 1;
                        p.restart_at = tick_count + p.backoff_ticks();
                    },
                }
                if (exit) |how| {
                    self.exit_log(p, how, tick_count);
                    self.start_failure_remove(p);
                }
            }
            self.invariants();
        }

        /// Say how a process reaped this tick ended. A start that failed
        /// (it exited before it paired, and no one killed it) is said with
        /// the reason the process left (`start_failure.zig`), or, when it
        /// left none, with its command and how it ended, its exec's errno
        /// when it could not be executed: what an operator must fix. Once
        /// for each reason, however many starts fail for it (`failure_say`).
        fn exit_log(
            self: *Supervisor,
            process: *Process,
            exit: Exit,
            tick_count: u64,
        ) void {
            assert(process.state == .exited);
            assert(process.restart_at >= tick_count);
            const wait_ms = (process.restart_at - tick_count) * constants.tick_ms;
            const role = @tagName(process.role);
            if (process.paired or process.kill_sent) {
                return log.info("sidecar (role={s}) {}: started again in {d} ms", .{
                    role,
                    exit,
                    wait_ms,
                });
            }
            const wait_max_ms = Process.max_backoff_ticks * constants.tick_ms;
            var reason_buffer: [start_failure.size_max]u8 = undefined;
            const reason = if (self.socket_path) |path|
                start_failure.read(&reason_buffer, path, self.place_of(process))
            else
                null;
            const command = Command{ .argv = self.argv };
            const failure = failure_hash(process.role, exit, reason);
            switch (self.failure_say(process, failure, tick_count)) {
                .whole => if (reason) |text| {
                    log.warn("sidecar (role={s}) did not start, for the reason below: started " ++
                        "again in {d} ms, then at longer waits up to {d} ms\n{s}", .{
                        role,
                        wait_ms,
                        wait_max_ms,
                        text,
                    });
                } else {
                    log.warn("sidecar (role={s}) exited before it paired with the server: " ++
                        "its command '{}' {}: started again in {d} ms, then at longer waits " ++
                        "up to {d} ms", .{ role, command, exit, wait_ms, wait_max_ms });
                },
                .line => if (reason) |text| {
                    log.warn("sidecar (role={s}) still does not start ({d} starts failed): {}", .{
                        role,
                        process.restart_count,
                        start_failure.Summary{ .text = text },
                    });
                } else {
                    log.warn("sidecar (role={s}) still does not start ({d} starts failed): " ++
                        "its command '{}' {}", .{ role, process.restart_count, command, exit });
                },
                .nothing => {},
            }
        }

        /// Which failure a start's is: two starts failed for one reason
        /// when what they said is the same, or, when they said nothing,
        /// when processes of one role ended the same way. Never 0, which
        /// is none.
        fn failure_hash(role: ProcessRole, exit: Exit, reason: ?[]const u8) u64 {
            var hasher = std.hash.Wyhash.init(0);
            if (reason) |text| {
                assert(text.len > 0);
                hasher.update(text);
            } else {
                hasher.update(@tagName(role));
                hasher.update(@tagName(exit));
                switch (exit) {
                    .exec_failed => |errno| hasher.update(std.mem.asBytes(&errno)),
                    .exited, .signalled => |value| hasher.update(&.{value}),
                    .unreported => {},
                }
            }
            return @max(hasher.final(), 1);
        }

        const FailureSay = enum { whole, line, nothing };

        /// What to say of a start of `process` that failed with `failure`
        /// (`failure_hash`): the whole of one that is not the process's
        /// last, unless it is another process's last, which said it (each
        /// process loads the same handlers, so one mistake fails them
        /// all); of one that goes on, a line once a minute. A process that
        /// pairs, or a restart asked for (`tiger-web dev`, after a save),
        /// forgets: the same failure after it is a new one.
        fn failure_say(
            self: *Supervisor,
            process: *Process,
            failure: u64,
            tick_count: u64,
        ) FailureSay {
            assert(failure != 0);
            const said = for (self.processes) |*p| {
                if (p.failure_last == failure) break true;
            } else false;
            process.failure_last = failure;
            if (said and tick_count < self.failure_remind_at) return .nothing;
            self.failure_remind_at = tick_count + failure_remind_ticks;
            return if (said) .line else .whole;
        }

        /// Where `process` is among the supervisor's.
        fn place_of(self: *const Supervisor, process: *const Process) u8 {
            const place = for (self.processes, 0..) |*p, index| {
                if (p == process) break index;
            } else unreachable;
            return @intCast(place);
        }

        /// The file for the process about to start to say in why it could
        /// not, named in `env`. Without one it prints it.
        fn start_failure_create(
            self: *const Supervisor,
            process: *const Process,
            env: *std.process.EnvMap,
        ) !void {
            env.remove(start_failure.env_name);
            const socket_path = self.socket_path orelse return;
            var buffer: start_failure.PathBuffer = undefined;
            const place = self.place_of(process);
            const path = start_failure.create(&buffer, socket_path, place) catch |err| {
                return log.debug("no file beside {s} for a start's failure: {}", .{
                    socket_path,
                    err,
                });
            };
            try env.put(start_failure.env_name, path);
        }

        fn start_failure_remove(self: *const Supervisor, process: *const Process) void {
            const socket_path = self.socket_path orelse return;
            start_failure.remove(socket_path, self.place_of(process));
        }

        /// A command as one line: its arguments, a space between each.
        const Command = struct {
            argv: []const []const u8,

            pub fn format(
                command: Command,
                comptime fmt: []const u8,
                options: std.fmt.FormatOptions,
                writer: anytype,
            ) !void {
                _ = fmt;
                _ = options;
                assert(command.argv.len > 0);
                for (command.argv, 0..) |argument, index| {
                    if (index > 0) try writer.writeByte(' ');
                    try writer.writeAll(argument);
                }
            }
        };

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
                .running, .exited => {
                    process.paired_notify();
                    self.start_failure_remove(process);
                },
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
            for (self.processes) |*p| {
                p.restart(self.os, tick_count);
                p.failure_last = 0;
            }
        }

        /// Whether a process of `role` failed to start and none has
        /// started in its place since: it ended before it paired, and
        /// no one had killed it.
        pub fn start_failed(self: *const Supervisor, role: ProcessRole) bool {
            for (self.processes) |*p| {
                if (p.role == role and p.restart_count > 0) return true;
            }
            return false;
        }

        /// Stop every process, and wait for each: the server is
        /// stopping (main.zig, at SIGTERM or SIGINT).
        pub fn shutdown(self: *Supervisor) void {
            for (self.processes) |*p| {
                p.shutdown(self.os);
                self.start_failure_remove(p);
            }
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
            try self.start_failure_create(process, env);
            // The command itself, in a process group of its own:
            // kill(-pgid) kills the entire tree (the command, what it
            // started, its watcher), and the watcher kills it when the
            // server dies (`OS.spawn`).
            const started = try self.os.spawn(self.argv, env, self.allocator);
            process.spawned(started.pid, started.link, id);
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
            /// The pid of the child last started (in a server, the
            /// command itself: `OS.spawn`), until it is reaped:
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
            /// What the OS keeps to learn how the child last started
            /// ended (`OS.Link`), read and given back at its reap; none
            /// while `child` is null.
            link: OSType.Link,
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
            /// Why its last start failed (`failure_hash`), so that the
            /// same is not said again; 0 when it paired since, or a
            /// restart was asked for.
            failure_last: u64,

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
                    .link = OSType.link_none,
                    .state = .idle,
                    .role = role,
                    .group = 0,
                    .paired = false,
                    .kill_sent = false,
                    .restart_at = 0,
                    .restart_count = 0,
                    .failure_last = 0,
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
            fn spawned(self: *Process, pid: posix.pid_t, link: OSType.Link, id: u64) void {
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
                self.link = link;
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
                            self.state = .exited;
                            self.restart_at = tick_count + self.backoff_ticks();
                            // Never paired, and not killed: it did not
                            // start, and the next waits longer. Logged
                            // by `Supervisor.exit_log`, which knows how.
                            if (!self.paired and !self.kill_sent) {
                                self.restart_count +|= 1;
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
                self.failure_last = 0;
            }

            /// Why a group is killed: the server gave up on its process,
            /// or replaces it (`kill_process`), or every process is
            /// replaced (`restart`; the server asks those of the processes
            /// on its connections first, which `kill_process` carries out
            /// with this reason too), or its watcher ended alone
            /// (`reap_try`). Only a restart is not logged as a warning.
            pub const KillReason = enum { server_asked, restart, watcher_ended };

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
                    .watcher_ended => log.warn("sidecar group={d}: its watcher ended " ++
                        "alone, so nothing would kill it at the server's death: killed " ++
                        "(SIGKILL), to be started again", .{self.group}),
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
            /// forever. The group, not the child alone: what the command
            /// started, and its watcher. Killed before the wait, while
            /// the child holds the group's number.
            pub fn shutdown(self: *Process, os: *OSType) void {
                if (self.state != .running) {
                    self.state = .stopped;
                    return;
                }
                const pid = self.child.?;
                log.info("shutting down sidecar pid={d}", .{pid});
                assert(pid == self.group);
                _ = self.group_signal(os);
                _ = os.reap(pid, self.link);
                self.link = OSType.link_none;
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
            /// signal it with certainty. How it ended, null while it runs.
            ///
            /// A command whose watcher ended alone (killed by someone
            /// else) is watched no more: it would outlive the server's
            /// death. Its group is killed, once, and it is reaped at its
            /// exit as any process the server asked to kill.
            fn reap_try(self: *Process, os: *OSType) ?Exit {
                assert(self.state == .running);
                const pid = self.child.?;
                assert(self.group == pid);
                if (!os.exit_peek(pid)) {
                    if (!self.kill_sent and os.watcher_exit_peek(pid, self.link)) {
                        self.kill_group(os, .watcher_ended);
                        assert(self.kill_sent);
                    }
                    return null;
                }
                _ = self.group_signal(os);
                const exit = os.reap(pid, self.link);
                self.link = OSType.link_none;
                self.child = null;
                self.group = 0;
                return exit;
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

test "failure_say: once for a reason, a line once a minute, whole when it changes" {
    var env_requests = std.process.EnvMap.init(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = std.process.EnvMap.init(std.testing.allocator);
    defer env_workers.deinit();

    var os: OSTest = .{};
    var supervisor = try supervisor_test_init(&os, &env_requests, &env_workers);
    defer supervisor.deinit();

    const minute = @TypeOf(supervisor).failure_remind_ticks;
    const request = &supervisor.processes[0];
    const worker = &supervisor.processes[1];

    // One mistake fails every process: said by the first of them.
    try std.testing.expectEqual(.whole, supervisor.failure_say(request, 7, 10));
    try std.testing.expectEqual(.nothing, supervisor.failure_say(worker, 7, 10));
    try std.testing.expectEqual(.nothing, supervisor.failure_say(request, 7, 11));
    try std.testing.expectEqual(.nothing, supervisor.failure_say(worker, 7, 10 + minute - 1));

    // It goes on: a line a minute, whichever process it is.
    try std.testing.expectEqual(.line, supervisor.failure_say(worker, 7, 10 + minute));
    try std.testing.expectEqual(.nothing, supervisor.failure_say(request, 7, 11 + minute));

    // Another, inside the minute; and then the first again, once no
    // process has it as its last.
    try std.testing.expectEqual(.whole, supervisor.failure_say(request, 8, 12 + minute));
    try std.testing.expectEqual(.nothing, supervisor.failure_say(worker, 8, 13 + minute));
    try std.testing.expectEqual(.whole, supervisor.failure_say(request, 7, 14 + minute));

    // Two that go on side by side are each said once.
    try std.testing.expectEqual(.nothing, supervisor.failure_say(worker, 8, 15 + minute));
    try std.testing.expectEqual(.nothing, supervisor.failure_say(request, 7, 16 + minute));

    // Paired since, or a restart asked for: a new failure.
    supervisor.notify_paired(request.id);
    try std.testing.expectEqual(.whole, supervisor.failure_say(request, 7, 17 + minute));
    supervisor.restart(18 + minute);
    try std.testing.expectEqual(.whole, supervisor.failure_say(request, 7, 19 + minute));
    try std.testing.expectEqual(.whole, supervisor.failure_say(worker, 8, 19 + minute));
}

test "failure_hash: by what was said, or by role and exit" {
    const hash = SupervisorOS.failure_hash;
    // What the process said: whoever says it, however it ended.
    try std.testing.expectEqual(
        hash(.requests, .{ .exited = 1 }, "a"),
        hash(.worker, .{ .exited = 2 }, "a"),
    );
    try std.testing.expect(hash(.worker, .{ .exited = 1 }, "a") !=
        hash(.worker, .{ .exited = 1 }, "b"));
    // Nothing said.
    try std.testing.expectEqual(
        hash(.worker, .{ .exited = 1 }, null),
        hash(.worker, .{ .exited = 1 }, null),
    );
    try std.testing.expect(hash(.worker, .{ .exited = 1 }, null) !=
        hash(.requests, .{ .exited = 1 }, null));
    try std.testing.expect(hash(.worker, .{ .exited = 9 }, null) !=
        hash(.worker, .{ .signalled = 9 }, null));
    try std.testing.expect(hash(.worker, .{ .exec_failed = 2 }, null) !=
        hash(.worker, .{ .exec_failed = 13 }, null));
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
        .socket_path = null,
        .failure_remind_at = 0,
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
    /// The child whose watcher ended alone, while it runs; 0 for none.
    watcher_ended: posix.pid_t = 0,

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

    /// Nothing to learn an exit by: a test says how each ended.
    const Link = void;
    const link_none: Link = {};

    fn children_wait_ensure(os: *OSTest) void {
        os.children_wait_ensured = true;
    }

    fn spawn(
        os: *OSTest,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !StartedType(Link) {
        assert(argv.len > 0);
        assert(os.children_wait_ensured);
        _ = allocator;
        const id = std.fmt.parseInt(u64, env.get(env_process_name).?, 10) catch unreachable;
        const pid = os.pid_next;
        os.pid_next += 1;
        os.add(pid, pid, id);
        return .{ .pid = pid, .link = {} };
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

    fn watcher_exit_peek(os: *OSTest, pid: posix.pid_t, link: Link) bool {
        _ = link;
        assert(!os.child(pid).exited);
        return os.watcher_ended == pid;
    }

    fn reap(os: *OSTest, pid: posix.pid_t, link: Link) Exit {
        _ = link;
        const process = os.child(pid);
        assert(process.exited);
        process.reaped = true;
        return .unreported;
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

    // What the worker started (a shell's child), in its group.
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
    try std.testing.expect(supervisor.start_failed(.worker));
    try std.testing.expect(!supervisor.start_failed(.requests));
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
    try std.testing.expect(!supervisor.start_failed(.worker));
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

/// The most polls, one each millisecond, that an OS test makes for an
/// event it caused in its children: an exit, an exec, a group emptied.
/// A bound on a hang, never a check of how soon: each event comes in
/// milliseconds when nothing stands between the test and its children.
/// A tracer can. A traced child's exit is told to the tracer, and to
/// the parent only once the tracer has waited for it (until then the
/// kernel shows the zombie to the tracer alone), and each stop of a
/// traced child (its fork, its exec) lasts until the tracer resumes it:
/// a tracer busy elsewhere holds them all. These tests run traced for
/// coverage (`devhub` runs them under kcov, which follows every fork),
/// and kcov 38, CI's, serves no stop while it writes its report: 6 to
/// 12 s, every 5 s of the run, and 25 to 43 s with three busy loops on
/// its processor (measured on the unit tests, 2026-12-25), longer as the
/// code it reports on grows; strace blocked on its output, or gdb at a
/// breakpoint, holds them the same way. The bound that was 5 s failed
/// there (PR #69's first CI run). A wait spans at most one such pause
/// (the next comes after 5 s more of the tracer's work, and a test's
/// children need milliseconds of it): 60 s holds through the longest,
/// and a test that hangs still fails inside the 10 minutes `devhub`
/// gives the run. Each poll takes at least its millisecond: the bound
/// is at least that long, whatever the load.
const os_test_wait_ms: u32 = 60_000;

/// What an OS test started and has not reaped, killed with its group
/// and reaped as the test ends: a test that fails before its own reap
/// leaves no child behind, which the tests after it would count
/// (`children_of_self`), and no command running unwatched (its watcher
/// may be the one killed). Null once the test reaped it.
fn os_test_reap_left(os: *OS, left: ?OS.Started) void {
    const started = left orelse return;
    os.signal_group(started.pid, posix.SIG.KILL) catch {};
    _ = os.reap(started.pid, started.link);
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

    const started = try os.spawn(&.{ "sh", "-c", "exit 0" }, &env, std.testing.allocator);
    var left: ?OS.Started = started;
    defer os_test_reap_left(&os, left);

    const pid = started.pid;
    for (0..os_test_wait_ms) |_| {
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
    const exit = os.reap(pid, started.link);
    left = null;
    try std.testing.expectEqual(Exit{ .exited = 0 }, exit);
}

test "OS: how a command ended, from its status: an exec's errno, a status, a signal" {
    // The command is the child the supervisor reaps. Each command here
    // ends by itself, and its status says how; a command that cannot be
    // executed says execvp's errno on the link.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var os: OS = .{};
    os.children_wait_ensure();
    var env = try std.process.getEnvMap(std.testing.allocator);
    defer env.deinit();

    const cases = [_]struct { argv: []const []const u8, exit: Exit }{
        .{ .argv = &.{"/nonexistent/tiger-web-command"}, .exit = .{
            .exec_failed = @intFromEnum(posix.E.NOENT),
        } },
        .{ .argv = &.{"tiger-web-no-such-command-on-the-path"}, .exit = .{
            .exec_failed = @intFromEnum(posix.E.NOENT),
        } },
        // A directory: execvp finds it and the kernel refuses it.
        .{ .argv = &.{"/"}, .exit = .{ .exec_failed = @intFromEnum(posix.E.ACCES) } },
        .{ .argv = &.{ "sh", "-c", "exit 3" }, .exit = .{ .exited = 3 } },
        .{ .argv = &.{ "sh", "-c", "kill -TERM $$" }, .exit = .{ .signalled = posix.SIG.TERM } },
    };
    for (cases) |case| {
        const started = try os.spawn(case.argv, &env, std.testing.allocator);
        var left: ?OS.Started = started;
        defer os_test_reap_left(&os, left);

        for (0..os_test_wait_ms) |_| {
            if (os.exit_peek(started.pid)) break;
            std.Thread.sleep(std.time.ns_per_ms);
        } else return error.TestUnexpectedResult;
        os.signal_group(started.pid, posix.SIG.KILL) catch {};
        const exit = os.reap(started.pid, started.link);
        left = null;
        try std.testing.expectEqual(case.exit, exit);
    }
    var text_buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "could not be executed: NOENT (errno 2)",
        try std.fmt.bufPrint(&text_buffer, "{}", .{Exit{ .exec_failed = 2 }}),
    );
}

test "OS: the child the server waits for is the command itself, not a process around it" {
    // Contract clause P9: a READY must come from the pid `spawn`
    // returned. The command says its own pid as its exit status (the
    // low byte), and it is the child's.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var os: OS = .{};
    os.children_wait_ensure();
    var env = try std.process.getEnvMap(std.testing.allocator);
    defer env.deinit();

    const argv: []const []const u8 = &.{ "sh", "-c", "exit $(($$ % 256))" };
    const started = try os.spawn(argv, &env, std.testing.allocator);
    var left: ?OS.Started = started;
    defer os_test_reap_left(&os, left);

    for (0..os_test_wait_ms) |_| {
        if (os.exit_peek(started.pid)) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    os.signal_group(started.pid, posix.SIG.KILL) catch {};
    const exit = os.reap(started.pid, started.link);
    left = null;
    const status: u8 = @intCast(@mod(started.pid, 256));
    try std.testing.expectEqual(Exit{ .exited = status }, exit);
}

test "OS: what the command started dies with its group when the server's end closes" {
    // The server's death, as the watcher sees it: its end of the link
    // closed. Here the test is the server and closes it. The watcher
    // kills its group: the command, and what the command started in
    // the background, which no parent's death signal reached.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var os: OS = .{};
    os.children_wait_ensure();
    var env = try std.process.getEnvMap(std.testing.allocator);
    defer env.deinit();

    const started = try os.spawn(
        &.{ "sh", "-c", "sleep 600 & exec sleep 600" },
        &env,
        std.testing.allocator,
    );
    const group = started.pid;
    var left: ?OS.Started = started;
    defer os_test_reap_left(&os, left);
    // The command runs until the link closes, with what it started.
    for (0..os_test_wait_ms) |_| {
        if (try group_members(group) >= 2) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    try std.testing.expect(!os.exit_peek(started.pid));
    try std.testing.expect(!os.watcher_exit_peek(started.pid, started.link));
    // From the close the test reaps the two itself (`reap` would close
    // the link again), and kills the group first if it ends before.
    left = null;
    posix.close(started.link.socket);
    var watcher_reaped = false;
    var command_reaped = false;
    defer if (!command_reaped) {
        os.signal_group(group, posix.SIG.KILL) catch {};
        if (!watcher_reaped) {
            posix.kill(started.link.watcher, posix.SIG.KILL) catch {};
            _ = posix.waitpid(started.link.watcher, 0);
        }
        _ = posix.waitpid(started.pid, 0);
    };

    for (0..os_test_wait_ms) |_| {
        if (os.exit_peek(started.pid)) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    // The watcher killed itself with its group.
    for (0..os_test_wait_ms) |_| {
        if (os.watcher_exit_peek(started.pid, started.link)) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    const watcher = posix.waitpid(started.link.watcher, 0);
    watcher_reaped = true;
    try std.testing.expect(posix.W.IFSIGNALED(watcher.status));
    try std.testing.expectEqual(posix.SIG.KILL, posix.W.TERMSIG(watcher.status));
    const result = posix.waitpid(started.pid, 0);
    command_reaped = true;
    try std.testing.expectEqual(started.pid, result.pid);
    try std.testing.expect(posix.W.IFSIGNALED(result.status));
    try std.testing.expectEqual(posix.SIG.KILL, posix.W.TERMSIG(result.status));
    // The `sleep` the command started was killed too. It was the
    // command's child, and is reaped by the namespace's reaper (init,
    // or a container's PID 1, which may never reap it): a zombie left
    // in the group is dead, so only a member that is not one counts.
    // The bound of every wait here for the kill to land.
    for (0..os_test_wait_ms) |_| {
        if (try group_members(group) == 0) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
}

test "OS: everything spawned for a process is the server's own child, and its reap leaves none" {
    // A server that is PID 1 (a container whose `CMD` execs it, a pod)
    // is the reaper of every orphan in its pid namespace: a process it
    // did not fork itself and that outlives its parent becomes its
    // child, and is never reaped (the server waits only for the pids it
    // started). So each start forks only what the server reaps: the
    // command, and its watcher beside it, both the server's children,
    // both reaped with the command. A helper process stands in for such
    // a server, made the reaper of its own orphans
    // (`PR_SET_CHILD_SUBREAPER`, which needs no privilege), and runs
    // starts and reaps: after each reap it has no child, running or a
    // zombie. A watcher the command forked became the helper's zombie
    // at the command's exit (it fails here every time).
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const helper = try posix.fork();
    if (helper == 0) {
        const code: u8 = if (reaper_run()) 0 else 1;
        std.c._exit(code);
    }
    const result = posix.waitpid(helper, 0);
    try std.testing.expect(posix.W.IFEXITED(result.status));
    try std.testing.expectEqual(@as(u32, 0), posix.W.EXITSTATUS(result.status));
}

/// The helper of the test above, in a process of its own: whether each
/// start forked only its own two children, and each reap left none.
fn reaper_run() bool {
    const linux = std.os.linux;
    const subreaper = @intFromEnum(linux.PR.SET_CHILD_SUBREAPER);
    if (linux.E.init(linux.prctl(subreaper, 1, 0, 0, 0)) != .SUCCESS) return false;
    var os: OS = .{};
    os.children_wait_ensure();
    const allocator = std.heap.page_allocator;
    var env = std.process.getEnvMap(allocator) catch return false;
    defer env.deinit();

    for (0..4) |_| {
        const started = os.spawn(&.{ "sh", "-c", "exit 0" }, &env, allocator) catch return false;
        // Its children, running or zombies: the command and its watcher.
        var children_buffer: [8]posix.pid_t = undefined;
        const children = children_of_self(&children_buffer) catch return false;
        if (children.len != 2) return false;
        if (std.mem.indexOfScalar(posix.pid_t, children, started.pid) == null) return false;
        if (std.mem.indexOfScalar(posix.pid_t, children, started.link.watcher) == null) {
            return false;
        }
        for (0..os_test_wait_ms) |_| {
            if (os.exit_peek(started.pid)) break;
            std.Thread.sleep(std.time.ns_per_ms);
        } else return false;
        os.signal_group(started.pid, posix.SIG.KILL) catch {};
        const exit = os.reap(started.pid, started.link);
        if (exit != .exited or exit.exited != 0) return false;
        if ((children_of_self(&children_buffer) catch return false).len != 0) return false;
    }
    return true;
}

/// The children of the calling process (of its one thread), running or
/// zombies: `/proc/self/task/<tid>/children`.
fn children_of_self(buffer: []posix.pid_t) ![]const posix.pid_t {
    var path_buffer: [64]u8 = undefined;
    const self_pid = std.os.linux.getpid();
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/task/{d}/children", .{
        self_pid,
        self_pid,
    });
    var text_buffer: [512]u8 = undefined;
    const text = try std.fs.cwd().readFile(path, &text_buffer);
    var count: usize = 0;
    var pids = std.mem.tokenizeScalar(u8, text, ' ');
    while (pids.next()) |pid| {
        if (count == buffer.len) return error.TooManyChildren;
        buffer[count] = try std.fmt.parseInt(posix.pid_t, std.mem.trim(u8, pid, "\n"), 10);
        count += 1;
    }
    return buffer[0..count];
}

/// How many processes of the group `group` are alive (zombies are not):
/// each `/proc/<pid>/stat` whose group is `group`, and whose state is
/// not `Z`. A signal 0 to the group would count zombies too, which
/// stay for as long as their parent leaves them.
fn group_members(group: posix.pid_t) !u32 {
    var proc = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
    defer proc.close();

    var count: u32 = 0;
    var entries = proc.iterate();
    while (try entries.next()) |entry| {
        const pid = std.fmt.parseInt(posix.pid_t, entry.name, 10) catch continue;
        var path_buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{d}/stat", .{pid});
        var stat_buffer: [1024]u8 = undefined;
        // Gone since it was listed.
        const stat = proc.readFile(path, &stat_buffer) catch continue;
        // `pid (comm) state ppid pgrp ...`: the fields after the last
        // parenthesis.
        const fields_at = (std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue) + 2;
        var fields = std.mem.tokenizeScalar(u8, stat[fields_at..], ' ');
        const state = fields.next() orelse continue;
        _ = fields.next() orelse continue; // ppid
        const member_group = fields.next() orelse continue;
        if (try std.fmt.parseInt(posix.pid_t, member_group, 10) != group) continue;
        if (state[0] != 'Z') count += 1;
    }
    return count;
}

test "OS: a watcher killed alone: its command's group is killed, and both are reaped" {
    // Someone else kills the watcher (the OOM killer picks a fork of the
    // server). Its command would run on unwatched, and outlive the
    // server's death: the supervisor sees the watcher end, as it is the
    // server's child, kills the group, and reaps the command and the
    // watcher as for any kill it asked.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var env_requests = try std.process.getEnvMap(std.testing.allocator);
    defer env_requests.deinit();

    var env_workers = try std.process.getEnvMap(std.testing.allocator);
    defer env_workers.deinit();

    var os: OS = .{};
    var supervisor = try SupervisorOS.init(
        std.testing.allocator,
        &os,
        &.{ "sleep", "600" },
        &env_requests,
        &env_workers,
        1,
        0,
    );
    defer supervisor.deinit();

    try supervisor.spawn_all();
    // Killed and reaped however the test ends: one that fails leaves no
    // `sleep 600` running unwatched (its watcher is killed below), nor
    // a child for the tests after it to count.
    defer supervisor.shutdown();

    const process = &supervisor.processes[0];
    const command = process.child.?;
    // Once the command executes (a watcher killed before it tells the
    // command to has its command exit before its exec: a start that
    // failed).
    var path_buffer: [64]u8 = undefined;
    const comm_path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/comm", .{command});
    for (0..os_test_wait_ms) |_| {
        var comm_buffer: [64]u8 = undefined;
        const comm = try std.fs.cwd().readFile(comm_path, &comm_buffer);
        if (std.mem.eql(u8, comm, "sleep\n")) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    try posix.kill(process.link.watcher, posix.SIG.KILL);
    for (0..os_test_wait_ms) |tick| {
        supervisor.tick(tick);
        if (process.state == .exited) break;
        std.Thread.sleep(std.time.ns_per_ms);
    } else return error.TestUnexpectedResult;
    try std.testing.expect(process.kill_sent);
    try std.testing.expectEqual(@as(u32, 0), process.restart_count);
    try std.testing.expectEqual(@as(u32, 0), try group_members(command));
    var children_buffer: [8]posix.pid_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try children_of_self(&children_buffer)).len);
}

test "exit_of: a failed exec's report, whatever ended its process; a status otherwise" {
    // A kill of the group (a restart, a stop, the watcher) can land
    // between the command's report and its `_exit(127)`: that status is
    // SIGKILL's, and the report still says how it ended. No run forces
    // the window: the statuses are made here (`<sys/wait.h>`: an exit
    // status in the second byte, a signal's number in the first).
    const report: OS.Report = .{
        .kind = @intFromEnum(OS.Report.Kind.exec_failed),
        .value = @intFromEnum(posix.E.NOENT),
    };
    const exited_127: u32 = 127 << 8;
    const killed: u32 = posix.SIG.KILL;
    const enoent: Exit = .{ .exec_failed = @intFromEnum(posix.E.NOENT) };
    try std.testing.expectEqual(enoent, OS.exit_of(exited_127, report));
    try std.testing.expectEqual(enoent, OS.exit_of(killed, report));
    try std.testing.expectEqual(Exit{ .exited = 127 }, OS.exit_of(exited_127, null));
    try std.testing.expectEqual(Exit{ .signalled = posix.SIG.KILL }, OS.exit_of(killed, null));
    try std.testing.expectEqual(Exit{ .exited = 3 }, OS.exit_of(3 << 8, null));
}
