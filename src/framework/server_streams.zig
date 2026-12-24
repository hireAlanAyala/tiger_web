//! The server's side of live updates (`docs/internal/decision-live-updates.md`):
//! the streams' bookkeeping (`live.zig`) bound to the connections that
//! carry them. Its own file because `server.zig` is near the blob
//! limit; the server holds one (`Server.live`) and calls it at the
//! points of a stream's life:
//!
//! - `open`: a Datastar GET over HTTP/1.1 routed to a live operation,
//!   at its first dispatch, before any handler runs.
//! - `first_render_end`: the request that opened the stream ended,
//!   with a page or not.
//! - `stream_connection`, `rerender_end`: the stream `Streams.next`
//!   named is rendered again, from its connection's request; the
//!   re-render ended, with a page or not.
//! - `sent`: a stream's send ended (`on_stream_sent_fn`).
//! - `connection_closed`: a connection is free (`on_close_fn`).
//! - `visitor_end`: a session change committed for a visitor.
//! - `user_end`: a revoke of a user committed.
//! - `periodic`: every tick, heartbeats, the streams that have lived
//!   their time or whose send is overdue, and the refusals held their
//!   time.
//! - `refusal_sent`: a refused request's answer is sent; its hold
//!   begins (`constants.live_refusal_hold_ms`).
//! - `place_release_unrendered`: a request that took a place is
//!   refused before its first render started.
//! - `replace`: the engine's stream request with the key of an open
//!   stream (visitor, page, operation) ends that stream first.
//!
//! The engine's stream the server ends, and the engine's request it
//! refuses, end cleanly: the terminating chunk is sent
//! (`Connection.stream_finish`), and the connection is held while it is
//! (`ending_hold`), cut if its hold ends first. A Datastar stream is cut.
//!
//! What a connection holds is its `Place`, kept here by the
//! connection's index in the server's pool: the one record of which
//! connection carries which stream. A stream ended by the server while
//! its request has not been answered yet (it waits for a slot, or its
//! first render is in flight) leaves the place `ended`: its request is
//! told to ask again, as a refusal is, never given a stream (nor the
//! failure page: `stream_first_render_failed` in `server_stream_renders.zig`).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const live = @import("live.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.streams));

const streams_max = constants.live_streams_max;
const connections_max = constants.connections_max;

/// `operations_count`: the count of the project's operations, whose
/// values are below it (`live.StreamsType`).
pub fn ServerStreamsType(comptime Connection: type, comptime operations_count: u16) type {
    return struct {
        const ServerStreams = @This();
        pub const Streams = live.StreamsType(operations_count);

        streams: Streams,
        /// What each connection holds, by its index in the server's
        /// pool (`Server.connections`).
        places: [connections_max]Place,
        /// The refusals held open (`Connection.State.refusing`), and the
        /// engine's connections ending (`.ending`), by
        /// connection index, in the order their answers were sent: a
        /// list linked both ways, so that a client that leaves during
        /// its hold is taken out at once, and every hold lasts the same
        /// time, so the oldest ends first and `periodic` looks only at
        /// the head. Ours, not TigerBeetle's.
        holds: [connections_max]Hold,
        hold_head: ?u8,
        hold_tail: ?u8,
        holds_count: u32,

        pub const Place = union(enum) {
            none,
            /// The stream this connection's request opened, and carries
            /// once it is answered: open in `streams`.
            held: u8,
            /// The server ended the stream before the request was
            /// answered: it is told to ask again. Its
            /// first render, if in flight, runs on (`Streams.close`).
            ended,
        };

        pub const Hold = struct {
            held: bool,
            /// The tick its answer was sent.
            sent: u32,
            prev: ?u8,
            next: ?u8,
        };

        const hold_free: Hold = .{ .held = false, .sent = 0, .prev = null, .next = null };

        pub fn init(server_streams: *ServerStreams, tick: u32) void {
            server_streams.streams.init(tick);
            server_streams.places = .{Place.none} ** connections_max;
            server_streams.holds = .{hold_free} ** connections_max;
            server_streams.hold_head = null;
            server_streams.hold_tail = null;
            server_streams.holds_count = 0;
        }

        /// The request on `conn` is about to be told to ask again, with
        /// no render of its stream in flight: no sidecar was ready, or
        /// no slot, its wait passed the deadline, or its render ended
        /// (its slot is let go before its client is answered:
        /// `Server.cancel_slot`). The stream it opened, if it still holds
        /// one, is over now, and a place the server ended is let go: a
        /// refusal never holds a place.
        pub fn place_release_unrendered(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            tick: u32,
        ) void {
            const place = &server_streams.places[index(connections, conn)];
            switch (place.*) {
                .none, .ended => {},
                .held => |stream| {
                    const entry = &server_streams.streams.entries[stream];
                    assert(!entry.rendered);
                    assert(!entry.rendering);
                    server_streams.streams.close(stream, tick);
                },
            }
            place.* = .none;
        }

        /// The refusal on `conn` is sent: its hold begins, last in line.
        pub fn refusal_sent(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            tick: u32,
        ) void {
            assert(conn.state == .refusing);
            server_streams.hold_begin(connections, conn, tick);
        }

        /// The engine's connection on `conn` is ending (its stream ended
        /// by the server, or its request refused): held as a refusal is,
        /// so that a client that reads nothing more is cut at the hold's
        /// end (`periodic`). Ours.
        pub fn ending_hold(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            tick: u32,
        ) void {
            assert(conn.state == .ending);
            assert(conn.stream_client() == .engine);
            server_streams.hold_begin(connections, conn, tick);
        }

        fn hold_begin(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            tick: u32,
        ) void {
            assert(conn.state == .refusing or conn.state == .ending);
            const connection_index: u8 = @intCast(index(connections, conn));
            const hold = &server_streams.holds[connection_index];
            assert(!hold.held);
            // Pair: a refusal holds no place (`place_release_unrendered`),
            // nor does a connection ending (`end_how`).
            assert(server_streams.places[connection_index] == .none);
            hold.* = .{
                .held = true,
                .sent = tick,
                .prev = server_streams.hold_tail,
                .next = null,
            };
            if (server_streams.hold_tail) |tail| {
                assert(server_streams.holds[tail].next == null);
                server_streams.holds[tail].next = connection_index;
            } else {
                assert(server_streams.hold_head == null);
                server_streams.hold_head = connection_index;
            }
            server_streams.hold_tail = connection_index;
            server_streams.holds_count += 1;
            assert(server_streams.holds_count <= connections_max);
        }

        fn hold_unlink(server_streams: *ServerStreams, connection_index: u8) void {
            const hold = &server_streams.holds[connection_index];
            assert(hold.held);
            assert(server_streams.holds_count > 0);
            if (hold.prev) |prev| {
                server_streams.holds[prev].next = hold.next;
            } else {
                assert(server_streams.hold_head.? == connection_index);
                server_streams.hold_head = hold.next;
            }
            if (hold.next) |next| {
                server_streams.holds[next].prev = hold.prev;
            } else {
                assert(server_streams.hold_tail.? == connection_index);
                server_streams.hold_tail = hold.prev;
            }
            hold.* = hold_free;
            server_streams.holds_count -= 1;
        }

        /// A place for the ready stream request on `conn`, routed to
        /// `operation`, or the retry its refusal is told.
        pub fn open(
            server_streams: *ServerStreams,
            connections: []Connection,
            conn: *Connection,
            operation: u16,
            tick: u32,
            random: u64,
        ) Streams.Open {
            assert(conn.state == .ready);
            const place = &server_streams.places[index(connections, conn)];
            assert(place.* == .none);
            const identity = conn.identity.?;
            // The engine's stream of the same key is replaced by a
            // request that is given a place, once that request's first
            // page is sent (`Streams.replace_take`, `replaced_end`): one
            // refused, or never given its page, leaves the page its
            // stream.
            var replacing: ?u8 = null;
            // A request of the key that is itself waiting for its first
            // page is the client's no longer once this one is admitted,
            // and this one replaces the stream it would have.
            var ending: ?u8 = null;
            const entries = &server_streams.streams.entries;
            if (server_streams.key_held(connections, conn, operation)) |held| {
                replacing = held;
                if (!entries[held].rendered) {
                    if (entries[held].replaces) |older| {
                        replacing = older;
                        ending = held;
                    }
                }
            }
            // Decided first, with nothing changed: only a request that
            // is admitted ends the one waiting before it.
            const decision = server_streams.streams.open_decide(
                tick,
                identity.visitor,
                identity.user,
                operation,
                replacing,
                ending,
            );
            switch (decision) {
                .admit => if (ending) |pending| {
                    log.mark.debug("stream: a request of its key pending, ended stream={d}", .{
                        pending,
                    });
                    server_streams.end(connections, pending, tick);
                    assert(entries[replacing.?].replaced_by == null);
                    ending = null;
                },
                .paused, .session, .room => if (replacing) |kept| {
                    log.mark.debug("stream: a request of its key refused, kept stream={d}", .{
                        kept,
                    });
                },
            }
            const opened = server_streams.streams.open_commit(
                tick,
                decision,
                identity.visitor,
                identity.user,
                operation,
                random,
                replacing,
                ending,
            );
            assert((decision == .admit) == (opened == .stream));
            switch (opened) {
                .stream => |stream| {
                    place.* = .{ .held = stream };
                    log.debug("stream: opened stream={d} fd={d}", .{ stream, conn.fd });
                },
                .refused => |retry_ms| log.mark.debug(
                    "stream: refused for no place fd={d} retry={d}ms",
                    .{ conn.fd, retry_ms },
                ),
                .paused => |retry_ms| log.mark.debug(
                    "stream: refused, its operation is paused fd={d} retry={d}ms",
                    .{ conn.fd, retry_ms },
                ),
                .session => |retry_ms| log.mark.debug(
                    "stream: refused, its cookie crossed a session change fd={d} retry={d}ms",
                    .{ conn.fd, retry_ms },
                ),
            }
            return opened;
        }

        /// The open stream with the key of the engine's stream request on
        /// `conn`, if one is: its visitor's, its page's (`Kissly-Request`)
        /// and of `operation` (`docs/plans/client-travel.md`, section 5).
        /// A call of a page's live operation replaces its page's stream.
        /// One place a key: every open looks here first.
        fn key_held(
            server_streams: *const ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            operation: u16,
        ) ?u8 {
            const engine = switch (conn.request.?.client) {
                .engine_stream => |request| request,
                .datastar => return null,
                .navigation, .engine_call => unreachable,
            };
            const visitor = conn.identity.?.visitor;
            for (server_streams.places, connections) |place, *other| {
                const stream = switch (place) {
                    .held => |held| held,
                    .none, .ended => continue,
                };
                // A held place's connection holds its stream's request.
                const other_engine = switch (other.request.?.client) {
                    .engine_stream => |request| request,
                    .datastar => continue,
                    .navigation, .engine_call => unreachable,
                };
                if (other_engine.page != engine.page) continue;
                const entry = &server_streams.streams.entries[stream];
                if (entry.visitor != visitor) continue;
                if (entry.operation != operation) continue;
                // One being replaced: its key's newest is the other.
                if (entry.replaced_by != null) continue;
                // Pair: one place a key, but for a pair being replaced.
                assert(other != conn);
                assert(entry.state == .open);
                return stream;
            }
            return null;
        }

        pub fn place_of(
            server_streams: *const ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
        ) Place {
            return server_streams.places[index(connections, conn)];
        }

        /// The request on `conn` held a place the server ended before
        /// its render started: it holds none now, and is told to ask
        /// again.
        pub fn ended_take(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
        ) bool {
            const place = &server_streams.places[index(connections, conn)];
            if (place.* != .ended) return false;
            assert(conn.state == .ready);
            place.* = .none;
            return true;
        }

        /// The first render of the stream `conn` holds, its request,
        /// ended. `.send`: answer it with `stream_open`. `.closed`: the
        /// render failed, or the stream was ended while it ran; the
        /// connection holds no place now, and its request is told to
        /// ask again, if it is not answered or gone already (a slot
        /// cancelled answers first, then is reset).
        pub fn first_render_end(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            stream: u8,
            tick: u32,
            now_ns: u64,
            rendered: Streams.Rendered,
        ) Streams.RenderEnd {
            const place = &server_streams.places[index(connections, conn)];
            switch (place.*) {
                .held => |held| assert(held == stream),
                .ended => {},
                .none => unreachable,
            }
            assert(!server_streams.streams.entries[stream].rendered);
            const ended = server_streams.streams.render_end(stream, tick, now_ns, rendered);
            if (place.* == .ended) assert(ended == .closed);
            switch (ended) {
                .send => {
                    assert(place.* == .held);
                    assert(conn.state == .ready);
                },
                .closed => {
                    if (place.* == .ended) {
                        log.mark.debug("stream: ended while its first render ran", .{});
                    }
                    place.* = .none;
                },
                // A first render is never compared, never backs off,
                // and is not counted as a re-render that failed.
                .unchanged, .failed, .ended => unreachable,
            }
            return ended;
        }

        /// The first page of `stream` was sent: the stream of its key it
        /// replaces, if any, ends now, with its terminating chunk. Until
        /// now it kept its place and drew its page, and a request that
        /// failed before its page left it so.
        pub fn replaced_end(
            server_streams: *ServerStreams,
            connections: []Connection,
            stream: u8,
            tick: u32,
        ) void {
            const old = server_streams.streams.replace_take(stream) orelse return;
            log.mark.debug("stream: replaced by a request of its key stream={d}", .{old});
            server_streams.end(connections, old, tick);
        }

        /// The re-render of `stream`, on `conn`, ended. A stream its
        /// client ended (its connection closes, or is closed) is over
        /// first, so nothing more is sent on it; one the server ended
        /// holds no place already (`end`). `.send`: send the page as
        /// the stream's next event. `.ended`: its re-renders failed too
        /// often; the stream is cut here, without the terminating chunk.
        pub fn rerender_end(
            server_streams: *ServerStreams,
            connections: []Connection,
            conn: *Connection,
            stream: u8,
            tick: u32,
            now_ns: u64,
            rendered: Streams.Rendered,
        ) Streams.RenderEnd {
            const place = &server_streams.places[index(connections, conn)];
            assert(server_streams.streams.entries[stream].rendered);
            switch (place.*) {
                .held => |held| {
                    assert(held == stream);
                    // A client that ended the stream while it renders:
                    // with no send of its stream in progress
                    // (`Streams.next`) its connection is freed at once,
                    // never left closing, and its close cancels this
                    // render before it lets go of the place
                    // (`on_connection_close`, then `connection_closed`).
                    if (conn.state != .streaming) {
                        assert(conn.state == .free);
                        server_streams.streams.close(stream, tick);
                        place.* = .none;
                    }
                },
                .none => assert(server_streams.streams.entries[stream].state == .ending),
                // Only a first render's request is answered later.
                .ended => unreachable,
            }
            const ended = server_streams.streams.render_end(stream, tick, now_ns, rendered);
            if (place.* == .none) {
                assert(ended == .closed);
            } else {
                assert(ended != .closed);
                assert(conn.state == .streaming);
            }
            if (ended == .ended) {
                assert(rendered != .page);
                log.mark.warn("stream: ended after {d} re-renders in a row failed stream={d} " ++
                    "fd={d}", .{ constants.live_rerender_failures_max, stream, conn.fd });
                place.* = .none;
                server_streams.stream_close(connections, conn, tick);
            }
            return ended;
        }

        /// The connection that carries `stream`.
        pub fn stream_connection(
            server_streams: *const ServerStreams,
            connections: []Connection,
            stream: u8,
        ) *Connection {
            assert(connections.len == connections_max);
            assert(server_streams.streams.entries[stream].state == .open);
            return &connections[server_streams.connection_of(stream)];
        }

        /// A send of the stream on `conn` ended.
        pub fn sent(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            tick: u32,
        ) void {
            assert(conn.state == .streaming);
            const stream = switch (server_streams.places[index(connections, conn)]) {
                .held => |held| held,
                .none, .ended => unreachable,
            };
            server_streams.streams.send_end(stream, tick);
        }

        /// `conn` is free: the stream it held, if any, is over. Exactly
        /// once per stream: one the server ended holds no place.
        pub fn connection_closed(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            tick: u32,
        ) void {
            assert(conn.state == .free);
            const connection_index: u8 = @intCast(index(connections, conn));
            const place = &server_streams.places[connection_index];
            switch (place.*) {
                .none, .ended => {},
                .held => |stream| {
                    assert(server_streams.streams.entries[stream].state == .open);
                    server_streams.streams.close(stream, tick);
                },
            }
            place.* = .none;
            // A client that left during its refusal's hold.
            if (server_streams.holds[connection_index].held) {
                server_streams.hold_unlink(connection_index);
            }
        }

        /// End `stream` from the server's side: in the bookkeeping now,
        /// and on its connection: a Datastar stream is cut without the
        /// terminating chunk, the engine's ended with it (`stream_close`);
        /// a request not answered yet is told to ask
        /// again (`ended`); a connection the client has
        /// already ended is waited for (`connection_closed`).
        pub fn end(
            server_streams: *ServerStreams,
            connections: []Connection,
            stream: u8,
            tick: u32,
        ) void {
            server_streams.end_how(connections, stream, tick, .clean);
        }

        /// As `end`, `.cut` for a stream whose send is overdue: no chunk
        /// is sent to a reader that reads nothing.
        fn end_how(
            server_streams: *ServerStreams,
            connections: []Connection,
            stream: u8,
            tick: u32,
            how: enum { clean, cut },
        ) void {
            const connection_index = server_streams.connection_of(stream);
            const conn = &connections[connection_index];
            const place = &server_streams.places[connection_index];
            server_streams.streams.close(stream, tick);
            switch (conn.state) {
                .streaming => {
                    place.* = .none;
                    switch (how) {
                        .clean => server_streams.stream_close(connections, conn, tick),
                        .cut => conn.stream_end(),
                    }
                },
                .closing => place.* = .none,
                .ready, .sending => place.* = .ended,
                // A refusal holds no place (`place_release_unrendered`),
                // nor a connection ending.
                .free, .receiving, .sending_file, .refusing, .ending => unreachable,
            }
        }

        /// The streaming connection `conn`, whose place is let go, is
        /// ended by the server: the engine's with its terminating chunk,
        /// held while it is sent (`ending_hold`); a Datastar stream cut.
        fn stream_close(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *Connection,
            tick: u32,
        ) void {
            assert(conn.state == .streaming);
            assert(server_streams.places[index(connections, conn)] == .none);
            switch (conn.stream_client()) {
                .datastar => return conn.stream_end(),
                .engine => conn.stream_finish(),
            }
            // The chunk may be sent, and the connection ended (its
            // socket shut down, `.closing`), within the call.
            if (conn.state == .ending) server_streams.ending_hold(connections, conn, tick);
        }

        /// A session change committed for `visitor`, who has `user` now
        /// (zero after a sign-out): its streams end, and for
        /// `live_session_window_ms` a stream request of it whose cookie
        /// names another user is refused (`Streams.open_decide`).
        pub fn visitor_end(
            server_streams: *ServerStreams,
            connections: []Connection,
            visitor: u128,
            user: u128,
            tick: u32,
        ) void {
            assert(visitor != 0);
            if (server_streams.streams.session_changed(tick, visitor, user)) {
                log.mark.warn("stream: session changes over {d} in {d} ms: the oldest is " ++
                    "dropped before its window ends", .{
                    constants.live_session_changes_max,
                    constants.live_session_window_ms,
                });
            }
            var iterator = server_streams.streams.visitor_streams(visitor);
            while (iterator.next()) |stream| {
                log.mark.debug("stream: ended by a session change stream={d}", .{stream});
                server_streams.end(connections, stream, tick);
            }
        }

        /// A revoke of `user` committed: every stream whose cookie named
        /// the user ends, on any browser, and is opened again with the
        /// cookie, which names nobody now (`decision-sessions.md`). No
        /// window: a request whose cookie names the user is resolved to
        /// nobody from the commit on (`resolve_identity`), and a stream's
        /// identity is resolved when it opens, in the same call.
        pub fn user_end(
            server_streams: *ServerStreams,
            connections: []Connection,
            user: u128,
            tick: u32,
        ) void {
            assert(user != 0);
            var iterator = server_streams.streams.user_streams(user);
            while (iterator.next()) |stream| {
                log.mark.debug("stream: ended by a revoke stream={d}", .{stream});
                server_streams.end(connections, stream, tick);
            }
        }

        /// Every tick: the streams that lived their time or whose send
        /// is overdue end, and those quiet for the heartbeat's period
        /// are sent one. Each loop ends a stream or starts a send per
        /// pass, so it ends within a pass per place. Returns the streams
        /// ended for a send overdue, for the server to count.
        pub fn periodic(
            server_streams: *ServerStreams,
            connections: []Connection,
            tick_now: u32,
        ) u32 {
            var send_overdue: u32 = 0;
            for (0..streams_max + 1) |_| {
                const stream = server_streams.streams.expired_next(tick_now) orelse break;
                log.mark.debug("stream: lived its time stream={d}", .{stream});
                server_streams.end(connections, stream, tick_now);
            } else unreachable;
            // Before the heartbeats: a heartbeat is never started on a
            // stream whose send is in progress, overdue or not.
            for (0..streams_max + 1) |_| {
                const stream = server_streams.streams.send_overdue_next(tick_now) orelse break;
                log.mark.warn("stream: its send took over {d} ms, ended stream={d}", .{
                    constants.live_send_max_ms,
                    stream,
                });
                server_streams.end_how(connections, stream, tick_now, .cut);
                send_overdue += 1;
            } else unreachable;
            for (0..streams_max + 1) |_| {
                const stream = server_streams.streams.heartbeat_next(tick_now) orelse break;
                const conn = &connections[server_streams.connection_of(stream)];
                // A heartbeat is named only with no send in progress, and
                // a held place's connection is closing only while one is
                // (`invariants`).
                assert(conn.state == .streaming);
                server_streams.streams.heartbeat_start(stream, tick_now);
                if (conn.stream_heartbeat() == .sent) {
                    server_streams.sent(connections, conn, tick_now);
                }
            } else unreachable;
            // The refusals held their time, oldest first: every hold is
            // as long, so the first not over ends the pass.
            for (0..connections_max + 1) |_| {
                const head = server_streams.hold_head orelse break;
                const elapsed = tick_now -% server_streams.holds[head].sent;
                // Ticks only move on, and a hold is ended within a tick
                // of its time.
                assert(elapsed < 1 << 31);
                if (elapsed < constants.live_refusal_hold_ticks) break;
                server_streams.hold_unlink(head);
                const conn = &connections[head];
                // A client that left is not free yet: its connection
                // waits for the kernel's completions, and is over.
                switch (conn.state) {
                    .refusing => conn.refusal_end(),
                    .ending => conn.ending_cut(),
                    .closing => {},
                    .free, .receiving, .ready, .sending, .sending_file, .streaming => {
                        unreachable;
                    },
                }
            } else unreachable;
            return send_overdue;
        }

        /// The streams that hold a place, ending ones too.
        pub fn open_count(server_streams: *const ServerStreams) u32 {
            var count: u32 = 0;
            for (&server_streams.streams.entries) |*entry| {
                count += @intFromBool(entry.state != .free);
            }
            return count;
        }

        /// Each open stream is held by exactly one connection, and each
        /// held place names an open stream on a live connection.
        pub fn invariants(
            server_streams: *const ServerStreams,
            connections: []const Connection,
            tick_now: u32,
        ) void {
            assert(connections.len == connections_max);
            server_streams.streams.invariants();
            var holders: [streams_max]u8 = .{0} ** streams_max;
            for (&server_streams.places, connections) |place, *conn| {
                switch (place) {
                    .none => assert(conn.state != .streaming),
                    .ended => {
                        assert(conn.state == .ready or conn.state == .sending);
                    },
                    .held => |stream| {
                        holders[stream] += 1;
                        const entry = &server_streams.streams.entries[stream];
                        // Every close lets go of the place it ends.
                        assert(entry.state == .open);
                        assert(conn.state != .free);
                        assert(conn.state != .receiving);
                        // A refusal holds no place.
                        assert(conn.state != .refusing);
                        assert(conn.state != .ending);
                        if (conn.state == .streaming) assert(entry.rendered);
                        // A client's end frees its connection at once
                        // unless a send is in flight (`terminate`), and
                        // a send's error leaves it in progress here,
                        // never ended (`Streams.send_end`): a closing
                        // connection that holds a place has a send.
                        if (conn.state == .closing) {
                            assert(entry.rendered);
                            assert(entry.sending);
                        }
                    },
                }
            }
            server_streams.invariants_holds(connections, tick_now);
            for (&server_streams.streams.entries, holders) |*entry, count| {
                switch (entry.state) {
                    .free => assert(count == 0),
                    .open => assert(count == 1),
                    // Its render runs on, for no connection.
                    .ending => assert(count == 0),
                }
            }
        }

        /// The held refusals: a list in the order their answers were
        /// sent, each a refusing connection (or one its client ended,
        /// waiting for the kernel), none held past its time and a tick.
        /// Every refusing connection whose answer is sent is in it.
        fn invariants_holds(
            server_streams: *const ServerStreams,
            connections: []const Connection,
            tick_now: u32,
        ) void {
            var count: u32 = 0;
            var prev: ?u8 = null;
            var cursor = server_streams.hold_head;
            while (cursor) |connection_index| {
                const hold = &server_streams.holds[connection_index];
                cursor = hold.next;
                assert(hold.held);
                assert(hold.prev == prev);
                if (prev) |before| assert(hold.sent -% server_streams.holds[before].sent < 1 << 31);
                // `periodic` ends a hold at the first tick of its time's
                // end: none is seen past it.
                assert(tick_now -% hold.sent <= constants.live_refusal_hold_ticks);
                const conn = &connections[connection_index];
                assert(conn.state == .refusing or conn.state == .ending or
                    conn.state == .closing);
                if (conn.state == .refusing) assert(conn.send_len == 0);
                prev = connection_index;
                count += 1;
                assert(count <= connections_max);
            }
            assert(server_streams.hold_tail == prev);
            assert(count == server_streams.holds_count);
            for (&server_streams.holds, connections) |*hold, *conn| {
                if (hold.held) continue;
                assert(hold.prev == null);
                assert(hold.next == null);
                // Not held: its answer is still being sent.
                if (conn.state == .refusing) assert(conn.send_len > 0);
                // An ending connection is held from the moment it ends.
                assert(conn.state != .ending);
            }
        }

        fn connection_of(server_streams: *const ServerStreams, stream: u8) u32 {
            assert(stream < streams_max);
            for (server_streams.places, 0..) |place, connection_index| {
                if (place == .held and place.held == stream) return @intCast(connection_index);
            }
            unreachable;
        }

        fn index(connections: []const Connection, conn: *const Connection) u32 {
            assert(connections.len == connections_max);
            const offset = @intFromPtr(conn) - @intFromPtr(connections.ptr);
            assert(offset % @sizeOf(Connection) == 0);
            const connection_index = offset / @sizeOf(Connection);
            assert(connection_index < connections_max);
            return @intCast(connection_index);
        }
    };
}
