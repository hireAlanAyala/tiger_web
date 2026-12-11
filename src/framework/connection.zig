const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const http = @import("http.zig");
const constants = @import("constants.zig");
const ResponsePool = @import("response_pool.zig").ResponsePool;
const Identity = @import("message.zig").Identity;
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.connection));

/// Per-connection state machine. Parameterized on IO type so the same
/// connection logic works with real epoll IO or simulated IO.
///
/// TB pattern: callbacks drive work. When a complete HTTP request is
/// parsed, the connection calls on_ready_fn to dispatch immediately.
/// When a connection closes, it calls on_close_fn to free resources.
/// The server tick does NOT scan connections for work.
///
/// `request_body_max` is the project's request body limit (the
/// binding's): the parser refuses a longer body, and the receive buffer
/// holds a request's headers and a body of that size whole.
pub fn ConnectionType(comptime IO: type, comptime request_body_max: u32) type {
    return struct {
        const Connection = @This();

        pub const State = enum {
            /// Slot is not in use.
            free,
            /// Accumulating request bytes.
            receiving,
            /// A complete request is in the inbox. on_ready_fn dispatches it.
            ready,
            /// The server has placed a response in the outbox, sending it.
            sending,
            /// Connection is being closed.
            closing,
        };

        state: State,
        fd: IO.fd_t,
        io: *IO,

        /// Intrusive singly-linked list for suspended connection queue.
        /// Connections with a complete request that couldn't dispatch
        /// (no free pipeline slot) are queued for retry.
        active_next: ?*Connection = null,

        /// Server callback: dispatched when a complete HTTP request
        /// is parsed. The server dispatches to the pipeline immediately.
        on_ready_fn: *const fn (*anyopaque, *Connection) void,
        /// Server callback: dispatched when a connection is closed
        /// and resources can be freed (fd closed, slot released).
        on_close_fn: *const fn (*anyopaque, *Connection) void,
        context: *anyopaque,

        // Buffers are embedded, not pooled. At 64KB send + 12KB recv per
        // connection (at the default request body limit), 128
        // connections = 9.5MB — fits in L3, no cache thrashing.
        // Benchmarked flat throughput from 1 to 1024 connections (native and
        // sidecar). A MessagePool was investigated and deferred — pagination
        // solved the buffer size problem. See decision-send-buffer-size.md.
        // A page over 64 KiB borrows a large buffer for the time it is
        // sent (`send_buf_large`, `response_pool.zig`): the pool is for
        // the rare large page, not for every connection.
        recv_buf: [http.recv_buf_size(request_body_max)]u8,
        recv_pos: u32,
        recv_completion: IO.Completion,

        send_buf: [http.send_buf_max]u8,
        /// A large response buffer, borrowed for a response whose page
        /// is over `send_buf` (`response_pool.zig`): held from the
        /// render (`set_response_large`) until the send ends, completed
        /// (`send_complete`) or not (`do_close`), and only in `.sending`.
        /// A pointer to the pool's buffer, not a slice into this struct:
        /// `send_start`/`send_len`/`send_pos` are offsets into whichever
        /// buffer `send_buffer` names.
        send_buf_large: ?*ResponsePool.Buffer,
        /// Where a borrowed buffer goes back to. Given at init: the one
        /// pool of the server, at a stable address.
        response_pool: *ResponsePool,
        send_start: u32,
        send_len: u32,
        send_pos: u32,
        send_completion: IO.Completion,

        // How many bytes the parsed HTTP request consumed from recv_buf.
        // Used to shift leftover bytes for keep-alive pipelining.
        request_consumed: u32,

        // Whether the client wants keep-alive (HTTP/1.1 default) or close (HTTP/1.0 default).
        keep_alive: bool,

        // Whether the client sent the Datastar-Request header.
        // The render layer uses this to decide full-page HTML vs SSE fragments.
        is_datastar_request: bool,

        /// Who is asking, from the request's cookie: resolved once, when
        /// the request is first dispatched (`Server.try_dispatch`), and
        /// kept while it waits (for a slot, a sidecar or the mutation
        /// turn) so that every attempt, and the cookie it is answered
        /// with, has the same visitor. Null from the response's end to
        /// the next request's dispatch.
        identity: ?Identity,

        pub fn init(
            io: *IO,
            context: *anyopaque,
            on_ready_fn: *const fn (*anyopaque, *Connection) void,
            on_close_fn: *const fn (*anyopaque, *Connection) void,
            response_pool: *ResponsePool,
        ) Connection {
            return .{
                .state = .free,
                .fd = 0,
                .io = io,
                .on_ready_fn = on_ready_fn,
                .on_close_fn = on_close_fn,
                .context = context,
                .recv_buf = undefined,
                .recv_pos = 0,
                .recv_completion = .{},
                .send_buf = undefined,
                .send_buf_large = null,
                .response_pool = response_pool,
                .send_start = 0,
                .send_len = 0,
                .send_pos = 0,
                .send_completion = .{},
                .request_consumed = 0,
                .keep_alive = true,
                .is_datastar_request = false,
                .identity = null,
            };
        }

        /// Accept a connection. Assigns the fd and starts receiving immediately.
        pub fn on_accept(conn: *Connection, fd: IO.fd_t) void {
            assert(conn.state == .free);
            assert(fd > 0);
            defer if (constants.verify) conn.invariants();

            log.debug("connection assigned fd={d}", .{fd});
            conn.fd = fd;
            conn.state = .receiving;
            conn.recv_pos = 0;
            conn.submit_recv();
        }

        fn submit_recv(conn: *Connection) void {
            assert(conn.state == .receiving);
            assert(conn.recv_pos <= conn.recv_buf.len);
            const buf = conn.recv_buf[conn.recv_pos..];
            if (buf.len == 0) {
                conn.do_close();
                return;
            }
            conn.io.recv(conn.fd, buf, &conn.recv_completion, @ptrCast(conn), recv_callback);
        }

        /// Cross-check internal state consistency.
        pub fn invariants(conn: *const Connection) void {
            // A borrowed buffer is held while its response is sent, and
            // by no connection in any other state.
            if (conn.state != .sending) assert(conn.send_buf_large == null);
            if (conn.send_buf_large) |buffer| assert(conn.response_pool.held(buffer));
            switch (conn.state) {
                .free => {
                    assert(conn.fd == 0);
                    assert(conn.recv_completion.operation == .none);
                    assert(conn.send_completion.operation == .none);
                    assert(!conn.is_datastar_request);
                    assert(conn.identity == null);
                },
                .receiving => {
                    assert(conn.fd > 0);
                    assert(conn.identity == null);
                    assert(conn.recv_pos <= conn.recv_buf.len);
                },
                .ready => {
                    assert(conn.fd > 0);
                    assert(conn.request_consumed > 0);
                    assert(conn.request_consumed <= conn.recv_pos);
                },
                .sending => {
                    assert(conn.fd > 0);
                    assert(conn.send_len > 0);
                    assert(conn.send_start + conn.send_len <= conn.send_buffer().len);
                    assert(conn.send_pos <= conn.send_len);
                },
                .closing => {
                    assert(conn.fd > 0);
                },
            }
        }

        fn recv_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            assert(conn.state == .receiving);
            defer if (constants.verify) conn.invariants();

            stdx.maybe(result <= 0);
            if (result <= 0) {
                log.mark.debug(
                    "recv: peer closed or error fd={d} result={d}",
                    .{ conn.fd, result },
                );
                conn.do_close();
                return;
            }

            conn.recv_pos += @intCast(result);
            assert(conn.recv_pos <= conn.recv_buf.len);

            conn.try_parse_request();

            // TB pattern: if request is ready, dispatch immediately.
            // Don't wait for the tick — the callback drives work.
            if (conn.state == .ready) {
                conn.on_ready_fn(conn.context, conn);
            } else if (conn.state == .receiving) {
                // Need more bytes — re-submit recv immediately.
                conn.submit_recv();
            }
            // .closing is handled by do_close already called above.
        }

        /// Try to parse an HTTP request from the current recv buffer.
        /// Called from recv_callback (new data arrived) and from the keep-alive
        /// path in send_callback (pipelined data may already be buffered).
        ///
        /// Pure frame detection — validates that a complete HTTP request is
        /// buffered. on_ready_fn dispatches to the pipeline immediately.
        fn try_parse_request(conn: *Connection) void {
            assert(conn.state == .receiving);
            switch (http.parse_request(conn.recv_buf[0..conn.recv_pos], request_body_max)) {
                .complete => |parsed| {
                    assert(parsed.total_len > 0);
                    assert(parsed.total_len <= conn.recv_pos);
                    conn.request_consumed = parsed.total_len;
                    conn.keep_alive = parsed.keep_alive;
                    conn.state = .ready;
                },
                .incomplete => {},
                .invalid => {
                    log.mark.warn("invalid HTTP request fd={d}", .{conn.fd});
                    conn.do_close();
                },
            }
        }

        /// Place an encoded HTTP response and send immediately.
        /// TB pattern: don't wait for tick to flush — send now.
        pub fn set_response(conn: *Connection, offset: u32, len: u32) void {
            assert(conn.state == .ready);
            conn.send_start = offset;
            conn.send_len = len;
            conn.send_pos = 0;
            conn.state = .sending;
            conn.submit_send();
        }

        /// Place a response encoded into a large buffer the connection
        /// now holds (the slot that held it let go: `response_pool.zig`)
        /// and send it. The connection gives it back when the send ends.
        pub fn set_response_large(
            conn: *Connection,
            buffer: *ResponsePool.Buffer,
            offset: u32,
            len: u32,
        ) void {
            assert(conn.state == .ready);
            assert(conn.send_buf_large == null);
            assert(conn.response_pool.held(buffer));
            conn.send_buf_large = buffer;
            conn.set_response(offset, len);
        }

        /// The buffer the response is sent from: the borrowed one, if
        /// any, else the connection's own. The one place the send path
        /// reads it: an ordinary response pays one select here.
        pub fn send_buffer(conn: *const Connection) []const u8 {
            if (conn.send_buf_large) |buffer| return buffer;
            return &conn.send_buf;
        }

        /// Give back the borrowed buffer, if any: its response is sent,
        /// or will never be. The send is over, so nothing reads it.
        fn send_buffer_release(conn: *Connection) void {
            const buffer = conn.send_buf_large orelse return;
            assert(conn.send_completion.operation == .none);
            conn.send_buf_large = null;
            conn.response_pool.release(buffer);
        }

        /// Start sending the response. TB pattern: try synchronous
        /// send first (fast-path), only fall back to async epoll
        /// send if the socket would block. Avoids a kernel round-trip
        /// per response for small payloads that fit in the send buffer.
        /// Send the response. Called by the server after rendering.
        /// TB pattern: try synchronous send first (fast-path), only
        /// fall back to async if the socket would block.
        pub fn submit_send(conn: *Connection) void {
            assert(conn.state == .sending);
            assert(conn.send_pos < conn.send_len);

            const send_buf = conn.send_buffer();
            // Fast-path: try synchronous non-blocking send.
            while (conn.send_pos < conn.send_len) {
                const abs_pos = conn.send_start + conn.send_pos;
                const abs_end = conn.send_start + conn.send_len;
                const buf = send_buf[abs_pos..abs_end];
                const sent = conn.io.send_now(conn.fd, buf) orelse break;
                conn.send_pos += @intCast(sent);
            }

            if (conn.send_pos >= conn.send_len) {
                conn.send_complete();
                return;
            }

            // Slow-path: submit async send for remaining bytes.
            const abs_pos = conn.send_start + conn.send_pos;
            const abs_end = conn.send_start + conn.send_len;
            const buf = send_buf[abs_pos..abs_end];
            conn.io.send(conn.fd, buf, &conn.send_completion, @ptrCast(conn), send_callback);
        }

        /// Complete a fully-sent response — shared by fast-path and callback.
        /// TB pattern: callback drives the next step immediately.
        fn send_complete(conn: *Connection) void {
            assert(conn.send_pos >= conn.send_len);
            // Before either branch: the next pipelined request may be
            // dispatched below, and its large page may want this one.
            conn.send_buffer_release();
            if (!conn.keep_alive) {
                conn.do_close();
                return;
            }
            // Keep-alive: shift pipelined bytes, go back to receiving.
            assert(conn.request_consumed > 0);
            assert(conn.request_consumed <= conn.recv_pos);
            const remaining = conn.recv_pos - conn.request_consumed;
            stdx.maybe(remaining > 0);
            if (remaining > 0) {
                stdx.copy_left(
                    .exact,
                    u8,
                    conn.recv_buf[0..remaining],
                    conn.recv_buf[conn.request_consumed..conn.recv_pos],
                );
            }
            conn.recv_pos = @intCast(remaining);
            assert(conn.recv_pos <= conn.recv_buf.len);
            conn.request_consumed = 0;
            conn.is_datastar_request = false;
            conn.identity = null;
            conn.state = .receiving;

            // Check for pipelined request before submitting recv.
            if (conn.recv_pos > 0) {
                conn.try_parse_request();
                if (conn.state == .ready) {
                    conn.on_ready_fn(conn.context, conn);
                    return;
                }
            }
            // Need more bytes — re-submit recv.
            if (conn.state == .receiving) {
                conn.submit_recv();
            }
        }

        fn send_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            assert(conn.state == .sending);
            defer if (constants.verify) conn.invariants();

            stdx.maybe(result <= 0);
            if (result <= 0) {
                log.mark.debug("send: error fd={d} result={d}", .{ conn.fd, result });
                conn.do_close();
                return;
            }

            conn.send_pos += @intCast(result);
            assert(conn.send_pos <= conn.send_len);

            if (conn.send_pos >= conn.send_len) {
                conn.send_complete();
            } else {
                // Partial send — re-submit immediately for remaining bytes.
                conn.submit_send();
            }
        }

        /// Close the connection: close fd, reset state, notify server.
        /// TB pattern: close happens immediately in the callback, not
        /// deferred to tick. The server's on_close_fn decrements
        /// connections_used and handles any pipeline cleanup.
        pub fn do_close(conn: *Connection) void {
            // Every exit but a completed send ends here: a send error, a
            // peer that closed, invalid HTTP, a full receive buffer. A
            // send is in flight only in `.sending`, and a connection in
            // it closes only from `send_callback`, its send completed.
            conn.send_buffer_release();
            if (conn.fd > 0) {
                log.debug("closing connection fd={d}", .{conn.fd});
                conn.io.close(conn.fd);
            }
            // Reset all per-request state. Preserve IO/callback
            // fields — the connection slot is reused on next accept.
            conn.state = .free;
            conn.fd = 0;
            conn.recv_pos = 0;
            conn.recv_completion = .{};
            conn.send_completion = .{};
            conn.request_consumed = 0;
            conn.keep_alive = true;
            conn.is_datastar_request = false;
            conn.identity = null;
            conn.active_next = null;
            conn.on_close_fn(conn.context, conn);
        }
    };
}
