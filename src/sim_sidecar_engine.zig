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
//! - A connection `.ending`: the chunk behind an event in flight, the
//!   hold that cuts a client that reads nothing, a client that leaves.
//! - A Zig handler's page to a call; the request deadline while waiting
//!   for a slot; HTTP/1.0; a cross-site write; a whole document; bytes
//!   after a stream's request.

const std = @import("std");
const assert = std.debug.assert;
const App = @import("app.zig");
const constants = @import("framework/constants.zig");
const failure_page = @import("framework/failure_page.zig");
const failure_record = @import("framework/failure_record.zig");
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

test "engine: the same list to a navigation of a write: nothing saved, and its page says why" {
    // A form or a link with no script, or another program such as
    // curl, to a write that is no engine's page: its answer cannot carry
    // the js and signals items, so it is refused before the commit. Its
    // page says the page needs its script, not that trying again will not
    // help; its record has the cause; in development the record's
    // section says what the developer can do.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items_ordered);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    for ([_][]const u8{
        "<h1>This page needs its script</h1>",
        "Its script did not run, so this could not be done. Nothing was changed.",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, response.body, part) != null);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "Trying again") == null);
    // Production: the record's section is not on the page.
    try std.testing.expect(std.mem.indexOf(u8, response.body, "ctx.dispatch") == null);
    const found = h.failure_find(response.reference().?) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        @intFromEnum(failure_record.Cause.items_undeliverable),
        found.header.cause,
    );
    h.prepare_next_request();

    // In development: the cause, and what the developer can do.
    h.failures_on_page("tiger_web.db");
    h.inject_post();
    const shown = h.wait_response() orelse return error.TestUnexpectedResult;
    try shown.expect_failure(.failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    for ([_][]const u8{
        "<h1>This page needs its script</h1>",
        "cause      items_undeliverable (limit)",
        "Only the page&#39;s script, the engine, applies one",
        "when <code>ctx.dispatch</code> is null",
    }) |part| {
        if (std.mem.indexOf(u8, shown.body, part) == null) {
            std.debug.print("not found: {s}\nin: {s}\n", .{ part, shown.body });
            return error.TestUnexpectedResult;
        }
    }
    h.prepare_next_request();

    // A Datastar request ran its page's script: its notice says only
    // that this could not be done, and the help is the same.
    h.inject_post_datastar();
    const datastar = h.wait_response() orelse return error.TestUnexpectedResult;
    try datastar.expect_failure_datastar(.failed);
    try std.testing.expect(std.mem.indexOf(u8, datastar.body, "needs its script") == null);
    try std.testing.expect(std.mem.indexOf(u8, datastar.body, "ctx.dispatch") != null);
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

test "engine: an answer of its large buffer's size exactly is sent; one byte more is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Lines of one byte, each framed as a data line of the event, then
    // a last line whose length brings the answer, headers and event, to
    // the large buffer's size: the limit is the buffer's, and it holds
    // its size exactly.
    const markup = try std.testing.allocator.alloc(u8, http_response.answer_page_max);
    defer std.testing.allocator.free(markup);

    const line_size = http_response.engine_event_size(&.{html("x\nx")}) -
        http_response.engine_event_size(&.{html("x")});
    const lines = (http.response_large_max - http_response.engine_event_size(&.{html("x")})) /
        line_size;
    for (0..lines) |line| stdx.copy_disjoint(.exact, u8, markup[line * 2 ..][0..2], "x\n");
    const last = 1 + http.response_large_max -
        http_response.engine_event_size(&.{html("x")}) - lines * line_size;
    @memset(markup[lines * 2 ..][0 .. last + 1], 'x');
    const at_limit = [_]kissly.Item{html(markup[0 .. lines * 2 + last])};
    const over = [_]kissly.Item{html(markup[0 .. lines * 2 + last + 1])};
    try std.testing.expectEqual(
        http.response_large_max,
        http_response.engine_event_size(&at_limit),
    );
    try std.testing.expectEqual(
        http.response_large_max + 1,
        http_response.engine_event_size(&over),
    );
    const list = try std.testing.allocator.alloc(u8, markup.len + 16);
    defer std.testing.allocator.free(list);

    h.sidecar.items = list_encode(list, &at_limit);
    call_post(&h);
    const event = h.wait_response() orelse return error.TestUnexpectedResult;
    try event.expect_ok();
    try std.testing.expectEqual(kissly.event_size(&at_limit), event.body.len);
    h.prepare_next_request();

    h.sidecar.items = list_encode(list, &over);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    call_post(&h);
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(refused.body, .failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    // The render's failure, not a broken protocol: the sidecar is kept.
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
    try std.testing.expect(connection_of(&h, client_first).?.client() == .engine_stream);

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
    try std.testing.expect(connection_of(&h, client_first).?.client() == .engine_stream);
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
    try expect_kept(&h, client_first, client_first + 2, "its action is paused");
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

// =====================================================================
// A request of a stream's key replaces it when its first page is sent:
// until then the old stream keeps its place and draws its page, and a
// request that never gets its page leaves it so.
// =====================================================================

/// The old stream on `client` is open, counted as its visitor's again,
/// and draws a change to its page.
fn expect_old_drawing(h: *TestHarness, client: usize) !void {
    const conn = connection_of(h, client) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.streaming, conn.state);
    const stream = stream_of(h, client);
    const entry = &h.server.live.streams.entries[stream];
    try std.testing.expect(entry.replaced_by == null);
    try std.testing.expect(entry.replaces == null);
    for (0..constants.live_render_gap_ticks + 1) |_| h.tick_all();
    const sent = streams_tests.metric(h, .stream_rerenders_sent);
    h.sidecar.page = "<div id=\"c\">still</div>";
    streams_tests.table_write(h, "DELETE FROM collections");
    _ = try streams_tests.run_until_counted(h, .stream_rerenders_sent, sent + 1);
    var buf: [8 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(h, client), &buf);
    try std.testing.expect(!chunks.ended);
    try std.testing.expect(std.mem.endsWith(u8, chunks.data, "<div id=\"c\">still</div>\n\n"));
}

/// A request of the key of the stream on `client_first`, from `client`.
fn replacement_send(h: *TestHarness, client: usize) !void {
    try client_connect(h, client);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.io.inject_get_with_headers(client, collection_path, stream_headers(page_hex));
}

test "engine stream: a replacement whose first render throws leaves the old one drawing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.sidecar.handle_fails = true;
    try replacement_send(&h, client_first + 1);
    try wait_closed(&h, client_first + 1);
    h.sidecar.handle_fails = false;
    var buf: [1024]u8 = undefined;
    const told = try chunks_of(received(&h, client_first + 1), &buf);
    try std.testing.expect(std.mem.startsWith(u8, told.data, "retry: "));
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
    try expect_old_drawing(&h, client_first);
}

test "engine stream: a replacement with no sidecar ready leaves the old one drawing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try replacement_send(&h, client_first + 1);
    try wait_closed(&h, client_first + 1);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
    h.sidecar_restart_as_new_process(&h.sidecar);
    h.connect_sidecar();
    try expect_old_drawing(&h, client_first);
}

test "engine stream: a replacement whose first render passes its time limit leaves the old one" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.sidecar.hang_visitor = 1;
    try replacement_send(&h, client_first + 1);
    try streams_tests.run_until_killed(&h, 1);
    h.sidecar.hang_visitor = null;
    h.sidecar_replace_closed();
    try wait_closed(&h, client_first + 1);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
    // The time limit paused the operation: the old one draws after it.
    const pause = streams_tests.pause_ticks_of(&h, project.live_operation_two_trips);
    try std.testing.expect(pause > 0);
    for (0..pause + 1) |_| h.tick_all();
    try expect_old_drawing(&h, client_first);
}

test "engine stream: a second request of the key while the first waits for its page" {
    // The first is the client's no longer: it ends, and the second
    // replaces the old stream when its page is sent.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.sidecar.hang_visitor = 1;
    try replacement_send(&h, client_first + 1);
    for (0..ticks_max) |_| {
        if (h.sidecar.hang_calls == 1) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    h.sidecar.hang_visitor = null;
    const old = stream_of(&h, client_first);
    try std.testing.expect(h.server.live.streams.entries[old].replaced_by != null);
    const mark = marks.check("stream: a request of its key pending, ended");
    try client_connect(&h, client_first + 2);
    h.io.inject_get_with_headers(client_first + 2, collection_path, stream_headers(page_hex));
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(&h, client_first + 2)) break;
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();
    try wait_closed(&h, client_first);
    var buf: [8 * 1024]u8 = undefined;
    const ended = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(ended.ended);
    // The first's render passes its limit and it is told to ask again.
    try streams_tests.run_until_killed(&h, 1);
    h.sidecar_replace_closed();
    try wait_closed(&h, client_first + 1);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
}

test "engine stream: a request of its key that is refused leaves the one waiting before it" {
    // A request waits for its first page, to replace the stream of its
    // key. A third of the key, refused (its cookie crossed a session
    // change), ends nothing: the one that waits is still the page's.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Visitor 1 signs out; its stream opens with the cookie it has now.
    h.prepare_next_request();
    h.sidecar.session = .sign_out;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.session = .none;
    h.io.cookie = cookie_of(1, 0);
    try engine_stream_open(&h, client_first, page_hex);
    h.sidecar.hang_visitor = 1;
    try replacement_send(&h, client_first + 1);
    for (0..ticks_max) |_| {
        if (h.sidecar.hang_calls == 1) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    h.sidecar.hang_visitor = null;
    const old = stream_of(&h, client_first);
    const waiting = h.server.live.streams.entries[old].replaced_by.?;
    // The third, with the cookie from before the sign-out: refused.
    h.io.cookie = cookie_of(1, 1);
    try client_connect(&h, client_first + 2);
    const mark = marks.check("stream: a request of its key pending, ended");
    h.io.inject_get_with_headers(client_first + 2, collection_path, stream_headers(page_hex));
    try wait_closed(&h, client_first + 2);
    try mark.expect_not_hit();
    var buf: [1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first + 2), &buf);
    try std.testing.expect(chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, chunks.data, "retry: "));
    // The one that waits still does, the old stream's pair.
    const entries = &h.server.live.streams.entries;
    try std.testing.expect(entries[waiting].state == .open);
    try std.testing.expectEqual(@as(?u8, old), entries[waiting].replaces);
    try std.testing.expectEqual(@as(?u8, waiting), entries[old].replaced_by);
    try std.testing.expectEqual(.streaming, connection_of(&h, client_first).?.state);
    try std.testing.expect(connection_of(&h, client_first + 1) != null);
    try std.testing.expect(!h.io.clients[client_first + 1].server_closed);
}

test "engine stream: a replacement at the visitor's limit is not refused for it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const pages = [_][]const u8{
        page_hex,
        "00000000000000000000000000000002",
        "00000000000000000000000000000003",
        "00000000000000000000000000000004",
    };
    comptime assert(pages.len == constants.live_streams_per_visitor_max);
    inline for (pages, 0..) |page, index| try engine_stream_open(&h, client_first + index, page);
    try engine_stream_open(&h, client_first + pages.len, page_hex);
    try wait_closed(&h, client_first);
    try std.testing.expectEqual(@as(u32, pages.len), h.server.live.open_count());
}

// =====================================================================
// A live call: a stream's request with an order. Its failure is
// answered as any call's, with the notice, then the terminating chunk;
// the page's own stream (order 0) is told to ask again.
// =====================================================================

/// A live call of the engine: order 3 on its stream's request.
fn live_call_headers(comptime page: []const u8) []const u8 {
    return "Kissly-Request: " ++ page ++ " 3\r\nKissly-Stream: 1\r\n" ++
        sidecar_harness.engine_build_header;
}

fn live_call_send(h: *TestHarness, client: usize) !void {
    try client_connect(h, client);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    h.io.inject_get_with_headers(client, collection_path, live_call_headers(page_hex));
}

/// The answer on `client` is one chunk, the notice's event, and the
/// terminating chunk: no retry, no stream.
fn expect_call_notice(h: *TestHarness, client: usize, notice: failure_page.Notice) !void {
    var buf: [64 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(h, client), &buf);
    try std.testing.expect(chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, chunks.data, "event: kissly\ndata: at "));
    try std.testing.expect(std.mem.indexOf(u8, chunks.data, "retry:") == null);
    try std.testing.expect(std.mem.endsWith(u8, chunks.data, "</div>\n\n"));
    try notice_expect(chunks.data, notice);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
}

test "engine live call: its first render throws: the notice, the terminating chunk, no stream" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    const mark = marks.check("a live call's first page not given, its notice sent");
    try live_call_send(&h, client_first);
    try wait_closed(&h, client_first);
    try mark.expect_hit();
    try expect_call_notice(&h, client_first, .failed);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
    // The record's reference, as on any call's notice.
    try std.testing.expect(
        std.mem.indexOf(u8, received(&h, client_first), "Reference: ") != null,
    );
}

test "engine live call: no sidecar ready: the notice that nothing was applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try live_call_send(&h, client_first);
    try wait_closed(&h, client_first);
    try expect_call_notice(&h, client_first, .nothing_applied);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
}

test "engine live call: the page's own stream that fails is still told to ask again" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    try client_connect(&h, client_first);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.io.inject_get_with_headers(client_first, collection_path, stream_headers(page_hex));
    try wait_closed(&h, client_first);
    var buf: [1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, chunks.data, "retry: "));
    try std.testing.expect(failure_page.notice_of(chunks.data) == null);
}

test "engine live call: one that replaces a stream and fails leaves the old one drawing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    h.sidecar.handle_fails = true;
    try live_call_send(&h, client_first + 1);
    try wait_closed(&h, client_first + 1);
    h.sidecar.handle_fails = false;
    try expect_call_notice(&h, client_first + 1, .failed);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
    try expect_old_drawing(&h, client_first);
}

test "engine live call: one that succeeds opens its stream as the page's does" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try live_call_send(&h, client_first);
    for (0..ticks_max) |_| {
        h.tick_all();
        if (stream_settled(&h, client_first)) break;
    }
    try std.testing.expect(stream_settled(&h, client_first));
    var buf: [8 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(!chunks.ended);
    try std.testing.expect(failure_page.notice_of(chunks.data) == null);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
}

// =====================================================================
// A connection `.ending`: the engine's stream ended by the server with
// its terminating chunk, held while it is sent
// (`Connection.stream_finish`, `ServerStreams.ending_hold`).
// =====================================================================

/// The stream on `client` is sending a re-render's event its client does
/// not read: the client stalled, then a write its page read.
fn event_stalled(h: *TestHarness, client: usize, page: []const u8) !void {
    h.io.stall_client(client, true);
    const sent = streams_tests.metric(h, .stream_rerenders_sent);
    h.sidecar.page = page;
    streams_tests.table_write(h, "DELETE FROM collections");
    _ = try streams_tests.run_until_counted(h, .stream_rerenders_sent, sent + 1);
    const conn = connection_of(h, client) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.streaming, conn.state);
    try std.testing.expect(conn.stream_sending());
}

test "engine ending: the terminating chunk waits for the event in flight, then follows it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    try event_stalled(&h, client_first, "<div id=\"c\">two</div>");
    // Ended while the event is sent: the chunk is queued behind it, and
    // written into the buffer the event is still sent from only after.
    h.server.live.end(h.server.connections, stream_of(&h, client_first), h.server.tick_count);
    const conn = connection_of(&h, client_first).?;
    try std.testing.expectEqual(.ending, conn.state);
    try std.testing.expect(conn.ending_chunk_pending);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.holds_count);
    // The client reads again, within the hold; partial sends included.
    h.io.stall_client(client_first, false);
    try wait_closed(&h, client_first);
    var buf: [8 * 1024]u8 = undefined;
    const chunks = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(chunks.ended);
    var expected_buf: [4 * 1024]u8 = undefined;
    const expected = events_of(&.{ "<div>sim</div>", "<div id=\"c\">two</div>" }, &expected_buf);
    try std.testing.expectEqualStrings(expected, chunks.data);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
}

test "engine ending: a client that reads nothing is cut when the hold ends" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for ([_]bool{ false, true }) |behind_event| {
        try engine_stream_open(&h, client_first, page_hex);
        const received_open = received(&h, client_first).len;
        // The chunk alone, or queued behind an event; either is not read.
        if (behind_event) {
            try event_stalled(&h, client_first, "<div id=\"c\">stalled</div>");
        } else {
            h.io.stall_client(client_first, true);
        }
        h.server.live.end(h.server.connections, stream_of(&h, client_first), h.server.tick_count);
        const conn = connection_of(&h, client_first).?;
        try std.testing.expectEqual(.ending, conn.state);
        try std.testing.expectEqual(behind_event, conn.ending_chunk_pending);
        try std.testing.expectEqual(@as(u32, 1), h.server.live.holds_count);
        const mark = marks.check("stream: its terminating chunk not sent in its hold");
        // Not before the hold's end.
        for (0..constants.live_refusal_hold_ticks - 1) |_| h.tick_all();
        try std.testing.expectEqual(.ending, connection_of(&h, client_first).?.state);
        try wait_closed(&h, client_first);
        try mark.expect_hit();
        try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
        // Nothing reached the client after its first event: cut, not ended.
        try std.testing.expectEqual(received_open, received(&h, client_first).len);
        var buf: [8 * 1024]u8 = undefined;
        try std.testing.expect(!(try chunks_of(received(&h, client_first), &buf)).ended);
        try std.testing.expectEqual(@as(u32, 0), h.io.pending_on(h.io.clients[client_first].fd));
    }
}

test "engine ending: the client leaves while ending: freed once, its hold released" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for ([_]bool{ false, true }) |sends_byte| {
        try engine_stream_open(&h, client_first, page_hex);
        h.io.stall_client(client_first, true);
        h.server.live.end(h.server.connections, stream_of(&h, client_first), h.server.tick_count);
        try std.testing.expectEqual(.ending, connection_of(&h, client_first).?.state);
        try std.testing.expectEqual(@as(u32, 1), h.server.live.holds_count);
        const used = h.server.connections_used;
        const fd = h.io.clients[client_first].fd;
        // A byte is read by the receive the connection keeps armed, while
        // its send waits: the receive's path, whatever order the kernel
        // gives back the two. A client that goes away fails both.
        const mark: ?marks.Mark = if (sends_byte)
            marks.check("stream: ended by the client while ending")
        else
            null;
        if (sends_byte) {
            h.io.inject_bytes(client_first, "G");
        } else {
            h.io.disconnect_client(client_first);
        }
        for (0..ticks_max) |_| {
            if (connection_of(&h, client_first) == null) break;
            h.tick_all();
        } else return error.TestUnexpectedResult;
        if (mark) |hit| try hit.expect_hit();
        try std.testing.expectEqual(used - 1, h.server.connections_used);
        try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
        try std.testing.expectEqual(@as(u32, 0), h.io.pending_on(fd));
        // Past the hold's end: nothing is cut or freed again.
        for (0..constants.live_refusal_hold_ticks + 2) |_| h.tick_all();
        try std.testing.expectEqual(used - 1, h.server.connections_used);
        try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
    }
}

// =====================================================================
// The engine's call of an operation with a Zig handler: its page is the
// list's one html item (`Answers.native_fits`, `Answers.native_write`).
// =====================================================================

const native_script = sidecar_harness.native_script;
const native_page_max = Server.Answers.native_page_max;

fn native_call(h: *TestHarness) !SimIO.HttpResponse {
    const calls_before = h.sidecar.calls_processed;
    const path = sidecar_harness.native_path;
    h.io.inject_post_with_headers(TestHarness.http_slot, path, "", call_headers);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    // A Zig handler's: the sidecar is asked nothing.
    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
    return response;
}

test "engine native: a Zig handler's page is one kissly event of one html item" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    const markup = try std.testing.allocator.alloc(u8, native_page_max);
    defer std.testing.allocator.free(markup);

    @memset(markup, 'p');
    // Its usual page, then one of one line at the engine's own limit.
    for ([_]usize{ 0, native_page_max }) |render_len| {
        native_script.render_len = render_len;
        const op_before = h.wal.?.op;
        const response = try native_call(&h);
        try response.expect_ok();
        try std.testing.expect(head_has(&h, "Content-Type: text/event-stream"));
        const page = if (render_len == 0) "<div>cancelled</div>" else markup;
        const items = [_]kissly.Item{html(page)};
        const event_buf = try std.testing.allocator.alloc(u8, kissly.event_size(&items));
        defer std.testing.allocator.free(event_buf);

        try std.testing.expectEqualStrings(event_of(event_buf, &items), response.body);
        try std.testing.expectEqual(op_before + 1, h.wal.?.op);
        h.prepare_next_request();
    }
}

test "engine native: a Zig handler's page over the engine's limit: saved, not shown" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    // One byte over the engine's limit, well within a Datastar page's and
    // a full page's: the warning names the engine's.
    comptime assert(native_page_max + 1 < http_response.page_max(.connection, true));
    native_script.render_len = native_page_max + 1;
    const op_before = h.wal.?.op;
    const mark = marks.check("render: the page of");
    const response = try native_call(&h);
    var expected_buf: [256]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        "the page of .{s} is {d} bytes, the limit is {d} for the engine's call",
        .{ @tagName(sidecar_harness.native_operation), native_page_max + 1, native_page_max },
    );
    const message = mark.message();
    if (std.mem.indexOf(u8, message, expected) == null) {
        std.debug.print("expected in the warning: {s}\nit was: {s}\n", .{ expected, message });
        return error.TestUnexpectedResult;
    }
    try mark.expect_hit();
    // The commit stands, the engine is told so; no page made up for it.
    try notice_expect(response.body, .saved_not_shown);
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    try std.testing.expect(std.mem.indexOf(u8, response.body, "ppp") == null);
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    h.prepare_next_request();

    // The server goes on serving.
    native_script.render_len = 0;
    const next = try native_call(&h);
    try next.expect_ok();
}

// =====================================================================
// The request deadline for a request that waits for a slot
// (`Server.request_deadline_check`, `waiting_expire`), and for one that
// holds a stream's place while it waits.
// =====================================================================

fn slots_handle_pending(h: *TestHarness) bool {
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage != .handle_pending) return false;
    }
    return true;
}

/// Every slot held by a read whose CALL the sidecar does not answer: the
/// server alone ticks.
fn slots_hold(h: *TestHarness) void {
    comptime assert(constants.pipeline_slots_max == 2);
    h.connect_http();
    h.io.connect_client(TestHarness.http_slot_b, TestHarness.http_listen_fd);
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(slots_handle_pending);
}

fn suspended_count(h: *const TestHarness) u32 {
    var count: u32 = 0;
    var next = h.server.suspended_head;
    while (next) |conn| : (next = conn.active_next) count += 1;
    return count;
}

/// Wait, the server alone, for the request on `client` to be suspended.
fn suspended_wait(h: *TestHarness, client: usize, count: u32) !*Connection {
    for (0..ticks_max) |_| {
        if (suspended_count(h) == count) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    const conn = connection_of(h, client) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.ready, conn.state);
    return conn;
}

test "request deadline: the engine's call waiting for a slot is told nothing was applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    slots_hold(&h);
    try client_connect_server(&h, client_first);
    var body_buf: [128]u8 = undefined;
    h.io.inject_post_with_headers(client_first, "/products", h.post_body(&body_buf), call_headers);
    const conn = try suspended_wait(&h, client_first, 1);
    // A wait this long cannot be reached by ticks alone: the slots'
    // CALLs are given up on sooner (5 s), and a freed slot takes it. Its
    // dispatch is moved back a deadline, as the concurrency tests do.
    // The next tick is the last before its deadline.
    conn.dispatched_tick = h.server.tick_count -% (constants.request_deadline_ticks - 2);
    h.tick_server();
    try std.testing.expectEqual(@as(u32, 1), suspended_count(&h));
    const calls = h.sidecar.calls_processed;
    const mark = marks.check("request deadline: waited");
    h.tick_server();
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 0), suspended_count(&h));
    for (0..ticks_max) |_| {
        if (h.io.clients[client_first].server_closed) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    const response = h.io.read_close_response(client_first) orelse
        return error.TestUnexpectedResult;
    try notice_expect(response.body, .nothing_applied);
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    // No slot: no reference.
    try std.testing.expect(std.mem.indexOf(u8, response.body, "Reference: ") == null);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
}

test "request deadline: a stream's request holding its place while it waits is told to retry" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    slots_hold(&h);
    // The engine's page stream and a Datastar stream: each takes its
    // place before the dispatch, and waits for a slot holding it.
    try client_connect_server(&h, client_first);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.io.inject_get_with_headers(client_first, collection_path, stream_headers(page_hex));
    const engine_conn = try suspended_wait(&h, client_first, 1);
    try client_connect_server(&h, client_first + 1);
    h.io.inject_get_datastar(client_first + 1, streams_tests.order_path);
    const datastar_conn = try suspended_wait(&h, client_first + 1, 2);
    try std.testing.expectEqual(@as(u32, 2), h.server.live.open_count());
    for ([_]*Connection{ engine_conn, datastar_conn }) |conn| {
        switch (h.server.live.place_of(h.server.connections, conn)) {
            .held => {},
            .none, .ended => return error.TestUnexpectedResult,
        }
        conn.dispatched_tick -%= constants.request_deadline_ticks;
    }
    const calls = h.sidecar.calls_processed;
    const mark = marks.check("request deadline: waited");
    h.tick_server();
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 0), suspended_count(&h));
    // Both places let go at once; neither request reached a sidecar.
    try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
    // The engine's: the retry, then the terminating chunk.
    for (0..ticks_max) |_| {
        if (h.io.clients[client_first].server_closed) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    var buf: [1024]u8 = undefined;
    const engine_chunks = try chunks_of(received(&h, client_first), &buf);
    try std.testing.expect(engine_chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, engine_chunks.data, "retry: "));
    try std.testing.expect(failure_page.notice_of(engine_chunks.data) == null);
    // Datastar's: the retry, held, never the terminating chunk.
    const datastar_chunks = try chunks_of(received(&h, client_first + 1), &buf);
    try std.testing.expect(!datastar_chunks.ended);
    try std.testing.expect(std.mem.startsWith(u8, datastar_chunks.data, "retry: "));
    for (0..ticks_max) |_| {
        if (h.server.live.holds_count == 0) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    try std.testing.expect(connection_of(&h, client_first) == null);
}

// =====================================================================
// HTTP/1.0: no chunked response, so no stream. The engine's call, and
// its stream's request, are each answered once, as a call is: one
// kissly event, and the connection closed
// (`StreamRenders.stream_open`, `http_1_0`).
// =====================================================================

test "engine HTTP/1.0: a call is answered with its one event, and the connection closed" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items_ordered);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    var body_buf: [128]u8 = undefined;
    const body = h.post_body(&body_buf);
    var request_buf: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "POST /products HTTP/1.0\r\n" ++
        call_headers ++ "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    h.io.inject_bytes(TestHarness.http_slot, request);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expect(h.io.clients[TestHarness.http_slot].server_closed);
    try std.testing.expect(head_has(&h, "Content-Type: text/event-stream"));
    try std.testing.expect(!head_has(&h, "Transfer-Encoding"));
    var event_buf: [1024]u8 = undefined;
    try std.testing.expectEqualStrings(event_of(&event_buf, &items_ordered), response.body);
    try std.testing.expectEqual(rows_before + 1, sidecar_harness.rows_count(&h));
}

/// The `retry` event the answer to a request that polls begins with
/// (`http.Request.polls`): its wait, and the answer after it.
const Polled = struct { retry_ms: u32, rest: []const u8 };

fn polled_of(body: []const u8) !Polled {
    const field = "retry: ";
    if (!std.mem.startsWith(u8, body, field)) return error.TestUnexpectedResult;
    const end = std.mem.indexOf(u8, body, "\n\n") orelse return error.TestUnexpectedResult;
    const retry_ms = try std.fmt.parseInt(u32, body[field.len..end], 10);
    // A refusal's wait (`Streams.retry_now`), never a loop.
    try std.testing.expect(retry_ms >= constants.live_retry_min_ms / 2);
    try std.testing.expect(retry_ms <= constants.live_retry_max_ms * 2);
    return .{ .retry_ms = retry_ms, .rest = body[end + "\n\n".len ..] };
}

const stream_request_1_0 = "GET " ++ collection_path ++ " HTTP/1.0\r\n" ++
    stream_headers(page_hex) ++ "\r\n";

test "engine HTTP/1.0: a stream's request takes no place; its one answer says when to ask again" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    h.io.inject_bytes(TestHarness.http_slot, stream_request_1_0);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expect(h.io.clients[TestHarness.http_slot].server_closed);
    try std.testing.expect(!head_has(&h, "Transfer-Encoding"));
    // The engine opens a stream that ended again: told to wait as long
    // as a refused stream is, it comes back as a slow poll, not a loop.
    const polled = try polled_of(response.body);
    var expected_buf: [1024]u8 = undefined;
    const expected = events_of(&.{"<div>sim</div>"}, &expected_buf);
    try std.testing.expectEqualStrings(expected, polled.rest);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
    try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
}

test "engine HTTP/1.0: a stream's request that fails is told when to ask again too" {
    // Each answer the engine is written, not the page alone: the
    // handler threw (a slot's failure), no sidecar is ready (answered
    // before a slot), and a cross-site refusal (before it is anyone's).
    const Case = enum { throws, no_sidecar, cross_site };
    for ([_]Case{ .throws, .no_sidecar, .cross_site }) |case| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        if (case != .no_sidecar) h.connect_sidecar();
        h.connect_http();
        h.sidecar.route_operation = project.live_operation_two_trips;
        h.sidecar.route_query_sql = "SELECT id, name FROM collections";
        h.sidecar.handle_fails = case == .throws;
        const request = if (case == .cross_site)
            "POST /products HTTP/1.0\r\n" ++ comptime stream_headers(page_hex) ++
                "Sec-Fetch-Site: cross-site\r\nContent-Length: 0\r\n\r\n"
        else
            stream_request_1_0;
        h.io.inject_bytes(TestHarness.http_slot, request);
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expect(h.io.clients[TestHarness.http_slot].server_closed);
        const polled = try polled_of(response.body);
        try notice_expect(polled.rest, switch (case) {
            .throws, .cross_site => .failed,
            .no_sidecar => .nothing_applied,
        });
        try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
    }
}

test "engine HTTP/1.0: a call that fails is told no wait" {
    // The retry is the poll's alone: a call is asked once, and its
    // answer begins with its event.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_http();
    const request = "GET " ++ collection_path ++ " HTTP/1.0\r\n" ++ call_headers ++ "\r\n";
    h.io.inject_bytes(TestHarness.http_slot, request);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    try notice_expect(response.body, .nothing_applied);
}

// =====================================================================
// A cross-site write with the engine's headers: refused before it is
// anyone's (`Failures.cross_site_refuse`), in the engine's form.
// =====================================================================

test "engine: a cross-site write is refused with the engine's notice, nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    const calls = h.sidecar.calls_processed;
    // A build that is not the server's, too: the site is checked first.
    for ([_][]const u8{ call_headers, "Kissly-Request: " ++ page_hex ++ " 1\r\n" }) |headers| {
        var headers_buf: [256]u8 = undefined;
        const cross = try std.fmt.bufPrint(
            &headers_buf,
            "{s}Sec-Fetch-Site: cross-site\r\n",
            .{headers},
        );
        var body_buf: [128]u8 = undefined;
        const mark = marks.check("cross-site write refused");
        const body = h.post_body(&body_buf);
        h.io.inject_post_with_headers(TestHarness.http_slot, "/products", body, cross);
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try std.testing.expect(head_has(&h, "Content-Type: text/event-stream"));
        try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
        try notice_expect(response.body, .failed);
        // Refused before a visitor is minted or a slot taken.
        try std.testing.expect(response.set_cookie == null);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "Reference: ") == null);
        try std.testing.expect(h.io.clients[TestHarness.http_slot].server_closed);
        h.prepare_next_request();
    }
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
}

test "engine: in development a cross-site write's notice names the cause and the headers" {
    // As the other clients' refusals do (`write_refused_development`):
    // the same section, in the notice's element.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.failures_on_page("tiger_web.db");
    h.connect_sidecar();
    h.connect_http();
    const calls = h.sidecar.calls_processed;
    const cross = call_headers ++ "Origin: https://other.example\r\n";
    var body_buf: [128]u8 = undefined;
    const body = h.post_body(&body_buf);
    h.io.inject_post_with_headers(TestHarness.http_slot, "/products", body, cross);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try notice_expect(response.body, .failed);
    try std.testing.expect(std.mem.startsWith(u8, response.body, "event: kissly\ndata: at "));
    // One event of one html line: the section is inside the element.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, response.body, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, response.body, "</pre></section></div>\n\n"));
    for ([_][]const u8{
        "This write was refused as cross-site (<code>",
        "Origin          https://other.example&#10;",
        "Sec-Fetch-Site  (not sent)",
    }) |part| {
        if (std.mem.indexOf(u8, response.body, part) == null) {
            std.debug.print("not found: {s}\nin: {s}\n", .{ part, response.body });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, response.body, "onclick") == null);
    try std.testing.expect(response.set_cookie == null);
    try std.testing.expectEqual(calls, h.sidecar.calls_processed);
}

// =====================================================================
// A whole document as an engine page's answer: not wrapped
// (`kissly.document_wraps`).
// =====================================================================

test "engine: a navigation whose markup is a whole document is sent unwrapped" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const markup_head = "\n  <!DOCTYPE html><html><head><title>t</title></head><body>";
    const markup_body = "<main id=\"m\">Sign in</main></body></html>";
    const items = [_]kissly.Item{
        html(markup_head),
        html(markup_body),
        .{ .kind = .signals, .bytes = "{\"message\":\"Saved\"}" },
    };
    try std.testing.expect(!kissly.document_wraps(&items));
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items);
    h.io.inject_get(TestHarness.http_slot, login_path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    var document_buf: [1024]u8 = undefined;
    const document_len = kissly.document_write(&document_buf, stamp_of(&items), false, &items);
    try std.testing.expectEqualStrings(document_buf[0..document_len], response.body);
    // The markup as sent, first; no element of the server's before it.
    try std.testing.expect(std.mem.startsWith(u8, response.body, markup_head ++ markup_body));
    try std.testing.expect(std.mem.indexOf(u8, response.body, "<script src=/kissly-") == null);
    try std.testing.expect(head_has(&h, kissly.policy_header));
}

// =====================================================================
// Bytes after an engine stream's request, read with it: a stream's
// client sends nothing more, so the connection is closed, unanswered,
// before a place is taken or a handler runs (`StreamRenders.stream_open`).
// =====================================================================

test "engine stream: bytes after its request end it before anything is sent" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Read together: the server reads a request and what follows it.
    h.io.recv_whole = true;
    try client_connect(&h, client_first);
    h.sidecar.route_operation = project.live_operation_two_trips;
    h.sidecar.route_query_sql = "SELECT id, name FROM collections";
    h.io.inject_get_with_headers(client_first, collection_path, stream_headers(page_hex));
    h.io.inject_bytes(client_first, "G");
    const mark = marks.check("stream: bytes after its request");
    try wait_closed(&h, client_first);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(usize, 0), received(&h, client_first).len);
    try std.testing.expectEqual(@as(u32, 0), h.server.live.open_count());
    try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
    try std.testing.expect(h.pipeline_idle());
    // The server goes on: the same request alone opens its stream.
    h.io.recv_whole = false;
    try engine_stream_open(&h, client_first + 1, page_hex);
}

test "engine stream: bytes after a refused request end it before anything is sent" {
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
    h.io.recv_whole = true;
    try client_connect(&h, refused);
    h.io.inject_get_with_headers(refused, collection_path, stream_headers(page_hex));
    h.io.inject_bytes(refused, "G");
    const mark = marks.check("stream: bytes after its request");
    try wait_closed(&h, refused);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(usize, 0), received(&h, refused).len);
    try std.testing.expectEqual(@as(u32, pages.len), h.server.live.open_count());
    try std.testing.expectEqual(@as(u32, 0), h.server.live.holds_count);
}

test "engine stream: a replacement with bytes after its request leaves the old one drawing" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try engine_stream_open(&h, client_first, page_hex);
    // Read together: the server reads the request and what follows it.
    h.io.recv_whole = true;
    try replacement_send(&h, client_first + 1);
    h.io.inject_bytes(client_first + 1, "G");
    const mark = marks.check("stream: bytes after its request");
    try wait_closed(&h, client_first + 1);
    try mark.expect_hit();
    h.io.recv_whole = false;
    try std.testing.expectEqual(@as(usize, 0), received(&h, client_first + 1).len);
    try std.testing.expectEqual(@as(u32, 1), h.server.live.open_count());
    try expect_old_drawing(&h, client_first);
}

// =====================================================================
// A request that asks the connection closed (HTTP/1.1 with
// `Connection: close`, or HTTP/1.0 without `Connection: keep-alive`)
// is answered with `Connection: close`, and the connection is closed
// after it. One that does not is kept.
// =====================================================================

const CloseCase = enum { page, engine_document, engine_call, failure };
const close_versions = [_][]const u8{ "HTTP/1.1\r\nConnection: close", "HTTP/1.0" };

/// Send `case` asked closed by `version`, or kept alive when `version`
/// is plain HTTP/1.1, and return its head and body; `closed`: whether
/// the server closed the connection after it.
fn close_case_run(
    h: *TestHarness,
    comptime case: CloseCase,
    comptime version: []const u8,
) !struct { response: SimIO.HttpResponse, closed: bool } {
    h.connect_sidecar();
    h.connect_http();
    var body_buf: [128]u8 = undefined;
    const body = h.post_body(&body_buf);
    var request_buf: [1024]u8 = undefined;
    const request = switch (case) {
        .engine_document => "GET " ++ login_path ++ " " ++ version ++ "\r\n\r\n",
        .page, .failure => try std.fmt.bufPrint(&request_buf, "POST /products " ++ version ++
            "\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }),
        .engine_call => try std.fmt.bufPrint(&request_buf, "POST /products " ++ version ++
            "\r\n" ++ call_headers ++ "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }),
    };
    if (case == .failure) h.sidecar.handle_fails = true;
    h.io.inject_bytes(TestHarness.http_slot, request);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    for (0..64) |_| h.tick_all();
    switch (case) {
        .page => try std.testing.expect(response.failure() == null),
        .engine_document => try std.testing.expect(
            std.mem.indexOf(u8, response.body, "kissly-answer") != null,
        ),
        .engine_call => try std.testing.expect(std.mem.startsWith(u8, response.body, "event: ")),
        .failure => try std.testing.expect(response.failure() != null),
    }
    return .{ .response = response, .closed = h.io.clients[TestHarness.http_slot].server_closed };
}

fn close_asked_check(comptime case: CloseCase, comptime version: []const u8) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const result = try close_case_run(&h, case, version);
    try std.testing.expect(head_has(&h, "\r\nConnection: close\r\n"));
    try std.testing.expect(!head_has(&h, "keep-alive"));
    try std.testing.expect(result.closed);
}

fn close_not_asked_check(comptime case: CloseCase) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const result = try close_case_run(&h, case, "HTTP/1.1");
    // A full page and a document are kept; an event and the failure
    // page close, as before.
    const kept = case == .page or case == .engine_document;
    try std.testing.expectEqual(kept, head_has(&h, "\r\nConnection: keep-alive\r\n"));
    try std.testing.expectEqual(!kept, head_has(&h, "\r\nConnection: close\r\n"));
    try std.testing.expectEqual(!kept, result.closed);
}

test "connection: a request that asks its connection closed is answered so, and closed" {
    // Each case in a function of its own: a harness is too large for
    // several in one frame.
    inline for (comptime std.enums.values(CloseCase)) |case| {
        inline for (close_versions) |version| try close_asked_check(case, version);
    }
}

test "connection: a request that asks nothing of HTTP/1.1 keeps its connection for a page" {
    inline for (comptime std.enums.values(CloseCase)) |case| try close_not_asked_check(case);
}

test "connection: HTTP/1.0 asking keep-alive keeps its connection for a page" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const result = try close_case_run(&h, .page, "HTTP/1.0\r\nConnection: keep-alive");
    try std.testing.expect(head_has(&h, "\r\nConnection: keep-alive\r\n"));
    try std.testing.expect(!result.closed);
}

/// Protocol 23: a list that places beside, and removes, elements its
/// selectors name.
const items_placed = [_]kissly.Item{
    .{ .kind = .append, .bytes = "#list\n<li id=\"r3\">three\nlines</li>" },
    .{ .kind = .signals, .bytes = "{\"count\":3}" },
    .{ .kind = .remove, .bytes = "#row-1" },
    .{ .kind = .before, .bytes = "ul > li:first-child\n" },
};

test "engine: a call's placements and removal are its event's, in the list's order" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    h.sidecar.items = list_encode(&list_buf, &items_placed);
    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    call_post(&h);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    var event_buf: [1024]u8 = undefined;
    const event = event_of(&event_buf, &items_placed);
    try std.testing.expectEqualStrings(event, response.body);
    for ([_][]const u8{
        "data: append #list\ndata: + <li id=\"r3\">three\ndata: + lines</li>\n",
        "data: remove #row-1\n",
        "data: before ul > li:first-child\ndata: +\n",
    }) |part| try std.testing.expect(std.mem.indexOf(u8, response.body, part) != null);
    try std.testing.expectEqual(rows_before + 1, sidecar_harness.rows_count(&h));
}

test "engine: a navigation's answer that places or removes fails, nothing applied" {
    // A navigation's document is the page whole: there is no page yet to
    // place into. The engine's page and one that is no engine's alike;
    // the second as for any item that is not html.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    const items = [_]kissly.Item{ html("<main id=\"m\">Sign in</main>"), items_placed[2] };
    h.sidecar.items = list_encode(&list_buf, &items);
    const mark = marks.check("placements or removals to a navigation");
    h.io.inject_get(TestHarness.http_slot, login_path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try response.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "needs its script") == null);
    const found = h.failure_find(response.reference().?) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        @intFromEnum(failure_record.Cause.items_unplaceable),
        found.header.cause,
    );
    h.prepare_next_request();

    h.sidecar.write_sql = row_insert;
    const rows_before = sidecar_harness.rows_count(&h);
    h.inject_post();
    const plain = h.wait_response() orelse return error.TestUnexpectedResult;
    try plain.expect_failure(.failed);
    try std.testing.expectEqual(rows_before, sidecar_harness.rows_count(&h));
    const undelivered = h.failure_find(plain.reference().?) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        @intFromEnum(failure_record.Cause.items_undeliverable),
        undelivered.header.cause,
    );
}

test "engine: a placement's or a removal's selector out of the protocol is a violation" {
    const cases = [_]struct { kind: protocol.ItemKind, bytes: []const u8, mark: []const u8 }{
        .{ .kind = .append, .bytes = "#list", .mark = "not ended by a line feed" },
        .{ .kind = .after, .bytes = "\n<b>x</b>", .mark = "its selector is empty" },
        .{ .kind = .remove, .bytes = "", .mark = "its selector is empty" },
        .{ .kind = .remove, .bytes = "#a\n", .mark = "holds a control byte" },
        .{ .kind = .prepend, .bytes = "#a\t#b\nx", .mark = "not ended by a line feed" },
        .{
            .kind = .remove,
            .bytes = "a" ** (protocol.selector_max + 1),
            .mark = "over selector_max",
        },
        .{ .kind = .before, .bytes = "#a\n<b>\x01</b>", .mark = "holds byte 0x01" },
    };
    for (cases) |case| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        h.connect_sidecar();
        h.connect_http();
        var list_buf: [512]u8 = undefined;
        const items = [_]kissly.Item{.{ .kind = case.kind, .bytes = case.bytes }};
        h.sidecar.items = list_encode(&list_buf, &items);
        const mark = marks.check("handle RESULT refused: item");
        call_post(&h);
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, mark.message(), case.mark) != null);
        try mark.expect_hit();
        try std.testing.expect(response.body.len > 0);
    }
    // At the limit, taken.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var list_buf: [512]u8 = undefined;
    const items = [_]kissly.Item{.{ .kind = .remove, .bytes = "a" ** protocol.selector_max }};
    h.sidecar.items = list_encode(&list_buf, &items);
    call_post(&h);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
}
