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

/// The worker region's process side, beside the take and finish above
/// (which it shares). A query: `assignment`, `owner` (still this run's),
/// `cancel`, then the store of `turn`. A look for its reply: `cancel`,
/// then `reply`.
export fn process_worker_query(
    slot: *SlotPair,
    assignment: u64,
    process: u64,
    k: u64,
    query: [*]const u8,
    len: u32,
) u8 {
    return @intFromEnum(shm_process.worker_query(slot, assignment, process, k, query[0..len]));
}

export fn process_worker_reply(
    slot: *SlotPair,
    assignment: u64,
    k: u64,
    request_id: u64,
    query_id: u16,
    buf: [*]u8,
) u8 {
    const copy = buf[0..slot.request.len];
    const reply = shm_process.worker_reply(slot, assignment, k, request_id, query_id, copy);
    return @intFromEnum(reply);
}

/// The worker region's server side: the publish (`owner`, then
/// `assignment`), the stop (`cancel`, one store), and the poll of one
/// region (each slot's `done`, then its `turn`; the reclaim's store of
/// `assignment`, and a query's `reply`).
const Workers = @import("framework/worker_dispatch.zig").WorkerDispatchType(4);

/// A storage whose every query fails: the poll's code, not the database.
const ProbeStorage = struct {
    pub const QueryMode = enum { query, query_all };
    pub fn query_raw_worker(
        _: *const ProbeStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        _: []u8,
    ) ?[]const u8 {
        return null;
    }
};

export fn server_worker_dispatch(workers: *Workers, index: u8, owner: u64) void {
    workers.dispatch(index, "w", "", .{ .op = 1, .index = 0 }, owner, 0, 1000);
}

export fn server_worker_stop(workers: *Workers, index: u8) void {
    workers.stop(&workers.entries[index], 0, 1);
}

export fn server_worker_poll(workers: *Workers) void {
    workers.poll_completions(&ProbeStorage{}, 0);
}
