//! Sidecar simulation tests: workers a sidecar's handle dispatches.
//! Each runs once, in a worker process the test plays; its end submits
//! an operation (the one it named, or its failure operation) that runs
//! in the request process. Their lifecycle, the log, deadlines and
//! stops, and the processes.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const App = @import("app.zig");
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const failure_record = @import("framework/failure_record.zig");
const wal = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const worker_operation = sidecar_harness.worker_operation;
const worker_name = sidecar_harness.worker_name;
const worker_named = sidecar_harness.worker_named;
const worker_named_routed = sidecar_harness.worker_named_routed;
const worker_failure_operation = sidecar_harness.worker_failure_operation;
const failures_counted = sidecar_harness.failures_counted;
const expect_failures_counted = sidecar_harness.expect_failures_counted;
const worker_name_second = sidecar_harness.worker_name_second;
const worker_dispatch_id = sidecar_harness.worker_dispatch_id;
const worker_dispatch_body = sidecar_harness.worker_dispatch_body;
const TestHarness = sidecar_harness.TestHarness;
const WorkerAnswer = sidecar_harness.WorkerAnswer;
const Declarations = sidecar_harness.Declarations;
const Failures = sidecar_harness.Failures;
const slots_in_stage = sidecar_harness.slots_in_stage;
const one_slot_handle_pending = sidecar_harness.one_slot_handle_pending;
const run_server_ticks = sidecar_harness.run_server_ticks;
const fill_pending_index = sidecar_harness.fill_pending_index;
const worker_query = sidecar_harness.worker_query;

/// What the run named, in the tests where it names one.
const named_data = "{\"charge_id\":\"ch_1\"}";
const answer_named: WorkerAnswer = .{ .named = .{
    .operation = worker_named,
    .id = worker_dispatch_id,
    .data = named_data,
} };

/// The run's end is taken and what it submitted has run: nothing is
/// pending and no pipeline slot is busy. Its worker slot may still be
/// stopping (`worker_lifecycle_settled` asks that too).
fn submitted_settled(h: *TestHarness) bool {
    return h.server.pending_index.len == 0 and h.pipeline_idle();
}

/// The body a failure operation is given for a run of `worker` that
/// ended `ended`, written here and not by the code under test
/// (`pd.failure_body_build`): `{ worker, ended, data }`, its data the
/// dispatched body; and, for `operation_failed`, `named`, what the run
/// named in these tests (`answer_named`), its id in 32 hex digits.
fn failure_body_expected(
    buf: []u8,
    worker: App.Operation,
    ended: protocol.WorkerEnded,
) []const u8 {
    return failure_body_named_expected(buf, worker, ended, .{
        .operation = worker_named,
        .id = worker_dispatch_id,
        .data = named_data,
    });
}

/// What a run named, as a failure operation's body says it.
const NamedExpected = struct { operation: App.Operation, id: u128, data: []const u8 };

fn failure_body_named_expected(
    buf: []u8,
    worker: App.Operation,
    ended: protocol.WorkerEnded,
    named: NamedExpected,
) []const u8 {
    if (ended != .operation_failed) {
        return std.fmt.bufPrint(buf, "{{\"worker\":\"{s}\",\"ended\":\"{s}\",\"data\":{s}}}", .{
            @tagName(worker),
            @tagName(ended),
            worker_dispatch_body,
        }) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "{{\"worker\":\"{s}\",\"ended\":\"operation_failed\"," ++
        "\"data\":{s},\"named\":{{\"operation\":\"{s}\"," ++
        "\"id\":\"{x:0>32}\",\"data\":{s}}}}}", .{
        @tagName(worker),
        worker_dispatch_body,
        @tagName(named.operation),
        named.id,
        named.data,
    }) catch unreachable;
}

/// The last operation submitted was the failure operation of `worker`,
/// for the dispatched id, given `ended`, and it committed: the log's
/// last entry is kind 4 and resolves the dispatch of `dispatch_op`.
fn expect_failure_operation_committed(
    h: *TestHarness,
    worker: App.Operation,
    ended: protocol.WorkerEnded,
    dispatch_op: u64,
) !void {
    const seen = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(App.worker_failure(worker), seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    var buf: [protocol.worker_failure_body_max]u8 = undefined;
    try std.testing.expectEqualStrings(failure_body_expected(&buf, worker, ended), seen.body());
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.completion_failure, entry.entry_flags);
    try std.testing.expectEqual(dispatch_op, entry.completes_op);
    try std.testing.expectEqual(@intFromEnum(App.worker_failure(worker)), entry.operation);
}

/// The worker process of the harness that the run in worker slot
/// `index` was given to.
fn worker_process_of(h: *TestHarness, index: u8) u64 {
    const owner = h.server.worker_dispatch.entries[index].owner;
    assert(owner != 0);
    for (&h.workers) |*worker| {
        if (worker.process == owner) return owner;
    }
    unreachable;
}

/// What the server asks to kill for the worker process `process`: its
/// id, the one its supervisor started it with, and never a pid.
fn worker_kill_id(h: *TestHarness, process: u64) u64 {
    for (&h.workers) |*worker| {
        if (worker.process == process) return process;
    }
    unreachable;
}

/// Tick until the server's tick count is `tick_count`.
fn tick_until(h: *TestHarness, tick_count: u32) void {
    assert(h.server.tick_count <= tick_count);
    while (h.server.tick_count < tick_count) h.tick_all();
}

/// Tick until the run in worker slot `index` is past its deadline: one
/// tick short it is still out, at it it is stopped. Returns its
/// dispatch.
fn run_to_deadline(h: *TestHarness, index: u8) !pd.DispatchId {
    const entry = &h.server.worker_dispatch.entries[index];
    const id = entry.dispatch_id();
    const deadline = entry.dispatched_tick + entry.timeout_ticks;
    tick_until(h, deadline - 1);
    try std.testing.expect(entry.state == .in_flight);

    const mark = marks.check("worker failed: .");
    h.tick_all();
    try std.testing.expectEqual(deadline, h.server.tick_count);
    try mark.expect_hit();
    try std.testing.expect(entry.state == .stopping);
    try std.testing.expect(id.eql(entry.dispatch_id()));
    // Stopped: cancel = g; the slot is its process's until it finishes.
    try std.testing.expect(h.worker_slot_cancelled(index));
    return id;
}

/// The sum of the submitted operations' failures counted, by any
/// outcome.
fn submitted_failures(failures: Failures) i65 {
    var sum: i65 = 0;
    for (failures[@intFromEnum(sidecar_harness.FailureCounter.submitted)]) |count| sum += count;
    return sum;
}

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
    try h.run_worker_lifecycle(answer_named);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
}

test "worker: the dispatching request whose own log write fails is refused whole; nothing runs" {
    // Nothing worker-related commits without its log entry (the worker
    // gaps' part D, the owner's ruling of 2026-12-23): the entry whose
    // own write fails is rolled back with its transaction, and its
    // client is told asking again will not help until a restart. Before,
    // it committed and its worker ran unrecorded. While the log is off a
    // run that ends waits: nothing is submitted for it. The restart
    // records it once.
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

    const row = "INSERT INTO login_codes (email, code, expires_at) VALUES ('r', 'x', 1);";
    const mark = marks.check("the server keeps running without its log");
    h.prepare_next_request();
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.write_sql = row;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.failed);
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.write_sql = null;
    try mark.expect_hit();
    try std.testing.expect(h.wal.?.disabled);
    // Its write took a place and is not in the log; its row and its
    // dispatch were rolled back.
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expect(h.storage.execute(row, .{}));
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);

    // The run that was out ends. Its end cannot be recorded, and nothing
    // is submitted for it: it waits for the restart.
    h.worker_answer(answer_named);
    for (0..TestHarness.max_wait_ticks) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_prefetch_calls);
    try std.testing.expect(h.server.pending_index.entries[0].state == .ended);
    const report = marks.check("running without the log since");
    for (0..constants.metrics_interval_ticks) |_| h.tick_all();
    try report.expect_hit();

    // The restart: its end did not reach the log, so it ended with the
    // server that ran it (`no_answer`), and its failure is recorded once.
    try h.restart();
    try std.testing.expect(!h.wal.?.recovery.marker_missing);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const recovered = &h.server.pending_index.entries[0];
    try std.testing.expectEqual(op_logged, recovered.id.op);
    try std.testing.expect(recovered.recovered);
    try std.testing.expectEqual(
        pd.PendingDispatch.End{ .failed = .{ .ended = .no_answer } },
        recovered.end,
    );
    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_logged);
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
}

test "worker: a run names an operation and the server restarts: that operation is submitted" {
    // The run's end is in the log (entry 5) as it is set. A restart
    // before the operation it named commits submits that operation, with
    // the id and the data the run gave it, not `no_answer` (gap 1). The
    // worker is not run again.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const id = h.server.pending_index.entries[0].id;
    const reference = h.server.pending_index.entries[0].reference;

    // No request process to submit it to: the end waits, recorded.
    h.sidecar.disconnect();
    h.run_server_until(TestHarness.sidecar_disconnected);
    h.worker_answer(answer_named);
    for (0..TestHarness.max_wait_ticks) |_| h.tick_server();
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_prefetch_calls);
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.run_ended, entry.entry_flags);
    try std.testing.expectEqual(op_dispatched, entry.completes_op);

    const unfinished = marks.check("unfinished in the log at start, its run ended");
    try h.restart();
    try unfinished.expect_hit();
    const recovered = &h.server.pending_index.entries[0];
    try std.testing.expect(recovered.recovered);
    try std.testing.expect(recovered.end == .named);
    try std.testing.expectEqual(@intFromEnum(worker_named), recovered.end.named.operation);
    try std.testing.expectEqual(worker_dispatch_id, recovered.end.named.id);
    try std.testing.expectEqualStrings(named_data, recovered.end_data_slice());
    // The records of what follows join the run's.
    try std.testing.expectEqual(reference, recovered.reference);

    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    const handle = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(worker_named, handle.operation);
    try std.testing.expectEqual(worker_dispatch_id, handle.id);
    try std.testing.expectEqualStrings(named_data, handle.body());
    const committed = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.completion, committed.entry_flags);
    try std.testing.expectEqual(op_dispatched, committed.completes_op);
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id));
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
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
    const id_committed = h.server.pending_index.entries[0].id;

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

    // The committed dispatch's run was out when the server died: it is
    // not run again, and its failure operation commits. The dispatch
    // whose COMMIT died never runs.
    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id_committed));
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_committed);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // Workers go on being dispatched and ended, and the marker moves
    // past the number the lost entry had. A later start still does not
    // run it: the entry is not in the log any more.
    try h.run_worker_lifecycle(.none);
    try h.run_worker_lifecycle(.none);
    try std.testing.expect(h.wal.?.op > op_died + 2);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    try std.testing.expectEqual(@as(u64, 0), h.wal.?.recovery.aside_bytes);
}

test "worker: the server dies at the COMMIT of the operation a run named; it is sent again" {
    // The named operation's entry (kind 1) is in the log and its writes
    // are not in the database: set aside at the next start, where the
    // dispatch is unfinished. Its run's end is in the log (entry 5), so
    // the operation it named is submitted again and commits; the worker
    // is never run again.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const id = h.server.pending_index.entries[0].id;

    h.storage.test_die_at_commit = true;
    h.worker_answer(answer_named);
    h.run_until(TestHarness.server_died);
    // The dispatch, its run's end, and the entry that did not commit.
    try std.testing.expectEqual(op_dispatched + 3, h.wal.?.op);

    const unfinished = marks.check("unfinished in the log at start");
    try h.restart_after_death();
    try unfinished.expect_hit();
    try std.testing.expectEqual(op_dispatched + 2, h.wal.?.recovery.aside_op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expect(h.server.pending_index.entries[0].recovered);
    try std.testing.expect(h.server.pending_index.entries[0].end == .named);

    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id));
    try std.testing.expectEqual(worker_named, h.sidecar.submitted_handle_last.?.operation);
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.completion, entry.entry_flags);
    try std.testing.expectEqual(op_dispatched, entry.completes_op);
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
    try h.run_worker_lifecycle(.none);
}

test "worker: the operation a run names reads the rows as they are, and its entry resolves it" {
    // Rule 1: the worker reads, calls out and names an operation; the
    // operation's own prefetch reads the database as it is when it
    // runs, after whatever other requests changed meanwhile, and its
    // handle writes. Its commit is entry 1, which resolves the dispatch.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const id = h.server.pending_index.entries[0].id;

    // While the worker runs, a request writes the row the operation
    // reads.
    h.prepare_next_request();
    h.sidecar.write_sql = "INSERT INTO login_codes (email, code, expires_at) " ++
        "VALUES ('changed', 'c', 1);";
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.write_sql = null;

    var declarations = try Declarations.init(1);
    defer declarations.deinit();

    declarations.query(Declarations.sql, "changed");
    declarations.keys(1);
    h.sidecar.submitted_declarations = declarations.data();

    h.worker_answer(answer_named);
    try std.testing.expect(h.worker_lifecycle_settles());

    // Its first trip: the operation, the id and the data the run named.
    const prefetch = &h.sidecar.submitted_prefetch_last.?;
    try std.testing.expectEqual(worker_named, prefetch.operation);
    try std.testing.expectEqual(worker_dispatch_id, prefetch.id);
    try std.testing.expectEqualStrings(named_data, prefetch.body());
    // Its handle: the same, and the row as the other request left it.
    const handle = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(worker_named, handle.operation);
    try std.testing.expectEqual(worker_dispatch_id, handle.id);
    try std.testing.expectEqualStrings(named_data, handle.body());
    try std.testing.expectEqual(@as(u8, 1), handle.row_set_count);
    try std.testing.expect(std.mem.indexOf(u8, handle.rows(), "changed") != null);

    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.completion, entry.entry_flags);
    try std.testing.expectEqual(op_dispatched, entry.completes_op);
    try std.testing.expectEqual(@intFromEnum(worker_named), entry.operation);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_prefetch_calls);
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id));

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a run that names none is resolved by entry 3, in no pipeline slot" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const calls_before = h.sidecar.calls_processed;

    h.worker_answer(.none);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(h.pipeline_idle());
        if (h.worker_lifecycle_settled()) break;
    } else return error.TestUnexpectedResult;

    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_prefetch_calls);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_handle_calls);
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.run_named_none, entry.entry_flags);
    try std.testing.expectEqual(op_dispatched, entry.completes_op);
    try std.testing.expectEqual(@as(u8, 0), entry.write_count);
    try std.testing.expectEqual(op_dispatched + 2, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "worker: a run that finished just before its process's close was read keeps its answer" {
    // The process stored its RESULT and `done = g`, then its connection
    // closed, and the server read the close before it polled the slot
    // again. The run finished: it is taken as the poll would take it,
    // and ends as it answered, not as a run whose process went with no
    // answer. Its failure operation does not run, and nothing is
    // recorded as a failure.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    for ([_]bool{ false, true }) |named| {
        const op_dispatched = (try h.dispatch_worker()) - 1;
        const index = h.worker_in_flight_index().?;
        const process = worker_process_of(&h, index);
        const handled_before = h.sidecar.submitted_handle_calls;
        const ended = marks.check("worker failed: .");

        h.worker_answer(if (named) answer_named else .none);
        const assignment = h.server.worker_dispatch.entries[index].assignment;
        const slot = &h.server.worker_dispatch.region.?.slots[index];
        try std.testing.expectEqual(assignment, @atomicLoad(u64, &slot.header.done, .seq_cst));
        try std.testing.expect(h.server.worker_dispatch.entries[index].state == .in_flight);

        // Its process ends: the close is read by the IO alone, before
        // the server's next tick polls the slot.
        h.worker_process_close_read(process);
        try std.testing.expect(h.server.worker_dispatch.entry_of(process) == null);
        try std.testing.expect(h.server.worker_dispatch.entries[index].state == .free);
        const reclaimed = @atomicLoad(u64, &slot.header.assignment, .seq_cst);
        try std.testing.expectEqual(@as(u64, 0), reclaimed);
        try ended.expect_not_hit();

        h.run_until(submitted_settled);
        const entry = try h.wal_entry_last();
        if (named) {
            // The operation it named ran, and nothing of its failure.
            try std.testing.expectEqual(handled_before + 1, h.sidecar.submitted_handle_calls);
            try std.testing.expectEqual(wal.EntryFlags.completion, entry.entry_flags);
            try std.testing.expectEqual(@intFromEnum(worker_named), entry.operation);
        } else {
            try std.testing.expectEqual(handled_before, h.sidecar.submitted_handle_calls);
            try std.testing.expectEqual(wal.EntryFlags.run_named_none, entry.entry_flags);
        }
        try std.testing.expectEqual(op_dispatched, entry.completes_op);
        try std.testing.expect(h.failure_newest() == null);
        h.connect_workers();
        h.run_until(TestHarness.worker_lifecycle_settled);
        h.prepare_next_request();
    }
}

const Ending = enum { threw, deadline, process_closed };

test "worker: a run that threw, passed its deadline or lost its process: its failure runs once" {
    // Each submits the worker's failure operation, for the dispatched
    // id, given `{ worker, ended, data }` with the dispatched body,
    // and it commits entry 4. The run's own failure is in the failure
    // record, its text with it, and not in what the operation is given.
    // A process whose run threw or was stopped is replaced: killed, and
    // another started before it runs again. One whose connection closed
    // is killed at the close, in case it has not ended.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();

    for (std.enums.values(Ending)) |ending| {
        const op_dispatched = (try h.dispatch_worker()) - 1;
        const index = h.worker_in_flight_index().?;
        const id = h.server.worker_dispatch.entries[index].dispatch_id();
        const handled_before = h.sidecar.submitted_handle_calls;
        switch (ending) {
            .threw => {
                const failed = marks.check("worker failed: .");
                h.worker_answer(.{ .threw = "card declined: do not parse me" });
                h.run_until(submitted_settled);
                try failed.expect_hit();
            },
            .deadline => _ = try run_to_deadline(&h, index),
            .process_closed => {
                const failed = marks.check("worker failed: .");
                h.worker_process_close(worker_process_of(&h, index));
                try failed.expect_hit();
            },
        }
        h.run_until(submitted_settled);

        const ended: protocol.WorkerEnded = if (ending == .threw) .threw else .no_answer;
        try expect_failure_operation_committed(&h, worker_operation, ended, op_dispatched);
        try std.testing.expectEqual(handled_before + 1, h.sidecar.submitted_handle_calls);
        const body = h.sidecar.submitted_handle_last.?.body();
        try std.testing.expect(std.mem.indexOf(u8, body, "parse me") == null);

        const record = h.failure_newest().?;
        const cause: failure_record.Cause = switch (ending) {
            .threw => .worker_failed,
            .deadline => .worker_deadline,
            .process_closed => .worker_process_ended,
        };
        try std.testing.expectEqual(@intFromEnum(cause), record.cause);
        const kind_run = @intFromEnum(failure_record.SlotKind.worker_run);
        try std.testing.expectEqual(kind_run, record.slot_kind);
        try std.testing.expectEqual(op_dispatched, record.dispatch_op);
        try std.testing.expectEqual(@as(u32, 1), record.attempt);

        // Once: nothing more is submitted for it, and it is not run again.
        for (0..50) |_| h.tick_all();
        try std.testing.expectEqual(handled_before + 1, h.sidecar.submitted_handle_calls);
        try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id));

        switch (ending) {
            .threw => {},
            .deadline => h.worker_stopped_answer(index),
            .process_closed => h.connect_workers(),
        }
        h.run_until(TestHarness.worker_lifecycle_settled);
        const kills: usize = switch (ending) {
            .threw => 1,
            .deadline => 2,
            .process_closed => 3,
        };
        try std.testing.expectEqual(kills, h.kills().len);
        h.prepare_next_request();
    }
}

test "worker: a stopped run's late answer is not read; its process is free only when it says so" {
    // Past its deadline a run is over: its failure operation runs at
    // once, and its slot is cancelled (`cancel = g`, I8). The process is
    // not idle, and the slot not free, until it has finished with the
    // slot (`done = g`): with the RESULT it wrote before it saw the stop,
    // of which nothing is read, or with nothing. A QUERY it hands over
    // says it may still be in the function. A process that does not
    // finish within the grace is killed, asked for once (I9); one that
    // does is replaced all the same, before it runs again.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_first = (try h.dispatch_worker()) - 1;
    const index = h.worker_in_flight_index().?;
    const request_id = h.server.worker_dispatch.entries[index].request_id;
    const process = worker_process_of(&h, index);
    const killed_id = worker_kill_id(&h, process);
    _ = try run_to_deadline(&h, index);
    h.run_until(submitted_settled);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_first);

    // A QUERY it hands over is not answered, and it is waited on still.
    sidecar_harness.worker_query_write(&h, index, 0, "SELECT 1");
    for (0..50) |_| h.tick_all();
    try std.testing.expect(h.server.worker_dispatch.entries[index].state == .stopping);
    const header = &h.server.worker_dispatch.region.?.slots[index].header;
    try std.testing.expectEqual(@as(u64, 0), @atomicLoad(u64, &header.reply, .seq_cst));
    try std.testing.expect(!h.server.worker_dispatch.idle(process));

    // The next run goes to the other process, in another slot.
    h.prepare_next_request();
    _ = try h.dispatch_worker();
    const index_next = h.worker_in_flight_index().?;
    try std.testing.expect(index_next != index);
    try std.testing.expect(worker_process_of(&h, index_next) != process);
    h.worker_answer(.none);
    h.run_until(submitted_settled);
    const wal_op = h.wal.?.op;
    const handled = h.sidecar.submitted_handle_calls;

    // Within the grace the worker answers after all: its process has
    // settled, and is replaced. Nothing of the answer is read.
    const stop_tick = h.server.worker_dispatch.entries[index].stop_tick;
    try std.testing.expect(h.server.tick_count - stop_tick < constants.worker_stop_grace_ticks);
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
    const replaced = marks.check("it is replaced before it runs another");
    h.worker_answer_call(index, request_id, answer_named);
    h.run_until(TestHarness.worker_lifecycle_settled);
    try replaced.expect_hit();
    try std.testing.expectEqual(handled, h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(wal_op, h.wal.?.op);
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);
    try std.testing.expectEqual(killed_id, h.kills()[0]);

    // One that says nothing is killed past the grace, once.
    h.prepare_next_request();
    _ = try h.dispatch_worker();
    const index_second = h.worker_in_flight_index().?;
    const process_second = worker_process_of(&h, index_second);
    const killed_second = worker_kill_id(&h, process_second);
    _ = try run_to_deadline(&h, index_second);
    h.run_until(submitted_settled);
    const killed = marks.check("of its run's deadline: it is killed");
    const stop_tick_second = h.server.worker_dispatch.entries[index_second].stop_tick;
    tick_until(&h, stop_tick_second + constants.worker_stop_grace_ticks - 1);
    try std.testing.expect(h.server.worker_dispatch.entries[index_second].state == .stopping);
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);
    h.tick_all();
    try killed.expect_hit();
    try std.testing.expectEqual(@as(usize, 2), h.kills().len);
    try std.testing.expectEqual(killed_second, h.kills()[1]);
    // Its close frees the slot, and nothing asks again.
    h.worker_process_close(process_second);
    try std.testing.expect(h.server.worker_dispatch.entries[index_second].state == .free);
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(usize, 2), h.kills().len);

    // One that finishes with nothing within the grace is free at once,
    // and replaced then, not at the grace.
    h.prepare_next_request();
    _ = try h.dispatch_worker();
    const index_third = h.worker_in_flight_index().?;
    const killed_third = worker_kill_id(&h, worker_process_of(&h, index_third));
    _ = try run_to_deadline(&h, index_third);
    h.run_until(submitted_settled);
    h.worker_stopped_answer(index_third);
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(usize, 3), h.kills().len);
    try std.testing.expectEqual(killed_third, h.kills()[2]);
    for (0..constants.worker_stop_grace_ticks + 1) |_| h.tick_all();
    try std.testing.expectEqual(@as(usize, 3), h.kills().len);
}

test "worker: a restart with a dispatch unfinished: not run again, its failure operation commits" {
    // The run that was out ended with the server that started it, and
    // may have done its work. It is never run again (I2): it ends as
    // not answered, recorded, and its failure operation commits.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const live = h.server.pending_index.entries[0];
    try std.testing.expectEqual(@intFromEnum(worker_operation), live.operation);

    const unfinished = marks.check("unfinished in the log at start");
    try h.restart();
    try unfinished.expect_hit();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const recovered = &h.server.pending_index.entries[0];
    try std.testing.expect(live.id.eql(recovered.id));
    try std.testing.expectEqual(live.operation, recovered.operation);
    try std.testing.expectEqualSlices(u8, live.name_slice(), recovered.name_slice());
    try std.testing.expectEqualSlices(u8, live.args_slice(), recovered.args_slice());
    try std.testing.expect(recovered.recovered);
    try std.testing.expect(recovered.state == .ended);
    try std.testing.expectEqual(
        pd.PendingDispatch.End{ .failed = .{ .ended = .no_answer } },
        recovered.end,
    );
    const record = h.failure_newest().?;
    try std.testing.expectEqual(
        @intFromEnum(failure_record.Cause.worker_server_restarted),
        record.cause,
    );
    try std.testing.expectEqual(op_dispatched, record.dispatch_op);

    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(live.id));
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_dispatched);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

/// How the operation a run named fails.
const NamedFailure = enum {
    throws,
    answer_refused,
    query_fails,
    write_fails,
    sidecar_closes,
    time_limit,
};

/// The row the write of `NamedFailure.write_fails` cannot insert.
const row_taken = "INSERT INTO login_codes (email, code, expires_at) VALUES ('t', 'x', 1);";

/// The run in flight names `worker_named`, which fails as `failure`
/// says; the failure operation after it does not.
fn named_fail(h: *TestHarness, failure: NamedFailure) !void {
    var declarations = try Declarations.init(1);
    defer declarations.deinit();

    switch (failure) {
        .throws => h.sidecar.submitted_fails = true,
        .answer_refused => h.sidecar.handle_result_cut_short = true,
        .query_fails => {
            declarations.query("SELECT email FROM no_such_table WHERE email = ?1", "a");
            declarations.keys(1);
            h.sidecar.submitted_declarations = declarations.data();
        },
        .write_fails => {
            try std.testing.expect(h.storage.execute(row_taken, .{}));
            h.sidecar.write_sql = row_taken;
        },
        .sidecar_closes, .time_limit => h.sidecar.submitted_silent = true,
    }
    // The named operation's CALL that fails is answered (or, silent,
    // received); then what failed it is undone, for the failure
    // operation, whose CALLs come a server tick later at the soonest.
    const prefetched = h.sidecar.submitted_prefetch_calls + 1;
    const handled = h.sidecar.submitted_handle_calls + 1;
    h.worker_answer(answer_named);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        const reached = if (failure == .query_fails)
            h.sidecar.submitted_prefetch_calls == prefetched
        else
            h.sidecar.submitted_handle_calls == handled;
        if (reached) break;
    } else return error.TestUnexpectedResult;
    h.sidecar.submitted_fails = false;
    h.sidecar.handle_result_cut_short = false;
    h.sidecar.submitted_declarations = null;
    h.sidecar.write_sql = null;
    h.sidecar.submitted_silent = false;

    switch (failure) {
        .throws, .query_fails, .write_fails => {},
        // Its process is given up on: for an answer that breaks the
        // protocol, or one that does not come in time.
        .answer_refused, .time_limit => {
            const ticks = constants.sidecar_response_timeout_ticks + TestHarness.max_wait_ticks;
            for (0..ticks) |_| {
                if (!h.server.sidecar_channels[0].ready) break;
                h.tick_server();
            } else return error.TestUnexpectedResult;
            h.sidecar_replace_closed();
        },
        .sidecar_closes => {
            h.sidecar.disconnect();
            h.run_server_until(TestHarness.sidecar_disconnected);
            h.sidecar_restart_as_new_process(&h.sidecar);
            h.connect_sidecar();
        },
    }
}

test "worker: the operation a run named is refused; its failure operation commits, with named" {
    // The run's effect happened (the card was charged) and recording it
    // was refused: the failure operation is told so, and is given what
    // the run named (gap 2): the operation, its id and its data.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(16, false);
    h.connect_sidecar();
    h.connect_http();

    const refusals = [_]NamedFailure{ .throws, .answer_refused, .query_fails, .write_fails };
    for (refusals) |failure| {
        const op_dispatched = (try h.dispatch_worker()) - 1;
        const prefetched_before = h.sidecar.submitted_prefetch_calls;
        const failures_before = failures_counted(&h);
        const not_committed = marks.check("did not commit: its failure action");
        try named_fail(&h, failure);
        try std.testing.expect(h.worker_lifecycle_settles());
        try not_committed.expect_hit();

        try expect_failure_operation_committed(
            &h,
            worker_operation,
            .operation_failed,
            op_dispatched,
        );
        try std.testing.expectEqual(prefetched_before + 2, h.sidecar.submitted_prefetch_calls);
        // The named operation's failure is counted and recorded, as
        // the dispatch's first submission; the failure operation's
        // commit adds nothing.
        try std.testing.expectEqual(
            submitted_failures(failures_before) + 1,
            submitted_failures(failures_counted(&h)),
        );
        const record = h.failure_newest().?;
        const kind_submitted = @intFromEnum(failure_record.SlotKind.submitted);
        try std.testing.expectEqual(kind_submitted, record.slot_kind);
        try std.testing.expectEqual(@intFromEnum(worker_named), record.operation);
        try std.testing.expectEqual(op_dispatched, record.dispatch_op);
        try std.testing.expectEqual(@as(u32, 1), record.attempt);

        if (failure == .write_fails) {
            try std.testing.expect(h.storage.execute("DELETE FROM login_codes;", .{}));
        }
        h.prepare_next_request();
    }
}

test "worker: the operation a run named is lost; it is sent again and commits" {
    // Its request process closed, or the time limit passed: not its
    // doing (one process runs many operations). The operation is sent
    // again, and commits once: no `operation_failed` for a charge that
    // was made (the owner, 2026-12-23).
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    for ([_]NamedFailure{ .sidecar_closes, .time_limit }) |failure| {
        const op_dispatched = (try h.dispatch_worker()) - 1;
        const handled_before = h.sidecar.submitted_handle_calls;
        const lost = marks.check("was lost (");
        try named_fail(&h, failure);
        try std.testing.expect(h.worker_lifecycle_settles());
        try lost.expect_hit();
        // Twice the named operation, never the failure operation.
        try std.testing.expectEqual(handled_before + 2, h.sidecar.submitted_handle_calls);
        try std.testing.expectEqual(worker_named, h.sidecar.submitted_handle_last.?.operation);
        const entry = try h.wal_entry_last();
        try std.testing.expectEqual(wal.EntryFlags.completion, entry.entry_flags);
        try std.testing.expectEqual(op_dispatched, entry.completes_op);
        h.prepare_next_request();
    }
}

test "worker: the operation a run named is lost twice: operation_failed, with named" {
    // The second loss of the same dispatch is taken for its own doing:
    // the run ends `operation_failed`, what it named kept, and the
    // failure operation is submitted with it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const handled_before = h.sidecar.submitted_handle_calls;
    h.sidecar.submitted_silent = true;
    h.worker_answer(answer_named);
    for (0..constants.submitted_lost_max) |loss| {
        // Its CALL, sent at once to the process that replaced the last.
        const handled = handled_before + loss + 1;
        for (0..TestHarness.max_wait_ticks) |_| {
            if (h.sidecar.submitted_handle_calls == handled) break;
            h.tick_all();
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(worker_named, h.sidecar.submitted_handle_last.?.operation);
        if (loss + 1 == constants.submitted_lost_max) h.sidecar.submitted_silent = false;
        h.sidecar_replace();
    }
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(
        handled_before + constants.submitted_lost_max + 1,
        h.sidecar.submitted_handle_calls,
    );
    try expect_failure_operation_committed(&h, worker_operation, .operation_failed, op_dispatched);
}

test "worker: the failure operation is refused: held, not dead; new code or a restart sends it" {
    // A failure operation that does not commit is the one place a
    // failure could be lost for good. It is held (the owner,
    // 2026-12-23): nothing more is sent for it while the request
    // process runs the same code; one with other code (a deploy, a
    // `dev` edit) releases it, and so does a restart. Then it commits,
    // once. No entry 2 is written.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    h.sidecar.submitted_fails = true;

    // A run that threw: its failure operation throws too.
    const op_threw = (try h.dispatch_worker()) - 1;
    const held = marks.check("dispatch held: worker");
    h.worker_answer(.{ .threw = "declined" });
    h.run_until(dispatch_held);
    try held.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(
        worker_failure_operation,
        h.sidecar.submitted_handle_last.?.operation,
    );
    // Nothing more is sent, and its process's replacement runs the same
    // code: still held.
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    h.sidecar.submitted_fails = false;
    h.sidecar_replace();
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try std.testing.expect(h.server.pending_index.entries[0].held);
    const report = marks.check("worker dispatches held");
    for (0..constants.metrics_interval_ticks) |_| h.tick_all();
    try report.expect_hit();

    // Other code pairs: released, sent, committed once.
    const released = marks.check("dispatch released");
    h.sidecar.handlers_fingerprint +%= 1;
    h.sidecar_replace();
    try std.testing.expect(h.worker_lifecycle_settles());
    try released.expect_hit();
    try std.testing.expectEqual(@as(u32, 2), h.sidecar.submitted_handle_calls);
    try expect_failure_operation_committed(&h, worker_operation, .threw, op_threw);
    try std.testing.expectEqual(@as(u32, 1), h.failure_newest().?.attempt);

    // A run that named: its operation, then its failure operation, are
    // refused; held. A restart releases it, and the failure operation
    // is given what the run named, from the log.
    h.prepare_next_request();
    const op_named = (try h.dispatch_worker()) - 1;
    h.sidecar.submitted_fails = true;
    const held_named = marks.check("dispatch held: worker");
    h.worker_answer(answer_named);
    h.run_until(dispatch_held);
    try held_named.expect_hit();
    try std.testing.expectEqual(@as(u32, 4), h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(@as(u32, 2), h.failure_newest().?.attempt);
    h.sidecar.submitted_fails = false;
    try h.restart();
    const recovered = &h.server.pending_index.entries[0];
    try std.testing.expect(!recovered.held);
    try std.testing.expect(recovered.end.failed.named != null);
    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    try expect_failure_operation_committed(&h, worker_operation, .operation_failed, op_named);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

fn dispatch_held(h: *TestHarness) bool {
    for (h.server.pending_index.entries[0..h.server.pending_index.len]) |*dispatch| {
        if (dispatch.held) return true;
    }
    return false;
}

test "worker: the failure operation is lost twice: held, and no third CALL" {
    // Its request process closes under it twice: the second loss is
    // taken for its own doing (a failure operation that kills its
    // process), and nothing more is sent until other code pairs.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_threw = (try h.dispatch_worker()) - 1;
    const handled_before = h.sidecar.submitted_handle_calls;
    h.sidecar.submitted_silent = true;
    const held = marks.check("dispatch held: worker");
    h.worker_answer(.{ .threw = "declined" });
    for (0..constants.submitted_lost_max) |loss| {
        // Its CALL, sent at once to the process that replaced the last.
        const handled = handled_before + loss + 1;
        for (0..TestHarness.max_wait_ticks) |_| {
            if (h.sidecar.submitted_handle_calls == handled) break;
            h.tick_all();
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(
            worker_failure_operation,
            h.sidecar.submitted_handle_last.?.operation,
        );
        h.sidecar_replace();
    }
    h.sidecar.submitted_silent = false;
    for (0..TestHarness.max_wait_ticks) |_| h.tick_all();
    try std.testing.expect(dispatch_held(&h));
    try held.expect_hit();
    try std.testing.expectEqual(
        handled_before + constants.submitted_lost_max,
        h.sidecar.submitted_handle_calls,
    );

    h.sidecar.handlers_fingerprint +%= 1;
    h.sidecar_replace();
    try std.testing.expect(h.worker_lifecycle_settles());
    try expect_failure_operation_committed(&h, worker_operation, .threw, op_threw);
}

/// Where the request process dies under a failure operation: its first
/// CALL out, or its handle's.
const FailureOperationStage = enum { route_prefetch_pending, handle_pending };

test "worker: the request process dies under the failure operation: sent again, recorded once" {
    // On main the dispatch ended dead (entry 2), and the failure was
    // never recorded. The process's close is not the failure
    // operation's doing: it is sent to the next process, and commits
    // once, one row and one entry 4.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    for (std.enums.values(FailureOperationStage)) |stage| {
        const op_threw = (try h.dispatch_worker()) - 1;
        const handled_before = h.sidecar.submitted_handle_calls;
        switch (stage) {
            .route_prefetch_pending => {
                h.worker_answer(.{ .threw = "declined" });
                h.run_server_until(submitted_prefetch_out);
            },
            .handle_pending => {
                h.sidecar.submitted_silent = true;
                h.worker_answer(.{ .threw = "declined" });
                for (0..TestHarness.max_wait_ticks) |_| {
                    h.tick_all();
                    if (h.sidecar.submitted_handle_calls == handled_before + 1) break;
                } else return error.TestUnexpectedResult;
                h.sidecar.submitted_silent = false;
            },
        }
        const lost = marks.check("was lost (");
        h.sidecar_replace();
        try std.testing.expect(std.mem.indexOf(u8, lost.message(), "sidecar_closed") != null);
        try lost.expect_hit();
        try std.testing.expect(h.worker_lifecycle_settles());
        try expect_failure_operation_committed(&h, worker_operation, .threw, op_threw);
        h.prepare_next_request();
    }
}

fn submitted_prefetch_out(h: *TestHarness) bool {
    for (h.server.pipeline_slots) |*slot| {
        if (slot.kind == .submitted and slot.stage == .route_prefetch_pending) return true;
    }
    return false;
}

test "worker: named data that is not JSON fails the run, as a violation; nothing is held" {
    // Its bytes would be pasted into the failure operation's body: one
    // no handler could parse, and a dispatch held for good. The SDK
    // writes them with JSON.stringify, so only a broken sidecar sends
    // them (gap 1, part C).
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const refused = marks.check("worker failed: .");
    h.worker_answer(.{ .named = .{
        .operation = worker_named,
        .id = worker_dispatch_id,
        .data = "{\"charge_id\":ch_1}",
    } });
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expect(std.mem.indexOf(u8, refused.message(), "not JSON") != null);
    try refused.expect_hit();
    try expect_failure_operation_committed(&h, worker_operation, .threw, op_dispatched);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
}

test "worker: a handle that dispatches a body that is not JSON is refused, nothing applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_before = h.wal.?.op;
    const refused = marks.check("with a body that is not JSON");
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_args_override = &worker_dispatch_id_bytes ++ "{amount:1}";
    defer h.sidecar.dispatch_args_override = null;

    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    h.sidecar.dispatch_worker_name = null;
    try refused.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

/// `worker_dispatch_id` as the 16 bytes that begin a dispatch's args.
const worker_dispatch_id_bytes = sidecar_harness.worker_dispatch_args[0..16].*;

/// A RESULT whose operation value is none of the project's.
const result_unknown_operation = "\x00\xff\xff" ++ ("\x00" ** 16) ++ "{}";

test "worker: a RESULT naming what the worker may not, or that is no RESULT, fails the run" {
    // I6: an operation the worker's source does not name, whether a
    // project's or no value of one, is refused; so is a payload that
    // does not parse. The run failed: `threw`, cause `answer_violation`.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();

    const answers = [_]WorkerAnswer{
        .{ .named = .{
            .operation = worker_failure_operation,
            .id = worker_dispatch_id,
            .data = named_data,
        } },
        .{ .raw = result_unknown_operation },
        .{ .raw = "\x00\x00" }, // cut short in the operation
        .{ .raw = "\x00\x00\x00{}" }, // none, with bytes after
        .{ .raw = "\x02" }, // route_declined: never a worker's
    };
    for (answers, 1..) |answer, runs| {
        const op_dispatched = (try h.dispatch_worker()) - 1;
        const failed = marks.check("worker failed: .");
        h.worker_answer(answer);
        try std.testing.expect(h.worker_lifecycle_settles());
        try failed.expect_hit();

        const record = h.failure_newest().?;
        const violation = @intFromEnum(failure_record.Cause.answer_violation);
        try std.testing.expectEqual(violation, record.cause);
        const kind_run = @intFromEnum(failure_record.SlotKind.worker_run);
        try std.testing.expectEqual(kind_run, record.slot_kind);
        try std.testing.expectEqual(op_dispatched, record.dispatch_op);
        try expect_failure_operation_committed(&h, worker_operation, .threw, op_dispatched);
        // Only the failure operation was submitted.
        try std.testing.expectEqual(runs, h.sidecar.submitted_prefetch_calls);
        h.prepare_next_request();
    }
}

test "worker: a protocol 15 RESULT fails its run; nothing of it is read as data" {
    // Protocol 15's success: the flag and the worker's JSON. Read as
    // protocol 16, its first two bytes are an operation value, which
    // names no operation.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;

    h.worker_answer(.{ .raw = "\x00" ++ named_data });
    try std.testing.expect(h.worker_lifecycle_settles());
    const record = h.failure_newest().?;
    try std.testing.expectEqual(
        @intFromEnum(failure_record.Cause.answer_violation),
        record.cause,
    );
    try expect_failure_operation_committed(&h, worker_operation, .threw, op_dispatched);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_prefetch_calls);
    const body = h.sidecar.submitted_prefetch_last.?.body();
    try std.testing.expect(std.mem.indexOf(u8, body, "ch_1") == null);
}

test "worker: two workers with one failure operation: each failure names its own worker" {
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
    const op_dispatched = h.wal.?.op - 1;
    h.run_until(TestHarness.two_workers_in_flight);

    var workers_seen: [2]App.Operation = undefined;
    for (&workers_seen, 1..) |*seen, handled| {
        const index = h.worker_unanswered_index().?;
        const id = h.server.worker_dispatch.entries[index].dispatch_id();
        const worker: App.Operation = @enumFromInt(h.server.pending_index.find(id).?.operation);
        seen.* = worker;
        h.worker_answer(.{ .threw = "no" });
        for (0..TestHarness.max_wait_ticks) |_| {
            h.tick_all();
            if (h.sidecar.submitted_handle_calls == handled and h.pipeline_idle()) break;
        } else return error.TestUnexpectedResult;
        try expect_failure_operation_committed(&h, worker, .threw, op_dispatched);
        try std.testing.expectEqual(id.index, (try h.wal_entry_last()).completes_index);
    }
    try std.testing.expect(workers_seen[0] != workers_seen[1]);
    for (workers_seen) |worker| {
        try std.testing.expectEqual(worker_failure_operation, App.worker_failure(worker));
    }
    try std.testing.expect(h.worker_lifecycle_settles());
}

test "worker: an operation with a route renders for a request, and not when a run submits it" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    // By request: routed, with a visitor.
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try std.testing.expect(h.sidecar.route_seen != null);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_handle_calls);
    h.prepare_next_request();

    // Submitted: no route and no visitor (the simulated sidecar asserts
    // both), and no page.
    const data = "{\"id\":\"aabbccdd11223344aabbccdd11223399\",\"name\":\"W\",\"price_cents\":1}";
    const answer_routed: WorkerAnswer = .{ .named = .{
        .operation = worker_named_routed,
        .id = 0x99,
        .data = data,
    } };
    _ = try h.dispatch_worker();
    h.worker_answer(answer_routed);
    try std.testing.expect(h.worker_lifecycle_settles());
    const seen = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(worker_named_routed, seen.operation);
    try std.testing.expectEqual(@as(u128, 0x99), seen.id);
    try std.testing.expectEqualStrings(data, seen.body());
    try std.testing.expectEqual(wal.EntryFlags.completion, (try h.wal_entry_last()).entry_flags);

    // A page from it is refused: it has no browser. The operation did
    // not commit, and the failure operation runs in its place.
    h.prepare_next_request();
    const op_paged = (try h.dispatch_worker()) - 1;
    h.sidecar.submitted_page = "<p>nobody</p>";
    const refused = marks.check("and has no browser (a submitted action or a cron)");
    h.worker_answer(answer_routed);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        if (!h.server.sidecar_channels[0].ready) break;
    } else return error.TestUnexpectedResult;
    try refused.expect_hit();
    h.sidecar.submitted_page = "";
    h.sidecar_replace_closed();
    try std.testing.expect(h.worker_lifecycle_settles());
    // Given what the run named (gap 2).
    const seen_failure = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(worker_failure_operation, seen_failure.operation);
    var buf: [protocol.worker_failure_body_max]u8 = undefined;
    try std.testing.expectEqualStrings(failure_body_named_expected(
        &buf,
        worker_operation,
        .operation_failed,
        .{ .operation = worker_named_routed, .id = 0x99, .data = data },
    ), seen_failure.body());
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.completion_failure, entry.entry_flags);
    try std.testing.expectEqual(op_paged, entry.completes_op);
}

test "worker: an operation a run submitted dispatches: logged with it, in the place it frees" {
    // Its dispatch is in its entry, as durable as a handler's. Recovery
    // resolves the dispatch the entry ends and then adds the ones it
    // makes, so with the table full the one freed is the one taken.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    h.run_until(TestHarness.worker_in_flight);

    h.sidecar.submitted_dispatch_name = worker_name_second;
    h.worker_answer(answer_named);
    h.run_until(TestHarness.one_submitted_handled);
    const op_submitted = h.wal.?.op - 1;
    const entry = try h.wal_entry_last();
    try std.testing.expectEqual(wal.EntryFlags.completion, entry.entry_flags);
    try std.testing.expectEqual(@as(u8, 1), entry.dispatch_count);

    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    const made = h.server.pending_index.find(.{ .op = op_submitted, .index = 0 }).?;
    try std.testing.expectEqualStrings(worker_name_second, made.name_slice());

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    try std.testing.expect(
        h.server.pending_index.find(.{ .op = op_submitted, .index = 0 }) != null,
    );
}

test "worker: an operation a run named that dispatches two is refused; its failure follows" {
    // An operation submitted for a dispatch takes that dispatch's place
    // in the pending index, and has no other: it dispatches at most one
    // worker (`submitted_dispatches_max`). An answer with two breaks a
    // limit the SDK refuses at the call: a violation. The named
    // operation does not commit, and the run ends operation_failed.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const id: pd.DispatchId = .{ .op = op_dispatched, .index = 0 };

    h.sidecar.submitted_fan_out = 2;
    const refused = marks.check("submitted for a worker's dispatch, dispatches {d} workers");
    h.worker_answer(answer_named);
    h.run_until(TestHarness.primary_closed);
    try refused.expect_hit();
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    // Its end named, then failed for good: two entries 5.
    try std.testing.expectEqual(op_dispatched + 3, h.wal.?.op);
    const pending = h.server.pending_index.find(id).?;
    try std.testing.expect(pending.end == .failed);
    try std.testing.expectEqual(
        protocol.WorkerEnded.operation_failed,
        pending.end.failed.ended,
    );
    try std.testing.expect(!pending.held);

    // Its failure operation, from a process with a handle that keeps
    // to the limit, commits once, given what the run named.
    h.sidecar.submitted_fan_out = 0;
    h.sidecar_replace_closed();
    try std.testing.expect(h.worker_lifecycle_settles());
    try expect_failure_operation_committed(&h, worker_operation, .operation_failed, op_dispatched);
}

test "worker: sixteen dispatches whose operations each dispatch: none waits for room" {
    // Liveness. With the sixteen places of those in flight taken, an
    // operation submitted for one of them that dispatches one takes the
    // place it frees, and commits; one that dispatches two is refused,
    // and never waits for a place only another dispatch's end could
    // free: with every operation submitted for the sixteen dispatching
    // two, all sixteen waited so forever.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    try std.testing.expectEqual(constants.in_flight_workers_max, pending_max);
    const op_full = h.wal.?.op;

    // A chain: each of the sixteen operations commits with the one it
    // dispatches, in the place its dispatch gave up.
    h.sidecar.submitted_fan_out = 1;
    try runs_answer_until(&h, .named, dispatched_after, op_full);
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);

    // A fan-out: each operation the sixteen name dispatches two, and is
    // refused; each failure operation dispatches two, and is held. None
    // waits.
    h.sidecar.submitted_fan_out = 2;
    const held = marks.check("dispatch held: worker");
    try runs_answer_until(&h, .named, all_held, 0);
    try held.expect_hit();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    // One operation at a time holds the mutation turn, so each of the
    // thirty-two refused ended a request process of its own.
    try std.testing.expectEqual(2 * @as(usize, pending_max), h.kills().len);

    // New code releases them: their failure operations commit.
    h.sidecar.submitted_fan_out = 0;
    h.sidecar.handlers_fingerprint +%= 1;
    request_process_replace(&h);
    try std.testing.expect(h.worker_lifecycle_settles());
}

test "worker: held dispatches released past the places in flight: each failure still commits" {
    // Sixteen held have places of their own; sixteen more in flight
    // fill the rest. Released, all thirty-two count against the
    // sixteen. A handle that resolves none is refused for room until
    // enough resolve; an operation submitted for one of them, which
    // takes the place it resolves, is never refused for room: each
    // failure operation, dispatching one, commits.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    // Sixteen runs that threw, whose failure operations throw: held.
    h.sidecar.submitted_fails = true;
    try fill_pending_index(&h);
    const held = marks.check("dispatch held: worker");
    try runs_answer_until(&h, .threw, all_held, 0);
    try held.expect_hit();
    h.sidecar.submitted_fails = false;
    try std.testing.expectEqual(constants.held_max, h.server.pending_index.held_count());

    // Sixteen more, in the places of those in flight.
    try fill_pending_index_more(&h);
    try std.testing.expectEqual(
        constants.pending_dispatches_max,
        h.server.pending_index.len,
    );

    // New code: the sixteen held are released, and the index holds
    // thirty-two that are not held. Each failure operation dispatches
    // one, in its own dispatch's place, and commits, while none of the
    // sixteen in flight has ended to free a place.
    var held_ids: [constants.held_max]pd.DispatchId = undefined;
    var held_count: u8 = 0;
    for (h.server.pending_index.entries[0..h.server.pending_index.len]) |*pending| {
        if (!pending.held) continue;
        held_ids[held_count] = pending.id;
        held_count += 1;
    }
    try std.testing.expectEqual(constants.held_max, held_count);
    h.sidecar.submitted_fan_out = 1;
    h.sidecar.handlers_fingerprint +%= 1;
    const released = marks.check("dispatch released");
    request_process_replace(&h);
    try released.expect_hit();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.held_count());
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(h.server.pending_index.len <= constants.pending_dispatches_max);
        const resolved = for (held_ids) |id| {
            if (h.server.pending_index.find(id) != null) break false;
        } else true;
        if (resolved) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(
        constants.pending_dispatches_max,
        h.server.pending_index.len,
    );
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.held_count());

    // Past the sixteen: a request that dispatches is refused for room,
    // nothing applied.
    h.sidecar.dispatch_worker_name = worker_name;
    const no_room = marks.check("handle RESULT refused: .{s} dispatches");
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try no_room.expect_hit();
    try resp.expect_failure(.nothing_applied);
    h.sidecar.dispatch_worker_name = null;
    h.prepare_next_request();

    // Every one resolves.
    h.sidecar.submitted_fan_out = 0;
    try runs_answer_until(&h, .named, lifecycle_settled, 0);
}

/// Sixteen dispatches more, on top of those the index holds: the
/// sixteen places of those in flight when sixteen are held.
fn fill_pending_index_more(h: *TestHarness) !void {
    const before = h.server.pending_index.len;
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name_second;
    for (0..constants.in_flight_workers_max / 2) |_| {
        h.inject_post();
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try resp.expect_ok();
        h.prepare_next_request();
    }
    h.sidecar.dispatch_worker_name = null;
    h.sidecar.dispatch_worker_name_second = null;
    try std.testing.expectEqual(
        before + constants.in_flight_workers_max,
        h.server.pending_index.len,
    );
}

const RunAnswer = enum { named, threw };

/// Each worker run the server gives out is answered as `answer` says
/// (`named`: the first operation its worker may name), and a request
/// process whose connection was closed (a violation) is replaced,
/// until `done(h, context)`.
fn runs_answer_until(
    h: *TestHarness,
    answer: RunAnswer,
    done: *const fn (*TestHarness, u64) bool,
    context: u64,
) !void {
    const ticks_max = 64 * TestHarness.max_wait_ticks;
    for (0..ticks_max) |_| {
        if (done(h, context)) return;
        try std.testing.expect(h.server.pending_index.len <= constants.pending_dispatches_max);
        if (!h.server.sidecar_any_ready()) request_process_replace(h);
        h.connect_workers();
        // More runs than the harness keeps a record of.
        h.worker_calls_forget();
        if (h.worker_unanswered_index()) |index| {
            const entry = &h.server.worker_dispatch.entries[index];
            const pending = h.server.pending_index.find(entry.dispatch_id()).?;
            const worker: App.Operation = @enumFromInt(pending.operation);
            h.worker_answer(switch (answer) {
                .named => .{ .named = .{
                    .operation = App.worker_operations[@intFromEnum(worker)][0],
                    .id = worker_dispatch_id,
                    .data = named_data,
                } },
                .threw => .{ .threw = "declined" },
            });
        }
        h.tick_all();
    }
    return error.TestUnexpectedResult;
}

fn lifecycle_settled(h: *TestHarness, _: u64) bool {
    return h.worker_lifecycle_settled();
}

/// The request process ends, or its connection was closed, and its
/// supervisor starts another.
fn request_process_replace(h: *TestHarness) void {
    if (h.io.clients[h.sidecar.slot].connected) {
        h.sidecar.disconnect();
    } else {
        h.sidecar.enabled = false;
    }
    h.run_server_until(request_process_gone);
    h.sidecar_restart_as_new_process(&h.sidecar);
    h.connect_sidecar();
}

fn request_process_gone(h: *TestHarness) bool {
    if (h.server.sidecar_any_ready()) return false;
    const fd = h.io.clients[h.sidecar.slot].fd;
    for (&h.server.sidecar_bus.connections) |*connection| {
        if (connection.state != .closed and connection.fd == fd) return false;
    }
    return true;
}

/// Every dispatch recorded by the entry `op_last` or before is
/// resolved. (A chain goes on: a pipeline slot may be busy.)
fn dispatched_after(h: *TestHarness, op_last: u64) bool {
    const index = &h.server.pending_index;
    for (index.entries[0..index.len]) |*pending| {
        if (pending.id.op <= op_last) return false;
    }
    return true;
}

/// Every unresolved dispatch is held, and no pipeline slot is busy.
fn all_held(h: *TestHarness, _: u64) bool {
    const index = &h.server.pending_index;
    return index.len > 0 and index.held_count() == index.len and h.pipeline_idle();
}

test "worker: with no worker process idle a dispatch waits; its deadline counts from its send" {
    // One run per process (I7). The two processes run two; a third
    // dispatch stays pending, and its timeout starts when it is sent.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.dispatch_worker_name_second = null;
    h.prepare_next_request();
    // Not `dispatch_worker`: it expects its dispatch to be the only
    // one pending, and here two already are.
    h.inject_post();
    const resp_third = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_third.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    try std.testing.expectEqual(@as(u8, 3), h.server.pending_index.len);
    h.run_until(TestHarness.two_workers_in_flight);

    const waiting = for (h.server.pending_index.entries[0..3]) |*dispatch| {
        if (dispatch.state == .pending) break dispatch.id;
    } else return error.TestUnexpectedResult;
    for (0..100) |_| h.tick_all();
    try std.testing.expect(h.server.pending_index.find(waiting).?.state == .pending);
    try std.testing.expectEqual(@as(u8, 0), h.worker_calls_of(waiting));
    try std.testing.expect(h.two_workers_in_flight());

    // A process comes free: the dispatch is sent to it.
    const sent_after = h.server.tick_count;
    h.worker_answer(.none);
    const index = found: for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        for (&h.server.worker_dispatch.entries, 0..) |*sent, sent_index| {
            if (sent.state == .in_flight and sent.dispatch_id().eql(waiting)) {
                break :found @as(u8, @intCast(sent_index));
            }
        }
    } else return error.TestUnexpectedResult;
    const entry = &h.server.worker_dispatch.entries[index];
    try std.testing.expect(entry.dispatched_tick > sent_after);
    try std.testing.expectEqual(App.worker_timeout_ticks(worker_operation), entry.timeout_ticks);
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(waiting));

    // The other run answers; the waiting one ends at its own deadline.
    for (&h.server.worker_dispatch.entries, 0..) |*other, other_index| {
        if (other.state != .in_flight or other_index == index) continue;
        h.worker_answer_call(@intCast(other_index), other.request_id, .none);
    }
    _ = try run_to_deadline(&h, index);
    h.run_until(submitted_settled);
    h.worker_stopped_answer(index);
    try std.testing.expect(h.worker_lifecycle_settles());
}

test "mutation turn: an operation a run submitted waits for the mutation in flight" {
    // A submitted operation writes, so it must not land between another
    // mutation's rows and its writes: it waits for the turn, and takes
    // no slot while it waits.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();
    h.prepare_next_request();

    // A mutation goes out and is not answered; meanwhile the run ends,
    // naming an operation.
    h.io.inject_put(
        TestHarness.http_slot,
        "/products/aabbccdd11223344aabbccdd11223344",
        "{\"name\":\"A\"}",
    );
    h.run_server_until(one_slot_handle_pending);
    h.worker_answer(answer_named);
    run_server_ticks(&h, 20);
    try std.testing.expect(!h.submitted_in_slot());
    try std.testing.expectEqual(@as(u32, 1), slots_in_stage(&h, .handle_pending));
    const first = &h.server.pipeline_slots[h.server.mutation_turn.?];
    try std.testing.expect(first.kind != .submitted);

    // The sidecar answers. The submitted operation's first CALL goes
    // out once the mutation has committed and given the turn up.
    h.sidecar.tick();
    h.run_server_until(submitted_has_the_turn);
    try std.testing.expectEqual(@as(u32, 0), slots_in_stage(&h, .handle_pending));
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.submitted_handle_calls);

    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try std.testing.expect(h.server.mutation_turn == null);
}

fn submitted_has_the_turn(h: *TestHarness) bool {
    const holder = h.server.mutation_turn orelse return false;
    const slot = &h.server.pipeline_slots[holder];
    return slot.stage == .route_prefetch_pending and slot.kind == .submitted;
}

test "worker: one that asks one query more than it has fails, as one that threw" {
    // The query past the most is answered as one that could not run,
    // and the run ends, failed (`worker_queries_too_many`). Its process
    // is still in the run's function, which may catch that and go on,
    // so the run is stopped as at a deadline (`cancel = g`): the process
    // is not idle until it finishes with its slot (and is then
    // replaced), and is killed if it does not within the grace.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();

    for ([_]bool{ true, false }, 0..) |settles, kills_before| {
        const op_dispatched = (try h.dispatch_worker()) - 1;
        const index = h.worker_in_flight_index().?;
        const process = worker_process_of(&h, index);
        const killed_id = worker_kill_id(&h, process);
        const handled_before = h.sidecar.submitted_handle_calls;

        for (0..constants.worker_queries_max) |query_id| {
            try std.testing.expect(worker_query(&h, @intCast(query_id), "SELECT 1"));
            try std.testing.expect(h.worker_in_flight());
        }
        try std.testing.expectEqual(handled_before, h.sidecar.submitted_handle_calls);

        // One more: not run, and the run has failed, and is stopped.
        const failed = marks.check("worker failed: .");
        try std.testing.expect(!worker_query(&h, constants.worker_queries_max, "SELECT 1"));
        try failed.expect_hit();
        const entry = &h.server.worker_dispatch.entries[index];
        try std.testing.expect(entry.state == .stopping);
        try std.testing.expect(h.worker_slot_cancelled(index));
        h.run_until(submitted_settled);
        try std.testing.expectEqual(handled_before + 1, h.sidecar.submitted_handle_calls);
        try expect_failure_operation_committed(&h, worker_operation, .threw, op_dispatched);
        const cause = @intFromEnum(failure_record.Cause.worker_queries_too_many);
        try std.testing.expectEqual(cause, h.failure_newest().?.cause);

        // Its process is in the function still: not idle, not killed.
        for (0..50) |_| h.tick_all();
        try std.testing.expect(entry.state == .stopping);
        try std.testing.expect(!h.server.worker_dispatch.idle(process));
        try std.testing.expectEqual(kills_before, h.kills().len);

        if (settles) {
            h.worker_stopped_answer(index);
            try std.testing.expect(h.worker_lifecycle_settles());
        } else {
            const killed = marks.check("of its run's deadline: it is killed");
            tick_until(&h, entry.stop_tick + constants.worker_stop_grace_ticks - 1);
            try std.testing.expect(entry.state == .stopping);
            try std.testing.expectEqual(kills_before, h.kills().len);
            h.tick_all();
            try killed.expect_hit();
            h.worker_process_close(process);
            try std.testing.expect(entry.state == .free);
        }
        // Either way its process is killed, once, and another started.
        try std.testing.expectEqual(kills_before + 1, h.kills().len);
        try std.testing.expectEqual(killed_id, h.kills()[kills_before]);
        try std.testing.expectEqual(handled_before + 1, h.sidecar.submitted_handle_calls);
        h.prepare_next_request();
    }
}

/// A named RESULT whose data is one byte over `worker_result_max`.
const result_data_over = [_]u8{0} ++
    std.mem.toBytes(std.mem.nativeToBig(protocol.OperationValue, @intFromEnum(worker_named))) ++
    std.mem.toBytes(std.mem.nativeToLittle(u128, worker_dispatch_id)) ++
    ("x" ** (constants.worker_result_max + 1));

test "worker: named data of exactly the size limit is given whole; one byte over fails the run" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    _ = try h.dispatch_worker();

    // JSON (a string) of exactly the most bytes.
    const data = "\"" ++ ("x" ** (constants.worker_result_max - 2)) ++ "\"";
    comptime assert(data.len == constants.worker_result_max);
    h.worker_answer(.{ .named = .{
        .operation = worker_named,
        .id = worker_dispatch_id,
        .data = data,
    } });
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqualStrings(data, h.sidecar.submitted_handle_last.?.body());

    // Not cut to the limit and handed over: half a document.
    h.prepare_next_request();
    const op_over = (try h.dispatch_worker()) - 1;
    h.worker_answer(.{ .raw = result_data_over });
    try std.testing.expect(h.worker_lifecycle_settles());
    try expect_failure_operation_committed(&h, worker_operation, .threw, op_over);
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

test "worker: a slot is assigned to the worker process its run is for, and only while it runs" {
    // A worker process runs the CALL of a slot assigned to it and
    // nothing else (rule H: a new `assignment`, and `owner` its id), so
    // the slot decides who runs what: one process while the run is out,
    // none from the moment it is over and the slot reclaimed.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    try std.testing.expect(h.worker_slots_free());

    _ = try h.dispatch_worker();
    const index = h.worker_in_flight_index().?;
    const process = worker_process_of(&h, index);
    try std.testing.expectEqual(process, h.worker_slot_owner(index));
    try std.testing.expect(process != h.sidecar.process);

    // Reclaimed when the server takes the answer, before the operation
    // it names has run.
    h.worker_answer(answer_named);
    h.run_until(TestHarness.worker_slots_free);
    h.run_until(TestHarness.worker_lifecycle_settled);

    // A new request process: nothing to run, and nothing is sent again.
    h.sidecar_replace();
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(h.worker_slots_free());
        try std.testing.expect(!h.worker_in_flight());
    }
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
}

/// The worker whose project gives it a longer timeout (the example's
/// `// timeout 2m`).
const worker_operation_timed: App.Operation = .process_image;

comptime {
    assert(worker_operation_timed.is_worker());
    assert(App.worker_timeouts_ms[@intFromEnum(worker_operation)].? == 30_000);
    assert(App.worker_timeouts_ms[@intFromEnum(worker_operation_timed)].? == 120_000);
}

/// The request whose handler dispatches `operation`, up to its CALL
/// being out. Returns the worker slot.
fn dispatch_worker_operation(h: *TestHarness, operation: App.Operation) !u8 {
    // Those killed since are started again (`TestHarness.actors_follow`).
    h.connect_workers();
    h.sidecar.dispatch_worker_name = @tagName(operation);
    h.inject_post();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    h.run_until(TestHarness.worker_in_flight);
    return h.worker_in_flight_index().?;
}

/// The run in `index` is ended at its timeout, and the failure
/// operation of its worker commits, told `no_answer`.
fn expect_ended_at_timeout(h: *TestHarness, index: u8, operation: App.Operation) !void {
    const entry = &h.server.worker_dispatch.entries[index];
    try std.testing.expectEqual(App.worker_timeout_ticks(operation), entry.timeout_ticks);
    const id = try run_to_deadline(h, index);
    h.run_until(submitted_settled);
    try expect_failure_operation_committed(h, operation, .no_answer, id.op);
    h.worker_stopped_answer(index);
    try std.testing.expect(h.worker_lifecycle_settles());
}

test "worker: each is ended at its own timeout: 30 s, or 2 minutes if it says so" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const index_short = try dispatch_worker_operation(&h, worker_operation);
    try expect_ended_at_timeout(&h, index_short, worker_operation);

    // Two minutes: alive at 30 s and long after, ended at 2 minutes.
    h.prepare_next_request();
    const index = try dispatch_worker_operation(&h, worker_operation_timed);
    const dispatched_tick = h.server.worker_dispatch.entries[index].dispatched_tick;
    tick_until(&h, dispatched_tick + 3 * App.worker_timeout_ticks(worker_operation));
    try std.testing.expect(h.server.worker_dispatch.entries[index].state == .in_flight);
    try expect_ended_at_timeout(&h, index, worker_operation_timed);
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

test "worker: a frame on a worker process's socket after its READY ends its connection" {
    // A worker process says one thing on its socket, its READY: its
    // runs are in the worker region. Anything more breaks the protocol.
    // Its connection is ended and its kill asked, and the run out to it
    // ends as one whose process ended. Nothing of the frame reaches the
    // request pipeline, and the request process is not disturbed.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const index = h.worker_in_flight_index().?;
    const process = worker_process_of(&h, index);
    const killed_id = worker_kill_id(&h, process);

    const violation = marks.check("on its socket after READY: a violation");
    h.worker_socket_frame(process, "\x01not a READY");
    h.run_until(submitted_settled);
    try violation.expect_hit();
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);
    try std.testing.expectEqual(killed_id, h.kills()[0]);
    try std.testing.expect(h.worker_channel_index(process) == null);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_dispatched);
    const cause = @intFromEnum(failure_record.Cause.worker_process_ended);
    try std.testing.expectEqual(cause, h.failure_newest().?.cause);
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expect(h.server.sidecar_channels[0].ready);
    try std.testing.expectEqual(h.sidecar.process, h.server.sidecar_channels[0].process);
}

test "worker: a close the bus makes on its own asks its process's kill, then frees its run" {
    // What the bus cannot read (a frame with a wrong checksum, one past
    // the longest) closes the connection with no word of the server's.
    // The process that wrote it runs on, maybe still in its run's
    // function: the close frees the run's entry only with the process's
    // kill asked first, once (I7, I8). The run ends as one whose process
    // ended, and its failure operation commits.
    for (std.enums.values(TestHarness.SocketBreak)) |how| try worker_socket_broken(how);
}

fn worker_socket_broken(how: TestHarness.SocketBreak) !void {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const index = h.worker_in_flight_index().?;
    const entry = &h.server.worker_dispatch.entries[index];
    const process = worker_process_of(&h, index);
    const killed_id = worker_kill_id(&h, process);
    const channel = h.worker_channel_index(process).?;

    const asked = marks.check("closed with no word of the server's: it is killed");
    h.worker_socket_break(process, how);
    // The server and its IO alone, the kills left where the server puts
    // them: no kill until the close, and the close that ends the run
    // has asked it. The entry is held, its slot given to no other run,
    // until the process is reaped: killed is not dead.
    for (0..TestHarness.max_wait_ticks) |_| {
        h.server.tick();
        try std.testing.expect(!h.server.sidecar_kill_waits());
        try std.testing.expect(entry.state == .in_flight);
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        if (entry.state == .gone) break;
        try std.testing.expect(!h.server.sidecar_kill_waits());
    } else return error.TestUnexpectedResult;
    try asked.expect_hit();
    try std.testing.expectEqual(@as(?u64, killed_id), h.server.sidecar_kills[channel]);
    try std.testing.expect(h.worker_channel_index(process) == null);
    try std.testing.expectEqual(process, entry.owner);
    if (h.server.worker_dispatch.acquire_slot()) |free| try std.testing.expect(free != index);

    // Taken, as main.zig takes it: the process ends, and another starts.
    // Its supervisor reaps it: then the entry is free.
    h.kills_take();
    try std.testing.expectEqualSlices(u64, &.{killed_id}, h.kills());
    try std.testing.expect(h.process_gone(process));
    try std.testing.expect(entry.state == .gone);
    h.supervision_tick();
    try std.testing.expect(entry.state == .free);
    h.run_until(submitted_settled);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_dispatched);
    const cause = @intFromEnum(failure_record.Cause.worker_process_ended);
    try std.testing.expectEqual(cause, h.failure_newest().?.cause);
    h.connect_workers();
    try std.testing.expect(h.worker_lifecycle_settles());
    // Asked once.
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);
}

test "worker: every sidecar process restarted: each given up on and killed; nothing runs again" {
    // The admin socket's `sidecars-restart` (`tiger-web dev`, after a
    // handler changed): the server gives up on every connection at
    // once, so that no CALL reaches the code being replaced, and asks
    // each process's kill, once. A request waiting on the sidecar is
    // answered the failure page, nothing applied; a worker's run that
    // is out ends `no_answer`, and its failure operation commits once,
    // in the process started in the sidecar's place. The worker is not
    // run again.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    try h.failures_record(8, false);
    h.connect_sidecar();
    h.connect_http();
    const op_dispatched = (try h.dispatch_worker()) - 1;
    const index = h.worker_in_flight_index().?;
    const id = h.server.worker_dispatch.entries[index].dispatch_id();

    // A request the sidecar has not answered yet.
    h.prepare_next_request();
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);

    var connected: u8 = 0;
    for (&h.server.sidecar_bus.connections) |*connection| {
        if (connection.state == .connected) connected += 1;
    }
    // The sidecar and every worker process.
    try std.testing.expectEqual(@as(u8, 1 + h.workers.len), connected);
    const handled_before = h.sidecar.submitted_handle_calls;

    const asked = marks.check("restart asked");
    const Processes = sidecar_harness.Server.Processes;
    try std.testing.expectEqual(connected, Processes.sidecars_restart(&h.server));
    try asked.expect_hit();
    for (&h.server.sidecar_channels) |*channel| try std.testing.expect(!channel.ready);
    var kills_asked: u8 = 0;
    for (h.server.sidecar_kills) |kill| {
        if (kill != null) kills_asked += 1;
    }
    try std.testing.expectEqual(connected, kills_asked);
    // No worker's run is sent while a kill waits to be taken.
    try std.testing.expect(h.server.sidecar_kill_waits());

    // Taken, as main.zig takes them: each worker process ends, and the
    // sidecar the test ends; each is started again.
    h.kills_take();
    try std.testing.expectEqual(@as(usize, connected), h.kills().len);
    h.sidecar_replace_closed();
    const response = h.wait_response() orelse return error.TestUnexpectedResult;
    try response.expect_failure(.nothing_applied);

    h.run_until(submitted_settled);
    try expect_failure_operation_committed(&h, worker_operation, .no_answer, op_dispatched);
    const cause = @intFromEnum(failure_record.Cause.worker_process_ended);
    try std.testing.expectEqual(cause, h.failure_newest().?.cause);
    h.connect_workers();
    try std.testing.expect(h.worker_lifecycle_settles());

    // Once: nothing more is submitted for it, it is not run again, and
    // no process is killed twice.
    for (0..50) |_| h.tick_all();
    try std.testing.expectEqual(handled_before + 1, h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(id));
    try std.testing.expectEqual(@as(usize, connected), h.kills().len);

    // The new processes serve.
    h.prepare_next_request();
    h.inject_post();
    const served = h.wait_response() orelse return error.TestUnexpectedResult;
    try served.expect_ok();
}

test "worker: a worker process whose group the kernel does not give is refused" {
    // A run that does not stop is stopped by killing its process's
    // group. A process the kernel names no group for could not be
    // shown to run in the group its supervisor started, nor killed with
    // it, and the close of its connection (all the server could do)
    // would free its run's slot while its function may still run: it is
    // not paired.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    const process = h.workers[0].process;
    const killed_id = worker_kill_id(&h, process);
    h.worker_process_close(process);
    try std.testing.expect(h.workers[0].process != process);
    // The close asked its kill, in case it had not ended.
    try std.testing.expectEqualSlices(u64, &.{killed_id}, h.kills());

    h.io.peer_group_known = false;
    const refused = marks.check("the kernel gave no process group for its connection");
    h.worker_connect_ready_sent(0);
    const client = h.workers[0].client;
    for (0..TestHarness.max_wait_ticks) |_| {
        if (h.io.clients[client].server_closed) break;
        h.tick_server();
    } else return error.TestUnexpectedResult;
    try refused.expect_hit();
    try std.testing.expect(h.worker_channel_index(h.workers[0].process) == null);
    try std.testing.expectEqual(@as(usize, 1), h.kills().len);

    // The others are not disturbed.
    try std.testing.expect(h.worker_channel_index(h.workers[1].process) != null);
    try std.testing.expect(h.server.sidecar_channels[0].ready);
}

test "worker: the operations runs submit do not leak pipeline slots" {
    // More lifecycles than there are pipeline slots: a submitted
    // operation that kept its slot would leave none for the next.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();

    const lifecycles = @as(u32, @import("build_options").pipeline_slots) + 1;
    for (0..lifecycles) |_| {
        try h.run_worker_lifecycle(answer_named);
    }
    try std.testing.expectEqual(lifecycles, h.sidecar.submitted_handle_calls);
}

test "operation time: an operation a run submitted has its own time, later than its dispatch's" {
    // It is an operation of its own: it takes the clock when its slot
    // is taken, not the dispatching request's time, and its log entry
    // is stamped with its own. Both its CALLs carry that time.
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
    h.worker_answer(answer_named);
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u32, 3), h.sidecar.call_times_count);
    const prefetch = h.sidecar.call_times[1];
    const handle = h.sidecar.call_times[2];
    try std.testing.expectEqual(.submitted_prefetch, prefetch.function);
    try std.testing.expectEqual(.handle_render, handle.function);
    try std.testing.expectEqual(prefetch.now_ms, handle.now_ms);
    try std.testing.expectEqual(@as(u128, 0), handle.visitor);
    try std.testing.expect(prefetch.now_ms >= dispatch.now_ms + 1_500);
    const entry = try h.wal_entry_last();
    try std.testing.expect(entry.completes_op != 0);
    try std.testing.expectEqual(@divFloor(prefetch.now_ms, std.time.ms_per_s), entry.timestamp);
}

// =====================================================================
// Who pairs (`Server.Processes.sidecar_ready_attested`): a process its
// supervisor started and has not reaped, by the id it was started with,
// in its role, from a connection whose peer the kernel puts in its
// process group. A kill of that group then reaches it.
// =====================================================================

/// The worker process `index` connects and says READY with `process`
/// and `role`; whether the server paired it, its connection closed by
/// the server if not.
fn worker_ready_paired(
    h: *TestHarness,
    index: usize,
    process: u64,
    role: protocol.ProcessRole,
) !bool {
    h.worker_connect_accepted(index);
    h.worker_ready_inject(index, process, role);
    const client = h.workers[index].client;
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_server();
        // Refused for good: the server stopped, and runs no more.
        if (h.server.stop != null) return false;
        if (h.io.clients[client].server_closed) return false;
        const connections = &h.server.sidecar_bus.connections;
        for (&h.server.sidecar_channels, connections) |*channel, *connection| {
            if (connection.fd != h.io.clients[client].fd) continue;
            if (channel.ready) return true;
        }
    }
    return error.TestUnexpectedResult;
}

test "worker: a READY that names a process it is not is refused; the true one pairs" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    const own = h.workers[0].process;
    const other = h.workers[1].process;
    // The place's last id, reaped: its process exited, another started.
    h.worker_process_close(own);
    const reaped = own;
    const id = h.workers[0].process;
    try std.testing.expect(id != reaped);

    const Case = struct { process: u64, role: protocol.ProcessRole, mark: []const u8 };
    const cases = [_]Case{
        .{ .process = 0x0123_4567_89ab_cdef, .role = .worker, .mark = "which is no process" },
        .{ .process = reaped, .role = .worker, .mark = "which is no process" },
        // Paired already, on its own connection.
        .{ .process = other, .role = .worker, .mark = "which is none or another sidecar's" },
        // The standby's: started, not connected, in a group of its own.
        .{
            .process = h.sidecar_b.process,
            .role = .requests,
            .mark = "a kill of it would not reach this one",
        },
        .{ .process = id, .role = .requests, .mark = "process, and it was started as a" },
    };
    for (cases) |case| {
        const refused = marks.check(case.mark);
        try std.testing.expect(!try worker_ready_paired(&h, 0, case.process, case.role));
        try refused.expect_hit();
        h.worker_disconnect(0);
        for (0..10) |_| h.tick_server();
    }

    // Its own id, from a process it started that left its group before
    // it connected: refused, as a kill of the group would not reach it.
    h.worker_descendant_become(0);
    h.os.group_leave(h.worker_os_process(0).?.pid);
    const left = marks.check("a kill of it would not reach this one");
    try std.testing.expect(!try worker_ready_paired(&h, 0, id, .worker));
    try left.expect_hit();
    h.worker_disconnect(0);
    h.os.exit(h.worker_os_process(0).?.pid);
    h.worker_leader_become(0);
    // None paired: no kill but the one at the first close.
    try std.testing.expectEqualSlices(u64, &.{own}, h.kills());

    // From what it started, in its group, with its own id: not the
    // process the server started (contract clause P9). Not a transient,
    // and not a supervisor's restart: the server stops.
    h.worker_descendant_become(0);
    const not_child = marks.check("a process it started holds the connection");
    try std.testing.expect(!try worker_ready_paired(&h, 0, id, .worker));
    try not_child.expect_hit();
    try std.testing.expectEqual(.sidecar_not_child, h.server.stop.?);
    try std.testing.expect(h.worker_channel_index(id) == null);
    try std.testing.expect(h.worker_channel_index(other) != null);
}

test "worker: a server that started no sidecar process pairs no worker process, and kills none" {
    // `--sidecar` without `--`: whoever runs the sidecars ends them. A
    // request process pairs unchecked; a worker process could not be
    // killed if a run of it did not stop, and the close of its
    // connection would free its slot while it may still run.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true, .supervised = false });
    defer h.deinit();

    h.connect_sidecar_unsettled();
    try std.testing.expect(h.server.sidecar_any_ready());
    const refused = marks.check("started no sidecar process (--sidecar without --)");
    try std.testing.expect(!try worker_ready_paired(&h, 0, h.workers[0].process, .worker));
    try refused.expect_hit();

    // Given up on: closed, not killed.
    h.connect_http();
    h.sidecar.enabled = false;
    h.inject_post();
    h.run_server_until(TestHarness.handler_pending);
    const closed = marks.check("this server did not start its process, so none is killed");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_failure(.nothing_applied);
    try closed.expect_hit();
    try std.testing.expectEqual(@as(usize, 0), h.kills().len);
    try std.testing.expect(h.os.running(h.sidecar.os_serial) != null);
}

test "worker: a process reaped before its close was read is given no run" {
    // The supervisor reaps a worker process before the server reads its
    // socket's close: its channel is still ready, and idle once its run
    // is taken. It runs nothing more, so no run is given it in between
    // (`worker_channel_idle` skips a reaped channel): a run given it
    // would only wait for the close to end it, as one whose process
    // went with no answer, and its failure operation would run for a
    // worker that was never started. The run waits, pending, for a
    // process that can run it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();

    h.connect_sidecar();
    h.connect_http();
    h.sidecar.dispatch_worker_name = worker_name;
    h.sidecar.dispatch_worker_name_second = worker_name;
    h.inject_post();
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    h.sidecar.dispatch_worker_name_second = null;
    h.prepare_next_request();
    h.inject_post();
    const resp_third = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_third.expect_ok();
    h.sidecar.dispatch_worker_name = null;
    h.run_until(TestHarness.two_workers_in_flight);
    const waiting = for (h.server.pending_index.entries[0..3]) |*dispatch| {
        if (dispatch.state == .pending) break dispatch.id;
    } else return error.TestUnexpectedResult;

    // One process answers its run, and exits; its supervisor reaps it
    // before the server runs again.
    const answered = h.worker_unanswered_index().?;
    const process = h.server.worker_dispatch.entries[answered].owner;
    h.worker_answer(.none);
    const worker = for (&h.workers, 0..) |*worker, index| {
        if (worker.process == process) break index;
    } else unreachable;
    h.os.exit(h.worker_os_process(worker).?.pid);
    h.supervision_tick();
    const channel = h.worker_channel_index(process).?;
    try std.testing.expect(h.server.sidecar_channels[channel].reaped);

    // The server alone, its IO not run: the answer is taken and the
    // process is idle, but the waiting run is not sent to it.
    h.server.tick();
    h.worker_calls_take();
    try std.testing.expect(h.server.worker_dispatch.idle(process));
    for (&h.server.worker_dispatch.entries) |*entry| {
        if (entry.state == .free) continue;
        try std.testing.expect(!entry.dispatch_id().eql(waiting));
    }
    try std.testing.expect(h.server.pending_index.find(waiting).?.state == .pending);

    // Its close is read: nothing of it is held.
    for (0..TestHarness.max_wait_ticks) |_| {
        h.io.run_for_ns(10 * std.time.ns_per_ms);
        h.kills_take();
        if (h.worker_channel_index(process) == null) break;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(h.server.worker_dispatch.entry_of(process) == null);
    try std.testing.expect(h.server.pending_index.find(waiting).?.state == .pending);

    // A process started in its place runs it, once.
    h.connect_workers();
    for (0..TestHarness.max_wait_ticks) |_| {
        const sent = for (&h.server.worker_dispatch.entries) |*entry| {
            if (entry.state != .free and entry.dispatch_id().eql(waiting)) break entry;
        } else null;
        if (sent) |entry| {
            try std.testing.expect(entry.owner != process);
            break;
        }
        h.tick_all();
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(waiting));
}
