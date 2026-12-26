//! Sidecar simulation tests: streams of live updates
//! (`docs/internal/decision-live-updates.md`), the server's side of them: the
//! engine's stream request to a live operation takes a place or is refused, its request is
//! the first render, the stream is kept with heartbeats until it lives
//! its time, its client goes away or its visitor's session changes; and
//! its re-renders when a table its page read is written: one at a time,
//! round robin, apart, after a connection waiting for a slot unless
//! overdue, never during a send, a page the same as the last not sent,
//! a failure retried after a backoff and never shown.
//!
//! The live operations are the simulation's project's
//! (`sim_sidecar_project.zig`): `live_operation`, one trip, and
//! `live_operation_two_trips`. Every request carries a cookie signed for
//! visitor 1 and user 1 unless a test says otherwise (`SimIO.cookie`).
//! The streams' clients are the simulation's small clients
//! (`SimIO.client_small_first`). The server's invariants, the streams'
//! and the connections' with them, are checked after every tick.

const std = @import("std");
const failure_record = @import("framework/failure_record.zig");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const auth = @import("framework/auth.zig");
const constants = @import("framework/constants.zig");
const http = @import("framework/http.zig");
const http_response = @import("framework/http_response.zig");
const sse = @import("framework/sse.zig");
const marks = @import("framework/marks.zig");
const stdx = @import("stdx");
const storage = @import("framework/storage.zig");
const Trace = @import("trace.zig");
const SimIO = @import("sim_io.zig").SimIO;
const test_key = @import("sim_io.zig").test_key;
const cookie_issued_ms = @import("sim_io.zig").cookie_issued_ms;
const project = @import("project");
const TestHarness = sidecar_harness.TestHarness;
const Server = sidecar_harness.Server;
const Answer = sidecar_harness.Answer;

const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

pub const order_path = "/orders/aabbccdd11223344aabbccdd11220001";
const collection_path = "/collections/aabbccdd11223344aabbccdd11220002";
const sim_page = "<div>sim</div>";
pub const client_first = SimIO.client_small_first;
const ticks_max = TestHarness.max_wait_ticks;

comptime {
    assert(App.is_live(project.live_operation));
    assert(App.is_live(project.live_operation_two_trips));
    assert(!App.is_live(.list_products));
    assert(!App.is_live(.list_collections));
    assert(SimIO.max_clients - client_first > constants.live_streams_max);
}

fn cookie_of(visitor: u128) SimIO.RequestCookie {
    return .{ .signed = .{ .visitor = visitor, .user = 1, .issued_ms = cookie_issued_ms } };
}

/// The server's connection for `client`, while it has one.
fn connection_of(h: *TestHarness, client: usize) ?*Connection {
    const fd = h.io.clients[client].fd;
    for (h.server.connections) |*conn| {
        if (conn.state != .free and conn.fd == fd) return conn;
    }
    return null;
}

fn received(h: *TestHarness, client: usize) []const u8 {
    const sim_client = &h.io.clients[client];
    return sim_client.recv_buf[0..sim_client.recv_len];
}

fn client_connect(h: *TestHarness, client: usize) !void {
    h.io.connect_client(client, TestHarness.http_listen_fd);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.io.clients[client].accepted) return;
    }
    return error.TestUnexpectedResult;
}

/// The stream on `client`'s connection, and its first event sent.
fn stream_settled(h: *TestHarness, client: usize) bool {
    const conn = connection_of(h, client) orelse return false;
    if (conn.state != .streaming) return false;
    return !conn.stream_sending();
}

/// `client` asks for a stream of `path`, as a page of its own: its
/// streams share no place with another client's (`live.zig`, `Key`).
fn stream_request(h: *TestHarness, client: usize, path: []const u8) void {
    h.io.inject_get_stream(client, path, App.engine_build);
}

/// Connect `client` and ask for a stream of `path`: it is open and its
/// first event sent.
pub fn stream_open(h: *TestHarness, client: usize, path: []const u8) !void {
    try client_connect(h, client);
    stream_request(h, client, path);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(h, client)) return;
    }
    return error.TestUnexpectedResult;
}

/// Tick until `client`'s connection is closed by the server.
fn wait_closed(h: *TestHarness, client: usize, comptime with_sidecar: bool) !void {
    for (0..ticks_max) |_| {
        if (with_sidecar) h.tick_all() else h.tick_server();
        if (h.io.clients[client].server_closed and connection_of(h, client) == null) return;
    }
    return error.TestUnexpectedResult;
}

/// What a stream's client was sent after the headers, the chunks joined,
/// and whether the terminating chunk ended them; null when it is not
/// whole chunks.
fn stream_chunks(bytes: []const u8, buf: []u8) ?sse.StreamChunks {
    if (!std.mem.startsWith(u8, bytes, sse.stream_status_and_headers)) return null;
    const header_end = (std.mem.indexOf(u8, bytes, "\r\n\r\n") orelse return null) + 4;
    return sse.read_stream_chunks(bytes[header_end..], buf);
}

/// What `client`'s stream was sent. A stream still open has no
/// terminating chunk; one the server ended, and its client saw the end
/// of, has it.
fn stream_data(h: *TestHarness, client: usize, buf: []u8) ![]const u8 {
    const chunks = stream_chunks(received(h, client), buf) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(h.io.clients[client].server_closed, chunks.ended);
    return chunks.data;
}

/// `client` was sent a stream's headers and one event, the simulated
/// sidecar's page, then `heartbeats` heartbeats.
fn expect_stream(h: *TestHarness, client: usize, heartbeats: u32) !void {
    var buf: [16 * 1024]u8 = undefined;
    const data = try stream_data(h, client, &buf);
    var event_buf: [256]u8 = undefined;
    const event = sidecar_harness.page_event(&event_buf, sim_page);
    try std.testing.expect(std.mem.startsWith(u8, data, event));
    const rest = data[event.len..];
    try std.testing.expectEqual(heartbeats * ":\n\n".len, rest.len);
    for (0..heartbeats) |beat| {
        try std.testing.expectEqualStrings(":\n\n", rest[beat * 3 ..][0..3]);
    }
}

/// The retry `client`'s refusal told, after its headers, in one chunk,
/// then the terminating chunk.
fn refusal_retry(h: *TestHarness, client: usize) !u32 {
    try std.testing.expect(h.io.clients[client].server_closed);
    var buf: [256]u8 = undefined;
    const data = try stream_data(h, client, &buf);
    try std.testing.expect(std.mem.startsWith(u8, data, "retry: "));
    try std.testing.expect(std.mem.endsWith(u8, data, "\n\n"));
    return std.fmt.parseInt(u32, data["retry: ".len .. data.len - 2], 10);
}

/// The simulated sidecar takes the CALL in flight on `slot` for one it
/// has judged, and does not take it until `call_release`: a process
/// that holds a slot and has not finished it (rule H).
fn call_hold(h: *TestHarness, slot: usize) u64 {
    const shm_slot = &h.server.shm_bus.region.?.slots[slot];
    const assignment = @atomicLoad(u64, &shm_slot.header.assignment, .seq_cst);
    assert(assignment != 0);
    assert(h.sidecar.holders[slot].seen != assignment);
    h.sidecar.holders[slot].seen = assignment;
    return assignment;
}

fn call_release(h: *TestHarness, slot: usize, assignment: u64) void {
    assert(h.sidecar.holders[slot].seen == assignment);
    h.sidecar.holders[slot].seen = 0;
}

/// The slot that runs a stream's first render.
fn stream_slot(h: *TestHarness) usize {
    for (h.server.pipeline_slots, 0..) |*slot, index| {
        if (slot.stream != null) return index;
    }
    unreachable;
}

fn streams_open(h: *const TestHarness) u32 {
    return h.server.live.open_count();
}

fn streams_refused(h: *const TestHarness) u64 {
    const event: Trace.EventMetric = .streams_refused;
    const aggregate = h.tracer.events_metric[event.slot()] orelse return 0;
    return @intCast(aggregate.value);
}

/// The bit of `table` in a statement's sets.
fn table_bit(h: *TestHarness, table: []const u8) storage.TableSet {
    return h.storage.table_names.bit(table);
}

test "streams: a stream request to a live route is answered with its page as the first event" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    const calls = h.sidecar.calls_processed;
    try stream_open(&h, client_first, order_path);
    try std.testing.expectEqual(calls + 1, h.sidecar.calls_processed);
    try expect_stream(&h, client_first, 0);
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
    // The place holds what the render read: the one-trip query's table.
    const entry = &h.server.live.streams.entries[0];
    try std.testing.expect(entry.rendered);
    try std.testing.expectEqual(table_bit(&h, "orders"), entry.reads);
    try std.testing.expectEqual(@as(u128, 1), entry.visitor);
    // A stream sets no cookie for a known visitor.
    try std.testing.expect(std.mem.indexOf(u8, received(&h, client_first), "Set-Cookie") == null);
}

test "streams: a two-trip live route keeps the tables its declared queries read" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    try stream_open(&h, client_first, collection_path);
    try expect_stream(&h, client_first, 0);
    const entry = &h.server.live.streams.entries[0];
    try std.testing.expectEqual(table_bit(&h, "collections"), entry.reads);
}

test "streams: the reads of requests run beside a stream's are not its" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    // Another read, of another table, dispatched in the same tick as
    // the stream's request, on the server's own queries (list_collections
    // is one trip).
    try client_connect(&h, client_first);
    try client_connect(&h, client_first + 1);
    stream_request(&h, client_first, order_path);
    h.io.inject_get(client_first + 1, "/collections");
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(&h, client_first)) break;
    } else return error.TestUnexpectedResult;
    const entry = &h.server.live.streams.entries[0];
    try std.testing.expectEqual(table_bit(&h, "orders"), entry.reads);
}

test "streams: a navigation to a live route is answered once, and opens no stream" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try client_connect(&h, client_first);
    h.io.inject_get(client_first, order_path);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.io.read_response(client_first) != null) break;
    } else return error.TestUnexpectedResult;
    try h.io.read_response(client_first).?.expect_ok();
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
}

test "streams: a live route rerouted to an operation not live is answered once" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    // The server guesses the live operation from the pattern and takes
    // a place; the sidecar's route answers list_products, not live.
    h.sidecar.route_decline = .reroute;
    try client_connect(&h, client_first);
    const mark = marks.check("stream: routed to an action not live");
    stream_request(&h, client_first, order_path);
    try wait_closed(&h, client_first, true);
    try mark.expect_hit();
    const resp = h.io.read_close_response(client_first).?;
    try resp.expect_ok();
    try sidecar_harness.expect_call_page(resp.body, sim_page);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
}

test "streams: a new visitor's cookie is set on its stream's answer" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.io.cookie = .none;
    try stream_open(&h, client_first, order_path);
    try expect_stream(&h, client_first, 0);
    const bytes = received(&h, client_first);
    const marker = "Set-Cookie: " ++ auth.cookie_name ++ "=";
    const start = (std.mem.indexOf(u8, bytes, marker) orelse return error.TestUnexpectedResult) +
        marker.len;
    const end = std.mem.indexOfAnyPos(u8, bytes, start, ";\r") orelse
        return error.TestUnexpectedResult;
    const cookie = auth.verify_cookie(bytes[start..end], test_key) orelse
        return error.TestUnexpectedResult;
    const call = h.sidecar.call_times[h.sidecar.call_times_count - 1];
    try std.testing.expectEqual(call.visitor, cookie.visitor);
    try std.testing.expectEqual(@as(u128, 0), cookie.user);
    try std.testing.expectEqual(cookie.visitor, h.server.live.streams.entries[0].visitor);
}

test "streams: a visitor's fifth is refused with a retry, before any CALL" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    for (0..constants.live_streams_per_visitor_max) |index| {
        try stream_open(&h, client_first + index, order_path);
    }
    const calls = h.sidecar.calls_processed;
    const refused = client_first + constants.live_streams_per_visitor_max;
    try client_connect(&h, refused);
    const mark = marks.check("stream: refused for no place");
    stream_request(&h, refused, order_path);
    try wait_closed(&h, refused, true);
    try mark.expect_hit();
    const retry = try refusal_retry(&h, refused);
    try std.testing.expect(retry >= 4_000);
    try std.testing.expect(retry <= 6_000);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u64, 1), streams_refused(&h));

    // Another visitor still has places.
    h.io.cookie = cookie_of(2);
    try stream_open(&h, refused + 1, order_path);
    try std.testing.expectEqual(@as(u32, 5), streams_open(&h));
}

fn holds_count(h: *const TestHarness) u32 {
    return h.server.live.holds_count;
}

/// Open the visitor's four streams, then ask for a fifth on `client`,
/// which reads nothing: its refusal cannot be sent, and is held.
fn refusal_held(h: *TestHarness, client: usize) !void {
    for (0..constants.live_streams_per_visitor_max) |index| {
        try stream_open(h, client_first + index, order_path);
    }
    try client_connect(h, client);
    h.io.stall_client(client, true);
    stream_request(h, client, order_path);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (holds_count(h) == 1) break;
    } else return error.TestUnexpectedResult;
    const conn = connection_of(h, client).?;
    try std.testing.expectEqual(.ending, conn.state);
    // Not a stream: it holds no place.
    try std.testing.expectEqual(.none, h.server.live.place_of(h.server.connections, conn));
    try std.testing.expectEqual(
        @as(u32, constants.live_streams_per_visitor_max),
        streams_open(h),
    );
}

test "streams: a refusal its client does not read is held for its time, then cut" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    const refused = client_first + constants.live_streams_per_visitor_max;
    try refusal_held(&h, refused);
    const mark = marks.check("stream: its terminating chunk not sent in its hold");
    var ticks: u32 = 0;
    while (connection_of(&h, refused) != null) : (ticks += 1) {
        if (ticks > constants.live_ending_hold_ticks + 2) return error.TestUnexpectedResult;
        h.tick_all();
    }
    try mark.expect_hit();
    try std.testing.expect(ticks + 2 >= constants.live_ending_hold_ticks);
    try std.testing.expectEqual(@as(usize, 0), received(&h, refused).len);
    try std.testing.expectEqual(@as(u32, 0), holds_count(&h));
}

test "streams: a client that leaves during its refusal's hold frees its connection at once" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    const refused = client_first + constants.live_streams_per_visitor_max;
    try refusal_held(&h, refused);
    const mark = marks.check("stream: ended by the client while ending");
    h.io.disconnect_client(refused);
    var ticks: u32 = 0;
    while (connection_of(&h, refused) != null) : (ticks += 1) {
        if (ticks >= constants.live_ending_hold_ticks / 2) return error.TestUnexpectedResult;
        h.tick_all();
    }
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 0), holds_count(&h));
    // The hold it left ends nothing later.
    for (0..constants.live_ending_hold_ticks + 2) |_| h.tick_all();
    try std.testing.expectEqual(
        @as(u32, constants.live_streams_per_visitor_max),
        streams_open(&h),
    );
}

test "streams: refusals held fill every connection; the next connection waits to be accepted" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    for (0..constants.live_streams_per_visitor_max) |index| {
        try stream_open(&h, client_first + index, order_path);
    }
    const refused_first = client_first + constants.live_streams_per_visitor_max;
    const refused_count = constants.connections_max - constants.live_streams_per_visitor_max;
    const waiting = refused_first + refused_count;
    comptime assert(waiting < SimIO.max_clients);
    // Clients that read nothing, but for the last: each refusal waits.
    for (refused_first..waiting + 1) |client| {
        h.io.connect_client(client, TestHarness.http_listen_fd);
        h.io.stall_client(client, client != waiting);
        stream_request(&h, client, order_path);
    }
    for (0..ticks_max) |_| {
        h.tick_all();
        if (holds_count(&h) == refused_count) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(constants.connections_max, h.server.connections_used);
    try std.testing.expect(!h.io.clients[waiting].accepted);
    try std.testing.expectEqual(
        @as(u32, constants.live_streams_per_visitor_max),
        streams_open(&h),
    );
    // Their holds end, and the one waiting is accepted, and refused too.
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.io.clients[waiting].server_closed and holds_count(&h) == 0) break;
    } else return error.TestUnexpectedResult;
    _ = try refusal_retry(&h, waiting);
    try std.testing.expectEqual(@as(u64, refused_count + 1), streams_refused(&h));
}

test "streams: the 65th is refused, and a place freed is taken again" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    for (0..constants.live_streams_max) |index| {
        h.io.cookie = cookie_of(1 + index / constants.live_streams_per_visitor_max);
        try stream_open(&h, client_first + index, order_path);
    }
    try std.testing.expectEqual(@as(u32, constants.live_streams_max), streams_open(&h));

    const calls = h.sidecar.calls_processed;
    const last = client_first + constants.live_streams_max;
    h.io.cookie = cookie_of(0xfff);
    try client_connect(&h, last);
    stream_request(&h, last, order_path);
    try wait_closed(&h, last, true);
    _ = try refusal_retry(&h, last);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);

    // A client goes: its place is taken again.
    h.io.disconnect_client(client_first);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (streams_open(&h) < constants.live_streams_max) break;
    } else return error.TestUnexpectedResult;
    try stream_open(&h, last, order_path);
    try std.testing.expectEqual(@as(u32, constants.live_streams_max), streams_open(&h));
}

test "streams: the refusal's retry grows with the refusals of the last seconds" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    for (0..constants.live_streams_per_visitor_max) |index| {
        try stream_open(&h, client_first + index, order_path);
    }
    const flood_first = client_first + constants.live_streams_per_visitor_max;
    const flood_count: u32 = SimIO.max_clients - flood_first;
    var retry_first: ?u32 = null;
    // About 200 refusals within a second.
    for (0..3) |_| {
        for (flood_first..SimIO.max_clients) |client| {
            h.io.connect_client(client, TestHarness.http_listen_fd);
            stream_request(&h, client, order_path);
        }
        for (0..ticks_max) |_| {
            h.tick_all();
            var closed: u32 = 0;
            for (flood_first..SimIO.max_clients) |client| {
                closed += @intFromBool(h.io.clients[client].server_closed);
            }
            if (closed == flood_count) break;
        } else return error.TestUnexpectedResult;
        for (flood_first..SimIO.max_clients) |client| {
            const retry = try refusal_retry(&h, client);
            // The least of the first round: the client refused first is
            // not the first in index order.
            if (retry_first == null or retry < retry_first.?) retry_first = retry;
        }
    }
    try std.testing.expectEqual(@as(u64, 3 * flood_count), streams_refused(&h));
    try std.testing.expect(retry_first.? <= 6_000);
    // The next: 50 ms for each refusal within the window, spread.
    try client_connect(&h, flood_first);
    stream_request(&h, flood_first, order_path);
    try wait_closed(&h, flood_first, true);
    const refusals: u32 = 3 * flood_count + 1;
    const retry = try refusal_retry(&h, flood_first);
    try std.testing.expect(retry >= refusals * 50 * 4 / 5);
    try std.testing.expect(retry <= refusals * 50 * 6 / 5);
}

fn streams_first_render_failed(h: *const TestHarness) u64 {
    const event: Trace.EventMetric = .streams_first_render_failed;
    const aggregate = h.tracer.events_metric[event.slot()] orelse return 0;
    return @intCast(aggregate.value);
}

/// `client` was told to ask again after its first page was not given:
/// the stream's headers, one chunk with a retry a refusal now would be
/// told (no refusals in these tests: 5 s, spread), and the terminating
/// chunk (`stream_data`). No event, so no failure notice, and not counted as a refusal.
fn expect_first_render_retry(h: *TestHarness, client: usize) !void {
    const retry = try refusal_retry(h, client);
    try std.testing.expect(retry >= 4_000);
    try std.testing.expect(retry <= 6_000);
    try std.testing.expect(std.mem.indexOf(u8, received(h, client), "event:") == null);
    try std.testing.expectEqual(@as(u64, 0), streams_refused(h));
    try std.testing.expectEqual(@as(u64, 1), streams_first_render_failed(h));
}

test "streams: a first render that fails is told to ask again, and frees the place" {
    const Failure = enum {
        handler_threw,
        sidecar_killed,
        sidecar_down,
        time_limit,
        page_too_long,
        session,
    };
    for (std.enums.values(Failure)) |failure| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(8, false);
        h.connect_sidecar();
        var answer = try Answer.init(0);
        defer answer.deinit();

        answer.int(u8, 0);
        answer.page(http_response.stream_page_max + 1);
        switch (failure) {
            .handler_threw => h.sidecar.handle_fails = true,
            .page_too_long => h.sidecar.handle_result_data = answer.data(),
            .session => h.sidecar.session = .sign_out,
            .sidecar_down => {
                h.sidecar.disconnect();
                h.run_server_until(TestHarness.sidecar_disconnected);
            },
            .sidecar_killed, .time_limit => {},
        }
        // A new visitor: its cookie goes on the answer.
        h.io.cookie = .none;
        try client_connect(&h, client_first);
        const mark = marks.check("stream: first page not given, told to ask again");
        stream_request(&h, client_first, order_path);
        switch (failure) {
            .handler_threw, .page_too_long, .session => try wait_closed(&h, client_first, true),
            .sidecar_down => try wait_closed(&h, client_first, false),
            .sidecar_killed => {
                h.run_server_until(TestHarness.handler_pending);
                try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
                h.sidecar.disconnect();
                try wait_closed(&h, client_first, false);
            },
            .time_limit => {
                h.run_server_until(TestHarness.handler_pending);
                for (0..constants.sidecar_response_timeout_ticks + ticks_max) |_| {
                    h.tick_server();
                    if (h.io.clients[client_first].server_closed) break;
                } else return error.TestUnexpectedResult;
                try wait_closed(&h, client_first, false);
            },
        }
        try mark.expect_hit();
        try expect_first_render_retry(&h, client_first);
        // Recorded, though the user sees nothing; with no sidecar the
        // request held no slot, and has no record.
        if (failure == .sidecar_down) {
            try std.testing.expectEqual(@as(u32, 0), h.failures_count());
        } else {
            try std.testing.expectEqual(@as(u32, 1), h.failures_count());
            const record = h.failure_newest().?;
            const request_kind: u8 = @intFromEnum(failure_record.SlotKind.request);
            try std.testing.expectEqual(request_kind, record.slot_kind);
            const cause: failure_record.Cause = switch (failure) {
                .handler_threw => .sidecar_failed,
                .page_too_long => .answer_over_limit,
                .session => .get_writes,
                .sidecar_killed => .sidecar_closed,
                .time_limit => .time_limit,
                .sidecar_down => unreachable,
            };
            try std.testing.expectEqual(@intFromEnum(cause), record.cause);
        }
        try std.testing.expect(std.mem.indexOf(
            u8,
            received(&h, client_first),
            "Set-Cookie: " ++ auth.cookie_name ++ "=",
        ) != null);
        try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
        // A session change is a handler's mistake (`get_writes`), and its
        // sidecar stays; one past its time is given up on; one whose connection
        // closed, before the request or under it, is killed, its close
        // proving nothing of a process that stays.
        const killed: usize = switch (failure) {
            .time_limit, .sidecar_killed, .sidecar_down => 1,
            .handler_threw, .page_too_long, .session => 0,
        };
        try std.testing.expectEqual(killed, h.kills().len);

        // A first render past the time limit paused its operation: the
        // browser's next attempts are refused until the pause is over.
        if (failure == .time_limit) {
            try std.testing.expectEqual(@as(u64, 1), metric(&h, .stream_pauses));
            for (0..constants.live_pause_min_ticks + 1) |_| {
                if (pause_ticks_of(&h, project.live_operation) == 0) break;
                h.tick_server();
            } else return error.TestUnexpectedResult;
        } else {
            try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_pauses));
        }
        // The browser asks again, and is given its stream.
        h.sidecar.handle_fails = false;
        h.sidecar.handle_result_data = null;
        h.sidecar.session = .none;
        switch (failure) {
            .handler_threw, .page_too_long, .session => {},
            .sidecar_killed, .sidecar_down, .time_limit => h.sidecar_replace_closed(),
        }
        h.io.cookie = cookie_of(1);
        try stream_open(&h, client_first + 1, order_path);
        try expect_stream(&h, client_first + 1, 0);
        try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
    }
}

test "streams: a heartbeat after 30 s of quiet" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try stream_open(&h, client_first, order_path);
    const sent = received(&h, client_first).len;
    var ticks: u32 = 0;
    while (received(&h, client_first).len == sent) : (ticks += 1) {
        if (ticks > constants.live_heartbeat_ticks + 2) return error.TestUnexpectedResult;
        h.tick_all();
    }
    try std.testing.expect(ticks >= constants.live_heartbeat_ticks - 1);
    try expect_stream(&h, client_first, 1);
    try std.testing.expect(stream_settled(&h, client_first));
}

test "streams: a stream ends after its lifetime, with the terminating chunk" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try stream_open(&h, client_first, order_path);
    const life_min = constants.live_lifetime_ticks - constants.live_lifetime_ticks / 5;
    const life_max = constants.live_lifetime_ticks + constants.live_lifetime_ticks / 5;
    const mark = marks.check("stream: lived its time");
    var ticks: u32 = 0;
    while (!h.io.clients[client_first].server_closed) : (ticks += 1) {
        if (ticks > life_max + 2) return error.TestUnexpectedResult;
        h.tick_all();
    }
    try mark.expect_hit();
    try std.testing.expect(ticks >= life_min);
    try wait_closed(&h, client_first, true);
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
    // A heartbeat every 30 s, then the terminating chunk.
    var buf: [16 * 1024]u8 = undefined;
    const data = try stream_data(&h, client_first, &buf);
    try std.testing.expect(std.mem.endsWith(u8, data, ":\n\n" ** 15));
}

test "streams: a client that goes away frees its place, idle or mid-render" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try stream_open(&h, client_first, order_path);
    const mark = marks.check("stream: ended by the client");
    h.io.disconnect_client(client_first);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (streams_open(&h) == 0 and connection_of(&h, client_first) == null) break;
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();

    // Mid-render: the request's connection is not read while it is
    // answered, so the stream opens and ends at once.
    try client_connect(&h, client_first + 1);
    stream_request(&h, client_first + 1, order_path);
    h.run_server_until(TestHarness.handler_pending);
    h.io.disconnect_client(client_first + 1);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (streams_open(&h) == 0 and connection_of(&h, client_first + 1) == null) break;
    } else return error.TestUnexpectedResult;
}

test "streams: a sign-out ends that visitor's streams and not another's" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.io.cookie = cookie_of(0xa);
    try stream_open(&h, client_first, order_path);
    h.io.cookie = cookie_of(0xb);
    try stream_open(&h, client_first + 1, order_path);

    // Visitor a's third request waits for its first render when the
    // sign-out commits: it is told to ask again, as a refusal is.
    h.io.cookie = cookie_of(0xa);
    try client_connect(&h, client_first + 2);
    stream_request(&h, client_first + 2, order_path);
    h.run_server_until(TestHarness.handler_pending);
    const held_slot = stream_slot(&h);
    const held = call_hold(&h, held_slot);

    h.connect_http();
    h.sidecar.session = .sign_out;
    const mark = marks.check("stream: ended by a session change");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try mark.expect_hit();
    try wait_closed(&h, client_first, true);
    try std.testing.expectEqual(.ending, h.server.live.streams.entries[2].state);
    h.sidecar.session = .none;
    call_release(&h, held_slot, held);
    try wait_closed(&h, client_first + 2, true);

    try expect_stream(&h, client_first, 0);
    try expect_first_render_retry(&h, client_first + 2);
    try std.testing.expect(stream_settled(&h, client_first + 1));
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
    try std.testing.expectEqual(@as(u128, 0xb), h.server.live.streams.entries[1].visitor);
}

test "streams: a revoke ends every stream of its user, of any visitor, and no other's" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    // Two browsers of user 1, one of user 2.
    h.io.cookie = cookie_of(0xa);
    try stream_open(&h, client_first, order_path);
    h.io.cookie = cookie_of(0xb);
    try stream_open(&h, client_first + 1, order_path);
    h.io.cookie = .{ .signed = .{ .visitor = 0xc, .user = 2, .issued_ms = cookie_issued_ms } };
    try stream_open(&h, client_first + 2, order_path);

    // A third browser, of another user, revokes user 1.
    h.connect_http();
    h.io.cookie = .{ .signed = .{ .visitor = 0xd, .user = 3, .issued_ms = cookie_issued_ms } };
    h.sidecar.session = .{ .revoke = 1 };
    const mark = marks.check("stream: ended by a revoke");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try mark.expect_hit();
    h.sidecar.session = .none;
    try wait_closed(&h, client_first, true);
    try wait_closed(&h, client_first + 1, true);

    try expect_stream(&h, client_first, 0);
    try expect_stream(&h, client_first + 1, 0);
    try std.testing.expect(stream_settled(&h, client_first + 2));
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
}

// =====================================================================
// Re-renders.
// =====================================================================

/// Commit a write of `sql` (a mutation's answer carries it; a stream's
/// re-render, a read, carries none), on the harness's HTTP client.
pub fn table_write(h: *TestHarness, sql: []const u8) void {
    const commits = &h.server.state_machine.storage.commits;
    const counter = commits.counter;
    h.prepare_next_request();
    h.sidecar.writes_mutations_only = true;
    h.sidecar.write_sql = sql;
    h.inject_post();
    for (0..ticks_max) |_| {
        h.tick_all();
        if (commits.counter > counter) break;
    } else @panic("table_write: no commit");
    h.sidecar.write_sql = null;
}

pub fn metric(h: *const TestHarness, event: Trace.EventMetric) u64 {
    const aggregate = h.tracer.events_metric[event.slot()] orelse return 0;
    return @intCast(aggregate.value);
}

/// The slot that runs a re-render, if one does.
fn rerender_slot(h: *TestHarness) ?usize {
    for (h.server.pipeline_slots, 0..) |*slot, index| {
        if (slot.kind == .stream) return index;
    }
    return null;
}

fn rerender_running(h: *TestHarness) bool {
    return rerender_slot(h) != null;
}

/// `client` was sent a stream's headers and these pages, as events, in
/// order, and nothing else.
fn expect_pages(h: *TestHarness, client: usize, pages: []const []const u8) !void {
    var buf: [16 * 1024]u8 = undefined;
    const data = try stream_data(h, client, &buf);
    var expected_buf: [4 * 1024]u8 = undefined;
    var expected_len: usize = 0;
    for (pages) |page| {
        expected_len += sidecar_harness.page_event(expected_buf[expected_len..], page).len;
    }
    try std.testing.expectEqualStrings(expected_buf[0..expected_len], data);
}

/// As `expect_pages`, with the heartbeats sent between them taken out:
/// for a test that runs past a heartbeat's period.
fn expect_pages_beats(h: *TestHarness, client: usize, pages: []const []const u8) !void {
    var buf: [16 * 1024]u8 = undefined;
    const data = try stream_data(h, client, &buf);
    var events_buf: [16 * 1024]u8 = undefined;
    var events_len: usize = 0;
    var rest = data;
    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest, ":\n\n")) {
            rest = rest[3..];
            continue;
        }
        const event_end = std.mem.indexOf(u8, rest, "\n\n") orelse
            return error.TestUnexpectedResult;
        const end = event_end + 2;
        stdx.copy_disjoint(.exact, u8, events_buf[events_len..][0..end], rest[0..end]);
        events_len += end;
        rest = rest[end..];
    }
    var expected_buf: [4 * 1024]u8 = undefined;
    var expected_len: usize = 0;
    for (pages) |page| {
        expected_len += sidecar_harness.page_event(expected_buf[expected_len..], page).len;
    }
    try std.testing.expectEqualStrings(expected_buf[0..expected_len], events_buf[0..events_len]);
}

/// Tick everything until `event` has counted `count`.
pub fn run_until_counted(h: *TestHarness, event: Trace.EventMetric, count: u64) !u32 {
    var ticks: u32 = 0;
    while (metric(h, event) < count) : (ticks += 1) {
        if (ticks > ticks_max) return error.TestUnexpectedResult;
        h.tick_all();
    }
    return ticks;
}

test "streams: a write to a table its page read sends it again, one to another table does not" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    run_server_and_sidecar(&h, constants.live_render_gap_ticks + 1);
    const calls = h.sidecar.calls_processed;
    table_write(&h, "DELETE FROM login_codes");
    run_server_and_sidecar(&h, 2 * constants.live_render_gap_ticks);
    try std.testing.expectEqual(calls + 1, h.sidecar.calls_processed);
    try expect_pages(&h, client_first, &.{sim_page});

    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    _ = try run_until_counted(&h, .stream_rerenders_sent, 1);
    for (0..ticks_max) |_| {
        if (stream_settled(&h, client_first)) break;
        h.tick_all();
    }
    try expect_pages(&h, client_first, &.{ sim_page, "<div>two</div>" });
    try std.testing.expectEqual(calls + 3, h.sidecar.calls_processed);
    // The re-render was the stream's request, with its visitor, at a
    // time of its own.
    const call = h.sidecar.call_times[h.sidecar.call_times_count - 1];
    try std.testing.expectEqual(@as(u128, 1), call.visitor);
    try std.testing.expect(call.now_us > h.sidecar.call_times[0].now_us);
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_failed));
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
}

test "streams: a re-render states no order of dispatch; the first render, its request's" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try client_connect(&h, client_first);
    h.io.inject_get_with_headers(
        client_first,
        order_path,
        "Kissly-Request: 0000000000000000000000000000beef 1\r\nKissly-Stream: 1\r\n" ++
            sidecar_harness.engine_build_header,
    );
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(&h, client_first)) break;
    } else return error.TestUnexpectedResult;
    const first = h.sidecar.call_times[h.sidecar.call_times_count - 1];
    try std.testing.expectEqual(http.Dispatch{ .page = 0xbeef, .order = 1 }, first.dispatch);

    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    _ = try run_until_counted(&h, .stream_rerenders_sent, 1);
    const again = h.sidecar.call_times[h.sidecar.call_times_count - 1];
    try std.testing.expectEqual(@as(u128, 1), again.visitor);
    try std.testing.expectEqual(http.Dispatch.none, again.dispatch);
}

test "streams: a re-render of a page the same as the last sends nothing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    table_write(&h, "DELETE FROM orders");
    _ = try run_until_counted(&h, .stream_rerenders_unchanged, 1);
    run_server_and_sidecar(&h, 4);
    try expect_pages(&h, client_first, &.{sim_page});
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_sent));
    // Not due any more: nothing written since.
    run_server_and_sidecar(&h, 2 * constants.live_render_gap_ticks);
    try std.testing.expectEqual(@as(u64, 1), metric(&h, .stream_rerenders_unchanged));
}

test "streams: a write committed while a re-render runs makes the stream due again" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    table_write(&h, "DELETE FROM orders");
    for (0..ticks_max) |_| {
        if (rerender_running(&h)) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    const slot = rerender_slot(&h).?;
    try std.testing.expectEqual(.handle_pending, h.server.pipeline_slots[slot].stage);
    const held = call_hold(&h, slot);
    // Committed after the re-render's reads, before its page.
    table_write(&h, "DELETE FROM orders");
    h.sidecar.page = "<div>two</div>";
    call_release(&h, slot, held);
    _ = try run_until_counted(&h, .stream_rerenders_sent, 1);
    // The page shows the rows before that write: the stream holds the
    // counter of its reads, so it is due again, and is sent the rows after.
    h.sidecar.page = "<div>three</div>";
    _ = try run_until_counted(&h, .stream_rerenders_sent, 2);
    for (0..ticks_max) |_| {
        if (stream_settled(&h, client_first)) break;
        h.tick_all();
    }
    try expect_pages(&h, client_first, &.{ sim_page, "<div>two</div>", "<div>three</div>" });
}

test "streams: a two-trip live route is rendered again when a table it declared is written" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    try stream_open(&h, client_first, collection_path);
    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    run_server_and_sidecar(&h, 2 * constants.live_render_gap_ticks);
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_sent));
    table_write(&h, "DELETE FROM collections");
    _ = try run_until_counted(&h, .stream_rerenders_sent, 1);
    run_server_and_sidecar(&h, 4);
    try expect_pages(&h, client_first, &.{ sim_page, "<div>two</div>" });
}

test "streams: a re-render that fails sends nothing, and is tried again after a backoff" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    // Within the gap after the first render: the re-render waits for it.
    table_write(&h, "DELETE FROM orders");
    h.sidecar.handle_fails = true;
    const mark = marks.check("stream: re-render failed");
    _ = try run_until_counted(&h, .stream_rerenders_failed, 1);
    try mark.expect_hit();
    // Recorded as a stream's, under the reference its line printed.
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const record = h.failure_newest().?;
    const stream_kind: u8 = @intFromEnum(failure_record.SlotKind.stream);
    try std.testing.expectEqual(stream_kind, record.slot_kind);
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.sidecar_failed), record.cause);
    h.sidecar.handle_fails = false;
    h.sidecar.page = "<div>two</div>";
    const ticks = try run_until_counted(&h, .stream_rerenders_sent, 1);
    try std.testing.expect(ticks + 2 >= constants.live_backoff_min_ticks);
    try std.testing.expect(ticks <= constants.live_backoff_min_ticks + 2);
    run_server_and_sidecar(&h, 4);
    try expect_pages(&h, client_first, &.{ sim_page, "<div>two</div>" });
    try std.testing.expectEqual(@as(u64, 1), metric(&h, .stream_rerenders_failed));
}

/// Two rows under the id the tests' order page reads: a table made again
/// with nothing unique, as a query by something not unique finds them.
fn orders_double(h: *TestHarness) !void {
    h.storage.script_execute("ALTER TABLE orders RENAME TO orders_once;");
    h.storage.script_execute("CREATE TABLE orders AS SELECT * FROM orders_once;");
    const order = "INSERT INTO orders (id, total_cents, items_len, visitor, user_id) VALUES " ++
        "('" ++ order_path["/orders/".len..] ++ "', 1, 1, '" ++ "0" ** 31 ++ "1', NULL);";
    for (0..2) |_| try std.testing.expect(h.storage.execute(order, .{}));
}

fn expect_several_rows_recorded(h: *TestHarness, kind: failure_record.SlotKind) !void {
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const record = h.failure_newest().?;
    const cause: failure_record.Cause = .query_several_rows;
    try std.testing.expectEqual(@intFromEnum(cause), record.cause);
    try std.testing.expectEqual(@intFromEnum(kind), record.slot_kind);
    const named = "[prefetch] .get_order: \"order\", a query for one row, found a second";
    try std.testing.expect(std.mem.startsWith(u8, record.text(), named));
}

test "streams: a first render whose query for one row finds two asks the client to come back" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    try orders_double(&h);
    h.connect_sidecar();
    const calls = h.sidecar.calls_processed;
    try client_connect(&h, client_first);
    h.io.inject_get_stream(client_first, order_path, App.engine_build);
    try wait_closed(&h, client_first, true);
    try expect_first_render_retry(&h, client_first);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    try expect_several_rows_recorded(&h, .request);
}

test "streams: a re-render whose query for one row finds two sends nothing, and is tried again" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    const calls = h.sidecar.calls_processed;
    try orders_double(&h);
    h.sidecar.page = "<div>two</div>";
    _ = try run_until_counted(&h, .stream_rerenders_failed, 1);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    try expect_several_rows_recorded(&h, .stream);
    try expect_pages(&h, client_first, &.{sim_page});
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));

    try std.testing.expect(h.storage.execute("DELETE FROM orders WHERE rowid = 2;", .{}));
    const ticks = try run_until_counted(&h, .stream_rerenders_sent, 1);
    try std.testing.expect(ticks + 2 >= constants.live_backoff_min_ticks);
    run_server_and_sidecar(&h, 4);
    try expect_pages(&h, client_first, &.{ sim_page, "<div>two</div>" });
}

const RerenderFault = enum { sidecar_killed, time_limit, page_too_long, session };

fn rerender_fault(fault: RerenderFault) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    table_write(&h, "DELETE FROM orders");
    const pool_free = h.server.response_pool.free_count();
    var page_long: [http_response.stream_page_max + 1]u8 = @splat('a');
    switch (fault) {
        .sidecar_killed => {
            h.run_server_until(rerender_running);
            h.sidecar.disconnect();
        },
        .time_limit => h.run_server_until(rerender_running),
        .page_too_long => h.sidecar.page = &page_long,
        .session => h.sidecar.session = .sign_out,
    }
    for (0..ticks_max) |_| {
        if (metric(&h, .stream_rerenders_failed) == 1) break;
        if (fault == .sidecar_killed or fault == .time_limit) h.tick_server() else h.tick_all();
    } else return error.TestUnexpectedResult;
    // Nothing sent, no large buffer taken, and the stream is open.
    try expect_pages(&h, client_first, &.{sim_page});
    try std.testing.expectEqual(pool_free, h.server.response_pool.free_count());
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));
    try std.testing.expect(stream_settled(&h, client_first));
    const killed: usize = switch (fault) {
        .page_too_long, .session => 0,
        .sidecar_killed, .time_limit => 1,
    };
    try std.testing.expectEqual(killed, h.kills().len);
}

test "streams: a re-render fails on a dead sidecar, a time limit, or an answer it cannot carry" {
    for (std.enums.values(RerenderFault)) |fault| try rerender_fault(fault);
}

test "streams: one re-render at a time, round robin, each stream at most once a gap" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // A visitor each: the CALLs say which stream each re-render is.
    for (0..3) |index| {
        h.io.cookie = cookie_of(0xa + index);
        try stream_open(&h, client_first + index, order_path);
    }
    h.io.cookie = cookie_of(1);
    run_server_and_sidecar(&h, constants.live_render_gap_ticks + 1);
    const calls_first = h.sidecar.call_times_count;
    for ([_][]const u8{ "<div>two</div>", "<div>three</div>" }, 1..) |page, round| {
        h.sidecar.page = page;
        table_write(&h, "DELETE FROM orders");
        for (0..ticks_max) |_| {
            if (metric(&h, .stream_rerenders_sent) == 3 * round) break;
            h.tick_all();
            var rerenders: u32 = 0;
            for (h.server.pipeline_slots) |*slot| rerenders += @intFromBool(slot.kind == .stream);
            try std.testing.expect(rerenders <= 1);
        } else return error.TestUnexpectedResult;
    }
    var visitors: [6]u128 = undefined;
    var times: [6]i64 = undefined;
    var count: u32 = 0;
    for (h.sidecar.call_times[calls_first..h.sidecar.call_times_count]) |call| {
        if (call.visitor == 1) continue;
        visitors[count] = call.visitor;
        times[count] = call.now_us;
        count += 1;
    }
    try std.testing.expectEqual(@as(u32, 6), count);
    try std.testing.expectEqualSlices(u128, &.{ 0xa, 0xb, 0xc, 0xa, 0xb, 0xc }, &visitors);
    for (0..3) |index| {
        const gap_ms = @divFloor(times[index + 3] - times[index], std.time.us_per_ms);
        try std.testing.expect(gap_ms >= constants.live_render_gap_ms);
    }
    run_server_and_sidecar(&h, 4);
    for (0..3) |index| {
        const pages = [_][]const u8{ sim_page, "<div>two</div>", "<div>three</div>" };
        try expect_pages(&h, client_first + index, &pages);
    }
}

/// Both slots held by reads, another read waiting for one, and the
/// stream on `client_first` due: each slot freed goes to the waiting
/// read, until the stream has been due for more than 5 s. Returns what
/// took the first slot freed after `due_ticks`, or the stream earlier.
/// No CALL is held past half the response timeout, so the sidecar is
/// not given up on and the waiting read is not refused as overload.
const Taken = enum { request, stream };

fn rerender_waits(due_ticks: u32) !Taken {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    // Within the gap: the stream is due when it ends.
    table_write(&h, "DELETE FROM orders");
    var held: [2]u64 = undefined;
    for (0..2) |index| {
        try client_connect(&h, client_first + 1 + index);
        h.io.inject_get(client_first + 1 + index, "/collections");
        for (0..ticks_max) |_| {
            h.tick_server();
            if (sidecar_harness.slots_in_stage(&h, .handle_pending) == index + 1) break;
        } else return error.TestUnexpectedResult;
        held[index] = call_hold(&h, index);
    }
    // Each slot is held for two of these: under half the response
    // timeout, past which a waiting read is refused (`all_sidecar_slots_stuck`).
    const hold_ticks = constants.sidecar_response_timeout_ticks / 4 - 20;
    var client: usize = client_first + 3;
    var elapsed: u32 = 0;
    var release: usize = 0;
    while (true) : (release = 1 - release) {
        try read_waiting(&h, client);
        client += 1;
        run_server_and_sidecar(&h, hold_ticks);
        elapsed += hold_ticks;
        try std.testing.expect(rerender_slot(&h) == null);
        call_release(&h, release, held[release]);
        // The sidecar answers the released CALL, and nothing else.
        h.sidecar.tick();
        const taken = slot_taken(&h, release) orelse return error.TestUnexpectedResult;
        if (taken == .stream or elapsed >= due_ticks) return taken;
        held[release] = call_hold(&h, release);
    }
}

/// A new read on `client`, waiting for a slot.
fn read_waiting(h: *TestHarness, client: usize) !void {
    try client_connect(h, client);
    h.io.inject_get(client, "/collections");
    for (0..ticks_max) |_| {
        if (h.server.suspended_head != null) return;
        h.tick_server();
    }
    return error.TestUnexpectedResult;
}

/// What took slot `index` once its CALL was answered: the stream's
/// re-render, or the read that waited.
fn slot_taken(h: *TestHarness, index: usize) ?Taken {
    for (0..ticks_max) |_| {
        h.tick_server();
        const slot = &h.server.pipeline_slots[index];
        if (slot.stage != .handle_pending) continue;
        if (slot.kind == .stream) return .stream;
        if (h.server.suspended_head == null) return .request;
    }
    return null;
}

test "streams: a re-render waits while a connection waits for a slot, unless overdue" {
    try std.testing.expectEqual(.request, try rerender_waits(constants.live_overdue_ticks / 4));
    try std.testing.expectEqual(.stream, try rerender_waits(constants.live_overdue_ticks * 2));
}

test "streams: no re-render while the stream's send is in progress" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    h.io.stall_client(client_first, true);
    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    _ = try run_until_counted(&h, .stream_rerenders_sent, 1);
    try std.testing.expect(connection_of(&h, client_first).?.stream_sending());
    h.sidecar.page = "<div>three</div>";
    table_write(&h, "DELETE FROM orders");
    const calls = h.sidecar.calls_processed;
    run_server_and_sidecar(&h, 4 * constants.live_render_gap_ticks);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    h.io.stall_client(client_first, false);
    _ = try run_until_counted(&h, .stream_rerenders_sent, 2);
    run_server_and_sidecar(&h, 4);
    try expect_pages(&h, client_first, &.{ sim_page, "<div>two</div>", "<div>three</div>" });
}

test "streams: a client that goes away while its stream renders again is sent nothing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    h.run_server_until(rerender_running);
    const slot = rerender_slot(&h).?;
    const held = call_hold(&h, slot);
    h.io.disconnect_client(client_first);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (connection_of(&h, client_first) == null) break;
    } else return error.TestUnexpectedResult;
    call_release(&h, slot, held);
    run_server_and_sidecar(&h, 8);
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_sent));
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_failed));
    try std.testing.expect(h.server.live.streams.rerender == null);
}

test "streams: a sign-out while the visitor's stream renders again ends it, and sends nothing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    h.run_server_until(rerender_running);
    const slot = rerender_slot(&h).?;
    _ = call_hold(&h, slot);
    h.prepare_next_request();
    h.sidecar.session = .sign_out;
    const mark = marks.check("stream: ended by a session change");
    h.inject_post();
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.server.live.streams.entries[0].state != .open) break;
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();
    h.sidecar.session = .none;
    try wait_closed(&h, client_first, true);
    run_server_and_sidecar(&h, 8);
    try std.testing.expect(h.server.live.streams.rerender == null);
    try expect_pages(&h, client_first, &.{sim_page});
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_sent));
}

fn run_server_and_sidecar(h: *TestHarness, ticks: u32) void {
    for (0..ticks) |_| h.tick_all();
}

// =====================================================================
// What protects the sidecar: a render past the time limit pauses its
// operation, re-renders take at most a quarter of the sidecar, a stream
// that keeps failing or a reader too slow is ended, a re-render not sent
// waits for the tick, and a request that crossed a session change is
// refused.
// =====================================================================

pub fn pause_ticks_of(h: *const TestHarness, operation: project.Operation) u32 {
    return h.server.live.streams.pause_ticks(@intFromEnum(operation));
}

/// Tick everything until the server has asked for `count` kills, the
/// last by the time limit of a render of the hung visitor's.
pub fn run_until_killed(h: *TestHarness, count: usize) !void {
    for (0..constants.sidecar_response_timeout_ticks + ticks_max) |_| {
        if (h.kills().len == count) return;
        h.tick_all();
    }
    return error.TestUnexpectedResult;
}

test "streams: a render past the time limit pauses its operation, doubling; a page ends it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    // Stream a, of the one-trip live operation; stream b, of the other.
    h.io.cookie = cookie_of(0xa);
    try stream_open(&h, client_first, order_path);
    h.io.cookie = cookie_of(0xb);
    try stream_open(&h, client_first + 1, collection_path);
    h.io.cookie = cookie_of(1);
    run_server_and_sidecar(&h, constants.live_render_gap_ticks + 1);

    // Its re-render hangs: the sidecar is killed once, and the
    // operation is paused for 30 s.
    h.sidecar.hang_visitor = 0xa;
    const mark = marks.check("passed the time limit, its streams paused");
    table_write(&h, "DELETE FROM orders");
    try run_until_killed(&h, 1);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.hang_calls);
    try std.testing.expectEqual(@as(u64, 1), metric(&h, .stream_pauses));
    const paused = pause_ticks_of(&h, project.live_operation);
    try std.testing.expect(paused + 2 >= constants.live_pause_min_ticks);
    try std.testing.expect(paused <= constants.live_pause_min_ticks);
    try std.testing.expectEqual(@as(u32, 0), pause_ticks_of(&h, project.live_operation_two_trips));
    h.sidecar_replace_closed();
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);

    // A browser asking for the stream again is refused before any CALL,
    // told at least what is left of the pause.
    const calls = h.sidecar.call_times_count;
    const refused = client_first + 2;
    h.io.cookie = cookie_of(0xc);
    try client_connect(&h, refused);
    const mark_refused = marks.check("stream: refused, its action is paused");
    stream_request(&h, refused, order_path);
    try wait_closed(&h, refused, true);
    try mark_refused.expect_hit();
    const retry = try refusal_retry(&h, refused);
    try std.testing.expect(retry >= pause_ticks_of(&h, project.live_operation) * constants.tick_ms);
    try std.testing.expectEqual(calls, h.sidecar.call_times_count);
    try std.testing.expectEqual(@as(u64, 1), metric(&h, .streams_refused_paused));
    try std.testing.expectEqual(@as(u64, 0), streams_refused(&h));
    // A navigation is answered as any request.
    try client_connect(&h, refused + 1);
    h.io.inject_get(refused + 1, order_path);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.io.read_response(refused + 1) != null) break;
    } else return error.TestUnexpectedResult;
    try h.io.read_response(refused + 1).?.expect_ok();
    // The other live operation is not paused: its stream is sent again.
    h.io.cookie = cookie_of(1);
    h.sidecar.page = "<div>two</div>";
    const sent = metric(&h, .stream_rerenders_sent);
    table_write(&h, "DELETE FROM collections");
    _ = try run_until_counted(&h, .stream_rerenders_sent, sent + 1);

    // Stream a stays due, and no CALL of it is made until the pause ends.
    try std.testing.expect(h.server.live.streams.entries[0].due);
    while (pause_ticks_of(&h, project.live_operation) > 0) {
        try std.testing.expectEqual(@as(u32, 1), h.sidecar.hang_calls);
        h.tick_all();
    }
    // Then it is tried, hangs again: the pause doubles.
    try run_until_killed(&h, 2);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.hang_calls);
    const doubled = pause_ticks_of(&h, project.live_operation);
    try std.testing.expect(doubled + 2 >= 2 * constants.live_pause_min_ticks);
    try std.testing.expect(doubled <= 2 * constants.live_pause_min_ticks);
    h.sidecar_replace_closed();

    // A page of it ends the pause, and the doubling. (The tracer's
    // counters are emptied every 100 s: past here, they are not read.)
    h.sidecar.hang_visitor = null;
    h.sidecar.page = "<div>three</div>";
    for (0..doubled + ticks_max) |_| {
        const entry = &h.server.live.streams.entries[0];
        if (!entry.due and stream_settled(&h, client_first)) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.hang_calls);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.streams.pauses[
        @intFromEnum(project.live_operation)
    ].time_limits);
    try std.testing.expectEqual(@as(usize, 2), h.kills().len);
    run_server_and_sidecar(&h, 4);
    try expect_pages_beats(&h, client_first, &.{ sim_page, "<div>three</div>" });
}

test "streams: after a re-render that took T, none starts for three times T" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for (0..2) |index| {
        h.io.cookie = cookie_of(0xa + index);
        try stream_open(&h, client_first + index, order_path);
    }
    h.io.cookie = cookie_of(1);
    // Within the gap: no re-render starts while the write is made.
    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    // The first re-render is answered after `held` ticks: on the
    // simulation's clock, which moves by the tick, it took that long.
    for (0..ticks_max) |_| {
        if (rerender_running(&h)) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    const start = h.server.tick_count;
    const slot = rerender_slot(&h).?;
    const seq = call_hold(&h, slot);
    const held = 30;
    run_server_and_sidecar(&h, held);
    call_release(&h, slot, seq);
    for (0..ticks_max) |_| {
        if (!rerender_running(&h)) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    const end = h.server.tick_count;
    const took = end - start;
    try std.testing.expect(took >= held);
    // The other stream is due, and waits three times that.
    for (0..ticks_max) |_| {
        if (rerender_running(&h)) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    const next = h.server.tick_count;
    try std.testing.expect(next - end + 1 >= 3 * took);
    try std.testing.expect(next - end <= 3 * took + 2);
    _ = try run_until_counted(&h, .stream_rerenders_sent, 2);
}

test "streams: a stream whose re-renders fail eight times in a row is ended" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    table_write(&h, "DELETE FROM orders");
    h.sidecar.handle_fails = true;
    const calls = h.sidecar.call_times_count;
    const mark = marks.check("re-renders in a row failed");
    // The backoff between them, 1 s doubling to 30 s: about 91 s. The
    // tracer's counters are emptied every 100 s, so the CALLs are
    // counted here, each a re-render.
    for (0..10_000 + ticks_max) |_| {
        if (h.io.clients[client_first].server_closed) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();
    try wait_closed(&h, client_first, true);
    try std.testing.expectEqual(
        calls + constants.live_rerender_failures_max,
        h.sidecar.call_times_count,
    );
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
    // Ended with the terminating chunk: the engine asks again, and its
    // first render decides. Failing, it is told to ask again later,
    // holding no place.
    try expect_pages_beats(&h, client_first, &.{sim_page});
    try client_connect(&h, client_first + 1);
    stream_request(&h, client_first + 1, order_path);
    try wait_closed(&h, client_first + 1, true);
    const retry = try refusal_retry(&h, client_first + 1);
    try std.testing.expect(retry >= 4_000);
    try std.testing.expect(retry <= 6_000);
    try std.testing.expect(
        std.mem.indexOf(u8, received(&h, client_first + 1), "event:") == null,
    );
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));
    h.sidecar.handle_fails = false;
    try stream_open(&h, client_first + 2, order_path);
}

test "streams: a send in progress for 30 s ends its stream" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    h.io.stall_client(client_first, true);
    h.sidecar.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    _ = try run_until_counted(&h, .stream_rerenders_sent, 1);
    try std.testing.expect(connection_of(&h, client_first).?.stream_sending());
    const mark = marks.check("stream: its send took over");
    var ticks: u32 = 0;
    while (streams_open(&h) > 0) : (ticks += 1) {
        if (ticks > constants.live_send_max_ticks + 2) return error.TestUnexpectedResult;
        h.tick_all();
    }
    try mark.expect_hit();
    try std.testing.expect(ticks + 2 >= constants.live_send_max_ticks);
    try std.testing.expectEqual(@as(u64, 1), metric(&h, .streams_ended_send_overdue));
    h.io.stall_client(client_first, false);
    try wait_closed(&h, client_first, true);
}

test "streams: a stream request with the cookie a sign-out replaced is refused for a while" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Visitor 1, signed in as user 1, signs out.
    h.prepare_next_request();
    h.sidecar.session = .sign_out;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.session = .none;

    // A stream request sent before the answer's cookie arrived: refused
    // before any CALL, told to ask again soon.
    const calls = h.sidecar.call_times_count;
    try client_connect(&h, client_first);
    const mark = marks.check("stream: refused, its cookie crossed a session change");
    stream_request(&h, client_first, order_path);
    try wait_closed(&h, client_first, true);
    try mark.expect_hit();
    const retry = try refusal_retry(&h, client_first);
    try std.testing.expect(retry >= constants.live_session_retry_ms * 4 / 5);
    try std.testing.expect(retry <= constants.live_session_retry_ms * 6 / 5);
    try std.testing.expectEqual(calls, h.sidecar.call_times_count);
    try std.testing.expectEqual(@as(u64, 1), metric(&h, .streams_refused_session));
    try std.testing.expectEqual(@as(u64, 0), streams_refused(&h));
    try std.testing.expectEqual(@as(u32, 0), streams_open(&h));

    // With the new cookie, it opens.
    h.io.cookie = .{ .signed = .{ .visitor = 1, .user = 0, .issued_ms = cookie_issued_ms } };
    try stream_open(&h, client_first + 1, order_path);
    try std.testing.expectEqual(@as(u32, 1), streams_open(&h));

    // Past the window, a copied cookie of before opens a stream too
    // (`decision-live-updates.md`, "What it does not cover").
    run_server_and_sidecar(&h, constants.live_session_window_ticks);
    h.io.cookie = cookie_of(1);
    try stream_open(&h, client_first + 2, order_path);
    try std.testing.expectEqual(@as(u32, 2), streams_open(&h));
}

// =====================================================================
// Rule H, the hand-off (shm_layout.zig): a CALL given up stays its
// process's until it finishes or is reaped. A stream's client that goes
// away is a CALL given up while its process runs: the stream's
// connection is read while it streams, and its end ends the render.
// =====================================================================

/// The client of the stream whose render runs in `slot`.
fn rerender_client(h: *TestHarness, slot: usize) usize {
    const stream = h.server.pipeline_slots[slot].stream.?;
    const conn = h.server.live.stream_connection(h.server.connections, stream);
    for (&h.io.clients, 0..) |*client, index| {
        if (client.connected and client.fd == conn.fd) return index;
    }
    unreachable;
}

fn rerender_held(h: *TestHarness) !struct { slot: usize, assignment: u64, client: usize } {
    h.sidecar.page = "<div>two</div>";
    table_write(h, "DELETE FROM orders");
    h.run_server_until(rerender_running);
    const slot = rerender_slot(h).?;
    const assignment = call_hold(h, slot);
    return .{ .slot = slot, .assignment = assignment, .client = rerender_client(h, slot) };
}

test "rule H: a client that goes away mid-CALL leaves its slot to the process until done" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    const held = try rerender_held(&h);
    const slot = &h.server.shm_bus.region.?.slots[held.slot];

    // The client goes away: the render ends, its pipeline slot is idle;
    // its CALL is given up (cancel = g), and its bus slot stays the
    // process's, not given out to another CALL.
    h.io.disconnect_client(held.client);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (connection_of(&h, held.client) == null) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(.idle, h.server.pipeline_slots[held.slot].stage);
    try std.testing.expectEqual(held.assignment, slot.header.cancel);
    try std.testing.expect(h.server.shm_bus.slot_abandoned(@intCast(held.slot)));
    try std.testing.expect(!h.server.shm_bus.slot_available(@intCast(held.slot)));
    // The answer read below is this POST's, not the one `table_write`
    // left: read, that one lets the test go on with this POST's CALL
    // still out, and counted as run when the process is ticked.
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(h.server.shm_bus.slot_abandoned(@intCast(held.slot)));
    const calls = h.sidecar.calls_processed;

    // The process takes it at last: given up, it is not run, and is
    // finished with nothing. The server reclaims the slot, reads nothing
    // of it, and kills no one.
    call_release(&h, held.slot, held.assignment);
    h.sidecar.tick();
    try std.testing.expectEqual(held.assignment, slot.header.done);
    try std.testing.expectEqual(@as(u32, 0), slot.header.response_len);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    h.tick_server();
    try std.testing.expect(h.server.shm_bus.assignments[held.slot] != held.assignment);
    // What else runs (a cron) is answered, and every slot comes back.
    for (0..ticks_max) |_| {
        if (h.request_slots_unowned()) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
    try std.testing.expectEqual(@as(u64, 0), metric(&h, .stream_rerenders_sent));
}

test "rule H: a process that does not finish a CALL given up is killed at the CALL's limit" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try stream_open(&h, client_first, order_path);
    const process = h.sidecar.process;
    const held = try rerender_held(&h);
    const published_tick = h.server.shm_bus.published_ticks[held.slot];
    h.io.disconnect_client(held.client);

    // The limit runs from the publish, per bus slot, through the
    // give-up: at it the process is killed, and its slot held for it
    // until its reap.
    h.os.kills_held = true;
    const mark = marks.check("has not finished a CALL given up");
    for (0..constants.sidecar_response_timeout_ticks + 10) |_| {
        h.tick_server();
        if (h.kills().len > 0) break;
    }
    try mark.expect_hit();
    try std.testing.expectEqualSlices(u64, &.{process}, h.kills());
    try std.testing.expect(h.server.tick_count -% published_tick >=
        constants.sidecar_response_timeout_ticks);
    try std.testing.expect(!h.server.shm_bus.slot_available(@intCast(held.slot)));

    // Its kill lands and its supervisor reaps it: the slot is free.
    h.os.kills_deliver();
    for (0..10) |_| h.tick_server();
    try std.testing.expect(h.server.shm_bus.slot_available(@intCast(held.slot)));
    try std.testing.expect(h.request_slots_unowned());
}

test "rule H: a slow process whose clients go away does not collect the slots" {
    // Two request processes: the first stops answering (a slow handler),
    // the second answers. Each stream's re-render given to the first is
    // given up when its client goes away: its pipeline slot is idle at
    // once, and its bus slot stays the slow process's. New CALLs go by
    // how many bus slots each process holds: the slow one holds one, and
    // every render after goes to the other. Counted by pipeline slots
    // (as before rule H), the slow process looked idle after each give-up
    // and took every render in turn, until it held every slot.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    const streams = 2 * Server.pipeline_slots_max;
    for (0..streams) |index| try stream_open(&h, client_first + index, order_path);
    const slow = h.sidecar.process;

    // The write that makes every stream due, then the first process
    // stops answering.
    h.sidecar.page = "<div>two</div>";
    h.sidecar_b.page = "<div>two</div>";
    table_write(&h, "DELETE FROM orders");
    h.sidecar.enabled = false;
    var given_up: u32 = 0;
    for (0..streams) |_| {
        for (0..ticks_max) |_| {
            if (rerender_running(&h)) break;
            h.tick_all();
        } else break;
        const slot = rerender_slot(&h).?;
        // The first process may have run this one before it stopped, in
        // the tick of the write's commit: finished, not given up.
        const header = &h.server.shm_bus.region.?.slots[slot].header;
        const finished = header.done == header.assignment;
        if (finished or h.server.shm_bus.owners[slot] != slow) {
            for (0..ticks_max) |_| {
                h.tick_all();
                if (rerender_slot(&h) != slot) break;
            } else return error.TestUnexpectedResult;
            continue;
        }
        const client = rerender_client(&h, slot);
        h.io.disconnect_client(client);
        given_up += 1;
        for (0..ticks_max) |_| {
            h.tick_all();
            if (connection_of(&h, client) == null) break;
        } else return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(u32, 1), given_up);
    try std.testing.expectEqual(@as(u8, 1), h.server.shm_bus.slots_held_by(slow));
    try std.testing.expectEqual(@as(u64, streams - 1), metric(&h, .stream_rerenders_sent));
    try std.testing.expectEqual(@as(u32, streams - 1), streams_open(&h));
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
}
