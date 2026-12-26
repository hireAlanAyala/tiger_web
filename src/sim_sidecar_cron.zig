//! Sidecar simulation tests: crons. When a run starts and what it is
//! given, what it commits, how it waits for the mutation turn and a
//! slot, and what a run that fails or is refused does to the next.
//!
//! The project has two crons: the example's `purge_login_codes`, every
//! minute, and `list_items`, every two minutes (`sim_sidecar_project.zig`).
//! The schedule's own rules, each alone, are tested in `cron.zig`; here
//! they are held to through the server.

const std = @import("std");
const failure_record = @import("framework/failure_record.zig");
const assert = std.debug.assert;
const sidecar_harness = @import("sim_sidecar_harness.zig");
const App = @import("app.zig");
const project = @import("project");
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const TestHarness = sidecar_harness.TestHarness;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const run_server_ticks = sidecar_harness.run_server_ticks;
const fill_pending_index = sidecar_harness.fill_pending_index;
const CallFor = sidecar_harness.SimSidecar.CallFor;

const purge: App.Operation = .purge_login_codes;
const second: App.Operation = project.cron_second;

comptime {
    // The two, in the table's order: the second's value is the lower.
    assert(App.crons.len == 2);
    assert(App.crons[0] == second);
    assert(App.crons[1] == purge);
    assert(App.cron_intervals_ticks[0] == 2 * App.cron_intervals_ticks[1]);
}

const purge_index = 1;
const second_index = 0;
const purge_interval_ticks = App.cron_intervals_ticks[purge_index];
const second_interval_ticks = App.cron_intervals_ticks[second_index];

/// Ticks enough for any wait of a cron here, its interval doubled
/// once, and a response timeout besides.
const cron_wait_ticks_max =
    2 * second_interval_ticks + 2 * constants.sidecar_response_timeout_ticks;

fn entry(h: *TestHarness, index: u8) *const @import("framework/cron.zig").Schedule.Entry {
    return &h.server.cron_schedule.entries[index];
}

/// Tick everything until the sidecar is given a run of `operation`:
/// the server's tick then, the run's start.
fn cron_run_next(h: *TestHarness, operation: App.Operation) !u32 {
    for (0..cron_wait_ticks_max) |_| {
        const before = h.sidecar.cron_calls_processed;
        h.tick_all();
        if (h.sidecar.cron_calls_processed == before) continue;
        if (h.sidecar.cron_last.?.operation == operation) return h.server.tick_count;
    }
    return error.TestUnexpectedResult;
}

/// Tick everything until the run of the cron at `index` has ended: the
/// tick it ended in.
fn cron_run_ended(h: *TestHarness, index: u8) !u32 {
    for (0..cron_wait_ticks_max) |_| {
        if (entry(h, index).state == .waiting) return h.server.tick_count;
        h.tick_all();
    }
    return error.TestUnexpectedResult;
}

/// Tick everything until the example's cron is due in `ticks` or fewer.
fn purge_due_within(h: *TestHarness, ticks: u32) void {
    for (0..cron_wait_ticks_max) |_| {
        const purge_entry = entry(h, purge_index);
        if (purge_entry.state == .waiting and purge_entry.wait_ticks <= ticks) return;
        h.tick_all();
    }
    @panic("purge_due_within: the cron did not come due");
}

fn purge_due(h: *TestHarness) bool {
    return entry(h, purge_index).state == .due;
}

test "cron: none runs before a sidecar is ready, and each runs once when one is" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // Two intervals of the longer pass with no sidecar: every cron is
    // due, none has run, and the missed intervals are not counted.
    run_server_ticks(&h, 2 * second_interval_ticks + 1);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.cron_calls_processed);
    try std.testing.expectEqual(@as(?u8, null), h.server.cron_schedule.running);
    try std.testing.expect(entry(&h, purge_index).state == .due);
    try std.testing.expect(entry(&h, second_index).state == .due);

    h.connect_sidecar_unsettled();
    h.run_until(TestHarness.crons_settled);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.cron_calls_processed);
    // Due for as long as each other: the table's order.
    try std.testing.expectEqual(second, h.sidecar.cron_seen[0].operation);
    try std.testing.expectEqual(purge, h.sidecar.cron_seen[1].operation);

    // Once each: the next run of either is an interval away.
    for (0..purge_interval_ticks - 10) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.cron_calls_processed);
}

test "cron: the next run starts an interval after the last one ended" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    // A run is held for a while before the sidecar answers it.
    purge_due_within(&h, 5);
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.server.cron_schedule.running != null) break;
        h.tick_server();
    }
    try std.testing.expectEqual(@as(?u8, purge_index), h.server.cron_schedule.running);
    const started = h.server.tick_count;
    run_server_ticks(&h, 100);
    const ended = try cron_run_ended(&h, purge_index);
    try std.testing.expect(ended >= started + 100);

    const next = try cron_run_next(&h, purge);
    try std.testing.expectEqual(ended + purge_interval_ticks, next);
    try std.testing.expect(next > started + purge_interval_ticks);
}

test "cron: intervals missed while no sidecar is ready are not made up" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.cron_calls_processed);
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    run_server_ticks(&h, 3 * second_interval_ticks);

    h.sidecar_restart_as_new_process(&h.sidecar);
    h.connect_sidecar_unsettled();
    h.run_until(TestHarness.crons_settled);
    // One run each, for six and three intervals missed.
    try std.testing.expectEqual(@as(u32, 4), h.sidecar.cron_calls_processed);
    const ended = h.server.tick_count;
    const next = try cron_run_next(&h, purge);
    try std.testing.expectEqual(@as(u32, 5), h.sidecar.cron_calls_processed);
    try std.testing.expect(next - ended >= purge_interval_ticks - 1);
}

test "cron: a run is given the time, no request, and the rows its prefetch read with it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    // The example's prefetch reads the codes that expired before the
    // run's time: one long ago, and one far off.
    try std.testing.expect(h.storage.execute(
        "INSERT INTO login_codes (email, code, expires_at) VALUES " ++
            "('expired@sim', '1', 1), ('kept@sim', '2', 9000000000000000);",
        .{},
    ));
    h.connect_sidecar_unsettled();
    h.run_until(TestHarness.crons_settled);

    const seen = &h.sidecar.cron_seen[1];
    try std.testing.expectEqual(purge, seen.operation);
    try std.testing.expect(!seen.routed);
    try std.testing.expectEqual(@as(u16, 0), seen.body_len);
    try std.testing.expectEqual(@as(u128, 0), seen.id);
    try std.testing.expect(seen.now_us > 1);
    try std.testing.expectEqual(@as(u8, 1), seen.row_set_count);
    try std.testing.expect(std.mem.indexOf(u8, seen.rows(), "expired@sim") != null);
    try std.testing.expect(std.mem.indexOf(u8, seen.rows(), "kept@sim") == null);
    // The second cron's prefetch is one query, which found no row.
    try std.testing.expectEqual(@as(u8, 1), h.sidecar.cron_seen[0].row_set_count);
}

test "cron: a run's writes are committed with a log entry stamped with its time" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('cron@sim', 'c', 1);";
    h.sidecar.cron_operation = purge;
    h.sidecar.cron_write_sql = row;
    const op_before = h.wal.?.op;
    h.connect_sidecar_unsettled();
    h.run_until(TestHarness.crons_settled);

    // One entry: the second cron wrote nothing, and has none.
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    const header = try h.wal_entry_last();
    try std.testing.expectEqual(@intFromEnum(purge), header.operation);
    try std.testing.expect(header.entry_flags == .normal);
    try std.testing.expectEqual(@as(u8, 1), header.write_count);
    try std.testing.expectEqual(
        @divFloor(h.sidecar.cron_seen[1].now_us, std.time.us_per_s),
        header.timestamp,
    );
    // Applied: the row cannot be inserted again.
    try std.testing.expect(!h.storage.execute(row, .{}));

    // A run that writes nothing makes no entry.
    h.sidecar.cron_write_sql = null;
    _ = try cron_run_next(&h, purge);
    _ = try cron_run_ended(&h, purge_index);
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
}

test "cron: a run's worker is dispatched with it, and what its run names runs" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.sidecar.cron_operation = purge;
    h.sidecar.cron_dispatch_name = sidecar_harness.worker_name;
    h.connect_sidecar_unsettled();
    h.run_until(TestHarness.crons_settled);
    h.sidecar.cron_dispatch_name = null;

    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const header = try h.wal_entry_last();
    try std.testing.expectEqual(@intFromEnum(purge), header.operation);
    try std.testing.expectEqual(@as(u8, 1), header.dispatch_count);

    // Its run waits for a worker process.
    h.connect_workers();
    h.run_until(TestHarness.worker_in_flight);
    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{\"charge_id\":\"ch_cron\"}",
    } });
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    const submitted = h.sidecar.submitted_handle_last.?.operation;
    try std.testing.expectEqual(sidecar_harness.worker_named, submitted);
}

test "cron: a run waits for the mutation turn, and takes no slot while it waits" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    purge_due_within(&h, 50);
    // A mutation holds the turn, unanswered, while the cron comes due.
    h.inject_post();
    h.run_server_until(one_slot_handle_pending);
    h.run_server_until(purge_due);
    run_server_ticks(&h, 10);
    try std.testing.expect(purge_due(&h));
    try std.testing.expectEqual(@as(?u8, null), h.server.cron_schedule.running);
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .idle));

    const calls_before = h.sidecar.calls_order_count;
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    _ = try cron_run_next(&h, purge);
    // The request's CALL, then the cron's.
    try std.testing.expect(h.sidecar.calls_order[calls_before] == .request);
    try std.testing.expect(h.sidecar.calls_order[calls_before + 1] == .cron);
}

test "cron: a run waits for a free slot, and takes none while it waits" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    purge_due_within(&h, 50);
    // Two reads on one trip hold both slots, unanswered: neither takes
    // the turn.
    h.io.inject_get(TestHarness.http_slot, "/collections");
    h.io.inject_get(TestHarness.http_slot_b, "/collections");
    h.run_server_until(sidecar_harness.two_slots_handle_pending);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    h.run_server_until(purge_due);
    run_server_ticks(&h, 10);
    try std.testing.expect(purge_due(&h));
    try std.testing.expectEqual(@as(?u8, null), h.server.cron_schedule.running);

    const both = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try both.a.expect_ok();
    try both.b.expect_ok();
    _ = try cron_run_next(&h, purge);
}

test "cron: the turn given back: a submitted operation, then a cron, then requests" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();
    purge_due_within(&h, 200);
    _ = try h.dispatch_worker();
    h.prepare_next_request();

    // A mutation holds the turn, unanswered. Meanwhile the worker's
    // run ends naming an operation, whose first trip goes out beside
    // it, another mutation of one trip arrives, and the cron comes due:
    // these two wait, for a slot and for the mutations in flight.
    h.inject_post();
    h.run_server_until(one_slot_handle_pending);
    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = sidecar_harness.worker_dispatch_id,
        .data = "{\"charge_id\":\"ch_order\"}",
    } });
    h.inject_post_b();
    h.run_server_until(purge_due);
    run_server_ticks(&h, 10);
    try std.testing.expect(h.submitted_in_slot());
    try std.testing.expectEqual(@as(u32, 0), slots_in_stage(&h, .idle));
    try std.testing.expect(purge_due(&h));

    const calls_before = h.sidecar.calls_order_count;
    const both = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try both.a.expect_ok();
    try both.b.expect_ok();
    try std.testing.expect(h.worker_lifecycle_settles());
    // The first request's CALL; both of the submitted operation's; the
    // cron's; the second request's (`decision-mutation-turn.md`, "Who
    // goes next").
    const order = h.sidecar.calls_order[calls_before..h.sidecar.calls_order_count];
    try std.testing.expectEqualSlices(
        CallFor,
        &.{ .request, .submitted, .submitted, .cron, .request },
        order,
    );
}

test "cron: one that writes is not kept waiting by writes of two trips that keep coming" {
    // It starts when no mutation is in flight, and here one always is
    // (`tick_handles_slow`): once it is due, the next ones wait for it.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    purge_due_within(&h, 50);
    const clients = [_]usize{ 1, 2, 3, 4, 5, 6, 7 };
    for (clients) |client| h.io.connect_client(client, TestHarness.http_listen_fd);
    h.tick_all();
    const body = "{\"name\":\"A\"}";
    for (clients) |client| h.io.inject_post(client, sidecar_harness.two_trips_path, body);
    const crons_before = h.sidecar.cron_calls_processed;
    var answers: u32 = 0;
    var answers_due: u32 = 0;
    var handle_ticks: [sidecar_harness.Server.pipeline_slots_max]u32 = @splat(0);
    for (0..2_000) |_| {
        h.tick_handles_slow(&handle_ticks);
        if (h.sidecar.cron_calls_processed > crons_before) break;
        const due = purge_due(&h);
        for (clients) |client| {
            const answer = h.io.read_response(client) orelse continue;
            try answer.expect_ok();
            answers += 1;
            if (due) answers_due += 1;
            h.io.clear_response(client);
            h.io.inject_post(client, sidecar_harness.two_trips_path, body);
        }
    } else return error.TestUnexpectedResult;
    // It was kept busy, and no more than what was in flight came first.
    try std.testing.expect(answers > 4);
    try std.testing.expect(answers_due <= 2);
}

test "cron: a run does not disturb a request on another slot" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    purge_due_within(&h, 50);
    // A read on one trip, unanswered.
    h.io.inject_get(TestHarness.http_slot, "/collections");
    h.run_server_until(one_slot_handle_pending);
    // The cron starts beside the read, and fails.
    h.sidecar.cron_operation = purge;
    h.sidecar.cron_answer = .fails;
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.server.cron_schedule.running != null) break;
        h.tick_server();
    }
    try std.testing.expectEqual(@as(u32, 2), slots_in_stage(&h, .handle_pending));

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    _ = try cron_run_ended(&h, purge_index);
    try std.testing.expectEqual(@as(u32, 1), entry(&h, purge_index).failures);
}

test "cron: a query for one row that finds two fails the run before any CALL, and backs off" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try h.failures_record(8, false);
    try std.testing.expect(h.storage.execute(
        "INSERT INTO collections (id, name) VALUES ('a', 'A'), ('b', 'B');",
        .{},
    ));
    h.connect_sidecar_unsettled();
    const mark = marks.check("prefetch query failed");
    for (0..TestHarness.max_wait_ticks) |_| {
        if (entry(&h, second_index).failures > 0) break;
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try mark.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), entry(&h, second_index).failures);
    try std.testing.expectEqual(second_interval_ticks, entry(&h, second_index).wait_ticks);
    h.run_until(TestHarness.crons_settled);
    // The sidecar was given the other cron's run only.
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.cron_calls_processed);
    try std.testing.expectEqual(purge, h.sidecar.cron_last.?.operation);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);

    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const record = h.failure_newest().?;
    const cron_kind: u8 = @intFromEnum(failure_record.SlotKind.cron);
    try std.testing.expectEqual(cron_kind, record.slot_kind);
    try std.testing.expectEqual(@intFromEnum(second), record.operation);
    const cause: failure_record.Cause = .query_several_rows;
    try std.testing.expectEqual(@intFromEnum(cause), record.cause);
    try std.testing.expectEqualStrings(
        "[prefetch] .list_items: \"newest\", a query for one row, found a second " ++
            "(read a list with queryAll): " ++ project.cron_second_sql,
        record.text(),
    );

    // The rows are the data's: with one of them gone, the next run is made.
    try std.testing.expect(h.storage.execute("DELETE FROM collections WHERE id = 'b';", .{}));
    _ = try cron_run_next(&h, second);
    _ = try cron_run_ended(&h, second_index);
    try std.testing.expectEqual(@as(u32, 0), entry(&h, second_index).failures);
}

const Failure = enum { handler, violation, timeout, closed, write };

/// Two runs of the example's cron fail as `failure` makes them, then
/// one is answered: it waits its interval after the first failure,
/// twice that after the second, and its interval again after the
/// success, which resets the count.
fn backoff_check(h: *TestHarness, failure: Failure) !void {
    try h.failures_record(8, false);
    h.connect_sidecar();
    h.sidecar.cron_operation = purge;
    const purge_entry = entry(h, purge_index);
    for ([_]u32{ 1, 2 }) |failures| {
        switch (failure) {
            .handler => h.sidecar.cron_answer = .fails,
            .violation => h.sidecar.cron_answer = .violation,
            .timeout, .closed => h.sidecar.cron_answer = .silent,
            .write => {
                const taken =
                    "INSERT INTO login_codes (email, code, expires_at) VALUES ('taken', 'x', 1);";
                h.sidecar.cron_write_sql = taken;
                if (failures == 1) try std.testing.expect(h.storage.execute(taken, .{}));
            },
        }
        const mark = marks.check("cron .{s}: failed");
        // Taken just before the run: the metrics are emitted, and the
        // counters cleared, every `metrics_interval_ticks`, and the
        // backoff waits longer than that.
        purge_due_within(h, 1);
        const failures_before = sidecar_harness.failures_counted(h);
        _ = try cron_run_next(h, purge);
        if (failure == .closed) {
            h.sidecar.disconnect();
            h.run_server_until(TestHarness.sidecar_disconnected);
        }
        _ = try cron_run_ended(h, purge_index);
        try mark.expect_hit();
        // Counted once, by how it ended: a sidecar that went away, or
        // did not answer and was cut off, left nothing applied.
        const outcome: sidecar_harness.CancelOutcome = switch (failure) {
            .handler, .write => .failed,
            .violation => .violation,
            .timeout, .closed => .nothing_applied,
        };
        try sidecar_harness.expect_failures_counted(h, failures_before, .cron_runs, outcome, 1);
        try std.testing.expectEqual(failures, purge_entry.failures);
        // Each failed run is recorded, as a cron's, with its cause.
        try std.testing.expectEqual(failures, h.failures_count());
        const record = h.failure_newest().?;
        const cron_kind: u8 = @intFromEnum(failure_record.SlotKind.cron);
        try std.testing.expectEqual(cron_kind, record.slot_kind);
        try std.testing.expectEqual(@intFromEnum(purge), record.operation);
        const cause: failure_record.Cause = switch (failure) {
            .handler => .sidecar_failed,
            .violation => .answer_violation,
            .timeout => .time_limit,
            .closed => .sidecar_closed,
            .write => .write_failed,
        };
        try std.testing.expectEqual(@intFromEnum(cause), record.cause);
        const wait_expected = purge_interval_ticks << @intCast(failures - 1);
        try std.testing.expectEqual(wait_expected, purge_entry.wait_ticks);
        switch (failure) {
            .handler, .write => {},
            .violation, .timeout => h.sidecar_replace_closed(),
            .closed => {
                h.sidecar_restart_as_new_process(&h.sidecar);
                h.connect_sidecar();
            },
        }
    }
    h.sidecar.cron_answer = .ok;
    h.sidecar.cron_write_sql = null;
    purge_due_within(h, 1);
    const failures_before = sidecar_harness.failures_counted(h);
    _ = try cron_run_next(h, purge);
    _ = try cron_run_ended(h, purge_index);
    try sidecar_harness.expect_no_failures_counted(h, failures_before);
    try std.testing.expectEqual(@as(u32, 0), purge_entry.failures);
    try std.testing.expectEqual(purge_interval_ticks, purge_entry.wait_ticks);
}

test "cron: a handler that fails backs off, and a success resets it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try backoff_check(&h, .handler);
}

test "cron: an answer that breaks the protocol backs off, and a success resets it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try backoff_check(&h, .violation);
    try std.testing.expect(h.kills().len == 2);
}

test "cron: a run the sidecar never answers backs off, and a success resets it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try backoff_check(&h, .timeout);
    // Each time, the process that did not answer was killed.
    try std.testing.expect(h.kills().len == 2);
}

test "cron: a run whose sidecar's connection closes backs off, and a success resets it" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    try backoff_check(&h, .closed);
    // Each time, the process whose connection closed was killed: its
    // close proves nothing of a process that stays.
    try std.testing.expect(h.kills().len == 2);
}

test "cron: a run whose write fails backs off, and a success resets it" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    const op_before = h.wal.?.op;
    try backoff_check(&h, .write);
    // Nothing of the failed runs is in the log.
    try std.testing.expectEqual(op_before, h.wal.?.op);
}

test "cron: a run whose write breaks a CHECK applies nothing, its record names the constraint" {
    // The example's schema refuses stock below zero
    // (`product_inventory_not_negative`). The run is rolled back whole,
    // recorded as the application's failure with SQLite's message, and
    // requests are served after it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, true);
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.storage.execute(sidecar_harness.lamp_insert, .{}));
    h.sidecar.cron_operation = purge;
    h.sidecar.cron_write_sql = sidecar_harness.lamp_oversell;
    const op_before = h.wal.?.op;

    purge_due_within(&h, 1);
    _ = try cron_run_next(&h, purge);
    _ = try cron_run_ended(&h, purge_index);
    try std.testing.expectEqual(@as(u32, 1), entry(&h, purge_index).failures);

    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
    const record = h.failure_newest().?;
    try std.testing.expectEqual(@intFromEnum(failure_record.SlotKind.cron), record.slot_kind);
    try std.testing.expectEqual(@intFromEnum(purge), record.operation);
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.write_failed), record.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.Kind.application), record.kind);
    try std.testing.expectEqualStrings(
        sidecar_harness.lamp_oversell_refused ++ ", in write 1: " ++ sidecar_harness.lamp_oversell,
        record.text(),
    );
    // Nothing of the run: the lamp as it was, no log entry.
    const lamp = sidecar_harness.lamp_read(&h);
    try std.testing.expectEqual(@as(i64, 1), lamp.inventory);
    try std.testing.expectEqual(op_before, h.wal.?.op);

    // A request is served, and its write committed.
    h.sidecar.cron_write_sql = null;
    h.sidecar.write_sql = sidecar_harness.lamp_version_bump;
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    try std.testing.expectEqual(@as(i64, 2), sidecar_harness.lamp_read(&h).version);
}

test "cron: a run refused for room waits its interval, and is not counted a failure" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    h.sidecar.cron_operation = purge;
    // One failure on the count, then a refusal for room.
    h.sidecar.cron_answer = .fails;
    _ = try cron_run_next(&h, purge);
    _ = try cron_run_ended(&h, purge_index);
    try std.testing.expectEqual(@as(u32, 1), entry(&h, purge_index).failures);
    h.sidecar.cron_answer = .ok;

    purge_due_within(&h, 400);
    try fill_pending_index(&h);
    try std.testing.expect(entry(&h, purge_index).state == .waiting);
    h.sidecar.cron_dispatch_name = sidecar_harness.worker_name;
    const mark = marks.check("cron .{s}: its answer was refused for what the server lacks");
    const failures_before = sidecar_harness.failures_counted(&h);
    _ = try cron_run_next(&h, purge);
    _ = try cron_run_ended(&h, purge_index);
    try mark.expect_hit();
    try sidecar_harness.expect_failures_counted(&h, failures_before, .cron_runs, .no_room, 1);
    try std.testing.expectEqual(@as(u32, 1), entry(&h, purge_index).failures);
    try std.testing.expectEqual(purge_interval_ticks, entry(&h, purge_index).wait_ticks);
    // The failure is recorded; the refusal for room is not.
    try std.testing.expectEqual(@as(u32, 1), h.failures_count());
}

test "cron: a run that dispatches while the log is off is refused whole, and is not a failure" {
    // The server, not the cron, lacks what the run needs: a log to
    // record its workers in, until the server is restarted. As a
    // refusal for room: the interval, and the failures left alone.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.cron_operation = purge;

    // The log is turned off by a request whose write is the entry that
    // cannot be written.
    try h.wal_break();
    h.sidecar.write_sql = "INSERT INTO login_codes (email, code, expires_at) " ++
        "VALUES ('off', 'x', 1);";
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.write_sql = null;
    try std.testing.expect(h.wal.?.disabled);

    purge_due_within(&h, 400);
    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('cron', 'x', 1);";
    h.sidecar.cron_write_sql = row;
    h.sidecar.cron_dispatch_name = sidecar_harness.worker_name;
    const mark = marks.check("handle refused: no log: .{s}");
    const failures_before = sidecar_harness.failures_counted(&h);
    _ = try cron_run_next(&h, purge);
    _ = try cron_run_ended(&h, purge_index);
    try mark.expect_hit();
    try sidecar_harness.expect_failures_counted(&h, failures_before, .cron_runs, .no_log, 1);
    try std.testing.expectEqual(@as(u32, 0), entry(&h, purge_index).failures);
    try std.testing.expectEqual(purge_interval_ticks, entry(&h, purge_index).wait_ticks);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    // Its write was not applied: the row can still be inserted.
    try std.testing.expect(h.storage.execute(row, .{}));
}
