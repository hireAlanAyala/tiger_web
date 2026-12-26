//! Sidecar sim tests: the failure record. A request that fails gets a
//! reference on its failure page; the line the server logs for it, and
//! the record it keeps (`framework/failure_record.zig`, held in memory
//! here), carry the same reference. A request that succeeds is not
//! recorded. Every record says how long its CALL took, in ticks; and
//! with failure pages showing their record (`--failures-on-page`), the
//! page shows it, while a page without is the production page, byte for
//! byte.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const failure_record = @import("framework/failure_record.zig");
const failure_page = @import("framework/failure_page.zig");
const checksum = @import("framework/checksum.zig").checksum;
const TestHarness = sidecar_harness.TestHarness;
const Answer = sidecar_harness.Answer;
const two_trips_path = sidecar_harness.two_trips_path;

const slot_count = 8;

/// What a failure's record is expected to say.
const Expected = struct {
    operation: App.Operation,
    cause: failure_record.Cause,
    outcome: failure_record.Outcome,
    stage: failure_record.Stage,
    text: []const u8 = "",
};

/// The reference the page gives is in the line logged for the failure
/// (`mark`'s, read before it is cleared) and in exactly one record,
/// which says what `expected` does.
fn expect_recorded(
    h: *TestHarness,
    reference: u128,
    line: []const u8,
    expected: Expected,
) !failure_record.SlotHeader {
    assert(reference != 0);
    var hex_buffer: [32]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buffer, "{x:0>32}", .{reference}) catch unreachable;
    try std.testing.expect(std.mem.startsWith(u8, line, "ref="));
    try std.testing.expectEqualStrings(hex, line["ref=".len..][0..32]);
    try std.testing.expect(std.mem.indexOf(u8, line, @tagName(expected.operation)) != null);

    const writer = &h.failures.?;
    try std.testing.expectEqual(@as(u32, 1), failure_record.count_valid(
        writer.target,
        writer.slot_count,
    ));
    const found = h.failure_find(reference) orelse return error.TestUnexpectedResult;
    const header = found.header;
    try std.testing.expectEqual(reference, header.reference);
    try std.testing.expectEqual(@intFromEnum(expected.operation), header.operation);
    try std.testing.expectEqual(@intFromEnum(expected.cause), header.cause);
    try std.testing.expectEqual(
        @intFromEnum(failure_record.kind_of(expected.cause)),
        header.kind,
    );
    try std.testing.expectEqual(@intFromEnum(expected.outcome), header.outcome);
    try std.testing.expectEqual(@intFromEnum(expected.stage), header.stage);
    try std.testing.expectEqual(
        @intFromEnum(failure_record.SlotKind.request),
        header.slot_kind,
    );
    try std.testing.expectEqualStrings(expected.text, header.text());
    try std.testing.expectEqual(
        sidecar_harness.registry_checksum_compiled,
        header.registry_checksum,
    );
    try std.testing.expect(header.time_ms > 0);
    return header;
}

/// The line that hit `mark`, kept past `expect_hit`, which clears it.
fn line_copy(mark: marks.Mark, buffer: *[1024]u8) []const u8 {
    const line = mark.message();
    assert(line.len > 0);
    stdx.copy_disjoint(.exact, u8, buffer[0..line.len], line);
    return buffer[0..line.len];
}

fn page_reference(response: anytype) !u128 {
    return response.reference() orelse error.TestUnexpectedResult;
}

test "failures: a handler that threw: the page, the line and the record name one reference" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    const text = "[handle] .create_product: boom";
    h.sidecar.handle_fails = true;
    h.sidecar.fail_text = text;
    const mark = marks.check("given up:");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);

    const header = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .sidecar_failed,
        .outcome = .failed,
        .stage = .handle_pending,
        .text = text,
    });
    const application: u8 = @intFromEnum(failure_record.Kind.application);
    try std.testing.expectEqual(application, header.kind);
    // Inputs are not kept unless asked for.
    try std.testing.expectEqual(@as(u32, 0), header.call_len);
    try std.testing.expectEqual(@as(u32, 0), header.answer_len);
}

test "failures: an engine's call's failure notice carries the reference too" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.inject_post_call();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure_notice(.failed);
    const reference = try page_reference(response);
    try std.testing.expect(h.failure_find(reference) != null);
}

test "failures: a route that threw on two round trips is named by its text" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    const text = "[route] .create_order: no such cart";
    h.sidecar.route_prefetch_fails = true;
    h.sidecar.fail_text = text;
    const mark = marks.check("sidecar failed:");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);

    // The slot's operation is still the root: the record and the line
    // name the one the sidecar's text does.
    _ = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_order,
        .cause = .sidecar_failed,
        .outcome = .failed,
        .stage = .route_prefetch_pending,
        .text = text,
    });
}

test "failures: an answer the protocol does not allow is a violation, recorded" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, true);

    h.connect_sidecar();
    h.connect_http();
    // A page past what the SDK lets through.
    var answer = try Answer.init(1);
    defer answer.deinit();

    answer.write(Answer.insert_sql, &.{ "a", "code" });
    answer.int(u8, 0);
    answer.page(131_072);
    h.sidecar.handle_result_data = answer.data();
    const mark = marks.check("given up:");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);

    const header = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .answer_violation,
        .outcome = .failed,
        .stage = .handle_pending,
    });
    const protocol_kind: u8 = @intFromEnum(failure_record.Kind.protocol);
    try std.testing.expectEqual(protocol_kind, header.kind);
    // With inputs: the CALL the sidecar read and the answer it wrote.
    try expect_frames(&h, &header);
}

/// The record's frames are the CALL the simulated sidecar read and the
/// RESULT it wrote, byte for byte (by checksum).
fn expect_frames(h: *TestHarness, header: *const failure_record.SlotHeader) !void {
    try std.testing.expectEqual(h.sidecar.call_last_len, header.call_len);
    try std.testing.expectEqual(h.sidecar.answer_last_len, header.answer_len);
    const writer = &h.failures.?;
    const found = h.failure_find(header.reference).?;
    const frames = try std.testing.allocator.alloc(u8, failure_record.frames_size);
    defer std.testing.allocator.free(frames);

    try std.testing.expect(failure_record.slot_frames_read(
        writer.target,
        writer.slot_count,
        found.index,
        header,
        frames[0..failure_record.frames_size],
    ));
    try std.testing.expectEqual(h.sidecar.call_last_checksum, checksum(frames[0..header.call_len]));
    try std.testing.expectEqual(
        h.sidecar.answer_last_checksum,
        checksum(frames[header.call_len..][0..header.answer_len]),
    );
}

test "failures: a write that fails is recorded with the CALL the sidecar was sent" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, true);

    h.connect_sidecar();
    h.connect_http();
    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    try std.testing.expect(h.storage.execute(row, .{}));
    h.sidecar.write_sql = row;
    const mark = marks.check("given up:");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);

    const header = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .write_failed,
        .outcome = .failed,
        .stage = .execute_writes,
        // What SQLite said, which write, and its SQL.
        .text = "UNIQUE constraint failed: login_codes.email, in write 1: " ++ row,
    });
    try std.testing.expect(header.call_len > 0);
    try expect_frames(&h, &header);
}

test "failures: a sidecar that does not answer in time" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    const mark = marks.check("given up:");
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    // The sidecar is not ticked: it never answers.
    h.run_server_until(TestHarness.sidecar_disconnected);
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.nothing_applied);

    const header = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .time_limit,
        .outcome = .nothing_applied,
        .stage = .handle_pending,
    });
    // The CALL took the time limit, to the tick: the close that gave
    // it up came after it.
    try std.testing.expectEqual(
        @as(?failure_record.Duration, .{
            .ticks = constants.sidecar_response_timeout_ticks,
            .tick_ms = constants.tick_ms,
        }),
        header.duration(),
    );
}

test "failures: a sidecar that dies mid-request" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    const mark = marks.check("given up:");
    h.inject_post();
    h.run_until(TestHarness.handler_pending);
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.nothing_applied);

    const header = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .sidecar_closed,
        .outcome = .nothing_applied,
        .stage = .handle_pending,
    });
    // Recorded after its process's connection closed: it still names
    // the code that process stated, kept until the slots it held were
    // recorded, and the channel holds none after.
    try std.testing.expect(h.sidecar.handlers_fingerprint != 0);
    try std.testing.expectEqual(h.sidecar.handlers_fingerprint, header.handlers_fingerprint);
    try std.testing.expectEqual(@as(u128, 0), h.server.sidecar_channels[0].handlers_fingerprint);
}

test "failures: a request that succeeds is not recorded, and has no reference" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, true);

    h.connect_sidecar();
    h.connect_http();
    const mark = marks.check("given up:");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_not_hit();
    try response.expect_ok();
    try std.testing.expectEqual(@as(?u128, null), response.reference());
    const writer = &h.failures.?;
    try std.testing.expectEqual(@as(u32, 0), failure_record.count_valid(
        writer.target,
        writer.slot_count,
    ));
    try std.testing.expectEqual(@as(u64, 0), writer.written);
}

test "failures: a failure answered before a slot is taken has no reference and no record" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    // No sidecar: the request is answered at once, with no slot.
    h.connect_http();
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(?u128, null), response.reference());
    try std.testing.expectEqual(@as(u64, 0), h.failures.?.written);
}

test "failures: every failure takes a reference of its own" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    var references: [3]u128 = undefined;
    for (&references) |*reference| {
        h.inject_post();
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try response.expect_failure(.failed);
        reference.* = try page_reference(response);
        h.prepare_next_request();
    }
    try std.testing.expect(references[0] != references[1]);
    try std.testing.expect(references[1] != references[2]);
    try std.testing.expect(references[0] != references[2]);
    for (references) |reference| try std.testing.expect(h.failure_find(reference) != null);
    try std.testing.expectEqual(@as(u64, 3), h.failures.?.written);
}

// =====================================================================
// A write the schema refuses: the example's CHECK constraints
// (`examples/ecommerce-ts/schema.sql`). The whole operation is rolled
// back, its record names the constraint, and the server serves on.
// =====================================================================

const lamp_insert = sidecar_harness.lamp_insert;
const lamp_version_bump = sidecar_harness.lamp_version_bump;
const lamp_oversell = sidecar_harness.lamp_oversell;
const lamp_read = sidecar_harness.lamp_read;
const CookieIdentity = @import("framework/auth.zig").CookieIdentity;

/// The lamp as it was made: nothing of a refused operation remains.
fn expect_lamp_untouched(h: *TestHarness) !void {
    const lamp = lamp_read(h);
    try std.testing.expectEqual(@as(i64, 1), lamp.inventory);
    try std.testing.expectEqual(@as(i64, 1), lamp.version);
}

/// The server still serves: a mutation that writes is answered and
/// committed.
fn expect_serving(h: *TestHarness) !void {
    const version_before = lamp_read(h).version;
    h.sidecar.write_sql = lamp_version_bump;
    h.sidecar.write_sql_second = null;
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.session = .none;
    h.prepare_next_request();
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expectEqual(version_before + 1, lamp_read(h).version);
    try std.testing.expect(h.server.sidecar_any_ready());
}

test "failures: a request whose write breaks a CHECK: nothing applied, the constraint named" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, true);
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(lamp_insert, .{}));
    // A write the schema allows, then one it refuses, with a worker
    // dispatched and a sign-in: none of it may remain.
    h.sidecar.write_sql = lamp_version_bump;
    h.sidecar.write_sql_second = lamp_oversell;
    h.sidecar.dispatch_worker_name = sidecar_harness.worker_name;
    h.sidecar.session = .{ .sign_in = 0x00112233445566778899aabbccddeeff };
    const wal_op_before = h.wal.?.op;

    const mark = marks.check("given up:");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    // The browser is told nothing was applied, with the reference.
    try response.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "<div>sim</div>") == null);
    // No session was set: the sign-in was rolled back with the rest.
    try std.testing.expectEqual(@as(?CookieIdentity, null), try response.cookie());

    // The record: the application's, naming the constraint and the write.
    comptime assert(failure_record.kind_of(.write_failed) == .application);
    _ = try expect_recorded(&h, try page_reference(response), line, .{
        .operation = .create_product,
        .cause = .write_failed,
        .outcome = .failed,
        .stage = .execute_writes,
        .text = sidecar_harness.lamp_oversell_refused ++ ", in write 2: " ++ lamp_oversell,
    });

    // Nothing applied: the first write, the log entry, the dispatch.
    try expect_lamp_untouched(&h);
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    try expect_serving(&h);
    try std.testing.expectEqual(wal_op_before + 1, h.wal.?.op);
}

test "failures: a write whose conflict clause is ROLLBACK ends the transaction; nothing remains" {
    // `UPDATE OR ROLLBACK` (or `ON CONFLICT ROLLBACK` in a schema): SQLite
    // rolls the transaction back itself when the constraint fails. The
    // server's own rollback then has none to end, and must not try.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, true);
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(lamp_insert, .{}));
    const oversell_rolling_back =
        "UPDATE OR ROLLBACK products SET inventory = inventory - 5 WHERE id = 'lamp';";
    h.sidecar.write_sql = lamp_version_bump;
    h.sidecar.write_sql_second = oversell_rolling_back;
    const wal_op_before = h.wal.?.op;

    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.failed);
    const header = h.failure_newest().?;
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.write_failed), header.cause);
    try std.testing.expectEqualStrings(
        sidecar_harness.lamp_oversell_refused ++ ", in write 2: " ++ oversell_rolling_back,
        header.text(),
    );
    try expect_lamp_untouched(&h);
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expect(!h.storage.in_transaction());

    try expect_serving(&h);
}

test "failures: a named operation whose write breaks a CHECK: nothing applied, named" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, true);
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(lamp_insert, .{}));
    const dispatch_op = try h.dispatch_worker() - 1;
    const wal_op_before = h.wal.?.op;
    h.sidecar.write_sql = lamp_version_bump;
    h.sidecar.write_sql_second = lamp_oversell;

    h.worker_answer(answer_named);
    try named_handled(&h);
    // The failure operation that follows writes nothing.
    h.sidecar.write_sql = null;
    h.sidecar.write_sql_second = null;
    try std.testing.expect(h.worker_lifecycle_settles());

    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    const slot_kind: u8 = @intFromEnum(failure_record.SlotKind.submitted);
    try std.testing.expectEqual(slot_kind, header.slot_kind);
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.write_failed), header.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.Kind.application), header.kind);
    try std.testing.expectEqual(dispatch_op, header.dispatch_op);
    try std.testing.expectEqual(@as(u32, 1), header.attempt);
    try std.testing.expectEqualStrings(
        sidecar_harness.lamp_oversell_refused ++ ", in write 2: " ++ lamp_oversell,
        header.text(),
    );
    // Nothing of the named operation: its writes rolled back. The log
    // holds the run's end and its named operation's failure (two
    // entries 5), and the failure operation's commit, which ended the
    // dispatch.
    try expect_lamp_untouched(&h);
    try std.testing.expectEqual(wal_op_before + 3, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);

    try expect_serving(&h);
}

// =====================================================================
// Workers: a run that failed, an operation it named that did not commit.
// =====================================================================

const constants = @import("framework/constants.zig");
const protocol = @import("framework/protocol.zig");
const worker_operation = sidecar_harness.worker_operation;
const worker_named = sidecar_harness.worker_named;

const answer_named: sidecar_harness.WorkerAnswer = .{ .named = .{
    .operation = worker_named,
    .id = sidecar_harness.worker_dispatch_id,
    .data = "{\"charge_id\":\"ch_1\"}",
} };

/// A named RESULT whose data is one byte over `worker_result_max`: no
/// RESULT a worker host gives.
const result_too_large = [_]u8{0} ++
    std.mem.toBytes(std.mem.nativeToBig(protocol.OperationValue, @intFromEnum(worker_named))) ++
    std.mem.toBytes(std.mem.nativeToLittle(u128, sidecar_harness.worker_dispatch_id)) ++
    ("x" ** (constants.worker_result_max + 1));

/// Run until the handle CALL of the operation the run named has been
/// answered, and no further.
fn named_handled(h: *TestHarness) !void {
    const handled = h.sidecar.submitted_handle_calls + 1;
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (h.sidecar.submitted_handle_calls == handled) return;
    }
    return error.TestUnexpectedResult;
}

/// The run has ended and what it submitted has run: a run stopped at
/// its deadline may still hold its worker slot.
fn submitted_settled(h: *TestHarness) bool {
    return h.server.pending_index.len == 0 and h.pipeline_idle();
}

/// The one record a worker's run left: its own reference (the one its
/// line printed), its dispatch, its attempt and its cause.
fn expect_worker_run(
    h: *TestHarness,
    line: []const u8,
    cause: failure_record.Cause,
    text: []const u8,
    dispatch_op: u64,
    attempt: u32,
) !void {
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    var hex_buffer: [32]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buffer, "{x:0>32}", .{header.reference}) catch
        unreachable;
    try std.testing.expectEqualStrings(hex, line["ref=".len..][0..32]);
    const slot_kind: u8 = @intFromEnum(failure_record.SlotKind.worker_run);
    try std.testing.expectEqual(slot_kind, header.slot_kind);
    try std.testing.expectEqual(@intFromEnum(cause), header.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.kind_of(cause)), header.kind);
    try std.testing.expectEqual(@intFromEnum(worker_operation), header.operation);
    try std.testing.expectEqual(@as(u8, 0), header.stage);
    try std.testing.expectEqual(dispatch_op, header.dispatch_op);
    try std.testing.expectEqual(@as(u32, 0), header.dispatch_index);
    try std.testing.expectEqual(attempt, header.attempt);
    try std.testing.expectEqualStrings(text, header.text());
}

const RunFault = enum { threw, result_too_large, queries_too_many, deadline };

fn worker_run_fault(fault: RunFault) !void {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    // The dispatch is the log entry before the one the log will write next.
    const dispatch_op = try h.dispatch_worker() - 1;
    const index = h.worker_in_flight_index().?;
    // The request that dispatched it succeeded: nothing recorded.
    try std.testing.expectEqual(@as(u32, 0), h.failures_count());

    const timeout_ticks = App.worker_timeout_ticks(worker_operation);
    const mark = marks.check("worker failed: .");
    switch (fault) {
        .threw => h.worker_answer(.{ .threw = "card declined" }),
        .result_too_large => h.worker_answer(.{ .raw = result_too_large }),
        .queries_too_many => {
            for (0..constants.worker_queries_max + 1) |query_id| {
                _ = sidecar_harness.worker_query(&h, @intCast(query_id), "SELECT 1");
            }
        },
        .deadline => for (0..timeout_ticks) |_| h.tick_all(),
    }
    h.run_until(submitted_settled);
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    // One record for the run; its failure operation committed, and is
    // not one.
    try expect_worker_run(&h, line, switch (fault) {
        .threw => .worker_failed,
        .result_too_large => .answer_violation,
        .queries_too_many => .worker_queries_too_many,
        .deadline => .worker_deadline,
    }, if (fault == .threw) "card declined" else "", dispatch_op, 1);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    // Timed from its CALL: a deadline to its timeout exactly, an answer
    // to when it arrived, within the timeout.
    const duration = h.failure_newest().?.duration().?;
    try std.testing.expectEqual(constants.tick_ms, duration.tick_ms);
    if (fault == .deadline) {
        try std.testing.expectEqual(timeout_ticks, duration.ticks);
    } else {
        try std.testing.expect(duration.ticks < timeout_ticks);
    }
    // A run the server ended (its deadline, a query past the most) is
    // stopped: its process says it is free.
    if (fault == .deadline or fault == .queries_too_many) h.worker_stopped_answer(index);
    try std.testing.expect(h.worker_lifecycle_settles());
    // A run the server stopped, or whose answer broke the protocol,
    // leaves its process replaced; one that threw keeps it (the
    // adapters' contract, 2.7).
    const kills: usize = if (fault == .threw) 0 else 1;
    try std.testing.expectEqual(kills, h.kills().len);
}

test "failures: a worker's run that did not return is recorded once, under its own reference" {
    for (std.enums.values(RunFault)) |fault| try worker_run_fault(fault);
}

test "failures: a worker cut off by its process's end is recorded for that run, which ends" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    // The dispatch is the log entry before the one the log will write next.
    const dispatch_op = try h.dispatch_worker() - 1;
    const index = h.worker_in_flight_index().?;
    const id = h.server.worker_dispatch.entries[index].dispatch_id();
    const process = h.server.worker_dispatch.entries[index].owner;
    const mark = marks.check("worker failed: .");
    h.worker_process_close(process);
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try expect_worker_run(&h, line, .worker_process_ended, "", dispatch_op, 1);

    // It is not run again: its failure operation commits, and nothing
    // more is recorded.
    h.connect_workers();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id));
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
}

test "failures: an operation a run named that does not commit is recorded with its dispatch" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, true);

    h.connect_sidecar();
    h.connect_http();
    // The dispatch is the log entry before the one the log will write next.
    const dispatch_op = try h.dispatch_worker() - 1;
    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_taken;
    const mark = marks.check("given up:");
    h.worker_answer(answer_named);
    try named_handled(&h);
    const call_len = h.sidecar.call_last_len;
    h.sidecar.write_sql = null;
    try std.testing.expect(h.worker_lifecycle_settles());
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();

    // The named operation's record. Its failure operation committed:
    // no record.
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    var hex_buffer: [32]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buffer, "{x:0>32}", .{header.reference}) catch
        unreachable;
    try std.testing.expectEqualStrings(hex, line["ref=".len..][0..32]);
    const slot_kind: u8 = @intFromEnum(failure_record.SlotKind.submitted);
    try std.testing.expectEqual(slot_kind, header.slot_kind);
    try std.testing.expectEqual(@intFromEnum(worker_named), header.operation);
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.write_failed), header.cause);
    try std.testing.expectEqual(dispatch_op, header.dispatch_op);
    try std.testing.expectEqual(@as(u32, 1), header.attempt);
    // Inputs kept: the named operation's handle CALL.
    try std.testing.expectEqual(call_len, header.call_len);
    try std.testing.expectEqual(
        App.worker_failure(worker_operation),
        h.sidecar.submitted_handle_last.?.operation,
    );
}

// =====================================================================
// A query for one row (`db.query`) that finds a second.
// =====================================================================

const login_codes_two =
    "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', '1', 1), ('b', '2', 2);";

test "failures: a two-trip query for one row that finds two fails the request, not its handle" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(login_codes_two, .{}));
    h.sidecar.route_query_sql = "SELECT email FROM login_codes";
    h.sidecar.route_query_one = true;
    const mark = marks.check("given up:");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);
    // route_prefetch, and no handle after it.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    try std.testing.expect(h.server.sidecar_any_ready());
    // create_order's first key, as the build has it.
    const key = App.prefetch_keys[@intFromEnum(App.Operation.create_order)][0];
    var text_buffer: [256]u8 = undefined;
    _ = try expect_recorded(&h, try page_reference(response), line, .{
        .operation = .create_order,
        .cause = .query_several_rows,
        .outcome = .failed,
        .stage = .execute_route_prefetch,
        .text = try std.fmt.bufPrint(&text_buffer, "[prefetch] .create_order: \"{s}\", a query " ++
            "for one row, found a second (read a list with queryAll): " ++
            "SELECT email FROM login_codes", .{key}),
    });

    // One row is what it is for.
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes WHERE email = 'b';", .{}));
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
}

test "failures: a query that asks for the time says what to write instead" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);
    h.connect_sidecar();
    h.connect_http();
    const words = "the SQL asks for the current time ('now', a date function given no time, or " ++
        "a column's default): pass the action's time, ctx.now, as a parameter";
    h.sidecar.route_query_sql = "SELECT date('now') AS day";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const read = h.wait_response() orelse return error.TestUnexpectedResult;
    try read.expect_failure(.failed);
    const record = h.failure_newest().?;
    const key = App.prefetch_keys[@intFromEnum(App.Operation.create_order)][0];
    var buffer: [512]u8 = undefined;
    const cause_read: failure_record.Cause = .query_failed;
    try std.testing.expectEqual(@intFromEnum(cause_read), record.cause);
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&buffer, "[prefetch] .create_order: \"{s}\", " ++ words ++
            ": SELECT date('now') AS day", .{key}),
        record.text(),
    );
}

test "failures: a one-trip query for one row that finds two is not run again in two trips" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);
    h.connect_sidecar();
    h.connect_http();
    // The shop's schema has no such query: every id is a primary key.
    // Nor could a table with a REFERENCES to it stay.
    h.storage.script_execute("DROP TABLE collection_members;");
    h.storage.script_execute("DROP TABLE products;");
    h.storage.script_execute("CREATE TABLE products (id);");
    const id = "aabbccdd11223344aabbccdd11223344";
    const row = "INSERT INTO products (id) VALUES ('" ++ id ++ "');";
    for (0..2) |_| try std.testing.expect(h.storage.execute(row, .{}));

    const mark = marks.check("given up:");
    h.io.inject_post(TestHarness.http_slot, "/products", "{\"id\":\"" ++ id ++ "\"}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);
    // No CALL at all: two trips would have asked the sidecar for its
    // route, and run the same query again.
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    _ = try expect_recorded(&h, try page_reference(response), line, .{
        .operation = .create_product,
        .cause = .query_several_rows,
        .outcome = .failed,
        .stage = .prefetch,
        .text = "[prefetch] .create_product: \"existing\", a query for one row, found a second " ++
            "(read a list with queryAll): SELECT id FROM products WHERE id = ?1",
    });

    try std.testing.expect(h.storage.execute("DELETE FROM products WHERE rowid = 2;", .{}));
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, "/products", "{\"id\":\"" ++ id ++ "\"}");
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
}

test "failures: a submitted operation's query for one row that finds two fails it" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, false);
    h.connect_sidecar();
    h.connect_http();
    const dispatch_op = try h.dispatch_worker() - 1;
    try std.testing.expect(h.storage.execute(login_codes_two, .{}));
    const sql = "SELECT email FROM login_codes";
    // One query of no parameters for one row, and its name.
    h.sidecar.submitted_declarations = &([_]u8{ 1, 0, 0, sql.len } ++ sql.* ++
        [_]u8{ 0, 1, 1, 'k', 0 });
    h.worker_answer(answer_named);
    for (0..TestHarness.max_wait_ticks) |_| {
        // Answered: the failure operation's prefetch, next, asks nothing.
        if (h.sidecar.submitted_prefetch_calls == 1) h.sidecar.submitted_declarations = null;
        if (h.failures_count() == 1) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    // Its handle never ran; the dispatch's failure operation does.
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_handle_calls);
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(
        App.worker_failure(worker_operation),
        h.sidecar.submitted_handle_last.?.operation,
    );

    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    const slot_kind: u8 = @intFromEnum(failure_record.SlotKind.submitted);
    try std.testing.expectEqual(slot_kind, header.slot_kind);
    try std.testing.expectEqual(@intFromEnum(worker_named), header.operation);
    const cause: failure_record.Cause = .query_several_rows;
    try std.testing.expectEqual(@intFromEnum(cause), header.cause);
    try std.testing.expectEqual(dispatch_op, header.dispatch_op);
}

// =====================================================================
// How long a CALL took, and the development page.
// =====================================================================

test "failures: a CALL answered after N ticks records N, failure or call record" {
    for ([_]u32{ 0, 1, 7, 120 }) |ticks| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record_calls(slot_count);

        h.connect_sidecar();
        h.connect_http();
        for ([_]bool{ true, false }) |fails| {
            h.sidecar.handle_fails = fails;
            h.inject_post();
            h.run_server_until(TestHarness.handler_pending);
            // The server ticks on, the sidecar does not: then it answers,
            // and the server takes the answer without a tick.
            for (0..ticks) |_| h.tick_server();
            h.sidecar.tick();
            h.server.poll();
            const response = h.wait_response() orelse return error.TestUnexpectedResult;
            const header = h.failure_newest().?;
            if (fails) {
                try response.expect_failure(.failed);
                try std.testing.expectEqual(try page_reference(response), header.reference);
            } else {
                try response.expect_ok();
                try std.testing.expect(header.answered());
            }
            try std.testing.expectEqual(
                @as(?failure_record.Duration, .{ .ticks = ticks, .tick_ms = constants.tick_ms }),
                header.duration(),
            );
            h.connect_http();
        }
    }
}

/// A handler's error text that tries to leave its place on the page:
/// HTML, quotes, and an event's end followed by an event of its
/// own.
const hostile_text = "[handle] .create_product: </pre></section></div>" ++
    "<script>alert('x')</script>\"&\n\nevent: kissly\n" ++
    "data: at 0\r\ndata: html <p>owned</p>\n\n";

const hostile_escaped = "[handle] .create_product: &lt;/pre&gt;&lt;/section&gt;&lt;/div&gt;" ++
    "&lt;script&gt;alert(&#39;x&#39;)&lt;/script&gt;&quot;&amp;&#10;&#10;event: " ++
    "kissly&#10;data: at 0&#13;&#10;" ++
    "data: html &lt;p&gt;owned&lt;/p&gt;&#10;&#10;";

fn expect_contains(body: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, body, part) == null) {
        std.debug.print("not found: {s}\nin: {s}\n", .{ part, body });
        return error.TestUnexpectedResult;
    }
}

test "failures: the development page shows the record, both forms, its error text escaped" {
    for ([_]bool{ false, true }) |is_call| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(slot_count, true);
        h.failures_on_page("my shop/tiger_web.db");

        h.connect_sidecar();
        h.connect_http();
        h.sidecar.handle_fails = true;
        h.sidecar.fail_text = hostile_text;
        if (is_call) h.inject_post_call() else h.inject_post();
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        if (is_call) {
            try response.expect_failure_notice(.failed);
        } else {
            try response.expect_failure(.failed);
        }
        const reference = try page_reference(response);
        const header = h.failure_find(reference).?.header;
        try std.testing.expectEqualStrings(hostile_text, header.text());

        var hex_buffer: [32]u8 = undefined;
        const hex = std.fmt.bufPrint(&hex_buffer, "{x:0>32}", .{reference}) catch unreachable;
        var duration_buffer: [failure_record.Duration.text_max]u8 = undefined;
        var duration_stream = std.io.fixedBufferStream(&duration_buffer);
        try header.duration().?.write(duration_stream.writer());
        var line_buffer: [256]u8 = undefined;
        const body = response.body;
        try expect_contains(body, "action     .create_product&#10;stage      handle_pending" ++
            "&#10;cause      sidecar_failed (application)&#10;applied    nothing&#10;");
        try expect_contains(body, try std.fmt.bufPrint(&line_buffer, "call took  {s}&#10;", .{
            duration_stream.getWritten(),
        }));
        try expect_contains(body, "error      " ++ hostile_escaped ++ "</pre>");
        try expect_contains(body, try std.fmt.bufPrint(
            &line_buffer,
            "tiger-web failures &#39;my shop/tiger_web.db&#39; {s}</pre>",
            .{hex},
        ));
        try expect_contains(body, try std.fmt.bufPrint(
            &line_buffer,
            "tiger-web replay &#39;my shop/tiger_web.db&#39; {s}</pre>",
            .{hex},
        ));
        // Nothing of the text is markup, or a line of the event stream.
        try std.testing.expect(std.mem.indexOf(u8, body, "<script") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "<p>owned") == null);
        if (is_call) {
            const event_head = "event: kissly\ndata: at ";
            try std.testing.expect(std.mem.startsWith(u8, body, event_head));
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, body, "\nevent:"));
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, "\ndata:"));
            try std.testing.expect(std.mem.indexOfScalar(u8, body, '\r') == null);
            try std.testing.expect(std.mem.endsWith(u8, body, "</section></div>\n\n"));
        } else {
            try std.testing.expect(std.mem.endsWith(u8, body, "</section></body>\n</html>\n"));
        }
    }
}

test "failures: the development page of a request with no slot says it has no record" {
    for ([_]bool{ false, true }) |is_call| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(slot_count, true);
        h.failures_on_page("tiger_web.db");

        // No sidecar: answered at once, with no slot.
        h.connect_http();
        if (is_call) h.inject_post_call() else h.inject_post();
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        const outcome: ?failure_page.Outcome = .nothing_applied;
        try std.testing.expectEqual(outcome, response.failure());
        try std.testing.expectEqual(@as(?u128, null), response.reference());
        try expect_contains(response.body, "No record: this request was answered before it " ++
            "held a slot");
        try std.testing.expect(std.mem.indexOf(u8, response.body, "tiger-web failures") == null);
        try std.testing.expectEqual(@as(u64, 0), h.failures.?.written);
    }
}

test "failures: without --failures-on-page an answer is the production one, byte for byte" {
    const Case = struct { call: bool, sidecar: bool };
    const cases = [_]Case{
        .{ .call = false, .sidecar = true },
        .{ .call = true, .sidecar = true },
        .{ .call = false, .sidecar = false },
        .{ .call = true, .sidecar = false },
    };
    for (cases) |case| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        // Every input kept, and every call: still nothing on the page.
        try h.failures_record_calls(slot_count);

        if (case.sidecar) h.connect_sidecar();
        h.connect_http();
        h.sidecar.handle_fails = true;
        h.sidecar.fail_text = hostile_text;
        if (case.call) h.inject_post_call() else h.inject_post();
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        const outcome: failure_page.Outcome = if (case.sidecar) .failed else .nothing_applied;
        try std.testing.expectEqual(@as(?failure_page.Outcome, outcome), response.failure());

        var expected: [failure_page.engine_response_size_max]u8 = undefined;
        const reference = response.reference();
        const len = if (case.call) failure_page.write_engine(
            &expected,
            .of(outcome),
            App.engine_build,
            null,
            null,
            reference,
            null,
        ) else failure_page.write(&expected, outcome, .outcome, null, reference);
        const head_end = std.mem.indexOf(u8, expected[0..len], "\r\n\r\n").? + 4;
        const expected_body = expected[head_end..len];
        try std.testing.expectEqualStrings(expected_body, response.body);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "boom") == null);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "create_product") == null);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "tiger-web failures") == null);
        try std.testing.expect(std.mem.indexOf(u8, response.body, "data-tiger-web-record") == null);
    }
}

test "failures: a refusal with a write it does not keep: an application's failure, recorded" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    var answer = try Answer.init_status("version_conflict", 0, 1);
    defer answer.deinit();

    answer.write(Answer.insert_sql, &.{ "a", "code" });
    answer.int(u8, 0);
    answer.page(16);
    h.sidecar.handle_result_data = answer.data();
    const mark = marks.check("given up:");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    var line_buffer: [1024]u8 = undefined;
    const line_kept = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try response.expect_failure(.failed);

    const header = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .refusal_unkept,
        .outcome = .failed,
        .stage = .handle_pending,
    });
    const application: u8 = @intFromEnum(failure_record.Kind.application);
    try std.testing.expectEqual(application, header.kind);
    h.sidecar.handle_result_data = null;
}

// =====================================================================
// A failure's class (protocol 26), and piece 9.5's stop.
// =====================================================================

/// A request whose handle_render the sidecar answers with a failure of
/// `class`, answered `failed`: its reference.
fn request_failed_of_class(h: *TestHarness, class: protocol.FailureClass) !u128 {
    h.sidecar.handle_fails = true;
    h.sidecar.fail_class = class;
    h.sidecar.fail_text = "[handle] .create_product: why";
    defer {
        h.sidecar.handle_fails = false;
        h.sidecar.fail_class = .threw;
        h.sidecar.fail_text = null;
    }

    const mark = marks.check("sidecar failed: .");
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try response.expect_failure(.failed);
    return page_reference(response);
}

test "failures: a failure of each class fails its CALL, and its process answers the next" {
    // A throw, an assertion, a limit and a CALL the SDK could not read
    // (the adapters' contract, 2.7; decision 60): each fails its
    // request, nothing applied, recorded under the cause of its class
    // with the text after the class byte; the process is not given up
    // on, and answers the next CALL.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);
    h.connect_sidecar();
    h.connect_http();
    const process = h.sidecar.process;
    assert(process != 0);
    for (std.enums.values(protocol.FailureClass)) |class| {
        const calls = h.sidecar.calls_processed;
        const reference = try request_failed_of_class(&h, class);
        const found = h.failure_find(reference) orelse return error.TestUnexpectedResult;
        const cause = failure_record.Cause.of_class(class, false);
        try std.testing.expectEqual(@intFromEnum(cause), found.header.cause);
        try std.testing.expectEqual(@intFromEnum(failure_record.kind_of(cause)), found.header.kind);
        try std.testing.expectEqual(protocol.protocol_version, found.header.protocol_version);
        try std.testing.expectEqualStrings("[handle] .create_product: why", found.header.text());
        // Not a violation: the process is kept.
        try std.testing.expect(h.server.sidecar_any_ready());
        try std.testing.expectEqual(@as(usize, 0), h.kills().len);
        try std.testing.expect(h.server.stop == null);

        h.prepare_next_request();
        h.inject_post();
        const answered = h.wait_response() orelse return error.TestUnexpectedResult;
        try answered.expect_ok();
        try std.testing.expectEqual(calls + 2, h.sidecar.calls_processed);
        try std.testing.expectEqual(process, h.sidecar.process);
        h.prepare_next_request();
    }
}

test "failures: a failure with no class, or a byte that is no class, breaks the protocol" {
    for ([_]?[]const u8{ null, "\x00why", "\x05why" }) |data| {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(slot_count, false);
        h.connect_sidecar();
        h.connect_http();
        h.sidecar.handle_fails = true;
        // None at all: an empty failure; or the bytes given, as they are.
        h.sidecar.fail_class = null;
        h.sidecar.fail_text = data orelse "";
        const mark = marks.check("a failure with no class of protocol");
        h.inject_post();
        const response = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try response.expect_failure(.failed);
        const found = h.failure_find(try page_reference(response)) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            @intFromEnum(failure_record.Cause.answer_violation),
            found.header.cause,
        );
        // Its process is given up on, as for any violation.
        try std.testing.expectEqual(@as(usize, 1), h.kills().len);
    }
}

/// Tick until the server stops, at most `ticks_max` ticks: whether it
/// did. A stopped server is not ticked again (main.zig exits).
fn tick_until_stop(h: *TestHarness, ticks_max: u32) bool {
    for (0..ticks_max) |_| {
        if (h.server.stop != null) return true;
        h.tick_all();
    }
    return h.server.stop != null;
}

test "failures: on a development server an assertion stops it, once recorded and its page sent" {
    // Piece 9.5 (`--failures-on-page`): the record is written, the
    // failure page sent, then the server stops (`Stop.assertion`, its
    // own exit code). A throw, a limit and a CALL not read do not stop
    // it; nor does an assertion on a server that is not one.
    {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(slot_count, false);
        h.failures_on_page("tiger_web.db");
        h.connect_sidecar();
        h.connect_http();
        for ([_]protocol.FailureClass{ .threw, .limit, .call_unreadable }) |class| {
            _ = try request_failed_of_class(&h, class);
            try std.testing.expect(!tick_until_stop(&h, 20));
            try std.testing.expect(h.server.assertion_stop == null);
            h.prepare_next_request();
        }
        // The assertion: its page came whole (the response was read
        // before the stop), and its record is there.
        const reference = try request_failed_of_class(&h, .assertion);
        try std.testing.expect(h.server.assertion_stop != null);
        const found = h.failure_find(reference) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            @intFromEnum(failure_record.Cause.sidecar_assertion),
            found.header.cause,
        );
        try std.testing.expect(tick_until_stop(&h, 20));
        try std.testing.expectEqual(sidecar_harness.Server.Stop.assertion, h.server.stop.?);
    }
    {
        var h: TestHarness = undefined;
        try h.init();
        defer h.deinit();

        try h.failures_record(slot_count, false);
        h.connect_sidecar();
        h.connect_http();
        _ = try request_failed_of_class(&h, .assertion);
        try std.testing.expect(h.server.assertion_stop == null);
        try std.testing.expect(!tick_until_stop(&h, 20));
        // And the process answers the next.
        h.prepare_next_request();
        h.inject_post();
        const answered = h.wait_response() orelse return error.TestUnexpectedResult;
        try answered.expect_ok();
    }
}

test "failures: on a development server a worker's assertion stops it, once recorded" {
    // There is no page: the record, then the stop. Its class is the
    // record's (C-S6); the failure operation is told `threw`.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, false);
    h.failures_on_page("tiger_web.db");
    h.connect_sidecar();
    h.connect_http();
    // A throw first: recorded, and the server goes on.
    _ = try h.dispatch_worker();
    h.worker_answer(.{ .threw = "card declined" });
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expect(h.server.stop == null);
    try std.testing.expect(h.server.assertion_stop == null);
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);

    h.prepare_next_request();
    _ = try h.dispatch_worker();
    h.worker_answer(.{ .failed = .{ .class = .assertion, .text = "at worker.ts:12" } });
    try std.testing.expect(tick_until_stop(&h, 50));
    try std.testing.expectEqual(sidecar_harness.Server.Stop.assertion, h.server.stop.?);
    const record = h.failure_newest().?;
    try std.testing.expectEqual(
        @intFromEnum(failure_record.Cause.sidecar_assertion),
        record.cause,
    );
    try std.testing.expectEqual(@intFromEnum(failure_record.SlotKind.worker_run), record.slot_kind);
    try std.testing.expectEqualStrings("at worker.ts:12", record.text());
}
