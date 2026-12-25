//! The process side of the shared-memory protocol, written once: what a
//! sidecar process does with a slot of either region. The server's side
//! is `shm_bus.zig` (requests) and `worker_dispatch.zig` (workers).
//!
//! Every Zig program that plays a sidecar process calls these and writes
//! no header word itself: the benchmark's sidecar (`zig_sidecar.zig`),
//! the simulator's (`sim_sidecar_harness.zig`) and the fuzzers and tests
//! that answer for one. So a change to the protocol is one change here,
//! beside the TypeScript process's (`packages/ts/native/shm.c`
//! for requests; `worker_slot.ts` and `worker_host.ts` for workers), which
//! takes the same steps in the same order. What a test writes that no
//! process following the protocol would (a wrong CRC, a torn answer, an
//! answer number with no answer) stays in that test, named as a fault.
//!
//! **Why a file of its own, not `shm_layout.zig`.** shm_layout is the
//! substrate both sides read (the offsets, the CRC, the sequence numbers),
//! and the server is built from it. This is one side's half, which the
//! server never runs: no file of the server's imports it, and a server
//! path that stored a process's word would be a bug that file boundary
//! makes visible.
//!
//! A slot is either region's `SlotPair` (`header`, `request`, `response`),
//! taken as `anytype`; each function says at compile time which region's
//! slot it takes (the request region's header has the state byte, the
//! worker region's does not). Nothing here reads the server's own memory:
//! a process has only the slot.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");
const shm_layout = @import("shm_layout.zig");

/// A CALL in a slot: `[tag][request_id: u64 BE][name_len: u16 BE][name][args]`
/// (`protocol.build_call`). Every slice is of the request area, read in
/// place.
pub const Call = struct {
    /// The number the server published it under (`server_seq`).
    sequence: u32,
    /// The whole frame.
    frame: []const u8,
    request_id: u64,
    name: []const u8,
    args: []const u8,
};

/// What a process finds in a slot of the request region.
pub const Taken = union(enum) {
    /// No new number: 0, the one taken last, or (`call_holds`) a number
    /// past the one held.
    none,
    /// A new number, and the slot names another process, or none.
    other,
    /// This process's, and its CRC is 0: the server has not finished
    /// writing a CALL, or withdrew it.
    empty,
    /// This process's, and not a CALL the server finished writing: a
    /// length past the area, a CRC that does not match, or a frame of
    /// another kind.
    unreadable,
    call: Call,
};

// =====================================================================
// Both regions
// =====================================================================

/// The slot's number (`server_seq`), if it is one this process has not
/// taken (`shm_layout.sequence_new`): taken from now on (`seen`). The
/// load is the acquire that the server's release of the number pairs
/// with: what the server wrote before it is visible after.
pub fn observe(slot: anytype, seen: *u32) ?u32 {
    const sequence = @atomicLoad(u32, &slot.header.server_seq, .acquire);
    if (!shm_layout.sequence_new(sequence, seen.*)) return null;
    seen.* = sequence;
    assert(sequence != 0);
    return sequence;
}

/// The slot names `process`: the CALL in it is that process's to run,
/// and no other's (`shm_layout.slot_owner_offset`).
pub fn owned(slot: anytype, process: u64) bool {
    assert(process != 0);
    return @atomicLoad(u64, &slot.header.owner, .acquire) == process;
}

/// A CALL's frame read as one, or null: too short for its header, a tag
/// that is not a CALL's, or a name past the frame.
pub fn call_parse(frame: []const u8) ?struct {
    request_id: u64,
    name: []const u8,
    args: []const u8,
} {
    const header_size = 1 + 8 + 2;
    if (frame.len < header_size) return null;
    if (frame[0] != @intFromEnum(protocol.CallTag.call)) return null;
    const name_len = std.mem.readInt(u16, frame[9..11], .big);
    if (header_size + name_len > frame.len) return null;
    return .{
        .request_id = std.mem.readInt(u64, frame[1..9], .big),
        .name = frame[header_size..][0..name_len],
        .args = frame[header_size + name_len ..],
    };
}

// =====================================================================
// The request region (`shm_bus.zig`)
// =====================================================================

/// Take the slot's CALL, as `shm.c`'s `pollDispatch` does: a new number
/// (`observe`), the slot names this process (`owned`), a CRC that is not
/// 0, a length within the area, the CRC matching, a CALL's frame. Each
/// failing step says which it was; a new number is taken whatever follows.
pub fn call_take(slot: anytype, seen: *u32, process: u64) Taken {
    comptime assert(@hasField(@TypeOf(slot.header), "slot_state"));
    const sequence = observe(slot, seen) orelse return .none;
    if (!owned(slot, process)) return .other;
    return call_read(slot, sequence);
}

/// The CALL this process took under `sequence`, if the slot still holds
/// it: for a process that answers later than it takes. `.none` when the
/// server has published another number since, `.empty` when it withdrew
/// the CALL.
pub fn call_holds(slot: anytype, sequence: u32) Taken {
    comptime assert(@hasField(@TypeOf(slot.header), "slot_state"));
    assert(sequence != 0);
    if (@atomicLoad(u32, &slot.header.server_seq, .acquire) != sequence) return .none;
    return call_read(slot, sequence);
}

fn call_read(slot: anytype, sequence: u32) Taken {
    assert(sequence != 0);
    const crc = slot.header.request_crc;
    if (crc == 0) return .empty;
    const len = slot.header.request_len;
    if (len > slot.request.len) return .unreadable;
    if (shm_layout.crc_frame(len, &slot.request) != crc) return .unreadable;
    const frame = slot.request[0..len];
    const call = call_parse(frame) orelse return .unreadable;
    return .{ .call = .{
        .sequence = sequence,
        .frame = frame,
        .request_id = call.request_id,
        .name = call.name,
        .args = call.args,
    } };
}

/// Answer the slot's CALL with the `response_len` bytes the process has
/// written in its answer area: their length, their CRC, the state byte,
/// then the answer's number (`sidecar_seq`, one more, `sequence_next`),
/// last and released, so that the server sees the rest once it sees it.
pub fn call_answer(slot: anytype, response_len: u32) void {
    comptime assert(@hasField(@TypeOf(slot.header), "slot_state"));
    assert(response_len <= slot.response.len);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
    slot.header.slot_state = .result_written;
    const answered = @atomicLoad(u32, &slot.header.sidecar_seq, .monotonic);
    @atomicStore(u32, &slot.header.sidecar_seq, shm_layout.sequence_next(answered), .release);
}

// =====================================================================
// The worker region (`worker_dispatch.zig`)
// =====================================================================
//
// A worker process answers each of the server's frames in its slot (the
// CALL, then each QUERY_RESULT) with one of its own (a QUERY, then the
// RESULT), at the number of the server's frame: `sidecar_seq` becomes
// `server_seq` (`workerSlotAnswered`, worker_slot.ts). Not one more than
// it was: a process that ended between a frame and its answer leaves the
// two apart, and the process after it could never catch up.

/// The slot waits for its process: the server's last frame in it has no
/// answer yet.
pub fn worker_turn(slot: anytype) bool {
    comptime assert(!@hasField(@TypeOf(slot.header), "slot_state"));
    const answered = @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
    return answered != @atomicLoad(u32, &slot.header.server_seq, .acquire);
}

/// Answer the server's last frame in the slot with the `response_len`
/// bytes the process has written in its answer area: their length, their
/// CRC, then the number of the frame answered, last and released. Returns
/// that number; the server's answer to a QUERY comes under the one after
/// it (`worker_query_answer`).
pub fn worker_answer(slot: anytype, response_len: u32) u32 {
    comptime assert(!@hasField(@TypeOf(slot.header), "slot_state"));
    assert(response_len <= slot.response.len);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
    const sequence = @atomicLoad(u32, &slot.header.server_seq, .acquire);
    @atomicStore(u32, &slot.header.sidecar_seq, sequence, .release);
    return sequence;
}

/// Write `[tag][request_id: u64 BE][payload]` in the answer area and
/// answer with it (`worker_answer`): a RESULT, or a QUERY. The tag is a
/// byte, not a `CallTag`, so that a test can write a frame of no kind.
pub fn worker_frame_write(slot: anytype, tag: u8, request_id: u64, payload: []const u8) u32 {
    comptime assert(!@hasField(@TypeOf(slot.header), "slot_state"));
    assert(1 + 8 + payload.len <= slot.response.len);
    slot.response[0] = tag;
    std.mem.writeInt(u64, slot.response[1..9], request_id, .big);
    if (payload.len > 0) {
        stdx.copy_disjoint(.exact, u8, slot.response[9..][0..payload.len], payload);
    }
    return worker_answer(slot, @intCast(1 + 8 + payload.len));
}

/// The answer of a run the server stopped, once its function has settled:
/// no bytes, the checksum of none, at the server's number
/// (`workerSlotStopped`, worker_slot.ts). It says only that the process
/// is free.
pub fn worker_stopped(slot: anytype) u32 {
    return worker_answer(slot, 0);
}

/// The server's frame that answers the QUERY this process answered under
/// `answered` (`worker_answer`'s number), once the server has published
/// it: its number is the one after (`sequence_next`). Null until then.
/// The frame is the request area's, as the server left it; what it says
/// is the caller's to check.
pub fn worker_query_answer(slot: anytype, answered: u32) ?[]const u8 {
    comptime assert(!@hasField(@TypeOf(slot.header), "slot_state"));
    const sequence = @atomicLoad(u32, &slot.header.server_seq, .acquire);
    if (sequence != shm_layout.sequence_next(answered)) return null;
    const len = slot.header.request_len;
    assert(len <= slot.request.len);
    return slot.request[0..len];
}

// =====================================================================
// Tests
// =====================================================================

const TestHeaderRequests = extern struct {
    server_seq: u32 = 0,
    sidecar_seq: u32 = 0,
    request_len: u32 = 0,
    response_len: u32 = 0,
    request_crc: u32 = 0,
    response_crc: u32 = 0,
    slot_state: enum(u8) { free, call_written, result_written } = .free,
    _reserved: [7]u8 = @splat(0),
    owner: u64 = 0,
    _pad: [24]u8 = @splat(0),

    comptime {
        shm_layout.assert_slot_header_layout(@This());
    }
};

const TestHeaderWorkers = extern struct {
    server_seq: u32 = 0,
    sidecar_seq: u32 = 0,
    request_len: u32 = 0,
    response_len: u32 = 0,
    request_crc: u32 = 0,
    response_crc: u32 = 0,
    _reserved: [8]u8 = @splat(0),
    owner: u64 = 0,
    _pad: [24]u8 = @splat(0),

    comptime {
        shm_layout.assert_slot_header_layout(@This());
    }
};

fn TestSlotType(comptime Header: type) type {
    return struct {
        header: Header = .{},
        request: [256]u8 = @splat(0),
        response: [256]u8 = @splat(0),

        /// What the server does to publish a frame: its bytes, length,
        /// CRC, the owner, then the next number.
        fn publish(slot: *@This(), frame: []const u8, owner: u64) void {
            stdx.copy_disjoint(.exact, u8, slot.request[0..frame.len], frame);
            slot.header.request_len = @intCast(frame.len);
            slot.header.request_crc = shm_layout.crc_frame(@intCast(frame.len), &slot.request);
            slot.header.owner = owner;
            slot.header.server_seq = shm_layout.sequence_next(slot.header.server_seq);
        }
    };
}

test call_parse {
    var buf: [128]u8 = undefined;
    const request_id: u64 = 0x0102_0304_0506_0708;
    const len = protocol.build_call(&buf, request_id, "handle_render", "args!").?;
    const call = call_parse(buf[0..len]).?;
    try std.testing.expectEqual(request_id, call.request_id);
    try std.testing.expectEqualStrings("handle_render", call.name);
    try std.testing.expectEqualStrings("args!", call.args);

    // Cut anywhere, it is not a CALL; nor is a frame of another kind.
    for (0..1 + 8 + 2 + "handle_render".len) |cut| {
        try std.testing.expect(call_parse(buf[0..cut]) == null);
    }
    buf[0] = @intFromEnum(protocol.CallTag.result);
    try std.testing.expect(call_parse(buf[0..len]) == null);
}

test "call_take: each step's refusal, and a new number taken whatever follows" {
    const process: u64 = 7;
    var slot: TestSlotType(TestHeaderRequests) = .{};
    var seen: u32 = 0;
    var frame: [64]u8 = undefined;
    const len = protocol.build_call(&frame, 42, "handle_render", "x").?;

    // A slot that has held nothing.
    try std.testing.expectEqual(Taken.none, call_take(&slot, &seen, process));

    // Another process's: taken as seen, not run.
    slot.publish(frame[0..len], process + 1);
    try std.testing.expectEqual(Taken.other, call_take(&slot, &seen, process));
    try std.testing.expectEqual(slot.header.server_seq, seen);
    try std.testing.expectEqual(Taken.none, call_take(&slot, &seen, process));

    // This process's, whole.
    slot.publish(frame[0..len], process);
    const call = call_take(&slot, &seen, process).call;
    try std.testing.expectEqual(@as(u64, 42), call.request_id);
    try std.testing.expectEqualStrings("handle_render", call.name);
    try std.testing.expectEqualStrings("x", call.args);
    try std.testing.expectEqual(slot.header.server_seq, call.sequence);
    try std.testing.expectEqual(Taken.none, call_take(&slot, &seen, process));

    // Withdrawn (CRC 0), a CRC that does not match, a length past the
    // area, a frame of another kind.
    slot.publish(frame[0..len], process);
    slot.header.request_crc = 0;
    try std.testing.expectEqual(Taken.empty, call_take(&slot, &seen, process));
    slot.publish(frame[0..len], process);
    slot.header.request_crc +%= 1;
    try std.testing.expectEqual(Taken.unreadable, call_take(&slot, &seen, process));
    slot.publish(frame[0..len], process);
    slot.header.request_len = slot.request.len + 1;
    try std.testing.expectEqual(Taken.unreadable, call_take(&slot, &seen, process));
    frame[0] = @intFromEnum(protocol.CallTag.query_result);
    slot.publish(frame[0..len], process);
    try std.testing.expectEqual(Taken.unreadable, call_take(&slot, &seen, process));
}

test "call_holds: the CALL taken, until the server moves on or withdraws it" {
    const process: u64 = 7;
    var slot: TestSlotType(TestHeaderRequests) = .{};
    var seen: u32 = 0;
    var frame: [64]u8 = undefined;
    const len = protocol.build_call(&frame, 42, "route_prefetch", "").?;
    slot.publish(frame[0..len], process);
    const sequence = call_take(&slot, &seen, process).call.sequence;

    try std.testing.expectEqual(@as(u64, 42), call_holds(&slot, sequence).call.request_id);
    slot.header.request_crc = 0;
    try std.testing.expectEqual(Taken.empty, call_holds(&slot, sequence));
    slot.publish(frame[0..len], process);
    try std.testing.expectEqual(Taken.none, call_holds(&slot, sequence));
}

test "call_answer: length, CRC and state, then one more number, across the wrap" {
    var slot: TestSlotType(TestHeaderRequests) = .{};
    slot.header.sidecar_seq = std.math.maxInt(u32);
    const len = protocol.build_result(&slot.response, 42, .success, "ok").?;
    call_answer(&slot, @intCast(len));
    try std.testing.expectEqual(@as(u32, @intCast(len)), slot.header.response_len);
    try std.testing.expectEqual(
        shm_layout.crc_frame(@intCast(len), &slot.response),
        slot.header.response_crc,
    );
    try std.testing.expectEqual(.result_written, slot.header.slot_state);
    // 0 is skipped.
    try std.testing.expectEqual(@as(u32, 1), slot.header.sidecar_seq);
    call_answer(&slot, 0);
    try std.testing.expectEqual(@as(u32, 2), slot.header.sidecar_seq);
}

test "worker: a run's turns, its QUERY answered, its RESULT, a stopped run's answer" {
    var slot: TestSlotType(TestHeaderWorkers) = .{};
    var frame: [64]u8 = undefined;
    const process: u64 = 9;

    const len = protocol.build_call(&frame, 5, "charge", "").?;
    slot.publish(frame[0..len], process);
    try std.testing.expect(owned(&slot, process));
    try std.testing.expect(worker_turn(&slot));

    // A QUERY, answered at the CALL's number: the server's turn.
    const answered = worker_frame_write(&slot, @intFromEnum(protocol.CallTag.query), 5, "q");
    try std.testing.expectEqual(slot.header.server_seq, answered);
    try std.testing.expectEqual(answered, slot.header.sidecar_seq);
    try std.testing.expect(!worker_turn(&slot));
    try std.testing.expect(worker_query_answer(&slot, answered) == null);
    try std.testing.expectEqual(@as(u32, 1 + 8 + 1), slot.header.response_len);
    try std.testing.expectEqual(shm_layout.crc_frame(10, &slot.response), slot.header.response_crc);

    // Its QUERY_RESULT, under the next number: the process's turn again.
    const query_result_len = protocol.build_query_result(&frame, 5, 0, "rows").?;
    slot.publish(frame[0..query_result_len], process);
    const query_result = worker_query_answer(&slot, answered).?;
    try std.testing.expectEqualSlices(u8, frame[0..query_result_len], query_result);
    try std.testing.expect(worker_turn(&slot));

    // The RESULT, at that number.
    const result = worker_frame_write(&slot, @intFromEnum(protocol.CallTag.result), 5, "\x00");
    try std.testing.expectEqual(slot.header.server_seq, result);
    try std.testing.expect(!worker_turn(&slot));

    // A stopped run's answer: no bytes, the checksum of none.
    slot.publish(frame[0..len], process);
    slot.header.owner = 0;
    try std.testing.expect(!owned(&slot, process));
    _ = worker_stopped(&slot);
    try std.testing.expectEqual(@as(u32, 0), slot.header.response_len);
    try std.testing.expectEqual(shm_layout.crc_frame(0, &slot.response), slot.header.response_crc);
    try std.testing.expect(!worker_turn(&slot));
}

test "observe: equality, not order, across the wrap" {
    var slot: TestSlotType(TestHeaderWorkers) = .{};
    var seen: u32 = std.math.maxInt(u32);
    slot.header.server_seq = std.math.maxInt(u32);
    try std.testing.expect(observe(&slot, &seen) == null);
    slot.header.server_seq = shm_layout.sequence_next(slot.header.server_seq);
    try std.testing.expectEqual(@as(?u32, 1), observe(&slot, &seen));
    try std.testing.expectEqual(@as(u32, 1), seen);
    try std.testing.expect(observe(&slot, &seen) == null);
}
