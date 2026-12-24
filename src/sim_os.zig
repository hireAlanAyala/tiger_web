//! A simulated OS for the supervisor of the sidecar simulation
//! (`SupervisorType(SimOS)`, run by `sim_sidecar_harness.zig` through
//! the same wiring a server runs, `framework/supervision.zig`): a table
//! of processes, and the process calls the supervisor makes on it. No
//! process is started and no signal sent.
//!
//! It is a hostile system, within POSIX: a pid that is free is taken
//! again at once, the lowest first, by the next process anyone starts
//! (a busy machine reuses a pid in milliseconds, and a test that waits
//! for it to happen never sees it); a process that is not the
//! supervisor's child is reaped the moment it exits, by its own parent
//! or by init, so its pid is free at once. What POSIX keeps, it keeps:
//! a pid is not free while a process has it (running, or a zombie
//! until its parent reaps it), nor while it names a process group that
//! has a member.
//!
//! Each signal is checked as it is sent (`signal_group`), against what
//! a kill must never do: reach a group whose leader is not a child of
//! the supervisor it has not reaped (the only number no one else can
//! have taken), or reach a process outside the instance that leader
//! started. A test or a fuzzer makes the rest of the world: what a
//! supervised process starts (`descendant_start`), processes of others
//! (`stranger_start`), exits (`exit`), a process that leaves its group
//! (`group_leave`), the group the kernel names for a pid
//! (`group_of`, which `SimIO`'s peer reads).
const std = @import("std");
const assert = std.debug.assert;
const posix = std.posix;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const supervisor = @import("framework/supervisor.zig");

pub const SimOS = struct {
    processes: [processes_max]Process,
    /// Each process started gets the next, never reused: what a test
    /// holds to know a process that its pid may no longer name.
    serial_next: u64,
    prng: PRNG,
    children_wait_ensured: bool,
    /// The next spawn fails, as a fork past a limit does.
    spawn_fails: bool,
    /// Every signal sent: to which group, and the instance it reached.
    signals: u64,
    /// Every child of the supervisor reaped.
    reaps: u64,
    /// A kill sent is held, not delivered: each process it reached runs
    /// on, as one does between the kill() that queued its SIGKILL and
    /// its death (a thread on another processor, a process in an
    /// uninterruptible wait), until `kills_deliver`. A test sets it.
    kills_held: bool,
    /// Told of each signal the supervisor sends: the group and the
    /// instance its leader was started as (its id). A fuzzer checks it
    /// against the kill it asked for.
    signal_observer: ?SignalObserver,

    pub const processes_max = 64;
    /// Below every pid here: none is mistaken for a small number.
    pub const pid_first: posix.pid_t = 300;

    pub const SignalObserver = struct {
        context: *anyopaque,
        observe: *const fn (context: *anyopaque, group: posix.pid_t, instance: u64) void,
    };

    pub const Process = struct {
        state: State,
        serial: u64,
        pid: posix.pid_t,
        group: posix.pid_t,
        /// The supervisor's own child: reaped by it alone, a zombie
        /// until it is. Any other process is reaped as it exits.
        supervised: bool,
        /// The id (`TIGERWEB_PROCESS`) of the supervisor's child it is,
        /// or that it descends from; 0 for a process of someone else's.
        instance: u64,
        /// A SIGKILL reached it and is not delivered yet (`kills_held`).
        kill_pending: bool,

        pub const State = enum { free, running, zombie };

        const free: Process = .{
            .state = .free,
            .serial = 0,
            .pid = 0,
            .group = 0,
            .supervised = false,
            .instance = 0,
            .kill_pending = false,
        };
    };

    pub fn init(seed: u64) SimOS {
        return .{
            .processes = .{Process.free} ** processes_max,
            .serial_next = 1,
            .prng = PRNG.from_seed(seed),
            .children_wait_ensured = false,
            .spawn_fails = false,
            .signals = 0,
            .reaps = 0,
            .kills_held = false,
            .signal_observer = null,
        };
    }

    // --- The supervisor's calls (`supervisor.OS`) ---

    pub fn children_wait_ensure(os: *SimOS) void {
        os.children_wait_ensured = true;
    }

    /// Nothing to learn an exit by: the simulation reads none.
    pub const Link = void;
    pub const link_none: Link = {};

    pub fn spawn(
        os: *SimOS,
        argv: []const []const u8,
        env: *const std.process.EnvMap,
        allocator: std.mem.Allocator,
    ) !supervisor.StartedType(Link) {
        assert(argv.len > 0);
        assert(os.children_wait_ensured);
        _ = allocator;
        if (os.spawn_fails) {
            os.spawn_fails = false;
            return error.SystemResources;
        }
        const id_text = env.get(supervisor.env_process_name).?;
        const id = std.fmt.parseInt(u64, id_text, 10) catch unreachable;
        assert(id != 0);
        const process = os.start(null);
        process.supervised = true;
        process.instance = id;
        return .{ .pid = process.pid, .link = {} };
    }

    pub fn exit_peek(os: *SimOS, pid: posix.pid_t) bool {
        return os.child(pid).state == .zombie;
    }

    /// The simulation has no watcher (`supervisor.OS.spawn`): a
    /// supervised process's death at the server's is `supervised_orphan`.
    pub fn watcher_exit_peek(os: *SimOS, pid: posix.pid_t, link: Link) bool {
        _ = link;
        assert(os.child(pid).state == .running);
        return false;
    }

    pub fn reap(os: *SimOS, pid: posix.pid_t, link: Link) supervisor.Exit {
        _ = link;
        const process = os.child(pid);
        // Reaped after its exit was seen, or after its group was
        // killed (`shutdown`): a zombie either way.
        assert(process.state == .zombie);
        process.* = Process.free;
        os.reaps += 1;
        return .unreported;
    }

    /// The checks of every kill: the group's leader is a child of the
    /// supervisor it has not reaped, so the number is that leader's
    /// group and no one else's; and everything reached is of the
    /// instance that leader was started as.
    pub fn signal_group(os: *SimOS, group: posix.pid_t, signal: u8) posix.KillError!void {
        assert(signal == posix.SIG.KILL);
        const leader = os.process_of_pid(group) orelse
            std.debug.panic("sim_os: group {d} signalled, and no process has its pid: " ++
                "a group whose leader was reaped, its number free for anyone", .{group});
        if (!leader.supervised) {
            std.debug.panic("sim_os: group {d} signalled, and its pid is a process the " ++
                "supervisor did not start (instance 0x{x}): a number taken again", .{
                group,
                leader.instance,
            });
        }
        assert(leader.group == group);
        const instance = leader.instance;
        assert(instance != 0);
        os.signals += 1;
        if (os.signal_observer) |observer| observer.observe(observer.context, group, instance);
        var reached: u32 = 0;
        for (&os.processes) |*process| {
            if (process.state != .running) continue;
            if (process.group != group) continue;
            if (process.instance != instance) {
                std.debug.panic("sim_os: the kill of group {d} (instance 0x{x}) reached pid " ++
                    "{d} of instance 0x{x}", .{ group, instance, process.pid, process.instance });
            }
            reached += 1;
            if (os.kills_held) {
                process.kill_pending = true;
            } else {
                os.exit_process(process);
            }
        }
        if (reached == 0) return error.ProcessNotFound;
    }

    pub fn id_draw(os: *SimOS) u64 {
        return os.prng.int(u64);
    }

    // --- The world around the supervisor ---

    /// A process the supervised process `parent` starts (`npx` starts
    /// `node`): in its group, of its instance, reaped by it.
    pub fn descendant_start(os: *SimOS, parent: posix.pid_t) posix.pid_t {
        const parent_process = os.process_of_pid(parent).?;
        assert(parent_process.state == .running);
        assert(parent_process.instance != 0);
        const group = parent_process.group;
        const instance = parent_process.instance;
        const process = os.start(group);
        process.instance = instance;
        return process.pid;
    }

    /// A process someone else starts: a group of its own, of no
    /// instance. It takes the lowest free pid, one the supervisor's
    /// processes had a moment ago included.
    pub fn stranger_start(os: *SimOS) posix.pid_t {
        return os.start(null).pid;
    }

    /// The process `pid` exits by itself. The supervisor's child stays a
    /// zombie until it is reaped; any other is reaped at once, and its
    /// pid is free for the next process.
    pub fn exit(os: *SimOS, pid: posix.pid_t) void {
        const process = os.process_of_pid(pid).?;
        assert(process.state == .running);
        os.exit_process(process);
    }

    /// The kills held (`kills_held`) land: each process one reached
    /// exits, and kills are delivered as they are sent from here on.
    pub fn kills_deliver(os: *SimOS) void {
        assert(os.kills_held);
        os.kills_held = false;
        for (&os.processes) |*process| {
            if (process.state != .running or !process.kill_pending) continue;
            os.exit_process(process);
        }
    }

    /// The process `pid` leaves its group for one of its own
    /// (`setsid`): a kill of its old group no longer reaches it.
    pub fn group_leave(os: *SimOS, pid: posix.pid_t) void {
        const process = os.process_of_pid(pid).?;
        assert(process.state == .running);
        assert(!process.supervised);
        process.group = pid;
    }

    /// The server that was the supervisor's parent has died: its
    /// children are orphans, which init reaps as they exit. Each that
    /// runs exits, as a sidecar does once its server's socket is gone.
    pub fn supervised_orphan(os: *SimOS) void {
        for (&os.processes) |*process| {
            if (process.state == .free) continue;
            if (process.supervised) {
                process.supervised = false;
                if (process.state == .zombie) {
                    process.* = Process.free;
                    continue;
                }
            }
            if (process.instance != 0) os.exit_process(process);
        }
    }

    /// The group of the process with pid `pid` now (getpgid(2)): of
    /// whoever has the pid, which need not be the process that had it a
    /// moment ago; null when no one has it.
    pub fn group_of(os: *const SimOS, pid: posix.pid_t) ?posix.pid_t {
        const process = os.process_of_pid_const(pid) orelse return null;
        return process.group;
    }

    /// The process started as `serial`, if it runs.
    pub fn running(os: *const SimOS, serial: u64) ?*const Process {
        assert(serial != 0);
        for (&os.processes) |*process| {
            if (process.state == .running and process.serial == serial) return process;
        }
        return null;
    }

    /// The process with pid `pid` now, running or a zombie.
    pub fn process_of_pid(os: *SimOS, pid: posix.pid_t) ?*Process {
        assert(pid > 0);
        for (&os.processes) |*process| {
            if (process.state != .free and process.pid == pid) return process;
        }
        return null;
    }

    fn process_of_pid_const(os: *const SimOS, pid: posix.pid_t) ?*const Process {
        assert(pid > 0);
        for (&os.processes) |*process| {
            if (process.state != .free and process.pid == pid) return process;
        }
        return null;
    }

    /// How many processes run.
    pub fn running_count(os: *const SimOS) u32 {
        var count: u32 = 0;
        for (&os.processes) |*process| {
            if (process.state == .running) count += 1;
        }
        return count;
    }

    // --- Private ---

    fn child(os: *SimOS, pid: posix.pid_t) *Process {
        const process = os.process_of_pid(pid) orelse
            std.debug.panic("sim_os: pid {d} asked of as the supervisor's child, and no " ++
                "process has it", .{pid});
        assert(process.supervised);
        assert(process.group == pid);
        return process;
    }

    /// A new running process, in `group`, or in a group of its own.
    fn start(os: *SimOS, group: ?posix.pid_t) *Process {
        const pid = os.pid_free_lowest();
        const process = for (&os.processes) |*process| {
            if (process.state == .free) break process;
        } else @panic("sim_os: no room for another process");
        process.* = .{
            .state = .running,
            .serial = os.serial_next,
            .pid = pid,
            .group = group orelse pid,
            .supervised = false,
            .instance = 0,
            .kill_pending = false,
        };
        os.serial_next += 1;
        return process;
    }

    fn exit_process(os: *SimOS, process: *Process) void {
        _ = os;
        assert(process.state == .running);
        process.kill_pending = false;
        if (process.supervised) {
            process.state = .zombie;
        } else {
            process.* = Process.free;
        }
    }

    /// The lowest pid no process has and no group of a process names:
    /// what POSIX lets a system give next, given at once.
    fn pid_free_lowest(os: *const SimOS) posix.pid_t {
        var pid = pid_first;
        while (pid < pid_first + processes_max * 2) : (pid += 1) {
            const taken = for (&os.processes) |*process| {
                if (process.state == .free) continue;
                if (process.pid == pid or process.group == pid) break true;
            } else false;
            if (!taken) return pid;
        }
        unreachable;
    }
};

test "pids are taken again at once, and never while a zombie or a group holds one" {
    var os = SimOS.init(1);
    os.children_wait_ensure();
    var env = std.process.EnvMap.init(std.testing.allocator);
    defer env.deinit();

    try supervisor.env_process_put(&env, 7);
    const leader = (try os.spawn(&.{"sidecar"}, &env, std.testing.allocator)).pid;
    try std.testing.expectEqual(SimOS.pid_first, leader);
    const node = os.descendant_start(leader);
    try std.testing.expectEqual(leader + 1, node);
    // `node` exits and is reaped by its parent: its pid is a stranger's.
    os.exit(node);
    try std.testing.expectEqual(node, os.stranger_start());
    try std.testing.expectEqual(@as(?posix.pid_t, node), os.group_of(node));

    // The leader exits and is a zombie until reaped: its pid, and its
    // group's number, are held.
    const member = os.descendant_start(leader);
    const member_serial = os.process_of_pid(member).?.serial;
    os.exit(leader);
    try std.testing.expect(os.exit_peek(leader));
    try std.testing.expect(os.stranger_start() != leader);
    // A member that outlives its leader is reached by the group's kill
    // while the zombie holds the number.
    try std.testing.expect(os.running(member_serial) != null);
    try os.signal_group(leader, posix.SIG.KILL);
    try std.testing.expectEqual(@as(?*const SimOS.Process, null), os.running(member_serial));
    try std.testing.expectEqual(supervisor.Exit.unreported, os.reap(leader, {}));
    try std.testing.expectEqual(leader, os.stranger_start());
}
