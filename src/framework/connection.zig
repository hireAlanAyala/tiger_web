const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const http = @import("http.zig");
const http_response = @import("http_response.zig");
const sse = @import("sse.zig");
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
/// A stream of live updates (`docs/internal/decision-live-updates.md`) is a
/// connection in `.streaming`: the answer to its request was a chunked
/// response that stays open, and the server sends it events (pages and
/// heartbeats), one at a time. It ends from either side by its socket
/// being shut down, and is freed when the kernel has given back every
/// completion it still held (`terminate`, `.closing`).
///
/// `request_body_max` is the project's request body limit (the
/// binding's): the parser refuses a longer body, and the receive buffer
/// holds a request's headers and a body of that size whole.
///
/// `engine_built`: whether the project's pages use the browser's engine,
/// which decides which client a request is (`http.Client.of`).
pub fn ConnectionType(
    comptime IO: type,
    comptime request_body_max: u32,
    comptime engine_built: bool,
) type {
    return struct {
        const Connection = @This();

        /// The two clients a stream is given to.
        pub const StreamClient = enum { datastar, engine };

        pub const Waiting = enum { none, slot, mutation_turn };

        /// What became of a response within the call that started its
        /// send (`set_response`). The server is never called back from
        /// inside its own call: when the send ended at once, the call
        /// says what a callback would have, and the server acts on it
        /// when the call returns. The callbacks (`on_ready_fn`,
        /// `on_close_fn`, `on_stream_sent_fn`) are called only from the
        /// completion of a receive or a send.
        pub const Responded = enum {
            /// Not all sent yet: the send's completion calls back.
            pending,
            /// Sent, and the connection closed: free, and `on_close_fn`
            /// is not called for it.
            closed,
            /// Sent, and the request written behind it is read whole:
            /// `.ready`, and `on_ready_fn` is not called for it.
            ready,
            /// Sent, and the connection is receiving again.
            receiving,
        };

        /// As `Responded`, for a stream's part: `sent` when all of it
        /// was sent within the call, and `on_stream_sent_fn` is not
        /// called for it.
        pub const Sent = enum { pending, sent };

        /// Who is told what a send's end did: the caller of the call
        /// that started it, by its result, or the server by a callback,
        /// from an IO completion.
        pub const Told = enum { caller, callback };

        /// The send of a file compiled into the server (`.sending_file`).
        pub const file = @import("connection_files.zig").FileSendType(Connection);

        pub const State = enum {
            /// Slot is not in use.
            free,
            /// Accumulating request bytes.
            receiving,
            /// A complete request is in the inbox. on_ready_fn dispatches it.
            ready,
            /// The server has placed a response in the outbox, sending it.
            sending,
            /// A file compiled into the server is being sent: its headers
            /// from `send_buf`, then its body from the binary's own
            /// memory, in pieces (`connection_files.zig`, `file`). Ends as
            /// `.sending` does. Ours, not TigerBeetle's.
            sending_file,
            /// A stream: the request's answer was the first event of a
            /// chunked response that stays open (`stream_open`). Its
            /// receive is always armed, into a buffer of its own, so
            /// that a closed tab is seen; a send is in progress or not
            /// (`stream_sending`). The request stays in the receive
            /// buffer, untouched, for the stream's whole life: the
            /// server dispatches it again for each re-render.
            streaming,
            /// A stream request refused (`stream_refuse`): its answer,
            /// the stream's headers and one `retry` chunk, is being
            /// sent or was sent, and the connection is held open until
            /// the server ends it (`refusal_end`), so that the browser
            /// reads the chunk before it sees the end. Its receive is
            /// armed as a stream's: a client that leaves or sends a byte
            /// ends it at once. It is not a stream: it holds no place,
            /// and nothing more is sent on it. Ours, not TigerBeetle's.
            refusing,
            /// The engine's stream the server ended, or the engine's
            /// stream request it refused: its last bytes are sent, the
            /// terminating chunk last (`docs/plans/client-travel.md`,
            /// section 3, "A live event"), and it is terminated when they
            /// are, or when its hold ends first (`ending_cut`). It holds
            /// no place; the server holds it (`ServerStreams.ending_hold`).
            /// Ours: a Datastar stream is cut, never ended cleanly.
            ending,
            /// A stream or a refusal that ended, from either side: its
            /// socket is shut down, and the kernel still owns a
            /// completion of it, its receive, its send or both. Freed
            /// (`do_close`) when the last comes back.
            closing,
        };

        state: State,
        fd: IO.fd_t,
        io: *IO,

        /// What the connection's request, admitted, waits for before it
        /// is dispatched: nothing, a pipeline slot (or a sidecar's
        /// handshake), or the mutation turn. The server's
        /// (`Server.suspend_connection`, `mutation_wait`): a connection
        /// is in the queue of what it waits for exactly while this says
        /// so, in `.ready`, and nothing closes it meanwhile (it has no
        /// receive and no send in flight).
        waiting: Waiting = .none,
        /// The next in the queue `waiting` names; null at its end, and
        /// when it waits for nothing.
        active_next: ?*Connection = null,

        /// Server callback: dispatched when a complete HTTP request
        /// is parsed. The server dispatches to the pipeline immediately.
        on_ready_fn: *const fn (*anyopaque, *Connection) void,
        /// Server callback: dispatched when a connection is closed
        /// and resources can be freed (fd closed, slot released).
        on_close_fn: *const fn (*anyopaque, *Connection) void,
        /// Server callback: a stream's send ended, all its bytes sent
        /// (the answer that opened it, an event or a heartbeat). The
        /// server tells the streams' bookkeeping (`live.zig`,
        /// `Streams.send_end`). Not called for a send a stream's end
        /// cut short: the stream is closed then, and `on_close_fn` says
        /// so when the connection is free. Called from the send's
        /// completion only: a send that ended within the call that
        /// started it is that call's result (`Sent`).
        on_stream_sent_fn: *const fn (*anyopaque, *Connection) void,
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
        /// The one receive in flight: of a request's bytes while
        /// `.receiving`, of `stream_recv_buf` while `.streaming`.
        recv_completion: IO.Completion,
        /// Where a stream's receive reads: not `recv_buf`, which holds
        /// the stream's request. Whatever it receives ends the stream,
        /// so one byte is all it needs room for.
        stream_recv_buf: [1]u8,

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

        /// The body of the file being sent (`.sending_file`), memory the
        /// binary holds, and how much of it is sent. Empty and zero in
        /// every other state.
        file_body: []const u8 = &.{},
        file_pos: u32 = 0,

        // How many bytes the parsed HTTP request consumed from recv_buf.
        // Used to shift leftover bytes for keep-alive pipelining.
        request_consumed: u32,

        /// What the response being sent asks of the connection
        /// (`set_response`): its own wish, read with the request's
        /// (`closes_after_response`). Of no meaning outside `.sending`.
        response_after: http_response.After,

        /// The request read, parsed once (`try_parse_request`): which
        /// client it is, what it asks, its order of dispatch. Held from
        /// `.ready` until its answer is sent, for a stream's whole life;
        /// null between requests. Everything that answers the request
        /// reads it here: nothing parses the receive buffer again.
        request: ?http.Request,

        /// `.ending` with a send of the stream in progress: the
        /// terminating chunk is sent when it ends.
        ending_chunk_pending: bool,

        /// Who is asking, from the request's cookie: resolved once, when
        /// the request is first dispatched (`Server.try_dispatch`), and
        /// kept while it waits (for a slot, a sidecar or the mutation
        /// turn) so that every attempt, and the cookie it is answered
        /// with, has the same visitor. Null from the response's end to
        /// the next request's dispatch.
        identity: ?Identity,

        /// The server's tick when the request was first dispatched, set
        /// with `identity` and meaningful only while it is set: the start
        /// of the request's deadline (`constants.request_deadline_ms`).
        dispatched_tick: u32,

        pub fn init(
            io: *IO,
            context: *anyopaque,
            on_ready_fn: *const fn (*anyopaque, *Connection) void,
            on_close_fn: *const fn (*anyopaque, *Connection) void,
            on_stream_sent_fn: *const fn (*anyopaque, *Connection) void,
            response_pool: *ResponsePool,
        ) Connection {
            return .{
                .state = .free,
                .fd = 0,
                .io = io,
                .on_ready_fn = on_ready_fn,
                .on_close_fn = on_close_fn,
                .on_stream_sent_fn = on_stream_sent_fn,
                .context = context,
                .recv_buf = undefined,
                .recv_pos = 0,
                .recv_completion = .{},
                .stream_recv_buf = undefined,
                .send_buf = undefined,
                .send_buf_large = null,
                .response_pool = response_pool,
                .send_start = 0,
                .send_len = 0,
                .send_pos = 0,
                .send_completion = .{},
                .request_consumed = 0,
                .response_after = .close,
                .request = null,
                .ending_chunk_pending = false,
                .identity = null,
                .dispatched_tick = 0,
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
            // The buffer is empty: it cannot be full, so nothing closes.
            conn.submit_recv(.callback);
            assert(conn.state == .receiving);
        }

        fn submit_recv(conn: *Connection, told: Told) void {
            assert(conn.state == .receiving);
            assert(conn.recv_pos <= conn.recv_buf.len);
            const buf = conn.recv_buf[conn.recv_pos..];
            if (buf.len == 0) {
                conn.close(told);
                return;
            }
            conn.io.recv(conn.fd, buf, &conn.recv_completion, @ptrCast(conn), recv_callback);
        }

        /// Cross-check internal state consistency.
        pub fn invariants(conn: *const Connection) void {
            // Waiting is a ready, admitted request's.
            if (conn.waiting != .none) {
                assert(conn.state == .ready);
                assert(conn.identity != null);
            } else {
                assert(conn.active_next == null);
            }
            // A borrowed buffer is held while its response is sent, and
            // by no connection in any other state.
            if (conn.state != .sending) assert(conn.send_buf_large == null);
            if (conn.send_buf_large) |buffer| assert(conn.response_pool.held(buffer));
            if (conn.state != .sending_file) assert(conn.file_body.len == 0);
            if (conn.state != .sending_file) assert(conn.file_pos == 0);
            switch (conn.state) {
                .free => {
                    // Freed only once the kernel owns none of its
                    // completions: none can fire on the connection
                    // that reuses it (`do_close`).
                    assert(conn.fd == 0);
                    assert(conn.recv_completion.operation == .none);
                    assert(conn.send_completion.operation == .none);
                    assert(conn.request == null);
                    assert(!conn.ending_chunk_pending);
                    assert(conn.identity == null);
                },
                .receiving => {
                    assert(conn.fd > 0);
                    assert(conn.request == null);
                    assert(conn.identity == null);
                    assert(conn.recv_pos <= conn.recv_buf.len);
                    assert(conn.send_completion.operation == .none);
                },
                .ready => {
                    assert(conn.fd > 0);
                    assert(conn.request != null);
                    assert(conn.request_consumed > 0);
                    assert(conn.request_consumed <= conn.recv_pos);
                    assert(conn.recv_completion.operation == .none);
                    assert(conn.send_completion.operation == .none);
                },
                .sending => {
                    assert(conn.fd > 0);
                    assert(conn.request != null);
                    assert(conn.send_len > 0);
                    assert(conn.send_start + conn.send_len <= conn.send_buffer().len);
                    assert(conn.send_pos <= conn.send_len);
                    assert(conn.recv_completion.operation == .none);
                },
                .sending_file => file.invariants(conn),
                .streaming, .refusing, .ending => conn.invariants_streaming(),
                .closing => {
                    assert(conn.fd > 0);
                    // Else it would be free (`close_join`).
                    assert(conn.recv_completion.operation != .none or
                        conn.send_completion.operation != .none);
                },
            }
        }

        /// A stream's and a refusal's: both keep their request, arm a
        /// receive and send from the connection's own buffer.
        fn invariants_streaming(conn: *const Connection) void {
            assert(conn.state == .streaming or conn.state == .refusing or
                conn.state == .ending);
            assert(conn.fd > 0);
            // A Datastar request's, or the engine's stream request's.
            const stream_client_now = conn.stream_client();
            if (conn.state == .ending) assert(stream_client_now == .engine);
            if (conn.ending_chunk_pending) {
                assert(conn.state == .ending);
                assert(conn.send_len > 0);
            }
            assert(conn.identity != null);
            // The request, kept for the re-renders, and nothing after it.
            assert(conn.request_consumed > 0);
            assert(conn.request_consumed == conn.recv_pos);
            // The receive is armed for the stream's whole life: what it
            // completes with ends the stream.
            assert(conn.recv_completion.operation == .recv);
            assert(conn.send_buf_large == null);
            assert(conn.send_start + conn.send_len <= conn.send_buf.len);
            if (conn.send_len > 0) {
                assert(conn.send_pos < conn.send_len);
            } else {
                assert(conn.send_len == 0);
                assert(conn.send_pos == 0);
                assert(conn.send_completion.operation == .none);
            }
        }

        fn recv_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            // A completion comes back only to the connection that
            // submitted it: a connection is freed, and reused, only
            // once the kernel holds none of its completions.
            assert(conn.fd > 0);
            assert(conn.recv_completion.operation == .none);
            defer if (constants.verify) conn.invariants();

            switch (conn.state) {
                .receiving => conn.recv_request(result),
                // End of file, an error or a byte: the tab closed, or
                // the client did what a stream's client never does.
                // Either way the stream is over.
                .streaming => {
                    log.mark.debug(
                        "stream: ended by the client fd={d} result={d}",
                        .{ conn.fd, result },
                    );
                    conn.terminate();
                },
                .refusing => {
                    log.mark.debug(
                        "refusal: ended by the client fd={d} result={d}",
                        .{ conn.fd, result },
                    );
                    conn.terminate();
                },
                .ending => {
                    log.mark.debug(
                        "stream: ended by the client while ending fd={d} result={d}",
                        .{ conn.fd, result },
                    );
                    conn.terminate();
                },
                .closing => conn.close_join(),
                .free, .ready, .sending, .sending_file => unreachable,
            }
        }

        fn recv_request(conn: *Connection, result: i32) void {
            assert(conn.state == .receiving);
            assert(conn.send_completion.operation == .none);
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

            conn.try_parse_request(.callback);

            // TB pattern: if request is ready, dispatch immediately.
            // Don't wait for the tick — the callback drives work.
            if (conn.state == .ready) {
                conn.on_ready_fn(conn.context, conn);
            } else if (conn.state == .receiving) {
                // Need more bytes — re-submit recv immediately.
                conn.submit_recv(.callback);
            }
            // .free: the request was invalid, and it was closed.
        }

        /// Try to parse an HTTP request from the current recv buffer.
        /// Called from recv_callback (new data arrived) and from the keep-alive
        /// path in send_callback (pipelined data may already be buffered).
        ///
        /// Pure frame detection — validates that a complete HTTP request is
        /// buffered. on_ready_fn dispatches to the pipeline immediately.
        fn try_parse_request(conn: *Connection, told: Told) void {
            assert(conn.state == .receiving);
            switch (http.parse_request(conn.recv_buf[0..conn.recv_pos], request_body_max)) {
                .complete => |parsed| {
                    assert(parsed.total_len > 0);
                    assert(parsed.total_len <= conn.recv_pos);
                    assert(conn.request == null);
                    conn.request = http.Request.of(&parsed, engine_built);
                    conn.request_consumed = parsed.total_len;
                    conn.state = .ready;
                },
                .incomplete => {},
                .invalid => {
                    log.mark.warn("invalid HTTP request fd={d}", .{conn.fd});
                    conn.close(told);
                },
            }
        }

        /// Which client the request held is.
        pub fn client(conn: *const Connection) http.Client {
            return conn.request.?.client;
        }

        /// Which of a stream's two clients the request held is: the
        /// request of a stream, of its refusal or of its failed call.
        pub fn stream_client(conn: *const Connection) StreamClient {
            return switch (conn.request.?.client) {
                .datastar => .datastar,
                .engine_stream => .engine,
                .navigation, .engine_call => unreachable,
            };
        }

        /// Place an encoded HTTP response and send immediately.
        /// TB pattern: don't wait for tick to flush — send now. What
        /// became of it within this call is the result (`Responded`):
        /// no callback is called from here.
        ///
        /// `after` is the response's own wish for the
        /// connection; the request has one too (`http.Request.close`).
        /// They are combined here and nowhere else
        /// (`closes_after_response`): the connection is closed after the
        /// response when either asks, and a response written to be kept
        /// is made to say `Connection: close` first, so that the header
        /// sent is what the server does.
        pub fn set_response(
            conn: *Connection,
            offset: u32,
            len: u32,
            after: http_response.After,
        ) Responded {
            assert(conn.state == .ready);
            assert(len > 0);
            conn.response_after = after;
            const response: http_response.Response = .{
                .offset = offset,
                .len = len,
                .after = after,
            };
            const sent = if (after == .keep and conn.closes_after_response())
                http_response.close_instead(conn.send_buffer_own(), response)
            else
                response;
            conn.send_start = sent.offset;
            conn.send_len = sent.len;
            conn.send_pos = 0;
            conn.state = .sending;
            if (conn.send_now_all()) return conn.send_complete(.caller);
            conn.send_rest();
            return .pending;
        }

        /// Place a response encoded into a large buffer the connection
        /// now holds (the slot that held it let go: `response_pool.zig`)
        /// and send it. The connection gives it back when the send ends.
        pub fn set_response_large(
            conn: *Connection,
            buffer: *ResponsePool.Buffer,
            offset: u32,
            len: u32,
            after: http_response.After,
        ) Responded {
            assert(conn.state == .ready);
            assert(conn.send_buf_large == null);
            assert(conn.response_pool.held(buffer));
            conn.send_buf_large = buffer;
            return conn.set_response(offset, len, after);
        }

        /// Whether the connection is closed once the response being
        /// sent is: the response asks it (an event, a failure page), or
        /// the request did (`Connection: close`, or HTTP/1.0 without
        /// `Connection: keep-alive`). The one place the two are
        /// combined.
        fn closes_after_response(conn: *const Connection) bool {
            return conn.response_after == .close or conn.request.?.close;
        }

        /// As `send_buffer`, to write: the response's headers, before
        /// its send starts.
        fn send_buffer_own(conn: *Connection) []u8 {
            assert(conn.state == .ready);
            if (conn.send_buf_large) |buffer| return buffer;
            return &conn.send_buf;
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

        /// The fast path of a send. TB pattern: try a synchronous,
        /// non-blocking send first, and fall back to an asynchronous
        /// one (`send_rest`) only if the socket would block: no kernel
        /// round trip for a response that fits the socket's buffer.
        /// Whether every byte was sent.
        fn send_now_all(conn: *Connection) bool {
            assert(conn.state == .sending or conn.state == .streaming or
                conn.state == .refusing or conn.state == .ending);
            assert(conn.send_pos < conn.send_len);
            assert(conn.send_completion.operation == .none);

            const send_buf = conn.send_buffer();
            while (conn.send_pos < conn.send_len) {
                const abs_pos = conn.send_start + conn.send_pos;
                const abs_end = conn.send_start + conn.send_len;
                const buf = send_buf[abs_pos..abs_end];
                const sent = conn.io.send_now(conn.fd, buf) orelse break;
                conn.send_pos += @intCast(sent);
            }
            assert(conn.send_pos <= conn.send_len);
            return conn.send_pos == conn.send_len;
        }

        /// The slow path: an asynchronous send of the bytes not sent
        /// yet. Its completion is `send_callback`.
        fn send_rest(conn: *Connection) void {
            assert(conn.send_pos < conn.send_len);
            assert(conn.send_completion.operation == .none);
            const send_buf = conn.send_buffer();
            const abs_pos = conn.send_start + conn.send_pos;
            const abs_end = conn.send_start + conn.send_len;
            const buf = send_buf[abs_pos..abs_end];
            conn.io.send(conn.fd, buf, &conn.send_completion, @ptrCast(conn), send_callback);
        }

        /// Every byte of a stream's part is sent (a stream's, a
        /// refusal's, an ending connection's).
        fn stream_send_done(conn: *Connection, told: Told) void {
            assert(conn.send_pos == conn.send_len);
            assert(conn.send_completion.operation == .none);
            conn.send_start = 0;
            conn.send_len = 0;
            conn.send_pos = 0;
            switch (conn.state) {
                // No send in progress: a stream's next may start; a
                // refusal's hold begins.
                .streaming, .refusing => switch (told) {
                    .callback => conn.on_stream_sent_fn(conn.context, conn),
                    .caller => {},
                },
                // The send it was ended during is over: the chunk now.
                // Or the chunk is sent: the stream ended cleanly.
                .ending => {
                    if (conn.ending_chunk_pending) {
                        conn.ending_chunk_pending = false;
                        conn.ending_chunk_send();
                    } else {
                        log.debug("stream: ended with its terminating chunk fd={d}", .{conn.fd});
                        // Told to its caller: nothing is freed within
                        // the call, the receive being in the kernel's
                        // hands (`terminate`).
                        if (told == .caller) assert(conn.recv_completion.operation == .recv);
                        conn.terminate();
                    }
                },
                .free, .receiving, .ready, .sending, .sending_file, .closing => unreachable,
            }
        }

        /// A response is fully sent: close, or go on to the next
        /// request. Shared by the fast path (`told` the caller, by the
        /// result) and the send's completion (`told` the server, by a
        /// callback). A file's too (`connection_files.zig`), which is
        /// why it and `Told` are `pub`.
        pub fn send_complete(conn: *Connection, told: Told) Responded {
            assert(conn.state == .sending or conn.state == .sending_file);
            assert(conn.send_pos == conn.send_len);
            assert(conn.send_completion.operation == .none);
            // Before either branch: the next pipelined request may be
            // dispatched below, and its large page may want this one.
            conn.send_buffer_release();
            if (conn.closes_after_response()) {
                conn.close(told);
                return .closed;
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
            conn.request = null;
            conn.identity = null;
            conn.state = .receiving;

            // Check for pipelined request before submitting recv.
            if (conn.recv_pos > 0) conn.try_parse_request(told);
            switch (conn.state) {
                .ready => {
                    if (told == .callback) conn.on_ready_fn(conn.context, conn);
                    return .ready;
                },
                // Need more bytes — re-submit recv.
                .receiving => {
                    conn.submit_recv(told);
                    // A full buffer that holds no request closes it.
                    return if (conn.state == .free) .closed else .receiving;
                },
                // What was behind the request is not HTTP.
                .free => return .closed,
                .sending, .sending_file, .streaming, .refusing, .ending, .closing => unreachable,
            }
        }

        fn send_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            // As in `recv_callback`: only the connection that submitted
            // the send gets its completion.
            assert(conn.fd > 0);
            assert(conn.send_completion.operation == .none);
            defer if (constants.verify) conn.invariants();

            switch (conn.state) {
                .sending, .streaming, .refusing, .ending => {},
                // The stream ended while its send was in flight: the
                // shutdown made the kernel give it back, sent or not.
                .closing => {
                    conn.close_join();
                    return;
                },
                // A file's send has its own callback (`file`).
                .free, .receiving, .ready, .sending_file => unreachable,
            }

            stdx.maybe(result <= 0);
            if (result <= 0) {
                log.mark.debug("send: error fd={d} result={d}", .{ conn.fd, result });
                switch (conn.state) {
                    .sending => conn.do_close(),
                    .streaming, .refusing, .ending => conn.terminate(),
                    else => unreachable,
                }
                return;
            }

            conn.send_pos += @intCast(result);
            assert(conn.send_pos <= conn.send_len);

            // Partial send: the rest at once if the socket takes it,
            // else another asynchronous send.
            if (conn.send_pos < conn.send_len and !conn.send_now_all()) {
                conn.send_rest();
                return;
            }
            switch (conn.state) {
                .sending => _ = conn.send_complete(.callback),
                .streaming, .refusing, .ending => conn.stream_send_done(.callback),
                else => unreachable,
            }
        }

        // =================================================================
        // Streams (live updates)
        // =================================================================
        //
        // The server calls these; every stream function but
        // `stream_refuse` is for a connection the server made a stream.
        // It asks the streams' bookkeeping (`live.zig`) before it sends:
        // a stream has at most one send in progress, and a new event or
        // heartbeat is started only after `on_stream_sent_fn` said the
        // last one ended. A connection that is `.closing` is a stream
        // that ended: the server sends it nothing more and waits for
        // `on_close_fn`.
        //
        // A stream's events are encoded into the connection's own send
        // buffer: a stream never borrows a large one. The server checks
        // a page with `http_response.stream_page_fits` first.

        /// Answer the ready request with `page` as the first event of a
        /// stream, and keep the connection open: `.streaming`. The
        /// request is a Datastar request, its identity resolved; its
        /// bytes stay in the receive buffer for the stream's whole life.
        /// `set_cookie_header` is the cookie the server gives, if any.
        /// The result, or `on_stream_sent_fn`, says when the answer is
        /// sent. Nothing came after the request: the server closed one
        /// that did (`close_unanswered`).
        pub fn stream_open(
            conn: *Connection,
            page: []const u8,
            set_cookie_header: ?[]const u8,
        ) Sent {
            assert(conn.state == .ready);
            assert(conn.stream_client() == .datastar);
            stream_page_check(page);
            const encoded = sse.encode_stream_open(&conn.send_buf, set_cookie_header, page);
            return conn.stream_open_encoded(encoded);
        }

        /// As `stream_open`, for a first event the server wrote at
        /// `sse.stream_event_offset` of `send_buf`, `event_len` bytes: the
        /// engine's (`kissly.event_write`, within a stream's event:
        /// `http_response.engine_stream_event_fits`), or a Datastar patch
        /// event of a page that fits (`http_response.stream_page_fits`).
        /// The server writes before it lets go of the slot the page is
        /// in, and sends after.
        pub fn stream_open_written(
            conn: *Connection,
            event_len: usize,
            set_cookie_header: ?[]const u8,
        ) Sent {
            assert(conn.state == .ready);
            assert(event_len <= http_response.engine_stream_event_max);
            return conn.stream_open_encoded(
                sse.stream_open_frame(&conn.send_buf, set_cookie_header, event_len),
            );
        }

        fn stream_open_encoded(conn: *Connection, encoded: sse.StreamBytes) Sent {
            assert(conn.state == .ready);
            assert(conn.identity != null);
            assert(conn.send_buf_large == null);
            assert(conn.request_consumed > 0);
            assert(conn.request_consumed <= conn.recv_pos);
            // Nothing after its request: the server closed a stream
            // request that came with more before it took a place
            // (`close_unanswered`), and nothing arrives while `.ready`.
            assert(conn.request_consumed == conn.recv_pos);
            conn.state = .streaming;
            // What the last response on this connection left: no send.
            conn.send_start = 0;
            conn.send_len = 0;
            conn.send_pos = 0;
            // Armed before the send starts.
            conn.io.recv(
                conn.fd,
                &conn.stream_recv_buf,
                &conn.recv_completion,
                @ptrCast(conn),
                recv_callback,
            );
            return conn.stream_send(encoded);
        }

        /// Send `page` as the stream's next event.
        pub fn stream_event(conn: *Connection, page: []const u8) Sent {
            assert(conn.state == .streaming);
            assert(conn.stream_client() == .datastar);
            assert(!conn.stream_sending());
            stream_page_check(page);
            return conn.stream_send(sse.encode_stream_event(&conn.send_buf, page));
        }

        /// As `stream_event`, for the event the server wrote at
        /// `sse.stream_event_offset` (`stream_open_written`).
        pub fn stream_event_written(conn: *Connection, event_len: usize) Sent {
            assert(conn.state == .streaming);
            assert(!conn.stream_sending());
            assert(event_len <= http_response.engine_stream_event_max);
            return conn.stream_send(sse.stream_event_frame(&conn.send_buf, event_len));
        }

        /// Send the stream a heartbeat: an SSE comment, which the
        /// browser ignores, so that a quiet stream is not cut by a proxy
        /// and a reader that went away is found by the kernel's send
        /// timeout.
        pub fn stream_heartbeat(conn: *Connection) Sent {
            assert(conn.state == .streaming);
            assert(!conn.stream_sending());
            return conn.stream_send(sse.encode_stream_heartbeat(&conn.send_buf));
        }

        /// End the stream from the server's side (it lived its time, or
        /// its visitor's session changed), without the terminating
        /// chunk, so that the browser opens it again. A send in progress
        /// is cut short. `on_close_fn` says when the connection is free.
        pub fn stream_end(conn: *Connection) void {
            assert(conn.state == .streaming);
            log.debug("stream: ended by the server fd={d}", .{conn.fd});
            conn.terminate();
        }

        /// End the engine's stream from the server's side cleanly: the
        /// terminating chunk is sent, after the send in progress if one
        /// is, and the connection is terminated when it is. `.ending`
        /// until then; the server bounds it with a hold
        /// (`ServerStreams.ending_hold`, `ending_cut`).
        pub fn stream_finish(conn: *Connection) void {
            assert(conn.state == .streaming);
            assert(conn.stream_client() == .engine);
            assert(!conn.ending_chunk_pending);
            log.debug("stream: ending with its terminating chunk fd={d}", .{conn.fd});
            conn.state = .ending;
            if (conn.send_len > 0) {
                conn.ending_chunk_pending = true;
            } else {
                conn.ending_chunk_send();
            }
        }

        /// Its hold ended before its last bytes were sent: cut.
        pub fn ending_cut(conn: *Connection) void {
            assert(conn.state == .ending);
            log.mark.debug("stream: its terminating chunk not sent in its hold fd={d}", .{conn.fd});
            conn.terminate();
        }

        fn ending_chunk_send(conn: *Connection) void {
            assert(conn.state == .ending);
            assert(conn.send_len == 0);
            assert(!conn.ending_chunk_pending);
            const chunk = sse.stream_end_chunk;
            stdx.copy_disjoint(.exact, u8, conn.send_buf[0..chunk.len], chunk);
            _ = conn.stream_send(.{ .offset = 0, .len = chunk.len });
        }

        /// Refuse the ready stream request, for no place or because its
        /// first page could not be given: a stream's headers and one
        /// chunk with the SSE retry of `retry_ms`, then `.refusing`
        /// until the server ends it (`refusal_end`) without the
        /// terminating chunk, so that the browser asks again after the
        /// retry. `on_stream_sent_fn` says when the answer is sent, the
        /// hold's start. No stream is opened.
        pub fn stream_refuse(
            conn: *Connection,
            retry_ms: u32,
            set_cookie_header: ?[]const u8,
        ) Sent {
            assert(conn.state == .ready);
            assert(conn.identity != null);
            assert(conn.send_buf_large == null);
            assert(conn.request_consumed > 0);
            assert(conn.request_consumed <= conn.recv_pos);
            assert(retry_ms > 0);
            const encoded = sse.encode_stream_refusal(&conn.send_buf, set_cookie_header, retry_ms);
            switch (conn.stream_client()) {
                // The engine's: ended cleanly once its retry is sent, as
                // the engine opens a stream again after a clean end too,
                // after the wait it read. `.ending`, held by the server.
                .engine => {
                    conn.stream_answer_ending(encoded);
                    return .pending;
                },
                .datastar => {},
            }
            conn.state = .refusing;
            return conn.stream_answer_send(encoded);
        }

        /// Answer the ready engine stream request of a live call that
        /// failed (`Kissly-Request` with an order) with the failure
        /// notice, as any call's: a stream's headers, one chunk with the
        /// notice's event, `event_len` bytes the server wrote at
        /// `sse.stream_event_offset` (`failure_page.write_engine_event`),
        /// and the terminating chunk. The engine resolves the call and
        /// opens no stream again. `.ending`, held by the server, as the
        /// engine's refusal. No stream is opened.
        pub fn stream_call_failed_written(
            conn: *Connection,
            event_len: usize,
            set_cookie_header: ?[]const u8,
        ) void {
            assert(conn.state == .ready);
            assert(conn.request.?.client.engine_stream.order != 0);
            assert(conn.identity != null);
            assert(conn.send_buf_large == null);
            assert(conn.request_consumed > 0);
            assert(event_len <= http_response.engine_stream_event_max);
            conn.stream_answer_ending(
                sse.stream_open_frame(&conn.send_buf, set_cookie_header, event_len),
            );
        }

        /// The engine's stream answer that opens no stream, `encoded`
        /// (headers and one chunk), with the terminating chunk after it:
        /// `.ending` until it is sent.
        fn stream_answer_ending(conn: *Connection, encoded_answer: sse.StreamBytes) void {
            assert(conn.stream_client() == .engine);
            var encoded = encoded_answer;
            const chunk = sse.stream_end_chunk;
            const end = encoded.offset + encoded.len;
            stdx.copy_disjoint(.exact, u8, conn.send_buf[end..][0..chunk.len], chunk);
            encoded.len += chunk.len;
            conn.state = .ending;
            _ = conn.stream_answer_send(encoded);
        }

        /// Send a stream answer that opens no stream, its state set: a
        /// refusal's or a failed live call's.
        fn stream_answer_send(conn: *Connection, encoded: sse.StreamBytes) Sent {
            assert(conn.state == .refusing or conn.state == .ending);
            // As a stream's (`stream_open_encoded`).
            assert(conn.request_consumed == conn.recv_pos);
            conn.send_start = 0;
            conn.send_len = 0;
            conn.send_pos = 0;
            // Armed before the send starts, as a stream's.
            conn.io.recv(
                conn.fd,
                &conn.stream_recv_buf,
                &conn.recv_completion,
                @ptrCast(conn),
                recv_callback,
            );
            return conn.stream_send(encoded);
        }

        /// End the held refusal: its answer is sent and its hold is
        /// over. Without the terminating chunk, so the browser asks
        /// again after the retry it read. `on_close_fn` says when the
        /// connection is free.
        pub fn refusal_end(conn: *Connection) void {
            assert(conn.state == .refusing);
            assert(conn.send_len == 0);
            log.debug("refusal: held its time fd={d}", .{conn.fd});
            conn.terminate();
        }

        /// Whether a send of the stream is in progress.
        pub fn stream_sending(conn: *const Connection) bool {
            assert(conn.state == .streaming);
            return conn.send_len > 0;
        }

        /// Start the send of a stream's part. `.sent`: all of it was
        /// sent within this call, and what its end does was done
        /// (`stream_send_done`) but for telling the server, which the
        /// result does.
        fn stream_send(conn: *Connection, encoded: sse.StreamBytes) Sent {
            assert(conn.state == .streaming or conn.state == .refusing or
                conn.state == .ending);
            assert(conn.send_len == 0);
            assert(encoded.len > 0);
            assert(encoded.offset + encoded.len <= conn.send_buf.len);
            conn.send_start = encoded.offset;
            conn.send_len = encoded.len;
            conn.send_pos = 0;
            if (conn.send_now_all()) {
                conn.stream_send_done(.caller);
                return .sent;
            }
            conn.send_rest();
            return .pending;
        }

        /// A page that does not fit a stream is the server's to refuse
        /// (`http_response.stream_page_fits`): one that reaches here is
        /// a bug, and is not cut. A walk of the page, which the server
        /// made before (`stream_page_refused`): checked only when
        /// `constants.verify`. Without it, a page that does not fit
        /// still stops at the encoder's bounded writes into `send_buf`.
        fn stream_page_check(page: []const u8) void {
            if (!constants.verify) return;
            if (!http_response.stream_page_fits(page)) {
                @panic("stream page exceeded the connection's buffer once encoded");
            }
        }

        /// End a stream: shut its socket down, both ways, and free the
        /// connection once the kernel has given back every completion it
        /// still holds. The shutdown is what makes it give them back:
        /// the receive completes (end of file, or bytes the peer had
        /// sent) and a send in flight completes (bytes it had sent, or
        /// an error): on io_uring as tested with real sockets
        /// (`io.zig`, Linux only), on kqueue as read. A close instead
        /// would leave them in flight (`do_close`). The model is
        /// TigerBeetle's message bus (`terminate`, `terminate_join`,
        /// `terminate_close`); `SimIO` models the kernel's side.
        fn terminate(conn: *Connection) void {
            assert(conn.state == .streaming or conn.state == .refusing or
                conn.state == .ending);
            conn.ending_chunk_pending = false;
            conn.io.shutdown(conn.fd, .both);
            conn.state = .closing;
            conn.close_join();
        }

        /// Free the closing connection if the kernel holds none of its
        /// completions; else the last to come back calls this again.
        fn close_join(conn: *Connection) void {
            assert(conn.state == .closing);
            if (conn.recv_completion.operation != .none) return;
            if (conn.send_completion.operation != .none) return;
            conn.do_close();
        }

        /// Close the connection: close fd, reset state, notify server.
        /// TB pattern: close happens immediately in the callback, not
        /// deferred to tick. The server's on_close_fn decrements
        /// connections_used and handles any pipeline cleanup.
        ///
        /// Only with no completion in the kernel's hands. On io_uring a
        /// receive or send in flight holds the socket open past the
        /// close of its fd (no FIN is sent, and the operation waits on
        /// for as long as the peer does); on kqueue the close drops its
        /// event, and it never comes back. Either way the connection
        /// would be reused with a completion it cannot account for. A
        /// connection that is not streaming has none here: every exit
        /// but a completed send ends here from the callback of its one
        /// operation (a send error, a peer that closed, invalid HTTP),
        /// or with none submitted (a full receive buffer, a response
        /// whose request asked for the close). A stream ends through
        /// `terminate`, which waits for both of its own.
        pub fn do_close(conn: *Connection) void {
            conn.close(.callback);
        }

        /// Close the ready connection without an answer: a stream
        /// request that came with bytes after it. The caller is the
        /// server, which does itself what `on_close_fn` would say.
        pub fn close_unanswered(conn: *Connection) void {
            assert(conn.state == .ready);
            assert(conn.request_consumed < conn.recv_pos);
            conn.close(.caller);
        }

        /// Close, and tell the server by `on_close_fn`, or tell nobody:
        /// the caller of the call this runs within is told by its
        /// result (`Responded.closed`).
        fn close(conn: *Connection, told: Told) void {
            assert(conn.state != .free);
            assert(conn.recv_completion.operation == .none);
            assert(conn.send_completion.operation == .none);
            // A waiting connection is in a queue of the server's, and
            // is never closed there: the server takes it out, then
            // answers it.
            assert(conn.waiting == .none);
            assert(conn.active_next == null);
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
            conn.file_body = &.{};
            conn.file_pos = 0;
            conn.request_consumed = 0;
            conn.response_after = .close;
            conn.request = null;
            conn.ending_chunk_pending = false;
            conn.identity = null;
            if (told == .callback) conn.on_close_fn(conn.context, conn);
        }
    };
}
