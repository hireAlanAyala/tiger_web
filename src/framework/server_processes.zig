//! The server's side of its sidecar processes' kills. A worker process
//! is paired only if the kernel named its process
//! (`sidecar_worker_unkillable`). A connection given up on
//! (`terminate_sidecar_connection`), a worker process that did not stop
//! its run within the grace (`sidecar_kill_ask`), one whose run did not
//! end cleanly (`worker_process_replace`) and one whose connection
//! closed with no word of the server's (`sidecar_worker_closed`) have
//! their kill recorded, once a connection (`sidecar_kill_record`); so
//! has every one at a restart of them all (`sidecars_restart`). The
//! server makes no syscall to kill: whoever runs it takes each kill
//! (`Server.sidecar_kill_take`, in `server.zig`, with
//! `sidecar_kill_waits` and `tick`'s check that every kill was taken).
//! Its own file because `server.zig` is near the blob limit. Functions
//! that take the server (`Server.Processes`).

const std = @import("std");
const assert = std.debug.assert;
const marks = @import("marks.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

pub fn ServerProcessesType(comptime Server: type) type {
    return struct {
        const sidecar_connections_max =
            @typeInfo(@FieldType(Server, "sidecar_channels")).array.len;

        /// Whether the worker process on `connection_index` is one the
        /// server could not kill, having said so in the log. A run past
        /// its deadline is stopped by killing its process, named by the
        /// pid the kernel gave for its connection. A worker process with
        /// none could not be stopped, and the close of its connection
        /// (all the server could do) would free its run's slot while its
        /// function may still run (`Workers.workers_of_ended_process`).
        pub fn sidecar_worker_unkillable(server: *const Server, connection_index: u8) bool {
            assert(connection_index < sidecar_connections_max);
            if (server.sidecar_bus.connections[connection_index].peer_pid != null) return false;
            log.mark.warn("sidecar: slot {d}: a worker process, and the kernel gave no " ++
                "process for its connection: one the server could not kill if a run of it " ++
                "did not stop. Refusing to pair", .{connection_index});
            return true;
        }

        /// The connection of the worker process on `connection_index`
        /// has closed, and the close is about to free the entry of the
        /// run out to it (`Workers.workers_of_ended_process`). Freed is
        /// right only for a process that is gone: one whose function
        /// still runs would read and write the slot the entry gives to
        /// another run (I7, I8). The server asked its kill if it ended
        /// the connection itself (`terminate_sidecar_connection`). Any
        /// other close asks it here: one the bus made on its own (a
        /// frame it could not read: `crc_error`, `oversized`,
        /// `buffer_full`), a socket error, or the end of the socket,
        /// which the SDK closes only as it exits, but which proves
        /// nothing of a process that stays (another process holding
        /// its socket, a function that closed it). The kill is taken
        /// before the server runs again (main.zig), and no run is sent
        /// until it is (`Workers.dispatch_pending_workers`).
        pub fn sidecar_worker_closed(server: *Server, connection_index: u8) void {
            assert(server.sidecar_bus.connections[connection_index].state == .closed);
            const channel = &server.sidecar_channels[connection_index];
            assert(channel.role == .worker);
            assert(channel.process != 0);
            // Pair: READY pairs a worker process only with a pid
            // (`sidecar_worker_unkillable`), kept on its channel.
            assert(channel.worker_pid > 0);
            if (channel.kill_asked) {
                // Pair: the server gave up on it, and it is not ready.
                assert(!channel.ready);
                return;
            }
            log.mark.info("sidecar: worker process 0x{x} on slot {d}: its connection " ++
                "closed with no word of the server's: it is killed, so that nothing of " ++
                "its run runs on", .{ channel.process, connection_index });
            sidecar_kill_record(server, connection_index, channel.worker_pid);
        }

        /// Record the kill of the process on `connection_index`, named
        /// by `pid`, for whoever runs the server to take
        /// (`sidecar_kill_take`). Once per connection (`kill_asked`).
        fn sidecar_kill_record(server: *Server, connection_index: u8, pid: std.posix.pid_t) void {
            assert(connection_index < sidecar_connections_max);
            assert(pid > 0);
            const channel = &server.sidecar_channels[connection_index];
            assert(!channel.kill_asked);
            // Pair with `tick`: a kill of the connection that held this
            // index before was taken before the index was accepted again.
            assert(server.sidecar_kills[connection_index] == null);
            server.sidecar_kills[connection_index] = pid;
            channel.kill_asked = true;
        }

        /// Give up on a live sidecar for cause (a response timeout, a
        /// protocol violation): its process is to be killed, and its
        /// connection is terminated. Not ready from now on, so no new
        /// work is given to a process that is going; on_close fires (at
        /// once or later) and recovers any slots holding the channel.
        ///
        /// The kill is asked for before the close. A healthy sidecar
        /// would exit on the close alone; one stuck in a synchronous
        /// loop never sees it.
        ///
        /// A READY refused does not come here: that sidecar is healthy
        /// and exits when its socket closes.
        pub fn terminate_sidecar_connection(server: *Server, connection_idx: u8) void {
            assert(server.sidecar_bus_wired);
            assert(connection_idx < sidecar_connections_max);
            const connection = &server.sidecar_bus.connections[connection_idx];
            const channel = &server.sidecar_channels[connection_idx];
            // Asked once for a connection. One the bus is terminating on
            // its own (a frame it could not read) is asked here too: it
            // still has its pid, which it forgets as it closes.
            if (!channel.kill_asked) {
                if (connection.peer_pid) |pid| {
                    assert(connection.state != .closed);
                    // Pair: kept from READY (`SidecarChannel.worker_pid`).
                    if (channel.role == .worker and channel.process != 0) {
                        assert(channel.worker_pid == pid);
                    }
                    sidecar_kill_record(server, connection_idx, pid);
                } else if (connection.state == .connected) {
                    // Pair: a worker process is paired only with a pid
                    // (`sidecar_ready_refused`): its close frees its
                    // run's slot, which is right only for one killed.
                    assert(!(channel.ready and channel.role == .worker));
                    log.mark.warn("sidecar: connection {d} is given up on; the kernel gave " ++
                        "no process for it, so none is killed", .{connection_idx});
                }
            }
            channel.ready = false;
            server.sidecar_bus.terminate_connection(connection_idx);
        }

        /// Every sidecar process is replaced by one started now, from
        /// the code on the disk: the admin socket's `sidecars-restart`
        /// (`tiger-web dev`, after a handler changed). Each connection
        /// not yet closed is given up on, as one is for cause
        /// (`terminate_sidecar_connection`): not ready from now on, so
        /// that no CALL goes to the code being replaced, and its
        /// process's kill asked, once. What a process held comes to
        /// what it comes to at any process's end, at its close, read in
        /// the IO after this (`sidecar_on_close`): a request waiting on
        /// it is answered the failure page, nothing applied; a worker's
        /// run ends `no_answer` and its failure operation is submitted,
        /// to a request process started in its place; an operation a
        /// run submitted is sent again, a counted loss
        /// (`Workers.submitted_let_go`). No worker's run is run again,
        /// and none is sent until the kills are taken
        /// (`Workers.dispatch_pending_workers`). The processes that
        /// hold no connection (still starting, or waiting to be started
        /// again) are the supervisor's to replace (`Supervisor.restart`,
        /// in main.zig). How many connections were given up on.
        pub fn sidecars_restart(server: *Server) u8 {
            assert(server.sidecar_bus_wired);
            var count: u8 = 0;
            for (&server.sidecar_bus.connections, 0..) |*connection, index| {
                if (connection.state == .closed) continue;
                terminate_sidecar_connection(server, @intCast(index));
                assert(connection.state != .connected);
                count += 1;
            }
            const connections = &server.sidecar_bus.connections;
            for (&server.sidecar_channels, connections) |*channel, *connection| {
                assert(!channel.ready);
                // Pair: every process that holds a connection, and has a
                // pid, is to be killed.
                if (connection.state != .closed and connection.peer_pid != null) {
                    assert(channel.kill_asked);
                }
            }
            log.mark.info("sidecar: restart asked: {d} connections given up on, their processes " ++
                "killed", .{count});
            return count;
        }

        /// The worker process `process` did not stop its run within the
        /// grace (`Workers.check_worker_deadlines`): it is killed, and
        /// its connection terminated, so that its close frees the run's
        /// entry (`Workers.workers_of_ended_process`). Asked once for a
        /// process (I9): its entry is marked (`stop_overdue`), and a
        /// connection's kill is asked once (`SidecarChannel.kill_asked`),
        /// its close asking none after this.
        pub fn sidecar_kill_ask(server: *Server, process: u64) void {
            assert(server.sidecar_bus_wired);
            assert(process != 0);
            for (&server.sidecar_channels, 0..) |*channel, index| {
                if (channel.process != process) continue;
                // Pair: a close resets the channel and frees the
                // process's entries, so the one that is stopping names
                // a process still connected and ready.
                assert(channel.ready);
                assert(channel.role == .worker);
                terminate_sidecar_connection(server, @intCast(index));
                assert(!channel.ready);
                return;
            }
            unreachable;
        }

        /// The worker process `process` is given no other run: its
        /// last did not end cleanly (it threw, its answer broke the
        /// protocol, or the server ended it: a deadline, a query past
        /// the most), and timers, promises or module state it left
        /// behind could reach into the next. Its connection is ended
        /// and its kill asked, as for one given up on
        /// (`terminate_sidecar_connection`); whoever started it starts
        /// a fresh one (the supervisor: `supervisor.zig`). One already
        /// being given up on is going already. Called once its entry is
        /// released, so it is idle: nothing of a run is lost with it.
        pub fn worker_process_replace(server: *Server, process: u64) void {
            assert(server.sidecar_bus_wired);
            assert(process != 0);
            assert(server.worker_dispatch.idle(process));
            for (&server.sidecar_channels, 0..) |*channel, index| {
                if (channel.process != process) continue;
                // Pair: a close resets the channel, and comes between
                // polls (`sidecar_on_close`), while the entry of this
                // process was released in the poll that took it.
                assert(channel.role == .worker);
                if (channel.ready) {
                    log.mark.info("sidecar: worker process 0x{x}: its run did not end " ++
                        "cleanly: it is replaced before it runs another", .{process});
                    terminate_sidecar_connection(server, @intCast(index));
                }
                assert(!channel.ready);
                return;
            }
            unreachable;
        }
    };
}
