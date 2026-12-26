//! Sidecar simulation tests: the sidecar's connection and processes.
//! READY, disconnects, restarts, timeouts, pacing, and which process
//! a request's CALL is for.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const assert = std.debug.assert;
const Crc32 = std.hash.crc.Crc32;
const protocol = @import("framework/protocol.zig");
const failure_record = @import("framework/failure_record.zig");
const App = @import("app.zig");
const SimIO = @import("sim_io.zig").SimIO;
const build_wire_frame_into = @import("sim_io.zig").build_wire_frame_into;
const marks = @import("framework/marks.zig");
const two_trips_path = sidecar_harness.two_trips_path;
const registry_checksum_compiled = sidecar_harness.registry_checksum_compiled;
const Server = sidecar_harness.Server;
const constants = @import("framework/constants.zig");
const shm_layout = @import("framework/shm_layout.zig");
const shm_process = @import("framework/shm_process.zig");
const worker_operation = sidecar_harness.worker_operation;
const native_operation = sidecar_harness.native_operation;
const TestHarness = sidecar_harness.TestHarness;
const two_slots_handle_pending = sidecar_harness.two_slots_handle_pending;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const run_server_ticks = sidecar_harness.run_server_ticks;
const one_slot_waits_for_the_turn = sidecar_harness.one_slot_waits_for_the_turn;
const failures_counted = sidecar_harness.failures_counted;
const expect_failures_counted = sidecar_harness.expect_failures_counted;
const expect_no_failures_counted = sidecar_harness.expect_no_failures_counted;

test "project: the server under test is a TypeScript project's" {
    // Nothing forces a request to the sidecar: but for one operation
    // the project has no native handler, so the per-operation fork has
    // only one way to go. If the example ever gained a Zig handler,
    // the tests below would go on passing while some of them stopped
    // touching the sidecar. The one is the simulation's own
    // (`sim_sidecar_project.zig`), for the "native worker" tests.
    const dispatch = App.handler_dispatch;
    try std.testing.expect(dispatch.has_sidecar_handlers);
    try std.testing.expect(App.routes.len > 0);
    try std.testing.expect(!dispatch.is_sidecar_operation(native_operation));
    try std.testing.expect(App.prefetch_specs[@intFromEnum(native_operation)] == null);
    inline for (@typeInfo(App.Operation).@"enum".fields) |field| {
        const operation: App.Operation = @enumFromInt(field.value);
        if (operation == native_operation) continue;
        try std.testing.expect(comptime dispatch.is_sidecar_operation(operation));
        try std.testing.expect(dispatch.HandlerType(operation) == void);
        // Its workers are known, and have no route.
        if (operation.is_worker()) {
            for (App.routes) |route| try std.testing.expect(route.operation != operation);
        }
    }
    try std.testing.expect(worker_operation.is_worker());
    try std.testing.expect(!App.Operation.get_product.is_worker());
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(std.meta.FieldType(
        dispatch.PrefetchCache,
        .get_product,
    )));

    // One query table entry per operation value; the server runs
    // queries ahead of the handler where the scan found them.
    var value_max: usize = 0;
    inline for (@typeInfo(App.Operation).@"enum".fields) |field| {
        value_max = @max(value_max, field.value);
    }
    try std.testing.expectEqual(value_max + 1, App.prefetch_specs.len);
    try std.testing.expect(App.prefetch_specs[@intFromEnum(App.Operation.root)] == null);
    try std.testing.expect(App.prefetch_specs[@intFromEnum(App.Operation.get_product)] != null);

    // Its tables are compiled in, as every project's.
    try std.testing.expect(App.schema.migrations.len > 0);
}

test "CRC wire frame: SimSidecar build agrees with Connection validate" {
    // Pair assertion: build_wire_frame_into (SimSidecar's encoder) must
    // produce frames that Connection.advance (the real decoder) accepts.
    // Both hash [len LE] ++ [payload] (shm_layout convention), store CRC
    // as LE at offset 4. Wire length stays BE for compat with prior
    // framing — only the CRC pre-image is LE.
    const payload = "test payload data";
    var buf: [128]u8 = undefined;
    const total = build_wire_frame_into(&buf, payload);

    // Verify structure: [len: u32 BE][crc: u32 LE][payload]
    const len = std.mem.readInt(u32, buf[0..4], .big);
    try std.testing.expectEqual(@as(u32, payload.len), len);
    try std.testing.expectEqual(@as(usize, 8 + payload.len), total);
    try std.testing.expect(std.mem.eql(u8, buf[8..][0..payload.len], payload));

    // Recompute CRC the same way Connection.advance does and verify match.
    // Pre-image is LE length + payload, matching shm_layout.crc_frame and
    // the TS sidecar's shm_layout.crcFrame.
    const stored_crc = std.mem.readInt(u32, buf[4..8], .little);
    var len_le_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le_bytes, len, .little);
    var crc = Crc32.init();
    crc.update(&len_le_bytes);
    crc.update(buf[8..][0..len]);
    try std.testing.expectEqual(crc.final(), stored_crc);
}

test "sidecar: basic request-response" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try std.testing.expect(h.server.sidecar_any_ready());

    h.connect_http();
    const failures_before = failures_counted(&h);
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    // A request answered is no failure.
    try expect_no_failures_counted(&h, failures_before);
}

test "sidecar: requests are answered up to the assignment numbers' limit" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The region has given 2^56 assignments, less eight: the last
    // numbers below 2^63 are taken, each new, the last of them too, and
    // then none is left (`Assignments.next` null): the next publish would
    // stop the server rather than wrap (`Assignments.take`). Rule H
    // never wraps, so a word's value is never reused within one region.
    const step = shm_layout.assignment_step;
    const last = shm_layout.assignment_limit - step;
    const left = 8;
    h.server.shm_bus.assignments_next.next = last - (left - 1) * step;
    var requests: u32 = 0;
    while (h.server.shm_bus.assignments_next.next != null) : (requests += 1) {
        // Each request takes one number or more: at most one each.
        try std.testing.expect(requests < left);
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        h.prepare_next_request();
    }
    try std.testing.expect(requests > 0);
    // The last number was used: its CALL's process stored it in `done`.
    var last_done = false;
    for (&h.server.shm_bus.region.?.slots) |*slot| {
        try std.testing.expectEqual(@as(u64, 0), slot.header.assignment);
        if (slot.header.done == last) last_done = true;
    }
    try std.testing.expect(last_done);
}

test "sidecar: down at startup → nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Don't connect sidecar — server has no sidecar.
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    const failures_before = failures_counted(&h);
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    // Answered before it had a slot, and counted once.
    try expect_failures_counted(&h, failures_before, .requests, .nothing_applied, 1);
}

test "sidecar: down at startup, an engine's call gets the failure as a notice" {
    // Answered before any slot exists: the kind of request is known
    // from the request itself, set where it is first parsed.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post_call();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure_notice(.nothing_applied);
}

test "sidecar: disconnect mid-request → nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const failures_before = failures_counted(&h);
    const process = h.sidecar.process;
    h.inject_post();

    // Let the server start processing (CALL sent to sidecar).
    h.run_until(TestHarness.handler_pending);

    // Disconnect sidecar mid-exchange.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);

    // The failure page, nothing applied (the pipeline was reset).
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    try expect_failures_counted(&h, failures_before, .requests, .nothing_applied, 1);
    // A sidecar whose connection went is killed, once, by its id: its
    // close proves nothing of a process that stays, and it holds its
    // slot until its reap.
    try std.testing.expectEqualSlices(u64, &.{process}, h.kills());
}

test "sidecar: reconnect after disconnect → 200" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // First request succeeds.
    h.inject_post();
    const resp1 = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp1.expect_ok();

    // Disconnect sidecar.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);

    // Reconnect sidecar.
    h.connect_sidecar();
    try std.testing.expect(h.server.sidecar_any_ready());

    // New request succeeds.
    h.prepare_next_request();
    h.inject_post();
    const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp2.expect_ok();
}

test "sidecar restart: a new process does not run a request that was already answered" {
    // The CALL of an answered request stays in shared memory. A new
    // sidecar process has seen nothing, so unless the server withdrew
    // the CALL it runs the handler again, for nobody, and leaves a
    // RESULT in a slot the server believes is free.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    h.sidecar_restart_as_new_process(&h.sidecar);
    h.connect_sidecar();
    for (0..10) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);

    // Every slot serves again.
    for (0..constants.pipeline_slots_max + 1) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp_next.expect_ok();
    }
    try std.testing.expectEqual(
        @as(u32, 1 + constants.pipeline_slots_max + 1),
        h.sidecar.calls_processed,
    );
}

test "sidecar restart: a request cancelled when its sidecar died is withdrawn" {
    // The sidecar dies with a CALL unanswered. The client is told
    // nothing was applied. The CALL must not be left for the next process to run, and
    // the slot must be usable again.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The process is hung: connected, not answering.
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);

    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);

    h.sidecar_restart_as_new_process(&h.sidecar);
    h.connect_sidecar();
    for (0..10) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);

    for (0..constants.pipeline_slots_max + 1) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp_next.expect_ok();
    }
}

test "sidecar: a RESULT written into a free slot does not stop the slot being used" {
    // Shared memory is written by the sidecar too, and the sidecar is
    // the user's code: what it writes there is input, not an invariant.
    // A RESULT nobody asked for (a late one, or one from a sidecar
    // that does not follow the protocol) is ignored.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();

    // Under rule H what a process stores into a free slot is never read:
    // the server looks at `done` only while an assignment stands, and a
    // stale `done` (the number of an assignment finished long ago)
    // matches no assignment to come, since a number is never used twice.
    const region = h.server.shm_bus.region.?;
    for (&region.slots) |*shm_slot| {
        try std.testing.expectEqual(@as(u64, 0), shm_slot.header.assignment);
        const stale = @atomicLoad(u64, &shm_slot.header.done, .seq_cst);
        shm_slot.header.response_len = 20;
        shm_slot.header.response_crc = 0x5C5C_5C5C;
        @atomicStore(u64, &shm_slot.header.done, stale, .seq_cst);
    }
    for (0..10) |_| h.tick_all();

    for (0..constants.pipeline_slots_max + 1) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp_next.expect_ok();
    }
}

test "sidecar: a finished answer for another request fails its CALL at once" {
    // A RESULT whose request id is not the one the slot's CALL carries,
    // stored with `done = g`. Under rule H nothing can follow `done`, so
    // the CALL fails right away as a violation instead of running out
    // its time limit.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);

    const region = h.server.shm_bus.region.?;
    var slot_index: ?usize = null;
    for (h.server.pipeline_slots, 0..) |*slot, index| {
        if (slot.stage == .handle_pending) slot_index = index;
    }
    const shm_slot = &region.slots[slot_index.?];
    const request_id_other = h.server.shm_bus.sent_request_ids[slot_index.?] + 1000;
    const response_len: u32 = @intCast(protocol.build_result(
        &shm_slot.response,
        request_id_other,
        .success,
        "stale",
    ).?);
    const assignment = @atomicLoad(u64, &shm_slot.header.assignment, .seq_cst);
    shm_process.call_answer(shm_slot, assignment, h.sidecar.process, response_len);

    const mark = marks.check("shm: slot");
    const ticks_before = h.server.tick_count;
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    // At once: far inside the CALL's limit.
    try std.testing.expect(h.server.tick_count -% ticks_before <
        constants.sidecar_response_timeout_ticks / 2);
}

test "sidecar: multiple requests during disconnect → all nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Don't connect sidecar.
    h.connect_http();

    // First request → nothing applied.
    h.inject_post();
    const resp1 = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp1.expect_failure(.nothing_applied);

    // Second request → nothing applied (reconnect because Connection: close).
    h.prepare_next_request();
    h.inject_post();
    const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp2.expect_failure(.nothing_applied);
}

test "sidecar: connect then disconnect before READY → nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Connect sidecar but don't send READY.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    // Disconnect before READY.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
}

test "sidecar: READY from a different operation registry is refused → nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const mark = marks.check("sidecar: operation registry mismatch");

    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.sidecar.inject_ready_with_checksum(registry_checksum_compiled ^ 1);
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try mark.expect_hit();
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expect(!h.server.sidecar_channels[0].ready);
    // Refused, not killed: it is healthy, and exits when its socket
    // closes.
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);

    // The refused sidecar must not serve: its operation numbers mean
    // something else to this binary.
    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
}

test "sidecar: READY from another build of the same operations is refused → nothing applied" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const mark = marks.check("sidecar: build mismatch");

    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.sidecar.inject_ready_with(.{ .build_digest = sidecar_harness.build_digest_compiled ^ 1 });
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try mark.expect_hit();
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expect(!h.server.sidecar_channels[0].ready);
    // Refused, not killed, as a sidecar of another registry.
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);

    // The refused sidecar must not serve: its table may route, prefetch
    // or bind otherwise than this server's.
    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
}

test "sidecar: READY from a sidecar of the previous protocol version is refused → nothing applied" {
    // Version 9 lowered `queries_max` and added `declarations_max`: a
    // sidecar of version 8 would declare what the server refuses.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const mark = marks.check("sidecar: version mismatch");

    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.sidecar.inject_ready_with(.{ .version = protocol.protocol_version - 1 });
    h.run_server_until(TestHarness.all_bus_connections_closed);

    try mark.expect_hit();
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
}

test "sidecar: a read operation that returns a write is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // .logout, asked for by a POST, is a read: the server took no write
    // lock, opened no transaction and will append no WAL entry for it.
    // (A GET's is refused for being one: `get_writes`.)
    assert(!App.Operation.logout.is_mutation());
    const row_insert = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    try std.testing.expect(h.storage.execute(row_insert, .{}));
    h.sidecar.write_sql = "DELETE FROM login_codes";

    const mark = marks.check("sidecar: read action");
    h.io.inject_post(TestHarness.http_slot, "/logout", "{}");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();

    // The handler's page is not served as if the write had happened,
    // and no page is made up in its place: the answer is refused.
    try resp.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null);
    // The SDK does not know which operations write: not a violation,
    // and the sidecar stays connected.
    try std.testing.expect(h.server.sidecar_any_ready());

    // The write was not applied: the row is still there, so inserting
    // its primary key again fails.
    try std.testing.expect(!h.storage.execute(row_insert, .{}));
}

test "sidecar: normal request completes before sidecar disconnect is possible" {
    // 1-RT: the sidecar sends a single combined RESULT (handle + render).
    // Verify the full pipeline completes: CALL → RESULT → 200.
    // Disconnect AFTER the response — sidecar not needed for complete requests.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    if (std.mem.indexOf(u8, resp.body, "<div>sim</div>") == null) {
        std.debug.print("DEBUG body: '{s}'\n", .{resp.body[0..@min(resp.body.len, 200)]});
        return error.TestUnexpectedResult;
    }

    // Disconnect after response delivered — no effect.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try std.testing.expect(!h.server.sidecar_any_ready());
}

test "sidecar: bad CRC in SHM → response ignored, request times out" {
    // Write a RESULT with bad CRC to SHM. The server detects the CRC
    // mismatch in check_response and ignores the slot. The request
    // stays pending until timeout.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // Tick until the sidecar has processed the CALL.
    h.run_until(TestHarness.call_done);

    // Corrupt the CRC in the SHM slot that has the RESULT.
    const region = h.server.shm_bus.region.?;
    for (&region.slots) |*shm_slot| {
        if (shm_slot.header.response_len > 0) {
            shm_slot.header.response_crc = 0xDEADBEEF; // corrupt
            break;
        }
    }

    // Server polls SHM, finds CRC mismatch, ignores the response.
    // Eventually the timeout fires and terminates the sidecar.
    h.run_server_until(TestHarness.sidecar_disconnected);

    // Next request: nothing applied.
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
}

// =====================================================================
// Hot standby — deferred
//
// Hot standby in the SHM model means a replacement process opens the
// same SHM region when the active one dies, not two processes sharing
// it. That's a supervisor-restart test, not an SHM protocol test, and
// belongs in a supervisor sim that we do not yet have.
//
// Skipped for the supervisor sim. Concurrent dispatch — exercised by
// the tests below — covers the multi-slot SHM pipeline.
// =====================================================================

test "sidecar: hot standby — kill active, standby takes over" {
    return error.SkipZigTest;
}

// =====================================================================
// Event loop pacing: a tick is time, polling is not
// =====================================================================

test "pacing: polling for the sidecar's answer does not count ticks" {
    // The event loop polls for the answer as fast as it can. The
    // response timeout is counted in ticks, so if a poll counted as a
    // tick a healthy sidecar would be cut off within a millisecond.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(TestHarness.handler_pending);

    const tick_count = h.server.tick_count;
    const polls = 10 * @as(u32, constants.sidecar_response_timeout_ticks);
    for (0..polls) |_| h.server.poll();
    try std.testing.expectEqual(tick_count, h.server.tick_count);
    try std.testing.expect(h.server.sidecar_any_ready());
    try std.testing.expect(TestHarness.handler_pending(&h));

    // The answer is taken by a poll: no tick is needed to finish the
    // request.
    var response: ?SimIO.HttpResponse = null;
    for (0..8) |_| {
        h.sidecar.tick();
        h.server.poll();
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        response = h.io.read_response(TestHarness.http_slot);
        if (response != null) break;
    }
    try std.testing.expectEqual(@as(u16, 200), (response orelse
        return error.TestUnexpectedResult).status_code);
    try std.testing.expectEqual(tick_count, h.server.tick_count);
}

test "pacing: the loop polls only while a request is with the sidecar" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Idle: wait for IO, for what is left of the tick and no longer.
    try std.testing.expectEqual(Server.Wait{ .block_ns = 10 }, h.server.wait_next(10, 0));
    try std.testing.expectEqual(Server.Wait{ .block_ns = 1 }, h.server.wait_next(10, 9));
    try std.testing.expectEqual(Server.Wait.tick, h.server.wait_next(10, 10));
    try std.testing.expectEqual(Server.Wait.tick, h.server.wait_next(10, 99));

    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(TestHarness.handler_pending);

    // In flight: poll, but never past the tick.
    try std.testing.expectEqual(Server.Wait.poll, h.server.wait_next(10, 0));
    try std.testing.expectEqual(Server.Wait.poll, h.server.wait_next(10, 9));
    try std.testing.expectEqual(Server.Wait.tick, h.server.wait_next(10, 10));

    _ = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Server.Wait{ .block_ns = 10 }, h.server.wait_next(10, 0));
}

// =====================================================================
// Concurrent dispatch tests
// =====================================================================

test "concurrent: one sidecar has two requests in flight at once" {
    // One sidecar process serves every SHM slot, so the number of
    // requests in flight to it is bounded by the slot count, not by
    // the number of sidecar connections. With one request at a time,
    // throughput at 64 connections fell from 35k to 6k req/s
    // (57c5b82, measured 2026-12-04).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    assert(!h.server.sidecar_channels[1].ready); // No standby.

    h.connect_http();
    h.connect_http_b();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");

    // The sidecar is not ticked: nothing is answered, so both requests
    // can only be waiting on it together.
    h.run_server_until(two_slots_handle_pending);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
    const channel = h.server.pipeline_slots[0].channel.?;
    try std.testing.expect(channel == &h.server.sidecar_channels[0]);
    try std.testing.expect(h.server.pipeline_slots[1].channel.? == channel);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
}

test "sidecar: handle RESULT payload preserved through pipeline" {
    // Verifies that the handle RESULT (status + session + writes)
    // flows correctly through handler_execute → pipeline response.
    // The SimSidecar returns status="ok", no session change, 0 writes.
    // If the RESULT parsing is wrong, the status would be garbage and
    // the response would either be the failure page or contain wrong content.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Multiple requests — exercises RESULT parsing across request
    // boundaries (stale state between requests).
    for (0..3) |_| {
        h.prepare_next_request();
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    }
}

test "sidecar: a finished answer whose CRC does not match fails its request, no corruption" {
    // A process stores a RESULT that is not whole (garbage after a
    // valid tag, a CRC that does not match), and `done = g`. The server
    // must not deliver the corrupted data to the HTTP client; and since
    // the process said it had finished (rule H), there is nothing to
    // wait for: the request fails now, the failure page.
    //
    // This is the safety proof: "it is far better to stop operating
    // than to continue operating in an incorrect state."
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // First: prove the pipeline works (baseline).
    h.prepare_next_request();
    h.inject_post();
    {
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
    }

    // Second: inject a request, then write a corrupted RESULT.
    h.prepare_next_request();
    h.inject_post();
    h.sidecar.enabled = false; // disable normal tick processing
    h.run_server_until(TestHarness.handler_pending);

    const region = h.server.shm_bus.region.?;
    const shm_slot = &region.slots[0];
    shm_slot.response[0] = @intFromEnum(protocol.CallTag.result); // tag
    std.mem.writeInt(u32, shm_slot.response[1..5], 999, .big); // wrong request_id
    shm_slot.response[5] = 0xFF; // invalid flag
    @memset(shm_slot.response[6..64], 0xDE); // garbage
    shm_slot.header.response_len = 64;
    shm_slot.header.response_crc = 0xDEADBEEF; // intentionally wrong
    const assignment = @atomicLoad(u64, &shm_slot.header.assignment, .seq_cst);
    @atomicStore(u64, &shm_slot.header.done, assignment, .seq_cst);

    const mark = marks.check("shm: slot");
    for (0..10) |_| h.tick_server();
    try mark.expect_hit();
    const resp = h.io.read_close_response(TestHarness.http_slot) orelse
        h.io.read_response(TestHarness.http_slot) orelse
        return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    // Assert: no garbage in body (it's the framework's failure page,
    // not the corrupted RESULT).
    try std.testing.expect(std.mem.indexOfScalar(u8, resp.body, 0xDE) == null);
}

test "sidecar: liveness — normal request completes within bounded ticks" {
    // LIVENESS assertion: a normal request through the full pipeline
    // (route_prefetch → SQL → handle_render → HTTP response) must
    // complete within a bounded number of ticks. If this fails, the
    // pipeline is stuck — not just slow.
    //
    // This catches: broken poll loops (off-by-one in slot iteration),
    // stuck state machines, lost responses. Different from correctness
    // tests (which check the response IS correct but don't bound WHEN).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.prepare_next_request();
    h.inject_post();

    // The request must complete within 100 ticks (1 second at 10ms/tick).
    // Normal latency is <10 ticks. 100 gives 10× headroom for test
    // infrastructure overhead without masking real liveness bugs.
    const liveness_budget = 100;
    var ticks: u32 = 0;
    while (ticks < liveness_budget) : (ticks += 1) {
        h.tick_all();
        if (h.io.read_response(TestHarness.http_slot)) |resp| {
            try resp.expect_ok();
            // LIVENESS PROVED: response arrived within budget.
            return;
        }
        if (h.io.read_close_response(TestHarness.http_slot)) |resp| {
            try resp.expect_ok();
            return;
        }
    }
    // If we get here, liveness failed — request didn't complete in time.
    return error.TestUnexpectedResult;
}

test "sidecar: startup race — HTTP arrives same tick as READY" {
    // Models the production race condition:
    // 1. Sidecar connects (Unix socket accepted)
    // 2. Sidecar sends READY frame
    // 3. HTTP client connects AND sends request on the SAME io batch
    //
    // The server must either:
    // (a) Process READY first → dispatch request normally → 200
    // (b) Process request first → sidecar not ready → suspend (NOT the
    //     failure page)
    //     → then on next tick, sidecar is ready → resume → 200
    //
    // Must NEVER: answer the failure page for a request that arrives while READY
    // is in-flight. The sidecar IS connected — just hasn't been
    // acknowledged yet.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Step 1: Connect sidecar — accept but DON'T send READY yet.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    // Step 2: Connect HTTP client.
    h.connect_http();

    // Step 3: Inject READY and HTTP request on the SAME tick.
    // This is the race: both arrive before the next server tick.
    h.sidecar.inject_ready();
    h.inject_post();

    // Step 4: Run until we get a response. Must be the handler's page.
    // The server may need multiple ticks to process READY then dispatch.
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;

    // ASSERT: never the failure page when sidecar is connected and READY
    // is in-flight. If we get one here, the production race condition
    // is confirmed.
    try resp.expect_ok();
}

test "sidecar: HTTP before READY → suspend then succeed" {
    // Even more adversarial: HTTP arrives BEFORE READY is sent.
    // Server should suspend (not answer the failure page) because sidecar IS connected
    // on the Unix socket — it just hasn't sent READY yet.
    //
    // After READY arrives, the suspended request should be resumed.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Connect sidecar (accepted, no READY yet).
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    // Connect HTTP and send request BEFORE READY.
    h.connect_http();
    h.inject_post();

    // Tick a few times — request should be suspended (no response yet).
    for (0..10) |_| {
        h.tick_server();
    }
    // Should NOT have a response yet (suspended, not answered).
    const early_resp = h.io.read_response(TestHarness.http_slot);
    const early_close = h.io.read_close_response(TestHarness.http_slot);

    if (early_resp) |resp| {
        // If we got a response, it should be the failure page, nothing
        // applied (sidecar not ready). This is the CURRENT behavior.
        // Ideally it would suspend and succeed after READY arrives, but
        // the failure page is acceptable here
        // because the sidecar hasn't sent READY — it's genuinely not ready.
        try resp.expect_failure(.nothing_applied);
        // Now send READY, inject another request — that one must succeed.
        h.sidecar.inject_ready();
        h.run_until(TestHarness.sidecar_connected);
        h.prepare_next_request();
        h.inject_post();
        const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp2.expect_ok();
        return;
    }
    if (early_close) |resp| {
        try resp.expect_failure(.nothing_applied);
        h.sidecar.inject_ready();
        h.run_until(TestHarness.sidecar_connected);
        h.prepare_next_request();
        h.inject_post();
        const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp2.expect_ok();
        return;
    }

    // No response yet — good, it's suspended. Now send READY.
    h.sidecar.inject_ready();
    // Tick until response arrives — should now succeed.
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
}

test "sidecar: try_dispatch during handshake window suspends (not the failure page)" {
    // Deterministic regression for the race where:
    //   - Sidecar Unix socket has been accepted (Connection.state == .connected)
    //   - READY frame has NOT yet been processed
    //     (server.sidecar_channels[0].ready == false)
    //   - An HTTP request arrives and reaches try_dispatch.
    //
    // Pre-fix, try_dispatch answered at once because sidecar_any_ready()
    // conflated "Unix accepted but handshake pending" with "sidecar
    // genuinely unavailable." Post-fix, server.sidecar_any_connection_in_handshake()
    // distinguishes the two, and the dispatch path suspends instead.
    //
    // Earlier race tests ("startup race" and "HTTP before READY") are
    // random-seed — they flaked 2/30 runs pre-fix (seeds 0x648c80c9
    // and 0x57fccd62). Post-fix they pass 30/30. But a revert of the
    // fix would be caught by those tests only probabilistically. This
    // one is deterministic by construction: it holds the sidecar in
    // the handshake window and asserts the response invariant
    // directly, without depending on the SimIO scheduler's seed-driven
    // ordering.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Drive the server to "Unix accepted, READY not sent" — the
    // handshake window.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    // HTTP request arrives during the window.
    h.connect_http();
    h.inject_post();

    // Tick until try_dispatch has decided one way or the other —
    // either the response has appeared (bug case: failure page) or
    // the connection has landed on the suspended queue (fix case).
    // `suspended_head` is private-by-convention but Zig allows field
    // access across files; reading it here is the cleanest way to
    // avoid depending on how many ticks the IO loop takes to parse
    // the request under a given SimIO ordering.
    const dispatched = struct {
        fn check(harness: *TestHarness) bool {
            if (harness.io.read_response(TestHarness.http_slot) != null) return true;
            if (harness.io.read_close_response(TestHarness.http_slot) != null) return true;
            if (harness.server.suspended_head != null) return true;
            return false;
        }
    }.check;
    h.run_until(dispatched);

    // Invariant: dispatch decision was "suspend", not "answer". A
    // response here means the fix is reverted.
    if (h.io.read_response(TestHarness.http_slot)) |resp| {
        std.debug.panic(
            "handshake-window race: expected no response, got status={d} — fix reverted?",
            .{resp.status_code},
        );
    }
    if (h.io.read_close_response(TestHarness.http_slot)) |resp| {
        std.debug.panic(
            "handshake-window race: expected no response, " ++
                "got status={d} (Connection: close) — fix reverted?",
            .{resp.status_code},
        );
    }

    // Close the handshake window. The suspended request must resume
    // and succeed with 200.
    h.sidecar.inject_ready();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
}

// TB-audit Finding 3 follow-up:
//
// We added marks at TWO layers — `shm: request_id mismatch` (active
// filter at shm_bus.zig:504) and `dispatch: no slot for request_id`
// (backstop at server.zig:1290). Both are defense-in-depth. Writing
// a sim test that exercises *only* the dispatch backstop turns out to
// require bypassing three earlier shm_bus filters (call_outstanding,
// slot_state, sent_request_ids); those filters by construction make
// the dispatch backstop unreachable from any frame the SHM layer
// would deliver. We keep the marks for production observability if a
// future bug ever opens that path, but skip the synthetic sim
// scenario rather than ship a test that asserts on a fragile bypass.
// The first layer has its test since 2026-12-05 ("a RESULT for
// another request is ignored and the right one still served").
//
// The lock-contention scenario suggested by the audit (multi-slot
// .execute_writes coordination) needs new harness machinery
// (multi-slot inject + cross-tick state observation) — deferred as
// its own follow-up rather than rushed here.

// =====================================================================
// Worker lifecycle
// =====================================================================

test "worker: dispatch → worker RESULT → what it names commits and releases the slot" {
    // Goal: the whole worker lifecycle through the real server. A
    // handler's RESULT dispatches a worker, the test plays the worker
    // process, and the server must run the operation the run names,
    // commit it with the log entry that resolves the dispatch, and
    // free the worker slot.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try h.run_worker_lifecycle(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{\"charge_id\":\"ch_1\"}",
    } });

    // Liveness: the server still serves requests afterwards.
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
}

test "request: a second sidecar process takes its share of the requests" {
    // More processes, more handlers running at once. A request goes to
    // the ready process with the fewest, and to that one only.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.enabled = false;
    h.sidecar_b.enabled = false;
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);
    const first = h.server.pipeline_slots[0].channel.?;
    const second = h.server.pipeline_slots[1].channel.?;
    try std.testing.expect(first != second);

    h.sidecar.enabled = true;
    h.sidecar_b.enabled = true;
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar_b.calls_processed);
    try std.testing.expect(h.request_slots_unowned());
}

test "sidecar: the response timeout kills the process that does not answer, not another" {
    // The stuck request is in slot 0 and was given to the process on
    // connection 1. The timeout closes connection 1, found by the
    // request's process and not by its slot, and asks for that process
    // to be killed. The process on connection 0, which answers, keeps
    // its connection and is not killed.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Two requests while only connection 0's process is ready: both
    // are given to it, one at a time, and it holds the second back.
    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.enabled = false;
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(one_slot_handle_pending);
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);
    const region = h.server.shm_bus.region.?;
    const held = @atomicLoad(u64, &region.slots[1].header.assignment, .seq_cst);
    h.sidecar.holders[1].seen = held;

    // Connection 1's process becomes ready, and never answers.
    h.connect_standby();
    h.sidecar_b.enabled = false;
    const process_a = h.sidecar.process;
    const process_b = h.sidecar_b.process;
    try std.testing.expect(process_a != process_b);

    // The first request is answered. The next one on its client takes
    // slot 0 and goes to the process with fewer requests: connection 1's.
    h.sidecar.enabled = true;
    const first = h.wait_response() orelse return error.TestUnexpectedResult;
    try first.expect_ok();
    h.prepare_next_request();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(two_slots_handle_pending);
    try std.testing.expect(h.server.pipeline_slots[0].channel.? == &h.server.sidecar_channels[1]);
    try std.testing.expect(h.server.pipeline_slots[1].channel.? == &h.server.sidecar_channels[0]);

    // Connection 0's process answers the request it held back.
    h.sidecar.holders[1].seen = 0;
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_failure(.nothing_applied);
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar_b.calls_processed);
    try std.testing.expect(h.server.sidecar_bus.connections[0].state == .connected);
    try std.testing.expect(h.server.sidecar_channels[0].ready);
    try std.testing.expect(h.server.sidecar_bus.connections[1].state == .closed);
    try std.testing.expect(!h.server.sidecar_channels[1].ready);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .idle));
    try std.testing.expectEqualSlices(u64, &.{process_b}, h.kills());
}

fn waiter_sent_its_second_call(h: *TestHarness) bool {
    return h.server.pipeline_slots[0].stage == .idle and
        h.server.pipeline_slots[1].stage == .handle_pending;
}

test "sidecar: a mutation that waited behind a stuck one is timed from its own CALL" {
    // Connection 0's process takes the mutation turn with a one-trip
    // mutation and hangs. A two-trip mutation given to connection 1's
    // process waits for the turn. When the timeout closes connection 0,
    // the waiting mutation sends its second CALL, and its process,
    // answering it in 500 ms, keeps its connection: the wait was not
    // that process's.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.enabled = false;
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    try std.testing.expectEqual(@as(?u8, 0), h.server.mutation_turn);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_until(one_slot_waits_for_the_turn);
    try std.testing.expect(h.server.pipeline_slots[1].channel.? == &h.server.sidecar_channels[1]);
    h.sidecar_b.enabled = false;

    h.run_server_until(waiter_sent_its_second_call);
    run_server_ticks(&h, 50);
    h.sidecar_b.enabled = true;
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_failure(.nothing_applied);
    try resps.b.expect_ok();
    try std.testing.expect(h.server.sidecar_bus.connections[0].state == .closed);
    try std.testing.expect(h.server.sidecar_bus.connections[1].state == .connected);
    try std.testing.expect(h.server.sidecar_channels[1].ready);
    try std.testing.expect(h.server.mutation_turn == null);
}

test "request: its slot names its process until the server is done with the CALL" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.request_slots_unowned());

    // Sent, not yet answered: the sidecar does not run this tick.
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    var named: u32 = 0;
    for (&h.server.shm_bus.region.?.slots) |*slot| {
        if (slot.header.assignment == 0) continue;
        try std.testing.expectEqual(h.sidecar.process, slot.header.owner);
        named += 1;
    }
    try std.testing.expectEqual(@as(u32, 1), named);

    // Its connection ends, and its process runs on: the request is
    // given up, the process's kill is asked (its close proves nothing
    // of a process that stays) and taken, and the slot is held, as the
    // server left it, until the process is reaped. The kill is a signal
    // queued, not a death: until it lands the process runs, and nothing
    // it writes in the slot is read.
    const process = h.sidecar.process;
    h.os.kills_held = true;
    const killed = marks.check("closed with no word of the server's: it is killed");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try killed.expect_hit();
    try std.testing.expectEqualSlices(u64, &.{process}, h.kills());
    try std.testing.expect(h.os.running(h.sidecar.os_serial) != null);
    const failed = h.wait_response() orelse return error.TestUnexpectedResult;
    try failed.expect_failure(.nothing_applied);
    const index = held_slot(&h, process).?;
    const slot = &h.server.shm_bus.region.?.slots[index];
    // It finishes its assignment: an answer, then done = g. The server
    // gave up on it, and reads nothing it stores.
    const len = protocol.build_result(&slot.response, 1, .success, "late").?;
    shm_process.call_answer(slot, slot.header.assignment, process, @intCast(len));
    // Another request, from another process: it takes the other slot,
    // never the held one, which is idle in the pipeline.
    h.connect_standby();
    h.prepare_next_request();
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(h.server.pipeline_slots[index].stage == .idle);
    try std.testing.expectEqual(@as(?u8, index), held_slot(&h, process));
    try std.testing.expectEqual(process, slot.header.owner);

    try std.testing.expect(h.os.running(h.sidecar.os_serial) != null);

    // Its kill lands, and its supervisor reaps it: the slot is free.
    h.os.kills_deliver();
    h.tick_server();
    try std.testing.expect(held_slot(&h, process) == null);
    try std.testing.expect(h.server.shm_bus.slot_available(index));
    try std.testing.expect(h.request_slots_unowned());
}

/// The index of the request slot held for `process` (`ShmBus.slot_held`):
/// its process gone, not reaped, and its owner word in shared memory as
/// the server left it.
fn held_slot(h: *TestHarness, process: u64) ?u8 {
    for (h.server.shm_bus.owners, 0..) |owner, index| {
        if (owner != process) continue;
        if (!h.server.shm_bus.slot_held(@intCast(index))) continue;
        assert(h.server.shm_bus.region.?.slots[index].header.owner == process);
        return @intCast(index);
    }
    return null;
}

test "request: a process reaped before its close is read holds no slot" {
    // The reverse order: the process exits while its CALL is out, and
    // its supervisor reaps it before the server reads the close (the
    // supervisor's tick runs between the server's). The reap is the
    // proof: the slot is free once the server stops waiting for it.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    const process = h.sidecar.process;
    const index = for (h.server.shm_bus.owners, 0..) |owner, index| {
        if (owner == process) break index;
    } else unreachable;
    h.os.exit(h.os.running(h.sidecar.os_serial).?.pid);
    h.supervision_tick();
    try std.testing.expect(h.server.shm_bus.call_outstanding[index]);
    try std.testing.expectEqual(.ended, h.server.shm_bus.owner_states[index]);
    h.run_server_until(TestHarness.sidecar_disconnected);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    try std.testing.expect(held_slot(&h, process) == null);
    try std.testing.expect(h.server.shm_bus.slot_available(@intCast(index)));
    try std.testing.expect(h.request_slots_unowned());
}

test "request: a server that started no sidecar quarantines a slot whose process ended" {
    // `--sidecar` without `--`: no reap is ever seen, so a slot whose
    // process ended with its CALL out is never given out again, and
    // said. With no slot left, the server stops: it would serve nothing.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = false, .supervised = false });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    const first = h.sidecar.process;
    const quarantined = marks.check("is quarantined");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try quarantined.expect_hit();
    const failed = h.wait_response() orelse return error.TestUnexpectedResult;
    try failed.expect_failure(.nothing_applied);
    const index = held_slot(&h, first).?;
    // Its process exits: no one tells this server, and the slot stays.
    h.sidecar_restart_as_new_process(&h.sidecar);
    for (0..50) |_| h.tick_server();
    try std.testing.expectEqual(@as(?u8, index), held_slot(&h, first));
    try std.testing.expect(h.server.stop == null);

    // Another process takes the other slot; it goes too, with its CALL
    // out: every slot is quarantined.
    h.connect_sidecar_unsettled();
    h.sidecar.enabled = false;
    h.prepare_next_request();
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    try std.testing.expect(held_slot(&h, h.sidecar.process) == null);
    const stops = marks.check("every request slot is quarantined");
    h.sidecar.disconnect();
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.server.stop != null) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    try stops.expect_hit();
    try std.testing.expectEqual(.slots_quarantined, h.server.stop.?);
    try std.testing.expect(held_slot(&h, first) != null);
}

test "request: a server that started no sidecar has a quarantined slot back once it is finished" {
    // `--sidecar` without `--`: a process that does not answer by the
    // CALL's limit is given up on (its connection ended; such a server
    // kills nothing), and its slot quarantined. The process lives on,
    // and finishes the CALL later (`done = g`, its last store for it):
    // the slot is the server's again, though no reap is ever seen.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = false, .supervised = false });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    const process = h.sidecar.process;
    const index = for (h.server.shm_bus.owners, 0..) |owner, index| {
        if (owner == process) break index;
    } else unreachable;
    const slot = &h.server.shm_bus.region.?.slots[index];
    // The process takes the CALL, and is slow.
    var holder: shm_process.Holder = .{};
    const buf = &h.sidecar.call_bufs[index];
    const call = switch (shm_process.call_take(slot, &holder, process, buf)) {
        .call => |call| call,
        else => return error.TestUnexpectedResult,
    };

    const quarantined = marks.check("is quarantined");
    for (0..constants.sidecar_response_timeout_ticks + 10) |_| {
        h.tick_server();
        if (held_slot(&h, process) != null) break;
    } else return error.TestUnexpectedResult;
    try quarantined.expect_hit();
    const failed = h.wait_response() orelse return error.TestUnexpectedResult;
    try failed.expect_failure(.nothing_applied);
    for (0..10) |_| h.tick_server();
    try std.testing.expectEqual(@as(?u8, @intCast(index)), held_slot(&h, process));

    // It finishes, with nothing: the slot comes back, and is given out.
    const back = marks.check("is back: the process its CALL was out to finished it");
    shm_process.call_finish_nothing(slot, call.assignment, process);
    h.tick_server();
    try back.expect_hit();
    try std.testing.expect(held_slot(&h, process) == null);
    try std.testing.expect(h.server.shm_bus.slot_available(@intCast(index)));
    try std.testing.expect(h.request_slots_unowned());
    try std.testing.expect(h.server.stop == null);
}

test "worker: request processes that come and go do not touch a run in a worker process" {
    // A run is given to a worker process. A request process that
    // arrives, leaves or ends does not run it and does not disturb it;
    // what the run names runs in whichever request process is ready.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    const index = h.worker_in_flight_index().?;
    const entry = &h.server.worker_dispatch.entries[index];
    const request_first = entry.request_id;
    const owner = entry.owner;
    try std.testing.expect(owner != h.sidecar.process);
    try std.testing.expectEqual(owner, h.worker_slot_owner(index));

    // A second request process arrives and leaves; then the first
    // ends and another takes its place.
    const mark = marks.check("worker failed: .");
    h.connect_standby();
    for (0..20) |_| h.tick_all();
    h.sidecar_b.disconnect();
    h.run_server_until(TestHarness.standby_closed);
    h.sidecar_replace();
    for (0..20) |_| h.tick_all();
    try mark.expect_not_hit();
    try std.testing.expect(entry.state == .in_flight);
    try std.testing.expectEqual(owner, h.worker_slot_owner(index));
    try std.testing.expectEqual(request_first, entry.request_id);
    try std.testing.expectEqual(@as(u8, 1), h.workers_in_flight_count());

    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{}",
    } });
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
}

test "worker: a worker that threw: its failure operation runs" {
    // Every dispatch resolves. A run that failed submits its worker's
    // failure operation, which commits as a named one does.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    try h.run_worker_lifecycle(.{ .threw = "card declined" });
    try std.testing.expectEqual(
        App.worker_failure(sidecar_harness.worker_operation),
        h.sidecar.submitted_handle_last.?.operation,
    );
    // Its process is not replaced (the adapters' contract, 2.7): no
    // kill, and the next run is given to the processes that were there.
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
    try h.run_worker_lifecycle(.none);
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
}

const channels_count = @typeInfo(@FieldType(Server, "sidecar_channels")).array.len;

/// The ids of the worker processes paired, in channel order.
fn worker_processes(h: *const TestHarness) [channels_count]u64 {
    var ids: [channels_count]u64 = @splat(0);
    for (&h.server.sidecar_channels, 0..) |*channel, index| {
        if (channel.ready and channel.role == .worker) ids[index] = channel.process;
    }
    return ids;
}

test "worker: a run that failed, of each class, keeps its process for the next run" {
    // A throw, an assertion, a limit and a CALL not read (protocol 26):
    // each fails its run, recorded with its class's cause, its failure
    // operation runs, and the process that answered is the one the next
    // run is given to. None is killed.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(16, false);
    h.connect_sidecar();
    h.connect_http();
    h.connect_workers();
    const processes = worker_processes(&h);
    var paired: u32 = 0;
    for (processes) |id| paired += @intFromBool(id != 0);
    try std.testing.expect(paired > 0);

    for (std.enums.values(protocol.FailureClass)) |class| {
        try h.run_worker_lifecycle(.{ .failed = .{ .class = class, .text = "why" } });
        try std.testing.expectEqual(
            App.worker_failure(sidecar_harness.worker_operation),
            h.sidecar.submitted_handle_last.?.operation,
        );
        try std.testing.expectEqual(@as(usize, 0), h.kills().len);
        try std.testing.expectEqual(processes, worker_processes(&h));
        // Its record: the cause of its class, its kind, the text.
        var header: failure_record.SlotHeader = undefined;
        const cause = failure_record.Cause.of_class(class, true);
        const target = h.failures.?.target;
        _ = failure_record.newest_of_cause(target, 16, cause, &header) orelse
            return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            @intFromEnum(failure_record.SlotKind.worker_run),
            header.slot_kind,
        );
        try std.testing.expectEqual(@intFromEnum(failure_record.kind_of(cause)), header.kind);
        try std.testing.expectEqualStrings("why", header.text());
        // The failure operation is told `threw`, whatever the class
        // (piece 10.2, C-S6): the log's format is unchanged.
        const body = h.sidecar.submitted_handle_last.?.body();
        try std.testing.expect(std.mem.indexOf(u8, body, "\"ended\":\"threw\"") != null);
    }
    // And a run that names nothing, on the same processes.
    try h.run_worker_lifecycle(.none);
    try std.testing.expectEqual(processes, worker_processes(&h));
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
}

// =====================================================================
// An answer that breaks the protocol closes its process's connection
// (`docs/internal/decision-sidecar-fault-model.md`).
// =====================================================================

fn read_and_two_trips_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .handle_pending) == 1 and
        slots_in_stage(h, .route_prefetch_pending) == 1;
}

test "sidecar: a violation fails its request, ends the others, the next process serves" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    const killed_id = h.sidecar.process;
    // A read on one trip (`GET /collections`, list_collections), and a
    // request on two, both waiting on the one process.
    h.io.inject_get(TestHarness.http_slot, "/collections");
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"q\":\"anything\"}");
    h.run_server_until(read_and_two_trips_pending);

    // The sidecar answers the read alone, with a RESULT too short to
    // hold a status, and nothing more.
    const region = h.server.shm_bus.region.?;
    for (h.server.pipeline_slots, 0..) |*slot, index| {
        if (slot.stage != .route_prefetch_pending) continue;
        const assignment = @atomicLoad(u64, &region.slots[index].header.assignment, .seq_cst);
        h.sidecar.holders[index].seen = assignment;
    }
    h.sidecar.handle_result_cut_short = true;
    const mark = marks.check("sidecar: protocol violation by .");
    h.sidecar.tick();
    h.sidecar.enabled = false;
    h.sidecar.handle_result_cut_short = false;

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resps.a.expect_failure(.failed);
    try resps.b.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expect(h.primary_closed());
    // Killed as well: closed alone, a process stuck elsewhere would
    // never see it.
    try std.testing.expectEqualSlices(u64, &.{killed_id}, h.kills());

    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
}

test "sidecar: the slot of a RESULT that broke the protocol is held until its process is reaped" {
    // The read takes a slot's answer, and gives the slot back, before
    // the server judges it. The process that wrote an answer it should
    // not have is the one the server gives up on, and it may write the
    // slot again: the slot is held for it, as one whose CALL was out to
    // it at its kill, until the kill lands and it is reaped.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const killed_id = h.sidecar.process;
    h.os.kills_held = true;
    h.io.inject_get(TestHarness.http_slot, "/collections");
    h.run_server_until(one_read_pending);
    h.sidecar.handle_result_cut_short = true;
    h.sidecar.tick();
    h.sidecar.enabled = false;
    h.sidecar.handle_result_cut_short = false;
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    try std.testing.expectEqualSlices(u64, &.{killed_id}, h.kills());
    try std.testing.expect(h.os.running(h.sidecar.os_serial) != null);

    const bus = &h.server.shm_bus;
    const index: u8 = for (bus.owners, 0..) |owner, index| {
        if (owner == killed_id) break @intCast(index);
    } else return error.TestUnexpectedResult;
    try std.testing.expect(bus.slot_held(index));
    try std.testing.expect(!bus.slot_available(index));
    for (0..10) |_| h.tick_server();
    try std.testing.expect(bus.slot_held(index));

    // The kill lands, and the supervisor reaps it: the slot is free.
    h.os.kills_deliver();
    h.tick_server();
    try std.testing.expect(bus.slot_available(index));
    try std.testing.expect(h.request_slots_unowned());
}

fn one_read_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .handle_pending) == 1;
}

test "sidecar: a RESULT on a request process's socket ends its connection, not the server" {
    // A request process answers each CALL in its shared-memory slot
    // and says one thing on its socket, its READY. A frame after it
    // breaks the protocol, whatever it holds: a RESULT there is not
    // taken for the answer to the CALL, which is still out in its slot
    // to that process. A well-formed answer of either trip and one
    // the server could not read are refused alike: the connection is
    // ended and the process's kill asked, the request is answered
    // nothing applied, and the process started in its place serves.
    // Under rule H the slot of the CALL is the process's until it is
    // reaped, even once it finishes that CALL after all.
    for (std.enums.values(SocketAnswer)) |answer| try socket_answer_refused(answer);
}

const SocketAnswer = enum { one_trip, two_trips, cut_short };

fn socket_answer_refused(answer: SocketAnswer) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const killed_id = h.sidecar.process;
    h.sidecar.answer_on_socket = true;
    h.sidecar.handle_result_cut_short = answer == .cut_short;
    switch (answer) {
        .one_trip, .cut_short => h.io.inject_get(TestHarness.http_slot, "/collections"),
        .two_trips => h.io.inject_post(
            TestHarness.http_slot,
            two_trips_path,
            "{\"q\":\"anything\"}",
        ),
    }
    h.os.kills_held = true;
    const violation = marks.check("on its socket after READY: a violation");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try violation.expect_hit();
    try resp.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.calls_processed);
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expect(h.primary_closed());
    try std.testing.expectEqualSlices(u64, &.{killed_id}, h.kills());
    try std.testing.expect(h.os.running(h.sidecar.os_serial) != null);

    // Rule H: the CALL answered on the socket is still the process's,
    // unfinished, in its slot. The slot is held for it while its kill
    // has not landed, and stays held when it finishes that CALL late:
    // a server that supervises waits for the reap.
    const index = held_slot(&h, killed_id) orelse return error.TestUnexpectedResult;
    const slot = &h.server.shm_bus.region.?.slots[index];
    const assignment = h.server.shm_bus.assignments[index];
    try std.testing.expect(assignment != 0);
    try std.testing.expect(slot.header.done != assignment);
    for (0..10) |_| h.tick_server();
    try std.testing.expectEqual(@as(?u8, index), held_slot(&h, killed_id));
    shm_process.call_finish_nothing(slot, assignment, killed_id);
    for (0..10) |_| h.tick_server();
    try std.testing.expectEqual(@as(?u8, index), held_slot(&h, killed_id));
    h.os.kills_deliver();
    h.tick_server();
    try std.testing.expect(held_slot(&h, killed_id) == null);
    try std.testing.expect(h.server.shm_bus.slot_available(index));

    h.sidecar.answer_on_socket = false;
    h.sidecar.handle_result_cut_short = false;
    h.sidecar_replace_closed();
    h.prepare_next_request();
    h.inject_post();
    const next = h.wait_response() orelse return error.TestUnexpectedResult;
    try next.expect_ok();
    try std.testing.expect(h.request_slots_unowned());
}

test "sidecar: a RESULT on the socket, unsupervised, holds its slot until done" {
    // `--sidecar` without `--`: the connection of a process that
    // answers on its socket is ended (such a server kills nothing), and
    // the slot of its CALL is quarantined, the CALL still the
    // process's. When the process finishes that CALL (`done = g`, its
    // last store for it) the slot is the server's again.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = false, .supervised = false });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const process = h.sidecar.process;
    h.sidecar.answer_on_socket = true;
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const violation = marks.check("on its socket after READY: a violation");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try violation.expect_hit();
    try resp.expect_failure(.nothing_applied);
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
    h.sidecar.enabled = false;
    h.sidecar.answer_on_socket = false;
    for (0..10) |_| h.tick_server();
    const index = held_slot(&h, process) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), h.server.shm_bus.slots_gone_count());
    const slot = &h.server.shm_bus.region.?.slots[index];
    const assignment = h.server.shm_bus.assignments[index];
    try std.testing.expect(assignment != 0);

    const back = marks.check("is back: the process its CALL was out to finished it");
    shm_process.call_finish_nothing(slot, assignment, process);
    h.tick_server();
    try back.expect_hit();
    try std.testing.expect(held_slot(&h, process) == null);
    try std.testing.expect(h.request_slots_unowned());
    try std.testing.expect(h.server.stop == null);
}

// =====================================================================
// A process given up on is killed: the server names it by the id its
// supervisor started it with, and the supervisor kills its group
// (`Server.sidecar_kills`, `supervision.zig`). A process the kernel
// names no group for is not paired: it could not be shown to be the one
// a kill would reach.
// =====================================================================

test "sidecar: when the kernel gives no group, a request process is not paired" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.io.peer_group_known = false;
    const mark = marks.check("the kernel gave no process group for its connection");
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.sidecar.inject_ready();
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.clients[h.sidecar.slot].server_closed) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expect(!h.server.sidecar_any_ready());
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);

    // Named again, the same process pairs.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.primary_closed);
    h.io.peer_group_known = true;
    h.connect_sidecar();
    try std.testing.expect(h.server.sidecar_any_ready());
}

test "request deadline: a request waiting for a sidecar's handshake is answered at it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Connected, no READY: the request is suspended, and nothing else
    // would ever answer it.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);
    h.connect_http();
    h.inject_post();
    h.run_server_until(request_suspended);
    const dispatched_tick = h.server.suspended_head.?.dispatched_tick;
    const mark = marks.check("request deadline: waited");
    while (h.server.tick_count -% dispatched_tick < constants.request_deadline_ticks - 1) {
        h.tick_server();
    }
    try std.testing.expect(h.io.read_response(TestHarness.http_slot) == null);
    try std.testing.expect(h.server.suspended_head != null);
    h.tick_server();
    try mark.expect_hit();
    try std.testing.expect(h.server.suspended_head == null);
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.nothing_applied);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
}

fn request_suspended(h: *TestHarness) bool {
    return h.server.suspended_head != null;
}
