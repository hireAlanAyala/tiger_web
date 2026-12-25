//! The server's mutations, one at a time: the mutation turn
//! (`Server.mutation_turn`), the time an operation that may write takes
//! with it, and the requests that wait for it
//! (`docs/internal/decision-mutation-turn.md`,
//! `docs/internal/decision-operation-time.md`).
//!
//! The turn and the time are taken in one place (`turn_take`), before
//! any phase of the operation runs and before its first CALL goes out.
//! The time is the clock's, or one millisecond after the last committed
//! mutation's, whichever is later (`StateMachine.mutation_now_ms`).
//! Taken with the turn, it is later than every mutation that committed,
//! and no other can commit before this one ends: the times of the
//! mutations that commit are in the order they commit in, and every
//! phase and every CALL of one operation has one time.
//!
//! Its own file because `server.zig` is near the blob limit. Functions
//! that take the server (`Server.Mutations`), as `server_workers.zig`'s
//! do.

const std = @import("std");
const assert = std.debug.assert;
const http = @import("http.zig");
const parse = @import("parse.zig");
const marks = @import("marks.zig");
// The server's scope: these lines are the server's, wherever they are.
const log = marks.wrap_log(std.log.scoped(.server));

pub fn ServerMutationsType(comptime App: type, comptime Server: type) type {
    return struct {
        const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;
        const PipelineSlot = @typeInfo(@FieldType(Server, "pipeline_slots")).pointer.child;
        const Workers = Server.Workers;

        /// The request may run a mutation: `matched`, the first
        /// operation its path matched, is one, or another route of its
        /// method that its path matches names one (two routes can share
        /// a path, and the handlers' `route` functions tell which one
        /// answers). Known before a CALL goes out, so that the turn and
        /// the time are taken before any phase runs. A read that shares
        /// its path with a mutation takes both, and gives the turn back
        /// when its route result says so (`Server.shm_route_result`).
        ///
        /// Which routes are mutations is known when the server is
        /// compiled: a GET, which the build lets no mutation have, costs
        /// nothing here.
        pub fn request_may_write(
            method: http.Method,
            path: []const u8,
            matched: App.Operation,
        ) bool {
            assert(path.len > 0);
            if (matched.is_mutation()) return true;
            const query_at = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
            switch (method) {
                inline else => |method_request| {
                    inline for (App.routes) |route| {
                        if (comptime route.method == method_request and
                            route.operation.is_mutation())
                        {
                            if (parse.match_route(path[0..query_at], route.pattern) != null) {
                                return true;
                            }
                        }
                    }
                },
            }
            return false;
        }

        /// Give `slot` the turn, which is free, and its operation's time
        /// with it. The slot has taken the clock's (`now_ms`), and
        /// nothing has been given that yet: no query, no CALL, no phase.
        pub fn turn_take(server: *Server, slot: *PipelineSlot) void {
            assert(server.mutation_turn == null);
            assert(server.handle_lock == null);
            assert(slot.kind != .none);
            // A re-render is a read.
            assert(slot.kind != .stream);
            assert(slot.call_number == 0);
            assert(slot.now_ms > 0);
            server.mutation_turn = server.slot_index(slot);
            const now_ms = server.state_machine.mutation_now_ms();
            assert(now_ms >= slot.now_ms);
            slot.now_ms = now_ms;
        }

        /// The slot has the turn.
        pub fn turn_held(server: *const Server, slot: *const PipelineSlot) bool {
            const holder = server.mutation_turn orelse return false;
            return holder == server.slot_index(slot);
        }

        /// Give the turn back, if `slot` has it: its operation is over,
        /// committed or not, or it is a read after all. Whoever calls it
        /// sees to it that the next is woken (`drain_after_dispatch`, or
        /// `tick`).
        pub fn turn_release(server: *Server, slot: *const PipelineSlot) void {
            if (turn_held(server, slot)) server.mutation_turn = null;
            assert(!turn_held(server, slot));
        }

        /// Queue a connection whose request may write behind the
        /// mutation in flight. It holds no slot while it waits;
        /// `resume_waiter` re-dispatches it, oldest first.
        pub fn wait(server: *Server, conn: *Connection) void {
            assert(conn.state == .ready);
            assert(server.mutation_turn != null);
            assert(conn.identity != null);
            // Dispatched from one queue or the other, or fresh: never
            // while it still waits.
            assert(conn.waiting == .none);
            assert(conn.active_next == null);
            conn.waiting = .mutation_turn;
            log.mark.debug("mutation turn: connection waits fd={d}", .{conn.fd});

            if (server.mutation_waiting_tail) |tail| {
                tail.active_next = conn;
            } else {
                server.mutation_waiting_head = conn;
            }
            server.mutation_waiting_tail = conn;
        }

        /// If the mutation turn is free, give it to the next mutation:
        /// an operation submitted for a worker's run, then a cron that
        /// is due, then the queue, in order.
        ///
        /// The first two are only looked for on a poll, and here the
        /// turn passes from one waiter to the next without ever being
        /// seen free on a poll, so they are started first or they would
        /// wait for as long as requests keep coming. Submitted
        /// operations cannot hold requests up for long in turn: each
        /// resolves a dispatch that an earlier committed operation made.
        pub fn resume_waiter(server: *Server) void {
            assert(!server.commit_dispatch_entered);
            assert((server.mutation_waiting_head == null) ==
                (server.mutation_waiting_tail == null));
            if (server.mutation_turn != null) return;

            if (server.sidecar_bus_wired) {
                Workers.submitted_start(server);
                if (server.mutation_turn != null) return;
                Workers.cron_try_start(server);
                if (server.mutation_turn != null) return;
            }

            // Bounded by the queue: each pass takes one connection
            // off it, and a connection is only put back with the turn
            // taken. A re-dispatched request may leave the turn free
            // (no slot for it).
            while (server.mutation_turn == null) {
                const conn = server.mutation_waiting_head orelse return;
                server.mutation_waiting_head = conn.active_next;
                if (server.mutation_waiting_head == null) server.mutation_waiting_tail = null;
                conn.active_next = null;
                assert(conn.waiting == .mutation_turn);
                conn.waiting = .none;
                // Nothing closes a connection that waits with a
                // complete request: it is neither reading nor sending.
                assert(conn.state == .ready);
                server.try_dispatch(conn);
            }
        }
    };
}
