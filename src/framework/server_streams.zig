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
//! - `periodic`: every tick, heartbeats, and the streams that have
//!   lived their time.
//!
//! What a connection holds is its `Place`, kept here by the
//! connection's index in the server's pool: the one record of which
//! connection carries which stream. A stream ended by the server while
//! its request has not been answered yet (it waits for a slot, or its
//! first render is in flight) leaves the place `ended`: its request is
//! told to ask again, as a refusal is, never given a stream (nor the
//! failure page: `stream_first_render_failed` in `server.zig`).

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const live = @import("live.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.streams));

const Streams = live.Streams;
const streams_max = constants.live_streams_max;
const connections_max = constants.connections_max;

pub fn ServerStreamsType(comptime Connection: type) type {
    return struct {
        const ServerStreams = @This();

        streams: Streams,
        /// What each connection holds, by its index in the server's
        /// pool (`Server.connections`).
        places: [connections_max]Place,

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

        pub fn init(server_streams: *ServerStreams, tick: u32) void {
            server_streams.streams.init(tick);
            server_streams.places = .{Place.none} ** connections_max;
        }

        /// A place for the ready stream request on `conn`, or the retry
        /// its refusal is told.
        pub fn open(
            server_streams: *ServerStreams,
            connections: []Connection,
            conn: *Connection,
            tick: u32,
            random: u64,
        ) Streams.Open {
            assert(conn.state == .ready);
            assert(conn.is_datastar_request);
            const place = &server_streams.places[index(connections, conn)];
            assert(place.* == .none);
            const visitor = conn.identity.?.visitor;
            const opened = server_streams.streams.open(tick, visitor, random);
            switch (opened) {
                .stream => |stream| {
                    place.* = .{ .held = stream };
                    log.debug("stream: opened stream={d} fd={d}", .{ stream, conn.fd });
                },
                .refused => |retry_ms| log.mark.debug(
                    "stream: refused for no place fd={d} retry={d}ms",
                    .{ conn.fd, retry_ms },
                ),
            }
            return opened;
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
            rendered: Streams.Rendered,
        ) Streams.RenderEnd {
            const place = &server_streams.places[index(connections, conn)];
            switch (place.*) {
                .held => |held| assert(held == stream),
                .ended => {},
                .none => unreachable,
            }
            assert(!server_streams.streams.entries[stream].rendered);
            const ended = server_streams.streams.render_end(stream, tick, rendered);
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
                // A first render is never compared, and never backs off.
                .unchanged, .failed => unreachable,
            }
            return ended;
        }

        /// The re-render of `stream`, on `conn`, ended. A stream its
        /// client ended (its connection closes, or is closed) is over
        /// first, so nothing more is sent on it; one the server ended
        /// holds no place already (`end`). `.send`: send the page as
        /// the stream's next event.
        pub fn rerender_end(
            server_streams: *ServerStreams,
            connections: []const Connection,
            conn: *const Connection,
            stream: u8,
            tick: u32,
            rendered: Streams.Rendered,
        ) Streams.RenderEnd {
            const place = &server_streams.places[index(connections, conn)];
            assert(server_streams.streams.entries[stream].rendered);
            switch (place.*) {
                .held => |held| {
                    assert(held == stream);
                    if (conn.state != .streaming) {
                        assert(conn.state == .closing or conn.state == .free);
                        server_streams.streams.close(stream, tick);
                        place.* = .none;
                    }
                },
                .none => assert(server_streams.streams.entries[stream].state == .ending),
                // Only a first render's request is answered later.
                .ended => unreachable,
            }
            const ended = server_streams.streams.render_end(stream, tick, rendered);
            if (place.* == .none) {
                assert(ended == .closed);
            } else {
                assert(ended != .closed);
                assert(conn.state == .streaming);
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
            const place = &server_streams.places[index(connections, conn)];
            switch (place.*) {
                .none, .ended => {},
                .held => |stream| {
                    assert(server_streams.streams.entries[stream].state == .open);
                    server_streams.streams.close(stream, tick);
                },
            }
            place.* = .none;
        }

        /// End `stream` from the server's side: in the bookkeeping now,
        /// and on its connection: a stream is cut without the
        /// terminating chunk; a request not answered yet is told to ask
        /// again (`ended`); a connection the client has
        /// already ended is waited for (`connection_closed`).
        pub fn end(
            server_streams: *ServerStreams,
            connections: []Connection,
            stream: u8,
            tick: u32,
        ) void {
            const connection_index = server_streams.connection_of(stream);
            const conn = &connections[connection_index];
            const place = &server_streams.places[connection_index];
            // Before the connection is told: its close may run within.
            server_streams.streams.close(stream, tick);
            switch (conn.state) {
                .streaming => {
                    place.* = .none;
                    conn.stream_end();
                },
                .closing => place.* = .none,
                .ready, .sending => place.* = .ended,
                .free, .receiving => unreachable,
            }
        }

        /// A session change committed for `visitor`: its streams end.
        pub fn visitor_end(
            server_streams: *ServerStreams,
            connections: []Connection,
            visitor: u128,
            tick: u32,
        ) void {
            assert(visitor != 0);
            var iterator = server_streams.streams.visitor_streams(visitor);
            while (iterator.next()) |stream| {
                log.mark.debug("stream: ended by a session change stream={d}", .{stream});
                server_streams.end(connections, stream, tick);
            }
        }

        /// Every tick: the streams that lived their time end, and those
        /// quiet for the heartbeat's period are sent one. Each loop
        /// ends a stream or starts a send per pass, so it ends within
        /// a pass per place.
        pub fn periodic(
            server_streams: *ServerStreams,
            connections: []Connection,
            tick_now: u32,
        ) void {
            for (0..streams_max + 1) |_| {
                const stream = server_streams.streams.expired_next(tick_now) orelse break;
                log.mark.debug("stream: lived its time stream={d}", .{stream});
                server_streams.end(connections, stream, tick_now);
            } else unreachable;
            for (0..streams_max + 1) |_| {
                const stream = server_streams.streams.heartbeat_next(tick_now) orelse break;
                const connection_index = server_streams.connection_of(stream);
                const conn = &connections[connection_index];
                switch (conn.state) {
                    .streaming => {
                        server_streams.streams.heartbeat_start(stream, tick_now);
                        conn.stream_heartbeat();
                    },
                    // Ended by the client: its connection is not free
                    // yet. Over now, so that nothing more is sent.
                    .closing => {
                        server_streams.streams.close(stream, tick_now);
                        server_streams.places[connection_index] = .none;
                    },
                    .free, .receiving, .ready, .sending => unreachable,
                }
            } else unreachable;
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
                        if (conn.state == .streaming) assert(entry.rendered);
                    },
                }
            }
            for (&server_streams.streams.entries, holders) |*entry, count| {
                switch (entry.state) {
                    .free => assert(count == 0),
                    .open => assert(count == 1),
                    // Its render runs on, for no connection.
                    .ending => assert(count == 0),
                }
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
