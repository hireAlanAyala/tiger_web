//! Sidecar sim tests: the handlers' randomness. Every CALL of one
//! operation carries the same seed; every operation (a request, one a
//! worker's run submitted, a cron's run) has its own; and the seed is
//! the HMAC of the operation's reference under the server's key
//! (`framework/handler_random.zig`, `docs/internal/decision-handler-random.md`).

const std = @import("std");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const handler_random = @import("framework/handler_random.zig");
const http_response = @import("framework/http_response.zig");
const sim_io = @import("sim_io.zig");
const native_script = sidecar_harness.native_script;
const native_path = sidecar_harness.native_path;
const two_trips_path = sidecar_harness.two_trips_path;
const TestHarness = sidecar_harness.TestHarness;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const one_slot_waits_for_the_turn = sidecar_harness.one_slot_waits_for_the_turn;

const Seed = handler_random.Seed;

/// The seed the server derives for `reference` (with the simulation's
/// key, `sim_io.test_key`).
fn seed_of(reference: u128) Seed {
    return handler_random.seed_derive(sim_io.test_key, reference);
}

/// The seed the CALL at `index` (in the order the sidecar ran them,
/// crons apart) carried.
fn call_seed(h: *const TestHarness, index: u32) Seed {
    assert(index < h.sidecar.call_times_count);
    return h.sidecar.call_times[index].seed;
}

fn seeds_equal(a: Seed, b: Seed) bool {
    return std.mem.eql(u8, &a, &b);
}

/// The one slot in `stage`.
fn slot_in(h: *TestHarness, stage: anytype) *const sidecar_harness.Server.PipelineSlot {
    assert(slots_in_stage(h, stage) == 1);
    for (h.server.pipeline_slots) |*slot| {
        if (slot.stage == stage) return slot;
    }
    unreachable;
}

test "random: the CALLs of one operation carry one seed; two operations, two" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // Two round trips: route_prefetch, then handle_render.
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    const two = h.wait_response() orelse return error.TestUnexpectedResult;
    try two.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    try std.testing.expect(h.sidecar.call_times[0].function == .route_prefetch);
    try std.testing.expect(h.sidecar.call_times[1].function == .handle_render);
    try std.testing.expect(seeds_equal(call_seed(&h, 0), call_seed(&h, 1)));
    h.prepare_next_request();

    // One round trip: handle_render alone. Another operation, another seed.
    h.inject_post();
    const one = h.wait_response() orelse return error.TestUnexpectedResult;
    try one.expect_ok();
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.call_times_count);
    try std.testing.expect(!seeds_equal(call_seed(&h, 1), call_seed(&h, 2)));
    h.prepare_next_request();

    // One trip that turns into two: the CALL that carried the request is
    // answered with another operation's route, and the second
    // handle_render carries the seed the first did. GET /collections
    // is one trip (list_collections), rerouted to list_products.
    h.sidecar.route_decline = .reroute;
    h.io.inject_get(TestHarness.http_slot, "/collections");
    const rerouted = h.wait_response() orelse return error.TestUnexpectedResult;
    try rerouted.expect_ok();
    try std.testing.expectEqual(@as(u32, 5), h.sidecar.call_times_count);
    try std.testing.expect(h.sidecar.call_times[3].function == .handle_render);
    try std.testing.expect(h.sidecar.call_times[4].function == .handle_render);
    try std.testing.expect(seeds_equal(call_seed(&h, 3), call_seed(&h, 4)));
    try std.testing.expect(!seeds_equal(call_seed(&h, 2), call_seed(&h, 3)));
}

test "random: the seed is the HMAC of the reference the failure page shows, under the key" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = true;
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.failed);
    const reference = response.reference() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.call_times_count);
    const seed = call_seed(&h, 0);
    try std.testing.expect(seeds_equal(seed_of(reference), seed));
    // Not the reference's alone: another key gives another seed.
    const other_key = handler_random.seed_derive("tiger-web-dev-default-key-0!!!!!", reference);
    try std.testing.expect(!seeds_equal(other_key, seed));
}

test "random: a native handle and render draw from the operation's seed, the same values" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    // A page one byte over what a Datastar event holds: the writes are
    // saved, the page is not shown, and the failure page names the
    // operation's reference.
    native_script.render_len = http_response.page_max(.connection, true) + 1;
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure_datastar(.saved_not_shown);
    const reference = response.reference() orelse return error.TestUnexpectedResult;

    const seed = native_script.random_seed_seen orelse return error.TestUnexpectedResult;
    try std.testing.expect(seeds_equal(seed_of(reference), seed));
    const expected = (handler_random.HandlerRandom{ .seed = seed }).id("native");
    try std.testing.expectEqual(expected, native_script.random_id_handle);
    try std.testing.expectEqual(expected, native_script.random_id_render);
}

test "random: an operation a run submitted and a cron's run each carry a seed of their own" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    // The crons ran once at READY, each with a seed.
    const cron_count = h.sidecar.cron_calls_processed;
    try std.testing.expect(cron_count >= 2);
    const cron_first = h.sidecar.cron_seen[0].seed;
    const cron_second = h.sidecar.cron_seen[1].seed;
    try std.testing.expect(!std.mem.allEqual(u8, &cron_first, 0));
    try std.testing.expect(!seeds_equal(cron_first, cron_second));

    h.connect_http();
    _ = try h.dispatch_worker();
    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{}",
    } });
    h.run_until(TestHarness.worker_lifecycle_settled);
    // The request's CALL, then the submitted operation's two, which
    // share one seed: one operation's.
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.call_times_count);
    try std.testing.expect(h.sidecar.call_times[1].function == .submitted_prefetch);
    try std.testing.expect(h.sidecar.call_times[2].function == .handle_render);
    const request = call_seed(&h, 0);
    const submitted = call_seed(&h, 1);
    try std.testing.expect(seeds_equal(submitted, call_seed(&h, 2)));
    try std.testing.expect(!std.mem.allEqual(u8, &submitted, 0));
    try std.testing.expect(!seeds_equal(request, submitted));
    try std.testing.expect(!seeds_equal(submitted, cron_first));
    try std.testing.expect(!seeds_equal(submitted, cron_second));
}

test "random: a request that waits for the mutation turn before its slot takes a new seed" {
    // One trip: the second mutation finds the turn taken when it is
    // dispatched. It sent no CALL and ran no phase; its slot, reference
    // and seed are given back, and it takes new ones when it is
    // dispatched again. Its one CALL carries the seed of the reference
    // it holds then: the seed changes with the reference, and no handler
    // saw the first.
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
    const first = slot_in(&h, .handle_pending);
    const first_reference = first.reference;
    try std.testing.expect(seeds_equal(seed_of(first_reference), first.random.seed));

    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );
    h.run_server_until(one_connection_waits);
    // The waiting request holds no slot.
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.call_times_count);

    // The first is answered; the second is dispatched again.
    h.sidecar.tick();
    h.run_server_until(second_dispatched);
    const second = slot_in(&h, .handle_pending);
    try std.testing.expect(second.reference != first_reference);
    const second_seed = second.random.seed;
    try std.testing.expect(seeds_equal(seed_of(second.reference), second_seed));

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    try std.testing.expect(seeds_equal(seed_of(first_reference), call_seed(&h, 0)));
    try std.testing.expect(seeds_equal(second_seed, call_seed(&h, 1)));
}

test "random: a two-trip mutation that waits for the turn in its slot keeps its seed" {
    // Two trips: the second mutation's route and prefetch have run
    // (its first CALL) when it finds the turn taken. It waits holding
    // its slot, its reference and its seed, and its second CALL carries
    // the seed its first did.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    h.io.inject_post(TestHarness.http_slot, two_trips_path, "{\"name\":\"A\"}");
    h.io.inject_post(TestHarness.http_slot_b, two_trips_path, "{\"name\":\"B\"}");
    h.run_server_until(two_slots_route_prefetch_pending);
    h.sidecar.tick();
    h.run_server_until(one_slot_waits_for_the_turn);
    const waiting = slot_in(&h, .execute_route_prefetch);
    const waiting_seed = waiting.random.seed;
    try std.testing.expect(seeds_equal(seed_of(waiting.reference), waiting_seed));

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    // Four CALLs, two of each seed: the waiting request's route_prefetch
    // and handle_render among them.
    try std.testing.expectEqual(@as(u32, 4), h.sidecar.call_times_count);
    var waiting_calls: u32 = 0;
    for (h.sidecar.call_times[0..4]) |call| {
        if (seeds_equal(call.seed, waiting_seed)) waiting_calls += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), waiting_calls);
    try std.testing.expect(!seeds_equal(call_seed(&h, 0), call_seed(&h, 1)));
}

fn one_connection_waits(h: *TestHarness) bool {
    return h.server.mutation_waiting_head != null;
}

fn second_dispatched(h: *TestHarness) bool {
    return h.server.mutation_waiting_head == null and one_slot_handle_pending(h);
}

fn two_slots_route_prefetch_pending(h: *TestHarness) bool {
    return slots_in_stage(h, .route_prefetch_pending) == 2;
}

comptime {
    assert(App.Operation.update_product.is_mutation());
}
