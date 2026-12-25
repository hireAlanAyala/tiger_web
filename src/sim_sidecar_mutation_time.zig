//! Sidecar sim tests: the time of a mutation only goes forward
//! (`docs/internal/decision-operation-time.md`, decision 4). The wall
//! clock is set back here, under mutations of every kind and across a
//! restart: each mutation's time is after the last committed one's, one
//! operation has one time in all its CALLs, and a read has the clock's.

const std = @import("std");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const project = @import("project");
const native_script = sidecar_harness.native_script;
const native_path = sidecar_harness.native_path;
const two_trips_path = sidecar_harness.two_trips_path;
const TestHarness = sidecar_harness.TestHarness;
const run_server_ticks = sidecar_harness.run_server_ticks;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;

const read_path = "/products/aabbccdd11223344aabbccdd11223344";
const collection_path = "/collections/aabbccdd11223344aabbccdd11220002";

/// A write any number of mutations can make, one row each: a mutation
/// that writes nothing has no log entry.
const write_again = "INSERT INTO login_codes (email, code, expires_at) VALUES ('t', 't', 1) " ++
    "ON CONFLICT DO UPDATE SET expires_at = expires_at + 1;";

/// A clock set back by more than any test here runs for.
const back_s = 3_600;

/// The times of the CALLs since `calls_before`, all of one operation:
/// the one they carried.
fn call_time_since(h: *const TestHarness, calls_before: u32) !i64 {
    const calls = h.sidecar.call_times[calls_before..h.sidecar.call_times_count];
    try std.testing.expect(calls.len > 0);
    for (calls) |call| try std.testing.expectEqual(calls[0].now_ms, call.now_ms);
    return calls[0].now_ms;
}

const Request = enum { one_trip, two_trips, read };

/// Send the request and take its answer: the time its CALLs carried.
fn request_time(h: *TestHarness, request: Request) !i64 {
    h.prepare_next_request();
    const calls_before = h.sidecar.call_times_count;
    const last_before_ms = h.sm.mutation_last_ms;
    h.sidecar.write_sql = if (request == .read) null else write_again;
    switch (request) {
        .one_trip => h.inject_post(),
        .two_trips => h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}"),
        .read => h.io.inject_get(TestHarness.http_slot, read_path),
    }
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    const calls: u32 = if (request == .two_trips) 2 else 1;
    try std.testing.expectEqual(calls_before + calls, h.sidecar.call_times_count);
    const now_ms = try call_time_since(h, calls_before);
    const last_ms = if (request == .read) last_before_ms else now_ms;
    try std.testing.expectEqual(last_ms, h.sm.mutation_last_ms);
    return now_ms;
}

test "mutation time: with the clock set back every write's is after the last, a read's is not" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    // The clock is right: the time is the clock's.
    const first_ms = try request_time(&h, .one_trip);
    try std.testing.expect(first_ms <= h.sm.now_ms);
    try std.testing.expect(first_ms > h.sm.now_ms - std.time.ms_per_s);

    h.time_sim.advance(-back_s);
    try std.testing.expectEqual(first_ms + 1, try request_time(&h, .one_trip));
    // Both CALLs of the two trips carried it (`call_time_since`).
    try std.testing.expectEqual(first_ms + 2, try request_time(&h, .two_trips));

    // A read is not a mutation: what the clock says.
    const read_ms = try request_time(&h, .read);
    try std.testing.expect(read_ms <= h.sm.now_ms);
    try std.testing.expect(read_ms < first_ms - (back_s - 60) * std.time.ms_per_s);

    // A native handle's, in the whole seconds it is given, and in its
    // render as in its handle.
    h.prepare_next_request();
    native_script.dispatch_count = 0;
    h.io.inject_post(TestHarness.http_slot, native_path, "");
    const native = h.wait_response() orelse return error.TestUnexpectedResult;
    try native.expect_ok();
    try std.testing.expectEqual(first_ms + 3, h.sm.mutation_last_ms);
    const native_s = @divFloor(first_ms + 3, std.time.ms_per_s);
    try std.testing.expectEqual(native_s, native_script.now_handle);
    try std.testing.expectEqual(native_s, native_script.now_render);
    // The log's entry, too.
    try std.testing.expectEqual(native_s, (try h.wal_entry_last()).timestamp);

    // The clock is set right: its time again.
    h.time_sim.advance(back_s + 60);
    h.tick_all();
    const caught_up_ms = try request_time(&h, .one_trip);
    try std.testing.expect(caught_up_ms > first_ms + 50 * std.time.ms_per_s);
    try std.testing.expect(caught_up_ms <= h.sm.now_ms);
}

test "mutation time: an action a worker's run submitted, and a cron's run, go forward too" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const first_ms = try request_time(&h, .one_trip);
    h.sidecar.write_sql = null;
    h.time_sim.advance(-back_s);

    h.prepare_next_request();
    const calls_before = h.sidecar.call_times_count;
    try h.run_worker_lifecycle(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{}",
    } });
    // The request that dispatched, then both CALLs of what its run
    // submitted, with one time.
    const calls = h.sidecar.call_times[calls_before..h.sidecar.call_times_count];
    try std.testing.expectEqual(@as(usize, 3), calls.len);
    try std.testing.expectEqual(first_ms + 1, calls[0].now_ms);
    try std.testing.expectEqual(first_ms + 2, calls[1].now_ms);
    try std.testing.expectEqual(first_ms + 2, calls[2].now_ms);

    // The next run of a cron, whichever it is.
    const crons_before = h.sidecar.cron_calls_processed;
    for (0..2 * App.cron_intervals_ticks[0]) |_| {
        if (h.sidecar.cron_calls_processed > crons_before) break;
        h.tick_all();
    }
    try std.testing.expectEqual(crons_before + 1, h.sidecar.cron_calls_processed);
    try std.testing.expectEqual(first_ms + 3, h.sidecar.cron_last.?.now_ms);
}

test "mutation time: the clock set back while one write is in flight and one waits" {
    for ([_][]const u8{ two_trips_path, native_path }) |path_second| {
        try clock_back_in_flight(path_second);
    }
}

fn clock_back_in_flight(path_second: []const u8) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    // The first is out, at the clock's time; the second waits with no
    // slot, and no time. The clock is set back under both.
    native_script.dispatch_count = 0;
    h.inject_post();
    h.run_server_until(one_slot_handle_pending);
    const holder = h.server.mutation_turn.?;
    const first_ms = h.server.pipeline_slots[holder].now_ms;
    const waits = marks.check("mutation turn: connection waits");
    h.io.inject_post(TestHarness.http_slot_b, path_second, "{}");
    run_server_ticks(&h, 20);
    try waits.expect_hit();
    h.time_sim.advance(-back_s);
    run_server_ticks(&h, 5);
    try std.testing.expect(h.sm.now_ms < first_ms);
    try std.testing.expectEqual(first_ms, h.server.pipeline_slots[holder].now_ms);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    // The first kept its time; the second's is after it.
    try std.testing.expectEqual(first_ms, h.sidecar.call_times[0].now_ms);
    try std.testing.expectEqual(first_ms + 1, h.sm.mutation_last_ms);
    if (path_second.ptr == two_trips_path.ptr) {
        try std.testing.expectEqual(first_ms + 1, try call_time_since(&h, 1));
    }
}

fn one_slot_route_prefetch_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .route_prefetch_pending) == 1;
}

test "mutation time: the clock set either way between the two trips: both carry one time" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for ([_]i64{ -back_s, 2 * back_s }) |step_s| {
        h.prepare_next_request();
        const calls_before = h.sidecar.call_times_count;
        h.io.inject_post(TestHarness.http_slot, two_trips_path, "{}");
        h.run_server_until(one_slot_route_prefetch_pending);
        h.time_sim.advance(step_s);
        run_server_ticks(&h, 5);
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        try std.testing.expectEqual(calls_before + 2, h.sidecar.call_times_count);
        const now_ms = try call_time_since(&h, calls_before);
        try std.testing.expectEqual(now_ms, h.sm.mutation_last_ms);
    }
}

test "mutation time: a mutation that does not commit leaves the last one's time" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const first_ms = try request_time(&h, .one_trip);
    h.time_sim.advance(-back_s);

    h.prepare_next_request();
    const op_before = h.wal.?.op;
    const calls_before = h.sidecar.call_times_count;
    h.sidecar.handle_fails = true;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    h.sidecar.handle_fails = false;
    try std.testing.expectEqual(first_ms + 1, try call_time_since(&h, calls_before));
    try std.testing.expectEqual(first_ms, h.sm.mutation_last_ms);
    try std.testing.expectEqual(op_before, h.wal.?.op);

    // Nothing recorded that time: the next takes it.
    try std.testing.expectEqual(first_ms + 1, try request_time(&h, .one_trip));
}

test "mutation time: after a restart the first write's is after every one the log holds" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // The clock was an hour ahead, and is right at the restart (the
    // harness starts every server at one hour).
    h.time_sim.advance(back_s);
    h.tick_all();
    const last_ms = try request_time(&h, .one_trip);
    try std.testing.expectEqual(
        @divFloor(last_ms, std.time.ms_per_s),
        (try h.wal_entry_last()).timestamp,
    );

    try h.restart();
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.sm.now_ms < last_ms);
    // The log keeps the second: the first is the next one's start,
    // unless a cron ran first and took it.
    const second_next_ms = (@divFloor(last_ms, std.time.ms_per_s) + 1) * std.time.ms_per_s;
    const crons = h.sidecar.cron_calls_processed;
    const next_ms = try request_time(&h, .one_trip);
    try std.testing.expectEqual(second_next_ms + crons, next_ms);
    try std.testing.expect(next_ms > last_ms);
    try std.testing.expect(try request_time(&h, .read) < last_ms);
}

test "mutation time: a sign-in while it is ahead of the clock is signed in, and revocable" {
    // A cookie is judged by the clock, and one stamped a minute ahead
    // of it names nobody: the stamp and the cutoff are the clock's, not
    // the operation's time.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try request_time(&h, .one_trip);
    comptime assert(back_s * std.time.ms_per_s > constants.session_issued_ahead_max_ms);
    h.time_sim.advance(-back_s);
    // The default cookie was issued before the clock was set back.
    h.io.cookie = .none;

    const user: u128 = 0x77;
    for ([_]App.SessionChange{ .{ .sign_in = user }, .{ .revoke_sign_in = user } }) |session| {
        h.prepare_next_request();
        h.sidecar.session = session;
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        h.sidecar.session = .none;
        const cookie = (try resp.cookie()) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(user, cookie.user);
        try std.testing.expect(cookie.issued_ms <= h.sm.now_ms + std.time.ms_per_s);
        try std.testing.expect(h.sm.mutation_last_ms > h.sm.now_ms + std.time.ms_per_min);

        h.io.cookie = .{ .signed = cookie };
        _ = try request_time(&h, .one_trip);
        const call = h.sidecar.call_times[h.sidecar.call_times_count - 1];
        try std.testing.expectEqual(user, call.user);
    }
}

test "mutation time: past the limit ahead of the clock it is said once, until the clock is right" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try request_time(&h, .one_trip);
    const words = "mutation time: ";

    // Behind by less than the limit: nothing to say.
    const limit_s = @divExact(constants.mutation_ahead_log_ms, std.time.ms_per_s);
    h.time_sim.advance(-@divExact(limit_s, 2));
    const near = marks.check(words);
    _ = try request_time(&h, .one_trip);
    try near.expect_not_hit();

    for (0..2) |_| {
        h.time_sim.advance(-2 * limit_s);
        // A read asks for no mutation's time.
        const read = marks.check(words);
        _ = try request_time(&h, .read);
        try read.expect_not_hit();
        const said = marks.check(words);
        _ = try request_time(&h, .one_trip);
        try said.expect_hit();
        const again = marks.check(words);
        _ = try request_time(&h, .one_trip);
        try again.expect_not_hit();
        // Caught up: the next time it falls behind is said again.
        h.time_sim.advance(4 * limit_s);
        _ = try request_time(&h, .one_trip);
    }
}

test "2-RT: a read's route result that names a write no route of it names is a violation" {
    // The request's phases ran without the turn, at a read's time: a
    // write of it would be neither in order nor of a time after the
    // last. The route table says the path names no write, and the SDK's
    // route functions are that table's.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_before = h.wal.?.op;
    const last_ms = h.sm.mutation_last_ms;
    comptime assert(App.Operation.create_product.is_mutation());
    comptime assert(!project.live_operation_two_trips.is_mutation());
    h.sidecar.route_operation = .create_product;
    const calls_before = h.sidecar.calls_processed;
    const mark = marks.check("a write no route of the request names");
    h.io.inject_get(TestHarness.http_slot, collection_path);
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(calls_before + 1, h.sidecar.calls_processed);
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(last_ms, h.sm.mutation_last_ms);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    try std.testing.expect(!h.server.sidecar_any_ready());
}
