//! What `src/scripts/handoff_checks.sh disasm` compiles for aarch64 and
//! reads back: rule H's words are atomics, loaded and stored sequentially
//! consistent on both sides (`shm_layout.zig`), and on aarch64 that is
//! `ldar` for every load and `stlr` for every store, with no fence. The
//! check counts them exactly, per function: a load or store of a word
//! that is dropped, added, or made weaker (a monotonic load is `ldr`)
//! changes a count and fails it. Not part of any binary: its exports are
//! the process side (`shm_process.zig`) and the server side
//! (`shm_bus.zig`) of the request region, so that each keeps a symbol of
//! its own.

const shm_process = @import("framework/shm_process.zig");
const ShmBus = @import("framework/shm_bus.zig").SharedMemoryBusType(.{ .slot_count = 4 });
const SlotPair = shm_process.RequestsMap.SlotPair;

/// The lowering itself: a sequentially consistent load and store of a
/// u64, alone.
export fn probe_load(word: *const u64) u64 {
    return @atomicLoad(u64, word, .seq_cst);
}

export fn probe_store(word: *u64, value: u64) void {
    @atomicStore(u64, word, value, .seq_cst);
}

/// The process side. The take: `assignment`, `owner`, `assignment`
/// again, `cancel`; its refusals finish out of line (`finished`). The
/// finish, with nothing or with an answer: `assignment`, `owner`,
/// `done`, then the store of `done`.
export fn process_take(slot: *SlotPair, holder: *shm_process.Holder, process: u64, buf: [*]u8) u8 {
    return @intFromEnum(shm_process.call_take(slot, holder, process, buf[0..slot.request.len]));
}

export fn process_finish(slot: *SlotPair, assignment: u64, process: u64) void {
    shm_process.call_finish_nothing(slot, assignment, process);
}

export fn process_answer(slot: *SlotPair, assignment: u64, process: u64, len: u32) void {
    shm_process.call_answer(slot, assignment, process, len);
}

/// The server side: the publish (`owner`, then `assignment`), one
/// slot's look (`done`, and the reclaim's store), the give-up (`cancel`,
/// or the reclaim of a slot whose process ended).
export fn server_publish(bus: *ShmBus, index: u8, len: u32, owner: u64) void {
    bus.finalize_slot_send(index, len, owner);
}

export fn server_check(bus: *ShmBus, index: u8) void {
    bus.check_response(index);
}

export fn server_release(bus: *ShmBus, index: u8) void {
    bus.release(index);
}
