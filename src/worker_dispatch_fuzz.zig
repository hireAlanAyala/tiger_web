//! Worker dispatch boundary fuzzer — drives WorkerDispatch through runs
//! given to a few worker processes, against a model of what each slot
//! holds. The processes answer with every kind of protocol-16 RESULT
//! (none, named, threw), with RESULTs that are not a worker's, with
//! frames that are not an answer at all (another request id, a bad
//! checksum, cut short, another tag, a QUERY that does not parse), and
//! with QUERYs the server refuses up to and past the query limit. Time
//! passes; runs past their deadline, and runs cut short by a query past
//! the limit, are stopped; a stopped run's process writes a QUERY or a
//! frame of another run (it is waited on still), or its RESULT or the
//! empty answer (it has settled, and the slot is freed); one past its
//! grace is to be killed, and nothing it writes after is looked at;
//! processes close, and are reaped by their supervisor, the reap before
//! the close or after it, with any of the rest between the two (a
//! process reaped and not yet closed writes nothing, and is still sent
//! runs: its channel is ready until its close is read).
//!
//! Verifies, after every event, that the slots are what the model says,
//! and:
//! - every run comes to exactly one end: its RESULT, its deadline, a
//!   query past the limit, or its process's close while it was out
//!   (I3);
//! - a process holds at most one run, and is idle exactly when it holds
//!   none (I7): a run the server ended keeps its process until the
//!   process settles, closes, or is killed;
//! - a stopped run's slot names no process, nothing its process writes
//!   after the stop is read as the run's, and only its settling or its
//!   process's reap frees it (I8);
//! - a run whose process closed is held, its slot given to no other run
//!   and nothing in it read, until that process is reaped: a close, or
//!   a kill asked, is not a death;
//! - the kill of a stopped run's process is asked for once (I9).
//!
//! Follows TigerBeetle's fuzz pattern: library called by fuzz_tests.zig.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const constants = @import("framework/constants.zig");
const wd_mod = @import("framework/worker_dispatch.zig");
const protocol = @import("framework/protocol.zig");
const shm_layout = @import("framework/shm_layout.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const DummyStorage = @import("fuzz_lib.zig").DummyStorage;
const PRNG = @import("stdx").PRNG;

const slot_count = 8;
const WorkerDispatch = wd_mod.WorkerDispatchType(slot_count);
const Entry = WorkerDispatch.Entry;
const Crc32 = std.hash.crc.Crc32;
const log = std.log.scoped(.fuzz);

/// The worker processes runs are given to: fewer than the slots, so
/// that a dispatch often finds no idle process.
const owners = [_]u64{ 0xF021, 0xF022, 0xF023, 0xF024, 0xF025 };
comptime {
    assert(owners.len < slot_count);
}

const timeout_min_ticks = constants.worker_timeout_min_ms / constants.tick_ms;
const timeout_max_ticks = constants.worker_timeout_max_ticks;
const grace_ticks = constants.worker_stop_grace_ticks;

/// What the model knows of the run in one slot. A run whose answer
/// came is taken at once (`end_take`), so the model has no `completed`.
const Run = struct {
    state: State = .free,
    owner: u64 = 0,
    request_id: u64 = 0,
    dispatched_tick: u32 = 0,
    timeout_ticks: u32 = 0,
    stop_tick: u32 = 0,
    kill_asked: bool = false,
    /// Its process was reaped while the run was out (the entry's
    /// `owner_reaped`): its close, read later, frees the entry.
    reaped: bool = false,
    /// The run has come to its end: never twice (I3).
    ended: bool = false,
    queries: u8 = 0,

    /// `gone`: its process closed, not reaped: the entry is held.
    const State = enum { free, in_flight, stopping, gone };
};

const Counters = struct {
    dispatches: u64 = 0,
    dispatches_no_process: u64 = 0,
    ends_none: u64 = 0,
    ends_named: u64 = 0,
    ends_threw: u64 = 0,
    ends_malformed: u64 = 0,
    ends_queries: u64 = 0,
    ends_deadline: u64 = 0,
    ends_process: u64 = 0,
    held_reaped: u64 = 0,
    reaped_first: u64 = 0,
    sent_after_reap: u64 = 0,
    rejected: u64 = 0,
    refused_queries: u64 = 0,
    late_answers: u64 = 0,
    stops_settled_empty: u64 = 0,
    stops_settled_result: u64 = 0,
    stops_ignored: u64 = 0,
    stops_closed: u64 = 0,
    kills: u64 = 0,
};

/// Where an owner's process is, as its supervisor and the server see it:
/// `live` (it runs, and its connection is up), `closed` (its connection
/// closed, and it is not reaped: it may still run, and write into the
/// slot held for it), `reaped` (its supervisor reaped it, and the server
/// has not read its close: it writes nothing, and its channel is still
/// ready, so a run may still be sent to it). A close and a reap both
/// seen, in either order, make it `live` again: the id stands for a new
/// process from then on.
const Phase = enum { live, closed, reaped };

const Fuzz = struct {
    wd: *WorkerDispatch,
    models: [slot_count]Run = [_]Run{.{}} ** slot_count,
    phases: [owners.len]Phase = [_]Phase{.live} ** owners.len,
    counters: Counters = .{},
    prng: *PRNG,
    tick: u32 = 1,
    /// The last dispatch's entry: each dispatch's is later, so that no
    /// two runs out are of one dispatch.
    op_last: u64 = 0,
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    _ = allocator;
    var prng = PRNG.from_seed(args.seed);
    const events_max = args.events_max orelse 10_000;

    var wd = WorkerDispatch.init_test();
    defer wd.deinit_test();
    // Half the seeds start every slot a few frames short of the
    // sequence number's wrap, so that the wrap and its skip of 0 are
    // run through as often as a fresh slot (`shm_layout.sequence_next`).
    if (prng.boolean()) {
        for (&wd.server_seqs) |*sequence| {
            sequence.* = std.math.maxInt(u32) - prng.range_inclusive(u32, 0, 8);
        }
    }

    var fuzz: Fuzz = .{ .wd = &wd, .prng = &prng };

    for (0..events_max) |_| {
        fuzz.tick +%= 1;
        const action = prng.range_inclusive(u32, 0, 99);
        if (action < 18) {
            fuzz_dispatch(&fuzz);
        } else if (action < 32) {
            fuzz_answer(&fuzz);
        } else if (action < 37) {
            fuzz_answer_malformed(&fuzz);
        } else if (action < 48) {
            fuzz_not_an_answer(&fuzz);
        } else if (action < 54) {
            fuzz_refused_queries(&fuzz);
        } else if (action < 62) {
            fuzz_time_passes(&fuzz);
        } else if (action < 70) {
            fuzz_deadlines(&fuzz);
        } else if (action < 78) {
            fuzz_stopped_answer(&fuzz);
        } else if (action < 84) {
            fuzz_stops_overdue(&fuzz);
        } else if (action < 88) {
            fuzz_process_closes(&fuzz);
        } else if (action < 92) {
            fuzz_process_reaped(&fuzz);
        } else {
            // Nothing written since, or only by a process that is gone:
            // nothing changes.
            fuzz_gone_writes(&fuzz);
            wd.poll_completions(&DummyStorage{}, fuzz.tick);
            assert(wd.take_completed() == null);
            assert(wd.take_cut_short() == null);
            assert(wd.take_settled() == null);
        }

        wd.invariants();
        model_check(&fuzz);
    }

    const c = &fuzz.counters;
    log.info("Worker dispatch fuzz: dispatches={d} (no process {d}) " ++
        "ends none={d} named={d} threw={d} malformed={d} queries={d} " ++
        "deadline={d} process={d} rejected={d} refused_queries={d} " ++
        "late={d} settled empty={d} result={d} ignored={d} closed={d} kills={d} " ++
        "held then reaped={d} reaped first={d} sent after the reap={d}", .{
        c.dispatches,          c.dispatches_no_process, c.ends_none,
        c.ends_named,          c.ends_threw,            c.ends_malformed,
        c.ends_queries,        c.ends_deadline,         c.ends_process,
        c.rejected,            c.refused_queries,       c.late_answers,
        c.stops_settled_empty, c.stops_settled_result,  c.stops_ignored,
        c.stops_closed,        c.kills,                 c.held_reaped,
        c.reaped_first,        c.sent_after_reap,
    });
    assert(c.dispatches > 0);
    assert(c.ends_none + c.ends_named + c.ends_threw > 0);
    assert(c.ends_malformed > 0);
    assert(c.ends_deadline > 0);
    assert(c.rejected > 0);
    assert(c.held_reaped > 0);
    assert(c.reaped_first > 0);
    assert(c.sent_after_reap > 0);
}

// =========================================================================
// The model
// =========================================================================

/// The slots are what the model says, and each process holds at most
/// one run (I7).
fn model_check(fuzz: *const Fuzz) void {
    const wd = fuzz.wd;
    for (&wd.entries, &fuzz.models, 0..) |*entry, *run, index| {
        const header = &wd.region.?.slots[index].header;
        switch (run.state) {
            .free => {
                assert(entry.state == .free);
                assert(header.owner == 0);
                continue;
            },
            .in_flight => {
                assert(entry.state == .in_flight);
                assert(!run.ended);
                assert(header.owner == run.owner);
                assert(entry.queries == run.queries);
                assert(!entry.kill_asked);
                // A run cut short is stopped in the poll that cut it.
                assert(entry.run_failure == .none);
            },
            .stopping => {
                assert(entry.state == .stopping);
                assert(run.ended);
                // I8: the slot no longer names the process, and nothing
                // it wrote since was read.
                assert(header.owner == 0);
                assert(entry.result_len == 0);
                assert(entry.result_kind == .none);
                assert(entry.stop_tick == run.stop_tick);
                assert(entry.kill_asked == run.kill_asked);
                // One that settled is released in the poll that saw it.
                assert(!entry.settled);
            },
            .gone => {
                assert(entry.state == .gone);
                assert(run.ended);
                assert(header.owner == 0);
                assert(!entry.owner_reaped);
            },
        }
        if (run.state == .in_flight or run.state == .stopping) {
            assert(entry.owner_reaped == run.reaped);
        }
        assert(entry.owner == run.owner);
        assert(entry.request_id == run.request_id);
        assert(entry.dispatched_tick == run.dispatched_tick);
        assert(entry.timeout_ticks == run.timeout_ticks);
    }
    for (owners, fuzz.phases) |owner, phase| {
        var held: u8 = 0;
        for (&fuzz.models) |*run| {
            if (run.state == .free or run.owner != owner) continue;
            held += 1;
            switch (phase) {
                // Closed: its run ended, and is held; reaped: nothing of
                // it is held yet (the close frees it), and what is out
                // was out at the reap or sent since.
                .closed => assert(run.state == .gone),
                .reaped => assert(run.state != .gone),
                .live => if (run.reaped) unreachable,
            }
        }
        assert(held <= 1);
        assert(wd.idle(owner) == (held == 0));
    }
}

/// The run in `slot` comes to its end, once (I3).
fn run_end(fuzz: *Fuzz, slot: u8) void {
    const run = &fuzz.models[slot];
    assert(run.state != .free);
    assert(!run.ended);
    run.ended = true;
}

/// A slot the model holds in `state`, picked at random, or null.
fn pick(fuzz: *Fuzz, state: Run.State) ?u8 {
    return pick_of(fuzz, state, null);
}

/// A slot the model holds in `state` whose process may write into it
/// now (`phase`: a process that is reaped writes nothing), picked at
/// random, or null.
fn pick_writer(fuzz: *Fuzz, state: Run.State, phase: Phase) ?u8 {
    return pick_of(fuzz, state, phase);
}

fn pick_of(fuzz: *Fuzz, state: Run.State, phase: ?Phase) ?u8 {
    var indices: [slot_count]u8 = undefined;
    var count: u8 = 0;
    for (&fuzz.models, 0..) |*run, index| {
        if (run.state != state) continue;
        if (phase) |wanted| {
            if (fuzz.phases[owner_index(run.owner)] != wanted) continue;
        }
        indices[count] = @intCast(index);
        count += 1;
    }
    if (count == 0) return null;
    return indices[fuzz.prng.range_inclusive(u8, 0, count - 1)];
}

/// The answer the process wrote to `slot` was read: the run is
/// `completed`, its slot no longer names the process, and the server
/// takes it (the only one completed). `end_release` frees the slot.
fn end_take(fuzz: *Fuzz, slot: u8) *const Entry {
    const wd = fuzz.wd;
    const entry = &wd.entries[slot];
    assert(entry.state == .completed);
    assert(entry.answered_tick == fuzz.tick);
    assert(wd.region.?.slots[slot].header.owner == 0);
    assert(wd.take_completed().? == entry);
    // A process whose answer waits to be taken is not idle (I7).
    assert(!wd.idle(fuzz.models[slot].owner));
    run_end(fuzz, slot);
    return entry;
}

fn end_release(fuzz: *Fuzz, slot: u8) void {
    fuzz.wd.release(&fuzz.wd.entries[slot]);
    fuzz.models[slot] = .{};
    assert(fuzz.wd.take_completed() == null);
}

// =========================================================================
// Actions
// =========================================================================

/// A dispatch is given to an idle process, in the first free slot.
fn fuzz_dispatch(fuzz: *Fuzz) void {
    const wd = fuzz.wd;
    var idle: [owners.len]u64 = undefined;
    var idle_count: u8 = 0;
    for (owners, fuzz.phases) |owner, phase| {
        if (!wd.idle(owner)) continue;
        // Its connection closed: not ready, given nothing. One reaped
        // and not yet closed is still ready.
        if (phase == .closed) continue;
        idle[idle_count] = owner;
        idle_count += 1;
    }
    if (idle_count == 0) {
        fuzz.counters.dispatches_no_process += 1;
        return;
    }
    const owner = idle[fuzz.prng.range_inclusive(u8, 0, idle_count - 1)];
    const slot = wd.acquire_slot() orelse return;
    for (fuzz.models[0..slot]) |*run| assert(run.state != .free);
    assert(fuzz.models[slot].state == .free);

    fuzz.op_last += fuzz.prng.range_inclusive(u64, 1, 1_000);
    const op = fuzz.op_last;
    const index = fuzz.prng.range_inclusive(u8, 0, constants.dispatches_per_handle_max - 1);
    // Each worker has its own timeout, anywhere in the range.
    const timeout_ticks = fuzz.prng.range_inclusive(u32, timeout_min_ticks, timeout_max_ticks);
    wd.dispatch(
        slot,
        "fuzz_worker",
        "fuzz_args",
        .{ .op = op, .index = index },
        owner,
        fuzz.tick,
        timeout_ticks,
    );
    if (fuzz.phases[owner_index(owner)] == .reaped) fuzz.counters.sent_after_reap += 1;
    fuzz.models[slot] = .{
        .state = .in_flight,
        .owner = owner,
        .request_id = wd.entries[slot].request_id,
        .dispatched_tick = fuzz.tick,
        .timeout_ticks = timeout_ticks,
    };
    fuzz.counters.dispatches += 1;
}

/// Random bytes of `len`, in a buffer of this function's.
fn data_random(fuzz: *Fuzz, len: usize) []const u8 {
    const Data = struct {
        var bytes: [constants.frame_max]u8 = undefined;
    };
    assert(len <= Data.bytes.len);
    fuzz.prng.fill(Data.bytes[0..len]);
    return Data.bytes[0..len];
}

/// A length in `min..max`, often at one end.
fn len_random(fuzz: *Fuzz, min: usize, max: usize) usize {
    assert(min <= max);
    return switch (fuzz.prng.range_inclusive(u8, 0, 3)) {
        0 => min,
        1 => max,
        else => fuzz.prng.range_inclusive(usize, min, max),
    };
}

fn named_random(fuzz: *Fuzz) protocol.WorkerResult {
    return .{ .named = .{
        .operation = fuzz.prng.range_inclusive(protocol.OperationValue, 1, 0xFFFF),
        .id = fuzz.prng.int(u128),
        .data = data_random(fuzz, len_random(fuzz, 2, constants.worker_result_max)),
    } };
}

/// A run's process answers with a RESULT that is a worker's: it named
/// nothing, it named one operation, or it threw.
fn fuzz_answer(fuzz: *Fuzz) void {
    const slot = pick_writer(fuzz, .in_flight, .live) orelse return;
    var payload: [protocol.worker_result_payload_max]u8 = undefined;
    const Kind = enum { none, named, threw };
    const result: protocol.WorkerResult = switch (fuzz.prng.enum_uniform(Kind)) {
        .none => .none,
        .named => named_random(fuzz),
        .threw => .{
            .threw = data_random(fuzz, len_random(fuzz, 0, constants.worker_result_max)),
        },
    };
    const payload_len = protocol.build_worker_result(&payload, result);
    write_result(fuzz.wd, slot, fuzz.models[slot].request_id, payload[0..payload_len]);
    fuzz.wd.poll_completions(&DummyStorage{}, fuzz.tick);

    const entry = end_take(fuzz, slot);
    switch (result) {
        .none => {
            assert(entry.result_kind == .none);
            assert(entry.run_failure == .none);
            assert(entry.result_len == 0);
            fuzz.counters.ends_none += 1;
        },
        .named => |named| {
            assert(entry.result_kind == .named);
            assert(entry.run_failure == .none);
            assert(entry.result_operation == named.operation);
            assert(entry.result_id == named.id);
            assert(std.mem.eql(u8, entry.result_data_slice(), named.data));
            fuzz.counters.ends_named += 1;
        },
        .threw => |text| {
            assert(entry.result_kind == .threw);
            assert(entry.run_failure == .threw);
            assert(std.mem.eql(u8, entry.result_data_slice(), text));
            fuzz.counters.ends_threw += 1;
        },
    }
    end_release(fuzz, slot);
}

/// A run's process answers with a RESULT that is not a worker's
/// (`protocol.parse_worker_result` refuses it): an answer came, and
/// the run has failed.
fn fuzz_answer_malformed(fuzz: *Fuzz) void {
    const slot = pick_writer(fuzz, .in_flight, .live) orelse return;
    const Buffer = struct {
        var bytes: [constants.frame_max - 9]u8 = undefined;
    };
    const buf = &Buffer.bytes;
    const Malformed = enum {
        empty,
        flag_handler,
        flag_unknown,
        success_short,
        none_with_bytes,
        named_id_short,
        named_data_short,
        named_data_over,
        threw_text_over,
    };
    const payload: []const u8 = switch (fuzz.prng.enum_uniform(Malformed)) {
        .empty => buf[0..0],
        // A handler's flags (a worker cannot give them), or no flag.
        .flag_handler, .flag_unknown => |malformed| payload: {
            buf[0] = if (malformed == .flag_handler)
                fuzz.prng.range_inclusive(u8, 2, 3)
            else
                fuzz.prng.range_inclusive(u8, 4, 0xFF);
            const len = len_random(fuzz, 0, 64);
            stdx.copy_disjoint(.exact, u8, buf[1..][0..len], data_random(fuzz, len));
            break :payload buf[0 .. 1 + len];
        },
        .success_short => payload: {
            buf[0] = 0;
            buf[1] = fuzz.prng.int(u8);
            break :payload buf[0..fuzz.prng.range_inclusive(usize, 1, 2)];
        },
        .none_with_bytes => payload: {
            @memset(buf[0..3], 0);
            const len = len_random(fuzz, 1, 64);
            stdx.copy_disjoint(.exact, u8, buf[3..][0..len], data_random(fuzz, len));
            break :payload buf[0 .. 3 + len];
        },
        .named_id_short, .named_data_short, .named_data_over => |malformed| payload: {
            buf[0] = 0;
            const operation = fuzz.prng.range_inclusive(protocol.OperationValue, 1, 0xFFFF);
            std.mem.writeInt(protocol.OperationValue, buf[1..3], operation, .big);
            // After the operation: the id (16 bytes) and the data.
            const len: usize = switch (malformed) {
                .named_id_short => fuzz.prng.range_inclusive(usize, 0, 15),
                .named_data_short => 16 + fuzz.prng.range_inclusive(usize, 0, 1),
                .named_data_over => 16 + len_random(
                    fuzz,
                    constants.worker_result_max + 1,
                    buf.len - 3 - 16,
                ),
                else => unreachable,
            };
            stdx.copy_disjoint(.exact, u8, buf[3..][0..len], data_random(fuzz, len));
            break :payload buf[0 .. 3 + len];
        },
        .threw_text_over => payload: {
            buf[0] = 1;
            const len = len_random(fuzz, constants.worker_result_max + 1, buf.len - 1);
            stdx.copy_disjoint(.exact, u8, buf[1..][0..len], data_random(fuzz, len));
            break :payload buf[0 .. 1 + len];
        },
    };
    assert(protocol.parse_worker_result(payload) == null);
    write_result(fuzz.wd, slot, fuzz.models[slot].request_id, payload);
    fuzz.wd.poll_completions(&DummyStorage{}, fuzz.tick);

    const entry = end_take(fuzz, slot);
    assert(entry.run_failure == .answer_malformed);
    assert(entry.result_len == 0);
    fuzz.counters.ends_malformed += 1;
    end_release(fuzz, slot);
}

/// A run's process writes something that is not an answer to its CALL:
/// not read as one, not answered, and the run is still out.
fn fuzz_not_an_answer(fuzz: *Fuzz) void {
    const slot = pick_writer(fuzz, .in_flight, .live) orelse return;
    const wd = fuzz.wd;
    const request_id = fuzz.models[slot].request_id;
    var none: [3]u8 = undefined;
    const none_len = protocol.build_worker_result(&none, .none);
    const NotAnAnswer = enum {
        request_id_other,
        checksum_bad,
        frame_short,
        tag_other,
        query_short,
        query_mode_unknown,
    };
    switch (fuzz.prng.enum_uniform(NotAnAnswer)) {
        .request_id_other => {
            const other = request_id +% fuzz.prng.range_inclusive(u64, 1, 1_000_000);
            write_result(wd, slot, other, none[0..none_len]);
        },
        .checksum_bad => {
            write_result(wd, slot, request_id, none[0..none_len]);
            wd.region.?.slots[slot].header.response_crc +%= 1;
        },
        .frame_short => {
            var frame = [_]u8{0} ** 8;
            frame[0] = @intFromEnum(protocol.CallTag.result);
            const len = fuzz.prng.range_inclusive(usize, 1, frame.len);
            write_raw_frame(wd, slot, frame[0..len]);
        },
        .tag_other => {
            const tags = [_]protocol.CallTag{ .call, .query_result, .ready };
            const tag = tags[fuzz.prng.index(&tags)];
            write_frame(wd, slot, @intFromEnum(tag), request_id, none[0..none_len]);
        },
        // A QUERY is at least its query id and SQL length: tag and
        // request id only.
        .query_short => {
            write_frame(wd, slot, @intFromEnum(protocol.CallTag.query), request_id, "");
        },
        .query_mode_unknown => {
            var payload: [6]u8 = undefined;
            std.mem.writeInt(u16, payload[0..2], 0, .big); // query_id.
            std.mem.writeInt(u16, payload[2..4], 0, .big); // sql_len = 0.
            payload[4] = 0xFF; // Invalid mode byte.
            payload[5] = 0; // param_count = 0.
            write_frame(wd, slot, @intFromEnum(protocol.CallTag.query), request_id, &payload);
        },
    }
    const server_seq = wd.server_seqs[slot];
    wd.poll_completions(&DummyStorage{}, fuzz.tick);
    assert(wd.entries[slot].state == .in_flight);
    assert(wd.server_seqs[slot] == server_seq);
    assert(wd.take_completed() == null);
    fuzz.counters.rejected += 1;
}

/// QUERYs that parse, whose SQL is empty or longer than
/// `protocol.sql_max`: one, or a run of them past the query limit.
fn fuzz_refused_queries(fuzz: *Fuzz) void {
    const slot = pick_writer(fuzz, .in_flight, .live) orelse return;
    const count: u32 = if (fuzz.prng.range_inclusive(u8, 0, 7) == 0)
        constants.worker_queries_max + 1
    else
        1;
    for (0..count) |_| {
        if (fuzz.models[slot].state != .in_flight) break;
        refused_query(fuzz, slot);
    }
}

/// A QUERY answered as a failed query (no row set), the database never
/// asked (`DummyStorage` stops the fuzzer if it is). One past the query
/// limit is answered so too, and cuts the run short: the server ends it,
/// failed, and stops it as at a deadline (`run_stop` in
/// `server_workers.zig`). Its process is still in the run's function,
/// so it is not idle and its slot is not freed (I7, I8).
fn refused_query(fuzz: *Fuzz, slot: u8) void {
    const wd = fuzz.wd;
    assert(fuzz.models[slot].state == .in_flight);
    const sql_len: u16 = if (fuzz.prng.boolean())
        0
    else
        fuzz.prng.range_inclusive(u16, protocol.sql_max + 1, std.math.maxInt(u16));
    const Payload = struct {
        var bytes: [6 + std.math.maxInt(u16)]u8 = undefined;
    };
    const payload = Payload.bytes[0 .. 6 + @as(usize, sql_len)];
    std.mem.writeInt(u16, payload[0..2], fuzz.prng.int(u16), .big); // query_id.
    std.mem.writeInt(u16, payload[2..4], sql_len, .big);
    @memset(payload[4..][0..sql_len], ' ');
    payload[4 + @as(usize, sql_len)] = fuzz.prng.range_inclusive(u8, 0, 1); // mode.
    payload[5 + @as(usize, sql_len)] = 0; // param_count.
    const request_id = fuzz.models[slot].request_id;
    write_frame(wd, slot, @intFromEnum(protocol.CallTag.query), request_id, payload);

    const over_limit = fuzz.models[slot].queries == constants.worker_queries_max;
    const server_seq = wd.server_seqs[slot];
    wd.poll_completions(&DummyStorage{}, fuzz.tick);
    // Answered either way: [tag][request_id][query_id], no row set.
    assert(wd.server_seqs[slot] == shm_layout.sequence_next(server_seq));
    const answer = &wd.region.?.slots[slot];
    assert(answer.header.request_len == 1 + 8 + 2);
    assert(answer.request[0] == @intFromEnum(protocol.CallTag.query_result));
    if (over_limit) {
        const entry = &wd.entries[slot];
        assert(entry.state == .in_flight);
        assert(entry.run_failure == .queries_too_many);
        assert(entry.result_len == 0);
        assert(entry.answered_tick == fuzz.tick);
        // Never completed: nothing of it is an answer.
        assert(wd.take_completed() == null);
        assert(wd.take_cut_short().? == entry);
        assert(!wd.idle(fuzz.models[slot].owner));
        run_end(fuzz, slot);
        wd.stop(entry, fuzz.tick, grace_ticks);
        assert(wd.take_cut_short() == null);
        assert(wd.region.?.slots[slot].header.owner == 0);
        fuzz.models[slot].state = .stopping;
        fuzz.models[slot].stop_tick = fuzz.tick;
        fuzz.counters.ends_queries += 1;
    } else {
        fuzz.models[slot].queries += 1;
        assert(wd.entries[slot].state == .in_flight);
        fuzz.counters.refused_queries += 1;
    }
}

/// Time passes: a little, or to one tick either side of a run's
/// deadline or of a stopped run's grace. Never back.
fn fuzz_time_passes(fuzz: *Fuzz) void {
    const prng = fuzz.prng;
    var target = fuzz.tick +% prng.range_inclusive(u32, 0, timeout_min_ticks);
    if (prng.boolean()) {
        if (pick(fuzz, .in_flight)) |slot| {
            const run = &fuzz.models[slot];
            target = run.dispatched_tick +% run.timeout_ticks;
        }
    } else if (prng.boolean()) {
        if (pick(fuzz, .stopping)) |slot| {
            target = fuzz.models[slot].stop_tick +% grace_ticks;
        }
    }
    target -%= prng.range_inclusive(u32, 0, 1);
    if (target -% fuzz.tick < std.math.maxInt(u32) / 2) fuzz.tick = target;
}

/// Each run past its own deadline, in slot order, ends unanswered and
/// is stopped: its slot no longer names its process, which has the
/// grace to say it is free.
fn fuzz_deadlines(fuzz: *Fuzz) void {
    const wd = fuzz.wd;
    for (0..slot_count + 1) |_| {
        var expected: ?u8 = null;
        for (&fuzz.models, 0..) |*run, index| {
            if (run.state != .in_flight) continue;
            if (fuzz.tick -% run.dispatched_tick >= run.timeout_ticks) {
                expected = @intCast(index);
                break;
            }
        }
        const expired = wd.expire_past_deadline(fuzz.tick) orelse {
            assert(expected == null);
            return;
        };
        const slot = wd.entry_index(expired);
        assert(slot == expected.?);
        assert(expired.state == .in_flight);
        run_end(fuzz, slot);
        wd.stop(expired, fuzz.tick, grace_ticks);
        fuzz.models[slot].state = .stopping;
        fuzz.models[slot].stop_tick = fuzz.tick;
        fuzz.counters.ends_deadline += 1;
    } else unreachable;
}

/// A stopped run's process writes. Its RESULT (one it wrote before it
/// saw the stop) or the empty answer (it saw the stop) says it has
/// settled: the slot is freed, and nothing of the RESULT is read (I8).
/// A QUERY, or a RESULT of another request, leaves it waited on: the
/// process may still be in the run's function. After its kill is asked
/// nothing it writes is looked at: its close frees the slot.
fn fuzz_stopped_answer(fuzz: *Fuzz) void {
    const slot = pick_writer(fuzz, .stopping, .live) orelse return;
    const wd = fuzz.wd;
    const request_id = fuzz.models[slot].request_id;
    const Write = enum { empty, result, result_other, query };
    const write = fuzz.prng.enum_uniform(Write);
    var payload: [protocol.worker_result_payload_max]u8 = undefined;
    switch (write) {
        .empty => write_empty(wd, slot),
        .result, .result_other => {
            const payload_len = protocol.build_worker_result(&payload, named_random(fuzz));
            const id = if (write == .result)
                request_id
            else
                request_id +% fuzz.prng.range_inclusive(u64, 1, 1_000_000);
            write_result(wd, slot, id, payload[0..payload_len]);
        },
        .query => {
            // A QUERY: [query_id][sql_len][sql][mode][param_count].
            const sql = "SELECT 1";
            std.mem.writeInt(u16, payload[0..2], 0, .big);
            std.mem.writeInt(u16, payload[2..4], sql.len, .big);
            stdx.copy_disjoint(.exact, u8, payload[4..][0..sql.len], sql);
            payload[4 + sql.len] = 0;
            payload[5 + sql.len] = 0;
            const tag = @intFromEnum(protocol.CallTag.query);
            write_frame(wd, slot, tag, request_id, payload[0 .. 6 + sql.len]);
        },
    }
    const server_seq = wd.server_seqs[slot];
    wd.poll_completions(&DummyStorage{}, fuzz.tick);
    const entry = &wd.entries[slot];
    // Nothing is answered, and nothing is an answer to take.
    assert(wd.server_seqs[slot] == server_seq);
    assert(wd.take_completed() == null);
    assert(entry.state == .stopping);
    assert(entry.result_len == 0);
    assert(entry.result_kind == .none);
    const settles = !fuzz.models[slot].kill_asked and (write == .empty or write == .result);
    if (!settles) {
        assert(!entry.settled);
        assert(wd.take_settled() == null);
        if (fuzz.models[slot].kill_asked) {
            fuzz.counters.stops_ignored += 1;
        } else {
            fuzz.counters.late_answers += 1;
        }
        return;
    }
    assert(entry.settled);
    assert(wd.take_settled().? == entry);
    // Not idle until it is released: one run per process (I7).
    const owner = fuzz.models[slot].owner;
    assert(!wd.idle(owner));
    wd.release(entry);
    assert(wd.take_settled() == null);
    assert(wd.idle(owner));
    fuzz.models[slot] = .{};
    switch (write) {
        .empty => fuzz.counters.stops_settled_empty += 1,
        .result => fuzz.counters.stops_settled_result += 1,
        .result_other, .query => unreachable,
    }
}

/// Each stopped run past its grace whose process the server has not
/// yet been asked to kill, in slot order: asked for once (I9). The run
/// keeps its slot until the process's connection closes.
fn fuzz_stops_overdue(fuzz: *Fuzz) void {
    const wd = fuzz.wd;
    for (0..slot_count + 1) |_| {
        var expected: ?u8 = null;
        for (&fuzz.models, 0..) |*run, index| {
            if (run.state != .stopping or run.kill_asked) continue;
            if (fuzz.tick -% run.stop_tick >= grace_ticks) {
                expected = @intCast(index);
                break;
            }
        }
        const overdue = wd.stop_overdue(fuzz.tick) orelse {
            assert(expected == null);
            return;
        };
        const slot = wd.entry_index(overdue);
        assert(slot == expected.?);
        assert(overdue.state == .stopping);
        assert(overdue.kill_asked);
        fuzz.models[slot].kill_asked = true;
        fuzz.counters.kills += 1;
    } else unreachable;
}

/// A worker process's connection closes (it ended, or was killed): the
/// run out to it ends now, unanswered; a run of its being stopped had
/// ended already. Its entry is held until the process is reaped: freed
/// now if it was reaped while the run was out (`owner_reaped`), and
/// otherwise at the reap. A process reaped before its close was read
/// may have been sent a run since: the server frees that at the close
/// (`Processes.sidecar_reaped_closed`, `process_reaped` again).
fn fuzz_process_closes(fuzz: *Fuzz) void {
    const wd = fuzz.wd;
    const owner = owners[fuzz.prng.index(&owners)];
    const phase = &fuzz.phases[owner_index(owner)];
    if (phase.* == .closed) return; // Closed once.
    var expected: ?u8 = null;
    for (&fuzz.models, 0..) |*run, index| {
        if (run.owner != owner) continue;
        if (run.state != .in_flight and run.state != .stopping) continue;
        assert(expected == null); // I7.
        expected = @intCast(index);
    }
    if (wd.entry_of(owner)) |entry| {
        const slot = wd.entry_index(entry);
        assert(slot == expected.?);
        switch (fuzz.models[slot].state) {
            .free, .gone => unreachable,
            .in_flight => {
                run_end(fuzz, slot);
                fuzz.counters.ends_process += 1;
            },
            .stopping => fuzz.counters.stops_closed += 1,
        }
        wd.end_lost(entry);
        if (fuzz.models[slot].reaped) {
            assert(wd.entries[slot].state == .free);
            fuzz.models[slot] = .{};
            assert(phase.* == .reaped);
        } else {
            // Held: the process may still run.
            assert(wd.entries[slot].state == .gone);
            fuzz.models[slot].state = .gone;
            fuzz.models[slot].kill_asked = false;
            assert(!wd.idle(owner));
            assert(wd.acquire_slot() != slot);
        }
    } else {
        assert(expected == null);
    }
    switch (phase.*) {
        .live => phase.* = .closed,
        .reaped => {
            // Reaped first: what it was given since is freed now.
            const held = for (&fuzz.models, 0..) |*run, index| {
                if (run.state == .gone and run.owner == owner) break @as(?u8, @intCast(index));
            } else null;
            wd.process_reaped(owner);
            if (held) |index| {
                assert(wd.entries[index].state == .free);
                fuzz.models[index] = .{};
            }
            assert(wd.idle(owner));
            phase.* = .live;
        },
        .closed => unreachable,
    }
}

/// A process that closed and is not reaped still runs, and writes its
/// run's RESULT into the slot held for it: nothing of it is read.
fn fuzz_gone_writes(fuzz: *Fuzz) void {
    const slot = pick_writer(fuzz, .gone, .closed) orelse return;
    var payload: [protocol.worker_result_payload_max]u8 = undefined;
    const payload_len = protocol.build_worker_result(&payload, named_random(fuzz));
    write_result(fuzz.wd, slot, fuzz.models[slot].request_id, payload[0..payload_len]);
}

/// A worker process is reaped by its supervisor: its run's entry held
/// since its close is freed; one whose run the server has not ended yet
/// (its close not read) is marked, and stays so across whatever comes
/// next (polls, its deadline, its stop, its kill asked) until the close
/// frees it.
fn fuzz_process_reaped(fuzz: *Fuzz) void {
    const wd = fuzz.wd;
    const owner = owners[fuzz.prng.index(&owners)];
    const phase = &fuzz.phases[owner_index(owner)];
    if (phase.* == .reaped) return; // Reaped once.
    const slot: ?u8 = for (&fuzz.models, 0..) |*run, index| {
        if (run.state != .free and run.owner == owner) break @intCast(index);
    } else null;
    wd.process_reaped(owner);
    if (slot) |index| switch (fuzz.models[index].state) {
        .free => unreachable,
        .gone => {
            assert(phase.* == .closed);
            assert(wd.entries[index].state == .free);
            fuzz.models[index] = .{};
            fuzz.counters.held_reaped += 1;
        },
        .in_flight, .stopping => {
            assert(phase.* == .live);
            fuzz.models[index].reaped = true;
            assert(wd.entries[index].owner_reaped);
            fuzz.counters.reaped_first += 1;
        },
    };
    phase.* = switch (phase.*) {
        .live => .reaped,
        .closed => .live,
        .reaped => unreachable,
    };
    if (phase.* == .live) assert(wd.idle(owner));
}

fn owner_index(owner: u64) usize {
    for (owners, 0..) |each, index| {
        if (each == owner) return index;
    }
    unreachable;
}

// =========================================================================
// What a worker process writes
// =========================================================================

/// A RESULT for `request_id`: `[tag][request_id u64 BE][payload]`.
fn write_result(wd: *WorkerDispatch, slot: u8, request_id: u64, payload: []const u8) void {
    write_frame(wd, slot, @intFromEnum(protocol.CallTag.result), request_id, payload);
}

fn write_frame(
    wd: *WorkerDispatch,
    slot: u8,
    tag: u8,
    request_id: u64,
    payload: []const u8,
) void {
    assert(slot < slot_count);
    const pair = &wd.region.?.slots[slot];
    assert(1 + 8 + payload.len <= pair.response.len);
    pair.response[0] = tag;
    std.mem.writeInt(u64, pair.response[1..9], request_id, .big);
    if (payload.len > 0) {
        stdx.copy_disjoint(.exact, u8, pair.response[9..][0..payload.len], payload);
    }
    finalize_response(pair, @intCast(1 + 8 + payload.len), wd.server_seqs[slot]);
}

fn write_raw_frame(wd: *WorkerDispatch, slot: u8, frame: []const u8) void {
    assert(slot < slot_count);
    const pair = &wd.region.?.slots[slot];
    stdx.copy_disjoint(.exact, u8, pair.response[0..frame.len], frame);
    finalize_response(pair, @intCast(frame.len), wd.server_seqs[slot]);
}

/// The empty answer a stopped run's process gives when it is free: no
/// bytes, the checksum of none, at the server's sequence number.
fn write_empty(wd: *WorkerDispatch, slot: u8) void {
    finalize_response(&wd.region.?.slots[slot], 0, wd.server_seqs[slot]);
}

fn finalize_response(pair: *WorkerDispatch.SlotPair, length: u32, server_seq: u32) void {
    pair.header.response_len = length;
    var crc = Crc32.init();
    crc.update(std.mem.asBytes(&length));
    crc.update(pair.response[0..length]);
    pair.header.response_crc = crc.final();
    @atomicStore(u32, &pair.header.sidecar_seq, server_seq, .release);
}
