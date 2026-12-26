//! Sidecar simulation tests: SQL a sidecar sends that cannot be run as
//! given, and values over the row format's limits.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const stdx = @import("stdx");
const assert = std.debug.assert;
const App = @import("app.zig");
const protocol = @import("framework/protocol.zig");
const marks = @import("framework/marks.zig");
const two_trips_path = sidecar_harness.two_trips_path;
const TestHarness = sidecar_harness.TestHarness;
const Declarations = sidecar_harness.Declarations;
const expect_declarations_refused = sidecar_harness.expect_declarations_refused;
const Answer = sidecar_harness.Answer;
const fill = sidecar_harness.fill;
const row_email = sidecar_harness.row_email;
const rows_count = sidecar_harness.rows_count;
const answer_with_inserts = sidecar_harness.answer_with_inserts;
const expect_rows_inserted = sidecar_harness.expect_rows_inserted;
const worker_query = sidecar_harness.worker_query;

// =====================================================================
// SQL a sidecar sends that holds no statement, names more parameters
// than a byte counts or than are sent, or is empty or longer than
// `protocol.sql_max`: each fails as the query or write it is, through
// the failure that path already has, and the server goes on serving.
// None of it reaches the database as given.
// =====================================================================

/// SQL that SQLite prepares no statement from: OK, and no statement.
const sql_spaces = "   ";
const sql_comment = "-- x";
/// One placeholder, numbered past what the wire's one byte counts.
const sql_placeholder_300 = "SELECT ?300";
/// One placeholder, for a query sent with no parameters.
const sql_one_placeholder = "SELECT email FROM login_codes WHERE email = ?1";

/// `SELECT 1`, padded with spaces to one byte over `protocol.sql_max`.
fn sql_over_limit(buf: *[protocol.sql_max + 1]u8) []const u8 {
    @memset(buf, ' ');
    stdx.copy_disjoint(.exact, u8, buf[0.."SELECT 1".len], "SELECT 1");
    return buf;
}

/// A two-trip prefetch declares `sql`, with no parameters: the request
/// fails (the failure page, `.failed`: the existing failure of a
/// prefetch), with the warning that names `mark_text`; the handler is
/// never called, the turn is given back, and the next request is
/// served.
fn expect_declaration_fails(h: *TestHarness, sql: []const u8, mark_text: []const u8) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_query_sql = sql;
    const mark = marks.check(mark_text);
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    // The one CALL was route_prefetch; no handle_render followed.
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.route_query_sql = null;
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    h.prepare_next_request();
}

test "2-RT: a declaration whose SQL cannot be run as given fails the request" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const no_statement = "prepare_raw: the SQL holds no statement";
    try expect_declaration_fails(&h, sql_spaces, no_statement);
    try expect_declaration_fails(&h, sql_comment, no_statement);
    try expect_declaration_fails(&h, sql_placeholder_300, "the SQL names {d} parameters");
    try expect_declaration_fails(&h, sql_one_placeholder, "bind_raw_params: count mismatch");
}

test "2-RT: a declaration whose SQL is empty or over sql_max is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    var over_buf: [protocol.sql_max + 1]u8 = undefined;
    var over = try Declarations.init(1);
    defer over.deinit();

    over.query(sql_over_limit(&over_buf), "a@example.com");
    over.keys(1);
    try expect_declarations_refused(&h, over.data(), "SQL of {d} bytes, limit {d}");

    var empty = try Declarations.init(1);
    defer empty.deinit();

    empty.query("", "a@example.com");
    empty.keys(1);
    try expect_declarations_refused(&h, empty.data(), "has no SQL");
}

/// A handle answer of two writes: a row of `login_codes`, then `sql`
/// with these text parameters. The second fails as a write the
/// database refused: the request fails (the failure page, `.failed`)
/// with the warning that names `mark_text`, the first write is rolled
/// back, and the next request is served.
fn expect_second_write_fails(
    h: *TestHarness,
    sql: []const u8,
    texts: []const []const u8,
    mark_text: []const u8,
) !void {
    var answer = try Answer.init(2);
    defer answer.deinit();

    var email_buf: [8]u8 = undefined;
    answer.write(Answer.insert_sql, &.{ row_email(&email_buf, 0), "code" });
    answer.write(sql, texts);
    answer.int(u8, 0); // dispatch_count
    answer.page_bytes("<div>sim</div>");

    const rows_before = rows_count(h);
    h.sidecar.handle_result_data = answer.data();
    const mark = marks.check(mark_text);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    try std.testing.expectEqual(rows_before, rows_count(h));
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.handle_result_data = null;
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    h.prepare_next_request();
}

test "handle answer: a write whose SQL cannot be run as given fails the request, rolled back" {
    // Empty SQL and SQL over the limit are refused with the answer
    // (the tests above): these are what only the database can tell.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const no_statement = "prepare_raw: the SQL holds no statement";
    try expect_second_write_fails(&h, sql_spaces, &.{}, no_statement);
    try expect_second_write_fails(&h, sql_comment, &.{}, no_statement);
    const insert_300 = "INSERT INTO login_codes (email, code, expires_at) VALUES (?300, ?2, 1);";
    try expect_second_write_fails(&h, insert_300, &.{ "e", "c" }, "the SQL names {d} parameters");
    try expect_second_write_fails(
        &h,
        Answer.insert_sql,
        &.{"e"},
        "bind_raw_params: count mismatch",
    );
}

test "SQL that names the framework's table is refused as SQL that cannot be run; the row stays" {
    // The log's row (its lineage and marker) is the framework's: a
    // handler's write or query naming it is refused when SQLite
    // prepares it (`authorize` in `storage.zig`), and fails through the
    // path any SQL that cannot be run takes. The server has a log
    // here, so the table exists: the refusal is not "no such table".
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const identity = (try h.storage.log_identity_read()).?;
    const op_before = h.wal.?.op;

    const refused = "prepare_raw: refused";
    try expect_second_write_fails(&h, "UPDATE tiger_web_log SET marker_op = 0;", &.{}, refused);
    try expect_second_write_fails(&h, "DELETE FROM Tiger_Web_Log;", &.{}, refused);
    try expect_declaration_fails(&h, "SELECT marker_op FROM tiger_web_log", refused);

    try std.testing.expectEqual(identity, (try h.storage.log_identity_read()).?);
    // Nothing of the refused requests was logged; the requests served
    // after each wrote nothing.
    try std.testing.expectEqual(op_before, h.wal.?.op);
}

test "SQL that asks for the time or for randomness fails the action, nothing committed" {
    // Named, and refused as it is prepared; and a time that only shows
    // when the statement runs, which SQLite answers with NULL and no
    // error. Every form of each: `framework/authorizer_test.zig`.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_before = h.wal.?.op;
    const prepared = "prepare_raw: refused";
    try expect_declaration_fails(&h, "SELECT random() AS n", prepared);
    try expect_declaration_fails(&h, "SELECT CURRENT_TIMESTAMP AS at", prepared);
    try expect_declaration_fails(&h, "SELECT datetime('now') AS at", "query_raw: refused");
    try expect_declaration_fails(&h, "SELECT unixepoch() AS at", "query_raw: refused");

    const failed = "handler write failed";
    const insert = "INSERT INTO login_codes (email, code, expires_at) VALUES ";
    try expect_second_write_fails(&h, insert ++ "('e', random(), 1);", &.{}, prepared);
    try expect_second_write_fails(&h, insert ++ "('e', 'c', unixepoch('now'));", &.{}, failed);
    // The text of a request's own field, passed on.
    try expect_second_write_fails(&h, insert ++ "('e', 'c', unixepoch(?1));", &.{"now"}, failed);
    try std.testing.expectEqual(op_before, h.wal.?.op);
}

test "worker: its own SQL may ask for the time and for randomness" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    const allowed = [_][]const u8{
        "SELECT random() AS n",
        "SELECT CURRENT_TIMESTAMP AS at",
        "SELECT CAST(unixepoch('now') > 1700000000 AS TEXT) AS v",
    };
    for (allowed, 0..) |sql, query_id| {
        try std.testing.expect(worker_query(&h, @intCast(query_id), sql));
    }
    const index = h.worker_unanswered_index().?;
    const shm_slot = &h.server.worker_dispatch.region.?.slots[index];
    const answer = shm_slot.request[0..shm_slot.header.request_len];
    try std.testing.expectEqualStrings("1", row_set_first_value(answer[1 + 8 + 2 ..]).text);
}

test "worker: a query whose SQL cannot be run as given is answered as a failed query" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    var over_buf: [protocol.sql_max + 1]u8 = undefined;
    const no_statement = "prepare_raw: the SQL holds no statement";
    const cases = [_]struct { sql: []const u8, mark: []const u8 }{
        .{ .sql = sql_spaces, .mark = no_statement },
        .{ .sql = sql_comment, .mark = no_statement },
        .{ .sql = sql_placeholder_300, .mark = "the SQL names {d} parameters" },
        .{ .sql = sql_one_placeholder, .mark = "bind_raw_params: count mismatch" },
        .{ .sql = sql_over_limit(&over_buf), .mark = "QUERY with SQL of {d} bytes" },
        .{ .sql = "", .mark = "QUERY with no SQL" },
    };
    for (cases, 0..) |case, query_id| {
        const mark = marks.check(case.mark);
        try std.testing.expect(!worker_query(&h, @intCast(query_id), case.sql));
        try mark.expect_hit();
        try std.testing.expect(h.worker_in_flight());
    }
    // The worker's next query runs.
    try std.testing.expect(worker_query(&h, cases.len, "SELECT 1"));

    // It ends as any run does, naming nothing (`worker_answer` writes
    // its RESULT whatever the request area holds now: the last
    // QUERY_RESULT), and the server serves the next request.
    const op_before = h.wal.?.op;
    h.worker_answer(.none);
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_handle_calls);
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
}

// =====================================================================
// A text or blob value, read or written: at most
// `protocol.cell_value_max` (65,535) bytes, one limit. A value read
// over it, a column the row format cannot carry, or rows that do not
// fit what the CALL (or a worker's QUERY_RESULT) carries fail the query
// through the failure each path already has: never a cut value, never
// a part of the rows. Before, a value over 4,096 bytes read by any of
// these queries stopped the server, as did a column's name over 128.
// =====================================================================

/// A value over the limit: 65,536 bytes of text.
const sql_value_over = "SELECT printf('%.*c', 65536, 'x') AS v";
/// The same, a blob.
const sql_blob_over = "SELECT zeroblob(65536) AS v";
/// Five values of 60,000 bytes: each under the limit, together more
/// than a CALL's rows (`HandleRenderType(...).rows_max`) or a QUERY_RESULT
/// carries.
const sql_rows_over = "SELECT printf('%.*c', 60000, 'x') AS v " ++
    "FROM (VALUES (1), (2), (3), (4), (5))";
/// 33 columns.
const sql_columns_over = "SELECT " ++ ("1, " ** protocol.columns_max) ++ "1";
/// A column's name of 129 bytes.
const sql_name_over = "SELECT 1 AS " ++ ("n" ** (protocol.column_name_max + 1));

const mark_value_over = "query_raw: column \"{s}\": a value of {d} bytes";
const mark_rows_over = "query_raw: rows do not fit in {d} bytes: {d} at least";
const mark_columns_over = "query_raw: {d} columns, the limit is {d}";
const mark_name_over = "query_raw: a column's name of {d} bytes";

/// The one value of the first row of the row set at `rows[0..]`.
fn row_set_first_value(rows: []const u8) protocol.Value {
    const header = protocol.read_row_set_header(rows, 0).?;
    assert(header.count >= 1);
    const count = protocol.read_row_count(rows, header.pos).?;
    assert(count.count >= 1);
    return protocol.read_value(rows, count.pos).?.value;
}

test "values: one of 65,535 bytes a handle answer wrote reaches a two-trip prefetch whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const code_lens = [_]usize{protocol.cell_value_max};
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    answer.int(u8, 0); // dispatch_count
    answer.page_bytes("<div>sim</div>");
    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const written = h.wait_response() orelse return error.TestUnexpectedResult;
    try written.expect_ok();
    try expect_rows_inserted(&h, &code_lens);
    h.sidecar.handle_result_data = null;
    h.prepare_next_request();

    h.sidecar.route_query_sql = "SELECT code FROM login_codes";
    h.sidecar.rows_seen = null;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const read = h.wait_response() orelse return error.TestUnexpectedResult;
    try read.expect_ok();
    try std.testing.expectEqual(@as(?u8, 1), h.sidecar.row_sets_seen);

    // Every byte, as written.
    var expected: [protocol.cell_value_max]u8 = undefined;
    fill(&expected, 0);
    const value = row_set_first_value(h.sidecar.rows_seen.?);
    try std.testing.expectEqualSlices(u8, &expected, value.text);
}

test "values: a value read over the limit fails a two-trip prefetch; the next is served" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_declaration_fails(&h, sql_value_over, mark_value_over);
    try expect_declaration_fails(&h, sql_blob_over, mark_value_over);

    // Values a write stored, each under the limit, put together by the
    // query: `group_concat` of two codes of 40,000 bytes.
    const code_lens = [_]usize{ 40_000, 40_000 };
    var answer = try answer_with_inserts(code_lens.len, &code_lens);
    defer answer.deinit();

    answer.int(u8, 0); // dispatch_count
    answer.page_bytes("<div>sim</div>");
    h.sidecar.handle_result_data = answer.data();
    h.inject_post();
    const written = h.wait_response() orelse return error.TestUnexpectedResult;
    try written.expect_ok();
    h.sidecar.handle_result_data = null;
    h.prepare_next_request();
    const sql_concat = "SELECT group_concat(code) AS codes FROM login_codes";
    try expect_declaration_fails(&h, sql_concat, mark_value_over);
}

test "values: rows that do not fit the CALL fail a two-trip prefetch whole" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // One query whose rows do not fit.
    try expect_declaration_fails(&h, sql_rows_over, mark_rows_over);

    // Two queries that fit alone and not together: the first's rows
    // are not sent without the second's.
    const sql_three = "SELECT printf('%.*c', 60000, ?1) AS v FROM (VALUES (1), (2), (3))";
    const sql_two = "SELECT printf('%.*c', 60000, ?1) AS v FROM (VALUES (1), (2))";
    var declarations = try Declarations.init(2);
    defer declarations.deinit();

    declarations.query(sql_three, "x");
    declarations.query(sql_two, "y");
    declarations.keys(2);
    try expect_declarations_fail(&h, declarations.data(), mark_rows_over);
}

test "values: columns the row format cannot carry fail a two-trip prefetch" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try expect_declaration_fails(&h, sql_columns_over, mark_columns_over);
    try expect_declaration_fails(&h, sql_name_over, mark_name_over);
}

/// The sim sidecar answers the next route_prefetch CALL with
/// `declarations`, which are taken and fail when they run: the request
/// fails (the failure page, `.failed`) with the warning that names
/// `mark_text`, no handle_render CALL follows (no rows of the queries
/// that ran are sent), the turn is given back, and the next request is
/// served.
fn expect_declarations_fail(
    h: *TestHarness,
    declarations: []const u8,
    mark_text: []const u8,
) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.route_declarations = declarations;
    const mark = marks.check(mark_text);
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    h.sidecar.route_declarations = null;
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    h.prepare_next_request();
}

/// `GET /collections` (`list_collections`, one trip: the server runs
/// its query before the CALL) with the collections the test stored: the guess
/// fails with the warning that names `mark_text`, and no rows of it
/// reach the handler. The request goes to two trips, where the sim
/// sidecar declares no queries of its own, so it is served with none.
fn expect_one_trip_fails(h: *TestHarness, mark_text: []const u8) !void {
    const calls_before = h.sidecar.calls_processed;
    h.sidecar.row_sets_seen = null;
    const mark = marks.check(mark_text);
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_ok();
    try std.testing.expectEqual(calls_before + 2, h.sidecar.calls_processed);
    try std.testing.expect(h.sidecar.route_seen == null);
    try std.testing.expectEqual(@as(?u8, 0), h.sidecar.row_sets_seen);
    h.prepare_next_request();
}

test "values: a value at the limit reaches a one-trip CALL whole; over it, no rows are sent" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    assert(App.prefetch_specs[@intFromEnum(App.Operation.list_collections)] != null);
    const insert = "INSERT INTO collections (id, name) " ++
        "VALUES (CAST(printf('%016d', (SELECT count(*) FROM collections)) AS BLOB), " ++
        "printf('%.*c', 65535, 'd'));";
    try std.testing.expect(h.storage.execute(insert, .{}));
    h.sidecar.rows_seen = null;
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(h.sidecar.route_seen != null);
    try std.testing.expectEqual(@as(?u8, 1), h.sidecar.row_sets_seen);
    const rows = h.sidecar.rows_seen.?;
    const header = protocol.read_row_set_header(rows, 0).?;
    const count = protocol.read_row_count(rows, header.pos).?;
    try std.testing.expectEqual(@as(u32, 1), count.count);
    const id = protocol.read_value(rows, count.pos).?;
    const name = protocol.read_value(rows, id.pos).?.value.text;
    try std.testing.expectEqual(@as(usize, protocol.cell_value_max), name.len);
    try std.testing.expect(std.mem.allEqual(u8, name, 'd'));
    h.prepare_next_request();

    const update = "UPDATE collections SET name = name || 'd';";
    try std.testing.expect(h.storage.execute(update, .{}));
    try expect_one_trip_fails(&h, mark_value_over);
}

test "values: rows that do not fit a one-trip CALL send no rows of the query" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Four values at the limit: more than a CALL carries
    // (`HandleRenderType(...).rows_max` has room for three at this
    // project's body limit).
    for (0..4) |_| {
        const insert = "INSERT INTO collections (id, name) " ++
            "VALUES (CAST(printf('%016d', (SELECT count(*) FROM collections)) AS BLOB), " ++
            "printf('%.*c', 65535, 'd'));";
        try std.testing.expect(h.storage.execute(insert, .{}));
    }
    try expect_one_trip_fails(&h, mark_rows_over);
}

test "values: a worker's query over a limit is answered as a failed query" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const cases = [_]struct { sql: []const u8, mark: []const u8 }{
        .{ .sql = sql_value_over, .mark = mark_value_over },
        .{ .sql = sql_blob_over, .mark = mark_value_over },
        .{ .sql = sql_rows_over, .mark = mark_rows_over },
        .{ .sql = sql_columns_over, .mark = mark_columns_over },
        .{ .sql = sql_name_over, .mark = mark_name_over },
    };
    for (cases, 0..) |case, query_id| {
        const mark = marks.check(case.mark);
        try std.testing.expect(!worker_query(&h, @intCast(query_id), case.sql));
        try mark.expect_hit();
        try std.testing.expect(h.worker_in_flight());
    }

    // A value at the limit is answered whole.
    const at = "SELECT printf('%.*c', 65535, 'x') AS v";
    try std.testing.expect(worker_query(&h, cases.len, at));
    const index = h.worker_unanswered_index().?;
    const shm_slot = &h.server.worker_dispatch.region.?.slots[index];
    const answer = shm_slot.request[0..shm_slot.header.request_len];
    const value = row_set_first_value(answer[1 + 8 + 2 ..]);
    try std.testing.expectEqual(@as(usize, protocol.cell_value_max), value.text.len);
    try std.testing.expect(std.mem.allEqual(u8, value.text, 'x'));
}
