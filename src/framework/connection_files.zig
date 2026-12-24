//! A connection's send of a file compiled into the server
//! (`files.zig`): `.sending_file`. The response's headers are in the
//! connection's own send buffer; its body is memory the binary holds
//! and is sent from where it is, never copied: a file may be larger
//! than every buffer the server has (`files.file_size_max`, 4 MiB,
//! against a connection's 64 KiB and a borrowed 128 KiB).
//!
//! The headers go first, whole, then the body, in pieces of at most
//! `piece_max` bytes. A piece that the socket takes only part of is
//! continued from where it stopped. After the last byte the connection
//! does what it does after any response (`Connection.send_complete`): it
//! closes, or goes back to receiving, and the request written behind this
//! one, if it is whole, is the server's to take. As for any response the
//! server is never called back from inside its own call
//! (`Connection.Responded`): a file all sent within `respond` is that
//! call's result, and one that ends later is told by the callbacks. A
//! send that fails (the client went away) closes the connection. No
//! receive is armed while a file is sent, as for `.sending`: a client
//! that leaves is found by the send, and one that stops reading by the
//! kernel's send timeout (`io.zig`, `TCP_USER_TIMEOUT`).
//!
//! The functions of `Connection.file`, in their own file so that the
//! connection's holds only the state: `ConnectionType` declares the
//! state, the two fields (`file_body`, `file_pos`) and this.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const constants = @import("constants.zig");
const files = @import("files.zig");
const http = @import("http.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.connection));

/// The most bytes of a file given to the kernel in one send, and the
/// most sent without waiting for a completion. What it bounds: the work
/// one connection's file does in one turn of the event loop, so that a
/// 4 MiB file to a fast reader does not hold the one thread while
/// other requests wait (at most 2 pieces a turn: the completed send
/// and what is sent at once after it). Why 64 KiB: a connection's own
/// send buffer, so a file's turn is what any response's may be. A
/// file over it is simply sent in more turns.
pub const piece_max = http.send_buf_max;

pub fn FileSendType(comptime Connection: type) type {
    return struct {
        /// Answer the ready request with a file: its headers,
        /// `header_len` bytes the server wrote at the start of
        /// `send_buf` (`files.header_write`), then `body`, static
        /// memory (empty for a HEAD). The headers say what the request
        /// asked of its connection (`http.Request.close`): the response
        /// itself asks nothing, so the connection does what they say.
        pub fn respond(
            conn: *Connection,
            header_len: u32,
            body: []const u8,
        ) Connection.Responded {
            assert(conn.state == .ready);
            assert(conn.request != null);
            assert(header_len > 0);
            assert(header_len <= files.header_size_max);
            assert(body.len <= files.file_size_max);
            assert(conn.send_buf_large == null);
            assert(conn.file_body.len == 0);
            assert(conn.file_pos == 0);
            conn.state = .sending_file;
            conn.send_start = 0;
            conn.send_len = header_len;
            conn.send_pos = 0;
            conn.file_body = body;
            conn.response_after = .keep;
            return send(conn, .caller) orelse .pending;
        }

        /// What is sent next: the rest of the headers, then the next
        /// piece of the body. Empty when every byte is sent.
        fn piece(conn: *const Connection) []const u8 {
            if (conn.send_pos < conn.send_len) return conn.send_buf[conn.send_pos..conn.send_len];
            const rest = conn.file_body[conn.file_pos..];
            return rest[0..@min(rest.len, piece_max)];
        }

        /// `sent` bytes of `piece` went out.
        fn advance(conn: *Connection, sent: usize) void {
            assert(sent > 0);
            if (conn.send_pos < conn.send_len) {
                assert(conn.file_pos == 0);
                assert(sent <= conn.send_len - conn.send_pos);
                conn.send_pos += @intCast(sent);
            } else {
                assert(sent <= conn.file_body.len - conn.file_pos);
                assert(sent <= piece_max);
                conn.file_pos += @intCast(sent);
            }
        }

        /// Send what the socket takes at once, up to `piece_max`, then
        /// leave the next piece with the kernel. Bounded: every pass of
        /// the loop sends at least a byte of the budget. What the
        /// response's end did when every byte went out here, null when
        /// a send is with the kernel.
        fn send(conn: *Connection, told: Connection.Told) ?Connection.Responded {
            assert(conn.state == .sending_file);
            assert(conn.send_completion.operation == .none);
            var budget: usize = piece_max;
            while (true) {
                const next = piece(conn);
                if (next.len == 0) return done(conn, told);
                if (budget == 0) break;
                const now = next[0..@min(next.len, budget)];
                const sent = conn.io.send_now(conn.fd, now) orelse break;
                assert(sent <= now.len);
                advance(conn, sent);
                budget -= sent;
            }
            const next = piece(conn);
            assert(next.len > 0);
            conn.io.send(conn.fd, next, &conn.send_completion, @ptrCast(conn), send_callback);
            return null;
        }

        fn send_callback(ctx: *anyopaque, result: i32) void {
            const conn: *Connection = @ptrCast(@alignCast(ctx));
            // Only the connection that submitted the send gets its
            // completion, and a file's send is never cut by a shutdown:
            // nothing ends it but its own completion.
            assert(conn.fd > 0);
            assert(conn.state == .sending_file);
            assert(conn.send_completion.operation == .none);
            defer if (constants.verify) conn.invariants();

            stdx.maybe(result <= 0);
            if (result <= 0) {
                log.mark.debug("file: send error fd={d} result={d} sent={d} of {d}", .{
                    conn.fd,
                    result,
                    conn.file_pos,
                    conn.file_body.len,
                });
                conn.do_close();
                return;
            }
            advance(conn, @intCast(result));
            _ = send(conn, .callback);
        }

        /// Every byte is sent: the connection is any connection whose
        /// response is.
        fn done(conn: *Connection, told: Connection.Told) Connection.Responded {
            assert(conn.state == .sending_file);
            assert(conn.send_pos == conn.send_len);
            assert(conn.file_pos == conn.file_body.len);
            assert(conn.send_completion.operation == .none);
            conn.file_body = &.{};
            conn.file_pos = 0;
            return conn.send_complete(told);
        }

        /// `Connection.invariants`, for `.sending_file`.
        pub fn invariants(conn: *const Connection) void {
            assert(conn.state == .sending_file);
            assert(conn.fd > 0);
            assert(conn.send_start == 0);
            assert(conn.send_len > 0);
            assert(conn.send_len <= files.header_size_max);
            assert(conn.send_pos <= conn.send_len);
            assert(conn.file_body.len <= files.file_size_max);
            assert(conn.file_pos <= conn.file_body.len);
            // The body begins when the headers are sent.
            if (conn.file_pos > 0) assert(conn.send_pos == conn.send_len);
            // Else it would be done.
            assert(conn.send_pos < conn.send_len or conn.file_pos < conn.file_body.len);
            assert(conn.send_completion.operation == .send);
            assert(conn.recv_completion.operation == .none);
            // A file is nobody's: no visitor was resolved for it.
            assert(conn.identity == null);
            assert(conn.waiting == .none);
            assert(conn.request != null);
            assert(conn.response_after == .keep);
            assert(conn.request_consumed > 0);
            assert(conn.request_consumed <= conn.recv_pos);
        }
    };
}
