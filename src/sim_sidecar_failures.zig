//! Sidecar sim tests: the failure record. A request that fails gets a
//! reference on its failure page; the line the server logs for it, and
//! the record it keeps (`framework/failure_record.zig`, held in memory
//! here), carry the same reference. A request that succeeds is not
//! recorded.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const failure_record = @import("framework/failure_record.zig");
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

test "failures: a Datastar request's failure event carries the reference too" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.inject_post_datastar();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure_datastar(.failed);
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

    _ = try expect_recorded(&h, try page_reference(response), line_kept, .{
        .operation = .create_product,
        .cause = .time_limit,
        .outcome = .nothing_applied,
        .stage = .handle_pending,
    });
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
// Workers: a run that did not return, a completion that did not commit.
// =====================================================================

const constants = @import("framework/constants.zig");
const worker_operation = sidecar_harness.worker_operation;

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
    // The request that dispatched it succeeded: nothing recorded.
    try std.testing.expectEqual(@as(u32, 0), h.failures_count());

    const mark = marks.check(switch (fault) {
        .deadline => "worker missed its deadline",
        else => "worker failed:",
    });
    switch (fault) {
        .threw => h.complete_worker(.failure, "card declined"),
        .result_too_large => h.complete_worker(.success, "x" ** (constants.worker_result_max + 1)),
        .queries_too_many => {
            for (0..constants.worker_queries_max + 1) |query_id| {
                _ = sidecar_harness.worker_query(&h, @intCast(query_id), "SELECT 1");
            }
        },
        .deadline => {
            for (0..App.worker_timeout_ticks(worker_operation) - 10) |_| h.tick_all();
        },
    }
    try std.testing.expect(h.worker_lifecycle_settles());
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    // One record for the run; the completion committed, and is not one.
    try expect_worker_run(&h, line, switch (fault) {
        .threw => .worker_failed,
        .result_too_large => .worker_result_too_large,
        .queries_too_many => .worker_queries_too_many,
        .deadline => .worker_deadline,
    }, if (fault == .threw) "card declined" else "", dispatch_op, 1);
}

test "failures: a worker's run that did not return is recorded once, under its own reference" {
    for (std.enums.values(RunFault)) |fault| try worker_run_fault(fault);
}

test "failures: a worker cut off by its process's end is recorded for that run" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(slot_count, false);

    h.connect_sidecar();
    h.connect_http();
    // The dispatch is the log entry before the one the log will write next.
    const dispatch_op = try h.dispatch_worker() - 1;
    const mark = marks.check("It is run again");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();
    try expect_worker_run(&h, line, .worker_process_ended, "", dispatch_op, 1);

    // Run again, it returns: no second record.
    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
}

test "failures: a completion that does not commit is recorded with its dispatch" {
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
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    try std.testing.expect(h.worker_lifecycle_settles());
    var line_buffer: [1024]u8 = undefined;
    const line = line_copy(mark, &line_buffer);
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const header = h.failure_newest().?;
    var hex_buffer: [32]u8 = undefined;
    const hex = std.fmt.bufPrint(&hex_buffer, "{x:0>32}", .{header.reference}) catch
        unreachable;
    try std.testing.expectEqualStrings(hex, line["ref=".len..][0..32]);
    const slot_kind: u8 = @intFromEnum(failure_record.SlotKind.worker_completion);
    try std.testing.expectEqual(slot_kind, header.slot_kind);
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.write_failed), header.cause);
    try std.testing.expectEqual(dispatch_op, header.dispatch_op);
    try std.testing.expectEqual(@as(u32, 1), header.attempt);
    // Inputs kept: the completion's CALL.
    try std.testing.expectEqual(h.sidecar.call_last_len, header.call_len);
}
