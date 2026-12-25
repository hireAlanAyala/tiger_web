//! Rule H, the hand-off of the request region, on threads under
//! ThreadSanitizer: the server's real side (`shm_bus.zig`'s
//! `SharedMemoryBus`) on the test's thread, and two processes, each a
//! thread that takes and answers with the real process side
//! (`shm_process.zig`'s `call_take` and `call_answer`). The Zig twin of
//! packages/ts/native/test/handoff_tsan.c, which does the same for the
//! C poll.
//!
//! The six words are atomics, the lengths, CRCs and both areas plain
//! memory, so ThreadSanitizer reports any access to them that the words
//! do not order: the hand-off's happens-before argument, checked on every
//! execution it sees, in the code that ships. The test itself checks what
//! a race report would not: no request runs twice (runs counted per
//! request id), every answer the server reads is whole and the right
//! one, no process finishes a CALL it should have run, and every CALL is
//! either answered or given up. The server gives CALLs up at random
//! (`release`, `cancel = g`) and publishes each to either process at
//! random, so slots move between processes and between assignments
//! under the processes' polls.
//!
//! Built with `sanitize_thread` (build.zig, `unit-test`, Linux): a
//! report makes the binary exit with ThreadSanitizer's code, and the
//! step fails. Mutations it catches: `assignment` stored before `owner`
//! in the publish (a process takes another's CALL: a race on the answer
//! area, and the finish's check stops it; or no process takes it, and
//! the assignment stands until the test's bound), `done` stored before
//! the answer's length and CRC (a race on them, and broken answers).
//! What threads cannot reach in practice (the window between a take's
//! two loads of `assignment`, a load made weaker than sequentially
//! consistent on x86-64) is counted instead in the aarch64 disassembly
//! (`src/scripts/handoff_checks.sh disasm`).

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");
const protocol = @import("framework/protocol.zig");
const shm_process = @import("framework/shm_process.zig");
const Bus = @import("framework/shm_bus.zig").SharedMemoryBusType(.{ .slot_count = 4 });

const processes = [_]u64{ 0x11, 0x22 };
/// How many CALLs the server publishes. Under ThreadSanitizer a round is
/// some microseconds; 20,000 run in a few seconds.
const calls = 20_000;
const args_max = 96;
/// One in this many polls of a slot whose CALL is out gives it up.
const give_up_one_in = 512;

/// The arguments of request `request_id`, and the answer's payload to
/// them: functions of the id alone, so that either side can tell the
/// right CALL and the right answer from any other.
fn args_byte(request_id: u64, index: usize) u8 {
    return @truncate(request_id *% 31 +% index);
}

fn args_len(request_id: u64) usize {
    return @intCast(request_id % args_max);
}

fn answer_byte(request_id: u64, index: usize) u8 {
    return args_byte(request_id, index) ^ 0x5A;
}

const name = "handle";

const Harness = struct {
    bus: Bus = .{},
    stop: std.atomic.Value(bool) = .init(false),
    /// Per request id: how many times a process ran it.
    runs: [calls + 1]std.atomic.Value(u8) = @splat(.init(0)),
    /// A CALL a process copied that is not the one its id says, or one it
    /// finished with nothing though the server had not given it up.
    process_bad: std.atomic.Value(u32) = .init(0),

    // The server's thread only.
    answered: [calls + 1]u8 = @splat(0),
    answered_count: u32 = 0,
    given_up: u32 = 0,
    broken: u32 = 0,
    answers_bad: u32 = 0,

    fn on_frame(context: *anyopaque, slot_index: u8, frame: []const u8) void {
        const harness: *Harness = @ptrCast(@alignCast(context));
        const request_id = harness.bus.sent_request_ids[slot_index];
        assert(request_id >= 1 and request_id <= calls);
        harness.answered[request_id] += 1;
        harness.answered_count += 1;
        const len = args_len(request_id);
        const whole = frame.len == 10 + len and
            frame[0] == @intFromEnum(protocol.CallTag.result) and
            std.mem.readInt(u64, frame[1..9], .big) == request_id and
            frame[9] == 0;
        if (!whole) {
            harness.answers_bad += 1;
            return;
        }
        for (frame[10..], 0..) |byte, index| {
            if (byte != answer_byte(request_id, index)) {
                harness.answers_bad += 1;
                return;
            }
        }
    }

    fn on_broken(context: *anyopaque, _: u8) void {
        const harness: *Harness = @ptrCast(@alignCast(context));
        harness.broken += 1;
    }
};

fn process_run(harness: *Harness, process: u64, buf: []u8) void {
    var holders: [Bus.slot_count]shm_process.Holder = @splat(.{});
    const slots = &harness.bus.region.?.slots;
    while (!harness.stop.load(.seq_cst)) {
        var taken = false;
        for (slots, &holders) |*slot, *holder| {
            switch (shm_process.call_take(slot, holder, process, buf)) {
                .none, .other => {},
                .finished => |why| {
                    taken = true;
                    if (why != .cancelled) _ = harness.process_bad.fetchAdd(1, .seq_cst);
                },
                .call => |call| {
                    taken = true;
                    process_answer(harness, slot, process, call);
                },
            }
        }
        if (!taken) std.Thread.yield() catch {};
    }
}

fn process_answer(
    harness: *Harness,
    slot: *Bus.SlotPair,
    process: u64,
    call: shm_process.Call,
) void {
    if (call.request_id == 0 or call.request_id > calls) {
        _ = harness.process_bad.fetchAdd(1, .seq_cst);
        shm_process.call_finish_nothing(slot, call.assignment, process);
        return;
    }
    _ = harness.runs[call.request_id].fetchAdd(1, .seq_cst);
    const len = args_len(call.request_id);
    var right = std.mem.eql(u8, call.name, name) and call.args.len == len;
    if (right) {
        for (call.args, 0..) |byte, index| {
            if (byte != args_byte(call.request_id, index)) right = false;
        }
    }
    if (!right) _ = harness.process_bad.fetchAdd(1, .seq_cst);
    // The answer, written while the process holds the slot.
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], call.request_id, .big);
    slot.response[9] = 0;
    for (slot.response[10..][0..len], 0..) |*byte, index| {
        byte.* = answer_byte(call.request_id, index);
    }
    shm_process.call_answer(slot, call.assignment, process, @intCast(10 + len));
}

fn server_publish(harness: *Harness, slot_index: u8, request_id: u64, owner: u64) void {
    var args: [args_max]u8 = undefined;
    const len = args_len(request_id);
    for (args[0..len], 0..) |*byte, index| byte.* = args_byte(request_id, index);
    const request = harness.bus.get_slot_request_buf(slot_index).?;
    const frame_len = protocol.build_call(request, request_id, name, args[0..len]).?;
    harness.bus.finalize_slot_send(slot_index, @intCast(frame_len), owner);
}

test "rule H on threads: the real server and process sides, no race, no CALL twice" {
    const allocator = std.testing.allocator;
    const harness = try allocator.create(Harness);
    defer allocator.destroy(harness);

    harness.* = .{};
    harness.bus.create_test(Harness.on_frame, Harness.on_broken, harness);
    defer harness.bus.deinit();

    harness.bus.set_ready();

    var buffers: [processes.len][]u8 = undefined;
    for (&buffers) |*buffer| buffer.* = try allocator.alloc(u8, protocol.frame_max);
    defer for (buffers) |buffer| allocator.free(buffer);

    var threads: [processes.len]std.Thread = undefined;
    for (&threads, processes, buffers) |*thread, process, buffer| {
        thread.* = try std.Thread.spawn(.{}, process_run, .{ harness, process, buffer });
    }

    var prng = stdx.PRNG.from_seed(0x5eed_4a3d);
    var request_next: u64 = 1;
    // How many passes each slot's assignment has stood: one that stands
    // for this many was taken by no process, or never finished, and the
    // test stops there rather than wait for ever. A process takes a CALL
    // within a few of its polls, so a normal run's longest wait is a
    // tiny fraction of the bound (some 15,000 passes, of 10,000,000).
    var standing: [Bus.slot_count]u64 = @splat(0);
    const standing_max: u64 = 10_000_000;
    var stuck = false;
    var passes: u64 = 0;
    while (true) : (passes += 1) {
        harness.bus.poll_responses();
        var all_free = true;
        for (0..Bus.slot_count) |index| {
            const slot_index: u8 = @intCast(index);
            if (harness.bus.slot_available(slot_index)) {
                standing[index] = 0;
                if (request_next > calls) continue;
                const owner = processes[prng.index(&processes)];
                server_publish(harness, slot_index, request_next, owner);
                request_next += 1;
            } else if (harness.bus.call_outstanding[slot_index] and
                prng.chance(stdx.PRNG.ratio(1, give_up_one_in)))
            {
                harness.bus.release(slot_index);
                harness.given_up += 1;
            }
            standing[index] += 1;
            if (standing[index] > standing_max) stuck = true;
            all_free = false;
        }
        if (stuck) break;
        if (all_free and request_next > calls) break;
        if (passes % 64 == 0) std.Thread.yield() catch {};
    }
    harness.stop.store(true, .seq_cst);
    for (threads) |thread| thread.join();

    // An assignment no process took or finished: lost.
    try std.testing.expect(!stuck);

    var ran: u32 = 0;
    for (1..calls + 1) |request_id| {
        const runs = harness.runs[request_id].load(.seq_cst);
        // Never twice.
        try std.testing.expect(runs <= 1);
        try std.testing.expect(harness.answered[request_id] <= 1);
        // An answer read is one the process ran.
        if (harness.answered[request_id] == 1) try std.testing.expectEqual(@as(u8, 1), runs);
        ran += runs;
    }
    try std.testing.expectEqual(@as(u32, 0), harness.process_bad.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), harness.answers_bad);
    try std.testing.expectEqual(@as(u32, 0), harness.broken);
    // Every CALL answered or given up, once.
    try std.testing.expectEqual(@as(u32, calls), harness.answered_count + harness.given_up);
    // Both kinds happened: the test is not one of answers only.
    try std.testing.expect(harness.given_up > 0);
    try std.testing.expect(harness.answered_count > 0);
    try std.testing.expect(ran >= harness.answered_count);
}
