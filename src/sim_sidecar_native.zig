//! Sidecar simulation tests: the one operation with a Zig handle. Its
//! worker dispatches and writes, held to what a sidecar's are.

const std = @import("std");
const sidecar_harness = @import("sim_sidecar_harness.zig");
const builtin = @import("builtin");
const tiger_web = @import("tiger_web.zig");
const assert = std.debug.assert;
const protocol = @import("framework/protocol.zig");
const App = @import("app.zig");
const Storage = App.Storage;
const SimIO = @import("sim_io.zig").SimIO;
const marks = @import("framework/marks.zig");
const constants = @import("framework/constants.zig");
const worker_operation = sidecar_harness.worker_operation;
const worker_name = sidecar_harness.worker_name;
const worker_dispatch_id = sidecar_harness.worker_dispatch_id;
const worker_dispatch_args = sidecar_harness.worker_dispatch_args;
const native_project = @import("project");
const native_script = sidecar_harness.native_script;
const native_path = sidecar_harness.native_path;
const TestHarness = sidecar_harness.TestHarness;
const FailureOutcome = sidecar_harness.FailureOutcome;
const fill_pending_index = sidecar_harness.fill_pending_index;
const failures_counted = sidecar_harness.failures_counted;
const expect_failures_counted = sidecar_harness.expect_failures_counted;

// =====================================================================
// Native worker dispatch: `worker.<name>(id, body)` in a Zig handle
// =====================================================================
//
// One operation of the simulation's project has a native handler whose
// handle writes a row and dispatches the worker the simulated
// sidecar's handler dispatches, with the same id and body. Each test
// here has a twin above in which the dispatch comes from the sidecar:
// the server has to do the same with both.

/// Send the request whose handle is native. The sidecar is not asked
/// anything for it.
fn native_request(h: *TestHarness) !SimIO.HttpResponse {
    const calls_before = h.sidecar.calls_processed;
    h.io.inject_post(TestHarness.http_slot, native_path, "");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(calls_before, h.sidecar.calls_processed);
    return resp;
}

/// Whether the row the last run of the native handle wrote is in the
/// database.
fn native_row_committed(h: *TestHarness) bool {
    const id: u128 = native_project.native_run;
    assert(id > 0);
    const probe = "INSERT INTO collections (id, name) VALUES (?1, 'probe');";
    if (!h.storage.execute(probe, .{id})) return true;
    assert(h.storage.execute("DELETE FROM collections WHERE id = ?1;", .{id}));
    return false;
}

test "native ids: a path whose :id is not an id is unmapped, and nothing runs" {
    // The server's route table refuses the path before the Zig handler's
    // route is asked: the id is never read as zero, padded or cut.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    const paths = [_][]const u8{
        "/orders/ff/cancel",
        "/orders/" ++ "a" ** 31 ++ "/cancel",
        "/orders/" ++ "a" ** 33 ++ "/cancel",
        "/orders/AABBCCDD11223344AABBCCDD11223344/cancel",
    };
    const op_before = h.wal.?.op;
    for (paths, 0..) |path, index| {
        if (index > 0) h.prepare_next_request();
        const mark = marks.check("unmapped request");
        h.io.inject_post(TestHarness.http_slot, path, "");
        const resp = h.wait_response() orelse return error.TestUnexpectedResult;
        try mark.expect_hit();
        try resp.expect_ok();
        try std.testing.expectEqualStrings("invalid request\n", resp.body);
    }
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u32, 0), h.sidecar.calls_processed);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "native worker: a Zig handle's dispatch is the one a sidecar's handle makes" {
    // The whole lifecycle: logged with the handle's write, given to a
    // worker process with the id and body it was dispatched with
    // (`worker_answer_call` asserts them), and resolved by what the run
    // names. A restart with it out ends it unanswered, and its failure
    // operation is what resolves it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    const op_before = h.wal.?.op;
    const resp = try native_request(&h);
    try resp.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "<div>cancelled</div>") != null);
    try std.testing.expect(native_row_committed(&h));

    // One entry, and one dispatch known by that entry's place.
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const pending = &h.server.pending_index.entries[0];
    try std.testing.expectEqual(op_before, pending.id.op);
    try std.testing.expectEqual(@as(u8, 0), pending.id.index);
    try std.testing.expectEqualStrings(worker_name, pending.name_slice());
    try std.testing.expectEqualSlices(u8, worker_dispatch_args, pending.args_slice());

    // The run is given the id and body, and what it names commits.
    h.run_until(TestHarness.worker_in_flight);
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(pending.id));
    h.worker_answer(.{ .named = .{
        .operation = sidecar_harness.worker_named,
        .id = worker_dispatch_id,
        .data = "{\"charge_id\":\"ch_1\"}",
    } });
    try std.testing.expect(h.worker_lifecycle_settles());
    const seen = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(sidecar_harness.worker_named, seen.operation);
    try std.testing.expectEqual(worker_dispatch_id, seen.id);
    try std.testing.expectEqualStrings("{\"charge_id\":\"ch_1\"}", seen.body());
    // The dispatch, its run's end (entry 5), and the commit.
    try std.testing.expectEqual(op_before + 3, h.wal.?.op);

    // Again, and the log holds it: another process finds the same
    // dispatch, and does not run it again.
    h.prepare_next_request();
    const op_second = h.wal.?.op;
    const resp_second = try native_request(&h);
    try resp_second.expect_ok();
    h.run_until(TestHarness.worker_in_flight);
    const live = h.server.pending_index.entries[0];
    try std.testing.expectEqual(op_second, live.id.op);
    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const recovered = &h.server.pending_index.entries[0];
    try std.testing.expect(live.id.eql(recovered.id));
    try std.testing.expectEqualStrings(worker_name, recovered.name_slice());
    try std.testing.expectEqualSlices(u8, worker_dispatch_args, recovered.args_slice());

    h.connect_sidecar();
    try std.testing.expect(h.worker_lifecycle_settles());
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(live.id));
    const failed = &h.sidecar.submitted_handle_last.?;
    try std.testing.expectEqual(App.worker_failure(worker_operation), failed.operation);
    try std.testing.expectEqual(worker_dispatch_id, failed.id);
    try std.testing.expectEqual(op_second + 3, h.wal.?.op);

    try h.restart();
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
}

test "native worker: the server dies at the COMMIT of a Zig handle; no worker runs again" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    const committed = try native_request(&h);
    try committed.expect_ok();
    h.run_until(TestHarness.worker_in_flight);
    const op_committed = h.wal.?.op - 1;

    h.prepare_next_request();
    h.storage.test_die_at_commit = true;
    h.io.inject_post(TestHarness.http_slot, native_path, "");
    h.run_until(TestHarness.server_died);
    const op_died = h.wal.?.op - 1;
    try std.testing.expectEqual(op_committed + 1, op_died);

    const aside = marks.check("set aside");
    try h.restart_after_death();
    try aside.expect_hit();
    try std.testing.expectEqual(op_died, h.wal.?.recovery.aside_op);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    const committed_id = h.server.pending_index.entries[0].id;
    try std.testing.expectEqual(op_committed, committed_id.op);

    // The committed dispatch's run was out when the server died: it is
    // not run again, but ends unanswered and its failure operation
    // commits. The dispatch of the op set aside never runs at all.
    h.connect_sidecar();
    h.connect_http();
    h.run_until(TestHarness.worker_lifecycle_settled);
    try std.testing.expectEqual(@as(u8, 1), h.worker_calls_of(committed_id));
    try std.testing.expectEqual(@as(u32, 1), h.sidecar.submitted_handle_calls);
    try std.testing.expectEqual(
        App.worker_failure(worker_operation),
        h.sidecar.submitted_handle_last.?.operation,
    );
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }
}

/// A request to the native handle that must be refused whole, answered
/// with the failure page for `outcome`: no row, no entry, no dispatch,
/// and the next request served.
fn native_refused(h: *TestHarness, mark_text: []const u8, outcome: FailureOutcome) !void {
    const op_before = h.wal.?.op;
    const pending_before = h.server.pending_index.len;
    const mark = marks.check(mark_text);
    const resp = try native_request(h);
    try mark.expect_hit();
    try resp.expect_failure(outcome);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "cancelled") == null);
    try std.testing.expect(!native_row_committed(h));
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(pending_before, h.server.pending_index.len);

    // The turn was given back: a mutation of the sidecar's is served.
    h.prepare_next_request();
    h.inject_post();
    const resp_next = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_next.expect_ok();
    h.prepare_next_request();
}

test "native worker: one dispatch too many fails the request; at the limit all run" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    native_script.dispatch_count = constants.dispatches_per_handle_max + 1;
    try native_refused(&h, "a handle dispatches at most", .failed);

    native_script.dispatch_count = constants.dispatches_per_handle_max;
    const resp = try native_request(&h);
    try resp.expect_ok();
    try std.testing.expect(native_row_committed(&h));
    try std.testing.expectEqual(
        @as(usize, constants.dispatches_per_handle_max),
        @as(usize, h.server.pending_index.len),
    );
    // Each has its own place in the one entry, as recovery numbers them.
    for (h.server.pending_index.entries[0..h.server.pending_index.len], 0..) |*pending, index| {
        try std.testing.expectEqual(h.wal.?.op - 1, pending.id.op);
        try std.testing.expectEqual(index, @as(usize, pending.id.index));
    }
    try h.restart();
    try std.testing.expectEqual(
        @as(usize, constants.dispatches_per_handle_max),
        @as(usize, h.server.pending_index.len),
    );
}

test "native worker: a body past the limit fails the request; at the limit it is logged whole" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    // {"text":"..."}: 11 bytes around the text.
    const text_max = tiger_web.worker.body_max - 11;
    native_script.body_text_len = text_max + 1;
    try native_refused(&h, "bytes of JSON", .failed);

    native_script.body_text_len = text_max;
    const resp = try native_request(&h);
    try resp.expect_ok();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(
        @as(usize, constants.worker_args_max),
        h.server.pending_index.entries[0].args_slice().len,
    );
    try h.restart();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    try std.testing.expectEqual(
        @as(usize, constants.worker_args_max),
        h.server.pending_index.entries[0].args_slice().len,
    );
}

test "native worker: a dispatch there is no room for is refused before it is logged" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    try fill_pending_index(&h);
    const pending_max = h.server.pending_index.len;
    const wal_op_full = h.wal.?.op;

    const mark = marks.check("handle refused: no room");
    const resp = try native_request(&h);
    try mark.expect_hit();
    // As from a sidecar's handle: nothing applied, try again later.
    try resp.expect_failure(.nothing_applied);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(wal_op_full, h.wal.?.op);
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);

    try h.restart();
    try std.testing.expectEqual(pending_max, h.server.pending_index.len);
    // Each ended at the start, `no_answer`: an entry 5 each.
    try std.testing.expectEqual(wal_op_full + pending_max, h.wal.?.op);
}

test "native worker: a marker the database refuses fails the request, and nothing is dispatched" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();

    h.storage.script_execute_framework("CREATE TRIGGER refuse BEFORE UPDATE ON tiger_web_log " ++
        "BEGIN SELECT RAISE(FAIL, 'no room'); END;");
    const op_before = h.wal.?.op;
    const mark = marks.check("log marker: write refused");
    const resp = try native_request(&h);
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(op_before, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // With the marker writable again the same request dispatches.
    h.storage.script_execute_framework("DROP TRIGGER refuse;");
    h.prepare_next_request();
    const resp_next = try native_request(&h);
    try resp_next.expect_ok();
    try std.testing.expectEqual(@as(u8, 1), h.server.pending_index.len);
    h.run_until(TestHarness.worker_in_flight);
    h.worker_answer(.none);
    try std.testing.expect(h.worker_lifecycle_settles());
}

test "native worker: the Zig handle whose log write fails is refused whole; later ones too" {
    // Nothing worker-related commits without its log entry: the entry
    // whose own write fails rolls its transaction back (its row and its
    // dispatch), and the client is told asking again will not help
    // until the server is restarted (`no_log`). Before, it committed
    // and its worker ran unrecorded.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    try h.wal_break();
    const op_before = h.wal.?.op;

    const mark = marks.check("the server keeps running without its log");
    const resp = try native_request(&h);
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(h.wal.?.disabled);
    try std.testing.expect(!native_row_committed(&h));
    // Its place was taken by the write that failed; nothing is pending.
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);
    for (0..TestHarness.max_wait_ticks) |_| {
        h.tick_all();
        try std.testing.expect(!h.worker_in_flight());
    }

    // With the log off, the next handle that dispatches is refused
    // whole before its entry, as a sidecar's is, and a mutation of the
    // sidecar's that dispatches nothing is still served
    // (`native_refused`).
    h.prepare_next_request();
    try native_refused(&h, "handle refused: no log: .", .failed);
}

test "native worker: a Zig handle that dispatches on a server with no log is refused" {
    // A server started without a log (test servers) has nowhere to
    // record a dispatch: before, the handle committed and its worker
    // silently never ran.
    var h: TestHarness = undefined;
    try h.init();
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    const mark = marks.check("handle refused: no log: .");
    const resp = try native_request(&h);
    try mark.expect_hit();
    try resp.expect_failure(.failed);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(@as(u8, 0), h.server.pending_index.len);

    // A handle that dispatches nothing commits.
    native_script.dispatch_count = 0;
    h.prepare_next_request();
    const resp_next = try native_request(&h);
    try resp_next.expect_ok();
    try std.testing.expect(native_row_committed(&h));
}

// =====================================================================
// A Zig handle's writes: held to the limits a sidecar's answer is
// =====================================================================
//
// The native handle writes its row, then updates it once per entry of
// `native_script.update_text_lens`. A refused handle must leave what
// `native_refused` checks: the request failed, no row, no log entry,
// no dispatch, and the next request served.

const NativeWriteView = Storage.WriteView;

/// The bytes the log records of the native handle's row:
/// `[sql_len u16][sql][param_count u8]`, the id (a 19-byte blob) and
/// the name (3 bytes and its text).
const native_insert_size = 2 + native_project.native_insert_sql.len + 1 + 19 + 3 +
    native_project.native_insert_name.len;

/// The same of one update of it to `text_len` bytes of text.
fn native_update_size(text_len: usize) usize {
    return 2 + native_project.native_update_sql.len + 1 + 19 + 3 + text_len;
}

/// The bytes the log records of one dispatch of the native handle.
const native_dispatch_size = 1 + worker_name.len + 2 + worker_dispatch_args.len;

/// The length of the name of the row the last run wrote.
fn native_row_name_len(h: *TestHarness) ?i64 {
    const Row = struct { name_len: i64 };
    const row = h.storage.query(
        Row,
        "SELECT length(name) AS name_len FROM collections WHERE id = ?1;",
        .{@as(u128, native_project.native_run)},
    ) orelse return null;
    return row.name_len;
}

/// A native request within the limits: applied and logged, and the
/// log read back by another process.
fn native_applied(h: *TestHarness, name_len: usize, dispatch_count: u8) !void {
    const op_before = h.wal.?.op;
    const resp = try native_request(h);
    try resp.expect_ok();
    try std.testing.expectEqual(@as(?i64, @intCast(name_len)), native_row_name_len(h));
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(dispatch_count, h.server.pending_index.len);
    try h.restart();
    // Each dispatch ended at the start, `no_answer`: an entry 5 each.
    try std.testing.expectEqual(op_before + 1 + dispatch_count, h.wal.?.op);
    try std.testing.expectEqual(dispatch_count, h.server.pending_index.len);
}

test "native writes: the 22nd write fails the request; at the limit all are applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    // The row and 21 updates of it.
    const updates = [_]usize{1} ** protocol.writes_max;
    native_script.update_text_lens = &updates;
    try native_refused(&h, "a handle makes at most {d} writes", .failed);

    native_script.update_text_lens = updates[0 .. protocol.writes_max - 1];
    try native_applied(&h, 1, 0);
}

test "native writes: the tables are marked after the commit; a request that fails marks none" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    // The schema the harness made: marked at a tick.
    h.tick_all();
    const collections = @ctz(h.storage.table_names.bit("collections"));
    const counter = h.storage.commits.counter;

    // The writes ran, then the handle was refused: rolled back.
    const updates = [_]usize{1} ** protocol.writes_max;
    native_script.update_text_lens = &updates;
    const mark = marks.check("a handle makes at most");
    const refused = try native_request(&h);
    try mark.expect_hit();
    try refused.expect_failure(.failed);
    h.tick_all();
    try std.testing.expectEqual(counter, h.storage.commits.counter);

    native_script.update_text_lens = updates[0..1];
    h.prepare_next_request();
    const resp = try native_request(&h);
    try resp.expect_ok();
    try std.testing.expectEqual(counter + 1, h.storage.commits.counter);
    try std.testing.expectEqual(counter + 1, h.storage.commits.written_at[collections]);
    h.tick_all();
    try std.testing.expectEqual(counter + 1, h.storage.commits.counter);
}

test "native writes: a text parameter past 65,535 bytes fails the request; at it, applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    const over = [_]usize{protocol.cell_value_max + 1};
    native_script.update_text_lens = &over;
    try native_refused(&h, "a text or blob parameter of {d} bytes", .failed);

    const at = [_]usize{protocol.cell_value_max};
    native_script.update_text_lens = &at;
    try native_applied(&h, protocol.cell_value_max, 0);
}

/// Updates whose records, with the row's, come to `writes_size` bytes:
/// as many of the largest value as fit, and one of what is left.
fn native_updates_sized(buf: *[4]usize, writes_size: usize) []const usize {
    const full = protocol.cell_value_max;
    const writes_full = native_insert_size + 3 * native_update_size(full);
    const last = writes_size - writes_full - native_update_size(0);
    assert(last <= full);
    buf.* = .{ full, full, full, last };
    return buf;
}

test "native writes: writes past a log entry's body fail the request; at it, applied" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    var updates: [4]usize = undefined;
    native_script.update_text_lens =
        native_updates_sized(&updates, NativeWriteView.writes_size_max + 1);
    try native_refused(&h, "the writes come to {d} bytes", .failed);

    native_script.update_text_lens =
        native_updates_sized(&updates, NativeWriteView.writes_size_max);
    try native_applied(&h, updates[3], 0);
}

test "native writes: writes that fit alone but not with the dispatches fail the request" {
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 1;

    const writes_with_dispatch = NativeWriteView.writes_size_max - native_dispatch_size;
    var updates: [4]usize = undefined;
    native_script.update_text_lens = native_updates_sized(&updates, writes_with_dispatch + 1);
    try native_refused(&h, "bytes) come to {d} bytes", .failed);

    native_script.update_text_lens = native_updates_sized(&updates, writes_with_dispatch);
    try native_applied(&h, updates[3], 1);
}

test "native page: a Datastar page over the response's limit says the writes were saved" {
    // A native render for a Datastar request is made in a scratch
    // buffer longer than the event a connection's buffer carries. A page
    // between the two is made after the mutation's commit: the writes
    // stand, and the client is told so, with no page made up for it.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    const page_max = @import("framework/http_response.zig").page_max(.connection, true);

    // At the limit: the page, whole, in one event.
    native_script.render_len = page_max;
    const op_at = h.wal.?.op;
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp_at = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_at.expect_ok();
    const elements = "data: elements ";
    const page_start = (std.mem.indexOf(u8, resp_at.body, elements) orelse
        return error.TestUnexpectedResult) + elements.len;
    try std.testing.expectEqual(page_start + page_max + "\n\n".len, resp_at.body.len);
    try std.testing.expectEqual(page_max, std.mem.count(u8, resp_at.body[page_start..], "p"));
    try std.testing.expectEqual(op_at + 1, h.wal.?.op);
    h.prepare_next_request();

    // One byte over.
    native_script.render_len = page_max + 1;
    const op_before = h.wal.?.op;
    const mark = marks.check("render: the page of .{s} is {d} bytes, the limit is {d}");
    const failures_before = failures_counted(&h);
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp_over = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp_over.expect_failure_datastar(.saved_not_shown);
    try expect_failures_counted(&h, failures_before, .requests, .saved_not_shown, 1);
    try std.testing.expect(std.mem.indexOf(u8, resp_over.body, "ppp") == null);
    try std.testing.expect(native_row_committed(&h));
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    h.prepare_next_request();

    // The server goes on serving.
    native_script.render_len = 0;
    const resp_next = try native_request(&h);
    try resp_next.expect_ok();
}

test "native page: a Datastar page of many lines arrives with every line" {
    // A Zig render's page goes through the same encoder as a sidecar's:
    // each line of it a data line of its own. A page of only line
    // breaks is the worst case (16 bytes each once encoded): 4,071 of
    // them fit a connection's buffer, and one more is not sent, the
    // writes saved and the client told so.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;

    const page = "<div id=\"cancelled\">\n  <p>one</p>\r\n  <p>two</p>\r\ndata: x\n\n</div>\n";
    native_script.render_page = page;
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp.expect_ok();
    try sidecar_harness.expect_datastar_page(resp.body, page);
    try std.testing.expectEqual(@as(usize, 7), std.mem.count(u8, resp.body, "data: elements "));
    h.prepare_next_request();

    var breaks: [4_072]u8 = undefined;
    @memset(&breaks, '\n');
    native_script.render_page = breaks[0..4_071];
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp_at = h.wait_response() orelse return error.TestUnexpectedResult;
    try resp_at.expect_ok();
    try sidecar_harness.expect_datastar_page(resp_at.body, breaks[0..4_071]);
    h.prepare_next_request();

    native_script.render_page = &breaks;
    const op_before = h.wal.?.op;
    const mark = marks.check("render: the page of .{s} is {d} bytes, the limit is {d}");
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp_over = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp_over.expect_failure_datastar(.saved_not_shown);
    try std.testing.expectEqual(op_before + 1, h.wal.?.op);
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
}

test "native page: a mutation that changed nothing, its page over the limit, has failed" {
    // A mutation's handle may return and write nothing, as a refusal
    // does. Its commit keeps no write and no dispatch: the page may
    // not say that changes were saved. Nothing was changed, and the
    // same request makes the same page.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    h.connect_sidecar();
    h.connect_http();
    native_script.dispatch_count = 0;
    native_script.write_row = false;
    const page_max = @import("framework/http_response.zig").page_max(.connection, true);

    native_script.render_len = page_max + 1;
    const mark = marks.check("render: the page of .{s} is {d} bytes, the limit is {d}");
    const failures_before = failures_counted(&h);
    h.io.inject_post_datastar(TestHarness.http_slot, native_path, "");
    const resp = h.wait_response() orelse return error.TestUnexpectedResult;
    try mark.expect_hit();
    try resp.expect_failure_datastar(.failed);
    try expect_failures_counted(&h, failures_before, .requests, .failed, 1);
    try std.testing.expect(!native_row_committed(&h));
    try std.testing.expectEqual(@as(?u8, null), h.server.mutation_turn);
    h.prepare_next_request();

    // The server goes on serving.
    native_script.render_len = 0;
    const resp_next = try native_request(&h);
    try resp_next.expect_ok();
}

test "native: four requests written together are answered while others wait for a sidecar" {
    // Found by a review of another branch's fix for a request written
    // behind one that is answered inside its dispatch: a sidecar that
    // has connected and not said READY, two clients whose page is the
    // sidecar's (they wait), then one client that writes four requests
    // of the Zig handler in one write. Each of the four is answered
    // inside its dispatch, with the next already in the buffer; there
    // the fix parked the next request among the waiting ones with no
    // identity, and the deadline check, which reads it, stopped the
    // server. Here a request that waits has always been admitted
    // (`request_admit`), and one in the buffer is not a request yet.
    var h: TestHarness = undefined;
    try h.init_options(.{ .wal = true });
    defer h.deinit();
    defer native_script.reset();

    native_script.dispatch_count = 0;
    const runs_before = native_project.native_run;
    h.sidecar.connect();
    for (0..20) |_| h.tick_all();
    try std.testing.expect(!h.server.sidecar_any_ready());

    h.connect_http();
    h.connect_http_b();
    h.io.inject_get(TestHarness.http_slot, "/login");
    h.io.inject_get(TestHarness.http_slot_b, "/login");
    for (0..5) |_| h.tick_all();
    try std.testing.expect(h.io.read_response(TestHarness.http_slot) == null);
    try std.testing.expect(h.io.read_response(TestHarness.http_slot_b) == null);

    const third: usize = 4;
    h.io.connect_client(third, TestHarness.http_listen_fd);
    for (0..10) |_| h.tick_all();
    try std.testing.expect(h.io.clients[third].accepted);
    const one = "POST " ++ native_path ++ " HTTP/1.1\r\nContent-Length: 0\r\n\r\n";
    h.io.recv_whole = true;
    h.io.inject_bytes(third, one ** 4);

    // Past the deadline of the two that wait: the check runs every
    // tick, over every waiting connection.
    var answered: u32 = 0;
    for (0..constants.request_deadline_ticks + 50) |_| {
        h.tick_all();
        while (h.io.read_response(third)) |response| {
            try response.expect_ok();
            try std.testing.expectEqualStrings("<div>cancelled</div>", response.body);
            h.io.clear_response(third);
            answered += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 4), answered);
    try std.testing.expectEqual(@as(u32, 4), native_project.native_run - runs_before);
    // The two that waited are told nothing was applied.
    for ([_]usize{ TestHarness.http_slot, TestHarness.http_slot_b }) |slot| {
        const response = h.io.read_response(slot) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?FailureOutcome, .nothing_applied), response.failure());
    }
}
