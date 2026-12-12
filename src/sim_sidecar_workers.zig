//! Sidecar simulation tests: workers a sidecar's handle dispatches.
//! Their lifecycle, recovery from the log, timeouts, and processes.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const worker_operation = sidecar_harness.worker_operation;
const worker_name = sidecar_harness.worker_name;
const failures_counted = sidecar_harness.failures_counted;
const expect_failures_counted = sidecar_harness.expect_failures_counted;
const worker_operation_second = sidecar_harness.worker_operation_second;
const worker_name_second = sidecar_harness.worker_name_second;
const worker_dispatch_id = sidecar_harness.worker_dispatch_id;
const TestHarness = sidecar_harness.TestHarness;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const run_server_ticks = sidecar_harness.run_server_ticks;
const fill_pending_index = sidecar_harness.fill_pending_index;
const worker_query = sidecar_harness.worker_query;

test "worker: a dispatch that names no worker is refused with the whole request" {
    // A handler dispatches by name. A name that is not one of the
    // project's workers (an ordinary operation, or nothing at all)
    // could never be completed, and after a restart it would be read
    // back from the log as a pending dispatch for ever. So the RESULT
    // is refused before anything of it is applied.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    comptime assert(!App.Operation.create_product.is_worker());
    for ([_][]const u8{ "create_product", "no_such_worker" }) |name| {
        const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('w', 'x', 1);";
        h.sidecar.write_sql = row;
        h.sidecar.dispatch_worker_name = name;
        const wal_op_before = h.wal.?.op;

        const mark = marks.check("names no worker");
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();

        try resp.expect_failure(.failed);
        try std.testing.expectEqual(wal_op_before, h.wal.?.op);
        try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
        // The write was not applied: its row can still be inserted.
        try std.testing.expect(h.storage.execute(row, .{}));
        try std.testing.expect(h.storage.execute("DELETE FROM login_codes;", .{}));

        h.sidecar.write_sql = null;
        h.sidecar.dispatch_worker_name = null;
        h.prepare_next_request();
    }

    // The turn was given back: the next mutation is served.
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
}

test "worker: a handle that fails dispatches nothing, whatever its RESULT carries" {
    // A handler dispatched a worker and then failed. What it had asked
    // for goes with it: no write, no log entry, no pending dispatch,
    // no worker CALL, now or after a restart. The RESULT here still
    // carries the write and the dispatch, as a sidecar with a bug
    // might send them: the failure flag alone decides.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('f', 'g', 1);";
    h.sidecar.write_sql = row;
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.handle_fails = true;
    const wal_op_before = h.wal.?.op;

    // What came with the failure is the sidecar's reason, as far as the
    // server knows: it goes to the server's log (cut, and with nothing
    // unprintable), and not to the client.
    const mark = marks.check("sidecar failed: .");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    // The sidecar ran the request and refused it: the same request
    // would fail again.
    try resp.expect_failure(.failed);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "INSERT") == null);
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }
    // The write was not applied: its row can still be inserted.
    try std.testing.expect(h.storage.execute(row, .{}));
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes;", .{}));

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);

    // The same handler, not failing this time: its dispatch runs.
    h.connect_sidecar();
    h.connect_http();
    h.sidecar.handle_fails = false;
    h.sidecar.write_sql = null;
    try h.run_worker_lifecycle(.success, "{}");
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

test "worker: the dispatch whose own log write fails still runs, under its own identity" {
    // The server keeps running when a write to its log fails (owner,
    // 2026-12-05). The request whose entry could not be written was
    // checked with the log working, and its transaction commits: its
    // dispatch may not be dropped. A dispatch is known by its entry's
    // place in the log, and a log that takes no entries must still give
    // each entry a place of its own. Two dispatches are in flight at
    // once here: one logged before the failure and the one whose write
    // failed. Dispatches after it are refused (the test below).
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const op_logged = (try h.dispatch_worker()) - 1;
    try h.wal_break();
    const op_before = h.wal.?.op;
    try std.testing.expect(!h.wal.?.disabled);

    const mark = marks.check("the server keeps running without its log");
    h.prepare_next_request();
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    try mark.expect_hit();
    try std.testing.expect(h.wal.?.disabled);

    // It was not dropped, and has the place of its own entry.
    h.run_until(TestHarness.two_workers_in_flight);
    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.len);
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    var ops_seen = [2]bool{ false, false };
    for (h.server.pending_index.entries[0..2]) |*pending| {
        try std.testing.expectEqual(@as(u8, 0), pending.id.index);
        const nth: usize = if (pending.id.op == op_logged) 0 else 1;
        if (nth == 1) try std.testing.expectEqual(op_before, pending.id.op);
        try std.testing.expect(!ops_seen[nth]);
        ops_seen[nth] = true;
    }

    // Both workers answer and both completion handlers run.
    for (0..2) |_| h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.completion_calls_processed);
    // The completions took places too: two more entries.
    try std.testing.expectEqual(op_before + 3, h.wal.?.op);
    try std.testing.expectEqual(@as(u64, 3), h.wal.?.entries_unwritten);

    // While it runs like this the server says so, again and again,
    // with what it has cost: one dispatch that was never recorded, and
    // one recorded dispatch whose end was not.
    const report = marks.check("running without the log since");
    for (0..constants.metrics_interval_ticks) |_| h.tick_all();
    try report.expect_hit();
    try std.testing.expectEqual(@as(u64, 1), h.server.log_off_dispatches);
    try std.testing.expectEqual(@as(u64, 1), h.server.log_off_completions);

    // What is lost, and is not hidden: the log on disk ends where the
    // failure began. A restart knows nothing of the dispatch whose
    // write failed, and takes the one made before it for unfinished,
    // because its completion could not be recorded: that worker runs
    // again. It does know that something is missing, and says so: the
    // database's marker names the last of the three transactions, a
    // place the log does not hold. Those places are not given out
    // again, so the file shows the hole as a jump in its numbering.
    const missing = marks.check("the database committed worker work");
    try h.restart();
    try missing.expect_hit();
    try std.testing.expect(h.wal.?.recovery.marker_missing);
    try std.testing.expectEqual(op_before + 3, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_logged, h.server.pending_index.entries[0].id.op);
}

/// Break the log and turn it off with a request whose one write is the
/// entry that cannot be written: a mutation that dispatches nothing.
fn log_turn_off(h: *TestHarness) !void {
    try h.wal_break();
    const mark = marks.check("the server keeps running without its log");
    h.sidecar.write_sql = "INSERT INTO login_codes (email, code, expires_at) " ++
        "VALUES ('off', 'x', 1);";
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try mark.expect_hit();
    h.sidecar.write_sql = null;
    try std.testing.expect(h.wal.?.disabled);
    try std.testing.expectEqual(@as(u64, 0), h.server.log_off_dispatches);
    h.prepare_next_request();
}

test "worker: while the log is off, a request that dispatches is refused whole; others are served" {
    // A dispatch made now would be recorded nowhere: lost with no trace
    // if the server stopped before it finished, though the client had
    // been told it succeeded. So the request is refused before any of
    // it is applied, and told that asking again will not help (it will
    // not, until the server is restarted with a log it can write).
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try log_turn_off(&h);

    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('d', 'x', 1);";
    h.sidecar.write_sql = row;
    h.sidecar.dispatch_worker_name = worker_name;
    const op_off = h.wal.?.op;
    const mark = marks.check("handle refused: no log: .");
    const failures_before = failures_counted(&h);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try expect_failures_counted(&h, failures_before, .requests, .no_log, 1);
    try std.testing.expectEqual(op_off, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }
    // The write was not applied: its row can still be inserted.
    try std.testing.expect(h.storage.execute(row, .{}));
    try std.testing.expect(h.storage.execute("DELETE FROM login_codes WHERE email = 'd';", .{}));
    h.sidecar.dispatch_worker_name = null;
    h.prepare_next_request();

    // A mutation that dispatches nothing commits, as it did before: its
    // writes are in the database. Its entry takes its place unwritten.
    const kept = marks.check("handle refused: no log");
    h.inject_post();
    const resp_write = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_write.expect_ok();
    try kept.expect_not_hit();
    try std.testing.expect(!h.storage.execute(row, .{}));
    try std.testing.expectEqual(op_off + 1, h.wal.?.op);
    h.sidecar.write_sql = null;
    h.prepare_next_request();

    // A read answers.
    h.io.inject_get(TestHarness.http_slot, "/products");
    const resp_read = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_read.expect_ok();
    try std.testing.expectEqual(@as(u64, 0), h.server.log_off_dispatches);
}

test "worker: while the log is off, a completion that dispatches is refused, its dispatch dead" {
    // Its answer would be refused again, every time, until a restart:
    // the dispatch it completes ends here, as for an answer refused as
    // failed. Its end is not recorded either, so a dispatch the log
    // holds runs again after the restart, and its completion with it.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_logged = (try h.dispatch_worker()) - 1;
    h.prepare_next_request();
    try log_turn_off(&h);

    h.sidecar.completion_dispatch_name = worker_name;
    const completions_before = h.sidecar.completion_calls_processed;
    const mark = marks.check("handle refused: no log: .");
    const failures_before = failures_counted(&h);
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try mark.expect_hit();
    try expect_failures_counted(&h, failures_before, .worker_completions, .no_log, 1);
    // Asked once, and not again.
    try std.testing.expectEqual(completions_before + 1, h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(@as(u64, 1), h.server.log_off_completions);
    try std.testing.expectEqual(@as(u64, 0), h.server.log_off_dispatches);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_logged, h.server.pending_index.entries[0].id.op);
}

test "worker: the server dies at the COMMIT of a dispatching request; its worker never runs" {
    // The entry is in the log and the transaction is not in the
    // database. Before the marker, the next start ran the worker for
    // an order that does not exist.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_committed = (try h.dispatch_worker()) - 1;

    h.prepare_next_request();
    h.storage.test_die_at_commit = true;
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    h.run_until(TestHarness.server_died);
    h.sidecar.dispatch_worker_name = null;
    const op_died = h.wal.?.op - 1;
    try std.testing.expectEqual(op_committed + 1, op_died);

    const aside = marks.check("set aside");
    try h.restart_after_death();
    try aside.expect_hit();
    try std.testing.expectEqual(op_died, h.wal.?.recovery.aside_op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_committed, h.server.pending_index.entries[0].id.op);

    // Only the committed dispatch's worker runs, and it completes.
    h.connect_sidecar();
    h.connect_http();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // Workers go on being dispatched and completed, and the marker
    // moves past the number the lost entry had. A later start still
    // does not run it: the entry is not in the log any more.
    try h.run_worker_lifecycle(.success, "{}");
    try h.run_worker_lifecycle(.success, "{}");
    try std.testing.expect(h.wal.?.op > op_died + 2);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    try std.testing.expectEqual(@as(u64, 0), h.wal.?.recovery.aside_bytes);
}

test "worker: the server dies at the COMMIT of a completion; the worker runs again" {
    // The completion's entry is in the log and its writes are not in
    // the database. Before the marker, the next start took the
    // dispatch for finished: the order stayed 'charging' for ever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;

    h.storage.test_die_at_commit = true;
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.server_died);
    try std.testing.expectEqual(op_dispatched + 2, h.wal.?.op);

    try h.restart_after_death();
    try std.testing.expectEqual(op_dispatched + 1, h.wal.?.recovery.aside_op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(op_dispatched, h.server.pending_index.entries[0].id.op);

    // The worker runs again; this time its completion commits.
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a marker the database refuses fails the request, and nothing is dispatched" {
    // The marker is a write of the request's transaction. When it
    // cannot be made (a full disk) the request fails as it does for
    // any write: no entry, no worker, and the next request is served.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.storage.script_execute_framework("CREATE TRIGGER refuse BEFORE UPDATE ON tiger_web_log " ++
        "BEGIN SELECT RAISE(FAIL, 'no room'); END;");
    const op_before = h.wal.?.op;
    const mark = marks.check("log marker: write refused");
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    h.sidecar.dispatch_worker_name = null;
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);

    h.storage.script_execute_framework("DROP TRIGGER refuse;");
    h.prepare_next_request();
    try h.run_worker_lifecycle(.success, "{}");
}

test "worker: a dispatch recovered from the log completes in the worker's own handler" {
    // The pending index is rebuilt from the log at every start. What
    // it holds for a dispatch must not depend on whether the server
    // has restarted since: the completion belongs to the worker's
    // operation, not to the operation whose handler dispatched it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.run_until(TestHarness.worker_in_flight);
    const live = h.server.pending_index.entries[0];
    try std.testing.expectEqual(@intFromEnum(worker_operation), live.operation);

    // The server dies before the worker answers.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const recovered = h.server.pending_index.entries[0];
    try std.testing.expect(live.id.eql(recovered.id));
    try std.testing.expectEqual(live.operation, recovered.operation);
    try std.testing.expectEqualSlices(u8, live.name_slice(), recovered.name_slice());
    try std.testing.expectEqualSlices(u8, live.args_slice(), recovered.args_slice());

    // The worker runs again and answers; the completion handler that
    // runs is the worker's.
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

test "worker: the sidecar dies while the completion handler runs; the result is delivered again" {
    // The worker has answered and its result is in the server's hands.
    // Until the completion handler's writes are committed that result
    // is the only copy: if the sidecar dies in between, it must be
    // handed to the next sidecar, not dropped (the dispatch would hang
    // until a restart, and the worker would then run a second time).
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_server_until(TestHarness.completion_in_flight);
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.pipeline_idle);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(wal_op_dispatched, h.wal.?.op);

    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);
}

test "worker: a completion whose write fails resolves the dispatch as dead, once" {
    // Delivering the same result again would fail the same way for
    // ever. The dispatch is over: recorded as dead, in the log, so that
    // a restart does not run the worker again either.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('a', 'b', 1);";
    try std.testing.expect(h.storage.execute(row_taken, .{}));
    h.sidecar.write_sql = row_taken;

    const mark = marks.check("handler write failed");
    const failures_before = failures_counted(&h);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();
    try expect_failures_counted(&h, failures_before, .worker_completions, .failed, 1);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    // Not delivered again.
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);

    // And not pending after a restart: the log holds its end.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a completion cut off by its sidecar's end is delivered again, three times" {
    // A process that ended can be replaced, so the result goes to the
    // next one. Redelivery is bounded: a completion never answered is
    // given up after `worker_completion_deliveries_max` deliveries.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    const failures_before = failures_counted(&h);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    for (1..constants.worker_completion_deliveries_max + 1) |delivery| {
        h.run_server_until(TestHarness.completion_in_flight);
        try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
        for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state == .delivering) try std.testing.expectEqual(delivery, entry.deliveries);
        }
        h.sidecar.disconnect();
        h.run_server_until(TestHarness.pipeline_idle);
        h.sidecar.restart_as_new_process();
        h.connect_sidecar();
    }
    try std.testing.expect(h.worker_lifecycle_settles());
    // Each delivery cut off is counted: nothing of it was applied.
    try expect_failures_counted(
        &h,
        failures_before,
        .worker_completions,
        .nothing_applied,
        constants.worker_completion_deliveries_max,
    );
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a completion whose handler fails is delivered once, and its dispatch is dead" {
    // The sidecar ran the completion and refused: the same result
    // fails the same way. The dispatch ends in the log, so a restart
    // does not run the worker again either.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.sidecar.completion_fails = true;
    const mark = marks.check("its completion's answer was refused, not delivered again");
    const failures_before = failures_counted(&h);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();
    try expect_failures_counted(&h, failures_before, .worker_completions, .failed, 1);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);
    // A failure is no violation: the process keeps its connection.
    try std.testing.expect(h.server.sidecar_channels[0].ready);

    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a completion whose answer breaks the protocol is not delivered to the replacement" {
    // The answer cannot be read, so the process that sent it is
    // replaced. The process replacing it runs the same handler, which
    // would answer the same way: the dispatch is dead at once.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();

    h.sidecar.handle_result_cut_short = true;
    const mark = marks.check("its completion's answer was refused, not delivered again");
    const failures_before = failures_counted(&h);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    try expect_failures_counted(&h, failures_before, .worker_completions, .violation, 1);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    h.sidecar.handle_result_cut_short = false;
    h.sidecar_replace_closed();
    for (0..50) |_| h.tick_all();
    try std.testing.expect(h.worker_lifecycle_settled());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: two dispatches from one handler both run and both complete" {
    // A dispatch was known by the log position of the entry that
    // recorded it, and one handler's dispatches share an entry: the
    // second was dropped as a duplicate of the first.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name_second;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.dispatch_worker_name_second = null;
    const wal_op_dispatched = h.wal.?.op;

    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.len);
    h.run_until(TestHarness.two_workers_in_flight);

    h.complete_worker(.success, "{\"n\":1}");
    h.complete_worker(.success, "{\"n\":2}");
    try std.testing.expect(h.worker_lifecycle_settles());

    // Each completed in its own handler, each with its own log entry.
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.completion_calls_processed);
    const seen = h.sidecar.completion_operations[0..2];
    try std.testing.expect(seen[0] != seen[1]);
    for (seen) |operation| {
        try std.testing.expect(operation == worker_operation or
            operation == worker_operation_second);
    }
    try std.testing.expectEqual(wal_op_dispatched + 2, h.wal.?.op);

    // And the log agrees: nothing is pending after a restart.
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a dispatch made by a completion handler survives a restart" {
    // A completion handler may dispatch the next worker (charge, then
    // send the receipt). That dispatch was kept in memory only.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    h.sidecar.completion_dispatch_name = worker_name_second;
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.first_completed_second_in_flight);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqualStrings(
        worker_name_second,
        h.server.pending_index.entries[0].name_slice(),
    );

    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{\"sent\":true}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(worker_operation_second, h.sidecar.completion_operations[0]);
}

test "worker: a dispatch there is no room for is refused before it is logged" {
    // It was logged and then dropped from memory: gone until the next
    // restart, when it came back.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    const wal_op_full = h.wal.?.op;

    // The request's own write too: the order is not kept when its
    // worker is refused.
    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('full', 'x', 1);";
    const mark = marks.check("sidecar: handle RESULT refused");
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.write_sql = row;
    const failures_before = failures_counted(&h);
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.write_sql = null;
    try mark.expect_hit();
    try resp.expect_failure(.nothing_applied);
    try expect_failures_counted(&h, failures_before, .requests, .no_room, 1);
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(h.storage.execute(row, .{}));

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
}

test "worker: a completion that dispatches takes the place it frees" {
    // Recovery resolves the completed dispatch and then adds the ones
    // its handler made. The running server did it the other way round,
    // so with the table full the two disagreed.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    h.run_until(TestHarness.worker_in_flight);

    h.sidecar.completion_dispatch_name = worker_name_second;
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.one_completion_processed);
    const completion_op = h.wal.?.op - 1;

    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(
        h.server.pending_index.find(.{ .op = completion_op, .index = 0 }) != null,
    );

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(
        h.server.pending_index.find(.{ .op = completion_op, .index = 0 }) != null,
    );
}

test "mutation turn: a worker completion waits for the mutation in flight, then goes first" {
    // A completion handler writes, so it must not land between another
    // mutation's rows and its writes. And it must not wait for ever
    // behind requests: when the turn is free it is next.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.connect_http_b();

    // A request whose handler dispatches the worker.
    h.sidecar.dispatch_worker_name = worker_name;
    h.inject_post();
    const dispatched = h.wait_response() orelse return error.TestUnexpectedResult;
    try dispatched.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    h.run_until(TestHarness.worker_in_flight);
    h.prepare_next_request();
    const completions_before = h.sidecar.completion_calls_processed;

    // A mutation goes out and is not answered; meanwhile the worker
    // finishes and a second mutation arrives.
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.io.inject_put(
        TestHarness.http_slot_b,
        "/products/bbccddee22334455bbccddee22334455",
        "{\"name\":\"B\"}",
    );
    run_server_ticks(&h, 20);
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .idle));
    const first = &h.server.pipeline_slots[h.server.mutation_turn.?];
    try std.testing.expectEqual(@as(u64, 0), first.sidecar.worker_completes_op);

    // The sidecar answers the first mutation and nothing more. The
    // turn goes to the completion, ahead of the queued request.
    h.sidecar.tick();
    h.run_server_until(completion_has_the_turn);
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(completions_before, h.sidecar.completion_calls_processed);

    const resps = h.wait_both_responses() orelse return error.TestUnexpectedResult;
    try resps.a.expect_ok();
    try resps.b.expect_ok();
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(completions_before + 1, h.sidecar.completion_calls_processed);
    try std.testing.expect(h.server.mutation_turn == null);
}

fn completion_has_the_turn(h: *TestHarness) bool {
    const holder = h.server.mutation_turn orelse return false;
    const slot = &h.server.pipeline_slots[holder];
    return slot.stage == .handle_pending and slot.sidecar.worker_completes_op != 0;
}

test "worker: the completion handler is given the id that was dispatched and the result" {
    // The id was all zeros in every completion handler, and the worker
    // was asked to hand it back in its result.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const result = "{\"charge_id\":\"ch_1\"}";
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_operation, seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.returned, seen.outcome);
    try std.testing.expectEqualStrings(result, seen.body());
}

test "worker: the id reaches the completion handler after a restart too" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    try h.restart();

    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    h.complete_worker(.success, "{}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(worker_dispatch_id, h.sidecar.completion_last.?.id);
}

test "worker: a failed worker's error text is logged, not given to the handler" {
    // It was sent as the body, where the handler read it as a result.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const mark = marks.check("worker failed:");
    h.complete_worker(.failure, "card declined: do not parse me");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.failed, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
}

test "worker: one that misses its deadline completes as dead, and a late answer is ignored" {
    // The deadline wrote an entry to the log and stopped: the handler
    // that marks the order failed never ran, so the order stayed as it
    // was for ever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_dispatched = try h.dispatch_worker();
    const index = h.worker_unanswered_index().?;
    const request_id = h.server.worker_dispatch.entries[index].request_id;

    // Short of the deadline nothing has happened.
    for (0..App.worker_timeout_ticks(worker_operation) - 10) |_| h.tick_all();
    try std.testing.expect(h.worker_in_flight());
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.completion_calls_processed);

    const mark = marks.check("worker missed its deadline");
    try std.testing.expect(h.worker_lifecycle_settles());
    try mark.expect_hit();

    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_operation, seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.no_answer, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
    // Its end is the completion's entry: the handler's writes and the
    // dispatch's resolution are one entry.
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    // The worker answers after all. Nobody is waiting.
    h.complete_worker_call(index, request_id, .success, "{\"charge_id\":\"late\"}");
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expect(h.worker_lifecycle_settled());
    try std.testing.expectEqual(wal_op_dispatched + 1, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a result over the size limit is a failure, not a cut body" {
    // It was cut to the limit and handed over: half a document.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const result = "x" ** (constants.worker_result_max + 1);
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(protocol.WorkerOutcome.failed, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
}

test "worker: one that asks one query more than it has is a failure, given no body" {
    // The outcomes a completion is told, by what the server saw: a
    // result is `returned`; a throw, a result over the size limit and
    // a query over the limit are `failed`; a deadline and a process
    // that ended its last run are `no_answer` (the tests above and
    // below). This is the query limit's.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    for (0..constants.worker_queries_max) |query_id| {
        try std.testing.expect(worker_query(&h, @intCast(query_id), "SELECT 1"));
        try std.testing.expect(h.worker_in_flight());
    }
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.completion_calls_processed);
    // One more: not run, and the worker has failed.
    try std.testing.expect(!worker_query(&h, constants.worker_queries_max, "SELECT 1"));
    try std.testing.expect(h.worker_lifecycle_settles());

    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqual(protocol.WorkerOutcome.failed, seen.outcome);
    try std.testing.expectEqualStrings("", seen.body());
}

test "worker: a result of exactly the size limit is given whole" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    const result = "x" ** constants.worker_result_max;
    h.complete_worker(.success, result);
    try std.testing.expect(h.worker_lifecycle_settles());

    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(protocol.WorkerOutcome.returned, seen.outcome);
    try std.testing.expectEqualStrings(result, seen.body());
}

test "sidecar: a dispatch whose args hold no id is refused → failed" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const wal_op_before = h.wal.?.op;

    const mark = marks.check("sidecar: handle RESULT refused");
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_args_override = "fifteen bytes..";
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(wal_op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a slot names the process its worker is for, and only while the worker runs" {
    // The server owns a worker's state. A sidecar process runs the
    // CALL of a slot that names it and nothing else, so what the slot
    // names is what decides who runs what: one process while the
    // worker runs, none from the moment its run is over. A process
    // that starts later finds nothing left over.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.worker_slots_unowned());

    _ = try h.dispatch_worker();
    const index = h.worker_in_flight_index().?;
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));

    // The worker answers: withdrawn when the server takes the answer,
    // before the completion handler has even run.
    h.complete_worker(.success, "{}");
    h.run_until(TestHarness.worker_slots_unowned);
    h.run_until(TestHarness.worker_lifecycle_settled);

    // A new process: nothing to run, and the worker is not sent again.
    const mark = marks.check("its sidecar process ended while it ran");
    h.sidecar_replace();
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(h.worker_slots_unowned());
        try std.testing.expect(!h.worker_in_flight());
    }
    try mark.expect_not_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
}

test "worker: one past its deadline is withdrawn too" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    for (0..App.worker_timeout_ticks(worker_operation) - 10) |_| h.tick_all();
    try std.testing.expect(!h.worker_slots_unowned());

    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expect(h.worker_slots_unowned());
    try std.testing.expectEqual(
        protocol.WorkerOutcome.no_answer,
        h.sidecar.completion_last.?.outcome,
    );
}

/// The worker whose project gives it a timeout of its own (the
/// example's `// timeout 2m`), and the default one's.
const worker_operation_timed: App.Operation = .process_image;

comptime {
    assert(worker_operation_timed.is_worker());
    assert(App.worker_timeouts_ms[@intFromEnum(worker_operation)].? ==
        constants.worker_timeout_default_ms);
    assert(App.worker_timeouts_ms[@intFromEnum(worker_operation_timed)].? == 120_000);
}

/// Tick until the server's tick count is `tick_count`.
fn tick_until(h: *TestHarness, tick_count: u32) void {
    assert(h.server.tick_count <= tick_count);
    while (h.server.tick_count < tick_count) h.tick_all();
}

/// The request whose handler dispatches `operation`, up to its CALL
/// being out. Returns the worker slot.
fn dispatch_worker_operation(h: *TestHarness, operation: App.Operation) !u8 {
    h.sidecar.dispatch_worker_name = @tagName(operation);
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    h.run_until(TestHarness.worker_in_flight);
    return h.worker_in_flight_index().?;
}

/// The worker in `index` runs to one tick short of its timeout, and is
/// ended at it, with the log line. Its completion handler is told.
fn expect_ended_at_timeout(h: *TestHarness, index: u8, operation: App.Operation) !void {
    const entry = &h.server.worker_dispatch.entries[index];
    const timeout_ticks = App.worker_timeout_ticks(operation);
    try std.testing.expectEqual(timeout_ticks, entry.timeout_ticks);
    const deadline = entry.dispatched_tick + timeout_ticks;
    tick_until(h, deadline - 1);
    try std.testing.expect(entry.state == .in_flight);

    // A mark matches the log's format, not the line: that it names
    // the worker and its timeout is in the format.
    const mark = marks.check("worker missed its deadline: .{s} ran past its timeout of {d} s");
    h.tick_all();
    try std.testing.expectEqual(deadline, h.server.tick_count);
    try mark.expect_hit();
    try std.testing.expect(entry.state != .in_flight);
    try std.testing.expectEqual(protocol.WorkerOutcome.no_answer, entry.outcome);

    const completions = h.sidecar.completion_calls_processed;
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(completions + 1, h.sidecar.completion_calls_processed);
    const seen = &h.sidecar.completion_last.?;
    try std.testing.expectEqual(operation, seen.operation);
    try std.testing.expectEqual(protocol.WorkerOutcome.no_answer, seen.outcome);
}

test "worker: each is ended at its own timeout: 30 s by default, 2 minutes if it says so" {
    // Every worker had the one deadline, 30 s. A worker's own is its
    // project's, and the server holds each run to it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // The default: alive until 30 s, ended at 30 s.
    const index_default = try dispatch_worker_operation(&h, worker_operation);
    try std.testing.expectEqual(
        constants.worker_timeout_default_ticks,
        App.worker_timeout_ticks(worker_operation),
    );
    try expect_ended_at_timeout(&h, index_default, worker_operation);

    // Two minutes: alive at 30 s and long after, ended at 2 minutes.
    h.prepare_next_request();
    const index = try dispatch_worker_operation(&h, worker_operation_timed);
    const dispatched_tick = h.server.worker_dispatch.entries[index].dispatched_tick;
    tick_until(&h, dispatched_tick + 3 * constants.worker_timeout_default_ticks);
    try std.testing.expect(h.server.worker_dispatch.entries[index].state == .in_flight);
    try expect_ended_at_timeout(&h, index, worker_operation_timed);
}

test "worker: a run after its process ended gets its whole timeout again" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const index_first = try dispatch_worker_operation(&h, worker_operation);
    const timeout_ticks = App.worker_timeout_ticks(worker_operation);
    const deadline_first = h.server.worker_dispatch.entries[index_first].dispatched_tick +
        timeout_ticks;

    // The process ends late in the first run; the worker runs again.
    tick_until(&h, deadline_first - 100);
    try std.testing.expect(h.worker_in_flight());
    h.sidecar_replace();
    h.run_until(TestHarness.worker_in_flight);
    const index = h.worker_in_flight_index().?;
    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.entries[0].runs);

    // Past where the first run's would have ended, it still runs.
    tick_until(&h, deadline_first + 1);
    try std.testing.expect(h.server.worker_dispatch.entries[index].state == .in_flight);
    try expect_ended_at_timeout(&h, index, worker_operation);
}

test "worker: its sidecar process ends while it runs; the server runs it again, on the next" {
    // The server cannot see how far the worker got. It decides: run it
    // again, on the process that takes the place of the one that
    // ended, and under a new request id, so that nothing the old
    // process left behind can be taken for its answer.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    const index_first = h.worker_in_flight_index().?;
    const request_first = h.server.worker_dispatch.entries[index_first].request_id;
    const process_first = h.sidecar.process;

    const mark = marks.check("It is run again");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();

    // With no process to run it, it waits: pending, in no slot.
    try std.testing.expect(!h.worker_in_flight());
    try std.testing.expect(h.worker_slots_unowned());
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const pending = &h.server.pending_index.entries[0];
    try std.testing.expect(pending.state == .pending);
    try std.testing.expectEqual(@as(u8, 1), pending.runs);

    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    h.run_until(TestHarness.worker_in_flight);
    const index = h.worker_in_flight_index().?;
    try std.testing.expect(h.sidecar.process != process_first);
    try std.testing.expectEqual(h.sidecar.process, h.worker_slot_owner(index));
    try std.testing.expect(h.server.worker_dispatch.entries[index].request_id != request_first);
    try std.testing.expectEqual(@as(u8, 2), h.server.pending_index.entries[0].runs);

    // It answers, and its completion handler runs once.
    h.complete_worker(.success, "{\"charge_id\":\"ch_1\"}");
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(
        protocol.WorkerOutcome.returned,
        h.sidecar.completion_last.?.outcome,
    );
}

test "worker: one whose process ends every time it runs is given up, and its handler told" {
    // A worker that takes its process down would do so for ever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    for (1..constants.worker_runs_max) |run| {
        try std.testing.expectEqual(run, h.server.pending_index.entries[0].runs);
        h.sidecar_replace();
        h.run_until(TestHarness.worker_in_flight);
    }
    try std.testing.expectEqual(
        constants.worker_runs_max,
        h.server.pending_index.entries[0].runs,
    );

    const mark = marks.check("It is not run again");
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    try mark.expect_hit();
    try std.testing.expect(!h.worker_in_flight());
    try std.testing.expect(h.worker_slots_unowned());

    // The next process runs the completion handler, not the worker.
    h.sidecar.restart_as_new_process();
    h.connect_sidecar();
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.completion_calls_processed);
    try std.testing.expectEqual(
        protocol.WorkerOutcome.no_answer,
        h.sidecar.completion_last.?.outcome,
    );
}

test "request: with two sidecar processes, a CALL is run by one of them" {
    // Both processes see every slot. A request is given to one, and
    // the other leaves it alone: the handler runs once.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();
    h.connect_standby();
    h.connect_http();

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    for (0..10) |_| h.tick_all();
    try std.testing.expectEqual(
        @as(u32, 1),
        h.sidecar.calls_processed + h.sidecar_b.calls_processed,
    );
    // The request is answered: its slot names no process.
    try std.testing.expect(h.request_slots_unowned());
}

test "sidecar: a READY with no process id, or another sidecar's, is refused" {
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();

    h.connect_sidecar();

    // The second process claims to be the first.
    h.sidecar_b.process = h.sidecar.process;
    const mark_same = marks.check("which is none or another sidecar's");
    h.sidecar_b.connect();
    h.run_until(TestHarness.standby_accepted);
    h.sidecar_b.inject_ready();
    h.run_server_until(TestHarness.standby_closed);
    try mark_same.expect_hit();
    try std.testing.expect(!h.server.sidecar_channels[1].ready);

    // And then to be nobody.
    h.sidecar_b.disconnect();
    h.sidecar_b.process = 0;
    const mark_none = marks.check("which is none or another sidecar's");
    h.sidecar_b.connect();
    h.run_until(TestHarness.standby_accepted);
    h.sidecar_b.inject_ready();
    h.run_server_until(TestHarness.standby_closed);
    try mark_none.expect_hit();
    try std.testing.expect(!h.server.sidecar_channels[1].ready);

    // The first is not disturbed.
    try std.testing.expect(h.server.sidecar_channels[0].ready);
    try std.testing.expectEqual(h.sidecar.process, h.server.sidecar_channels[0].process);
}

test "worker: completions do not leak pipeline slots" {
    // More lifecycles than there are pipeline slots: a completion that
    // kept its slot would leave none for the next request.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const lifecycles = @as(u32, @import("build_options").pipeline_slots) + 1;
    for (0..lifecycles) |_| {
        try h.run_worker_lifecycle(.success, "{}");
    }
    try std.testing.expectEqual(lifecycles, h.sidecar.completion_calls_processed);
}

test "operation time: a worker's completion has its own time, later than its dispatch's" {
    // The completion is an operation of its own: it takes the clock
    // when its slot is taken, not the dispatching request's time, and
    // its log entry is stamped with its own.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.call_times_count);
    const dispatch = h.sidecar.call_times[0];
    try std.testing.expectEqual(.handle_render, dispatch.function);
    const dispatch_s = @divFloor(dispatch.now_ms, std.time.ms_per_s);
    try std.testing.expectEqual(dispatch_s, h.server.pending_index.entries[0].dispatched_at);
    try std.testing.expectEqual(dispatch_s, (try h.wal_entry_last()).timestamp);

    run_server_ticks(&h, 150);
    h.complete_worker(.success, "{}");
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.call_times_count);
    const completion = h.sidecar.call_times[1];
    try std.testing.expectEqual(.worker_completion, completion.function);
    try std.testing.expect(completion.now_ms >= dispatch.now_ms + 1_500);
    const entry = try h.wal_entry_last();
    try std.testing.expect(entry.completes_op != 0);
    try std.testing.expectEqual(@divFloor(completion.now_ms, std.time.ms_per_s), entry.timestamp);
}
