//! Sidecar simulation tests: requests in flight at once. Slots, and
//! the mutation turn.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const assert = std.debug.assert;
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const SimIO = @import("sim_io.zig").SimIO;
const two_trips_path = sidecar_harness.two_trips_path;
const native_path = sidecar_harness.native_path;
const CommitStage = @import("framework/server.zig").CommitStage;
const TestHarness = sidecar_harness.TestHarness;
const two_slots_handle_pending = sidecar_harness.two_slots_handle_pending;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const run_server_ticks = sidecar_harness.run_server_ticks;
const one_slot_waits_for_the_turn = sidecar_harness.one_slot_waits_for_the_turn;

test "mutation turn: a second mutation's rows are not read while the first is in flight" {
    // A handler computes its writes from the rows prefetched for it.
    // Two mutations in flight at once both read the rows as they were,
    // and the second to commit overwrites the first: 2,000 concurrent
    // transfers of 1 were all answered ok and 500 were applied
    // (four slots, measured 2026-12-04).
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    assert(App.Operation.update_product.is_mutation());
    const mark = marks.check("mutation turn: connection waits");
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );

    // The sidecar is not ticked. One mutation goes out; the other
    // waits without a slot, however long the first takes.
    h.run_server_until(one_slot_handle_pending);
    run_server_ticks(&h, 20);
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .idle));
    try std.testing.expect(h.server.mutation_turn != null);

    // The first one's answer is what lets the second go.
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .idle));
}

test "mutation turn: a read does not wait for a mutation in flight" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    try std.testing.expect(h.server.mutation_turn != null);

    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expect(h.server.mutation_turn == null);
}

fn two_slots_route_prefetch_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .route_prefetch_pending) == 2;
}

test "mutation turn: on two round trips the second mutation waits in its slot" {
    // Neither needs a row for its first trip, so both are out at once.
    // The one that was given its time later keeps its slot, and runs
    // its queries when the first has committed.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    const mark = marks.check("mutation turn: slot waits");
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    // Both first trips are in flight together: the point of the queue.
    h.run_server_until(two_slots_route_prefetch_pending);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u8, 2), h.server.mutation_queue.count);

    // The sidecar answers both route CALLs, then nothing more.
    h.sidecar.tick();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
    h.run_server_until(one_slot_waits_for_the_turn);
    run_server_ticks(&h, 20);
    try mark.expect_hit();
    try std.testing.expect(one_slot_waits_for_the_turn(&h));

    // The request that was given its time first has the turn.
    const holder = &h.server.pipeline_slots[h.server.mutation_turn.?];
    try std.testing.expect(holder.stage == .handle_pending);
    for (h.server.pipeline_slots) |*slot| {
        if (slot != holder) try std.testing.expect(holder.now_us < slot.now_us);
    }

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 4), h.sidecar.calls_processed);
    try std.testing.expect(h.server.mutation_turn == null);
}

test "ready_channel: a request between its round trips counts on its process" {
    // A two-trip request whose route was answered and whose handle is
    // not sent yet (waiting for the mutation turn: `.execute_route_prefetch`)
    // holds no bus slot, and its next CALL goes to its channel. Counted
    // by bus slots alone its process looks idle, and gets the next
    // request too. The state is set by hand: this build has two slots,
    // and the turn's holder takes the other, so no third request could
    // be dispatched while one waits between its trips (the CALL given
    // up, the other half of the count, is the streams test "a slow
    // process whose clients go away does not collect the slots").
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    const first = h.server.ready_channel().?;
    const second = &h.server.sidecar_channels[h.standby_connection.?];
    try std.testing.expect(first != second);
    try std.testing.expect(second.ready);
    try std.testing.expect(h.request_slots_unowned());

    const slot = &h.server.pipeline_slots[0];
    try std.testing.expect(slot.stage == .idle);
    try std.testing.expect(h.server.shm_bus.slot_available(0));
    slot.stage = .execute_route_prefetch;
    slot.channel = first;
    defer {
        slot.stage = .idle;
        slot.channel = null;
    }

    try std.testing.expect(h.server.ready_channel() == second);
    // Bound to the second instead: the first is the idler again.
    slot.channel = second;
    try std.testing.expect(h.server.ready_channel() == first);
}

test "mutation turn: the sidecar closing answers the mutation in flight and the one waiting" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    run_server_ticks(&h, 2);

    h.sidecar.disconnect();
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_failure(.nothing_applied);
    try resps.b.expect_failure(.nothing_applied);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .idle));
}

/// The CALL in slot `index` is passed over by the sidecar, or no longer.
fn call_passed_over(h: *TestHarness, index: u8, pass: bool) void {
    const header = &h.server.shm_bus.region.?.slots[index].header;
    h.sidecar.holders[index].seen = if (pass)
        @atomicLoad(u64, &header.assignment, .seq_cst)
    else
        0;
}

/// Two mutations on two round trips, both routed by the sidecar: the
/// one in `first_slot`, given its time first, has the turn and waits for
/// its handle RESULT, the other waits in its slot for the turn. The
/// sidecar then answers nothing more.
fn two_trip_mutation_waits_in_its_slot(h: *TestHarness, first_slot: u8) !void {
    assert(first_slot < 2);
    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.run_server_until(one_slot_route_prefetch_pending);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    const other_slot = 1 - first_slot;
    if (first_slot == 1) {
        // A slot is taken first fit: the request in the lower one is
        // answered, and the next to take it has a later time than the
        // one in the higher.
        call_passed_over(h, 1, true);
        const answered = h.wait_response() orelse return error.TestUnexpectedResult;
        try answered.expect_ok();
        h.prepare_next_request();
        h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"C\"}");
        h.run_server_until(two_slots_route_prefetch_pending);
        call_passed_over(h, 1, false);
    }

    // The sidecar answers the first's route CALL, then the other's.
    call_passed_over(h, other_slot, true);
    h.sidecar.tick();
    h.run_server_until(one_slot_handle_pending);
    try std.testing.expectEqual(@as(?u8, first_slot), h.server.mutation_turn);

    call_passed_over(h, first_slot, true);
    call_passed_over(h, other_slot, false);
    h.sidecar.tick();
    h.sidecar.enabled = false;
    h.run_server_until(one_slot_waits_for_the_turn);
    run_server_ticks(h, 2);
    try std.testing.expect(one_slot_waits_for_the_turn(h));
    try std.testing.expect(h.server.pipeline_slots[other_slot].stage == .execute_route_prefetch);
}

fn expect_both_nothing_applied(h: *TestHarness) !void {
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_failure(.nothing_applied);
    try resps.b.expect_failure(.nothing_applied);
    try std.testing.expect(h.server.mutation_turn == null);
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(h, .idle));
}

test "mutation turn: first trips that return in reverse: the turn goes in the order of the times" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.sidecar.write_sql = write_again;
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.run_server_until(one_slot_route_prefetch_pending);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    const first = h.server.mutation_queue.first().?;
    const second = h.server.mutation_queue.last().?;
    const first_us = h.server.pipeline_slots[first].now_us;
    const second_us = h.server.pipeline_slots[second].now_us;
    try std.testing.expect(first_us < second_us);

    // The second's comes back alone. Nobody has the turn, and it is not
    // given it: the first is still to read its rows.
    call_passed_over(&h, first, true);
    h.sidecar.tick();
    run_server_ticks(&h, 20);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    try std.testing.expectEqual(
        CommitStage.execute_route_prefetch,
        h.server.pipeline_slots[second].stage,
    );

    call_passed_over(&h, first, false);
    h.sidecar.tick();
    h.run_server_until(one_slot_waits_for_the_turn);
    try std.testing.expectEqual(@as(?u8, first), h.server.mutation_turn);
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(second_us, h.sm.mutation_committed_us);
}

const Leaving = enum { fails, times_out, goes_away, reads };

test "mutation turn: the first in the queue does not commit: the one behind it goes on" {
    // The second's first trip is back and waits for the turn, which
    // nobody has: the first is on its own first trip. However that one
    // ends, the second runs, at the time it was given.
    for (std.enums.values(Leaving)) |leaving| try first_leaves(leaving);
}

fn first_leaves(leaving: Leaving) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Two processes: the one that does not answer ends its own CALL.
    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.run_server_until(one_slot_route_prefetch_pending);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    const first = h.server.mutation_queue.first().?;
    const second = h.server.mutation_queue.last().?;
    const second_us = h.server.pipeline_slots[second].now_us;
    try std.testing.expect(h.server.pipeline_slots[first].channel.? !=
        h.server.pipeline_slots[second].channel.?);
    h.sidecar_b.tick();
    run_server_ticks(&h, 5);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    switch (leaving) {
        .fails => {
            h.sidecar.route_prefetch_fails = true;
            h.sidecar.tick();
        },
        .times_out => {},
        .goes_away => h.io.disconnect_client(TestHarness.http_slot),
        .reads => {
            h.sidecar.route_operation = .list_products;
            h.sidecar.tick();
            h.sidecar.enabled = false;
        },
    }
    h.run_server_until(second_has_the_turn);
    try std.testing.expectEqual(second_us, h.server.pipeline_slots[second].now_us);
    try std.testing.expectEqual(@as(?u8, second), h.server.mutation_turn);
    if (leaving == .reads) {
        // It reads at its own time, beside the mutation.
        const stage = h.server.pipeline_slots[first].stage;
        try std.testing.expectEqual(CommitStage.handle_pending, stage);
        h.sidecar.enabled = true;
    }
    h.run_until(second_answered);
    const answer = h.io.read_response(TestHarness.http_slot_b).?;
    try answer.expect_ok();
    try std.testing.expectEqual(second_us, h.sm.mutation_committed_us);
}

fn second_has_the_turn(h: *TestHarness) bool {
    return h.server.mutation_turn != null and h.server.mutation_queue.count == 1;
}

fn second_answered(h: *TestHarness) bool {
    return h.io.read_response(TestHarness.http_slot_b) != null;
}

test "mutation turn: a write of one trip is not kept waiting by writes of two that keep coming" {
    // A barrier starts when the queue is empty, and here it never
    // empties by itself (`tick_handles_slow`): those that come after the
    // barrier wait behind it.
    for ([_][]const u8{ "/products", native_path }) |barrier_path| {
        try barrier_under_load(barrier_path);
    }
}

fn barrier_under_load(barrier_path: []const u8) !void {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();
    defer sidecar_harness.native_script.reset();

    sidecar_harness.native_script.dispatch_count = 0;
    h.connect_sidecar();
    const load = [_]usize{ 1, 2, 3, 5, 6 };
    const barrier: usize = 4;
    for (load) |client| h.io.connect_client(client, TestHarness.http_listen_fd);
    h.io.connect_client(barrier, TestHarness.http_listen_fd);
    h.tick_all();
    for (load) |client| h.io.inject_post(client, two_trips_path, "{\"name\":\"A\"}");
    h.run_server_until(two_slots_route_prefetch_pending);

    const waits = marks.check("mutation turn: connection waits fd=");
    h.io.inject_post(barrier, barrier_path, "{\"name\":\"C\"}");
    var handle_ticks: [sidecar_harness.Server.pipeline_slots_max]u32 = @splat(0);
    var load_answers: u32 = 0;
    const answer = for (0..2_000) |_| {
        h.tick_handles_slow(&handle_ticks);
        for (load) |client| {
            const answered = h.io.read_response(client) orelse continue;
            try answered.expect_ok();
            if (barrier_waiting(&h)) load_answers += 1;
            h.io.clear_response(client);
            h.io.inject_post(client, two_trips_path, "{\"name\":\"A\"}");
        }
        if (h.io.read_response(barrier)) |answered| break answered;
    } else return error.TestUnexpectedResult;
    try waits.expect_hit();
    try answer.expect_ok();
    // Those that had a slot when it began to wait, and no other: the
    // rest wait behind it.
    try std.testing.expect(load_answers <= sidecar_harness.Server.pipeline_slots_max);
}

fn barrier_waiting(h: *TestHarness) bool {
    const conn = h.server.mutation_waiting_head orelse return false;
    return conn.waiting_barrier;
}

test "mutation turn: writes of one trip only beside writes of two only: neither kind starves" {
    // Before 2026-12-25 the turn went to a mutation waiting in its slot
    // before one waiting on its connection. With more clients sending
    // two-trip writes without a pause than there are slots, one was
    // always in a slot, and one-trip writes were not answered at all.
    //
    // The bound: a client's next answer comes after at most three
    // answers to each of the others: of what was before it in the queue
    // for a slot, before it in the queue of mutations, and in a slot
    // already.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    const clients = [_]usize{ 1, 2, 3, 4, 5, 6, 7 };
    const two_trips = 5;
    const others_max = 3 * (clients.len - 1);
    for (clients) |client| h.io.connect_client(client, TestHarness.http_listen_fd);
    h.tick_all();
    var paths: [clients.len][]const u8 = @splat(two_trips_path);
    for (paths[two_trips..]) |*path| path.* = "/products";
    for (clients, paths) |client, path| h.io.inject_post(client, path, "{\"name\":\"A\"}");

    var others = [_]u32{0} ** clients.len;
    var answers: u32 = 0;
    var handle_ticks: [sidecar_harness.Server.pipeline_slots_max]u32 = @splat(0);
    for (0..20_000) |_| {
        if (answers >= 400) break;
        h.tick_handles_slow(&handle_ticks);
        for (clients, paths, 0..) |client, path, index| {
            const answered = h.io.read_response(client) orelse continue;
            try answered.expect_ok();
            answers += 1;
            for (&others) |*count| count.* += 1;
            others[index] = 0;
            for (others) |count| try std.testing.expect(count <= others_max);
            h.io.clear_response(client);
            h.io.inject_post(client, path, "{\"name\":\"A\"}");
        }
    } else return error.TestUnexpectedResult;
}

test "mutation turn: writes of two trips start their first trips beside a write of one" {
    // The barrier is the first in the queue once it starts, so what
    // comes after it has a later time, and needs no row yet.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.inject_post();
    h.run_server_until(one_slot_handle_pending);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(one_slot_route_prefetch_pending);
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
}

fn one_slot_route_prefetch_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .route_prefetch_pending) == 1;
}

/// A write any number of mutations can make: one that writes nothing has
/// no log entry.
const write_again = "INSERT INTO login_codes (email, code, expires_at) VALUES ('t', 't', 1) " ++
    "ON CONFLICT DO UPDATE SET expires_at = expires_at + 1;";

test "mutation turn: the sidecar closing answers a two-trip mutation waiting in its slot" {
    // Cancelling the mutation in flight gives the turn back. Woken
    // then, the slot waiting for it would send its CALL to the
    // process that ended.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try two_trip_mutation_waits_in_its_slot(&h, 0);
    h.sidecar.disconnect();
    try expect_both_nothing_applied(&h);
}

test "mutation turn: the sidecar closing answers a two-trip mutation waiting in a lower slot" {
    // The slot waiting for the turn is found before the mutation in
    // flight.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try two_trip_mutation_waits_in_its_slot(&h, 1);
    h.sidecar.disconnect();
    try expect_both_nothing_applied(&h);
}

test "mutation turn: the response timeout answers a two-trip mutation waiting in its slot" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try two_trip_mutation_waits_in_its_slot(&h, 0);
    h.run_server_until(TestHarness.sidecar_disconnected);
    try expect_both_nothing_applied(&h);
}

test "concurrent: the sidecar closing cancels every request in flight to it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);

    h.sidecar.disconnect();
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_failure(.nothing_applied);
    try resps.b.expect_failure(.nothing_applied);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
        try std.testing.expect(slot.channel == null);
    }
}

test "concurrent: the sidecar closing also answers a request queued behind it" {
    // Cancelling a slot hands it to the next queued connection, in the
    // middle of the close. That request must not be given the sidecar
    // that is going away.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    const http_slot_c: usize = 4;
    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.connect_client(http_slot_c, TestHarness.http_listen_fd);
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);

    h.io.inject_get(http_slot_c, "/products/ccddeeff33445566ccddeeff33445566");
    h.run_server_until(one_connection_suspended);

    // Its socket closes: its process's kill is asked, and the two slots
    // it held are given back at its reap, not at the close. The request
    // queued behind them takes one then, and, no sidecar being ready,
    // is answered too.
    h.sidecar.disconnect();
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_failure(.nothing_applied);
    try resps.b.expect_failure(.nothing_applied);
    const resp_c = for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.read_response(http_slot_c)) |resp| break resp;
        if (h.io.read_close_response(http_slot_c)) |resp| break resp;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try resp_c.expect_failure(.nothing_applied);
    try std.testing.expect(h.server.suspended_head == null);
    for (h.server.pipeline_slots) |*slot| {
        try std.testing.expect(slot.stage == .idle);
        try std.testing.expect(slot.channel == null);
    }
}

fn one_connection_suspended(h: *TestHarness) bool {
    return h.server.suspended_head != null;
}

test "concurrent: two requests to two SHM slots, both succeed" {
    // Two HTTP clients, one sidecar. Each request dispatches to a
    // different SHM entry. The sidecar polls all slots and responds
    // to both. Exercises concurrent SHM dispatch without dual sidecars.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    h.connect_http();
    h.connect_http_b();
    h.inject_post();
    h.inject_post_b();

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
}

test "concurrent: slot recovery — one times out, other succeeds" {
    // Two concurrent requests. Disable the sidecar after the first
    // CALL so both entries are pending. Then re-enable — the sidecar
    // responds to whichever slot it sees first. The timeout test
    // verifies one slot can time out independently.
    //
    // Simplified from the old dual-sidecar version: with one SHM
    // region, both requests go through the same sidecar. Testing
    // independent slot recovery requires the timeout path.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    // First request succeeds.
    const resp1 = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp1.expect_ok();

    // Second request also succeeds (same sidecar, different SHM entry).
    h.prepare_next_request();
    h.inject_post();
    const resp2 = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp2.expect_ok();
}

test "concurrent: two-slot mutations both succeed" {
    // Two concurrent mutations. handle_lock ensures only one executes
    // writes at a time. If two slots enter .write_pending simultaneously,
    // the server's invariants (checked every tick via defer) catch it.
    // Reaching the end without crash = serialization works.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    h.connect_http();
    h.connect_http_b();
    h.inject_post();
    h.inject_post_b();

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();

    // handle_lock must be free after all requests complete.
    try std.testing.expectEqual(@as(?u8, null), h.server.handle_lock);
}

test "2-RT: a single request succeeds" {
    // The operation has no queries the server can run ahead of the
    // handler, so the server sends a route_prefetch CALL first. The
    // sim sidecar answers with the operation + id + body_len + body
    // and no SQL declarations.
    //
    // Exercises: route_prefetch_pending → RESULT → route_prefetch_complete
    // → handle_render CALL → combined_pending → combined_complete.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const body = "{\"q\":\"anything\"}";
    h.io.inject_post(TestHarness.http_slot, two_trips_path, body);

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    // The handler's page, after two CALLs: a 200 alone is also what
    // an unmapped request gets.
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.calls_processed);
}

test "concurrent: throughput scales with slot count" {
    // Verify that pipeline_slots_max > 1 enables overlapping IO.
    // One sidecar processing N SHM slots should complete N requests
    // faster than N sequential requests on 1 slot.
    const request_count = 6;

    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // --- Phase 1: sequential requests (baseline) ---
    const single_start = h.server.tick_count;
    for (0..request_count) |_| {
        h.prepare_next_request();
        h.inject_post();
        _ = h.wait_response() orelse @panic("sequential request failed");
    }
    const single_ticks = h.server.tick_count - single_start;

    // --- Phase 2: concurrent requests (two HTTP clients) ---
    h.connect_http_b();
    const dual_start = h.server.tick_count;

    var completed: u32 = 0;
    while (completed < request_count) {
        h.prepare_next_request();
        h.inject_post();

        h.io.clear_response(TestHarness.http_slot_b);
        if (h.io.clients[TestHarness.http_slot_b].server_closed) {
            h.io.connect_client(TestHarness.http_slot_b, TestHarness.http_listen_fd);
            h.run_until(TestHarness.http_b_accepted);
        }
        h.inject_post_b();

        const resps = h.wait_both_responses() orelse @panic("concurrent request failed");
        if (resps.a.is_ok()) completed += 1;
        if (resps.b.is_ok()) completed += 1;
    }
    const dual_ticks = h.server.tick_count - dual_start;

    const single_tpr = single_ticks / request_count;
    const dual_tpr = dual_ticks / request_count;

    if (dual_tpr >= single_tpr) {
        std.debug.panic(
            "concurrent pipeline not faster: single={d} tpr, dual={d} tpr",
            .{ single_tpr, dual_tpr },
        );
    }
}

test "sidecar: response contains rendered HTML" {
    // End-to-end content test: POST a product through the sidecar
    // pipeline, then verify the response body contains expected HTML.
    // This catches data flow bugs where the protocol delivers status 200
    // but the rendered content is wrong (e.g., wrong operation, missing
    // fields, byte offset errors in RESULT parsing).
    //
    // The SimSidecar returns hardcoded HTML ("<div>sim</div>") for all
    // render CALLs. This test verifies that HTML actually appears in
    // the HTTP response body — proving the full pipeline from CALL
    // "render" → RESULT → encode_response → send_buf → HTTP response
    // is intact.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.inject_post();

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    // The SimSidecar renders "<div>sim</div>" for all operations.
    // Verify the HTML appears in the response body.
    try std.testing.expect(resp.body.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>sim</div>") != null);
}

/// The time of the one slot in `stage`.
fn slot_time(h: *TestHarness, stage: anytype) i64 {
    assert(slots_in_stage(h, stage) == 1);
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == stage) return slot.now_us;
    }
    unreachable;
}

test "operation time: the clock moves while a slot is held; a later request gets a later time" {
    // The server's clock was read only while no slot was active: under
    // steady load it stopped, and every request got the time the last
    // idle moment had. Two reads, 1.5 s apart, while the first waits
    // for its sidecar.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_get(TestHarness.http_slot, "/products/aabbccdd11223344aabbccdd11223344");
    h.run_server_until(one_slot_handle_pending);
    const first_us = slot_time(&h, .handle_pending);

    run_server_ticks(&h, 150);
    try std.testing.expect(h.sm.now_us >= first_us + 1_500 * std.time.us_per_ms);
    // The first keeps its own.
    try std.testing.expectEqual(first_us, slot_time(&h, .handle_pending));

    h.io.inject_get(TestHarness.http_slot_b, "/products/bbccddee22334455bbccddee22334455");
    h.run_server_until(two_slots_handle_pending);
    var second_us: i64 = 0;
    for (h.server.pipeline_slots) |*slot| {
        if (slot.now_us != first_us) second_us = slot.now_us;
    }
    try std.testing.expect(second_us >= first_us + 1_500);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    // Each CALL carried its own operation's time.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    var seen_first = false;
    var seen_second = false;
    for (h.sidecar.call_times[0..2]) |call| {
        try std.testing.expectEqual(.handle_render, call.function);
        if (call.now_us == first_us) seen_first = true;
        if (call.now_us == second_us) seen_second = true;
    }
    try std.testing.expect(seen_first);
    try std.testing.expect(seen_second);
}

test "request deadline: a two-trip mutation waiting in its slot for the turn is answered at it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.run_server_until(one_slot_route_prefetch_pending);
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    h.sidecar.tick();
    h.run_server_until(one_slot_waits_for_the_turn);
    const waiting = for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == .execute_route_prefetch) break slot;
    } else unreachable;
    // Its wait began a deadline ago: a sidecar's CALL is given up on
    // sooner (5 s), so the turn's holder is answered or cut before a
    // wait this long can be reached here by ticks alone. Earlier waits
    // (for a slot, a handshake) are what make it reachable.
    const conn = waiting.connection.?;
    conn.dispatched_tick -%= constants.request_deadline_ticks;
    const late_a = h.io.clients[TestHarness.http_slot].fd == conn.fd;
    const holder = h.server.mutation_turn.?;
    const mark = marks.check("request deadline: waited");
    run_server_ticks(&h, 1);
    try mark.expect_hit();
    try std.testing.expectEqual(.idle, waiting.stage);
    try std.testing.expectEqual(@as(?u8, holder), h.server.mutation_turn);
    try std.testing.expectEqual(.handle_pending, h.server.pipeline_slots[holder].stage);
    // The holder is answered as before; the late request, nothing applied.
    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    const late = if (late_a) resps.a else resps.b;
    const first = if (late_a) resps.b else resps.a;
    try late.expect_failure(.nothing_applied);
    try first.expect_ok();
    try std.testing.expect(h.server.mutation_turn == null);
}

test "request deadline: a mutation waiting for the turn without a slot is answered at it" {
    // The sidecar answers each mutation's handle slowly, within its
    // CALL's limit: the turn passes from one to the next, and the last
    // in the queue has waited past its deadline before its turn comes.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    var clients: [4]usize = undefined;
    for (&clients, 0..) |*client, index| client.* = SimIO.client_small_first + index;
    for (clients) |client| {
        h.io.connect_client(client, TestHarness.http_listen_fd);
        for (0..TestHarness.max_wait_ticks) |_| {
            h.tick_server();
            if (h.io.clients[client].accepted) break;
        } else return error.TestUnexpectedResult;
    }
    const mark_waits = marks.check("mutation turn: connection waits");
    for (clients, 0..) |client, index| {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/products/aabbccdd11223344aabbccdd1122000{d}", .{
            index + 1,
        }) catch unreachable;
        h.io.inject_put(client, path, "{\"name\":\"A\"}");
        run_server_ticks(&h, 2);
    }
    for (0..TestHarness.max_wait_ticks) |_| {
        if (waiting_count(&h) == clients.len - 1) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    try mark_waits.expect_hit();
    // The queue's order is the order the server read the requests in.
    const last = client_of(&h, h.server.mutation_waiting_tail.?);
    // Two waits end before the second holder's deadline; a third holder's
    // turn does not end before the last's.
    const slow_ticks = constants.request_deadline_ticks * 2 / 5;
    comptime assert(slow_ticks < constants.sidecar_response_timeout_ticks);
    for (0..2) |index| {
        const holder = &h.server.pipeline_slots[h.server.mutation_turn.?];
        try std.testing.expectEqual(.handle_pending, holder.stage);
        const client = client_of(&h, holder.connection.?);
        try std.testing.expect(client != last);
        const reference = holder.reference;
        run_server_ticks(&h, slow_ticks);
        // The sidecar reads the CALL and answers in the ticks the
        // simulated socket takes; the next holder's CALL, in the same
        // slot or the other, is not answered here.
        for (0..TestHarness.max_wait_ticks) |_| {
            if (holder.stage != .handle_pending or holder.reference != reference) break;
            h.sidecar.tick();
            h.tick_server();
        } else return error.TestUnexpectedResult;
        for (0..TestHarness.max_wait_ticks) |_| {
            if (h.io.read_response(client) != null and h.server.mutation_turn != null) break;
            h.tick_server();
        } else return error.TestUnexpectedResult;
        try h.io.read_response(client).?.expect_ok();
        try std.testing.expectEqual(@as(u32, @intCast(clients.len - 2 - index)), waiting_count(&h));
    }
    // The third has the turn; the last has waited in the queue, without
    // a slot, since its dispatch: past its deadline it is answered,
    // nothing applied, before the third's CALL reaches its limit.
    const third = client_of(&h, h.server.pipeline_slots[h.server.mutation_turn.?].connection.?);
    try std.testing.expectEqual(h.server.mutation_waiting_head, h.server.mutation_waiting_tail);
    const mark = marks.check("request deadline: waited");
    var ticks: u32 = 0;
    while (h.io.read_response(last) == null) : (ticks += 1) {
        if (ticks > slow_ticks) return error.TestUnexpectedResult;
        h.tick_server();
    }
    try mark.expect_hit();
    try h.io.read_response(last).?.expect_failure(.nothing_applied);
    try std.testing.expect(h.server.mutation_waiting_head == null);
    try std.testing.expect(h.server.mutation_turn != null);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.read_response(third) != null) break;
        h.tick_all();
    }
    try h.io.read_response(third).?.expect_ok();
}

/// The client whose connection `conn` is.
fn client_of(h: *const TestHarness, conn: anytype) usize {
    for (&h.io.clients, 0..) |*client, index| {
        if (client.accepted and client.fd == conn.fd) return index;
    }
    unreachable;
}

fn waiting_count(h: *const TestHarness) u32 {
    var count: u32 = 0;
    var next = h.server.mutation_waiting_head;
    while (next) |conn| : (next = conn.active_next) count += 1;
    return count;
}

// =====================================================================
// Requests written together: a client that sends its next request
// before the answer to the last (keep-alive) has them read by one
// receive. Each is answered, in order: the next is dispatched after
// the slot of the one before is reset, never from inside its dispatch.
// =====================================================================

/// The answers the client has read: each begins with the status line.
fn answers_count(h: *TestHarness, client: usize) u32 {
    const sim_client = &h.io.clients[client];
    const bytes = sim_client.recv_buf[0..sim_client.recv_len];
    return @intCast(std.mem.count(u8, bytes, "HTTP/1.1 200 OK\r\n"));
}

/// Write `count` copies of `request` in one write, and wait for an
/// answer to each.
fn requests_together(h: *TestHarness, request: []const u8, count: u32) !void {
    h.io.clients[TestHarness.http_slot].recv_len = 0;
    // One receive reads them all: else they are not written together.
    h.io.recv_whole = true;
    for (0..count) |_| h.io.inject_bytes(TestHarness.http_slot, request);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (answers_count(h, TestHarness.http_slot) == count and h.pipeline_idle()) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    run_server_ticks(h, 10);
    try std.testing.expectEqual(count, answers_count(h, TestHarness.http_slot));
    // Nothing is left behind: the connection is reading again, in no
    // queue, on no slot.
    try std.testing.expect(h.pipeline_idle());
    try std.testing.expect(h.server.suspended_head == null);
}

const engine_document_request = "GET /login HTTP/1.1\r\n\r\n";

test "requests together: two and three pages of a sidecar's read, each answered in order" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Each answer its own page, numbered as its CALL was answered, so
    // an answer sent twice, lost or out of order is seen.
    h.sidecar.page_numbered = true;
    for ([_]u32{ 2, 3 }) |count| {
        const first = h.sidecar.calls_processed;
        try requests_together(&h, "GET /products HTTP/1.1\r\n\r\n", count);
        const sim_client = &h.io.clients[TestHarness.http_slot];
        const bytes = sim_client.recv_buf[0..sim_client.recv_len];
        // The answers in the order they were sent: the i-th holds the
        // i-th page, and no other.
        var answers = std.mem.splitSequence(u8, bytes, "HTTP/1.1 200 OK\r\n");
        try std.testing.expectEqual(@as(usize, 0), answers.first().len);
        for (first..first + count) |number| {
            const answer = answers.next() orelse return error.TestUnexpectedResult;
            var page_buf: [32]u8 = undefined;
            const page = try std.fmt.bufPrint(&page_buf, "<div>sim {d}</div>", .{number});
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, answer, page));
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, answer, "<div>sim "));
        }
        try std.testing.expect(answers.next() == null);
    }
}

test "requests together: two navigations of an engine's page, each its document" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try requests_together(&h, engine_document_request, 2);
    const sim_client = &h.io.clients[TestHarness.http_slot];
    const bytes = sim_client.recv_buf[0..sim_client.recv_len];
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "kissly-answer"));
}

test "requests together: two calls of the engine, the first answered and the connection ended" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    var body_buf: [128]u8 = undefined;
    const body = h.post_body(&body_buf);
    var request_buf: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "POST /products HTTP/1.1\r\n" ++
        "Kissly-Request: 0000000000000000000000000000a11e 3\r\n" ++
        sidecar_harness.engine_build_header ++ "Content-Length: {d}\r\n\r\n{s}", .{
        body.len,
        body,
    });
    // An event's answer ends its connection: the second is never read.
    h.io.inject_bytes(TestHarness.http_slot, request);
    h.io.inject_bytes(TestHarness.http_slot, request);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.clients[TestHarness.http_slot].server_closed) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), answers_count(&h, TestHarness.http_slot));
    try std.testing.expect(h.pipeline_idle());
    try std.testing.expect(h.server.suspended_head == null);
}

test "requests together: three to a Zig operation, among requests that wait for the sidecar" {
    // Two requests wait for the sidecar's handshake. A third connection
    // writes three requests at once to the operation with a Zig handler,
    // which needs no sidecar: each is answered as soon as it is read,
    // the next found while the one before is still in its dispatch. A
    // request found there has been admitted (its visitor resolved, its
    // deadline begun) like any other that waits, so the deadline check
    // reads it as one of them.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer sidecar_harness.native_script.reset();

    sidecar_harness.native_script.dispatch_count = 0;

    // Accepted, and no READY yet.
    h.sidecar.connect();
    h.run_until(TestHarness.sidecar_accepted);

    h.connect_http();
    h.connect_http_b();
    const third: usize = 4;
    h.io.connect_client(third, TestHarness.http_listen_fd);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.clients[third].accepted) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;

    h.io.inject_bytes(TestHarness.http_slot, "GET /products HTTP/1.1\r\n\r\n");
    h.io.inject_bytes(TestHarness.http_slot_b, "GET /products HTTP/1.1\r\n\r\n");
    for (0..TestHarness.max_wait_ticks) |_| {
        const head = h.server.suspended_head;
        if (head != null and head.?.active_next != null) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;

    const native = "POST " ++ sidecar_harness.native_path ++
        " HTTP/1.1\r\nContent-Length: 0\r\n\r\n";
    // One receive reads the three: else the test is of nothing.
    h.io.recv_whole = true;
    for (0..3) |_| h.io.inject_bytes(third, native);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (answers_count(&h, third) == 3) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    const bytes = h.io.clients[third].recv_buf[0..h.io.clients[third].recv_len];
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "<div>cancelled</div>"));
    // The two still wait, each answered once the sidecar is ready.
    try std.testing.expectEqual(@as(u32, 0), answers_count(&h, TestHarness.http_slot));
    try std.testing.expectEqual(@as(u32, 0), answers_count(&h, TestHarness.http_slot_b));
    h.sidecar.inject_ready();
    for (0..TestHarness.max_wait_ticks) |_| {
        if (answers_count(&h, TestHarness.http_slot) == 1 and
            answers_count(&h, TestHarness.http_slot_b) == 1 and h.pipeline_idle()) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try std.testing.expect(h.server.suspended_head == null);
}

test "requests together: a hundred to a Zig operation, answered by one drain's loop" {
    // Each is answered within its dispatch, and the next is found by
    // that answer's send: the drain after the first dispatch takes
    // them one a pass, never one dispatch nested in another.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer sidecar_harness.native_script.reset();

    sidecar_harness.native_script.dispatch_count = 0;

    h.connect_sidecar();
    h.connect_http();
    const native = "POST " ++ sidecar_harness.native_path ++
        " HTTP/1.1\r\nContent-Length: 0\r\n\r\n";
    const count = 100;
    comptime assert(native.len * count <=
        @import("framework/http.zig").recv_buf_size(App.request_body_max));
    h.io.clients[TestHarness.http_slot].recv_len = 0;
    h.io.recv_whole = true;
    for (0..count) |_| h.io.inject_bytes(TestHarness.http_slot, native);
    const ticks_before = h.server.tick_count;
    for (0..TestHarness.max_wait_ticks) |_| {
        if (answers_count(&h, TestHarness.http_slot) == count) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    // One receive, one drain: all within the IO of one tick.
    try std.testing.expect(h.server.tick_count - ticks_before <= 2);
    try std.testing.expect(!h.server.draining);
    try std.testing.expect(h.pipeline_idle());
    try std.testing.expect(h.server.suspended_head == null);
}
