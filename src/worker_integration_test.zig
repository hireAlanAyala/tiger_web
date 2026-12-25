//! Worker integration test — exercises the full dispatch → run → end lifecycle.
//!
//! Tests the path: pending dispatch → WorkerDispatch CALL → simulated RESULT
//! (protocol 16: what the run names, or nothing) → tick takes the end → WAL
//! entry that resolves it → pending index resolved.
//!
//! Uses anonymous mmap (no shared memory file) for the worker SHM and a temp WAL file.
//! No sidecar, no SimIO — tests the worker infrastructure in isolation.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const stdx = @import("stdx");
const testing = std.testing;
const assert = std.debug.assert;
const wal_mod = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const wt = @import("wal_testing.zig");
const wd_mod = @import("framework/worker_dispatch.zig");
const constants = @import("framework/constants.zig");
const protocol = @import("framework/protocol.zig");
const shm_process = @import("framework/shm_process.zig");

const Wal = wal_mod.WalType(Operation);

/// The log and the pending index are the framework's and take any
/// project's operations. These are this file's own: two that dispatch,
/// and the workers they name.
const Operation = enum(u16) {
    root = 0,
    create_product = 1,
    create_order = 2,
    charge_payment = 3,
    slow_worker = 4,

    pub fn from_string(name: []const u8) ?Operation {
        return std.meta.stringToEnum(Operation, name);
    }

    /// Everything here writes: a handler that dispatches, and an
    /// operation a run submits.
    pub fn is_mutation(operation: Operation) bool {
        return operation != .root;
    }

    pub fn is_worker(operation: Operation) bool {
        return switch (operation) {
            .charge_payment, .slow_worker => true,
            .root, .create_product, .create_order => false,
        };
    }
};
const WorkerDispatch = wd_mod.WorkerDispatchType(constants.in_flight_workers_max);
const PendingIndex = Wal.PendingIndex;

const DummyStorage = @import("fuzz_lib.zig").DummyStorage;

fn test_wal_path() [:0]const u8 {
    // The process's id in the name: two test binaries, or the gates of
    // two checkouts on one machine, run at once without sharing a log.
    const static = struct {
        var buf: [paths.path_max]u8 = undefined;
    };
    return paths.temporary(&static.buf, "worker_integration_test", ".wal");
}

/// The marker a database would hold for the log under test.
var marker = wt.Marker{};

fn cleanup_wal() void {
    wt.remove(test_wal_path());
    marker = .{};
}

/// Build a dispatch section for the WAL: [name_len:1][name][args_len:2 BE][args]
/// A dispatch's args: a 16-byte id, then a JSON body.
const test_args = "0123456789abcdef" ++ "{\"n\":1}";

fn build_dispatch(name: []const u8, args: []const u8) struct { data: [256]u8, len: usize } {
    assert(args.len >= pd.dispatch_args_id_size);
    var buf: [256]u8 = undefined;
    var pos: usize = 0;
    buf[pos] = @intCast(name.len);
    pos += 1;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..name.len], name);
    pos += name.len;
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(args.len), .big);
    pos += 2;
    if (args.len > 0) {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..args.len], args);
        pos += args.len;
    }
    return .{ .data = buf, .len = pos };
}

/// The worker process these tests give their runs to.
const test_owner: u64 = 0x51DE;

/// A worker's own timeout, 30 seconds: any in range would do.
const timeout_ticks: u32 = 30_000 / constants.tick_ms;

comptime {
    assert(timeout_ticks >= constants.worker_timeout_min_ms / constants.tick_ms);
    assert(timeout_ticks <= constants.worker_timeout_max_ticks);
}

test "worker lifecycle: dispatch → CALL → RESULT naming an operation → WAL → resolved" {
    cleanup_wal();
    defer cleanup_wal();

    // --- Phase 1: Record a dispatch in the WAL ---
    var pending = PendingIndex{};
    var wal = try Wal.init(test_wal_path(), &pending, marker.identity());
    defer wal.deinit();

    // Simulate a handler committing SQL writes + a worker dispatch.
    const dispatch_section = build_dispatch("charge_payment", test_args);
    var scratch: [8192]u8 = undefined;
    wt.append_writes(
        &wal,
        &marker,
        .create_order,
        1000,
        "",
        0,
        dispatch_section.data[0..dispatch_section.len],
        1,
        &scratch,
    );
    // The entry we just wrote, and the only dispatch in it.
    const dispatch_id: pd.DispatchId = .{ .op = wal.op - 1, .index = 0 };

    // Add to the pending index, the way the server does.
    const d = pd.PendingDispatch.init(
        Operation,
        dispatch_id,
        .{ .name = "charge_payment", .args = test_args },
        1000,
    ).?;
    assert(d.operation == @intFromEnum(Operation.charge_payment));
    assert(pending.add(d));

    // Verify: pending index has one dispatch.
    try testing.expectEqual(@as(u8, 1), pending.pending_count());
    const pd_entry = pending.find(dispatch_id);
    try testing.expect(pd_entry != null);
    try testing.expectEqualSlices(u8, "charge_payment", pd_entry.?.name_slice());

    // --- Phase 2: WorkerDispatch sends CALL ---
    var worker_dispatch = WorkerDispatch.init_test();
    defer worker_dispatch.deinit_test();

    const slot = worker_dispatch.acquire_slot().?;
    const pd_mut = pending.find_mut(dispatch_id).?;
    worker_dispatch.dispatch(
        slot,
        pd_mut.name[0..pd_mut.name_len],
        pd_mut.args[0..pd_mut.args_len],
        dispatch_id,
        test_owner,
        100, // tick
        timeout_ticks,
    );
    pd_mut.state = .running;
    try testing.expect(!worker_dispatch.idle(test_owner));

    // --- Phase 3: The worker process answers: it names one operation ---
    const named_id: u128 = 0x0f0e0d0c0b0a09080706050403020100;
    var payload_buf: [protocol.worker_result_payload_max]u8 = undefined;
    const payload_len = protocol.build_worker_result(&payload_buf, .{ .named = .{
        .operation = @intFromEnum(Operation.create_product),
        .id = named_id,
        .data = "{\"charge_id\":\"ch_1\"}",
    } });
    simulate_worker_result(
        &worker_dispatch,
        slot,
        worker_dispatch.entries[slot].request_id,
        payload_buf[0..payload_len],
    );

    worker_dispatch.poll_completions(&DummyStorage{}, 101);
    try testing.expectEqual(
        WorkerDispatch.Entry.State.completed,
        worker_dispatch.entries[slot].state,
    );
    // The process finished with the slot: reclaimed, assignment = 0.
    try testing.expectEqual(@as(u64, 0), worker_dispatch.region.?.slots[slot].header.assignment);

    // --- Phase 4: Take the end; the named operation commits ---
    const completed = worker_dispatch.take_completed().?;
    try testing.expect(dispatch_id.eql(completed.dispatch_id()));
    try testing.expectEqual(WorkerDispatch.Entry.ResultKind.named, completed.result_kind);
    try testing.expectEqual(
        @as(protocol.OperationValue, @intFromEnum(Operation.create_product)),
        completed.result_operation,
    );
    try testing.expectEqual(named_id, completed.result_id);
    try testing.expectEqualStrings("{\"charge_id\":\"ch_1\"}", completed.result_data_slice());

    pd_mut.end_set(.{ .named = .{
        .operation = completed.result_operation,
        .id = completed.result_id,
    } }, completed.result_data_slice());
    worker_dispatch.release(completed);
    try testing.expect(worker_dispatch.idle(test_owner));

    // The named operation commits with the entry that resolves the
    // dispatch: kind 1.
    wt.append_completion(
        &wal,
        &marker,
        .create_product,
        1001, // timestamp
        "", // no writes here (the named operation's come from its handle)
        0,
        "", // and dispatches nothing further
        0,
        dispatch_id,
        .completion,
        &scratch,
    );
    pending.resolve(dispatch_id);

    // --- Phase 5: Verify final state ---
    try testing.expectEqual(@as(u8, 0), pending.pending_count());
    try testing.expect(pending.find(dispatch_id) == null);
    worker_dispatch.invariants();

    // --- Phase 6: Verify WAL recovery rebuilds correctly ---
    {
        var recovered_pending = PendingIndex{};
        var wal2 = try Wal.init(test_wal_path(), &recovered_pending, marker.identity());
        defer wal2.deinit();

        // The dispatch was resolved — recovery should find zero pending.
        try testing.expectEqual(@as(u8, 0), recovered_pending.pending_count());
    }
}

test "worker lifecycle: dispatch → deadline → stopped → its failure operation fails → dead" {
    cleanup_wal();
    defer cleanup_wal();

    var pending = PendingIndex{};
    var wal = try Wal.init(test_wal_path(), &pending, marker.identity());
    defer wal.deinit();

    const dispatch_section = build_dispatch("slow_worker", test_args);
    var scratch: [8192]u8 = undefined;
    wt.append_writes(
        &wal,
        &marker,
        .create_order,
        2000,
        "",
        0,
        dispatch_section.data[0..dispatch_section.len],
        1,
        &scratch,
    );
    const dispatch_id: pd.DispatchId = .{ .op = wal.op - 1, .index = 0 };

    // Add to the pending index, the way the server does.
    const d = pd.PendingDispatch.init(
        Operation,
        dispatch_id,
        .{ .name = "slow_worker", .args = test_args },
        2000,
    ).?;
    assert(pending.add(d));

    var worker_dispatch = WorkerDispatch.init_test();
    defer worker_dispatch.deinit_test();

    const slot = worker_dispatch.acquire_slot().?;
    const pd_mut = pending.find_mut(dispatch_id).?;
    const name = pd_mut.name[0..pd_mut.name_len];
    worker_dispatch.dispatch(slot, name, test_args, dispatch_id, test_owner, 100, timeout_ticks);
    pd_mut.state = .running;

    // No RESULT: not before its deadline, and at it the run ends,
    // unanswered, and is stopped.
    try testing.expect(worker_dispatch.expire_past_deadline(100 + timeout_ticks - 1) == null);
    const expired = worker_dispatch.expire_past_deadline(100 + timeout_ticks).?;
    try testing.expect(dispatch_id.eql(expired.dispatch_id()));
    pd_mut.end_set(.{ .failed = .{ .ended = .no_answer } }, "");
    const grace_ticks: u32 = 500;
    worker_dispatch.stop(expired, 100 + timeout_ticks, grace_ticks);
    try testing.expectEqual(WorkerDispatch.Entry.State.stopping, expired.state);
    // Rule H: one store, cancel = g; the slot stays its process's.
    const header = &worker_dispatch.region.?.slots[slot].header;
    try testing.expectEqual(expired.assignment, header.cancel);
    try testing.expectEqual(expired.assignment, header.assignment);
    // The process is not idle until it has finished with the slot.
    try testing.expect(!worker_dispatch.idle(test_owner));

    // A RESULT written and not finished (no `done`) is not read and
    // frees nothing. Its finish (`done = g`, here with the RESULT it
    // wrote before it saw the stop) says the process has finished with
    // the slot: nothing of it is read, and the server releases the slot
    // (`take_settled`). A finish with nothing would say the same.
    var payload_buf: [protocol.worker_result_payload_max]u8 = undefined;
    const payload_len = protocol.build_worker_result(&payload_buf, .none);
    const payload = payload_buf[0..payload_len];
    simulate_worker_bytes(&worker_dispatch, slot, expired.request_id, payload);
    worker_dispatch.poll_completions(&DummyStorage{}, 100 + timeout_ticks + 1);
    try testing.expectEqual(WorkerDispatch.Entry.State.stopping, expired.state);
    try testing.expect(!expired.settled);
    try testing.expect(worker_dispatch.take_settled() == null);
    simulate_worker_result(&worker_dispatch, slot, expired.request_id, payload);
    worker_dispatch.poll_completions(&DummyStorage{}, 100 + timeout_ticks + 2);
    try testing.expectEqual(WorkerDispatch.Entry.State.stopping, expired.state);
    try testing.expect(worker_dispatch.take_completed() == null);
    try testing.expectEqual(@as(u16, 0), expired.result_len);
    const settled = worker_dispatch.take_settled().?;
    try testing.expect(settled == expired);
    try testing.expect(!worker_dispatch.idle(test_owner));
    worker_dispatch.release(settled);
    try testing.expect(worker_dispatch.idle(test_owner));
    try testing.expect(worker_dispatch.stop_overdue(100 + timeout_ticks + grace_ticks) == null);

    // Its failure operation commits: entry 4 resolves the dispatch.
    wt.append_completion(
        &wal,
        &marker,
        .create_order,
        2100,
        "",
        0,
        "",
        0,
        dispatch_id,
        .completion_failure,
        &scratch,
    );
    pending.resolve(dispatch_id);

    try testing.expectEqual(@as(u8, 0), pending.pending_count());

    // Verify recovery.
    {
        var recovered = PendingIndex{};
        var wal2 = try Wal.init(test_wal_path(), &recovered, marker.identity());
        defer wal2.deinit();

        try testing.expectEqual(@as(u8, 0), recovered.pending_count());
    }
}

// =========================================================================
// Test helpers
// =========================================================================

/// The worker process finishes its run with `payload` as its RESULT for
/// `request_id`: `[tag][request_id u64 BE][payload]`, then `done = g`.
/// An empty `payload` finishes with nothing, as a stopped run's process
/// does (`response_len` 0).
fn simulate_worker_result(
    dispatch: *WorkerDispatch,
    slot_idx: u8,
    request_id: u64,
    payload: []const u8,
) void {
    const slot = &dispatch.region.?.slots[slot_idx];
    const entry = &dispatch.entries[slot_idx];
    if (payload.len == 0) {
        shm_process.call_finish_nothing(slot, entry.assignment, entry.owner);
    } else {
        const tag = @intFromEnum(protocol.CallTag.result);
        shm_process.worker_finish(slot, entry.assignment, entry.owner, tag, request_id, payload);
    }
}

/// The worker process writes a RESULT's bytes, length and CRC, and
/// hands nothing over: no `done`.
fn simulate_worker_bytes(
    dispatch: *WorkerDispatch,
    slot_idx: u8,
    request_id: u64,
    payload: []const u8,
) void {
    const slot = &dispatch.region.?.slots[slot_idx];
    const tag = @intFromEnum(protocol.CallTag.result);
    const len = shm_process.frame_write(&slot.response, tag, request_id, payload);
    slot.header.response_len = len;
    slot.header.response_crc = @import("framework/shm_layout.zig").crc_frame(len, &slot.response);
}
