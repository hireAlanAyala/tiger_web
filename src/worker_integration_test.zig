//! Worker integration test — exercises the full dispatch → completion lifecycle.
//!
//! Tests the path: pending dispatch → WorkerDispatch CALL → simulated RESULT
//! → tick takes completion → WAL completion entry → pending index resolved.
//!
//! Uses anonymous mmap (no /dev/shm) for the worker SHM and a temp WAL file.
//! No sidecar, no SimIO — tests the worker infrastructure in isolation.

const std = @import("std");
const stdx = @import("stdx");
const testing = std.testing;
const assert = std.debug.assert;
const wal_mod = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const wt = @import("wal_testing.zig");
const wd_mod = @import("framework/worker_dispatch.zig");
const constants = @import("framework/constants.zig");
const protocol = @import("framework/protocol.zig");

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

    /// Everything here writes: a handler that dispatches, and a
    /// worker's completion.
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
    return "/tmp/tiger_worker_integration_test.wal";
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

/// The sidecar process these tests give their workers to.
const test_owner: u64 = 0x51DE;

test "worker lifecycle: dispatch → CALL → RESULT → WAL completion → pending resolved" {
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

    // Scan pending index for .pending entries, dispatch via SHM.
    const slot = worker_dispatch.acquire_slot().?;
    const pd_mut = pending.find_mut(dispatch_id).?;
    worker_dispatch.dispatch(
        slot,
        pd_mut.name[0..pd_mut.name_len],
        pd_mut.args[0..pd_mut.args_len],
        dispatch_id,
        test_owner,
        100, // tick
        constants.worker_timeout_default_ticks,
    );
    pd_mut.state = .in_flight;

    try testing.expectEqual(pd.PendingDispatch.State.in_flight, pd_mut.state);

    // --- Phase 3: Simulate sidecar worker RESULT ---
    simulate_worker_result(
        &worker_dispatch,
        slot,
        worker_dispatch.entries[slot].request_id,
        .success,
        "result_json",
    );

    // Poll for completions.
    worker_dispatch.poll_completions(&DummyStorage{}, 0);
    try testing.expectEqual(
        WorkerDispatch.Entry.State.completed,
        worker_dispatch.entries[slot].state,
    );

    // --- Phase 4: Process completion — WAL entry + pending resolve ---
    const completed = worker_dispatch.take_completed().?;
    try testing.expect(dispatch_id.eql(completed.dispatch_id()));

    // Record WAL completion entry.
    wt.append_completion(
        &wal,
        &marker,
        .create_order, // operation (would be completion op in real code)
        1001, // timestamp
        "", // no writes (completion handler writes come from sidecar)
        0,
        "", // and dispatches nothing further
        0,
        dispatch_id,
        .completion,
        &scratch,
    );

    // Resolve pending index.
    pending.resolve(dispatch_id, .completed);
    worker_dispatch.release(completed);

    // --- Phase 5: Verify final state ---
    try testing.expectEqual(@as(u8, 0), pending.pending_count());
    try testing.expect(pending.find(dispatch_id) == null);
    worker_dispatch.invariants();

    // --- Phase 6: Verify WAL recovery rebuilds correctly ---
    {
        var recovered_pending = PendingIndex{};
        var wal2 = try Wal.init(test_wal_path(), &recovered_pending, marker.identity());
        defer wal2.deinit();

        // The dispatch was completed — recovery should find zero pending.
        try testing.expectEqual(@as(u8, 0), recovered_pending.pending_count());
    }
}

test "worker lifecycle: dispatch → deadline → no completion commits → WAL dead" {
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
    const timeout_ticks = constants.worker_timeout_default_ticks;
    worker_dispatch.dispatch(slot, name, "", dispatch_id, test_owner, 100, timeout_ticks);
    pd_mut.state = .in_flight;

    // No RESULT: past the deadline the dispatch ends as dead, and
    // waits for its completion handler like an answered one.
    const expired = worker_dispatch.expire_past_deadline(100 + timeout_ticks + 1).?;
    try testing.expect(dispatch_id.eql(expired.dispatch_id()));
    try testing.expectEqual(protocol.WorkerOutcome.no_answer, expired.outcome);
    const entry = worker_dispatch.take_completed().?;
    try testing.expect(entry == expired);

    // That handler never commits (the server gives up after a fixed
    // number of deliveries): the dispatch's end is a dead entry.
    wal.append_dead_dispatch(.create_order, 2100, dispatch_id, &scratch);
    pending.resolve(dispatch_id, .dead);
    worker_dispatch.release(entry);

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

fn simulate_worker_result(
    dispatch: *WorkerDispatch,
    slot_idx: u8,
    request_id: u64,
    flag: wd_mod.ResultFlag,
    data: []const u8,
) void {
    const region = dispatch.region.?;
    var s = &region.slots[slot_idx];

    const pos = protocol.build_result(
        &s.response,
        request_id,
        @enumFromInt(@intFromEnum(flag)),
        data,
    ).?;

    const response_len: u32 = @intCast(pos);
    s.header.response_len = response_len;

    var crc = std.hash.crc.Crc32.init();
    crc.update(std.mem.asBytes(&response_len));
    crc.update(s.response[0..response_len]);
    s.header.response_crc = crc.final();

    @atomicStore(u32, &s.header.sidecar_seq, dispatch.server_seqs[slot_idx], .release);
}
