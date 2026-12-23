//! Sidecar sim tests: the browser engine's answers
//! (`docs/plans/client-travel.md`, sections 3 to 5;
//! `framework/server_answers.zig`, `framework/kissly.zig`). The project
//! of the simulation declares an engine (`sim_sidecar_project.zig`): a
//! build, and two pages that use it.
//!
//! - A call (`Kissly-Request` and the server's `Kissly-Build`): one
//!   `kissly` event, its items apart in the list's order, js and signals
//!   delivered; the same list to a Datastar request is still refused.
//! - A navigation of a page of the engine: its document, the answer
//!   script appended, with the policy; `live` for a live page. Any other
//!   navigation as before.
//! - Sizes, measured on the items before a write is applied.
//! - The notices: another build, an address no route takes, a failure.
//! - A stream: its events, the same sum sends nothing, the end with the
//!   terminating chunk, a request of its key replacing it, the refusal
//!   for room.

const std = @import("std");
const assert = std.debug.assert;
const App = @import("app.zig");
const constants = @import("framework/constants.zig");
const failure_page = @import("framework/failure_page.zig");
const marks = @import("framework/marks.zig");
const http = @import("framework/http.zig");
const http_response = @import("framework/http_response.zig");
const kissly = @import("framework/kissly.zig");
const protocol = @import("framework/protocol.zig");
const sse = @import("framework/sse.zig");
const project = @import("project");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const streams_tests = @import("sim_sidecar_streams.zig");
const stdx = @import("stdx");
const SimIO = @import("sim_io.zig").SimIO;
const cookie_issued_ms = @import("sim_io.zig").cookie_issued_ms;
const TestHarness = sidecar_harness.TestHarness;
const Server = sidecar_harness.Server;
const Connection = @typeInfo(@FieldType(Server, "connections")).pointer.child;

const ticks_max = TestHarness.max_wait_ticks;
const client_first = streams_tests.client_first;

const page_hex = "0000000000000000000000000000a11e";
const page_other_hex = "0000000000000000000000000000b0b0";
/// A call of the engine: its page and order, and the server's build.
const call_headers = "Kissly-Request: " ++ page_hex ++ " 3\r\n" ++
    sidecar_harness.engine_build_header;
/// The page's stream: order 0, `Kissly-Stream: 1`.
fn stream_headers(comptime page: []const u8) []const u8 {
    return "Kissly-Request: " ++ page ++ " 0\r\nKissly-Stream: 1\r\n" ++
        sidecar_harness.engine_build_header;
}

const collection_path = "/collections/aabbccdd11223344aabbccdd11220002";
const login_path = "/login";
const row_insert = "INSERT INTO login_codes (email, code, expires_at) VALUES ('e', 'k', 1);";

comptime {
    assert(App.engine_build != 0);
    assert(App.engine_page(project.engine_page));
    assert(App.engine_page(project.live_operation_two_trips));
    assert(App.is_live(project.live_operation_two_trips));
    assert(!App.engine_page(.create_product));
}

/// A list of items, encoded as a sidecar encodes it.
fn list_encode(buf: []u8, items: []const kissly.Item) []const u8 {
    buf[0] = @intCast(items.len);
    var pos: usize = 1;
    for (items) |item| {
        buf[pos] = @intFromEnum(item.kind);
        std.mem.writeInt(u32, buf[pos + 1 ..][0..4], @intCast(item.bytes.len), .big);
        pos += protocol.item_header_size;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..item.bytes.len], item.bytes);
        pos += item.bytes.len;
    }
    return buf[0..pos];
}

fn html(bytes: []const u8) kissly.Item {
    return .{ .kind = .html, .bytes = bytes };
}

/// The order case of the vectors: markup, script, markup, signals.
const items_ordered = [_]kissly.Item{
    html("<div id=\"a\"><span>A1</span></div>"),
    .{ .kind = .js, .bytes = "{\"code\":\"window.__order = 1\",\"values\":{}}" },
    html("<div id=\"c\">C1\nline two</div>"),
    .{ .kind = .signals, .bytes = "{\"d\":\"after1\",\"n\":2.5,\"ok\":true}" },
};

fn stamp_of(items: []const kissly.Item) kissly.Stamp {
    return .{ .build = App.engine_build, .sum = kissly.sum(items) };
}

fn event_of(buf: []u8, items: []const kissly.Item) []const u8 {
    return buf[0..kissly.event_write(buf, stamp_of(items), items)];
}

fn received(h: *TestHarness, client: usize) []const u8 {
    const sim_client = &h.io.clients[client];
    return sim_client.recv_buf[0..sim_client.recv_len];
}

/// Whether the head of the response to the HTTP client holds `needle`.
fn head_has(h: *TestHarness, needle: []const u8) bool {
    const bytes = received(h, TestHarness.http_slot);
    const end = std.mem.indexOf(u8, bytes, "\r\n\r\n").?;
    return std.mem.indexOf(u8, bytes[0 .. end + 2], needle) != null;
}

/// A call of the engine: a POST of a product, its page `page_hex`.
fn call_post(h: *TestHarness) void {
    var body_buf: [128]u8 = undefined;
    const body = h.post_body(&body_buf);
    h.io.inject_post_with_headers(TestHarness.http_slot, "/products", body, call_headers);
}

fn notice_expect(body: []const u8, notice: failure_page.Notice) !void {
    try std.testing.expectEqual(@as(?failure_page.Notice, notice), failure_page.notice_of(body));
}

test "engine: a call is answered with one kissly event, its items apart, in the list's order" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items_ordered);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    call_post(&h);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expect(head_has(&h, "Content-Type: text/event-stream"));
    var event_buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(event_of(&event_buf, &items_ordered), response.body);
    // Applied: the engine's answer delivers js and signals items.
    try std.testing.expectEqual(rows_before + 1, sidecar_harness.rows_count(&h));
}

test "engine: the same list to a Datastar request is refused, nothing applied, as before" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items_ordered);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    h.inject_post_datastar();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure_datastar(.failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
}

test "engine: a navigation of an engine's page: its document, the script appended, the policy" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const items = [_]kissly.Item{
        html("<main id=\"m\">Sign in</main>"),
        .{ .kind = .signals, .bytes = "{\"message\":\"Saved\"}" },
    };
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items);
    h.io.inject_get(TestHarness.http_slot, login_path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    var document_buf: [1024]u8 = undefined;
    const document_len = kissly.document_write(&document_buf, stamp_of(&items), false, &items);
    const document = document_buf[0..document_len];
    try std.testing.expectEqualStrings(document, response.body);
    try std.testing.expect(head_has(&h, kissly.policy_header));
    // Not live: the script says so by saying nothing.
    try std.testing.expect(std.mem.indexOf(u8, response.body, " live\n") == null);
    h.prepare_next_request();

    // A page that does not use the engine: as before, no policy, and a
    // list of html items alone (a js item would be refused).
    h.sidecar.items = null;
    h.io.inject_get(TestHarness.http_slot, "/products");
    const plain = h.wait_response() orelse return error.TestUnexpectedResult;
    try plain.expect_ok();
    try std.testing.expectEqualStrings(h.sidecar.page, plain.body);
    try std.testing.expect(!head_has(&h, "Content-Security-Policy"));
}

test "engine: a live page's document is stamped live" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // The simulated sidecar routes the collection's address as told.
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.io.inject_get(TestHarness.http_slot, collection_path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    const items = [_]kissly.Item{html(h.sidecar.page)};
    var document_buf: [1024]u8 = undefined;
    const document_len = kissly.document_write(&document_buf, stamp_of(&items), true, &items);
    const document = document_buf[0..document_len];
    try std.testing.expectEqualStrings(document, response.body);
}

test "engine: an answer over its buffer is refused before any write is applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Within the SDK's page_max, its lines past a large buffer once each
    // is a data line of the event: the render's failure.
    const markup = try std.testing.allocator.alloc(u8, 120_000);
    defer std.testing.allocator.free(markup);

    for (markup, 0..) |*byte, index| byte.* = if (index % 2 == 1) '\n' else 'x';
    const items = [_]kissly.Item{html(markup)};
    comptime assert(http.response_large_max == 131_072);
    assert(kissly.event_size(&items) > http.response_large_max);
    const list = try std.testing.allocator.alloc(u8, markup.len + 16);
    defer std.testing.allocator.free(list);

    h.sidecar.items = list_encode(list, &items);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    call_post(&h);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(response.body, .failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    // The sidecar is kept: no protocol broken.
    try std.testing.expect(h.server.sidecar_any_ready());
}

test "engine: a page at the SDK's limit fits each form; one byte over broke the protocol" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // One line: no framing per line to fit, only the form's own.
    const page_max = http_response.answer_page_max;
    const markup = try std.testing.allocator.alloc(u8, page_max + 1);
    defer std.testing.allocator.free(markup);

    @memset(markup, 'x');
    const list = try std.testing.allocator.alloc(u8, markup.len + 16);
    defer std.testing.allocator.free(list);

    const at_limit = [_]kissly.Item{html(markup[0..page_max])};
    h.sidecar.items = list_encode(list, &at_limit);
    // A call: its event.
    call_post(&h);
    const event = h.wait_response() orelse return error.TestUnexpectedResult;
    try event.expect_ok();
    try std.testing.expectEqual(kissly.event_size(&at_limit), event.body.len);
    h.prepare_next_request();
    // A navigation: its document.
    h.io.inject_get(TestHarness.http_slot, login_path);
    const document = h.wait_response() orelse return error.TestUnexpectedResult;
    try document.expect_ok();
    try std.testing.expectEqual(kissly.document_size(&at_limit, false), document.body.len);
    h.prepare_next_request();
    // A live page's document, the longest form, fits a large buffer
    // (the limit is its), but not a stream's event: the render's
    // failure, the sidecar kept.
    comptime assert(http.response_large_max - http_response.header_reserve ==
        http_response.answer_page_max + 240);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.io.inject_get(TestHarness.http_slot, collection_path);
    const live = h.wait_response() orelse return error.TestUnexpectedResult;
    try live.expect_failure(.failed);
    try std.testing.expect(h.server.sidecar_any_ready());
    h.sidecar.route_operation = null;
    h.prepare_next_request();
    // One byte over: no correct sidecar sends it.
    const over = [_]kissly.Item{html(markup)};
    h.sidecar.items = list_encode(list, &over);
    const rows_before = sidecar_harness.rows_count(&h);
    const mark = marks.check("(the SDK's page_max)");
    call_post(&h);
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try notice_expect(refused.body, .failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    try std.testing.expect(!h.server.sidecar_any_ready());
}

test "engine: a call of another build is told it is out of date, before any route runs" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const calls = h.sidecar.calls_processed;
    const rows_before = sidecar_harness.rows_count(&h);
    h.sidecar.write_sql = row_insert;
    var body_buf: [128]u8 = undefined;
    h.io.inject_post_with_headers(
        TestHarness.http_slot,
        "/products",
        h.post_body(&body_buf),
        "Kissly-Request: " ++ page_hex ++ " 1\r\nKissly-Build: " ++ ("0" ** 31) ++ "1\r\n",
    );
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(response.body, .out_of_date);
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    try std.testing.expect(std.mem.indexOf(u8, response.body, "Reload to continue.") != null);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    h.prepare_next_request();

    // With no build stated: the same.
    const no_build = "Kissly-Request: " ++ page_hex ++ " 2\r\n";
    h.io.inject_get_with_headers(TestHarness.http_slot, "/products", no_build);
    const none = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(none.body, .out_of_date);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
}

test "engine: an address no route takes is told this could not be done; a navigation as before" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.io.inject_get_with_headers(TestHarness.http_slot, "/nowhere/at/all", call_headers);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(response.body, .not_done);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "This could not be done") != null);
    h.prepare_next_request();

    h.io.inject_get(TestHarness.http_slot, "/nowhere/at/all");
    const plain = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("invalid request\n", plain.body);
}

test "engine: a failure to a call is the notice in an event, its element the engine's" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    call_post(&h);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(response.body, .failed);
    try std.testing.expectEqual(@as(?failure_page.Outcome, .failed), response.failure());
    try std.testing.expect(response.reference() != null);
    // One event of one html item, an element with no handler.
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    const element = "\ndata: html <div id=\"kissly-failure\"";
    try std.testing.expect(std.mem.indexOf(u8, response.body, element) != null);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "onclick") == null);
    try std.testing.expect(std.mem.endsWith(u8, response.body, "</div>\n\n"));
}

// =====================================================================
// Streams.
// =====================================================================

fn connection_of(h: *TestHarness, client: usize) ?*Connection {
    const fd = h.io.clients[client].fd;
    for (h.server.connections) |*conn| {
        if (conn.state != .free and conn.fd == fd) return conn;
    }
    return null;
}

fn client_connect(h: *TestHarness, client: usize) !void {
    h.io.connect_client(client, TestHarness.http_listen_fd);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.io.clients[client].accepted) return;
    }
    return error.TestUnexpectedResult;
}

fn stream_settled(h: *TestHarness, client: usize) bool {
    const conn = connection_of(h, client) orelse return false;
    if (conn.state != .streaming) return false;
    return !conn.stream_sending();
}

fn engine_stream_open(h: *TestHarness, client: usize, comptime page: []const u8) !void {
    try client_connect(h, client);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    h.io.inject_get_with_headers(client, collection_path, stream_headers(page));
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(h, client)) return;
    }
    return error.TestUnexpectedResult;
}

/// The chunks of a stream after its headers, joined, and whether the
/// terminating chunk ended them.
const Chunks = struct { data: []const u8, ended: bool };

fn chunks_of(bytes: []const u8, buf: []u8) !Chunks {
    try std.testing.expect(std.mem.startsWith(u8, bytes, sse.stream_status_and_headers));
    var rest = bytes[std.mem.indexOf(u8, bytes, "\r\n\r\n").? + 4 ..];
    var len: usize = 0;
    while (rest.len > 0) {
        const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse return error.TestUnexpectedResult;
        const size = try std.fmt.parseInt(usize, rest[0..line_end], 16);
        rest = rest[line_end + 2 ..];
        if (size == 0) {
            try std.testing.expectEqualStrings("\r\n", rest);
            return .{ .data = buf[0..len], .ended = true };
        }
        stdx.copy_disjoint(.exact, u8, buf[len..][0..size], rest[0..size]);
        len += size;
        try std.testing.expectEqualStrings("\r\n", rest[size..][0..2]);
        rest = rest[size + 2 ..];
    }
    return .{ .data = buf[0..len], .ended = false };
}

fn events_of(pages: []const []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    for (pages) |page| {
        const items = [_]kissly.Item{html(page)};
        len += kissly.event_write(buf[len..], stamp_of(&items), &items);
    }
    return buf[0..len];
}

test "engine stream: its first event and a re-render are kissly events; the same sum, nothing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    try std.testing.expect(connection_of(&h, client_first).?.engine != null);

    streams_tests.table_write(&h, "DELETE FROM collections");
    _ = try streams_tests.run_until_counted(&h, .stream_rerenders_unchanged, 1);
    h.sidecar.page = "<div id=\"c\">two</div>";
    streams_tests.table_write(&h, "DELETE FROM collections");
    _ = try streams_tests.run_until_counted(&h, .stream_rerenders_sent, 1);
    for (0..ticks_max) |_| {
        if (stream_settled(&h, client_first)) break;
        h.tick_all();
    }
    var buf: [8 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(!chunks.ended);
    var expected_buf: [4 * 1024]u8 = undefined;
    const expected = events_of(&.{ "<div>sim</div>", "<div id=\"c\">two</div>" }, &expected_buf);
    try std.testing.expectEqualStrings(expected, chunks.data);
}

fn stream_of(h: *TestHarness, client: usize) u8 {
    const conn = connection_of(h, client).?;
    return switch (h.server.live.place_of(h.server.connections, conn)) {
        .held => |stream| stream,
        .none, .ended => unreachable,
    };
}

fn wait_closed(h: *TestHarness, client: usize) !void {
    for (0..ticks_max) |_| {
        h.tick_all();
        if (h.io.clients[client].server_closed and connection_of(h, client) == null) return;
    }
    return error.TestUnexpectedResult;
}

test "engine stream: one the server ends is ended with the terminating chunk" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.server.live.end(h.server.connections, stream_of(&h, client_first), h.server.tick_count);
    try wait_closed(&h, client_first);
    var buf: [8 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(chunks.ended);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
}

test "engine stream: a request of its key replaces it, and the replaced sends nothing more" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    // Another page of the visitor keeps its own.
    try engine_stream_open(&h, client_first + 2, page_other_hex);
    try engine_stream_open(&h, client_first + 1, page_hex);
    try wait_closed(&h, client_first);
    try std.testing.expectEqual(@as(u32, 2), h.server.live.open_count());
    try std.testing.expect(connection_of(&h, client_first + 2) != null);

    h.sidecar.page = "<div id=\"c\">after</div>";
    streams_tests.table_write(&h, "DELETE FROM collections");
    _ = try streams_tests.run_until_counted(&h, .stream_rerenders_sent, 2);
    var buf: [8 * 1024]u8 = undefined;
    const replaced = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(replaced.ended);
    var expected_buf: [4 * 1024]u8 = undefined;
    const replaced_events = events_of(&.{"<div>sim</div>"}, &expected_buf);
    try std.testing.expectEqualStrings(replaced_events, replaced.data);
    for (0..ticks_max) |_| {
        if (stream_settled(&h, client_first + 1)) break;
        h.tick_all();
    }
    const replacing = try chunks_of(received(&h, client_first + 1), &buf);
    try std.testing.expectEqualStrings(
        events_of(&.{ "<div>sim</div>", "<div id=\"c\">after</div>" }, &expected_buf),
        replacing.data,
    );
}

test "engine stream: the refusal for room carries its retry and the terminating chunk" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const pages = [_][]const u8{
        "00000000000000000000000000000001",
        "00000000000000000000000000000002",
        "00000000000000000000000000000003",
        "00000000000000000000000000000004",
    };
    comptime assert(pages.len == constants.live_streams_per_visitor_max);
    inline for (pages, 0..) |page, index| try engine_stream_open(&h, client_first + index, page);
    const refused = client_first + pages.len;
    try client_connect(&h, refused);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.io.inject_get_with_headers(refused, collection_path, stream_headers(page_hex));
    try wait_closed(&h, refused);
    var buf: [1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, refused), &buf);
    try std.testing.expect(chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, chunks.data, "retry: "));
    try std.testing.expect(std.mem.endsWith(u8, chunks.data, "\n\n"));
    try std.testing.expectEqual(@as(u32, pages.len), h.server.live.open_count());
}

test "engine stream: another visitor's request of the same page does not replace it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.io.cookie = .{ .signed = .{ .visitor = 7, .user = 1, .issued_ms = cookie_issued_ms } };
    try engine_stream_open(&h, client_first + 1, page_hex);
    try std.testing.expectEqual(@as(u32, 2), h.server.live.open_count());
    try std.testing.expect(connection_of(&h, client_first) != null);
}

// =====================================================================
// Both clients' headers on one request: the engine's answer.
// =====================================================================

/// An engine's call that also says `Datastar-Request`: the engine's
/// headers win (`server_answers.client_of`), the Datastar header is
/// ignored.
const both_headers = call_headers ++ "Datastar-Request: true\r\n";

test "engine: a call with Datastar's header too is the engine's, for a sidecar's operation" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items_ordered);
    var body_buf: [128]u8 = undefined;
    const body = h.post_body(&body_buf);
    h.io.inject_post_with_headers(TestHarness.http_slot, "/products", body, both_headers);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    var event_buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(event_of(&event_buf, &items_ordered), response.body);
}

test "engine: a call with Datastar's header too is the engine's, for a Zig handler's" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const path = sidecar_harness.native_path;
    h.io.inject_post_with_headers(TestHarness.http_slot, path, "{}", both_headers);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
}

test "engine stream: a stream's request with Datastar's header too is the engine's stream" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try client_connect(&h, client_first);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    const headers = comptime stream_headers(page_hex) ++ "Datastar-Request: true\r\n";
    h.io.inject_get_with_headers(client_first, collection_path, headers);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(&h, client_first)) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(connection_of(&h, client_first).?.engine != null);
    var buf: [8 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first), &buf);
    var expected_buf: [4 * 1024]u8 = undefined;
    try std.testing.expectEqualStrings(events_of(&.{"<div>sim</div>"}, &expected_buf), chunks.data);
}

// =====================================================================
// A request of a stream's key that is refused leaves the stream.
// =====================================================================

fn cookie_of(visitor: u128, user: u128) SimIO.RequestCookie {
    return .{ .signed = .{ .visitor = visitor, .user = user, .issued_ms = cookie_issued_ms } };
}

/// The stream on `client` is still open and the request of its key on
/// `refused` was refused, its retry and terminating chunk sent.
fn expect_kept(
    h: *TestHarness,
    client: usize,
    refused: usize,
    comptime mark_text: []const u8,
) !void {
    const mark = marks.check(mark_text);
    h.io.inject_get_with_headers(refused, collection_path, stream_headers(page_hex));
    try wait_closed(h, refused);
    try mark.expect_hit();
    var buf: [1024]u8 = undefined;
    const chunks = try chunks_of(received(h, refused), &buf);
    try std.testing.expect(chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, chunks.data, "retry: "));
    const kept = connection_of(h, client) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.streaming, kept.state);
    try std.testing.expect(!h.io.clients[client].server_closed);
}

test "engine stream: a request of its key refused for a session change leaves it open" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Visitor 1 signs out; the page's stream opens with the new cookie.
    h.prepare_next_request();
    h.sidecar.session = .sign_out;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.session = .none;
    h.io.cookie = cookie_of(1, 0);
    try engine_stream_open(&h, client_first, page_hex);
    // A request of its key sent with the cookie before the sign-out.
    h.io.cookie = cookie_of(1, 1);
    try client_connect(&h, client_first + 1);
    try expect_kept(&h, client_first, client_first + 1, "its cookie crossed a session change");
}

test "engine stream: a request of its key refused for its paused operation leaves it open" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    // Another visitor's stream of the same operation hangs its re-render:
    // the operation is paused.
    h.io.cookie = cookie_of(0xa, 1);
    try engine_stream_open(&h, client_first + 1, page_other_hex);
    h.io.cookie = cookie_of(1, 1);
    for (0..constants.live_render_gap_ticks + 1) |_| h.tick_all();
    h.sidecar.hang_visitor = 0xa;
    streams_tests.table_write(&h, "DELETE FROM collections");
    try streams_tests.run_until_killed(&h, 1);
    h.sidecar_replace_closed();
    try std.testing.expect(streams_tests.pause_ticks_of(&h, project.live_operation_two_trips) > 0);
    try client_connect(&h, client_first + 2);
    try expect_kept(&h, client_first, client_first + 2, "its operation is paused");
}

test "engine stream: a request of its key refused for no place leaves it open" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    // Every other place taken, by other visitors' streams of orders.
    for (1..constants.live_streams_max) |index| {
        h.io.cookie = cookie_of(2 + index / constants.live_streams_per_visitor_max, 1);
        try streams_tests.stream_open(&h, client_first + index, streams_tests.order_path);
    }
    try std.testing.expectEqual(@as(u32, constants.live_streams_max), h.server.live.open_count());
    // Its re-render runs, and holds its place, when the request comes:
    // replacing it would free nothing.
    h.io.cookie = cookie_of(1, 1);
    const stream = stream_of(&h, client_first);
    streams_tests.table_write(&h, "DELETE FROM collections");
    for (0..ticks_max) |_| {
        if (h.server.live.streams.entries[stream].rendering) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    const refused = client_first + constants.live_streams_max;
    try client_connect_server(&h, refused);
    const mark = marks.check("stream: refused for no place");
    h.io.inject_get_with_headers(refused, collection_path, stream_headers(page_hex));
    for (0..ticks_max) |_| {
        if (h.io.clients[refused].server_closed) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expect(h.server.live.streams.entries[stream].state == .open);
    // The render ends: the stream is open, and sends its page.
    h.sidecar.page = "<div id=\"c\">after</div>";
    _ = try streams_tests.run_until_counted(&h, .stream_rerenders_sent, 1);
    try std.testing.expectEqual(.streaming, connection_of(&h, client_first).?.state);
}

fn client_connect_server(h: *TestHarness, client: usize) !void {
    h.io.connect_client(client, TestHarness.http_listen_fd);
    for (0..ticks_max) |_| {
        h.tick_server();
        if (h.io.clients[client].accepted) return;
    }
    return error.TestUnexpectedResult;
}
