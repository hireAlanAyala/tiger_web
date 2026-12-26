//! A connection's refusal of a request over a limit (`http.TooLarge`):
//! `.refusing`. Its body, its address or its headers are longer than the
//! server reads, so it is no request of any handler's; it is answered,
//! 200 as everything is (`docs/internal/decision-always-200.md`), with
//! the failure page that says so and names the limit
//! (`failure_page.TooLargeType`). A malformed request is not: it is
//! closed unanswered, as nobody can say what its bytes are.
//!
//! The answer has to arrive. A client that is still sending reads only
//! when it is done, and a socket closed with its client's bytes unread is
//! reset by the kernel, which destroys what the client has not read. So
//! (nginx's `lingering_close`):
//!
//! - the answer is sent at once, and then the sending side alone is shut
//!   down: a client that reads to the end sees it;
//! - all the while a receive is armed, and what arrives is dropped;
//! - the connection ends when its client ends it, or when a bound is
//!   passed: `constants.refusal_bytes_max` dropped,
//!   `constants.refusal_time_max_ms` in all, or
//!   `constants.refusal_quiet_max_ms` with nothing arriving or sent.
//!
//! Nothing that arrives is read as a request again: where the refused
//! one ends is its client's word (a stated length, two of them, none),
//! and a proxy in front may read it another way. There is no way back
//! from `.refusing` to `.receiving`.
//!
//! Who asked decides the answer's form: a document, or the browser
//! engine's notice. Headers that did not end within the limit may name
//! the engine past it (an address too long comes before every header), so
//! the refusal first looks for `Kissly-Request` in what follows, dropping
//! it all the same, until the headers end (`Answer.asking`).
//!
//! No server is needed: the connection writes, sends and ends by itself.
//! It is told the time by the server's tick (`Refusals.tick`), which looks
//! at the connections only while a refusal is in progress. The functions
//! of `Connection.refusal_of`, in their own file as a file's send is
//! (`connection_files.zig`), with callbacks of their own: a request within
//! its limits runs none of this.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const constants = @import("constants.zig");
const failure_page = @import("failure_page.zig");
const http = @import("http.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.connection));

/// A connection's refusal, from the limit found to its end.
pub const Refusal = struct {
    too_large: http.TooLarge,
    answer: Answer,
    /// The client ended its side: nothing more arrives, and no receive is
    /// armed. It may still read.
    received_end: bool,
    /// Bytes dropped since the limit was found.
    dropped: u32,
    /// Ticks since the limit was found, and since a byte last moved.
    ticks: u32,
    ticks_quiet: u32,

    pub const Answer = enum {
        /// Not written: whether the engine asked is not known yet.
        asking,
        sending,
        /// Sent whole, and the sending side shut down.
        sent,
    };
};

/// The server's refusals in progress: how many, so that a tick with none
/// looks at no connection.
pub const Refusals = struct {
    open: u32 = 0,
    /// Begun since the last tick, for the server's count of failures.
    begun: u32 = 0,

    /// Tell every refusal in progress that a tick passed. Returns how
    /// many began since the last.
    pub fn tick(refusals: *Refusals, connections: anytype) u32 {
        const begun = refusals.begun;
        refusals.begun = 0;
        if (refusals.open == 0) return begun;
        const open = refusals.open;
        var found: u32 = 0;
        for (connections) |*conn| {
            if (conn.state != .refusing) continue;
            found += 1;
            @TypeOf(conn.*).refusal_of.tick(conn);
        }
        // Pair: counted where each began and ended, found by state here.
        assert(found == open);
        assert(refusals.open <= open);
        return begun;
    }
};

pub fn RefusalType(
    comptime Connection: type,
    comptime request_body_max: u32,
    comptime engine_build: u128,
) type {
    return struct {
        const Page = failure_page.TooLargeType(request_body_max, engine_build);

        /// What is looked for past the limit: the engine's header at the
        /// start of a line, its name in any case, and the headers' end.
        const engine_line = "\r\n" ++ http.dispatch_header_name ++ ":";
        const headers_end = "\r\n\r\n";
        /// The bytes kept from one receive to the next, so that either is
        /// found however it was cut.
        const tail_max = engine_line.len - 1;

        comptime {
            assert(headers_end.len <= engine_line.len);
            assert(tail_max < http.recv_buf_size(request_body_max));
            assert(failure_page.engine_response_size_max <= http.send_buf_max);
            // `dropped` holds the bound and one receive past it.
            assert(constants.refusal_bytes_max <= std.math.maxInt(u32) / 2);
        }

        /// Refuse the request being received: the bytes received so far,
        /// `recv_buf[0..recv_pos]`, show it over a limit. Never ends the
        /// connection, nor calls the server, within the call: a receive
        /// is armed first.
        pub fn begin(conn: *Connection, too_large: http.TooLarge) void {
            assert(conn.state == .receiving);
            assert(conn.request == null);
            assert(conn.identity == null);
            assert(conn.send_buf_large == null);
            assert(conn.recv_completion.operation == .none);
            assert(conn.send_completion.operation == .none);
            assert(conn.recv_pos > 0);
            report(conn, too_large);
            conn.state = .refusing;
            conn.refusal = .{
                .too_large = too_large,
                .answer = .asking,
                .received_end = false,
                .dropped = 0,
                .ticks = 0,
                .ticks_quiet = 0,
            };
            conn.refusals.open += 1;
            conn.refusals.begun += 1;
            // With no engine every request is a navigation (`http.Client`).
            if (engine_build == 0) conn.refusal.too_large.engine = false;
            if (conn.refusal.too_large.engine != null) {
                conn.recv_pos = 0;
            } else {
                // The whole buffer: what followed the limit may have
                // arrived with it.
                asker_find(conn);
            }
            receive(conn);
            if (conn.refusal.too_large.engine != null) answer(conn);
            assert(conn.state == .refusing);
        }

        /// One line for the developer: the limit, and what sets it.
        /// Nothing of what the visitor sent but how much.
        fn report(conn: *const Connection, too_large: http.TooLarge) void {
            switch (too_large.limit) {
                .body => log.mark.warn("request too large: a body of {d}{s} bytes, the limit " ++
                    "is {d}: body_max in .tigerweb sets it fd={d}", .{
                    too_large.body_len,
                    if (too_large.body_len == std.math.maxInt(u32)) " or more" else "",
                    request_body_max,
                    conn.fd,
                }),
                .address => log.mark.warn("request too large: its address and headers are over " ++
                    "{d} bytes, most of them the address: the limit is fixed, send what is " ++
                    "long in a body fd={d}", .{ http.max_header_size, conn.fd }),
                .headers => log.mark.warn("request too large: its address and headers are over " ++
                    "{d} bytes, most of them headers (cookies are the usual cause): the limit " ++
                    "is fixed fd={d}", .{ http.max_header_size, conn.fd }),
            }
        }

        fn receive(conn: *Connection) void {
            assert(conn.state == .refusing);
            assert(!conn.refusal.received_end);
            assert(conn.recv_pos <= tail_max);
            const buffer = conn.recv_buf[conn.recv_pos..];
            conn.io.recv(conn.fd, buffer, &conn.recv_completion, @ptrCast(conn), recv_callback);
        }

        fn recv_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            assert(conn.fd > 0);
            assert(conn.recv_completion.operation == .none);
            defer if (constants.verify) conn.invariants();

            if (conn.state == .closing) return conn.close_join();
            assert(conn.state == .refusing);
            assert(!conn.refusal.received_end);
            if (result < 0) return cut(conn, "the client is gone");
            if (result == 0) {
                // Its side is ended. It may be waiting for the answer
                // still: that is sent whole first.
                conn.refusal.received_end = true;
                switch (conn.refusal.answer) {
                    .asking => answer(conn),
                    .sending => {},
                    .sent => end(conn),
                }
                return;
            }
            const received: u32 = @intCast(result);
            conn.refusal.ticks_quiet = 0;
            conn.refusal.dropped += received;
            if (conn.refusal.dropped > constants.refusal_bytes_max) {
                return cut(conn, "its client sent past the most that is dropped");
            }
            if (conn.refusal.answer == .asking) {
                conn.recv_pos += received;
                assert(conn.recv_pos <= conn.recv_buf.len);
                asker_find(conn);
            } else {
                assert(conn.recv_pos == 0);
            }
            receive(conn);
            if (conn.refusal.answer == .asking and conn.refusal.too_large.engine != null) {
                answer(conn);
            }
        }

        /// Whether what arrived says who asked: the engine's header, or
        /// the headers' end without it. Else its tail is kept. Each byte
        /// is looked at once, but for the tail.
        fn asker_find(conn: *Connection) void {
            assert(conn.refusal.answer == .asking);
            assert(conn.refusal.too_large.engine == null);
            const arrived = conn.recv_buf[0..conn.recv_pos];
            const end_at = std.mem.indexOf(u8, arrived, headers_end);
            const headers = arrived[0 .. end_at orelse arrived.len];
            if (std.ascii.indexOfIgnoreCase(headers, engine_line) != null) {
                conn.refusal.too_large.engine = true;
            } else if (end_at != null) {
                conn.refusal.too_large.engine = false;
            } else {
                return tail_keep(conn);
            }
            conn.recv_pos = 0;
        }

        /// Keep the last bytes received, at the start of the buffer.
        fn tail_keep(conn: *Connection) void {
            if (conn.recv_pos <= tail_max) return;
            const tail = conn.recv_buf[conn.recv_pos - tail_max .. conn.recv_pos];
            stdx.copy_left(.exact, u8, conn.recv_buf[0..tail_max], tail);
            conn.recv_pos = tail_max;
        }

        /// Write the answer and send it. Who asked, if it is still not
        /// known, is a navigation.
        fn answer(conn: *Connection) void {
            assert(conn.state == .refusing);
            assert(conn.refusal.answer == .asking);
            assert(conn.send_completion.operation == .none);
            const too_large = &conn.refusal.too_large;
            conn.send_start = 0;
            conn.send_pos = 0;
            conn.send_len = Page.write(
                &conn.send_buf,
                too_large.limit,
                if (too_large.engine orelse false)
                    .engine
                else if (too_large.head)
                    .navigation_head
                else
                    .navigation,
            );
            // What is received from here on is dropped where it lands.
            conn.recv_pos = 0;
            conn.refusal.answer = .sending;
            send(conn);
        }

        /// Send what the socket takes at once, and leave the rest with
        /// the kernel. Bounded: every pass sends a byte of the answer.
        fn send(conn: *Connection) void {
            assert(conn.state == .refusing);
            assert(conn.refusal.answer == .sending);
            assert(conn.send_completion.operation == .none);
            while (conn.send_pos < conn.send_len) {
                const rest = conn.send_buf[conn.send_pos..conn.send_len];
                const sent = conn.io.send_now(conn.fd, rest) orelse {
                    conn.io.send(
                        conn.fd,
                        rest,
                        &conn.send_completion,
                        @ptrCast(conn),
                        send_callback,
                    );
                    return;
                };
                conn.send_pos += @intCast(sent);
            }
            assert(conn.send_pos == conn.send_len);
            conn.refusal.answer = .sent;
            conn.refusal.ticks_quiet = 0;
            if (conn.refusal.received_end) return end(conn);
            // The client that reads to the end of the answer has it now;
            // what it sends is received on.
            conn.io.shutdown(conn.fd, .send);
        }

        fn send_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            assert(conn.fd > 0);
            assert(conn.send_completion.operation == .none);
            defer if (constants.verify) conn.invariants();

            if (conn.state == .closing) return conn.close_join();
            if (result <= 0) return cut(conn, "the answer could not be sent");
            conn.send_pos += @intCast(result);
            assert(conn.send_pos <= conn.send_len);
            conn.refusal.ticks_quiet = 0;
            send(conn);
        }

        /// A tick passed.
        fn tick(conn: *Connection) void {
            assert(conn.state == .refusing);
            const refusal = &conn.refusal;
            refusal.ticks += 1;
            refusal.ticks_quiet += 1;
            if (refusal.ticks >= constants.refusal_time_max_ticks) {
                return cut(conn, "its time is up");
            }
            if (refusal.ticks_quiet < constants.refusal_quiet_max_ticks) return;
            switch (refusal.answer) {
                // Its headers stopped short of their end: told anyway,
                // and given as long again to read it.
                .asking => {
                    refusal.ticks_quiet = 0;
                    answer(conn);
                },
                .sending, .sent => cut(conn, "its client is quiet"),
            }
        }

        /// The answer is sent and the client has ended its side: nothing
        /// is unread, nothing is in flight.
        fn end(conn: *Connection) void {
            assert(conn.state == .refusing);
            assert(conn.refusal.received_end);
            assert(conn.refusal.answer == .sent);
            log.mark.debug("refusal: ended by its client fd={d}", .{conn.fd});
            conn.refusals.open -= 1;
            conn.do_close();
        }

        /// End the connection whatever its client still does: its socket
        /// is shut down, and it is freed when the kernel has given back
        /// what it held (`Connection.close_join`).
        fn cut(conn: *Connection, comptime why: []const u8) void {
            assert(conn.state == .refusing);
            log.mark.debug("refusal: cut: " ++ why ++ " fd={d}", .{conn.fd});
            conn.refusals.open -= 1;
            conn.io.shutdown(conn.fd, .both);
            conn.state = .closing;
            conn.close_join();
        }

        /// `Connection.invariants`, for `.refusing`.
        pub fn invariants(conn: *const Connection) void {
            assert(conn.state == .refusing);
            assert(conn.fd > 0);
            // No request, and nobody's: nothing can answer it but this.
            assert(conn.request == null);
            assert(conn.identity == null);
            assert(conn.waiting == .none);
            assert(conn.send_buf_large == null);
            assert(conn.refusals.open > 0);
            const refusal = &conn.refusal;
            assert(refusal.dropped <= constants.refusal_bytes_max);
            assert(refusal.ticks < constants.refusal_time_max_ticks);
            assert(refusal.ticks_quiet <= refusal.ticks);
            assert(conn.recv_pos <= tail_max);
            assert((conn.recv_completion.operation == .recv) == !refusal.received_end);
            assert((conn.send_completion.operation == .send) == (refusal.answer == .sending));
            switch (refusal.answer) {
                .asking => {
                    assert(refusal.too_large.engine == null);
                    assert(!refusal.received_end);
                },
                .sending => assert(conn.send_pos < conn.send_len),
                // With both sides ended it would be closed.
                .sent => assert(!refusal.received_end),
            }
        }
    };
}
