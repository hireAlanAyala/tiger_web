//! The process side of the shared-memory protocol, written once: what a
//! sidecar process does with a slot of either region. The server's side
//! is `shm_bus.zig` (requests) and `worker_dispatch.zig` (workers).
//!
//! Every Zig program that plays a sidecar process calls these and writes
//! no header word itself: the benchmark's sidecar (`zig_sidecar.zig`),
//! the simulator's (`sim_sidecar_harness.zig`) and the fuzzers and tests
//! that answer for one. So a change to the protocol is one change here,
//! beside the TypeScript process's (`packages/ts/native/shm_handoff.h`,
//! through `shm.c`, for requests and workers alike), which takes the
//! same steps in the same order. What a test writes that no
//! process following the protocol would (a wrong CRC, a torn answer, an
//! answer with no length) stays in that test, named as a fault.
//!
//! Both regions follow rule H, the hand-off (`shm_layout.zig`): a
//! process holds a slot from the assignment it takes to the `done` it
//! stores, reads only its own copy of the CALL (and of a QUERY_RESULT),
//! and stores nothing and reads nothing of the slot after `done`.
//!
//! **Why a file of its own, not `shm_layout.zig`.** shm_layout is the
//! substrate both sides read (the offsets, the CRC, the numbers),
//! and the server is built from it. This is one side's half, which the
//! server never runs: no file of the server's imports it, and a server
//! path that stored a process's word would be a bug that file boundary
//! makes visible.
//!
//! A slot is either region's `SlotPair` (`header`, `request`, `response`),
//! taken as `anytype`; each function asserts at compile time that its
//! header is `shm_layout.HandoffSlotHeader`. Nothing here reads the
//! server's own memory: a process has only the slot.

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

/// What a process keeps of each slot of a region, in its own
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

/// What a process finds in a slot of either region.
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
// Both regions (`shm_bus.zig`, `worker_dispatch.zig`): rule H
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
/// process has written in its answer area: checked (`finish_check`),
/// then their length, their CRC, then `done = g`, last. Once `done` is stored the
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

/// Inline: every finish's loads and its store are its caller's, which
/// the disassembly check counts (`src/scripts/handoff_checks.sh disasm`).
inline fn finish(
    slot: anytype,
    assignment: u64,
    process: u64,
    response_len: u32,
    response_crc: u32,
) void {
    finish_check(slot, assignment, process);
    // No read-back of the two: nothing else stores into them while the
    // process holds the slot, and a plain load after a plain store is
    // folded into the value just stored, so it would check nothing. The
    // server checks both on its own copy.
    slot.header.response_len = response_len;
    slot.header.response_crc = response_crc;
    @atomicStore(u64, &slot.header.done, assignment, .seq_cst);
}

/// What a finish checks before it writes anything into the slot: the
/// RESULT's bytes (`worker_finish`), its length and CRC, then `done`.
inline fn finish_check(slot: anytype, assignment: u64, process: u64) void {
    assert(assignment != 0);
    assert(process != 0);
    // A worker's run: no QUERY of it stands unanswered, unless the run
    // was stopped. From its `turn` to its `reply` the answer area, its
    // length and CRC are the server's to read (after a stop the server
    // reads only `done`). `turn` is the process's own word and `reply`
    // was loaded by it already when answered: relaxed loads, which
    // order nothing and are only checked. In the request region both
    // stay 0.
    const turn = @atomicLoad(u64, &slot.header.turn, .monotonic);
    if (turn > assignment and turn <= shm_layout.exchange(assignment, shm_layout.exchanges_max) and
        @atomicLoad(u64, &slot.header.reply, .monotonic) != turn)
    {
        assert(call_cancelled(slot, assignment));
    }
    // While a process holds a slot the server stores only `cancel` (and
    // in a run `reply`), so `assignment` and `owner` must still be ours.
    // If they are not, the server is broken, and storing anything now
    // could do harm: stop.
    if (@atomicLoad(u64, &slot.header.assignment, .seq_cst) != assignment or
        @atomicLoad(u64, &slot.header.owner, .seq_cst) != process)
    {
        @panic("shm process: a slot taken from this process before it finished");
    }
    // Not finished already: a second finish would store into a slot that
    // may be another's.
    assert(@atomicLoad(u64, &slot.header.done, .seq_cst) != assignment);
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
// The worker region (`worker_dispatch.zig`): rule H, with a run's turns
// =====================================================================
//
// A worker process takes and finishes its slot as a request process
// does (`call_take`, `call_cancelled`, `call_answer`,
// `call_finish_nothing`): it holds the slot from the assignment it takes
// to the `done` it stores. Inside the run the two sides take turns: the
// process hands over with `turn = g + k`, its k-th QUERY in the answer
// area (`worker_query`), and the server hands back with `reply = g + k`,
// the QUERY_RESULT in the request area (`worker_reply`). A stop is
// `cancel = g`: the process looks at it before each QUERY and while it
// waits, and finishes, with nothing if it was stopped, when its
// function returns.

/// Whether a QUERY was handed to the server.
pub const Stood = enum {
    /// It stands: the turn is the server's (`turn = g + k`).
    stood,
    /// The run was stopped (`cancel = g`): the query is refused, and
    /// nothing was stored.
    stopped,
};

/// Hand the turn to the server with the run's k-th QUERY (`k` from 1)
/// of assignment `assignment`, which this process took and holds:
///   1. load `cancel`: `g` refuses the query, and nothing is stored;
///   2. the QUERY's bytes in the answer area, its length and CRC, read
///      back, then `turn = g + k`, last. From that store the answer area
///      is the server's to read, until its `reply`.
pub fn worker_query(slot: anytype, assignment: u64, process: u64, k: u64, query: []const u8) Stood {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    assert(query.len > 0);
    assert(query.len <= slot.response.len);
    assert(k >= 1);
    assert(k <= shm_layout.exchanges_max);
    turn_next_assert(slot, assignment, k);
    turn_held_assert(slot, assignment, process);
    if (call_cancelled(slot, assignment)) return .stopped;
    const query_len: u32 = @intCast(query.len);
    stdx.copy_disjoint(.exact, u8, slot.response[0..query.len], query);
    const crc = shm_layout.crc_frame(query_len, &slot.response);
    // No read-back (`finish` says why).
    slot.header.response_len = query_len;
    slot.header.response_crc = crc;
    @atomicStore(u64, &slot.header.turn, shm_layout.exchange(assignment, k), .seq_cst);
    return .stood;
}

/// The k-th QUERY is the run's next: the first, with none of the run
/// handed over (`turn` still an earlier run's, or 0), or the one after
/// the (k-1)-th, which the server answered (`reply = g + k - 1`). A
/// QUERY handed over while another stands would be written into the
/// area the server may be copying. `turn` is the process's own word,
/// and `reply` the server's, stored before the process's own load of
/// it that took the last answer: relaxed loads, only checked (the
/// TypeScript process's native code keeps the same in its own memory,
/// `shm_handoff.h`, and refuses).
fn turn_next_assert(slot: anytype, assignment: u64, k: u64) void {
    const turn = @atomicLoad(u64, &slot.header.turn, .monotonic);
    if (k == 1) {
        assert(turn < shm_layout.exchange(assignment, 1));
    } else {
        assert(turn == shm_layout.exchange(assignment, k - 1));
        assert(@atomicLoad(u64, &slot.header.reply, .monotonic) == turn);
    }
}

/// While the process holds the slot the server stores only `cancel`
/// and, on its turn, `reply`: `assignment` and `owner` must still be
/// this run's. If they are not, the server is broken, and storing
/// anything now could do harm: stop.
fn turn_held_assert(slot: anytype, assignment: u64, process: u64) void {
    assert(assignment != 0);
    assert(process != 0);
    if (@atomicLoad(u64, &slot.header.assignment, .seq_cst) != assignment or
        @atomicLoad(u64, &slot.header.owner, .seq_cst) != process)
    {
        @panic("shm process: a worker slot taken from this process in its run");
    }
}

/// What a process waiting on its k-th QUERY finds, at one look.
pub const Reply = union(enum) {
    /// Neither the answer nor a stop: the turn is still the server's.
    waiting,
    /// `cancel = g`: the run was stopped; the query is refused.
    stopped,
    /// `reply = g + k`: the QUERY_RESULT, a copy in the process's own
    /// buffer, checked there. The turn is the process's again.
    answer: []const u8,
    /// `reply = g + k`, and what the request area holds is not this
    /// query's QUERY_RESULT: the server is wrong, and the query fails.
    /// The turn is the process's again.
    broken,
};

/// One look of a process waiting for the answer to its k-th QUERY:
///   `cancel == g`: stopped;
///   `reply == g + k`: copy the request area (`request_len` bytes) into
///   `buf`, the process's own, and check the length, the CRC, the tag
///   QUERY_RESULT, the run's request id and the query's id on the copy.
/// Either way, the order between a stop and an answer that both stand
/// is the process's to take: it looks at `cancel` first.
pub fn worker_reply(
    slot: anytype,
    assignment: u64,
    k: u64,
    request_id: u64,
    query_id: u16,
    buf: []u8,
) Reply {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    assert(buf.len >= slot.request.len);
    // The k-th QUERY is the one that stands: the process's own word.
    assert(@atomicLoad(u64, &slot.header.turn, .monotonic) == shm_layout.exchange(assignment, k));
    if (call_cancelled(slot, assignment)) return .stopped;
    const reply = @atomicLoad(u64, &slot.header.reply, .seq_cst);
    if (reply != shm_layout.exchange(assignment, k)) return .waiting;
    const request_len = slot.header.request_len;
    const request_crc = slot.header.request_crc;
    const header_size = protocol.query_result_header_size;
    if (request_len < header_size or request_len > slot.request.len) return .broken;
    const frame = buf[0..request_len];
    stdx.copy_disjoint(.exact, u8, frame, slot.request[0..request_len]);
    if (shm_layout.crc_frame(request_len, frame) != request_crc) return .broken;
    if (frame[0] != @intFromEnum(protocol.CallTag.query_result)) return .broken;
    if (std.mem.readInt(u64, frame[1..9], .big) != request_id) return .broken;
    if (std.mem.readInt(u16, frame[9..11], .big) != query_id) return .broken;
    return .{ .answer = frame };
}

/// Write `[tag][request_id: u64 BE][payload]` in `buf`, a frame of the
/// process's own: a RESULT (`call_answer` after it is copied into the
/// answer area), or a QUERY (`worker_query`). The tag is a byte, not a
/// `CallTag`, so that a test can write a frame of no kind. Its length.
pub fn frame_write(buf: []u8, tag: u8, request_id: u64, payload: []const u8) u32 {
    assert(1 + 8 + payload.len <= buf.len);
    buf[0] = tag;
    std.mem.writeInt(u64, buf[1..9], request_id, .big);
    if (payload.len > 0) {
        stdx.copy_disjoint(.exact, u8, buf[9..][0..payload.len], payload);
    }
    return @intCast(1 + 8 + payload.len);
}

/// Finish assignment `assignment` with `[tag][request_id][payload]`
/// written in the answer area (`frame_write`, `call_answer`): a worker's
/// RESULT.
pub fn worker_finish(
    slot: anytype,
    assignment: u64,
    process: u64,
    tag: u8,
    request_id: u64,
    payload: []const u8,
) void {
    comptime assert(@TypeOf(slot.header) == shm_layout.HandoffSlotHeader);
    // Checked before the RESULT is written into the area: a finish that
    // is not this process's to make writes nothing (`call_answer` checks
    // again, before its stores).
    finish_check(slot, assignment, process);
    const len = frame_write(&slot.response, tag, request_id, payload);
    call_answer(slot, assignment, process, len);
}

// =====================================================================
// Tests
// =====================================================================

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

// ---------------------------------------------------------------------
// The worker region: the server's side (`worker_dispatch.zig`) and this
// one together, 2.2's tables step by step.
// ---------------------------------------------------------------------

const TestWorkers = @import("worker_dispatch.zig").WorkerDispatchType(2);
const test_worker_timeout_ticks: u32 = 3000;
const test_worker_grace_ticks: u32 = 500;

/// A storage that no test here should ask: a stopped run's QUERY is not
/// read.
const TestNoStorage = struct {
    pub const QueryMode = enum { query, query_all };
    pub fn query_raw_worker(
        _: *const TestNoStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        _: []u8,
    ) ?[]const u8 {
        @panic("TestNoStorage: a QUERY the server should not have read");
    }
};

/// Answers each query with no columns and no rows.
const TestEmptyStorage = struct {
    pub const QueryMode = enum { query, query_all };
    queries: *u32,
    pub fn query_raw_worker(
        storage: *const TestEmptyStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        out: []u8,
    ) ?[]const u8 {
        storage.queries.* += 1;
        @memset(out[0..6], 0);
        return out[0..6];
    }
};

/// A worker process's side of one slot.
const TestWorker = struct {
    id: u64,
    holder: Holder = .{},
    buf: [protocol.frame_max]u8 = undefined,
    query_buf: [64]u8 = undefined,

    fn take(worker: *TestWorker, slot: *TestWorkers.SlotPair) Taken {
        return call_take(slot, &worker.holder, worker.id, &worker.buf);
    }

    /// Its k-th QUERY, `SELECT 1` of every row, with query id k - 1.
    fn query(worker: *TestWorker, slot: *TestWorkers.SlotPair, call: Call, k: u64) Stood {
        return worker_query(slot, call.assignment, worker.id, k, worker.query_frame(call, k));
    }

    fn query_frame(worker: *TestWorker, call: Call, k: u64) []const u8 {
        const sql = "SELECT 1";
        var payload: [2 + 2 + sql.len + 2]u8 = undefined;
        std.mem.writeInt(u16, payload[0..2], @intCast(k - 1), .big);
        std.mem.writeInt(u16, payload[2..4], sql.len, .big);
        stdx.copy_disjoint(.exact, u8, payload[4..][0..sql.len], sql);
        payload[4 + sql.len] = @intFromEnum(protocol.QueryMode.query_all);
        payload[5 + sql.len] = 0;
        const tag = @intFromEnum(protocol.CallTag.query);
        const len = frame_write(&worker.query_buf, tag, call.request_id, &payload);
        return worker.query_buf[0..len];
    }

    fn reply(worker: *TestWorker, slot: *TestWorkers.SlotPair, call: Call, k: u64) Reply {
        const query_id: u16 = @intCast(k - 1);
        return worker_reply(slot, call.assignment, k, call.request_id, query_id, &worker.buf);
    }

    /// A RESULT that names nothing.
    fn finish(worker: *TestWorker, slot: *TestWorkers.SlotPair, call: Call) void {
        var payload: [3]u8 = undefined;
        const len = protocol.build_worker_result(&payload, .none);
        const tag = @intFromEnum(protocol.CallTag.result);
        worker_finish(slot, call.assignment, worker.id, tag, call.request_id, payload[0..len]);
    }
};

const TestWorkersServer = struct {
    wd: TestWorkers,
    tick: u32 = 0,

    fn init() TestWorkersServer {
        return .{ .wd = TestWorkers.init_test() };
    }

    fn deinit(server: *TestWorkersServer) void {
        server.wd.deinit_test();
    }

    fn dispatch(server: *TestWorkersServer, owner: u64, op: u64) u8 {
        const index = server.wd.acquire_slot().?;
        const tick = server.tick;
        const timeout = test_worker_timeout_ticks;
        server.wd.dispatch(index, "w", "", .{ .op = op, .index = 0 }, owner, tick, timeout);
        return index;
    }

    fn slot(server: *TestWorkersServer, index: u8) *TestWorkers.SlotPair {
        return &server.wd.region.?.slots[index];
    }

    /// The run's deadline passes: it is stopped, `cancel = g`.
    fn stop(server: *TestWorkersServer, index: u8) void {
        server.tick +%= test_worker_timeout_ticks;
        const entry = server.wd.expire_past_deadline(server.tick).?;
        assert(server.wd.entry_index(entry) == index);
        server.wd.stop(entry, server.tick, test_worker_grace_ticks);
    }

    fn poll(server: *TestWorkersServer, storage: anytype) void {
        server.wd.poll_completions(storage, server.tick);
        server.wd.invariants();
    }

    /// The stopped run's process has finished: the slot is the server's,
    /// and freed with no kill asked, at its grace or after.
    fn settled_expect(server: *TestWorkersServer, index: u8, owner: u64) !void {
        server.poll(&TestNoStorage{});
        try std.testing.expect(server.wd.take_completed() == null);
        const settled = server.wd.take_settled().?;
        try std.testing.expectEqual(index, server.wd.entry_index(settled));
        const assignment = @atomicLoad(u64, &server.slot(index).header.assignment, .seq_cst);
        try std.testing.expectEqual(@as(u64, 0), assignment);
        // Nothing of an answer read (I8).
        try std.testing.expectEqual(@as(u16, 0), settled.result_len);
        server.wd.release(settled);
        try std.testing.expect(server.wd.idle(owner));
        const later = server.tick +% 2 * test_worker_grace_ticks;
        try std.testing.expect(server.wd.stop_overdue(later) == null);
        server.wd.invariants();
    }
};

test "rule H, worker region: a run with one query, step by step" {
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x31 };

    var queries: u32 = 0;
    const storage = TestEmptyStorage{ .queries = &queries };

    // 1. CALL, owner = W, assignment = g; W takes it, once.
    const index = server.dispatch(w.id, 1);
    const slot = server.slot(index);
    const call = w.take(slot).call;
    try std.testing.expectEqual(Taken.none, w.take(slot));
    // 2. db.query: QUERY, length, CRC; turn = g + 1; W waits.
    try std.testing.expectEqual(Stood.stood, w.query(slot, call, 1));
    try std.testing.expectEqual(call.assignment + 1, slot.header.turn);
    try std.testing.expectEqual(Reply.waiting, w.reply(slot, call, 1));
    // 3. The server loads turn g + 1: runs the query; reply = g + 1. W
    // copies, checks, returns its rows.
    server.poll(&storage);
    try std.testing.expectEqual(@as(u32, 1), queries);
    try std.testing.expectEqual(call.assignment + 1, slot.header.reply);
    const answer = w.reply(slot, call, 1).answer;
    try std.testing.expect(answer.ptr == &w.buf);
    try std.testing.expectEqual(@as(usize, protocol.query_result_header_size + 6), answer.len);
    // 4. turn is still g + 1, and the server expects g + 2: nothing.
    server.poll(&storage);
    try std.testing.expectEqual(@as(u32, 1), queries);
    // The function returns: RESULT, length, CRC; done = g.
    w.finish(slot, call);
    try std.testing.expectEqual(call.assignment, slot.header.done);
    // 5. The server loads done g: copies, checks, completes; assignment = 0.
    server.poll(&storage);
    const entry = server.wd.take_completed().?;
    try std.testing.expectEqual(TestWorkers.Entry.ResultKind.none, entry.result_kind);
    try std.testing.expectEqual(@as(u64, 0), slot.header.assignment);
    server.wd.release(entry);
    // assignment is 0: nothing to run.
    try std.testing.expectEqual(Taken.none, w.take(slot));
}

test "rule H, worker region, the stop table: it had not taken the CALL" {
    // It takes it at its next poll, loads cancel, runs nothing, finishes
    // with nothing; the server settles on done == g. No kill.
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x32 };

    const index = server.dispatch(w.id, 2);
    server.stop(index);
    server.poll(&TestNoStorage{});
    try std.testing.expect(server.wd.take_settled() == null);
    try std.testing.expectEqual(Taken{ .finished = .cancelled }, w.take(server.slot(index)));
    try server.settled_expect(index, w.id);
}

test "rule H, worker region, the stop table: it was running and had stored nothing" {
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x33 };

    const index = server.dispatch(w.id, 3);
    const slot = server.slot(index);
    const call = w.take(slot).call;
    try std.testing.expect(!call_cancelled(slot, call.assignment));
    server.stop(index);
    // ctx.signal.stopped(), or its next db.query refused.
    try std.testing.expect(call_cancelled(slot, call.assignment));
    try std.testing.expectEqual(Stood.stopped, w.query(slot, call, 1));
    try std.testing.expectEqual(@as(u64, 0), slot.header.turn);
    server.poll(&TestNoStorage{});
    try std.testing.expect(server.wd.take_settled() == null);
    call_finish_nothing(slot, call.assignment, w.id);
    try server.settled_expect(index, w.id);
}

test "rule H, worker region, the stop table: inside a QUERY's write, or its QUERY unread" {
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x34 };

    for ([_]bool{ true, false }, 4..) |inside, op| {
        const index = server.dispatch(w.id, op);
        const slot = server.slot(index);
        const call = w.take(slot).call;
        if (inside) {
            // worker_query's steps, the stop between its load of cancel
            // and its turn: it completes the write.
            try std.testing.expect(!call_cancelled(slot, call.assignment));
            const frame = w.query_frame(call, 1);
            stdx.copy_disjoint(.exact, u8, slot.response[0..frame.len], frame);
            slot.header.response_len = @intCast(frame.len);
            slot.header.response_crc = shm_layout.crc_frame(@intCast(frame.len), &slot.response);
            server.stop(index);
            @atomicStore(u64, &slot.header.turn, shm_layout.exchange(call.assignment, 1), .seq_cst);
        } else {
            try std.testing.expectEqual(Stood.stood, w.query(slot, call, 1));
            server.stop(index);
        }
        // The QUERY is not read (the storage would stop the test); the
        // wait ends "stopped"; the function returns; nothing.
        server.poll(&TestNoStorage{});
        try std.testing.expectEqual(@as(u64, 0), slot.header.reply);
        try std.testing.expectEqual(Reply.stopped, w.reply(slot, call, 1));
        call_finish_nothing(slot, call.assignment, w.id);
        try server.settled_expect(index, w.id);
    }
}

test "rule H, worker region, the stop table: its QUERY answered, the answer not yet taken" {
    // Its wait ends on cancel or on reply, whichever it loads first; it
    // finishes with nothing or with a RESULT; the RESULT is not read.
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x35 };

    var queries: u32 = 0;
    const storage = TestEmptyStorage{ .queries = &queries };
    for ([_]bool{ true, false }, 6..) |reply_first, op| {
        const index = server.dispatch(w.id, op);
        const slot = server.slot(index);
        const call = w.take(slot).call;
        try std.testing.expectEqual(Stood.stood, w.query(slot, call, 1));
        server.poll(&storage);
        try std.testing.expectEqual(call.assignment + 1, slot.header.reply);
        if (reply_first) {
            // It loaded reply before the stop landed.
            _ = w.reply(slot, call, 1).answer;
            server.stop(index);
            w.finish(slot, call);
        } else {
            server.stop(index);
            // Both stand; it looks at cancel first.
            try std.testing.expectEqual(Reply.stopped, w.reply(slot, call, 1));
            call_finish_nothing(slot, call.assignment, w.id);
        }
        try server.settled_expect(index, w.id);
    }
}

test "rule H, worker region, the stop table: it had stored its RESULT" {
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x36 };

    const index = server.dispatch(w.id, 8);
    const slot = server.slot(index);
    w.finish(slot, w.take(slot).call);
    // The deadline passes before the server's next look: done == g
    // already; reclaimed, and the RESULT is not read.
    server.stop(index);
    try server.settled_expect(index, w.id);
}

test "rule H, worker region, the stop table: its function never returns" {
    // Killed at the grace; gone at its close; reclaimed at its reap.
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x37 };

    const index = server.dispatch(w.id, 9);
    const slot = server.slot(index);
    const call = w.take(slot).call;
    server.stop(index);
    const stop_tick = server.tick;
    try std.testing.expect(server.wd.stop_overdue(stop_tick + test_worker_grace_ticks - 1) == null);
    const overdue = server.wd.stop_overdue(stop_tick + test_worker_grace_ticks).?;
    try std.testing.expect(overdue.kill_asked);
    server.wd.end_lost(server.wd.entry_of(w.id).?);
    try std.testing.expectEqual(TestWorkers.Entry.State.gone, server.wd.entries[index].state);
    // Not reaped: it still holds the slot, and may still store into it.
    try std.testing.expectEqual(call.assignment, slot.header.assignment);
    try std.testing.expect(server.wd.acquire_slot().? != index);
    server.wd.process_reaped(w.id);
    try std.testing.expectEqual(@as(u64, 0), slot.header.assignment);
    try std.testing.expect(server.wd.idle(w.id));
    server.wd.invariants();
}

test "rule H, worker region: the next run on a slot is not answered by the last run's process" {
    // W's run is stopped and settles; the slot goes to V. W, finished,
    // can store nothing: its next take finds V's.
    var server = TestWorkersServer.init();
    defer server.deinit();

    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    const v = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(v);

    w.* = .{ .id = 0x38 };
    v.* = .{ .id = 0x39 };

    const index = server.dispatch(w.id, 10);
    const slot = server.slot(index);
    const call_w = w.take(slot).call;
    try std.testing.expectEqual(Stood.stood, w.query(slot, call_w, 1));
    server.stop(index);
    try std.testing.expectEqual(Reply.stopped, w.reply(slot, call_w, 1));
    call_finish_nothing(slot, call_w.assignment, w.id);
    try server.settled_expect(index, w.id);

    try std.testing.expectEqual(index, server.dispatch(v.id, 11));
    try std.testing.expectEqual(Taken.other, w.take(slot));
    const call_v = v.take(slot).call;
    try std.testing.expect(call_v.assignment != call_w.assignment);
    // W's turn and done stand in the slot, of its own number: nothing.
    server.poll(&TestNoStorage{});
    try std.testing.expectEqual(TestWorkers.Entry.State.in_flight, server.wd.entries[index].state);
    v.finish(slot, call_v);
    server.poll(&TestNoStorage{});
    server.wd.release(server.wd.take_completed().?);
}

// ---------------------------------------------------------------------
// The cross-language vectors of the hand-off
// (`packages/vectors/transport_vectors.json`): 2.2's sequences, the
// server's side run for real (`shm_bus.zig`, `worker_dispatch.zig`) and
// the process's side by the functions above, every step written with
// the slot's words after it. An adapter's process side is held to them
// by playing the server's steps into a region of its own (each server
// or fault step stores the server's words it lists and, where given,
// the request area) and running its own for each process step, which
// must end with the process's words (`done`, `turn`, `response_len`,
// `response_crc`) and the outcome given.
// ---------------------------------------------------------------------

const Transport = struct {
    out: std.ArrayList(u8),
    steps: u32 = 0,
    cases: u32 = 0,
    request_len: u32 = 0,
    request_crc: u32 = 0,

    fn case_begin(t: *Transport, name: []const u8, region: []const u8) !void {
        if (t.cases > 0) try t.out.appendSlice(",");
        t.cases += 1;
        t.steps = 0;
        t.request_len = 0;
        t.request_crc = 0;
        try t.out.writer().print("\n    {{\"name\": \"{s}\", \"region\": \"{s}\", \"steps\": [", .{
            name, region,
        });
    }

    fn case_end(t: *Transport) !void {
        try t.out.appendSlice("\n    ]}");
    }

    /// One step: `fields` (JSON members), then the request area when
    /// the server wrote a new frame into it, then the slot's words.
    fn step(t: *Transport, slot: anytype, comptime fields: []const u8, args: anytype) !void {
        const writer = t.out.writer();
        if (t.steps > 0) try writer.writeAll(",");
        t.steps += 1;
        try writer.print("\n      {{" ++ fields, args);
        const header = &slot.header;
        // A length past the area is a fault's, and the area is as it was.
        const changed = header.request_len != t.request_len or header.request_crc != t.request_crc;
        if (changed and header.request_len <= slot.request.len) {
            const request = slot.request[0..header.request_len];
            try writer.print(", \"request\": \"{s}\"", .{std.fmt.fmtSliceHexLower(request)});
        }
        t.request_len = header.request_len;
        t.request_crc = header.request_crc;
        try writer.print(", \"words\": {{\"assignment\": \"{d}\", \"owner\": \"{d}\", " ++
            "\"cancel\": \"{d}\", \"reply\": \"{d}\", \"done\": \"{d}\", \"turn\": \"{d}\", " ++
            "\"request_len\": {d}, \"request_crc\": {d}, \"response_len\": {d}, " ++
            "\"response_crc\": {d}}}}}", .{
            header.assignment,   header.owner,        header.cancel,      header.reply,
            header.done,         header.turn,         header.request_len, header.request_crc,
            header.response_len, header.response_crc,
        });
    }

    fn take(t: *Transport, slot: anytype, process: u64, taken: Taken) !void {
        switch (taken) {
            .call => |call| try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                "\"do\": \"take\", \"outcome\": \"run\", \"request_id\": \"{d}\"", .{
                process,
                call.request_id,
            }),
            .finished => |why| try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                "\"do\": \"take\", \"outcome\": \"finished_{s}\"", .{ process, @tagName(why) }),
            .none, .other => try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                "\"do\": \"take\", \"outcome\": \"{s}\"", .{ process, @tagName(taken) }),
        }
    }

    /// The process's answer, as it wrote it into the answer area.
    fn answered(t: *Transport, slot: anytype, process: u64) !void {
        const response = slot.response[0..slot.header.response_len];
        try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", \"do\": \"answer\", " ++
            "\"response\": \"{s}\"", .{ process, std.fmt.fmtSliceHexLower(response) });
    }

    fn requests_poll(t: *Transport, server: *TestServer) !void {
        const answers = server.answers;
        const broken = server.broken;
        server.bus.poll_responses();
        const outcome = if (server.answers > answers)
            "answered"
        else if (server.broken > broken) "failed" else "nothing";
        try t.step(server.slot(0), "\"by\": \"server\", \"do\": \"poll\", \"outcome\": \"{s}\", " ++
            "\"available\": {}", .{ outcome, server.bus.slot_available(0) });
    }

    fn requests_publish(t: *Transport, server: *TestServer, request_id: u64, owner: u64) !void {
        server.publish(0, request_id, owner);
        try t.step(server.slot(0), "\"by\": \"server\", \"do\": \"publish\", \"available\": {}", .{
            server.bus.slot_available(0),
        });
    }

    fn requests_cancel(t: *Transport, server: *TestServer) !void {
        server.bus.release(0);
        try t.step(server.slot(0), "\"by\": \"server\", \"do\": \"cancel\", \"available\": {}", .{
            server.bus.slot_available(0),
        });
    }

    fn workers_poll(t: *Transport, server: *TestWorkersServer, index: u8, storage: anytype) !void {
        server.poll(storage);
        var outcome: []const u8 = "nothing";
        if (server.wd.take_completed()) |entry| {
            outcome = "completed";
            server.wd.release(entry);
        } else if (server.wd.take_settled()) |entry| {
            outcome = "settled";
            server.wd.release(entry);
        }
        const slot = server.slot(index);
        if (std.mem.eql(u8, outcome, "nothing") and slot.header.reply != 0 and
            slot.header.reply == slot.header.turn and t.request_crc != slot.header.request_crc)
        {
            outcome = "query_answered";
        }
        try t.step(slot, "\"by\": \"server\", \"do\": \"poll\", \"outcome\": \"{s}\"", .{outcome});
    }
};

const RequestsCase = enum {
    answer_publish_again,
    cancelled_untaken,
    cancelled_running,
    unreadable_crc,
    unreadable_length,
    unreadable_tag,
    ran_already,
    finished_nothing,
    gone,

    fn name(case: RequestsCase) []const u8 {
        return switch (case) {
            .answer_publish_again => "publish, answer, publish again",
            .cancelled_untaken => "given up before it was taken: not run, finished with nothing",
            .cancelled_running => "given up while it ran: its answer is not read, " ++
                "the slot then another's",
            .unreadable_crc => "a CALL it cannot read: a CRC that does not match",
            .unreadable_length => "a CALL it cannot read: a length past the area",
            .unreadable_tag => "a CALL it cannot read: a frame that is not a CALL",
            .ran_already => "the request id it ran last: not run again, finished with nothing",
            .finished_nothing => "finished with nothing after it ran: the CALL fails at once",
            .gone => "its process gone before done: the slot is held until the reap",
        };
    }
};

/// Each case on a region of its own, as a server makes it, and
/// processes that start with it.
fn transport_requests(t: *Transport) !void {
    const p = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(p);

    const r = try std.testing.allocator.create(TestProcess);
    defer std.testing.allocator.destroy(r);

    for (std.enums.values(RequestsCase)) |case| {
        var server: TestServer = .{};
        server.create();
        defer server.bus.deinit();

        const slot = server.slot(0);
        p.* = .{ .id = 7 };
        r.* = .{ .id = 8 };
        try t.case_begin(case.name(), "requests");
        try t.requests_publish(&server, 41, p.id);
        switch (case) {
            .answer_publish_again => {
                const call = p.take(slot).call;
                try t.take(slot, p.id, .{ .call = call });
                try t.requests_poll(&server);
                p.answer(slot, call);
                try t.answered(slot, p.id);
                server.republish = .{ .owner = p.id, .request_id = 42 };
                try t.requests_poll(&server);
                const again = p.take(slot).call;
                try t.take(slot, p.id, .{ .call = again });
                try t.take(slot, p.id, p.take(slot));
                p.answer(slot, again);
                try t.answered(slot, p.id);
                try t.requests_poll(&server);
            },
            .cancelled_untaken => {
                try t.requests_cancel(&server);
                try t.take(slot, r.id, r.take(slot));
                try t.take(slot, p.id, p.take(slot));
                try t.requests_poll(&server);
            },
            .cancelled_running => {
                const late = p.take(slot).call;
                try t.take(slot, p.id, .{ .call = late });
                try t.requests_cancel(&server);
                p.answer(slot, late);
                try t.answered(slot, p.id);
                try t.requests_poll(&server);
                try t.requests_publish(&server, 42, r.id);
                try t.take(slot, p.id, p.take(slot));
                const call_r = r.take(slot).call;
                try t.take(slot, r.id, .{ .call = call_r });
                r.answer(slot, call_r);
                try t.answered(slot, r.id);
                try t.requests_poll(&server);
            },
            .unreadable_crc, .unreadable_length, .unreadable_tag => {
                switch (case) {
                    .unreadable_crc => slot.header.request_crc +%= 1,
                    .unreadable_length => slot.header.request_len = protocol.frame_max + 1,
                    .unreadable_tag => {
                        slot.request[0] = @intFromEnum(protocol.CallTag.query_result);
                        slot.header.request_crc =
                            shm_layout.crc_frame(slot.header.request_len, &slot.request);
                    },
                    else => unreachable,
                }
                try t.step(slot, "\"by\": \"fault\", \"do\": \"{s}\"", .{@tagName(case)});
                try t.take(slot, p.id, p.take(slot));
                try t.requests_poll(&server);
            },
            .ran_already => {
                const first = p.take(slot).call;
                try t.take(slot, p.id, .{ .call = first });
                p.answer(slot, first);
                try t.answered(slot, p.id);
                try t.requests_poll(&server);
                try t.requests_publish(&server, 41, p.id);
                try t.take(slot, p.id, p.take(slot));
                try t.requests_poll(&server);
            },
            .finished_nothing => {
                const nothing = p.take(slot).call;
                try t.take(slot, p.id, .{ .call = nothing });
                call_finish_nothing(slot, nothing.assignment, p.id);
                try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                    "\"do\": \"finish_nothing\"", .{p.id});
                try t.requests_poll(&server);
            },
            .gone => {
                try t.take(slot, p.id, p.take(slot));
                _ = server.bus.process_gone(p.id);
                try t.step(slot, "\"by\": \"server\", \"do\": \"process_gone\", " ++
                    "\"available\": {}", .{
                    server.bus.slot_available(0),
                });
                try t.requests_cancel(&server);
                try t.requests_poll(&server);
                server.bus.process_reaped(p.id);
                try t.step(slot, "\"by\": \"server\", \"do\": \"process_reaped\", " ++
                    "\"available\": {}", .{server.bus.slot_available(0)});
            },
        }
        try t.case_end();
    }
}

fn transport_workers(t: *Transport) !void {
    const w = try std.testing.allocator.create(TestWorker);
    defer std.testing.allocator.destroy(w);

    w.* = .{ .id = 0x31 };

    var queries: u32 = 0;
    const storage = TestEmptyStorage{ .queries = &queries };
    const Stop = enum { none, untaken, running, query_unread, query_answered, result_stored };
    for (std.enums.values(Stop), 1..) |stop, op| {
        var server = TestWorkersServer.init();
        defer server.deinit();

        w.holder = .{};
        try t.case_begin(switch (stop) {
            .none => "a worker's run with one query, step by step",
            .untaken => "stopped before it took the CALL: not run, finished with nothing",
            .running => "stopped while it ran and had stored nothing: its query is refused",
            .query_unread => "stopped with its QUERY unread: the QUERY is not read",
            .query_answered => "stopped with its QUERY answered and the answer not taken",
            .result_stored => "stopped after it stored its RESULT: the RESULT is not read",
        }, "workers");
        const index = server.dispatch(w.id, op);
        const slot = server.slot(index);
        try t.step(slot, "\"by\": \"server\", \"do\": \"publish\"", .{});
        if (stop == .untaken) {
            server.stop(index);
            try t.step(slot, "\"by\": \"server\", \"do\": \"cancel\"", .{});
            try t.take(slot, w.id, w.take(slot));
            try t.workers_poll(&server, index, &TestNoStorage{});
            try t.case_end();
            continue;
        }
        const call = w.take(slot).call;
        try t.take(slot, w.id, .{ .call = call });
        if (stop == .running) {
            server.stop(index);
            try t.step(slot, "\"by\": \"server\", \"do\": \"cancel\"", .{});
        }
        var stood: Stood = .stopped;
        if (stop != .result_stored) {
            stood = w.query(slot, call, 1);
            try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", \"do\": \"query\", " ++
                "\"k\": 1, \"query\": \"{s}\", \"outcome\": \"{s}\"", .{
                w.id, std.fmt.fmtSliceHexLower(w.query_frame(call, 1)), @tagName(stood),
            });
        }
        if (stop == .query_unread) {
            server.stop(index);
            try t.step(slot, "\"by\": \"server\", \"do\": \"cancel\"", .{});
        }
        if (stop == .none or stop == .query_unread or stop == .query_answered) {
            if (stop == .query_unread) {
                try t.workers_poll(&server, index, &TestNoStorage{});
            } else {
                try t.workers_poll(&server, index, &storage);
            }
        }
        if (stop == .query_answered) {
            server.stop(index);
            try t.step(slot, "\"by\": \"server\", \"do\": \"cancel\"", .{});
        }
        if (stood == .stood) {
            const reply = w.reply(slot, call, 1);
            switch (reply) {
                .answer => |frame| try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                    "\"do\": \"reply\", \"k\": 1, \"query_id\": 0, \"outcome\": \"answer\", " ++
                    "\"answer\": \"{s}\"", .{ w.id, std.fmt.fmtSliceHexLower(frame) }),
                else => try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                    "\"do\": \"reply\", \"k\": 1, \"query_id\": 0, \"outcome\": \"{s}\"", .{
                    w.id, @tagName(reply),
                }),
            }
        }
        if (stop == .none or stop == .result_stored) {
            if (stop == .none) try t.workers_poll(&server, index, &storage);
            w.finish(slot, call);
            try t.answered(slot, w.id);
            if (stop == .result_stored) {
                server.stop(index);
                try t.step(slot, "\"by\": \"server\", \"do\": \"cancel\"", .{});
            }
        } else {
            call_finish_nothing(slot, call.assignment, w.id);
            try t.step(slot, "\"by\": \"process\", \"process\": \"{d}\", " ++
                "\"do\": \"finish_nothing\"", .{w.id});
        }
        try t.workers_poll(&server, index, &TestNoStorage{});
        try t.take(slot, w.id, w.take(slot));
        try t.case_end();
    }
}

test "transport vectors: rule H's sequences, both regions, as committed" {
    var t: Transport = .{ .out = std.ArrayList(u8).init(std.testing.allocator) };
    defer t.out.deinit();

    try t.out.writer().print("{{\n  \"description\": \"Rule H, the hand-off, step by step: the " ++
        "server's side of each region run for real and the process's by the reference process " ++
        "(src/framework/shm_process.zig), the slot's words after every step. A server or fault " ++
        "step stores the server's words (assignment, owner, cancel, reply, request_len, " ++
        "request_crc) and the request area, where given; a process step is the process's own " ++
        "and must end with its words (done, turn, response_len, response_crc) and outcome. " ++
        "Outcomes of a take: none (nothing new), other (another process's), run, " ++
        "finished_unreadable, finished_ran_already, finished_cancelled (finished with " ++
        "nothing at " ++
        "the take). Of a server's poll: nothing, answered, failed (the CALL failed at once), " ++
        "query_answered, completed, settled. Every case is on slot 0 of a region of its own of " ++
        "one slot, its areas frame_max bytes; the words are u64 (decimal strings) and u32.\",\n" ++
        "  \"frame_max\": {d},\n  \"cases\": [", .{protocol.frame_max});
    try transport_requests(&t);
    try transport_workers(&t);
    try t.out.appendSlice("\n  ]\n}\n");
    try @import("vectors.zig").check("packages/vectors/transport_vectors.json", .text, t.out.items);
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
