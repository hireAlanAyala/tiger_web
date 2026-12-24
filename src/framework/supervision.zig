//! The wiring between a server and the supervisor of its sidecar
//! processes, which know nothing of each other (`supervisor.zig`). The
//! composition root (main.zig) runs it, and so does the sidecar
//! simulation's harness, against a simulated OS (`sim_os.zig`), so that
//! the seam the tests and the fuzzer check is the one a server runs:
//!
//!   the supervisor starts or reaps a process → `Server.Processes.supervised_*`,
//!       before the server runs again (`processes_tell`)
//!   the server pairs a process                → `Supervisor.notify_paired`
//!   the server asks a kill, by the id          → `Supervisor.kill_process`,
//!       after every call into the server (`kills_carry_out`)
//!   sidecars-restart                           → the server gives up on every
//!       connection, its kills are carried out, the supervisor replaces the rest
//!
//! Ours, not TB's: Vortex's supervisor owns its replicas' processes and
//! talks to them over the network alone; nothing pairs a connection
//! with a process there.
const std = @import("std");
const assert = std.debug.assert;

pub fn SupervisionType(comptime Server: type, comptime Supervisor: type) type {
    return struct {
        const Supervision = @This();
        const connections_max = @typeInfo(@FieldType(Server, "sidecar_channels")).array.len;

        supervisor: Supervisor,
        /// The process each channel had ready when last looked at, by
        /// its id (0 for none): a process newly paired is told to the
        /// supervisor (`paired_notify`).
        paired: [connections_max]u64,

        /// The server is told it is supervised before any process
        /// starts: from then on it pairs only processes it is told of.
        pub fn init(server: *Server, supervisor: Supervisor) Supervision {
            assert(supervisor.processes.len <= connections_max);
            Server.Processes.supervised_enable(server);
            return .{
                .supervisor = supervisor,
                .paired = .{0} ** connections_max,
            };
        }

        /// Start every process, and tell the server of each.
        pub fn start(supervision: *Supervision, server: *Server) !void {
            try supervision.supervisor.spawn_all();
            supervision.processes_tell(server);
        }

        /// The supervisor's tick, between the server's: the processes
        /// paired since the last are told to it, it reaps and starts
        /// again, and the server is told of each it reaped and started,
        /// before it runs again.
        pub fn tick(supervision: *Supervision, server: *Server, tick_count: u64) void {
            supervision.paired_notify(server);
            supervision.supervisor.tick(tick_count);
            supervision.processes_tell(server);
        }

        /// Carry out the kills the server asked for (`Server.sidecar_kill_take`),
        /// by the id of each process: called after every call into the
        /// server, so that each kill follows its ask in the same turn of
        /// the loop, before the supervisor's tick reaps anything and
        /// before the server runs again; `Server.tick` asserts all were
        /// taken. How many.
        pub fn kills_carry_out(
            supervision: *Supervision,
            server: *Server,
            reason: Supervisor.Process.KillReason,
        ) u8 {
            var count: u8 = 0;
            while (server.sidecar_kill_take()) |id| {
                supervision.supervisor.kill_process(id, reason);
                count += 1;
            }
            assert(count <= connections_max);
            return count;
        }

        /// `sidecars-restart`: every sidecar process is replaced by one
        /// started now. The server gives up on every connection and asks
        /// each paired process's kill (`Server.Processes.sidecars_restart`,
        /// which says what becomes of the work they held); the kills are
        /// carried out at once, before the server runs again, and the
        /// supervisor kills what has paired with no connection yet and
        /// starts each again after its reap, with no backoff
        /// (`Supervisor.restart`). How many connections were given up on.
        pub fn restart(supervision: *Supervision, server: *Server, tick_count: u64) u8 {
            const connections = Server.Processes.sidecars_restart(server);
            _ = supervision.kills_carry_out(server, .restart);
            supervision.supervisor.restart(tick_count);
            return connections;
        }

        /// Tell the supervisor of each sidecar process the server paired
        /// since the last look (`Supervisor.notify_paired`): it started,
        /// and its backoff is reset.
        fn paired_notify(supervision: *Supervision, server: *const Server) void {
            for (&server.sidecar_channels, &supervision.paired) |*channel, *seen| {
                const process: u64 = if (channel.ready) channel.process else 0;
                if (process == seen.*) continue;
                seen.* = process;
                if (process == 0) continue;
                supervision.supervisor.notify_paired(process);
            }
        }

        /// Tell the server of each process the supervisor started or
        /// reaped since the last look: what it holds for each of the
        /// supervisor's places is that place's child, running and not
        /// reaped, or nothing. A reap is told before a start in the same
        /// place, and both before the server runs again: the server
        /// never checks a READY against a group whose leader was reaped.
        fn processes_tell(supervision: *Supervision, server: *Server) void {
            for (supervision.supervisor.processes, 0..) |*process, index| {
                const place: u8 = @intCast(index);
                const told = server.supervised.places[place];
                const running = process.state == .running;
                if (told) |supervised| {
                    if (running and supervised.id == process.id) {
                        assert(supervised.group == process.group);
                        continue;
                    }
                    Server.Processes.supervised_reaped(server, place);
                }
                if (running) {
                    Server.Processes.supervised_started(server, place, .{
                        .id = process.id,
                        .role = process.role,
                        .group = process.group,
                    });
                }
            }
            // Pair: the server holds each running child, and nothing
            // for a place whose child is reaped.
            const places = server.supervised.places[0..supervision.supervisor.processes.len];
            for (supervision.supervisor.processes, places) |*process, place| {
                if (process.state == .running) {
                    assert(place.?.id == process.id);
                } else {
                    assert(place == null);
                }
            }
        }
    };
}
