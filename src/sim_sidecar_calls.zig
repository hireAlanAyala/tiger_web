//! Sidecar sim tests: call records (`--failures-calls`, what `tiger-web
//! dev` keeps). Every CALL the sidecar answered and the server took is
//! recorded once, with its frames, under its operation's reference: a
//! request's one CALL, or both of two round trips or of a reroute; a
//! submitted operation's two, a cron's run's, a stream's re-render's. A CALL whose
//! operation failed is in the failure's record and in no other. Without
//! the flag no call is recorded. Each record names the fingerprint of
//! the code of the process that answered it, as its READY stated.

const std = @import("std");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const streams = @import("sim_sidecar_streams.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const failure_record = @import("framework/failure_record.zig");
const checksum = @import("framework/checksum.zig").checksum;
const TestHarness = sidecar_harness.TestHarness;
const two_trips_path = sidecar_harness.two_trips_path;

const SlotHeader = failure_record.SlotHeader;

const slot_count = 16;

const product_path = "/products/aabbccdd11223344aabbccdd11223344";
const row_insert = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";

/// The records of `reference`, oldest first, their headers in `headers`.
fn records_of(h: *TestHarness, reference: u128, headers: []SlotHeader) ![]SlotHeader {
    const writer = &h.failures.?;
    var found_buffer: [slot_count]failure_record.Found = undefined;
    const found =
        failure_record.find_all(writer.target, writer.slot_count, reference, &found_buffer);
    try std.testing.expect(found.len <= headers.len);
    for (found, headers[0..found.len]) |record, *header| {
        const read = failure_record.slot_header_read(
            writer.target,
            writer.slot_count,
            record.index,
            header,
        );
        try std.testing.expectEqual(failure_record.SlotRead.valid, read);
    }
    return headers[0..found.len];
}

/// What a call record is expected to say.
const Expected = struct {
    slot_kind: failure_record.SlotKind,
    stage: failure_record.Stage,
    call_number: u8,
    /// The CALL, by its place in the simulated sidecar's log of the
    /// CALLs it ran (`frames_seen`).
    seen: u32,
};

/// `header` is a call record of `expected`, its frames the CALL and the
/// answer the simulated sidecar read and wrote, byte for byte (by
/// checksum).
fn expect_call(h: *TestHarness, header: *const SlotHeader, expected: Expected) !void {
    try std.testing.expect(header.answered());
    try std.testing.expectEqual(@as(u8, 0), header.cause);
    try std.testing.expectEqual(@as(u8, 0), header.kind);
    try std.testing.expectEqual(@as(u16, 0), header.failure_text_len);
    try std.testing.expectEqual(@intFromEnum(expected.slot_kind), header.slot_kind);
    try std.testing.expectEqual(@intFromEnum(expected.stage), header.stage);
    try std.testing.expectEqual(expected.call_number, header.call_number);
    try std.testing.expect(header.time_ms > 0);
    try std.testing.expectEqual(
        sidecar_harness.registry_checksum_compiled,
        header.registry_checksum,
    );
    try expect_frames(h, header, expected.seen);
}

fn expect_frames(h: *TestHarness, header: *const SlotHeader, seen_index: u32) !void {
    assert(seen_index < h.sidecar.frames_seen_count);
    const seen = &h.sidecar.frames_seen[seen_index];
    try std.testing.expect(seen.answer_len > 0);
    try std.testing.expectEqual(seen.call_len, header.call_len);
    try std.testing.expectEqual(seen.answer_len, header.answer_len);
    const writer = &h.failures.?;
    const index = slot_of(h, header);
    const frames = try std.testing.allocator.create([failure_record.frames_size]u8);
    defer std.testing.allocator.destroy(frames);

    try std.testing.expect(failure_record.slot_frames_read(
        writer.target,
        writer.slot_count,
        index,
        header,
        frames,
    ));
    try std.testing.expectEqual(seen.call_checksum, checksum(frames[0..header.call_len]));
    try std.testing.expectEqual(
        seen.answer_checksum,
        checksum(frames[header.call_len..][0..header.answer_len]),
    );
}

/// The slot of the record `header` was read from.
fn slot_of(h: *TestHarness, header: *const SlotHeader) u32 {
    const index: u32 = @intCast(header.sequence % h.failures.?.slot_count);
    var read: SlotHeader = undefined;
    const writer = &h.failures.?;
    assert(failure_record.slot_header_read(writer.target, writer.slot_count, index, &read) ==
        .valid);
    assert(read.sequence == header.sequence);
    return index;
}

/// The newest CALL the simulated sidecar ran.
fn seen_last(h: *const TestHarness) u32 {
    assert(h.sidecar.frames_seen_count > 0);
    assert(h.sidecar.frames_seen_count <= h.sidecar.frames_seen.len);
    return h.sidecar.frames_seen_count - 1;
}

/// A server keeping call records, its sidecar ready, its crons run
/// before the record was begun.
fn harness_init(h: *TestHarness, wal: bool) !void {
    try h.init_options(.{ .wal = wal });
    h.connect_sidecar();
    try h.failures_record_calls(slot_count);
    h.connect_http();
}

test "calls: a request of one trip leaves one record, with what its writes went into" {
    var h: TestHarness = undefined;
    try harness_init(&h, true);
    defer h.deinit();

    h.sidecar.write_sql = row_insert;
    const op = h.wal.?.op;
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();

    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    try expect_call(&h, &header, .{
        .slot_kind = .request,
        .stage = .handle_pending,
        .call_number = 1,
        .seen = seen_last(&h),
    });
    try std.testing.expectEqual(@intFromEnum(App.Operation.create_product), header.operation);
    // The log entry its writes went into.
    try std.testing.expectEqual(op, header.applied_op);
    try std.testing.expectEqual(op + 1, h.wal.?.op);
    try std.testing.expect(header.applied_checksum != 0);
}

test "calls: a read applies nothing, and is recorded" {
    var h: TestHarness = undefined;
    try harness_init(&h, true);
    defer h.deinit();

    h.io.inject_get(TestHarness.http_slot, product_path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    const header = h.failure_newest().?;
    try expect_call(&h, &header, .{
        .slot_kind = .request,
        .stage = .handle_pending,
        .call_number = 1,
        .seen = seen_last(&h),
    });
    try std.testing.expectEqual(@as(u64, 0), header.applied_op);
}

test "calls: a request of two trips leaves a record per CALL, under one reference" {
    var h: TestHarness = undefined;
    try harness_init(&h, false);
    defer h.deinit();

    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);

    var headers: [4]SlotHeader = undefined;
    const records = try records_of(&h, h.failure_newest().?.reference, &headers);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expectEqual(@as(u32, 2), h.failures_count());
    // The route trip, then the handle trip: each its own CALL.
    try expect_call(&h, &records[0], .{
        .slot_kind = .request,
        .stage = .route_prefetch_pending,
        .call_number = 1,
        .seen = seen_last(&h) - 1,
    });
    try expect_call(&h, &records[1], .{
        .slot_kind = .request,
        .stage = .handle_pending,
        .call_number = 2,
        .seen = seen_last(&h),
    });
    for (records) |*record| {
        try std.testing.expectEqual(@intFromEnum(App.Operation.create_order), record.operation);
    }
    try std.testing.expect(records[0].sequence < records[1].sequence);
}

test "calls: a request rerouted leaves its guessed CALL and the handle's" {
    var h: TestHarness = undefined;
    try harness_init(&h, false);
    defer h.deinit();

    h.sidecar.route_decline = .reroute;
    h.io.inject_put(TestHarness.http_slot, product_path, "{\"name\":\"Widget\"}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);

    var headers: [4]SlotHeader = undefined;
    const records = try records_of(&h, h.failure_newest().?.reference, &headers);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    // Both were handle_render CALLs: the first carried a route.
    try expect_call(&h, &records[0], .{
        .slot_kind = .request,
        .stage = .handle_pending,
        .call_number = 1,
        .seen = seen_last(&h) - 1,
    });
    try expect_call(&h, &records[1], .{
        .slot_kind = .request,
        .stage = .handle_pending,
        .call_number = 2,
        .seen = seen_last(&h),
    });
    // The operation the sidecar's route accepted, not the guess.
    try std.testing.expectEqual(@intFromEnum(App.Operation.list_products), records[1].operation);
}

test "calls: an operation a run submitted is recorded, its run is not" {
    var h: TestHarness = undefined;
    try harness_init(&h, true);
    defer h.deinit();

    const dispatch_op = try h.dispatch_worker() - 1;
    // The request that dispatched it.
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const request = h.failure_newest().?;
    try std.testing.expectEqual(dispatch_op, request.applied_op);

    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{\"charge_id\":\"ch_1\"}",
    } });
    try std.testing.expect(h.worker_lifecycle_settles());
    // Its two trips, under a reference of its own: its prefetch, then
    // its handle.
    try std.testing.expectEqual(@as(u32, 3), h.failures_count());
    const submitted = h.failure_newest().?;
    try std.testing.expect(submitted.reference != request.reference);
    var headers: [4]SlotHeader = undefined;
    const records = try records_of(&h, submitted.reference, &headers);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try expect_call(&h, &records[0], .{
        .slot_kind = .submitted,
        .stage = .route_prefetch_pending,
        .call_number = 1,
        .seen = seen_last(&h) - 1,
    });
    try expect_call(&h, &records[1], .{
        .slot_kind = .submitted,
        .stage = .handle_pending,
        .call_number = 2,
        .seen = seen_last(&h),
    });
    for (records) |*record| {
        try std.testing.expectEqual(
            @intFromEnum(sidecar_harness.worker_named),
            record.operation,
        );
        try std.testing.expectEqual(dispatch_op, record.dispatch_op);
        try std.testing.expectEqual(@as(u32, 1), record.attempt);
    }
    // Its entry: the named operation's commit is written to the log.
    try std.testing.expectEqual(h.wal.?.op - 1, records[1].applied_op);
}

test "calls: a cron's run is recorded" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Begun before the sidecar is ready: every cron runs then.
    try h.failures_record_calls(slot_count);
    h.connect_sidecar();
    const runs = h.sidecar.cron_calls_processed;
    try std.testing.expect(runs > 0);
    try std.testing.expectEqual(runs, h.failures_count());
    try std.testing.expectEqual(runs, h.sidecar.frames_seen_count);
    const writer = &h.failures.?;
    var header: SlotHeader = undefined;
    for (0..writer.slot_count) |index| {
        const read = failure_record.slot_header_read(
            writer.target,
            writer.slot_count,
            @intCast(index),
            &header,
        );
        if (read != .valid) continue;
        // The records are in the order the CALLs ran.
        try expect_call(&h, &header, .{
            .slot_kind = .cron,
            .stage = .handle_pending,
            .call_number = 1,
            .seen = @intCast(header.sequence),
        });
        try std.testing.expect(App.is_cron(@enumFromInt(header.operation)));
    }
}

test "calls: a stream's re-render is recorded under a reference of its own" {
    var h: TestHarness = undefined;
    try harness_init(&h, false);
    defer h.deinit();

    try streams.stream_open(&h, streams.client_first, streams.order_path);
    const first = h.failure_newest().?;
    try expect_call(&h, &first, .{
        .slot_kind = .request,
        .stage = .handle_pending,
        .call_number = 1,
        .seen = seen_last(&h),
    });
    streams.table_write(&h, "DELETE FROM orders");
    _ = try streams.run_until_counted(&h, .stream_rerenders_unchanged, 1);
    // The stream's request, the write's, the re-render's.
    try std.testing.expectEqual(@as(u32, 3), h.failures_count());
    const rerender = h.failure_newest().?;
    try std.testing.expect(rerender.reference != first.reference);
    try std.testing.expectEqual(first.operation, rerender.operation);
    try expect_call(&h, &rerender, .{
        .slot_kind = .stream,
        .stage = .handle_pending,
        .call_number = 1,
        .seen = seen_last(&h),
    });
}

test "calls: without --failures-calls no call is recorded" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    // Inputs kept, as before call records: failures only.
    try h.failures_record(slot_count, true);
    h.connect_sidecar();
    h.connect_http();
    h.inject_post();
    const one = h.wait_response() orelse return error.TestUnexpectedResult;
    try one.expect_ok();
    h.prepare_next_request();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const two = h.wait_response() orelse return error.TestUnexpectedResult;
    try two.expect_ok();
    h.prepare_next_request();
    _ = try h.dispatch_worker();
    h.worker_answer(.none);
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 0), h.failures_count());
    try std.testing.expectEqual(@as(u64, 0), h.failures.?.written);
}

test "calls: a failed CALL is in its failure's record only; the trip before it is a call" {
    var h: TestHarness = undefined;
    try harness_init(&h, false);
    defer h.deinit();

    const text = "[handle] .create_order: boom";
    h.sidecar.handle_fails = true;
    h.sidecar.fail_text = text;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"q\":\"anything\"}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.failed);
    const reference = response.reference() orelse return error.TestUnexpectedResult;

    var headers: [4]SlotHeader = undefined;
    const records = try records_of(&h, reference, &headers);
    try std.testing.expectEqual(@as(usize, 2), records.len);
    try expect_call(&h, &records[0], .{
        .slot_kind = .request,
        .stage = .route_prefetch_pending,
        .call_number = 1,
        .seen = seen_last(&h) - 1,
    });
    // The handle trip's: the failure, as without call records.
    const failure = &records[1];
    try std.testing.expect(!failure.answered());
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.sidecar_failed), failure.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.Outcome.failed), failure.outcome);
    try std.testing.expectEqual(@intFromEnum(failure_record.Stage.handle_pending), failure.stage);
    try std.testing.expectEqual(@as(u8, 2), failure.call_number);
    try std.testing.expectEqualStrings(text, failure.text());
    try expect_frames(&h, failure, seen_last(&h));
}

test "calls: a declared query that fails leaves the failure's record alone" {
    // Two trips: the route's CALL was answered, and a query it declared
    // cannot be run. The request failed with that CALL the newest: it is
    // in the failure's record, and in no call record beside it.
    var h: TestHarness = undefined;
    try harness_init(&h, false);
    defer h.deinit();

    h.sidecar.route_query_sql = "SELECT id FROM no_such_table";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.failed);
    const reference = response.reference() orelse return error.TestUnexpectedResult;

    var headers: [4]SlotHeader = undefined;
    const records = try records_of(&h, reference, &headers);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expect(!records[0].answered());
    try std.testing.expectEqual(@as(u8, 1), records[0].call_number);
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
}

test "calls: an answer taken whose writes fail leaves the failure's record alone" {
    var h: TestHarness = undefined;
    try harness_init(&h, true);
    defer h.deinit();

    // The row is there: the handler's insert fails after its answer
    // was taken.
    try std.testing.expect(h.storage.execute(row_insert, .{}));
    h.sidecar.write_sql = row_insert;
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.failed);
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.write_failed), header.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.Stage.execute_writes), header.stage);
    try std.testing.expectEqual(@as(u8, 1), header.call_number);
    try expect_frames(&h, &header, seen_last(&h));
}

test "calls: a call past the tick's most records is dropped and counted" {
    var h: TestHarness = undefined;
    try harness_init(&h, false);
    defer h.deinit();

    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    h.sidecar.tick();
    // This tick has written its most already (failures, or calls of
    // other slots): the one this answer commits is dropped.
    const writer = &h.failures.?;
    writer.tick_records = failure_record.failure_records_per_tick_max;
    const mark = marks.check("dropped in one tick");
    h.tick_server();
    try mark.expect_hit();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expectEqual(@as(u64, 1), writer.dropped);
    try std.testing.expectEqual(@as(u32, 0), h.failures_count());

    // The next tick writes again.
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
}

test "calls: a record names the handlers' code of the process that answered it" {
    // Two processes, each stating its own fingerprint in its READY; a
    // request to each. Then the first is replaced by a process of new
    // code (+1 is no other process's: the harness numbers them two
    // apart), as `dev` restarts it after an edit: its records name that.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    try h.failures_record_calls(slot_count);
    h.connect_http();
    h.connect_http_b();
    try std.testing.expect(h.sidecar.handlers_fingerprint != h.sidecar_b.handlers_fingerprint);
    try std.testing.expect(h.sidecar.handlers_fingerprint != 0);
    try std.testing.expect(h.sidecar_b.handlers_fingerprint != 0);
    h.sidecar.enabled = false;
    h.sidecar_b.enabled = false;
    h.io.inject_get(TestHarness.http_slot, product_path);
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(sidecar_harness.two_slots_handle_pending);
    h.sidecar.enabled = true;
    h.sidecar_b.enabled = true;
    const responses = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try responses.a.expect_ok();
    try responses.b.expect_ok();

    try std.testing.expectEqual(@as(u32, 2), h.failures_count());
    var named_first: u32 = 0;
    var named_second: u32 = 0;
    const writer = &h.failures.?;
    var header: SlotHeader = undefined;
    for (0..writer.slot_count) |index| {
        const read = failure_record.slot_header_read(
            writer.target,
            writer.slot_count,
            @intCast(index),
            &header,
        );
        if (read != .valid) continue;
        if (header.handlers_fingerprint == h.sidecar.handlers_fingerprint) named_first += 1;
        if (header.handlers_fingerprint == h.sidecar_b.handlers_fingerprint) named_second += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), named_first);
    try std.testing.expectEqual(@as(u32, 1), named_second);

    // New code in the first process's place.
    const fingerprint_old = h.sidecar.handlers_fingerprint;
    h.sidecar_b.disconnect();
    h.run_server_until(TestHarness.standby_closed);
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    h.sidecar_restart_as_new_process(&h.sidecar);
    h.sidecar.handlers_fingerprint = fingerprint_old + 1;
    h.connect_sidecar();
    h.io.clear_response(TestHarness.http_slot);
    h.io.inject_get(TestHarness.http_slot, product_path);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expectEqual(@as(u32, 3), h.failures_count());
    try std.testing.expectEqual(fingerprint_old + 1, h.failure_newest().?.handlers_fingerprint);
}
