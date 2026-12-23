//! The connection's side of a stream of live updates
//! (`docs/internal/decision-live-updates.md`): `.streaming`, its chunked events and
//! heartbeats, the receive it keeps armed, its end from either side,
//! and a refusal. Driven directly with `SimIO`, with no server: the
//! server calls the functions these tests call (`stream_open`,
//! `stream_event`, `stream_heartbeat`, `stream_end`, `stream_refuse`)
//! and is told by the callbacks they count.
//!
//! After every stream: the connection is free, told closed once, and
//! the kernel holds none of its completions (`SimIO.pending_on`); a
//! completion that came back to it afterwards would fail its callbacks'
//! assertions, and the connection is used again to see that none does.

const std = @import("std");
const assert = std.debug.assert;
const PRNG = @import("stdx").PRNG;
const App = @import("app.zig");
const SimIO = @import("sim_io.zig").SimIO;
const ConnectionType = @import("framework/connection.zig").ConnectionType;
const ResponsePool = @import("framework/response_pool.zig").ResponsePool;
const http_response = @import("framework/http_response.zig");
const sse = @import("framework/sse.zig");
const marks = @import("framework/marks.zig");

const Connection = ConnectionType(SimIO, App.request_body_max);

const client = 0;
const listen_fd: SimIO.fd_t = 1;
const ticks_max = 1_000;

/// The headers of a stream the server gives no cookie with.
const stream_headers = sse.stream_status_and_headers ++ "\r\n";

const Harness = struct {
    io: SimIO,
    pool: ResponsePool,
    conn: Connection,
    /// The fd of the connection under test, for the accounting after it.
    fd: SimIO.fd_t,
    /// What the connection told the server.
    ready: u32,
    sent: u32,
    closed: u32,

    fn create(seed: u64) !*Harness {
        const h = try std.testing.allocator.create(Harness);
        errdefer std.testing.allocator.destroy(h);
        h.io = SimIO.init(seed);
        h.pool = try ResponsePool.init(std.testing.allocator);
        h.conn = Connection.init(
            &h.io,
            @ptrCast(h),
            on_ready,
            on_close,
            on_stream_sent,
            &h.pool,
        );
        h.fd = 0;
        h.ready = 0;
        h.sent = 0;
        h.closed = 0;
        return h;
    }

    fn destroy(h: *Harness) void {
        h.pool.deinit(std.testing.allocator);
        std.testing.allocator.destroy(h);
    }

    fn on_ready(context: *anyopaque, conn: *Connection) void {
        const h: *Harness = @ptrCast(@alignCast(context));
        assert(conn == &h.conn);
        assert(conn.state == .ready);
        h.ready += 1;
    }

    fn on_close(context: *anyopaque, conn: *Connection) void {
        const h: *Harness = @ptrCast(@alignCast(context));
        assert(conn == &h.conn);
        assert(conn.state == .free);
        conn.invariants();
        h.closed += 1;
    }

    fn on_stream_sent(context: *anyopaque, conn: *Connection) void {
        const h: *Harness = @ptrCast(@alignCast(context));
        assert(conn == &h.conn);
        switch (conn.state) {
            .streaming => assert(!conn.stream_sending()),
            .refusing => assert(conn.send_len == 0),
            else => unreachable,
        }
        h.sent += 1;
    }

    fn tick(h: *Harness) void {
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        h.conn.invariants();
    }

    /// A client connects, its connection is accepted, and it sends a
    /// Datastar GET, read until it is whole and resolved, as the server
    /// resolves it (`Server.try_dispatch`) before it answers.
    fn request(h: *Harness) !void {
        assert(h.conn.state == .free);
        h.io.connect_client(client, listen_fd);
        h.fd = h.io.try_accept(listen_fd).?;
        h.conn.on_accept(h.fd);
        h.io.inject_get_datastar(client, "/live");
        const ready_before = h.ready;
        for (0..ticks_max) |_| {
            h.tick();
            if (h.ready > ready_before) break;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(.ready, h.conn.state);
        h.conn.is_datastar_request = true;
        h.conn.identity = .{ .visitor = 7, .user = 0, .is_new_visitor = false };
    }

    fn open(h: *Harness, page: []const u8) !void {
        try h.request();
        h.sent = 0;
        h.closed = 0;
        h.conn.stream_open(page, null);
        try std.testing.expectEqual(.streaming, h.conn.state);
    }

    fn tick_until_sent(h: *Harness, sent: u32) !void {
        for (0..ticks_max) |_| {
            if (h.sent == sent) break;
            h.tick();
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(sent, h.sent);
        try std.testing.expect(!h.conn.stream_sending());
    }

    fn tick_until_free(h: *Harness) !void {
        for (0..ticks_max) |_| {
            if (h.conn.state == .free) break;
            h.tick();
        } else return error.TestUnexpectedResult;
        try h.expect_accounted();
    }

    /// The connection is free, was told closed once, and the kernel
    /// holds none of its completions; the client saw the end.
    fn expect_accounted(h: *Harness) !void {
        try std.testing.expectEqual(.free, h.conn.state);
        try std.testing.expectEqual(@as(u32, 1), h.closed);
        try std.testing.expectEqual(@as(u32, 0), h.io.pending_on(h.fd));
        try std.testing.expectEqual(@as(u32, 0), h.io.pending_count);
        try std.testing.expect(h.io.clients[client].server_closed);
        h.conn.invariants();
    }

    /// What the client was sent.
    fn received(h: *const Harness) []const u8 {
        const sim_client = &h.io.clients[client];
        return sim_client.recv_buf[0..sim_client.recv_len];
    }
};

fn seed_testing() u64 {
    var prng = PRNG.from_seed_testing();
    return prng.int(u64);
}

/// A page of `lines` lines, each naming `event`.
fn page_lines(buf: []u8, event: u32, lines: u32) []const u8 {
    var stream = std.io.fixedBufferStream(buf);
    for (0..lines) |line| {
        if (line > 0) stream.writer().writeByte('\n') catch unreachable;
        stream.writer().print("<p id=\"e{d}\">line {d}</p>", .{ event, line }) catch unreachable;
    }
    return stream.getWritten();
}

/// `bytes` is exactly one chunk, holding `data`.
fn expect_one_chunk(bytes: []const u8, data: []const u8) !void {
    var head_buf: [16]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "{x}\r\n", .{data.len});
    try std.testing.expect(std.mem.startsWith(u8, bytes, head));
    try std.testing.expectEqual(head.len + data.len + 2, bytes.len);
    try std.testing.expectEqualStrings(data, bytes[head.len..][0..data.len]);
    try std.testing.expectEqualStrings("\r\n", bytes[head.len + data.len ..]);
}

/// `bytes` is exactly one chunk holding the patch event of `page`, which
/// the browser reads back as `page`.
fn expect_event_chunk(bytes: []const u8, page: []const u8) !void {
    var event_buf: [64 * 1024]u8 = undefined;
    const event = event_buf[0..sse.encode_patch_event(&event_buf, page)];
    try expect_one_chunk(bytes, event);
    var read_buf: [64 * 1024]u8 = undefined;
    const read = sse.read_event_value(event, "datastar-patch-elements", "elements", &read_buf);
    try std.testing.expectEqualStrings(page, read.?);
}

/// No byte of the stream is the terminating chunk: what the client got
/// is whole chunks after the headers, with none of size zero.
fn expect_no_terminating_chunk(received: []const u8) !void {
    const header_end = std.mem.indexOf(u8, received, "\r\n\r\n").? + 4;
    var body_buf: [256 * 1024]u8 = undefined;
    try std.testing.expect(sse.read_stream_chunks(received[header_end..], &body_buf) != null);
}

test "stream: opened, then three events, each one chunk of one event, sent in order" {
    var prng = PRNG.from_seed_testing();
    const h = try Harness.create(prng.int(u64));
    defer h.destroy();

    h.io.send_now_fault_probability = PRNG.ratio(prng.int_inclusive(u64, 2), 2);

    var page_buf: [4][4096]u8 = undefined;
    const first = page_lines(&page_buf[0], 0, 3);
    try h.open(first);
    try h.tick_until_sent(1);
    try std.testing.expect(std.mem.startsWith(u8, h.received(), stream_headers));
    try expect_event_chunk(h.received()[stream_headers.len..], first);

    for (1..4) |event| {
        const page = page_lines(&page_buf[event], @intCast(event), @intCast(event * 5));
        const before = h.received().len;
        h.conn.stream_event(page);
        try h.tick_until_sent(@intCast(event + 1));
        try expect_event_chunk(h.received()[before..], page);
    }
    // The request stays as it came, for the re-renders.
    const request = h.conn.recv_buf[0..h.conn.recv_pos];
    try std.testing.expect(std.mem.startsWith(u8, request, "GET /live "));
    try std.testing.expectEqual(h.conn.request_consumed, h.conn.recv_pos);
    try std.testing.expect(h.conn.is_datastar_request);
    try std.testing.expect(h.conn.identity != null);
    try std.testing.expect(!h.io.clients[client].server_closed);

    h.conn.stream_end();
    try h.tick_until_free();
    try expect_no_terminating_chunk(h.received());
}

test "stream: the headers, with a cookie, and no length or close" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.request();
    const cookie = "Set-Cookie: __Host-tiger_id=abc; Path=/; HttpOnly\r\n";
    h.conn.stream_open("<p>a</p>", cookie);
    try h.tick_until_sent(1);
    const received = h.received();
    const header_end = std.mem.indexOf(u8, received, "\r\n\r\n").? + 4;
    try std.testing.expectEqualStrings(
        sse.stream_status_and_headers ++ cookie ++ "\r\n",
        received[0..header_end],
    );
    const headers = received[0..header_end];
    try std.testing.expect(std.mem.indexOf(u8, headers, "Transfer-Encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, headers, "X-Accel-Buffering: no\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, headers, "Content-Length") == null);
    try std.testing.expect(std.mem.indexOf(u8, headers, "Connection") == null);
    try expect_event_chunk(received[header_end..], "<p>a</p>");
    h.conn.stream_end();
    try h.tick_until_free();
}

test "stream: a page fits a stream up to the connection's buffer, never a large one" {
    var page_buf: [http_response.stream_page_max + 1]u8 = undefined;
    @memset(&page_buf, 'a');
    const page_max = http_response.stream_page_max;
    try std.testing.expect(http_response.stream_page_fits(page_buf[0..page_max]));
    try std.testing.expect(!http_response.stream_page_fits(&page_buf));
    // The worst case: only line breaks, 16 bytes each in the event.
    @memset(&page_buf, '\n');
    try std.testing.expect(http_response.stream_page_fits(page_buf[0..4_068]));
    try std.testing.expect(!http_response.stream_page_fits(page_buf[0..4_069]));

    // The largest page is sent whole, as one chunk.
    @memset(&page_buf, 'a');
    const page = page_buf[0..page_max];
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.open(page);
    try h.tick_until_sent(1);
    try std.testing.expect(std.mem.startsWith(u8, h.received(), stream_headers));
    try expect_event_chunk(h.received()[stream_headers.len..], page);
    h.conn.stream_end();
    try h.tick_until_free();
}

test "stream: a heartbeat is one chunk holding an SSE comment" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.open("<p>a</p>");
    try h.tick_until_sent(1);
    const before = h.received().len;
    h.conn.stream_heartbeat();
    try h.tick_until_sent(2);
    const heartbeat = h.received()[before..];
    try expect_one_chunk(heartbeat, ":\n\n");
    // Not an event the browser acts on.
    var read_buf: [64]u8 = undefined;
    try std.testing.expect(sse.read_event_value(
        ":\n\n",
        "datastar-patch-elements",
        "elements",
        &read_buf,
    ) == null);
    h.io.disconnect_client(client);
    try h.tick_until_free();
}

test "stream: an event sent in many parts arrives whole, and is told sent once" {
    var prng = PRNG.from_seed_testing();
    const h = try Harness.create(prng.int(u64));
    defer h.destroy();

    // Every send goes to the kernel, which takes a random part of it.
    h.io.send_now_fault_probability = PRNG.ratio(1, 1);

    var page_buf: [http_response.stream_page_max]u8 = undefined;
    const page = page_lines(&page_buf, 1, 1_000);
    try std.testing.expect(http_response.stream_page_fits(page));
    try h.open("<p>a</p>");
    try h.tick_until_sent(1);
    for (0..3) |round| {
        const before = h.received().len;
        h.conn.stream_event(page);
        var ticks: u32 = 0;
        while (h.sent == round + 1) : (ticks += 1) {
            try std.testing.expect(h.conn.stream_sending());
            h.tick();
        }
        try std.testing.expectEqual(@as(u32, @intCast(round + 2)), h.sent);
        try std.testing.expect(ticks > 1);
        try expect_event_chunk(h.received()[before..], page);
    }
    h.conn.stream_end();
    try h.tick_until_free();
}

test "stream: the client closes while it is idle" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.open("<p>a</p>");
    try h.tick_until_sent(1);
    h.tick();
    try std.testing.expectEqual(.streaming, h.conn.state);
    try std.testing.expectEqual(@as(u32, 1), h.io.pending_on(h.fd));

    const mark = marks.check("stream: ended by the client");
    h.io.disconnect_client(client);
    try h.tick_until_free();
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sent);
}

test "stream: the client closes while a send and the receive are in flight" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.open("<p>a</p>");
    try h.tick_until_sent(1);
    // The client stops reading: the next event waits in the kernel.
    h.io.stall_client(client, true);
    h.conn.stream_event("<p>b</p>");
    for (0..5) |_| h.tick();
    try std.testing.expect(h.conn.stream_sending());
    try std.testing.expectEqual(@as(u32, 2), h.io.pending_on(h.fd));

    h.io.disconnect_client(client);
    h.tick();
    // Both completions came back in the one tick: the connection is
    // free, and the send that was cut short was not told sent.
    try h.expect_accounted();
    try std.testing.expectEqual(@as(u32, 1), h.sent);
}

test "stream: the server ends a stream while a send and the receive are in flight" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.open("<p>a</p>");
    try h.tick_until_sent(1);
    h.io.stall_client(client, true);
    h.conn.stream_event("<p>b</p>");
    h.tick();
    try std.testing.expect(h.conn.stream_sending());

    h.conn.stream_end();
    // Shut down, and waiting for the kernel to give both back: not free
    // yet, and not told closed.
    try std.testing.expectEqual(.closing, h.conn.state);
    try std.testing.expectEqual(@as(u32, 0), h.closed);
    try std.testing.expectEqual(@as(u32, 2), h.io.pending_on(h.fd));
    h.tick();
    try h.expect_accounted();
    try std.testing.expectEqual(@as(u32, 1), h.sent);
    // The client has the first event and no more: no terminating chunk.
    try std.testing.expect(std.mem.startsWith(u8, h.received(), stream_headers));
    try expect_event_chunk(h.received()[stream_headers.len..], "<p>a</p>");
}

test "stream: a byte from the client ends the stream" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    try h.open("<p>a</p>");
    try h.tick_until_sent(1);
    const mark = marks.check("stream: ended by the client");
    h.io.inject_bytes(client, "G");
    try h.tick_until_free();
    try mark.expect_hit();
}

test "stream: bytes after the opening request end the stream before anything is sent" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    // The request and a byte after it, read together.
    h.io.recv_whole = true;
    h.io.connect_client(client, listen_fd);
    h.fd = h.io.try_accept(listen_fd).?;
    h.conn.on_accept(h.fd);
    h.io.inject_get_datastar(client, "/live");
    h.io.inject_bytes(client, "G");
    h.tick();
    try std.testing.expectEqual(.ready, h.conn.state);
    try std.testing.expect(h.conn.recv_pos > h.conn.request_consumed);
    h.conn.is_datastar_request = true;
    h.conn.identity = .{ .visitor = 7, .user = 0, .is_new_visitor = false };

    const mark = marks.check("stream: bytes after its request");
    h.conn.stream_open("<p>a</p>", null);
    try mark.expect_hit();
    try h.expect_accounted();
    try std.testing.expectEqual(@as(u32, 0), h.sent);
    try std.testing.expectEqual(@as(usize, 0), h.received().len);
}

/// Refuse the request with a retry of `retry_ms`, and tick until the
/// refusal is sent: held, its receive armed, nothing more to send.
fn refuse_sent(h: *Harness, retry_ms: u32, cookie: ?[]const u8) !void {
    try h.request();
    h.sent = 0;
    h.closed = 0;
    h.conn.stream_refuse(retry_ms, cookie);
    try std.testing.expectEqual(.refusing, h.conn.state);
    for (0..ticks_max) |_| {
        if (h.sent == 1) break;
        h.tick();
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(.refusing, h.conn.state);
    try std.testing.expectEqual(.recv, h.conn.recv_completion.operation);
    try std.testing.expectEqual(.none, h.conn.send_completion.operation);
}

test "stream: a refusal is the headers and a retry, held until ended, without the last chunk" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    const cookie = "Set-Cookie: __Host-tiger_id=abc; Path=/; HttpOnly\r\n";
    try refuse_sent(h, 5_250, cookie);
    // Held: ticks pass, and it is neither ended nor sent anything more.
    const sent_len = h.received().len;
    for (0..100) |_| h.tick();
    try std.testing.expectEqual(.refusing, h.conn.state);
    try std.testing.expect(!h.io.clients[client].server_closed);
    try std.testing.expectEqual(sent_len, h.received().len);
    try std.testing.expectEqual(@as(u32, 1), h.sent);

    h.conn.refusal_end();
    try h.tick_until_free();
    const received = h.received();
    const headers = sse.stream_status_and_headers ++ cookie ++ "\r\n";
    try std.testing.expect(std.mem.startsWith(u8, received, headers));
    try expect_one_chunk(received[headers.len..], "retry: 5250\n\n");
}

test "stream: a refusal held is ended at once by a client that leaves or sends a byte" {
    var prng = PRNG.from_seed_testing();
    const h = try Harness.create(prng.int(u64));
    defer h.destroy();

    for (0..2) |round| {
        try refuse_sent(h, 5_000, null);
        const mark = marks.check("refusal: ended by the client");
        switch (round) {
            0 => h.io.disconnect_client(client),
            1 => h.io.inject_bytes(client, "G"),
            else => unreachable,
        }
        try h.tick_until_free();
        try mark.expect_hit();
        try expect_one_chunk(h.received()[stream_headers.len..], "retry: 5000\n\n");
    }
}

test "stream: a refusal whose client sent bytes after its request ends before anything is sent" {
    // Seeds in turn until one reads the request and the byte after it
    // together: a ready connection reads nothing more.
    var prng = PRNG.from_seed_testing();
    for (0..100) |_| {
        const h = try Harness.create(prng.int(u64));
        defer h.destroy();

        h.io.connect_client(client, listen_fd);
        h.fd = h.io.try_accept(listen_fd).?;
        h.conn.on_accept(h.fd);
        h.io.inject_bytes(client, "GET /live HTTP/1.1\r\nDatastar-Request: true\r\n\r\nG");
        for (0..ticks_max) |_| {
            h.tick();
            if (h.conn.state == .ready) break;
        } else return error.TestUnexpectedResult;
        if (h.conn.recv_pos == h.conn.request_consumed) continue;
        h.conn.is_datastar_request = true;
        h.conn.identity = .{ .visitor = 7, .user = 0, .is_new_visitor = false };
        h.closed = 0;

        const mark = marks.check("refusal: bytes after its request");
        h.conn.stream_refuse(5_000, null);
        try mark.expect_hit();
        try h.tick_until_free();
        try std.testing.expectEqual(@as(u32, 0), h.sent);
        try std.testing.expectEqual(@as(usize, 0), h.received().len);
        return;
    }
    return error.TestUnexpectedResult;
}

test "stream: a connection is used again after a stream, and no completion of it comes back" {
    var prng = PRNG.from_seed_testing();
    const h = try Harness.create(prng.int(u64));
    defer h.destroy();

    for (0..3) |round| {
        try h.open("<p>a</p>");
        h.io.stall_client(client, true);
        switch (round) {
            0 => h.io.disconnect_client(client),
            1 => h.conn.stream_end(),
            2 => h.io.inject_bytes(client, "G"),
            else => unreachable,
        }
        try h.tick_until_free();
        // Ticks after: nothing comes back to the free connection (its
        // callbacks would fail), and a request after is its own.
        for (0..5) |_| h.tick();
        try h.expect_accounted();
    }
    // An ordinary request on the connection after the streams.
    h.io.connect_client(client, listen_fd);
    h.fd = h.io.try_accept(listen_fd).?;
    h.conn.on_accept(h.fd);
    h.io.inject_get(client, "/");
    const ready_before = h.ready;
    for (0..ticks_max) |_| {
        h.tick();
        if (h.ready > ready_before) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(!h.conn.is_datastar_request);
}

/// What a random stream does next.
const Action = enum { event, heartbeat, stall, unstall, tick, client_close, client_byte, end };

test "stream: random events, stalls and ends keep every completion accounted for" {
    // Streams opened, sent pages and heartbeats with random sends,
    // stalls and ends from either side, one after another on one
    // connection: after each, the accounting holds, and what the client
    // got is the bytes it was sent, in order, a prefix of them when the
    // stream ended in the middle of a send, and every one told sent is
    // whole.
    var prng = PRNG.from_seed_testing();
    const h = try Harness.create(prng.int(u64));
    defer h.destroy();

    const expected = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(expected);

    for (0..40) |_| {
        h.io.send_now_fault_probability = PRNG.ratio(prng.int_inclusive(u64, 4), 4);
        try random_stream(h, &prng, expected);
    }
}

fn random_stream(h: *Harness, prng: *PRNG, expected: []u8) !void {
    var page_buf: [8192]u8 = undefined;
    var page = page_lines(&page_buf, 0, prng.range_inclusive(u32, 1, 50));
    try h.open(page);
    var expected_len = append_stream_bytes(expected, 0, stream_headers);
    expected_len = append_event(expected, expected_len, page);
    // The bytes of the sends told ended: all of them.
    var sent_len: usize = 0;
    var sends: u32 = 1;
    for (0..200) |step| {
        if (h.sent == sends) sent_len = expected_len;
        if (h.conn.state != .streaming) break;
        switch (prng.enum_uniform(Action)) {
            .event, .heartbeat => |action| {
                if (h.conn.stream_sending()) continue;
                if (expected_len > 160 * 1024) continue; // Room in the client.
                if (action == .event) {
                    page = page_lines(&page_buf, @intCast(step), prng.range_inclusive(u32, 1, 200));
                    expected_len = append_event(expected, expected_len, page);
                    h.conn.stream_event(page);
                } else {
                    expected_len = append_stream_bytes(expected, expected_len, "3\r\n:\n\n\r\n");
                    h.conn.stream_heartbeat();
                }
                sends += 1;
            },
            .tick => h.tick(),
            .end => if (prng.chance(PRNG.ratio(1, 10))) h.conn.stream_end(),
            .stall, .unstall, .client_close, .client_byte => |action| {
                // A client that went away does nothing more.
                if (!h.io.clients[client].connected) continue;
                switch (action) {
                    .stall => h.io.stall_client(client, true),
                    .unstall => h.io.stall_client(client, false),
                    .client_close => if (prng.chance(PRNG.ratio(1, 10))) {
                        h.io.disconnect_client(client);
                    },
                    .client_byte => if (prng.chance(PRNG.ratio(1, 10))) {
                        h.io.inject_bytes(client, "G");
                    },
                    else => unreachable,
                }
            },
        }
    }
    if (h.conn.state == .streaming) h.conn.stream_end();
    try h.tick_until_free();
    if (h.sent == sends) sent_len = expected_len;
    const received = h.received();
    try std.testing.expect(received.len >= sent_len);
    try std.testing.expectEqualSlices(u8, expected[0..received.len], received);
}

fn append_stream_bytes(expected: []u8, len: usize, bytes: []const u8) usize {
    @import("stdx").copy_disjoint(.exact, u8, expected[len..][0..bytes.len], bytes);
    return len + bytes.len;
}

/// The chunk of `page`'s event, framed by hand: the size in hex, CR LF,
/// the event, CR LF.
fn append_event(expected: []u8, len: usize, page: []const u8) usize {
    var event_buf: [64 * 1024]u8 = undefined;
    const event = event_buf[0..sse.encode_patch_event(&event_buf, page)];
    var head_buf: [16]u8 = undefined;
    const head = std.fmt.bufPrint(&head_buf, "{x}\r\n", .{event.len}) catch unreachable;
    var position = append_stream_bytes(expected, len, head);
    position = append_stream_bytes(expected, position, event);
    return append_stream_bytes(expected, position, "\r\n");
}
