//! Sidecar simulation tests: a handle answer. What it may write, its
//! limits, and its page, large pages from the response pool included.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const stdx = @import("stdx");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const sidecar_dispatch = @import("framework/sidecar_dispatch.zig");
const PRNG = @import("stdx").PRNG;
const marks = @import("framework/marks.zig");
const failure_record = @import("framework/failure_record.zig");
const App = @import("app.zig");
const http = @import("framework/http.zig");
const http_response = @import("framework/http_response.zig");
const two_trips_path = sidecar_harness.two_trips_path;
const Server = sidecar_harness.Server;
const constants = @import("framework/constants.zig");
const worker_name = sidecar_harness.worker_name;
const TestHarness = sidecar_harness.TestHarness;
const Answer = sidecar_harness.Answer;
const row_email = sidecar_harness.row_email;
const rows_holding = sidecar_harness.rows_holding;
const rows_count = sidecar_harness.rows_count;
const answer_with_inserts = sidecar_harness.answer_with_inserts;
const expect_rows_inserted = sidecar_harness.expect_rows_inserted;
const expect_call_page = sidecar_harness.expect_call_page;
const failures_counted = sidecar_harness.failures_counted;
const expect_failures_counted = sidecar_harness.expect_failures_counted;

test "sidecar: a write that fails rolls the request back and fails it" {
    // A handler returned two writes and a worker dispatch. The second
    // write breaks a constraint. Nothing of the request may remain: not
    // the first write, not a WAL entry, not the dispatch. And the
    // handler's page, rendered as if all of it had happened, is not
    // served.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    const row_new = "INSERT INTO login_codes (email, code, expires_at) VALUES ('c', 'd', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_new;
    h.sidecar.write_sql_second = row_taken;
    h.sidecar.dispatch_worker_name = worker_name;
    const wal_op_before = h.wal.?.op;

    const mark = marks.check("handler write failed");
    const failures_before = failures_counted(&h);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    try resp.expect_failure(.failed);
    try expect_failures_counted(&h, failures_before, .requests, .failed, 1);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    // The database refused it, not the protocol: the sidecar stays.
    try std.testing.expect(h.server.sidecar_any_ready());

    // The first write was rolled back: its row can still be inserted.
    try std.testing.expect(h.storage.execute(row_new, .{}));
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes WHERE email = 'c';", .{}));
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    // And the worker is never called, however long the server runs.
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // The request gave its turn back: the next mutation is served and
    // its write is applied.
    h.sidecar.write_sql_second = null;
    h.sidecar.dispatch_worker_name = null;
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    try std.testing.expect(!h.storage.execute(row_new, .{}));
    try std.testing.expectEqual(wal_op_before + 1, h.wal.?.op);

    // Nothing of the failed request is in the log either: a restart
    // finds no dispatch to run.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "sidecar: a request's tables are marked after its commit; one rolled back marks none" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    const row_new = "INSERT INTO login_codes (email, code, expires_at) VALUES ('c', 'd', 1);";
    // Written outside a transaction, and the schema: marked at a tick.
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.tick_all();
    const login_codes = @ctz(h.storage.table_names.bit("login_codes"));
    const counter = h.storage.commits.counter;
    try std.testing.expectEqual(counter, h.storage.commits.written_at[login_codes]);

    // The second write breaks a constraint: the first is rolled back.
    h.sidecar.write_sql = row_new;
    h.sidecar.write_sql_second = row_taken;
    h.inject_post();
    const failed = h.wait_response() orelse return error.TestUnexpectedResult;
    try failed.expect_failure(.failed);
    h.tick_all();
    try std.testing.expectEqual(counter, h.storage.commits.counter);

    h.sidecar.write_sql_second = null;
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(counter + 1, h.storage.commits.counter);
    try std.testing.expectEqual(counter + 1, h.storage.commits.written_at[login_codes]);
    // The server's own commit is not a change from outside.
    h.tick_all();
    try std.testing.expectEqual(counter + 1, h.storage.commits.counter);
}

test "1-RT: the combined CALL carries the request's method and path" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The handler's `route` decides what the handler sees, so the
    // sidecar needs the request it would have been given on 2-RT:
    // method, path and query string, unchanged.
    const path = "/products/aabbccdd11223344aabbccdd11223344?tab=stock";
    h.io.inject_put(TestHarness.http_slot, path, "{\"name\":\"Widget\"}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();

    // One round trip.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    const seen = h.sidecar.route_seen orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(http.Method.put, seen.method);
    try std.testing.expectEqualStrings(path, seen.path());

    // And what the server gave its own query, so that the sidecar can
    // refuse the rows if `route` returns a different id: one query,
    // one text parameter, the id from the path.
    const params_expected = [_]u8{ 1, 1, @intFromEnum(protocol.TypeTag.text), 0, 32 } ++
        "aabbccdd11223344aabbccdd11223344";
    try std.testing.expectEqualSlices(u8, params_expected, seen.params());
}

// =====================================================================
// The handle answer's limits: one budget of `Server.handle_answer_max`
// bytes for status, writes, dispatches and page; at most
// `protocol.writes_max` writes, of SQL at most `protocol.sql_max`
// bytes; a page that fits its response. Over a limit, or cut short,
// the RESULT is refused whole: nothing of it is applied.
// =====================================================================

/// Send `answer` for a POST and expect it refused with the failure page
/// for `outcome`, with the warning that names `mark_text`, nothing of it
/// applied, and the server serving the next request.
/// Why `expect_answer_refused`'s answer is refused: it breaks the
/// protocol (the failure page, `.failed`, and the sidecar's connection
/// closed), or the server lacks room now (`.nothing_applied`).
/// Why an answer is refused: it breaks the protocol (the sidecar's
/// connection is closed), the server lacks room now, or the request's
/// own budget does not fit what the SDK allowed (the render's failure).
const Refusal = enum { violation, nothing_applied, failed };

fn expect_answer_refused(
    h: *TestHarness,
    answer: []const u8,
    comptime mark_text: []const u8,
    refusal: Refusal,
) !void {
    const rows_before = rows_count(h);
    const failures_before = failures_counted(h);
    h.sidecar.handle_result_data = answer;
    const mark = marks.check(mark_text);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(switch (refusal) {
        .violation, .failed => .failed,
        .nothing_applied => .nothing_applied,
    });
    // Counted by why: the page says only "failed" or "nothing applied".
    try expect_failures_counted(h, failures_before, .requests, switch (refusal) {
        .violation => .violation,
        .nothing_applied => .no_room,
        .failed => .failed,
    }, 1);
    try std.testing.expectEqual(rows_before, rows_count(h));
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    // A violation closes the sidecar's connection; what the server
    // lacks for now does not.
    try std.testing.expectEqual(refusal != .violation, h.server.sidecar_any_ready());

    h.sidecar.handle_result_data = null;
    if (refusal == .violation) h.sidecar_replace_closed();
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    h.prepare_next_request();
}

test "handle answer: writes of more than 64 KiB commit whole" {
    // 16-bit offsets stopped the server at a writes section over 65,535.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const code_lens = [_]usize{3_500} ** 20;
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    try std.testing.expect(answer.len - Answer.header_len(20) > std.math.maxInt(u16));
    answer.int(u8, 0); // dispatch_count
    answer.page_bytes("<div>sim</div>");

    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqualStrings("<div>sim</div>", resp.body);
    try expect_rows_inserted(&h, &code_lens);
}

test "handle answer: more writes than the limit are refused, the limit is applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const over = [_]usize{8} ** (protocol.writes_max + 1);
    var answer_over = try answer_with_inserts(over.len, &over);
    defer answer_over.deinit();

    answer_over.int(u8, 0);

    answer_over.page_bytes("");
    try expect_answer_refused(
        &h,
        answer_over.data(),
        "returned {d} writes, the limit is",
        .violation,
    );

    const at = [_]usize{8} ** protocol.writes_max;
    var answer_at = try answer_with_inserts(at.len, &at);
    defer answer_at.deinit();

    answer_at.int(u8, 0);

    answer_at.page_bytes("");
    h.sidecar.handle_result_data = answer_at.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try expect_rows_inserted(&h, &at);
}

test "handle answer: a write cut short is refused, and the server keeps running" {
    // One write counted, its rows unstated, none carried:
    // [status_len 0][session][keep][1][rows: unstated, 0][dispatches 0].
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try expect_answer_refused(
        &h,
        &.{ 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 },
        "write {d} of {d} from .{s} is cut short",
        .violation,
    );
}

test "handle answer: an answer that ends after its writes, with no dispatch count, is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const code_lens = [_]usize{8};
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    try expect_answer_refused(&h, answer.data(), "ends before its dispatch count", .violation);
}

test "handle answer: SQL over the limit is refused; SQL at the limit is applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var email_buf: [8]u8 = undefined;
    const email = row_email(&email_buf, 0);
    // The insert, padded with spaces to the length wanted.
    var sql_buf: [protocol.sql_max + 1]u8 = undefined;
    @memset(&sql_buf, ' ');
    stdx.copy_disjoint(.exact, u8, sql_buf[0..Answer.insert_sql.len], Answer.insert_sql);

    var answer_over = try Answer.init(1);
    defer answer_over.deinit();

    answer_over.write(sql_buf[0 .. protocol.sql_max + 1], &.{ email, "code" });
    answer_over.int(u8, 0);
    answer_over.page_bytes("");
    try expect_answer_refused(
        &h,
        answer_over.data(),
        "has SQL of {d} bytes, the limit is",
        .violation,
    );

    var answer_at = try Answer.init(1);
    defer answer_at.deinit();

    answer_at.write(sql_buf[0..protocol.sql_max], &.{ email, "code" });
    answer_at.int(u8, 0);
    answer_at.page_bytes("");
    h.sidecar.handle_result_data = answer_at.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, email, "code"));
}

test "handle answer: a write with no SQL is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var answer = try Answer.init(1);
    defer answer.deinit();

    answer.write("", &.{});
    answer.int(u8, 0);
    try expect_answer_refused(
        &h,
        answer.data(),
        "write {d} of {d} from .{s} has no SQL",
        .violation,
    );
}

/// The most bytes of page a response carries, worked out here and not
/// taken from the server's constants, so these tests check it: the send
/// buffer (65,536) less the full page's header reserve (512), or less
/// the event stream's headers with room for a cookie (352) and the
/// framing of an event of one line (102).
const page_max_full = 65_536 - 512;
const page_max_call = 65_536 - 352 - 102;

/// A POST whose answer inserts the row of `email` and renders a page of
/// `page_len`.
fn answer_with_page(email: []const u8, page_len: usize) !Answer {
    var answer = try Answer.init(1);
    answer.write(Answer.insert_sql, &.{ email, "code" });
    answer.int(u8, 0);
    answer.page(page_len);
    return answer;
}

test "handle answer: a page one byte over the SDK's limit breaks the protocol" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Over the SDK's `page_max`: no correct sidecar sends it, whatever
    // the form's own budget (a full page's is larger).
    comptime assert(page_sdk_max + 1 <= page_large_max_full);
    var page_over = try answer_with_page("a", page_sdk_max + 1);
    defer page_over.deinit();

    try expect_answer_refused(
        &h,
        page_over.data(),
        "the page of .{s} is {d} bytes, the limit",
        .violation,
    );
    try std.testing.expectEqual(@as(i64, 0), rows_holding(&h, "a", "code"));
    try std.testing.expectEqual(pool_count, pool_free(&h));
}

test "handle answer: a page at the response's limit is delivered whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const page_max = page_max_full;
    var answer = try answer_with_page("a", page_max);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqualSlices(u8, answer.data()[answer.len - page_max ..], resp.body);
    try std.testing.expectEqual(@as(i64, 1), rows_count(&h));
    h.prepare_next_request();

    // The engine's call: the page, in one event, every byte.
    var call = try answer_with_page("b", page_max_call);
    defer call.deinit();

    h.sidecar.handle_result_data = call.data();
    h.inject_post_call();
    const resp_call = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_call.expect_ok();
    try expect_call_page(resp_call.body, call.data()[call.len - page_max_call ..]);
    try std.testing.expectEqual(@as(i64, 2), rows_count(&h));
}

/// A POST whose answer inserts the row of `email` and renders `page`.
fn answer_with_page_bytes(email: []const u8, page: []const u8) !Answer {
    var answer = try Answer.init(1);
    answer.write(Answer.insert_sql, &.{ email, "code" });
    answer.int(u8, 0);
    answer.page_bytes(page);
    return answer;
}

test "call: a page of many lines arrives with every line" {
    // Each line of the page is a data line of its own: the browser
    // keeps only data lines, so a page behind one prefix would arrive
    // cut to its first line. Line breaks of every kind, an empty line,
    // a line that begins with `data:`, a final line break.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const page = "<ul id=\"list\">\n  <li>one</li>\r\n  <li>two</li>\r" ++
        "data: at 0\n\n</ul>\n";
    var answer = try answer_with_page_bytes("a", page);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    h.inject_post_call();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try expect_call_page(resp.body, page);
    try std.testing.expectEqual(@as(usize, 7), std.mem.count(u8, resp.body, "\ndata: ") - 1);
    try std.testing.expectEqual(@as(i64, 1), rows_count(&h));
}

test "call: a page of only line breaks fits by its size once encoded" {
    // The worst case: each byte a line, 8 bytes in the event
    // (`kissly.event_size`). 8,135 fit a connection's buffer; one more
    // borrows a large buffer; 16,327 fit that; one more is
    // refused whole, nothing applied, though it is far under the
    // budget of a page of one line.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const breaks = try std.testing.allocator.alloc(u8, 16_328);
    defer std.testing.allocator.free(breaks);

    @memset(breaks, '\n');

    const emails = [_][]const u8{ "a", "b", "c" };
    for ([_]usize{ 8_135, 8_136, 16_327 }, emails) |page_len, email| {
        var answer = try answer_with_page_bytes(email, breaks[0..page_len]);
        defer answer.deinit();

        h.sidecar.handle_result_data = answer.data();
        h.inject_post_call();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        h.sidecar.handle_result_data = null;
        try resp.expect_ok();
        try expect_call_page(resp.body, breaks[0..page_len]);
        try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, email, "code"));
        h.prepare_next_request();
        try std.testing.expectEqual(pool_count, pool_free(&h));
    }

    var over = try answer_with_page_bytes("d", breaks);
    defer over.deinit();

    h.sidecar.handle_result_data = over.data();
    const mark = marks.check("of .{s} is {d} bytes, the limit is {d}{s}");
    h.inject_post_call();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure_notice(.failed);
    try std.testing.expectEqual(@as(i64, 0), rows_holding(&h, "d", "code"));
    try std.testing.expectEqual(pool_count, pool_free(&h));
}

// =====================================================================
// Large pages: a page over a connection's own send buffer borrows a
// 128 KiB buffer from the pool allocated at startup
// (`response_pool.zig`). Reserved when the RESULT is read, before any
// write is applied; held by the connection until its send ends; free
// again after every way a response can end.
// =====================================================================

/// The most page a response from a large buffer (131,072) carries,
/// worked out here as `page_max_full` is: less the header reserve, or
/// less the event stream's headers and the framing of one event.
const page_large_max_full = 131_072 - 512;
const page_large_max_call = 131_072 - 352 - 102;
/// The SDK's `page_max`: the least of every form's budget, the engine's
/// live document's (131,072 less the header reserve and the document's
/// wrapping with its answer script, 240). Over it, a sidecar broke the
/// protocol; within it, a page of one line fits every form.
const page_sdk_max = 131_072 - 512 - 240;

comptime {
    assert(page_sdk_max == http_response.answer_page_max);
    assert(page_sdk_max < page_large_max_full);
    assert(page_sdk_max < page_large_max_call);
}

/// The sidecar-sim build's count (`build.zig`): small, so that a test
/// holds every buffer with that many clients.
const pool_count = constants.response_large_buffers_max;

comptime {
    assert(pool_count == 2);
}

fn pool_free(h: *TestHarness) u8 {
    return h.server.response_pool.free_count();
}

/// A POST whose answer inserts `email`'s row and renders a page of
/// `page_len`, answered whole, the row written, and every large buffer
/// free once the connection is idle again.
fn expect_page_delivered(
    h: *TestHarness,
    email: []const u8,
    page_len: usize,
    call: bool,
) !void {
    var answer = try answer_with_page(email, page_len);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    if (call) h.inject_post_call() else h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.handle_result_data = null;
    try resp.expect_ok();
    const page = answer.data()[answer.len - page_len ..];
    if (call) {
        try expect_call_page(resp.body, page);
    } else {
        try std.testing.expectEqualSlices(u8, page, resp.body);
    }
    try std.testing.expectEqual(@as(i64, 1), rows_holding(h, email, "code"));
    h.prepare_next_request();
    try std.testing.expectEqual(pool_count, pool_free(h));
}

/// Every send would block at first, then takes a random part.
fn sends_partial(h: *TestHarness) void {
    h.io.send_now_fault_probability = PRNG.ratio(1, 1);
}

test "large page: a page of 100 KB is delivered byte for byte, to a navigation and a call" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_page_delivered(&h, "a", 100_000, false);
    try expect_page_delivered(&h, "b", 100_000, true);
    sends_partial(&h);
    try expect_page_delivered(&h, "c", 100_000, false);
    try expect_page_delivered(&h, "d", 100_000, true);
}

/// A page at the SDK's limit is delivered whole, to a navigation
/// and a call; one byte over broke the protocol, its row not written.
fn expect_large_budgets(h: *TestHarness, emails: *const [4][]const u8) !void {
    try expect_page_delivered(h, emails[0], page_sdk_max, false);
    try expect_page_delivered(h, emails[1], page_sdk_max, true);

    var over = try answer_with_page(emails[2], page_sdk_max + 1);
    defer over.deinit();

    try expect_answer_refused(
        h,
        over.data(),
        "the page of .{s} is {d} bytes, the limit",
        .violation,
    );
    try std.testing.expectEqual(@as(i64, 0), rows_holding(h, emails[2], "code"));

    var call_over = try answer_with_page(emails[3], page_sdk_max + 1);
    defer call_over.deinit();

    h.sidecar.handle_result_data = call_over.data();
    const mark = marks.check("the page of .{s} is {d} bytes, the limit");
    h.inject_post_call();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.handle_result_data = null;
    try mark.expect_hit();
    // Over the SDK's `page_max`: the sidecar broke the protocol.
    try resp.expect_failure_notice(.failed);
    try std.testing.expectEqual(@as(i64, 0), rows_holding(h, emails[3], "code"));
    try std.testing.expect(!h.server.sidecar_any_ready());
    h.sidecar_replace_closed();
    h.prepare_next_request();
    try std.testing.expectEqual(pool_count, pool_free(h));
}

test "large page: at the SDK's limit delivered, one byte over refused, whole or in parts" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_large_budgets(&h, &.{ "a", "b", "c", "d" });
    sends_partial(&h);
    try expect_large_budgets(&h, &.{ "e", "f", "g", "h" });
}

test "large page: a large response, then an ordinary one, on the same connection" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const fd = h.io.clients[TestHarness.http_slot].fd;
    try expect_page_delivered(&h, "a", 100_000, false);
    try expect_page_delivered(&h, "b", 1_000, false);
    try expect_page_delivered(&h, "c", 100_000, false);
    // Kept alive: one connection served all three.
    try std.testing.expectEqual(fd, h.io.clients[TestHarness.http_slot].fd);
}

/// Clients beyond the harness's own (`http_slot`, `http_slot_b`, the
/// two sidecars): one per large buffer, and one more.
const stalled_clients = [_]usize{ 4, 5, 6 };

comptime {
    assert(stalled_clients.len == pool_count + 1);
}

fn tick_until(
    h: *TestHarness,
    context: anytype,
    comptime done: fn (*TestHarness, @TypeOf(context)) bool,
) void {
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (done(h, context)) return;
    }
    @panic("tick_until: condition not reached");
}

fn client_accepted(h: *TestHarness, client: usize) bool {
    return h.io.clients[client].accepted;
}

/// No request is in flight, and `free` buffers are free.
fn response_sending(h: *TestHarness, free: u8) bool {
    return pool_free(h) == free and h.pipeline_idle();
}

const Unread = struct { client: usize, free: u8 };

/// The client's response is with its connection, being sent, and
/// `free` buffers are free.
fn unread_sending(h: *TestHarness, unread: Unread) bool {
    const fd = h.io.clients[unread.client].fd;
    for (h.server.connections) |*conn| {
        if (conn.fd == fd and conn.state == .sending) return response_sending(h, unread.free);
    }
    return false;
}

/// A client that connects, sends a POST answered with `answer`, and
/// does not read: its connection holds the response, and the buffer it
/// borrowed if it did.
fn post_unread(h: *TestHarness, client: usize, answer: *const Answer, free_after: u8) void {
    h.io.connect_client(client, TestHarness.http_listen_fd);
    tick_until(h, client, client_accepted);
    h.io.stall_client(client, true);
    h.sidecar.handle_result_data = answer.data();
    var body_buf: [128]u8 = undefined;
    h.io.inject_post(client, "/products", h.post_body(&body_buf));
    tick_until(h, Unread{ .client = client, .free = free_after }, unread_sending);
    h.sidecar.handle_result_data = null;
}

test "large page: a page that fits a connection's buffer borrows nothing, one more byte does" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    var fits = try answer_with_page("a", page_max_full);
    defer fits.deinit();

    var over = try answer_with_page("b", page_max_full + 1);
    defer over.deinit();

    post_unread(&h, stalled_clients[0], &fits, pool_count);
    post_unread(&h, stalled_clients[1], &over, pool_count - 1);
    h.io.disconnect_client(stalled_clients[1]);
    tick_until(&h, pool_count, response_sending);
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "a", "code"));
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "b", "code"));
}

/// Every large buffer held by a client that does not read, then one
/// each way a response ends.
fn pool_hold_all(h: *TestHarness, answers: []Answer) !void {
    assert(answers.len == pool_count);
    for (answers, 0..) |*answer, index| {
        post_unread(h, stalled_clients[index], answer, @intCast(pool_count - index - 1));
    }
    try std.testing.expectEqual(@as(u8, 0), pool_free(h));
}

fn answers_large(buf: *[pool_count]Answer, emails: *const [pool_count][]const u8) ![]Answer {
    for (buf, emails) |*answer, email| answer.* = try answer_with_page(email, 100_000);
    return buf;
}

test "large page: with every buffer held, a large page is refused and an ordinary one served" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var answers_buf: [pool_count]Answer = undefined;
    const answers = try answers_large(&answers_buf, &.{ "a", "b" });
    defer for (answers) |*answer| answer.deinit();

    try pool_hold_all(&h, answers);

    // The next large page: refused before its write is applied, and the
    // ordinary page after it served (`expect_answer_refused`).
    var refused = try answer_with_page("x", 100_000);
    defer refused.deinit();

    try expect_answer_refused(
        &h,
        refused.data(),
        "large response buffers are in use",
        .nothing_applied,
    );
    try std.testing.expectEqual(@as(i64, 0), rows_holding(&h, "x", "code"));
    try std.testing.expectEqual(@as(u8, 0), pool_free(&h));

    // The clients finish: one reads its response to the end, the other
    // goes away in the middle of it. Each buffer is free again.
    h.io.stall_client(stalled_clients[0], false);
    tick_until(&h, @as(u8, 1), response_sending);
    h.io.disconnect_client(stalled_clients[1]);
    tick_until(&h, pool_count, response_sending);
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "a", "code"));
    try std.testing.expectEqual(@as(i64, 1), rows_holding(&h, "b", "code"));
}

test "large page: a send error frees the buffer" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    var answers_buf: [pool_count]Answer = undefined;
    const answers = try answers_large(&answers_buf, &.{ "a", "b" });
    defer for (answers) |*answer| answer.deinit();

    try pool_hold_all(&h, answers);
    // The sends waiting on the clients fail: a connection the kernel
    // gave up on (its TCP_USER_TIMEOUT, 90 s without the client taking
    // any of the response, `io.zig` `set_tcp_options`) ends the same
    // way, in a send that fails (`docs/internal/finding-stalled-reader.md`).
    const mark = marks.check("send: error");
    h.io.send_fault_probability = PRNG.ratio(1, 1);
    tick_until(&h, pool_count, response_sending);
    h.io.send_fault_probability = PRNG.Ratio.zero();
    try mark.expect_hit();
}

test "large page: a request that fails after its buffer is reserved frees it" {
    // The RESULT is accepted and a buffer reserved for its page; then
    // its write breaks a constraint. The slot gives the buffer back.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'x', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    var answer = try answer_with_page("a", 100_000);
    defer answer.deinit();

    h.sidecar.handle_result_data = answer.data();
    const mark = marks.check("handler write failed");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.handle_result_data = null;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(pool_count, pool_free(&h));
    h.prepare_next_request();
    try expect_page_delivered(&h, "b", 100_000, false);
}

/// Pages for the random test: under, at and over each budget. Every
/// answer writes nothing, so any order of them commits, but for the
/// last, whose row is there from the start: its write always fails,
/// after its buffer is reserved.
const random_page_lens = [_]usize{
    10,
    page_max_call,
    page_max_full + 1,
    100_000,
    page_sdk_max,
    page_sdk_max + 1,
    page_large_max_full,
    page_large_max_full + 1,
    100_000,
};

fn answer_page_only(page_len: usize) !Answer {
    var answer = try Answer.init(0);
    answer.int(u8, 0);
    answer.page(page_len);
    return answer;
}

/// What the random test's clients do: `random_clients` of them.
const random_clients = [_]usize{ TestHarness.http_slot, TestHarness.http_slot_b, 4, 5, 6 };

/// A client's connection on the server, if it has one.
fn client_connection_state(h: *TestHarness, client: usize) ?@TypeOf(h.server.connections[0].state) {
    const sim_client = &h.io.clients[client];
    if (!sim_client.connected or !sim_client.accepted or sim_client.server_closed) return null;
    for (h.server.connections) |*conn| {
        if (conn.fd == sim_client.fd and conn.state != .free) return conn.state;
    }
    return null;
}

/// One random step of one client: connect, send a request (the engine's
/// or not, read or not), stop or start reading, or go away.
fn random_client_step(h: *TestHarness, prng: *PRNG, client: usize, answers: []const Answer) void {
    const sim_client = &h.io.clients[client];
    if (!sim_client.connected or sim_client.server_closed) {
        if (sim_client.connected) h.io.disconnect_client(client);
        h.io.connect_client(client, TestHarness.http_listen_fd);
        return;
    }
    const state = client_connection_state(h, client) orelse return;
    const idle = state == .receiving and sim_client.send_pos == sim_client.send_len;
    if (idle and prng.chance(PRNG.ratio(2, 3))) {
        // What it was sent before is read and done with.
        sim_client.recv_len = 0;
        h.io.stall_client(client, prng.chance(PRNG.ratio(1, 3)));
        h.sidecar.handle_result_data = answers[prng.index(answers)].data();
        var body_buf: [128]u8 = undefined;
        const body = h.post_body(&body_buf);
        if (prng.boolean()) {
            h.io.inject_post_call(client, "/products", body, App.engine_build);
        } else {
            h.io.inject_post(client, "/products", body);
        }
        return;
    }
    if (sim_client.stalled and prng.chance(PRNG.ratio(1, 2))) {
        h.io.stall_client(client, false);
        return;
    }
    if (prng.chance(PRNG.ratio(1, 4))) h.io.disconnect_client(client);
}

/// No client's connection is sending: every response is read or
/// abandoned.
fn connections_not_sending(h: *TestHarness, _: void) bool {
    for (h.server.connections) |*conn| {
        if (conn.state == .sending) return false;
    }
    return h.pipeline_idle();
}

/// The page `hold_every_buffer` asks for: one that borrows a large
/// buffer, for a navigation or the engine's call.
const random_page_held = 3;

comptime {
    assert(random_page_lens[random_page_held] > page_max_full);
    assert(random_page_lens[random_page_held] <= page_large_max_call);
}

/// Whether the client's connection holds a large buffer.
fn client_holds_buffer(h: *TestHarness, client: usize) bool {
    const sim_client = &h.io.clients[client];
    if (!sim_client.connected or !sim_client.accepted) return false;
    for (h.server.connections) |*conn| {
        if (conn.fd == sim_client.fd and conn.state != .free) {
            return conn.send_buf_large != null;
        }
    }
    return false;
}

fn client_idle(h: *TestHarness, client: usize) bool {
    return client_connection_state(h, client) == .receiving;
}

/// The client's request is answered (its connection sends, or was
/// closed), or every buffer is held.
fn client_answered_or_pool_held(h: *TestHarness, client: usize) bool {
    if (pool_free(h) == 0) return true;
    if (h.io.clients[client].server_closed) return true;
    return client_connection_state(h, client) == .sending;
}

/// Every large buffer held, once in each random run, at a random step:
/// clients that do not read, sent large pages until no buffer is free.
/// The random steps reach it too (once the sidecar is replaced after a
/// violation, `random_run`), but by the overlap of two stalls; this
/// makes it a fact of every run, whatever its seed. The steps after it
/// go on from a pool that is all held: requests refused for room, and
/// clients that read again or go away and give their buffer back.
fn hold_every_buffer(h: *TestHarness, answer: *const Answer) void {
    // Each attempt but a few ends with one more buffer held: a request
    // may instead be answered with the failure page, when the RESULT
    // of a request made before this step was a violation and the
    // sidecar's connection closed under it (at most once: the sidecar
    // that replaces it answers only with this page).
    const attempts_max = 2 * pool_count + 2;
    for (0..attempts_max) |_| {
        if (pool_free(h) == 0) break;
        const client = for (random_clients) |client| {
            if (!client_holds_buffer(h, client)) break client;
        } else unreachable; // More clients than buffers.
        sidecar_replace_if_closed(h);
        // A new connection: what the old one was doing ends with it.
        if (h.io.clients[client].connected) h.io.disconnect_client(client);
        h.io.connect_client(client, TestHarness.http_listen_fd);
        tick_until(h, client, client_idle);
        h.io.stall_client(client, true);
        h.sidecar.handle_result_data = answer.data();
        var body_buf: [128]u8 = undefined;
        h.io.inject_post(client, "/products", h.post_body(&body_buf));
        tick_until(h, client, client_answered_or_pool_held);
    }
    assert(pool_free(h) == 0);
}

/// A page over its limit is a protocol violation: the server closes the
/// sidecar's connection and kills its process. Another takes its place,
/// as the supervisor starts one. Without it, every request after a
/// run's first violation (about one answer in five is one) was answered
/// with the failure page and held no buffer: whether a run reached a
/// pool all held hung on two stalls overlapping before it, and one test
/// run in three saw none. The kills are not what this test checks:
/// their record, which has room for a few, is emptied.
fn sidecar_replace_if_closed(h: *TestHarness) void {
    if (h.server.sidecar_channels[0].ready) return;
    h.sidecar_replace_closed();
    h.killed_count = 0;
}

/// What the random runs reached, for the check that they reach it.
const RandomSeen = struct {
    /// Steps after which some buffer was held, or all of them.
    held: u32 = 0,
    exhausted: u32 = 0,
};

fn random_run(seed: u64, answers: []const Answer, seen: *RandomSeen) !void {
    var prng = PRNG.from_seed(seed);
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('t', 'x', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.io.send_now_fault_probability = PRNG.ratio(prng.range_inclusive(u64, 0, 3), 4);

    const steps = 400;
    const hold_step = prng.int_inclusive(usize, steps - 1);
    for (0..steps) |step| {
        if (step == hold_step) hold_every_buffer(&h, &answers[random_page_held]);
        random_client_step(&h, &prng, random_clients[prng.index(&random_clients)], answers);
        // Now and then a send fails: a client the kernel gave up on.
        if (prng.chance(PRNG.ratio(1, 50))) h.io.send_fault_probability = PRNG.ratio(1, 1);
        for (0..prng.range_inclusive(u32, 1, 4)) |_| h.tick_all();
        h.io.send_fault_probability = PRNG.Ratio.zero();
        sidecar_replace_if_closed(&h);
        if (pool_free(&h) < pool_count) seen.held += 1;
        if (pool_free(&h) == 0) seen.exhausted += 1;
    }
    // Every client reads what it was sent, or goes away. Then every
    // buffer is free.
    for (random_clients) |client| {
        if (h.io.clients[client].connected) h.io.stall_client(client, false);
    }
    tick_until(&h, {}, connections_not_sending);
    try std.testing.expectEqual(pool_count, pool_free(&h));
}

test "large page: random pages, clients and faults leave every buffer accounted for" {
    // The server's invariants check the pool after every tick
    // (`invariants_response_pool`, on in this build): free, held by
    // slots and held by connections add up, and no buffer has two
    // holders.
    var answers: [random_page_lens.len + 1]Answer = undefined;
    for (answers[0..random_page_lens.len], random_page_lens) |*answer, page_len| {
        answer.* = try answer_page_only(page_len);
    }
    answers[random_page_lens.len] = try answer_with_page("t", 100_000);
    defer for (&answers) |*answer| answer.deinit();

    var seen: RandomSeen = .{};
    var seeds = PRNG.from_seed_testing();
    for (0..8) |_| try random_run(seeds.int(u64), &answers, &seen);
    // The runs reach what they are for: buffers held, all of them held.
    try std.testing.expect(seen.held > 0);
    try std.testing.expect(seen.exhausted > 0);
}

test "handle answer: an answer of the full frame is taken or refused by rule, whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Nearly all writes: four rows whose codes fill the frame but for a
    // page of 1,000 bytes. Taken, and every byte stored.
    const page_len = 1_000;
    const writes_len = Server.handle_answer_max - Answer.header_len(4) - 1 - Answer.items_size -
        page_len;
    const per_write = writes_len / 4;
    const code_len = per_write - Answer.insert_size(4, 0);
    const last_len = writes_len - 3 * per_write - Answer.insert_size(4, 0);
    const code_lens = [_]usize{ code_len, code_len, code_len, last_len };
    var writes = try answer_with_inserts(code_lens.len, &code_lens);
    defer writes.deinit();

    writes.int(u8, 0);
    writes.page(page_len);
    try std.testing.expectEqual(@as(usize, Server.handle_answer_max), writes.len);
    try std.testing.expectEqual(
        @as(usize, protocol.frame_max),
        protocol.result_prefix_size + writes.len,
    );
    h.sidecar.handle_result_data = writes.data();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(usize, page_len), resp.body.len);
    try expect_rows_inserted(&h, &code_lens);
    h.prepare_next_request();

    // Nearly all page: refused, it is over what a response carries.
    var page = try Answer.init(0);
    defer page.deinit();

    page.int(u8, 0);
    page.page(Server.handle_answer_max - page.len - Answer.items_size);
    try std.testing.expectEqual(@as(usize, Server.handle_answer_max), page.len);
    try expect_answer_refused(&h, page.data(), "the page of .{s} is {d} bytes", .violation);
}

test "2-RT concurrent: two requests succeed" {
    // Two concurrent 2-RT dispatches — paired to different SHM slots
    // and different sidecar connections. Exercises the pipeline at
    // pipeline_slots_max > 1 in the 2-RT path (not just 1-RT).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // sidecar_count=2 → slot 1 is paired with connection 1. The standby
    // sidecar must be connected for concurrent dispatch to fill slot 1.
    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();

    const body_a = "{\"q\":\"A\"}";
    const body_b = "{\"q\":\"B\"}";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, body_a);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, body_b);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resps.a.body, "<div>sim</div>") != null);
    try std.testing.expect(std.mem.indexOf(u8, resps.b.body, "<div>sim</div>") != null);
}

test "sidecar: a cron's run that answers a page is refused as a failure of the run" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar_unsettled();
    h.sidecar.cron_operation = .purge_login_codes;
    h.sidecar.cron_page = "<p>";
    const mark = marks.check("items, and has no browser");
    h.run_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    const purge_index = for (App.crons, 0..) |operation, index| {
        if (operation == .purge_login_codes) break index;
    } else unreachable;
    try std.testing.expectEqual(@as(u32, 1), h.server.cron_schedule.entries[purge_index].failures);
}

test "handle answer: a refusal with a write it does not keep fails; one that keeps it commits" {
    // A status that is not `ok` with one write: failed, nothing applied,
    // the sidecar kept (the SDK sends what the handle returned).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var unkept = try Answer.init_status("version_conflict", 0, 1);
    defer unkept.deinit();

    unkept.write(Answer.insert_sql, &.{ "a", "code" });
    unkept.int(u8, 0);
    unkept.page(16);
    const failures_before = failures_counted(&h);
    h.sidecar.handle_result_data = unkept.data();
    const mark = marks.check("and does not keep them");
    h.inject_post();
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try refused.expect_failure(.failed);
    try expect_failures_counted(&h, failures_before, .requests, .failed, 1);
    try std.testing.expectEqual(@as(i64, 0), rows_count(&h));
    try std.testing.expect(h.server.sidecar_any_ready());
    h.prepare_next_request();

    // The same, keeping its write: committed, its page served.
    var kept = try Answer.init_status("version_conflict", 1, 1);
    defer kept.deinit();

    kept.write(Answer.insert_sql, &.{ "a", "code" });
    kept.int(u8, 0);
    kept.page(16);
    h.sidecar.handle_result_data = kept.data();
    const mark_kept = marks.check("and does not keep them");
    h.inject_post();
    const committed = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark_kept.expect_not_hit();
    try committed.expect_ok();
    try std.testing.expectEqual(@as(i64, 1), rows_count(&h));
    h.sidecar.handle_result_data = null;
}

test "handle answer: a refusal that writes nothing needs no keep; a dispatch is kept or refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var nothing = try Answer.init_status("version_conflict", 0, 0);
    defer nothing.deinit();

    nothing.int(u8, 0);
    nothing.page(16);
    h.sidecar.handle_result_data = nothing.data();
    h.inject_post();
    const answered = h.wait_response() orelse return error.TestUnexpectedResult;
    try answered.expect_ok();
    h.prepare_next_request();

    // A dispatch and no write, not kept: failed.
    var dispatch = try Answer.init_status("version_conflict", 0, 0);
    defer dispatch.deinit();

    dispatch.int(u8, 1);
    dispatch.int(u8, worker_name.len);
    dispatch.bytes(worker_name);
    dispatch.int(u16, 16 + 2);
    dispatch.bytes(&([_]u8{1} ** 16));
    dispatch.bytes("{}");
    dispatch.page(16);
    h.sidecar.handle_result_data = dispatch.data();
    const mark = marks.check("and does not keep them");
    h.inject_post();
    const refused = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try refused.expect_failure(.failed);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    h.sidecar.handle_result_data = null;
}

/// The newest failure's record: its cause is `cause`, and its text
/// `text`.
fn expect_failure_told(
    h: *TestHarness,
    cause: failure_record.Cause,
    text: []const u8,
) !void {
    const header = h.failure_newest() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromEnum(cause), header.cause);
    try std.testing.expectEqualStrings(text, header.text());
}

test "handle answer: a status the build did not read fails it, writes and all, and is recorded" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    // A status of the project's that is another action's, one of the
    // framework's, one of nobody's, and one whose bytes would break the
    // log's line. Each keeps its write (a refusal may), and is refused.
    for ([_]struct { status: []const u8, shown: []const u8 }{
        .{ .status = "not_found", .shown = "not_found" },
        .{ .status = "storage_error", .shown = "storage_error" },
        .{ .status = "zz", .shown = "zz" },
        .{ .status = "a\nb", .shown = "a?b" },
        .{ .status = "s" ** 100, .shown = "s" ** 64 },
    }) |case| {
        var answer = try Answer.init_status(case.status, 1, 1);
        defer answer.deinit();

        answer.write(Answer.insert_sql, &.{ "a", "code" });
        answer.int(u8, 0);
        answer.page(16);
        h.sidecar.handle_result_data = answer.data();
        const mark = marks.check("answer failed, nothing applied");
        h.inject_post();
        const refused = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try refused.expect_failure(.failed);
        try std.testing.expectEqual(@as(i64, 0), rows_count(&h));
        // The handler's mistake, not the protocol's.
        try std.testing.expect(h.server.sidecar_any_ready());
        var text_buf: [256]u8 = undefined;
        try expect_failure_told(&h, .status_unknown, try std.fmt.bufPrint(
            &text_buf,
            "[handle] .create_product: returned the status \"{s}\", which is not one the " ++
                "build read in it",
            .{case.shown},
        ));
        h.prepare_next_request();
    }
    h.sidecar.handle_result_data = null;
}

test "handle answer: a GET's that writes, dispatches or changes the session fails" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    const Said = enum { write, dispatch, sign_out };
    for (std.enums.values(Said)) |said| {
        var answer = try Answer.init(if (said == .write) 1 else 0);
        defer answer.deinit();

        if (said == .write) answer.write(Answer.insert_sql, &.{ "a", "code" });
        answer.int(u8, if (said == .dispatch) 1 else 0);
        if (said == .dispatch) {
            answer.int(u8, worker_name.len);
            answer.bytes(worker_name);
            answer.int(u16, 16 + 2);
            answer.bytes(&([_]u8{1} ** 16));
            answer.bytes("{}");
        }
        answer.page(16);
        h.sidecar.handle_result_data = if (said == .sign_out) null else answer.data();
        h.sidecar.session = if (said == .sign_out) .sign_out else .none;
        const mark = marks.check("answer failed, nothing applied");
        h.io.inject_get(TestHarness.http_slot, "/products");
        const refused = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try refused.expect_failure(.failed);
        try std.testing.expectEqual(@as(i64, 0), rows_count(&h));
        try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
        try std.testing.expect(h.server.sidecar_any_ready());
        try expect_failure_told(&h, .get_writes, switch (said) {
            .write => "[handle] .list_products: a GET only reads, and this one answered " ++
                "1 write(s), 0 dispatch(es) and no session change (match POST)",
            .dispatch => "[handle] .list_products: a GET only reads, and this one answered " ++
                "0 write(s), 1 dispatch(es) and no session change (match POST)",
            .sign_out => "[handle] .list_products: a GET only reads, and this one answered " ++
                "0 write(s), 0 dispatch(es) and a sign-out (match POST)",
        });
        h.prepare_next_request();
    }
    h.sidecar.handle_result_data = null;
}

test "handle answer: a keep byte past 1, or keep beside ok, is a violation" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for ([_]struct { status: []const u8, keep: u8 }{
        .{ .status = "version_conflict", .keep = 2 },
        .{ .status = "ok", .keep = 255 },
        .{ .status = "ok", .keep = 1 },
    }) |case| {
        var answer = try Answer.init_status(case.status, case.keep, 1);
        defer answer.deinit();

        answer.write(Answer.insert_sql, &.{ "a", "code" });
        answer.int(u8, 0);
        try expect_answer_refused(&h, answer.data(), "answered keep byte", .violation);
    }
}

test "handle answer: a write held to its rows: the count said commits, another fails it all" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Two inserts, each of one row: exactly 1, and any.
    var kept = try answer_with_inserts(2, &.{ 4, 4 });
    defer kept.deinit();

    kept.rows_set(0, @intFromEnum(protocol.RowsKind.exactly), 1);
    kept.rows_set(1, @intFromEnum(protocol.RowsKind.any), 0);
    kept.int(u8, 0);
    kept.page(16);
    h.sidecar.handle_result_data = kept.data();
    h.inject_post();
    const committed = h.wait_response() orelse return error.TestUnexpectedResult;
    try committed.expect_ok();
    try std.testing.expectEqual(@as(i64, 2), rows_count(&h));
    h.prepare_next_request();

    // The second of two new rows said 2: nothing of the answer stays,
    // and the record's text names the counts and the write.
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes;", .{}));
    var missed = try answer_with_inserts(2, &.{ 4, 4 });
    defer missed.deinit();

    missed.rows_set(1, @intFromEnum(protocol.RowsKind.exactly), 2);
    missed.int(u8, 0);
    missed.page(16);
    const failures_before = failures_counted(&h);
    h.sidecar.handle_result_data = missed.data();
    const mark = marks.check("handler write failed");
    h.inject_post();
    const failed = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expect(std.mem.startsWith(
        u8,
        h.storage.write_failure(),
        "expected 2 rows (.expectRows) and changed 1, in write 2: INSERT",
    ));
    try failed.expect_failure(.failed);
    try expect_failures_counted(&h, failures_before, .requests, .failed, 1);
    try std.testing.expectEqual(@as(i64, 0), rows_count(&h));
    // Not the protocol's: the sidecar stays.
    try std.testing.expect(h.server.sidecar_any_ready());
    h.sidecar.handle_result_data = null;
}

test "handle answer: rows of a kind past the kinds, or a count beside one that takes none" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for ([_]struct { kind: u8, rows: u32 }{
        .{ .kind = 3, .rows = 0 },
        .{ .kind = 255, .rows = 1 },
        .{ .kind = @intFromEnum(protocol.RowsKind.unstated), .rows = 1 },
        .{ .kind = @intFromEnum(protocol.RowsKind.any), .rows = 7 },
    }) |case| {
        var answer = try answer_with_inserts(1, &.{4});
        defer answer.deinit();

        answer.rows_set(0, case.kind, case.rows);
        answer.int(u8, 0);
        try expect_answer_refused(&h, answer.data(), "expects rows of kind", .violation);
    }
    // Cut short in the rows: a write counted, its rows not there.
    try expect_answer_refused(&h, &.{ 0, 0, 0, 0, 1, 1, 0 }, "are cut short", .violation);
}

// =====================================================================
// A slot's buffers (`PipelineSlot.Memory`) are its own for the server's
// life: what one request leaves in them is not the next one's.
// =====================================================================

/// The byte `undefined` is written as, in a build that checks.
const pattern_byte = 0xAA;

/// Every slot is idle and its memory holds nothing of any request: the
/// pattern, every byte.
fn expect_slots_empty(h: *TestHarness) !void {
    comptime assert(constants.verify);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
        try std.testing.expect(!slot.msg_set);
        try std.testing.expectEqual(@as(u32, 0), slot.sidecar.handle_len);
        try std.testing.expectEqual(@as(u32, 0), slot.sidecar.declarations_len);
    }
    const bytes = std.mem.sliceAsBytes(h.server.pipeline_slot_memory);
    assert(bytes.len > Server.handle_answer_max * h.server.pipeline_slots.len);
    try std.testing.expect(std.mem.allEqual(u8, bytes, pattern_byte));
}

test "slot buffers: a slot let go holds nothing of its request" {
    // A body, declarations and a page, on one trip and on two: the
    // three things a slot's memory holds.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try expect_slots_empty(&h);

    h.sidecar.page = "<div>marker</div>";
    h.io.inject_post(TestHarness.http_slot, "/products", "{\"name\":\"marker\"}");
    const one_trip = h.wait_response() orelse return error.TestUnexpectedResult;
    try one_trip.expect_ok();
    try std.testing.expectEqualStrings("<div>marker</div>", one_trip.body);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try expect_slots_empty(&h);

    h.prepare_next_request();
    h.sidecar.route_query_sql = "SELECT email FROM login_codes WHERE email = ?1";
    h.sidecar.route_query_param = "marker";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"marker\"}");
    const two_trips = h.wait_response() orelse return error.TestUnexpectedResult;
    try two_trips.expect_ok();
    try std.testing.expectEqualStrings("<div>marker</div>", two_trips.body);
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.calls_processed);
    try expect_slots_empty(&h);
}

test "slot buffers: a page holds nothing of the page before it on its slot" {
    // Requests one after another take the first idle slot, and its
    // buffer: a short page is written over the start of a long one.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const page_long = "<p>" ++ "marker" ** 2_000 ++ "</p>";
    const page_short = "<p>ok</p>";
    for ([_][]const u8{ page_long, page_short }) |page| {
        h.sidecar.page = page;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        try std.testing.expectEqualStrings(page, resp.body);
        // The one slot both used: the server took the first each time.
        try std.testing.expectEqual(
            @as(u8, 0),
            h.sidecar.call_times[h.sidecar.call_times_count - 1].slot,
        );
        h.prepare_next_request();
    }
}

/// The last CALL of slot 0, still in its request area, is the frame of
/// these args (its context and request id as the frame has them), byte
/// for byte.
fn expect_call_frame(
    h: *TestHarness,
    operation: App.Operation,
    route: ?sidecar_dispatch.Route,
    rows_data: []const u8,
) !void {
    const HandleRender = sidecar_dispatch.HandleRenderType(App.body_max);
    const slot = &h.server.shm_bus.region.?.slots[0];
    const frame = slot.request[0..slot.header.request_len];
    const args_at = sidecar_dispatch.call_header_size("handle_render");
    const context = protocol.operation_context_read(frame[args_at..]).?;
    const request_id = std.mem.readInt(u64, frame[1..9], .big);

    const expected = try std.testing.allocator.alloc(u8, protocol.frame_max);
    defer std.testing.allocator.free(expected);

    const len = HandleRender.build_frame(expected, request_id, &.{
        .context = context,
        .operation = @intFromEnum(operation),
        .id = if (route == null) 0 else product_id,
        .route = route,
        .body = if (route == null) "{}" else "",
        .rows_data = rows_data,
        .row_set_count = 1,
    });
    try std.testing.expectEqualSlices(u8, expected[0..len], frame);
}

const product_id: u128 = 0xaabbccdd11223344aabbccdd11223344;

test "slot buffers: a CALL's rows are its own" {
    // Every CALL's rows are gathered in one buffer (`Server.call_rows`).
    // A long row, then none: the second CALL has the row set the
    // database gives for no rows, and not a byte behind it.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const id = "aabbccdd11223344aabbccdd11223344";
    const param = [_]u8{ @intFromEnum(protocol.TypeTag.text), 0, id.len } ++ id.*;
    const sql_one_trip = App.prefetch_specs[@intFromEnum(App.Operation.get_product)].?
        .queries[0].sql;
    const sql_two_trips = "SELECT name, description FROM products WHERE id = ?1";
    const path = "/products/" ++ id;
    const route: sidecar_dispatch.Route = .{
        .method = .get,
        .path = path,
        .params = &([_]u8{ 1, 1 } ++ param), // One query, of one parameter.
    };

    for ([_]bool{ false, true }) |two_trips| {
        const sql = if (two_trips) sql_two_trips else sql_one_trip;
        try std.testing.expect(h.storage.execute(
            "INSERT INTO products (id, name, description) " ++
                "VALUES ('" ++ id ++ "', 'pear', printf('%03000d', 0));",
            .{},
        ));
        for ([_]bool{ true, false }) |row| {
            if (!row) try std.testing.expect(h.storage.execute("DELETE FROM products;", .{}));
            const calls_before = h.sidecar.calls_processed;
            if (two_trips) {
                h.sidecar.route_query_sql = sql_two_trips;
                h.sidecar.route_query_param = id;
                h.sidecar.route_query_one = true;
                h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
            } else {
                h.io.inject_get(TestHarness.http_slot, path);
            }
            const resp = h.wait_response() orelse return error.TestUnexpectedResult;
            try resp.expect_ok();
            const trips: u32 = if (two_trips) 2 else 1;
            try std.testing.expectEqual(calls_before + trips, h.sidecar.calls_processed);

            var rows_buf: [8 * 1024]u8 = undefined;
            const rows = h.storage.query_raw(sql, &param, 1, .query, &rows_buf).?;
            try std.testing.expectEqual(row, rows.len > 3000);
            if (two_trips) {
                try expect_call_frame(&h, .create_order, null, rows);
            } else {
                try expect_call_frame(&h, .get_product, route, rows);
            }
            h.prepare_next_request();
        }
    }
}
