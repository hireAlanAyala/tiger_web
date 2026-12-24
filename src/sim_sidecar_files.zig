//! Sidecar sim tests: the files the server serves from its own binary
//! (`framework/files.zig`, `framework/server_files.zig`,
//! `framework/connection_files.zig`; `docs/plans/client-travel.md`,
//! section 4). The project of the simulation declares eight
//! (`sim_sidecar_project.zig`): the engine's, and seven of a project's
//! own, from no bytes to the most a file may be.
//!
//! - A file is answered whole, byte for byte, with its type, its exact
//!   length and the cache header, and no cookie; with no sidecar
//!   connected and with every slot taken.
//! - However the socket takes it: at once, in parts of any size, into
//!   a client that reads slowly; a file larger than every buffer.
//! - The connection after it: kept, and the next request answered, one
//!   pipelined behind the file included; closed when the request asked.
//! - A client that goes away in the middle: the connection is freed.
//! - HEAD: the headers and no body.
//! - What is not a file: another digest, a query, the plain path, a
//!   POST. Each gets what an unmapped address gets.

const std = @import("std");
const assert = std.debug.assert;
const App = @import("app.zig");
const constants = @import("framework/constants.zig");
const files = @import("framework/files.zig");
const http = @import("framework/http.zig");
const marks = @import("framework/marks.zig");
const project = @import("project");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const stdx = @import("stdx");
const PRNG = stdx.PRNG;
const SimIO = @import("sim_io.zig").SimIO;
const TestHarness = sidecar_harness.TestHarness;
const Server = sidecar_harness.Server;
const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

const client = TestHarness.http_slot;
const unmapped_body = "invalid request\n";

comptime {
    // The cases the sizes are for.
    assert(App.files.len == 8);
    assert(project.file_engine_size > http.send_buf_max);
    assert(project.file_engine_size < http.response_large_max);
    assert(project.file_large_size > http.response_large_max);
    assert(project.file_huge_size == files.file_size_max);
}

fn file_of(comptime name: []const u8) *const files.File {
    @setEvalBranchQuota(100_000);
    for (App.files) |*file| {
        if (std.mem.indexOf(u8, file.path, name) != null) return file;
    }
    unreachable;
}

const file_engine = file_of("/kissly-");
const file_empty = file_of("empty");
const file_small = file_of("small");
const file_large = file_of("large");
const file_huge = file_of("huge");

fn connection_of(h: *TestHarness) ?*Connection {
    const fd = h.io.clients[client].fd;
    for (h.server.connections) |*conn| {
        if (conn.state != .free and conn.fd == fd) return conn;
    }
    return null;
}

/// What the client has been sent and has not read, read: appended to
/// `read`, so that the client's side never fills.
fn drain(h: *TestHarness, read: *std.ArrayList(u8)) !void {
    const sim_client = &h.io.clients[client];
    try read.appendSlice(sim_client.recv_buf[0..sim_client.recv_len]);
    sim_client.recv_len = 0;
}

/// Tick until the client has read `size` bytes in all, reading as they
/// come. The bound is for the largest file sent a byte at a time less
/// than never: 4 MiB in parts that average half a piece.
fn read_until(h: *TestHarness, read: *std.ArrayList(u8), size: usize) !void {
    for (0..4096) |_| {
        if (read.items.len >= size) break;
        h.tick_all();
        try drain(h, read);
    } else return error.TestUnexpectedResult;
    // And nothing after it.
    for (0..4) |_| h.tick_all();
    try drain(h, read);
    try std.testing.expectEqual(size, read.items.len);
}

/// The response a GET of `file` is: its headers, then its bytes.
fn expected(buffer: []u8, file: *const files.File, keep_alive: bool) []const u8 {
    const header_len = files.header_write(buffer, file, keep_alive);
    stdx.copy_disjoint(.exact, u8, buffer[header_len..][0..file.bytes.len], file.bytes);
    return buffer[0 .. header_len + file.bytes.len];
}

/// Equal, said by where they first differ: a file's bytes are not for
/// reading in a test's output.
fn expect_same(want: []const u8, got: []const u8) !void {
    if (std.mem.eql(u8, want, got)) return;
    const at = std.mem.indexOfDiff(u8, want, got).?;
    std.debug.print("differs at byte {d} (wanted {d} bytes, got {d})\n", .{
        at,
        want.len,
        got.len,
    });
    return error.TestExpectedEqual;
}

/// GET `file` on the client's connection and read its whole response.
fn fetch(h: *TestHarness, file: *const files.File) !void {
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, files.header_size_max + file.bytes.len);
    defer allocator.free(buffer);

    var read = std.ArrayList(u8).init(allocator);
    defer read.deinit();

    const want = expected(buffer, file, true);
    h.io.inject_get(client, file.path);
    try read_until(h, &read, want.len);
    try expect_same(want, read.items);
    try std.testing.expectEqual(Connection.State.receiving, connection_of(h).?.state);
}

fn receiving(h: *TestHarness) bool {
    const conn = connection_of(h) orelse return false;
    return conn.state == .receiving;
}

fn closed(h: *TestHarness) bool {
    return h.io.clients[client].server_closed;
}

test "files: every file is answered whole, with its headers and no cookie, no sidecar connected" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // No sidecar: a file needs none.
    h.connect_http();
    // A visitor with no cookie is given none: a file is nobody's.
    h.io.cookie = .none;
    for (App.files) |*file| {
        try fetch(&h, file);
        // One connection for them all: each was kept.
        try std.testing.expectEqual(@as(u32, 1), h.server.connections_used);
    }
    // The headers, once, as they are on the wire.
    h.io.inject_get(client, file_small.path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 200), response.status_code);
    try std.testing.expectEqualStrings(project.file_small_bytes, response.body);
    try std.testing.expect(response.set_cookie == null);
    const sim_client = &h.io.clients[client];
    try std.testing.expect(std.mem.startsWith(
        u8,
        sim_client.recv_buf[0..sim_client.recv_len],
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/css; charset=utf-8\r\n" ++
            "Content-Length: 19\r\n" ++
            "Cache-Control: public, max-age=31536000, immutable\r\n" ++
            "X-Content-Type-Options: nosniff\r\n" ++
            "Content-Security-Policy: sandbox\r\n" ++
            "\r\n",
    ));
}

test "files: whole at every split the socket makes, a file larger than every buffer too" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    var prng = PRNG.from_seed(std.testing.random_seed);
    // Never at once, sometimes, always: the parts the kernel takes are
    // of any size from a byte to a piece, so over the rounds the
    // headers and each piece are cut at every kind of place.
    for ([_]u64{ 4, 2, 0 }) |fault_numerator| {
        h.io.send_now_fault_probability = PRNG.ratio(fault_numerator, 4);
        for (0..12) |_| {
            const file = &App.files[prng.index(App.files)];
            if (file == file_huge) continue;
            try fetch(&h, file);
        }
        try fetch(&h, file_huge);
    }
    try std.testing.expectEqual(@as(u32, 1), h.server.connections_used);
}

test "files: a client that reads slowly is sent the file as it reads" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, files.header_size_max + file_huge.bytes.len);
    defer allocator.free(buffer);

    var read = std.ArrayList(u8).init(allocator);
    defer read.deinit();

    const want = expected(buffer, file_huge, true);
    h.io.inject_get(client, file_huge.path);
    // It reads nothing: its side fills, and the server waits with a
    // send in the kernel's hands and the rest where it was, unsent.
    for (0..64) |_| h.tick_all();
    const sim_client = &h.io.clients[client];
    try std.testing.expectEqual(sim_client.recv_buf.len, sim_client.recv_len);
    const conn = connection_of(&h).?;
    try std.testing.expectEqual(Connection.State.sending_file, conn.state);
    try std.testing.expect(conn.file_pos < file_huge.bytes.len);
    const sent_while_full = conn.file_pos;
    for (0..64) |_| h.tick_all();
    try std.testing.expectEqual(sent_while_full, conn.file_pos);
    // Then it stalls outright, and reads again.
    try drain(&h, &read);
    h.io.stall_client(client, true);
    for (0..8) |_| h.tick_all();
    h.io.stall_client(client, false);
    try read_until(&h, &read, want.len);
    try expect_same(want, read.items);
}

test "files: a turn of the loop sends a file's pieces, never the file" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, files.header_size_max + file_huge.bytes.len);
    defer allocator.free(buffer);

    var read = std.ArrayList(u8).init(allocator);
    defer read.deinit();

    // The client takes everything it is sent at once and has room for
    // more than a turn may send: nothing but the server's own bound
    // (`connection_files.piece_max`) stops a turn.
    const want = expected(buffer, file_huge, true);
    const piece_max = @import("framework/connection_files.zig").piece_max;
    const sim_client = &h.io.clients[client];
    comptime assert(pieces_a_turn_max * piece_max < SimIO.client_recv_size);
    h.io.inject_get(client, file_huge.path);
    var turns: u32 = 0;
    var turn_most: usize = 0;
    while (read.items.len < want.len) : (turns += 1) {
        try std.testing.expect(turns < 4096);
        try std.testing.expectEqual(@as(u32, 0), sim_client.recv_len);
        h.tick_all();
        turn_most = @max(turn_most, sim_client.recv_len);
        try drain(&h, &read);
    }
    try expect_same(want, read.items);
    try std.testing.expect(turn_most <= pieces_a_turn_max * piece_max);
    try std.testing.expect(turns >= want.len / (pieces_a_turn_max * piece_max));
}

/// The most pieces of a file one turn of the simulation's loop sends a
/// client that takes all it is sent: what is sent at once when the
/// request is answered, and what the kernel takes after it.
const pieces_a_turn_max = 2;

test "files: a client that goes away in the middle frees its connection" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    h.io.send_now_fault_probability = PRNG.ratio(1, 1);
    h.io.inject_get(client, file_huge.path);
    const conn = connection_of(&h).?;
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (conn.state == .sending_file and conn.file_pos > 0) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(conn.file_pos < file_huge.bytes.len);

    const mark = marks.check("file: send error");
    h.io.disconnect_client(client);
    for (0..4) |_| h.tick_all();
    try mark.expect_hit();
    try std.testing.expectEqual(Connection.State.free, conn.state);
    try std.testing.expectEqual(@as(usize, 0), conn.file_body.len);
    try std.testing.expectEqual(@as(u32, 0), conn.file_pos);
    try std.testing.expectEqual(@as(u32, 0), h.server.connections_used);

    // The next client is served from the start.
    h.io.send_now_fault_probability = PRNG.Ratio.zero();
    h.connect_http();
    try fetch(&h, file_engine);
}

test "files: a send that fails before the body closes the connection" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    const mark = marks.check("file: send error");
    h.io.send_fault_probability = PRNG.ratio(1, 1);
    h.io.inject_get(client, file_large.path);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (h.server.connections_used == 0) break;
    } else return error.TestUnexpectedResult;
    h.io.send_fault_probability = PRNG.Ratio.zero();
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 0), h.server.connections_used);
    try std.testing.expectEqual(@as(u32, 0), h.io.clients[client].recv_len);
}

test "files: requests pipelined behind a file are answered after it, in order" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var prng = PRNG.from_seed(std.testing.random_seed);
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, 3 * files.header_size_max +
        file_large.bytes.len + file_engine.bytes.len);
    defer allocator.free(buffer);

    var read = std.ArrayList(u8).init(allocator);
    defer read.deinit();

    for (0..8) |_| {
        h.io.send_now_fault_probability = PRNG.ratio(prng.int_inclusive(u64, 2), 2);
        // A file, a HEAD of one, a file, then a request for a handler:
        // all four in the client's one write.
        var want_len: usize = 0;
        want_len += expected(buffer[want_len..], file_large, true).len;
        want_len += files.header_write(buffer[want_len..], file_small, true);
        want_len += expected(buffer[want_len..], file_engine, true).len;
        h.io.inject_bytes(client, "GET " ++ file_large.path ++ " HTTP/1.1\r\n\r\n" ++
            "HEAD " ++ file_small.path ++ " HTTP/1.1\r\n\r\n" ++
            "GET " ++ file_engine.path ++ " HTTP/1.1\r\n\r\n");
        h.inject_post();

        read.clearRetainingCapacity();
        for (0..4096) |_| {
            h.tick_all();
            try drain(&h, &read);
            if (read.items.len > want_len and receiving(&h)) break;
        } else return error.TestUnexpectedResult;
        try expect_same(buffer[0..want_len], read.items[0..want_len]);
        // The request behind the files reached its handler: what
        // follows them is its page.
        const tail = read.items[want_len..];
        const sim_client = &h.io.clients[client];
        assert(sim_client.recv_len == 0);
        stdx.copy_disjoint(.exact, u8, sim_client.recv_buf[0..tail.len], tail);
        sim_client.recv_len = @intCast(tail.len);
        const response = h.io.read_response(client) orelse return error.TestUnexpectedResult;
        try response.expect_ok();
        h.prepare_next_request();
    }
}

test "files: a receive buffer full of file requests is answered whole, none of them waiting" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Read in one piece: every request is whole in the receive buffer
    // when the first is answered, and each file is sent within the call
    // that answers it, so the server takes them one after another in
    // one loop (`Server.request_take`), not one a callback.
    h.io.recv_whole = true;
    const request = "GET " ++ file_empty.path ++ " HTTP/1.1\r\n\r\n";
    const requests_count = comptime http.recv_buf_size(App.request_body_max) / request.len;
    comptime assert(requests_count > 64);
    comptime assert(requests_count <= http.requests_per_buffer_max(App.request_body_max));
    for (0..requests_count) |_| h.io.inject_bytes(client, request);
    // A request for a handler ends the buffer's chain: it is admitted
    // after the last file, and answered.
    h.inject_post();

    var header_buffer: [files.header_size_max]u8 = undefined;
    const want = expected(&header_buffer, file_empty, true);
    var read = std.ArrayList(u8).init(std.testing.allocator);
    defer read.deinit();

    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try drain(&h, &read);
        // A file's request is never queued, and never anyone's.
        if (connection_of(&h)) |conn| {
            if (conn.state == .sending_file) try std.testing.expect(conn.identity == null);
        }
        if (read.items.len > requests_count * want.len and receiving(&h)) break;
    } else return error.TestUnexpectedResult;
    for (0..requests_count) |index| {
        try expect_same(want, read.items[index * want.len ..][0..want.len]);
    }
    const tail = read.items[requests_count * want.len ..];
    try std.testing.expect(std.mem.startsWith(u8, tail, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, tail, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(h.server.suspended_head == null);
}

test "files: a request pipelined behind a handler's page is answered after it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Read in one piece, so that the second request is whole in the
    // receive buffer when the page's send ends, inside its dispatch
    // (`Server.responded`: it is taken there, a file's answered at once
    // and any other admitted, to wait for the dispatch's end).
    h.io.recv_whole = true;
    var read = std.ArrayList(u8).init(std.testing.allocator);
    defer read.deinit();

    var buffer: [files.header_size_max + project.file_small_bytes.len]u8 = undefined;
    const want = expected(&buffer, file_small, true);
    const seconds = [_][]const u8{
        "GET " ++ file_small.path,
        "GET /login",
        "HEAD " ++ file_small.path,
    };
    for (seconds) |second| {
        read.clearRetainingCapacity();
        h.io.inject_bytes(client, "GET /login HTTP/1.1\r\n\r\n");
        h.io.inject_bytes(client, second);
        h.io.inject_bytes(client, " HTTP/1.1\r\n\r\n");
        h.io.inject_bytes(client, "GET " ++ file_small.path ++ " HTTP/1.1\r\n\r\n");
        for (0..TestHarness.max_wait_ticks) |_| {
            h.tick_all();
            try drain(&h, &read);
            if (std.mem.endsWith(u8, read.items, want) and receiving(&h) and
                std.mem.count(u8, read.items, "HTTP/1.1 200 OK\r\n") == 3) break;
        } else return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.startsWith(u8, read.items, "HTTP/1.1 200 OK\r\n"));
        try std.testing.expectEqual(@as(u32, 1), h.server.connections_used);
    }
}

test "files: HEAD is a file's headers and no body, and the connection is kept" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    var buffer: [files.header_size_max]u8 = undefined;
    var read = std.ArrayList(u8).init(std.testing.allocator);
    defer read.deinit();

    for ([_]*const files.File{ file_huge, file_empty, file_engine }) |file| {
        read.clearRetainingCapacity();
        const want = buffer[0..files.header_write(&buffer, file, true)];
        h.io.inject_bytes(client, "HEAD ");
        h.io.inject_bytes(client, file.path);
        h.io.inject_bytes(client, " HTTP/1.1\r\nHost: x\r\n\r\n");
        try read_until(&h, &read, want.len);
        try expect_same(want, read.items);
        try std.testing.expect(receiving(&h));
    }
    try fetch(&h, file_small);
}

test "files: HEAD of anything else is the unmapped answer's headers, and closes" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    for ([_][]const u8{ "/", "/products", "/assets/app.css", "/kissly-00.js" }) |path| {
        h.connect_http();
        const mark = marks.check("unmapped request: HEAD");
        h.io.inject_bytes(client, "HEAD ");
        h.io.inject_bytes(client, path);
        h.io.inject_bytes(client, " HTTP/1.1\r\n\r\n");
        h.run_until(closed);
        try mark.expect_hit();
        const sim_client = &h.io.clients[client];
        try std.testing.expectEqualStrings(
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n",
            sim_client.recv_buf[0..sim_client.recv_len],
        );
        // No handler ran for it.
        try std.testing.expect(!h.handler_pending());
    }
}

test "files: an address that is no file's gets what an unmapped address gets" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const engine_other = comptime other: {
        var path = file_engine.path[0..file_engine.path.len].*;
        path[files.engine_prefix.len] = if (path[files.engine_prefix.len] == '0') '1' else '0';
        break :other path;
    };
    const paths = [_][]const u8{
        // Another build's engine, and an address cut short or long.
        &engine_other,
        file_engine.path[0 .. file_engine.path.len - 1],
        file_engine.path ++ "s",
        // A query is part of the address: the digest is the version.
        file_small.path ++ "?v=2",
        // The plain path, which the build rewrites and nothing serves.
        "/assets/small.css",
        "/assets/",
        "/assets/../small.css",
        "/kissly-.js",
    };
    for (paths) |path| {
        h.connect_http();
        const mark = marks.check("unmapped request");
        h.io.inject_get(client, path);
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try std.testing.expectEqualStrings(unmapped_body, response.body);
        h.run_until(closed);
    }
    // A POST to a file's address is no file's request.
    h.connect_http();
    const mark = marks.check("unmapped request");
    h.io.inject_post(client, file_small.path, "{}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqualStrings(unmapped_body, response.body);
}

test "files: a plain path under /assets/ is said in development, and only there" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    {
        h.connect_http();
        const mark = marks.check("is not served");
        h.io.inject_get(client, "/assets/small.css");
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_not_hit();
        try std.testing.expectEqualStrings(unmapped_body, response.body);
        h.run_until(closed);
    }
    h.failures_on_page("tiger_web.db");
    {
        h.connect_http();
        const mark = marks.check("is not served: a project's file");
        h.io.inject_get(client, "/assets/small.css");
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try std.testing.expectEqualStrings(unmapped_body, response.body);
        h.run_until(closed);
    }
    {
        // A file's own address says nothing.
        h.connect_http();
        const mark = marks.check("is not served");
        try fetch(&h, file_small);
        try mark.expect_not_hit();
    }
}

test "files: a request that does not keep its connection is sent the file, then closed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, files.header_size_max + file_large.bytes.len);
    defer allocator.free(buffer);

    var read = std.ArrayList(u8).init(allocator);
    defer read.deinit();

    const requests = [_][]const u8{
        "GET " ++ file_large.path ++ " HTTP/1.0\r\n\r\n",
        "GET " ++ file_large.path ++ " HTTP/1.1\r\nConnection: close\r\n\r\n",
    };
    for (requests) |request| {
        h.connect_http();
        h.io.send_now_fault_probability = PRNG.ratio(1, 2);
        read.clearRetainingCapacity();
        const want = expected(buffer, file_large, false);
        try std.testing.expect(std.mem.indexOf(u8, want, "Connection: close\r\n") != null);
        h.io.inject_bytes(client, request);
        try read_until(&h, &read, want.len);
        try expect_same(want, read.items);
        h.run_until(closed);
        try std.testing.expectEqual(@as(u32, 0), h.server.connections_used);
    }
}

test "files: a file is sent while requests wait for the sidecar, and takes no slot" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    // More requests than slots, which the sidecar does not answer: the
    // slots that can be taken are, and the rest wait for one.
    const waiting = constants.pipeline_slots_max + 1;
    for (0..waiting) |index| {
        const other = SimIO.client_small_first + index;
        h.io.connect_client(other, TestHarness.http_listen_fd);
        var body_buf: [128]u8 = undefined;
        h.io.inject_post(other, "/products", h.post_body(&body_buf));
    }
    // Well inside the time a CALL is given to answer.
    comptime assert(100 * constants.tick_ms < constants.sidecar_response_timeout_ms / 2);
    for (0..100) |_| h.tick_server();
    const busy = slots_busy(&h);
    try std.testing.expect(busy > 0);
    try std.testing.expectEqual(@as(u32, waiting), h.server.connections_used);

    h.io.connect_client(client, TestHarness.http_listen_fd);
    const allocator = std.testing.allocator;
    const buffer = try allocator.alloc(u8, files.header_size_max + file_large.bytes.len);
    defer allocator.free(buffer);

    var read = std.ArrayList(u8).init(allocator);
    defer read.deinit();

    const want = expected(buffer, file_large, true);
    h.io.inject_get(client, file_large.path);
    for (0..100) |_| {
        h.tick_server();
        try drain(&h, &read);
        try std.testing.expectEqual(busy, slots_busy(&h));
        if (read.items.len >= want.len) break;
    } else return error.TestUnexpectedResult;
    try expect_same(want, read.items);
}

fn slots_busy(h: *TestHarness) u32 {
    var busy: u32 = 0;
    for (h.server.pipeline_slots) |*slot| busy += @intFromBool(slot.stage != .idle);
    return busy;
}
