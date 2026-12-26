//! The connection's refusal of a request over a limit
//! (`connection_refusal.zig`), driven with `SimIO` and no server, as
//! `sim_connection_streams.zig` drives a stream: what the client reads,
//! whatever it still sends and however, and that the connection always
//! ends, within its bounds.
//!
//! What every test holds the refusal to (`Harness.expect_over`): the
//! client read the whole answer and nothing else, no request was handed
//! to the server, the connection is free and was told closed once, and
//! the kernel holds none of its completions.
//!
//! `SimIO` knows what the kernel does with a socket closed while its
//! client's bytes are unread (`SimClient.reset`): a real client may lose
//! its answer. A client that ends within the bounds is never reset.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const App = @import("app.zig");
const SimIO = @import("sim_io.zig").SimIO;
const ConnectionType = @import("framework/connection.zig").ConnectionType;
const connection_refusal = @import("framework/connection_refusal.zig");
const constants = @import("framework/constants.zig");
const failure_page = @import("framework/failure_page.zig");
const http = @import("framework/http.zig");
const ResponsePool = @import("framework/response_pool.zig").ResponsePool;
const marks = @import("framework/marks.zig");

/// The browser engine's build the server under test is of.
const build: u128 = 0xb11d;
const body_max = App.request_body_max;
const Connection = ConnectionType(SimIO, body_max, build);
const Page = failure_page.TooLargeType(body_max, build);
const client = 0;
const listen_fd: SimIO.fd_t = 1;

const engine_header = "Kissly-Request: 00000000000000000000000000c0ffee 1\r\n";
/// What a request behind another would be, were anything of what is
/// dropped read as one.
const smuggled = "GET /smuggled HTTP/1.1\r\n\r\n";

const Harness = struct {
    io: SimIO,
    pool: ResponsePool,
    refusals: connection_refusal.Refusals,
    conns: [1]Connection,
    prng: PRNG,
    fd: SimIO.fd_t,
    ready: u32,
    closed: u32,
    ticks: u32,

    fn create(seed: u64) !*Harness {
        const h = try std.testing.allocator.create(Harness);
        errdefer std.testing.allocator.destroy(h);
        h.io.init_in_place(seed);
        h.pool = try ResponsePool.init(std.testing.allocator);
        h.refusals = .{};
        h.conns[0] = Connection.init(
            &h.io,
            @ptrCast(h),
            on_ready,
            on_close,
            on_stream_sent,
            &h.pool,
            &h.refusals,
        );
        h.prng = PRNG.from_seed(seed);
        return h;
    }

    fn destroy(h: *Harness) void {
        h.pool.deinit(std.testing.allocator);
        std.testing.allocator.destroy(h);
    }

    fn conn_of(h: *Harness) *Connection {
        return &h.conns[0];
    }

    fn on_ready(context: *anyopaque, conn: *Connection) void {
        const h: *Harness = @ptrCast(@alignCast(context));
        assert(conn.state == .ready);
        h.ready += 1;
    }

    fn on_close(context: *anyopaque, conn: *Connection) void {
        const h: *Harness = @ptrCast(@alignCast(context));
        assert(conn.state == .free);
        conn.invariants();
        h.closed += 1;
    }

    fn on_stream_sent(_: *anyopaque, _: *Connection) void {
        unreachable;
    }

    fn connect(h: *Harness) void {
        assert(h.conns[0].state == .free);
        h.io.connect_client(client, listen_fd);
        h.fd = h.io.try_accept(listen_fd).?;
        h.ready = 0;
        h.closed = 0;
        h.ticks = 0;
        h.conns[0].on_accept(h.fd);
    }

    /// What arrived and what is due, without time passing.
    fn run(h: *Harness) void {
        h.io.run_for_ns(1);
        h.conns[0].invariants();
    }

    /// A tick of the server's.
    fn tick(h: *Harness) void {
        h.run();
        _ = h.refusals.tick(&h.conns);
        h.conns[0].invariants();
        h.ticks += 1;
    }

    fn sim_client(h: *Harness) *SimIO.SimClient {
        return &h.io.clients[client];
    }

    fn unread(h: *Harness) u32 {
        return h.sim_client().send_len - h.sim_client().send_pos;
    }

    /// All the client sent is received, without time passing.
    fn receive_all(h: *Harness) !void {
        for (0..http.max_header_size * 16) |_| {
            if (h.unread() == 0) return;
            h.run();
        }
        return error.TestUnexpectedResult;
    }

    fn tick_until_sent(h: *Harness) !void {
        for (0..2 * constants.refusal_quiet_max_ticks) |_| {
            if (SimIO.sent_end(h.sim_client())) return;
            h.tick();
        }
        return error.TestUnexpectedResult;
    }

    fn tick_until_free(h: *Harness) !void {
        for (0..2 * constants.refusal_time_max_ticks) |_| {
            if (h.conns[0].state == .free) return;
            h.tick();
        }
        return error.TestUnexpectedResult;
    }

    fn received(h: *Harness) []const u8 {
        return h.sim_client().recv_buf[0..h.sim_client().recv_len];
    }

    fn expect_free(h: *Harness) !void {
        try std.testing.expectEqual(.free, h.conns[0].state);
        try std.testing.expectEqual(@as(u32, 1), h.closed);
        try std.testing.expectEqual(@as(u32, 0), h.refusals.open);
        try std.testing.expectEqual(@as(u32, 0), h.io.pending_on(h.fd));
        try std.testing.expectEqual(@as(u32, 0), h.io.pending_count);
        h.conns[0].invariants();
    }

    fn expect_over(h: *Harness, limit: http.TooLarge.Limit, who: Who) !void {
        try h.expect_free();
        try expect_answer(h.received(), limit, who);
        try std.testing.expectEqual(@as(u32, 0), h.ready);
    }
};

const Who = @typeInfo(@TypeOf(Page.write)).@"fn".params[2].type.?;

fn expect_answer(bytes: []const u8, limit: http.TooLarge.Limit, who: Who) !void {
    var buffer: [http.send_buf_max]u8 = undefined;
    const len = Page.write(&buffer, limit, who);
    try std.testing.expectEqualStrings(buffer[0..len], bytes);
}

fn seed_testing() u64 {
    var prng = PRNG.from_seed_testing();
    return prng.int(u64);
}

/// A POST's headers that state a body of `body_len` bytes.
fn post_headers(buffer: []u8, body_len: u64, headers: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buffer,
        "POST /products HTTP/1.1\r\n{s}Content-Length: {d}\r\n\r\n",
        .{ headers, body_len },
    ) catch unreachable;
}

test "refusal: a body over the limit, sent at any pace: its client reads the whole page" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    const sizes = [_]u32{ body_max + 1, 3 * body_max, 1 << 20 };
    const piece = smuggled ** 100;
    for (sizes) |size| {
        for ([_]Who{ .navigation, .engine }) |who| {
            // The socket takes the answer at once, or never at once.
            for ([_]u32{ 0, 1 }) |blocked| {
                h.io.send_now_fault_probability = PRNG.ratio(blocked, 1);
                h.connect();
                var buffer: [256]u8 = undefined;
                const headers = if (who == .engine) engine_header else "";
                h.io.inject_bytes(client, post_headers(&buffer, size, headers));
                var left = size;
                while (left > 0) {
                    const part = @min(left, h.prng.range_inclusive(u32, 1, piece.len));
                    h.io.inject_bytes(client, piece[0..part]);
                    left -= part;
                    // The client reads only when it has sent all of it.
                    try h.receive_all();
                    try std.testing.expect(!h.sim_client().server_closed);
                    if (h.prng.chance(PRNG.ratio(1, 50))) h.tick();
                }
                try h.tick_until_sent();
                try expect_answer(h.received(), .body, who);
                // It is not cut off meanwhile: the client ends it.
                try std.testing.expectEqual(.refusing, h.conn_of().state);
                h.io.end_client(client);
                try h.tick_until_free();
                try h.expect_over(.body, who);
                try std.testing.expect(!h.sim_client().reset);
            }
        }
    }
}

test "refusal: a client that ended its side is still sent the whole page" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    // Sends are never taken at once: the end of the client's side is
    // received while the answer is on its way.
    h.io.send_now_fault_probability = PRNG.ratio(1, 1);
    for (0..50) |_| {
        h.connect();
        var buffer: [256]u8 = undefined;
        h.io.inject_bytes(client, post_headers(&buffer, body_max + 1, ""));
        h.io.inject_bytes(client, "b" ** (body_max + 1));
        h.io.end_client(client);
        try h.tick_until_free();
        try h.expect_over(.body, .navigation);
        try std.testing.expect(!h.sim_client().reset);
    }
}

test "refusal: a client that never stops sending is cut at the bytes' bound" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    h.io.recv_whole = true;
    h.connect();
    var buffer: [256]u8 = undefined;
    h.io.inject_bytes(client, post_headers(&buffer, 1 << 31, ""));
    const mark = marks.check("past the most that is dropped");
    // No tick: no time passes for it, however fast the line.
    const piece = [_]u8{'b'} ** http.recv_buf_size(body_max);
    var sent: u64 = 0;
    while (h.conn_of().state != .free) {
        if (h.unread() == 0) {
            h.io.inject_bytes(client, &piece);
            sent += piece.len;
        }
        h.run();
        try std.testing.expect(sent <= constants.refusal_bytes_max + 4 * piece.len);
    }
    try mark.expect_hit();
    try std.testing.expect(sent > constants.refusal_bytes_max);
    try h.expect_over(.body, .navigation);
}

test "refusal: a client that sends a little for ever is cut at the time's bound" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    h.connect();
    var buffer: [256]u8 = undefined;
    h.io.inject_bytes(client, post_headers(&buffer, 1 << 31, ""));
    while (h.conn_of().state == .receiving) h.run();
    h.ticks = 0;
    const mark = marks.check("its time is up");
    while (h.conn_of().state != .free) {
        // Never quiet for as long as ends it.
        if (h.ticks % (constants.refusal_quiet_max_ticks / 2) == 0 and h.unread() == 0 and
            !h.sim_client().server_closed) h.io.inject_bytes(client, "b");
        h.tick();
        try std.testing.expect(h.ticks <= constants.refusal_time_max_ticks + 2);
    }
    try mark.expect_hit();
    try std.testing.expect(h.ticks >= constants.refusal_time_max_ticks);
    try h.expect_over(.body, .navigation);
}

test "refusal: a client that stalls is ended after the quiet's bound, its answer sent" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    h.connect();
    var buffer: [256]u8 = undefined;
    h.io.inject_bytes(client, post_headers(&buffer, 1 << 20, ""));
    try h.tick_until_sent();
    try expect_answer(h.received(), .body, .navigation);
    const mark = marks.check("its client is quiet");
    h.ticks = 0;
    try h.tick_until_free();
    try mark.expect_hit();
    try std.testing.expect(h.ticks >= constants.refusal_quiet_max_ticks - 1);
    try std.testing.expect(h.ticks <= constants.refusal_quiet_max_ticks + 2);
    try h.expect_over(.body, .navigation);

    // One that reads nothing either: the answer never goes, and it is
    // cut all the same.
    h.connect();
    h.io.stall_client(client, true);
    h.io.inject_bytes(client, post_headers(&buffer, 1 << 20, ""));
    try h.tick_until_free();
    try std.testing.expect(h.ticks <= 2 * constants.refusal_quiet_max_ticks);
    try h.expect_free();
    try std.testing.expectEqual(@as(usize, 0), h.received().len);
}

test "refusal: headers that stop short of their end are answered, then ended" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    h.connect();
    h.io.inject_bytes(client, "GET /" ++ "a" ** http.max_header_size);
    try h.receive_all();
    // It may be the engine's: who asked is waited for.
    try std.testing.expectEqual(.refusing, h.conn_of().state);
    try std.testing.expectEqual(@as(usize, 0), h.received().len);
    h.ticks = 0;
    try h.tick_until_sent();
    try std.testing.expect(h.ticks >= constants.refusal_quiet_max_ticks - 1);
    try h.tick_until_free();
    try std.testing.expect(h.ticks <= 2 * constants.refusal_quiet_max_ticks + 3);
    try h.expect_over(.address, .navigation);
}

test "refusal: a client that leaves, at any point, frees the connection" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    for (0..200) |_| {
        h.io.send_now_fault_probability = PRNG.ratio(h.prng.int_inclusive(u64, 2), 2);
        h.connect();
        var buffer: [256]u8 = undefined;
        h.io.inject_bytes(client, post_headers(&buffer, 1 << 20, ""));
        h.io.inject_bytes(client, "b" ** 20_000);
        for (0..h.prng.int_inclusive(u32, 12)) |_| h.tick();
        h.io.disconnect_client(client);
        for (0..5) |_| h.tick();
        try h.expect_free();
        try std.testing.expectEqual(@as(u32, 0), h.ready);
    }
}

test "refusal: who asked is found past the limit, wherever the bytes are cut" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    const Case = struct { request: []const u8, limit: http.TooLarge.Limit, who: Who };
    const long = "a" ** http.max_header_size;
    const cases = [_]Case{
        .{
            .request = "GET /?q=" ++ long ++ " HTTP/1.1\r\nHost: x\r\n" ++
                "kISSLY-rEQUEST: 00000000000000000000000000c0ffee 1\r\nX: y\r\n\r\n",
            .limit = .address,
            .who = .engine,
        },
        .{
            .request = "GET /?q=" ++ long ++ long ++ long ++ " HTTP/1.1\r\nHost: x\r\n" ++
                engine_header ++ "\r\n",
            .limit = .address,
            .who = .engine,
        },
        .{
            .request = "GET / HTTP/1.1\r\n" ++ engine_header ++ "Cookie: " ++ long ++ "\r\n\r\n",
            .limit = .headers,
            .who = .engine,
        },
        .{
            .request = "GET / HTTP/1.1\r\nCookie: " ++ long ++ "\r\n" ++ engine_header ++ "\r\n",
            .limit = .headers,
            .who = .engine,
        },
        // Not a header's name: in the address, in a value, in a longer
        // name, past the headers' end.
        .{
            .request = "GET /?Kissly-Request:" ++ long ++ " HTTP/1.1\r\n" ++
                "Host: Kissly-Request:\r\nX-Kissly-Request: 1\r\n\r\n",
            .limit = .address,
            .who = .navigation,
        },
        .{
            .request = "GET /?q=" ++ long ++ " HTTP/1.1\r\n\r\n" ++ engine_header ++ smuggled,
            .limit = .address,
            .who = .navigation,
        },
        .{
            .request = "GET / HTTP/1.1\r\nCookie: " ++ long ++ "\r\n\r\n",
            .limit = .headers,
            .who = .navigation,
        },
        .{
            .request = "HEAD /?q=" ++ long ++ " HTTP/1.1\r\n\r\n",
            .limit = .address,
            .who = .navigation_head,
        },
    };
    for (cases) |case| {
        for (0..200) |round| {
            // The last bytes in one read, or cut at each place in turn.
            h.io.recv_whole = true;
            h.connect();
            const cut_at = case.request.len - @min(round, case.request.len);
            h.io.inject_bytes(client, case.request[0..cut_at]);
            try h.receive_all();
            if (round > 0) h.io.inject_bytes(client, case.request[cut_at..]);
            try h.tick_until_sent();
            try std.testing.expect(h.ticks < 10);
            h.io.end_client(client);
            try h.tick_until_free();
            try h.expect_over(case.limit, case.who);
            try std.testing.expect(!h.sim_client().reset);
        }
    }
}

test "refusal: a length no u32 holds is too large; two lengths, or one that is none, close" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    const answered = [_][]const u8{
        "4294967295",
        "4294967296",
        "99999999999",
        "9" ** 4000,
        "00000000004294967296",
    };
    for (answered) |length| {
        h.connect();
        h.io.inject_bytes(client, "POST /products HTTP/1.1\r\nContent-Length: ");
        h.io.inject_bytes(client, length);
        h.io.inject_bytes(client, "\r\n\r\n" ++ smuggled);
        try h.tick_until_sent();
        try h.receive_all();
        h.io.end_client(client);
        try h.tick_until_free();
        try h.expect_over(.body, .navigation);
    }

    const over = std.fmt.comptimePrint("{d}", .{body_max + 1});
    const closed = [_][]const u8{
        "Content-Length: 5\r\nContent-Length: " ++ over ++ "\r\n",
        "Content-Length: " ++ over ++ "\r\nContent-Length: 5\r\n",
        "Content-Length: " ++ over ++ ", " ++ over ++ "\r\n",
        "Content-Length: -" ++ over ++ "\r\n",
        "Content-Length: 00000000000005\r\n",
        "Content-Length: " ++ over ++ "\r\nTransfer-Encoding: chunked\r\n",
        "Transfer-Encoding: chunked\r\nContent-Length: " ++ over ++ "\r\n",
    };
    for (closed) |lines| {
        h.connect();
        const mark = marks.check("invalid HTTP");
        h.io.inject_bytes(client, "POST /products HTTP/1.1\r\n");
        h.io.inject_bytes(client, lines);
        h.io.inject_bytes(client, "\r\n" ++ smuggled);
        try h.tick_until_free();
        try mark.expect_hit();
        try h.expect_free();
        try std.testing.expectEqual(@as(usize, 0), h.received().len);
        try std.testing.expectEqual(@as(u32, 0), h.ready);
    }
}

test "refusal: a request over a limit written behind one that is answered" {
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    const first = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    for ([_]u32{ 0, 1 }) |blocked| {
        h.io.recv_whole = true;
        h.io.send_now_fault_probability = PRNG.ratio(blocked, 1);
        h.connect();
        var buffer: [256]u8 = undefined;
        h.io.inject_bytes(client, "GET /first HTTP/1.1\r\n\r\n");
        h.io.inject_bytes(client, post_headers(&buffer, body_max + 1, ""));
        h.io.inject_bytes(client, smuggled ** 4);
        while (h.ready == 0) h.tick();
        const conn = h.conn_of();
        stdx.copy_disjoint(.exact, u8, conn.send_buf[0..first.len], first);
        // Told as a send still under way: its callbacks come later.
        try std.testing.expectEqual(.pending, conn.set_response(0, first.len, .keep));
        try h.tick_until_sent();
        try h.receive_all();
        h.io.end_client(client);
        try h.tick_until_free();
        try h.expect_free();
        // The one request, and no other.
        try std.testing.expectEqual(@as(u32, 1), h.ready);
        try std.testing.expect(std.mem.startsWith(u8, h.received(), first));
        try expect_answer(h.received()[first.len..], .body, .navigation);
    }
}

test "refusal: any client, any request over a limit: the page, or the bounds" {
    // Random clients: each sends some of what it said, at random paces
    // and in random parts, stops, reads or not, ends its side or leaves.
    const h = try Harness.create(seed_testing());
    defer h.destroy();

    var pages: u32 = 0;
    for (0..300) |_| {
        h.io.recv_whole = h.prng.boolean();
        h.io.send_now_fault_probability = PRNG.ratio(h.prng.int_inclusive(u64, 3), 3);
        h.connect();
        const engine = h.prng.boolean();
        const limit = h.prng.enum_uniform(http.TooLarge.Limit);
        switch (limit) {
            .body => {
                var buffer: [256]u8 = undefined;
                const size = h.prng.range_inclusive(u32, body_max + 1, 1 << 30);
                const headers = if (engine) engine_header else "";
                h.io.inject_bytes(client, post_headers(&buffer, size, headers));
            },
            .address, .headers => {
                h.io.inject_bytes(client, "GET /?q=");
                if (limit == .headers) h.io.inject_bytes(client, " HTTP/1.1\r\nCookie: ");
                h.io.inject_bytes(client, "a" ** http.max_header_size);
                if (limit == .address) h.io.inject_bytes(client, " HTTP/1.1");
                h.io.inject_bytes(client, "\r\n");
                if (engine) h.io.inject_bytes(client, engine_header);
                h.io.inject_bytes(client, "\r\n");
            },
        }
        const sends_max = h.prng.int_inclusive(u32, 40);
        const pause_max = h.prng.int_inclusive(u32, 100);
        const leaves = h.prng.chance(PRNG.ratio(1, 4));
        for (0..sends_max) |_| {
            if (h.sim_client().server_closed) break;
            if (h.unread() < 40_000) h.io.inject_bytes(client, smuggled ** 50);
            for (0..h.prng.int_inclusive(u32, pause_max)) |_| h.tick();
            try std.testing.expect(h.ticks <= constants.refusal_time_max_ticks + 200);
        }
        if (leaves) {
            h.io.disconnect_client(client);
            try h.tick_until_free();
            try h.expect_free();
        } else {
            if (!h.sim_client().server_closed) h.io.end_client(client);
            try h.tick_until_free();
            try h.expect_over(limit, if (engine) .engine else .navigation);
            pages += 1;
        }
        try std.testing.expectEqual(@as(u32, 0), h.ready);
    }
    try std.testing.expect(pages > 100);
}
