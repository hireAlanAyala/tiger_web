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
//! answer with no length) stays in that test, named as a fault.
//!
//! The request region follows rule H, the hand-off (`shm_layout.zig`):
//! a process holds a slot from the assignment it takes to the `done` it
//! stores, reads only its own copy of the CALL, and stores nothing and
//! reads nothing of the slot after `done`. The worker region still speaks
//! the sequence numbers.
//!
//! **Why a file of its own, not `shm_layout.zig`.** shm_layout is the
//! substrate both sides read (the offsets, the CRC, the numbers),
//! and the server is built from it. This is one side's half, which the
//! server never runs: no file of the server's imports it, and a server
//! path that stored a process's word would be a bug that file boundary
//! makes visible.
//!
//! A slot is either region's `SlotPair` (`header`, `request`, `response`),
//! taken as `anytype`; each function says at compile time which region's
//! slot it takes (the request region's header is
//! `shm_layout.HandoffSlotHeader`, the worker region's is not). Nothing
//! here reads the server's own memory: a process has only the slot.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("protocol.zig");
const shm_layout = @import("shm_layout.zig");

/// A CALL a process took: `[tag][request_id: u64 BE][name_len: u16 BE][name][args]`
/// (`protocol.build_call`). Every slice is of the process's own copy,
/// never of shared memory.
pub const Call = struct {
    /// The `assignment` value it came under. The slot is the process's
    /// until it stores this value in `done`.
    assignment: u64,
    /// The whole frame.
    frame: []const u8,
    request_id: u64,
    name: []const u8,
    args: []const u8,
};

/// What a process keeps of each slot of the request region, in its own
/// memory (rule H): `seen`, the assignment it looked at most recently,
/// and `ran`, the request id it ran most recently in that slot.
pub const Holder = struct {
    seen: u64 = 0,
    ran: u64 = 0,
};

/// Why a process finished an assignment with nothing, at once, as it
/// took it.
pub const Finished = enum {
    /// Its length past the area, a CRC that does not match its copy, or
    /// a frame that is not a CALL: not a CALL the server finished writing.
    unreadable,
    /// The CALL's request id is the one this process ran last on the
    /// slot. Under rule H it cannot happen; a second check.
    ran_already,
    /// The server gave it up (`cancel = g`) before it ran.
    cancelled,
};

/// What a process finds in a slot of the request region.
pub const Taken = union(enum) {
    /// No new assignment: 0, the one judged last, or one that changed
    /// between the loads (looked at again at the next poll).
    none,
    /// A new assignment, for another process.
    other,
    /// This process's, finished with nothing as it was taken: the slot
    /// is the server's again.
    finished: Finished,
    /// This process's, to run: it holds the slot until it finishes
    /// (`call_answer`, `call_finish_nothing`).
    call: Call,
};

// =====================================================================
// The request region (`shm_bus.zig`): rule H
// =====================================================================

/// Take the slot's assignment, as `shm.c`'s `pollDispatch` does:
///   1. load `assignment`: 0, or `seen`, is nothing new;
///   2. load `owner`;
///   3. load `assignment` again: another number means the two loads
///      straddle a reclaim and a publish, and `owner` may be the later
///      one's: nothing now, and looked at again (`seen` untouched);
///   4. `seen` = it; another `owner` is another process's;
///   5. copy `request_len` bytes into `buf`, the process's own, and
///      check the length, the CRC and the tag on the copy;
///   6. a request id equal to the last run there (`ran`) is not run;
///   7. `cancel` equal to it is not run;
///   8. the CALL, to run, from the copy.
/// At 5, 6 and 7 the process finishes with nothing (`done = g`) before
/// it returns.
pub fn call_take(slot: anytype, holder: *Holder, process: u64, buf: []u8) Taken {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    assert(buf.len >= slot.request.len);
    const assignment = @atomicLoad(u64, &slot.header.assignment, .seq_cst);
    if (assignment == 0 or assignment == holder.seen) return .none;
    assert(process != 0);
    const owner = @atomicLoad(u64, &slot.header.owner, .seq_cst);
    if (@atomicLoad(u64, &slot.header.assignment, .seq_cst) != assignment) return .none;
    holder.seen = assignment;
    if (owner != process) return .other;

    const request_len = slot.header.request_len;
    const request_crc = slot.header.request_crc;
    if (request_len > slot.request.len) return finished(slot, assignment, process, .unreadable);
    const frame = buf[0..request_len];
    stdx.copy_disjoint(.exact, u8, frame, slot.request[0..request_len]);
    if (shm_layout.crc_frame(request_len, frame) != request_crc) {
        return finished(slot, assignment, process, .unreadable);
    }
    const call = call_parse(frame) orelse return finished(slot, assignment, process, .unreadable);
    if (call.request_id == holder.ran) return finished(slot, assignment, process, .ran_already);
    holder.ran = call.request_id;
    if (call_cancelled(slot, assignment)) return finished(slot, assignment, process, .cancelled);
    return .{ .call = .{
        .assignment = assignment,
        .frame = frame,
        .request_id = call.request_id,
        .name = call.name,
        .args = call.args,
    } };
}

/// A take refused (a frame it cannot read, a request it ran, a CALL
/// given up): finished with nothing. Out of line because it is the
/// rare path, and so that the take's own loads are one function's,
/// which the disassembly check counts exactly
/// (`src/scripts/handoff_checks.sh disasm`).
noinline fn finished(slot: anytype, assignment: u64, process: u64, why: Finished) Taken {
    call_finish_nothing(slot, assignment, process);
    return .{ .finished = why };
}

/// The CALL of assignment `assignment`, which this process took and
/// still holds, copied again into `buf`: for a process that answers
/// later than it takes. The request area is not rewritten while a
/// process holds the slot, so the copy is the one taken. Null when the
/// server gave it up since (`call_cancelled`): the process has then
/// finished with nothing, and the slot is the server's.
pub fn call_again(slot: anytype, assignment: u64, process: u64, buf: []u8) ?Call {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    assert(assignment != 0);
    assert(buf.len >= slot.request.len);
    // Pair: until `done` (or a reap) the slot cannot go back to the server.
    assert(@atomicLoad(u64, &slot.header.assignment, .seq_cst) == assignment);
    assert(@atomicLoad(u64, &slot.header.owner, .seq_cst) == process);
    if (call_cancelled(slot, assignment)) {
        call_finish_nothing(slot, assignment, process);
        return null;
    }
    const request_len = slot.header.request_len;
    assert(request_len <= slot.request.len);
    const frame = buf[0..request_len];
    stdx.copy_disjoint(.exact, u8, frame, slot.request[0..request_len]);
    assert(shm_layout.crc_frame(request_len, frame) == slot.header.request_crc);
    const call = call_parse(frame).?;
    return .{
        .assignment = assignment,
        .frame = frame,
        .request_id = call.request_id,
        .name = call.name,
        .args = call.args,
    };
}

/// Whether the server gave up assignment `assignment` (`cancel`): the
/// process may finish with nothing, and still holds the slot until it
/// does.
pub fn call_cancelled(slot: anytype, assignment: u64) bool {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    assert(assignment != 0);
    return @atomicLoad(u64, &slot.header.cancel, .seq_cst) == assignment;
}

/// Finish assignment `assignment` with the `response_len` bytes the
/// process has written in its answer area: their length, their CRC,
/// both read back, then `done = g`, last. Once `done` is stored the
/// process neither writes nor reads the slot: by then it can belong to
/// someone else.
pub fn call_answer(slot: anytype, assignment: u64, process: u64, response_len: u32) void {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    assert(response_len > 0);
    assert(response_len <= slot.response.len);
    const crc = shm_layout.crc_frame(response_len, &slot.response);
    finish(slot, assignment, process, response_len, crc);
}

/// Finish assignment `assignment` with nothing: a length of 0, then
/// `done = g`. What a process stores for a CALL it could not read, did
/// not run (cancelled), or gave up on itself.
pub fn call_finish_nothing(slot: anytype, assignment: u64, process: u64) void {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    finish(slot, assignment, process, 0, shm_layout.crc_frame(0, &slot.response));
}

fn finish(slot: anytype, assignment: u64, process: u64, response_len: u32, response_crc: u32) void {
    assert(assignment != 0);
    assert(process != 0);
    // While a process holds a slot the server stores only `cancel`, so
    // `assignment` and `owner` must still be ours. If they are not, the
    // server is broken, and storing anything now could do harm: stop.
    if (@atomicLoad(u64, &slot.header.assignment, .seq_cst) != assignment or
        @atomicLoad(u64, &slot.header.owner, .seq_cst) != process)
    {
        @panic("shm process: a slot taken from this process before it finished");
    }
    // Not finished already: a second finish would store into a slot that
    // may be another's.
    assert(@atomicLoad(u64, &slot.header.done, .seq_cst) != assignment);
    slot.header.response_len = response_len;
    slot.header.response_crc = response_crc;
    // Read back before `done`, never after.
    assert(slot.header.response_len == response_len);
    assert(slot.header.response_crc == response_crc);
    @atomicStore(u64, &slot.header.done, assignment, .seq_cst);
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

/// The request region as a process maps it: every byte from a
/// read-write descriptor, then the region's header and each slot's
/// request area mapped again over themselves (`MAP_FIXED`) from a
/// second descriptor, opened read-only, and read-only. Any code in the
/// process that stores into a request area faults, and no `mprotect`
/// call can make the area writable again: the kernel refuses
/// `PROT_WRITE` for a shared map whose descriptor lacks write access.
/// Every piece starts on a 64 KiB boundary
/// (`shm_layout.handoff_block_size`), so each is a map of its own on
/// every supported kernel. Both descriptors are closed once mapped.
/// Correctness never depends on this map: it only makes a buggy
/// adapter's stray store crash instead of quietly corrupting a later
/// CALL.
pub const RequestsMap = struct {
    pub const SlotPair = shm_layout.HandoffSlotType(protocol.frame_max);

    memory: []align(std.heap.page_size_min) u8,
    slots: []SlotPair,

    pub const Error = error{
        ShmOpenFailed,
        NotTheSameRegion,
        RegionTooSmall,
        FrameMaxNotOurs,
        SlotCountInvalid,
        MapFailed,
    };

    /// Map the request region `name` (without its leading `/`). The
    /// region's `frame_max` must be this build's, its `slot_count` 1 to
    /// `slots_max`, and its file as long as both say: a shorter one
    /// would fault at the first touch, not fail here.
    pub fn open(name: []const u8, slots_max: u16) Error!RequestsMap {
        assert(name.len > 0);
        assert(slots_max > 0);
        var path_buf: [128]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "/{s}", .{name}) catch
            return error.ShmOpenFailed;
        const fd_write = std.c.shm_open(path.ptr, @bitCast(std.posix.O{ .ACCMODE = .RDWR }), 0);
        if (fd_write < 0) return error.ShmOpenFailed;
        defer std.posix.close(fd_write);

        const fd_read = std.c.shm_open(path.ptr, @bitCast(std.posix.O{ .ACCMODE = .RDONLY }), 0);
        if (fd_read < 0) return error.ShmOpenFailed;
        defer std.posix.close(fd_read);

        // The two opens are one object: a name unlinked and created
        // again between them would give two.
        const stat_write = std.posix.fstat(fd_write) catch return error.ShmOpenFailed;
        const stat_read = std.posix.fstat(fd_read) catch return error.ShmOpenFailed;
        if (stat_write.ino != stat_read.ino or stat_write.dev != stat_read.dev) {
            return error.NotTheSameRegion;
        }
        const block = shm_layout.handoff_block_size;
        const size: u64 = @intCast(stat_write.size);
        if (size < block) return error.RegionTooSmall;

        const header_map = std.posix.mmap(
            null,
            block,
            std.posix.PROT.READ,
            .{ .TYPE = .SHARED },
            fd_read,
            0,
        ) catch return error.MapFailed;
        const header: *const shm_layout.RegionHeader = @ptrCast(header_map.ptr);
        const slot_count = header.slot_count;
        const frame_max = header.frame_max;
        std.posix.munmap(header_map);
        if (frame_max != protocol.frame_max) return error.FrameMaxNotOurs;
        if (slot_count == 0 or slot_count > slots_max) return error.SlotCountInvalid;
        const total = block + @as(usize, slot_count) * @sizeOf(SlotPair);
        if (size < total) return error.RegionTooSmall;

        const memory = std.posix.mmap(
            null,
            total,
            std.posix.PROT.READ | std.posix.PROT.WRITE,
            .{ .TYPE = .SHARED },
            fd_write,
            0,
        ) catch return error.MapFailed;
        errdefer std.posix.munmap(memory);
        // The region's header: the server's alone to write.
        try map_read_only(memory, 0, block, fd_read);
        for (0..slot_count) |index| {
            const offset = block + index * @sizeOf(SlotPair) + @offsetOf(SlotPair, "request");
            try map_read_only(memory, offset, protocol.frame_max, fd_read);
        }
        const slots: [*]SlotPair = @ptrCast(@alignCast(memory.ptr + block));
        return .{ .memory = memory, .slots = slots[0..slot_count] };
    }

    fn map_read_only(
        memory: []align(std.heap.page_size_min) u8,
        offset: usize,
        len: usize,
        fd_read: std.posix.fd_t,
    ) Error!void {
        assert(offset % shm_layout.handoff_block_size == 0);
        assert(offset + len <= memory.len);
        const at: [*]align(std.heap.page_size_min) u8 = @alignCast(memory.ptr + offset);
        const mapped = std.posix.mmap(
            at,
            len,
            std.posix.PROT.READ,
            .{ .TYPE = .SHARED, .FIXED = true },
            fd_read,
            offset,
        ) catch return error.MapFailed;
        if (mapped.ptr != at) return error.MapFailed;
    }

    pub fn close(map: *RequestsMap) void {
        std.posix.munmap(map.memory);
        map.* = undefined;
    }
};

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

/// The slot's number (`server_seq`), if it is one this process has not
/// taken (`shm_layout.sequence_new`): taken from now on (`seen`). The
/// load is the acquire that the server's release of the number pairs
/// with: what the server wrote before it is visible after.
pub fn observe(slot: anytype, seen: *u32) ?u32 {
    comptime assert(@TypeOf(slot.header) != shm_layout.HandoffSlotHeader);
    const sequence = @atomicLoad(u32, &slot.header.server_seq, .acquire);
    if (!shm_layout.sequence_new(sequence, seen.*)) return null;
    seen.* = sequence;
    assert(sequence != 0);
    return sequence;
}

/// The slot names `process`: the run in it is that process's, and no
/// other's (`shm_layout.slot_owner_offset`).
pub fn owned(slot: anytype, process: u64) bool {
    comptime assert(@TypeOf(slot.header) != shm_layout.HandoffSlotHeader);
    assert(process != 0);
    return @atomicLoad(u64, &slot.header.owner, .acquire) == process;
}

/// The slot waits for its process: the server's last frame in it has no
/// answer yet.
pub fn worker_turn(slot: anytype) bool {
    comptime assert(@TypeOf(slot.header) != shm_layout.HandoffSlotHeader);
    const answered = @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
    return answered != @atomicLoad(u32, &slot.header.server_seq, .acquire);
}

/// Answer the server's last frame in the slot with the `response_len`
/// bytes the process has written in its answer area: their length, their
/// CRC, then the number of the frame answered, last and released. Returns
/// that number; the server's answer to a QUERY comes under the one after
/// it (`worker_query_answer`).
pub fn worker_answer(slot: anytype, response_len: u32) u32 {
    comptime assert(@TypeOf(slot.header) != shm_layout.HandoffSlotHeader);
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
    comptime assert(@TypeOf(slot.header) != shm_layout.HandoffSlotHeader);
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
    comptime assert(@TypeOf(slot.header) != shm_layout.HandoffSlotHeader);
    const sequence = @atomicLoad(u32, &slot.header.server_seq, .acquire);
    if (sequence != shm_layout.sequence_next(answered)) return null;
    const len = slot.header.request_len;
    assert(len <= slot.request.len);
    return slot.request[0..len];
}

// =====================================================================
// Tests
// =====================================================================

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

/// The server's side, for the tests of the two together: the request
/// region's bus on anonymous memory, its callbacks recorded.
const TestBus = @import("shm_bus.zig").SharedMemoryBusType(.{ .slot_count = 2 });

const TestServer = struct {
    bus: TestBus = .{},
    answers: u32 = 0,
    broken: u32 = 0,
    answer_last: [64]u8 = undefined,
    answer_last_len: usize = 0,
    /// Publish a CALL for `republish` on the slot from inside the
    /// callback, as the server's two round trips do.
    republish: ?struct { owner: u64, request_id: u64 } = null,

    fn create(server: *TestServer) void {
        server.bus.create_test(on_frame, on_broken, server);
    }

    fn on_frame(context: *anyopaque, slot_index: u8, frame: []const u8) void {
        const server: *TestServer = @ptrCast(@alignCast(context));
        server.answers += 1;
        assert(frame.len <= server.answer_last.len);
        stdx.copy_disjoint(.exact, u8, server.answer_last[0..frame.len], frame);
        server.answer_last_len = frame.len;
        if (server.republish) |next| {
            server.republish = null;
            server.publish(slot_index, next.request_id, next.owner);
        }
    }

    fn on_broken(context: *anyopaque, _: u8) void {
        const server: *TestServer = @ptrCast(@alignCast(context));
        server.broken += 1;
    }

    fn publish(server: *TestServer, slot_index: u8, request_id: u64, owner: u64) void {
        const request = server.bus.get_slot_request_buf(slot_index).?;
        const len = protocol.build_call(request, request_id, "handle_render", "args").?;
        server.bus.finalize_slot_send(slot_index, @intCast(len), owner);
    }

    fn slot(server: *TestServer, slot_index: u8) *TestBus.SlotPair {
        return &server.bus.region.?.slots[slot_index];
    }

    fn assignment(server: *TestServer, slot_index: u8) u64 {
        return @atomicLoad(u64, &server.slot(slot_index).header.assignment, .seq_cst);
    }
};

/// A process's side of one slot: its holder and its own buffer.
const TestProcess = struct {
    id: u64,
    holder: Holder = .{},
    buf: [protocol.frame_max]u8 = undefined,

    fn take(process: *TestProcess, slot: *TestBus.SlotPair) Taken {
        return call_take(slot, &process.holder, process.id, &process.buf);
    }

    fn answer(process: *TestProcess, slot: *TestBus.SlotPair, call: Call) void {
        const len = protocol.build_result(&slot.response, call.request_id, .success, "ok").?;
        call_answer(slot, call.assignment, process.id, @intCast(len));
    }
};

test "rule H: publish, answer, publish again on one slot" {
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const p = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(p);

    p.* = .{ .id = 7 };

    // 1. Frame, length, CRC; owner = P; assignment = 128. Before the
    // last store P would read 0; after it, its own.
    try std.testing.expectEqual(Taken.none, p.take(server.slot(0)));
    server.publish(0, 41, p.id);
    try std.testing.expectEqual(@as(u64, 128), server.assignment(0));
    try std.testing.expect(!server.bus.slot_available(0));

    // 2. P loads 128, owner P, 128 again: its own. It copies and checks.
    const call = p.take(server.slot(0)).call;
    try std.testing.expectEqual(@as(u64, 128), call.assignment);
    try std.testing.expectEqual(@as(u64, 41), call.request_id);
    try std.testing.expectEqual(@as(u64, 128), p.holder.seen);
    // The copy is the process's own memory, not the request area.
    try std.testing.expect(call.frame.ptr == &p.buf);
    // The server, polling before done, reads nothing.
    server.bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 0), server.answers);

    // 3. Answer, length, CRC; done = 128.
    p.answer(server.slot(0), call);
    try std.testing.expectEqual(@as(u64, 128), server.slot(0).header.done);

    // 4. The server loads done 128: copies, checks; assignment = 0; the
    // callback gets the copy. 5. It publishes at once: 256.
    server.republish = .{ .owner = p.id, .request_id = 42 };
    server.bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 1), server.answers);
    try std.testing.expectEqual(@as(u64, 256), server.assignment(0));

    // P: 256 is new; it takes it.
    const again = p.take(server.slot(0)).call;
    try std.testing.expectEqual(@as(u64, 256), again.assignment);
    try std.testing.expectEqual(@as(u64, 42), again.request_id);
    try std.testing.expectEqual(Taken.none, p.take(server.slot(0)));
}

test "rule H: a CALL given up keeps its slot from the next CALL until done" {
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const p = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(p);

    const r = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(r);

    p.* = .{ .id = 7 };
    r.* = .{ .id = 8 };

    // Both orders of P's finish: with its answer (it ran), with nothing
    // (it saw the cancellation first).
    for ([_]bool{ true, false }, 0..) |ran, round| {
        const request_id: u64 = 51 + 10 * round;
        // 1. Published for P; the client closes: cancel = g.
        server.publish(0, request_id, p.id);
        const assignment = server.assignment(0);
        const call: ?Call = if (ran) p.take(server.slot(0)).call else null;
        server.bus.release(0);
        try std.testing.expectEqual(assignment, server.slot(0).header.cancel);
        try std.testing.expect(server.bus.slot_abandoned(0));
        // No new CALL can have the slot before done.
        try std.testing.expect(!server.bus.slot_available(0));
        server.bus.poll_responses();
        try std.testing.expect(!server.bus.slot_available(0));
        // R sees another's.
        try std.testing.expectEqual(Taken.other, r.take(server.slot(0)));

        // 2. P finishes.
        if (call) |taken| {
            try std.testing.expect(call_cancelled(server.slot(0), taken.assignment));
            p.answer(server.slot(0), taken);
        } else {
            try std.testing.expectEqual(Taken{ .finished = .cancelled }, p.take(server.slot(0)));
        }
        try std.testing.expectEqual(assignment, server.slot(0).header.done);

        // 3. done == g: nothing read; assignment = 0.
        server.bus.poll_responses();
        try std.testing.expectEqual(@as(u32, 0), server.answers);
        try std.testing.expectEqual(@as(u32, 0), server.broken);
        try std.testing.expectEqual(@as(u64, 0), server.assignment(0));
        try std.testing.expect(server.bus.slot_available(0));

        // 4. Published for R: P finds it is not its own; R takes it.
        server.publish(0, request_id + 1, r.id);
        try std.testing.expectEqual(Taken.other, p.take(server.slot(0)));
        const call_r = r.take(server.slot(0)).call;
        try std.testing.expectEqual(request_id + 1, call_r.request_id);
        r.answer(server.slot(0), call_r);
        server.bus.poll_responses();
        try std.testing.expectEqual(@as(u32, 1), server.answers);
        server.answers = 0;
    }
}

test "rule H, the stale writer: a process late on a CALL given up cannot answer another's" {
    // The stale writer, before rule H: Q runs a CALL, the client
    // closes, and on the sequence protocol the slot went at once to R;
    // Q's late answer then stood where R's was read, R's answer was
    // lost, and R, which did nothing wrong, was killed at the time limit. Under rule H the
    // slot stays Q's until Q stores done, so R's CALL is published only
    // after Q's last store, and the answer read is R's.
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const q = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(q);

    const r = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(r);

    q.* = .{ .id = 7 };
    r.* = .{ .id = 8 };

    server.publish(0, 61, q.id);
    const call_q = q.take(server.slot(0)).call;
    server.bus.release(0);
    // The server cannot publish R's CALL here: the slot is Q's.
    try std.testing.expect(!server.bus.slot_available(0));
    // Q answers late: into its own slot, which nobody reads.
    q.answer(server.slot(0), call_q);
    server.bus.poll_responses();
    try std.testing.expect(server.bus.slot_available(0));
    // Now R's.
    server.publish(0, 62, r.id);
    const call_r = r.take(server.slot(0)).call;
    r.answer(server.slot(0), call_r);
    server.bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 1), server.answers);
    try std.testing.expectEqual(@as(u32, 0), server.broken);
    try std.testing.expectEqual(
        @as(u64, 62),
        std.mem.readInt(u64, server.answer_last[1..9], .big),
    );
}

test "rule H, a finished answer that is not whole fails its CALL at once" {
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const p = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(p);

    p.* = .{ .id = 7 };

    const Fault = enum { nothing, crc, request_id, length };
    for (std.enums.values(Fault), 1..) |fault, broken| {
        server.publish(1, 70 + broken, p.id);
        const call = p.take(server.slot(1)).call;
        const slot = server.slot(1);
        switch (fault) {
            .nothing => call_finish_nothing(slot, call.assignment, p.id),
            .crc => {
                p.answer(slot, call);
                // A fault no process following the protocol stores.
                slot.header.response_crc +%= 1;
            },
            .request_id => {
                const other_id = call.request_id + 1;
                const len = protocol.build_result(&slot.response, other_id, .success, "").?;
                call_answer(slot, call.assignment, p.id, @intCast(len));
            },
            .length => {
                p.answer(slot, call);
                slot.header.response_len = protocol.frame_max + 1;
            },
        }
        server.bus.poll_responses();
        try std.testing.expectEqual(@as(u32, @intCast(broken)), server.broken);
        try std.testing.expectEqual(@as(u32, 0), server.answers);
        // Reclaimed: the process said it had finished.
        try std.testing.expect(server.bus.slot_available(1));
    }
}

test "call_take: each step's refusal, finished with nothing where the slot is this process's" {
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const p = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(p);

    p.* = .{ .id = 7 };
    const slot = server.slot(0);

    // A slot that has held nothing.
    try std.testing.expectEqual(Taken.none, p.take(slot));

    // Another process's: judged, not run, not finished.
    server.publish(0, 80, p.id + 1);
    try std.testing.expectEqual(Taken.other, p.take(slot));
    try std.testing.expectEqual(server.assignment(0), p.holder.seen);
    try std.testing.expectEqual(Taken.none, p.take(slot));
    try std.testing.expectEqual(@as(u64, 0), slot.header.done);
    server.bus.release(0);
    call_finish_nothing(slot, server.assignment(0), p.id + 1);
    server.bus.poll_responses();

    // A CRC that does not match, a length past the area, a frame of
    // another kind: finished with nothing, and the server's CALL fails.
    const Fault = enum { crc, length, tag };
    for (std.enums.values(Fault), 1..) |fault, broken| {
        server.publish(0, 80 + broken, p.id);
        switch (fault) {
            .crc => slot.header.request_crc +%= 1,
            .length => slot.header.request_len = protocol.frame_max + 1,
            .tag => {
                slot.request[0] = @intFromEnum(protocol.CallTag.query_result);
                slot.header.request_crc =
                    shm_layout.crc_frame(slot.header.request_len, &slot.request);
            },
        }
        try std.testing.expectEqual(Taken{ .finished = .unreadable }, p.take(slot));
        try std.testing.expectEqual(server.assignment(0), slot.header.done);
        try std.testing.expectEqual(@as(u32, 0), slot.header.response_len);
        server.bus.poll_responses();
        try std.testing.expectEqual(@as(u32, @intCast(broken)), server.broken);
    }

    // The once-only guard: a new assignment of the request id run last.
    server.publish(0, 90, p.id);
    p.answer(slot, p.take(slot).call);
    server.bus.poll_responses();
    server.publish(0, 90, p.id);
    try std.testing.expectEqual(Taken{ .finished = .ran_already }, p.take(slot));
    server.bus.poll_responses();

    // Cancelled before it ran.
    server.publish(0, 91, p.id);
    server.bus.release(0);
    try std.testing.expectEqual(Taken{ .finished = .cancelled }, p.take(slot));
    server.bus.poll_responses();
    try std.testing.expect(server.bus.slot_available(0));
}

test "rule H, a process gone holds its slot until its reap, and one that finished does not" {
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const p = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(p);

    p.* = .{ .id = 7 };

    // Gone before done: held through its release, free at its reap.
    server.publish(0, 100, p.id);
    _ = p.take(server.slot(0)).call;
    const gone = server.bus.process_gone(p.id);
    try std.testing.expect(gone.isSet(0));
    server.bus.release(0);
    try std.testing.expect(server.bus.slot_held(0));
    server.bus.poll_responses();
    try std.testing.expect(!server.bus.slot_available(0));
    server.bus.process_reaped(p.id);
    try std.testing.expect(server.bus.slot_available(0));
    try std.testing.expectEqual(@as(u64, 0), server.assignment(0));

    // Gone after done: it stores nothing more; free at the release.
    server.publish(1, 101, p.id);
    p.answer(server.slot(1), p.take(server.slot(1)).call);
    try std.testing.expect(server.bus.process_gone(p.id).count() == 0);
    server.bus.poll_responses();
    // Its answer is not read: the server gave up on it.
    try std.testing.expectEqual(@as(u32, 0), server.answers);
    try std.testing.expect(!server.bus.slot_available(1));
    server.bus.release(1);
    try std.testing.expect(server.bus.slot_available(1));
}

test "rule H, the CALL's limit runs per bus slot, through its give-up" {
    var server: TestServer = .{};
    server.create();
    defer server.bus.deinit();

    const limit = 10;
    server.bus.ticks_set(5);
    server.publish(0, 110, 7);
    server.bus.ticks_set(9);
    server.bus.release(0);
    try std.testing.expect(!server.bus.overdue(0, limit));
    server.bus.ticks_set(14);
    try std.testing.expect(!server.bus.overdue(0, limit));
    server.bus.ticks_set(15);
    try std.testing.expect(server.bus.overdue(0, limit));
    // Its kill asked: gone, the limit is not passed again.
    _ = server.bus.process_gone(7);
    try std.testing.expect(!server.bus.overdue(0, limit));
    try std.testing.expectEqual(@as(u8, 1), server.bus.slots_held_by(7));
    server.bus.process_reaped(7);
    try std.testing.expectEqual(@as(u8, 0), server.bus.slots_held_by(7));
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

test "RequestsMap: a store into a request area faults, and mprotect cannot lift it" {
    // The region as the server makes it, in /dev/shm (Linux) or the
    // system's shared memory (macOS).
    var server: TestServer = .{};
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "tiger-requests-map-test-{d}", .{
        std.c.getpid(),
    });
    try server.bus.create(name, TestServer.on_frame, TestServer.on_broken, &server);
    defer server.bus.deinit();

    var map = try RequestsMap.open(name, 32);
    defer map.close();

    try std.testing.expectEqual(@as(usize, TestBus.slot_count), map.slots.len);

    // What the server writes, read through the read-only map.
    server.publish(1, 7, 0x77);
    const slot = &map.slots[1];
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, slot.request[1..9], .big));
    try std.testing.expectEqual(
        server.assignment(1),
        @atomicLoad(u64, &slot.header.assignment, .seq_cst),
    );

    // A store, in a child: the request area and the region's header
    // fault; the answer area and the slot's header block do not.
    const Store = struct {
        fn in_child(at: *u8) !?u32 {
            const pid = try std.posix.fork();
            if (pid == 0) {
                // The child dies of the fault itself, not through the
                // test runner's handler, which reports to the parent.
                const default: std.posix.Sigaction = .{
                    .handler = .{ .handler = std.posix.SIG.DFL },
                    .mask = std.posix.empty_sigset,
                    .flags = 0,
                };
                std.posix.sigaction(std.posix.SIG.SEGV, &default, null);
                std.posix.sigaction(std.posix.SIG.BUS, &default, null);
                @as(*volatile u8, at).* = 0x5a;
                std.posix.exit(0);
            }
            const result = std.posix.waitpid(pid, 0);
            if (std.posix.W.IFSIGNALED(result.status)) return std.posix.W.TERMSIG(result.status);
            try std.testing.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(result.status));
            return null;
        }
    };
    const SIG = std.posix.SIG;
    const faulted = try Store.in_child(&slot.request[3]);
    try std.testing.expect(faulted == SIG.SEGV or faulted == SIG.BUS);
    const faulted_header = try Store.in_child(&map.memory[8]);
    try std.testing.expect(faulted_header == SIG.SEGV or faulted_header == SIG.BUS);
    try std.testing.expectEqual(@as(?u32, null), try Store.in_child(&slot.response[0]));
    try std.testing.expectEqual(@as(?u32, null), try Store.in_child(&slot.header._block[0]));

    // The read-only map was of a read-only descriptor: it stays so.
    const request_area: []align(std.heap.page_size_min) u8 = @alignCast(
        @constCast(&slot.request),
    );
    try std.testing.expectError(
        error.AccessDenied,
        std.posix.mprotect(request_area, std.posix.PROT.READ | std.posix.PROT.WRITE),
    );
}
