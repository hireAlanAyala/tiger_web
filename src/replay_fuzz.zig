//! Replay fuzzer — exercises WAL write + replay round trip.
//!
//! Generates random SQL writes, worker dispatches, and the four entries
//! that resolve a dispatch: the named operation committed, the failure
//! operation committed (both with writes, and maybe dispatches of their
//! own), the run named none, neither operation committed. Replays the
//! WAL against a fresh database and verifies entries parse. Also
//! verifies the pending index recovers correctly.
//!
//! Follows TigerBeetle's fuzz pattern: library called by fuzz_tests.zig.

const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const assert = std.debug.assert;
const constants = @import("framework/constants.zig");
const wal_mod = @import("framework/wal.zig");
const wt = @import("wal_testing.zig");
const Storage = @import("app.zig").Storage;
const replay = @import("replay.zig");
const revocations = @import("framework/revocations.zig");
const FuzzArgs = @import("fuzz_lib.zig").FuzzArgs;
const stdx = @import("stdx");
const PRNG = stdx.PRNG;

const DispatchId = @import("framework/pending_dispatch.zig").DispatchId;

const Wal = wal_mod.WalType(Operation);

/// The log takes any project's operations. These are the fuzzer's own:
/// operations that write (and may dispatch), and the one worker their
/// dispatches name.
const Operation = enum(u16) {
    root = 0,
    write_a = 1,
    write_b = 2,
    write_c = 3,
    fuzz_worker = 4,

    pub fn from_string(name: []const u8) ?Operation {
        return std.meta.stringToEnum(Operation, name);
    }

    pub fn is_mutation(operation: Operation) bool {
        return operation != .root;
    }

    pub fn is_worker(operation: Operation) bool {
        return operation == .fuzz_worker;
    }
};

/// Every log opened here was written by this fuzzer, whole or cut
/// short at a random byte. Recovery must take all of them.
fn wal_open(path: [:0]const u8, pending: ?*Wal.PendingIndex) Wal {
    return Wal.init(path, pending, marker.identity()) catch {
        @panic("replay fuzz: recovery refused the fuzzer's own log");
    };
}

/// The marker a database would hold for the log this fuzzer writes:
/// every worker entry it appends is committed. A copy cut short is
/// opened with the same marker, as a log that lost its end is.
var marker = wt.Marker{};

/// A dispatch that names no worker. A server refuses one before it is
/// logged, but recovery reads from disk and must skip it.
const name_no_worker = "write_a";

comptime {
    assert(Operation.from_string(name_no_worker).? == .write_a);
    assert(!Operation.write_a.is_worker());
}

const log = std.log.scoped(.fuzz);

/// Per-entry record captured during phase 1 — the independent model
/// `crash_restart_equivalence` consumes to derive *expected* pending
/// state at any truncation point. TB's `journal_checker` pattern:
/// maintain an in-memory model alongside writes, then assert recovered
/// state matches the model after a fault. We don't have a live replica
/// running, so we record per-write and replay the model in phase 4.
const EntryRecord = struct {
    end_offset: u64,
    pending: Model,
};

/// The dispatches that are pending, by identity: the model recovery is
/// held to. Sized as the index recovery fills, so the two are full at
/// the same moment.
const Model = struct {
    ids: [constants.pending_dispatches_max]DispatchId = undefined,
    len: u8 = 0,

    fn room(model: *const Model) u8 {
        assert(model.len <= model.ids.len);
        return @intCast(model.ids.len - model.len);
    }

    fn contains(model: *const Model, id: DispatchId) bool {
        for (model.ids[0..model.len]) |held| {
            if (held.eql(id)) return true;
        }
        return false;
    }

    fn add(model: *Model, id: DispatchId) void {
        assert(id.valid());
        assert(model.room() > 0);
        assert(!model.contains(id));
        model.ids[model.len] = id;
        model.len += 1;
    }

    /// The dispatches the entry at `op` carries. Recovery skips one
    /// that names no worker, and its place in the entry is not reused:
    /// the next one keeps its own index.
    fn add_entry(model: *Model, op: u64, dispatches: *const Dispatches) void {
        for (dispatches.names_worker[0..dispatches.count], 0..) |names_worker, index| {
            if (names_worker) model.add(.{ .op = op, .index = @intCast(index) });
        }
    }

    fn remove_random(model: *Model, prng: *PRNG) DispatchId {
        assert(model.len > 0);
        const at = prng.range_inclusive(usize, 0, model.len - 1);
        const id = model.ids[at];
        model.len -= 1;
        if (at < model.len) model.ids[at] = model.ids[model.len];
        return id;
    }
};

const Phase1Result = struct {
    entries_written: u64,
    pending_count: usize,
    revokes: Revokes,
};

/// The revokes phase 1 logs, and the model of `tiger_web_revoked` they
/// leave: each user's cutoff (zero for none, or pruned), as a server's
/// transactions wrote and pruned it (`revocations.prune_below_ms`).
/// A revoke's entry is stamped six hours after the last, so that rows
/// fall out of the 30 days and are pruned.
const Revokes = struct {
    const users = [_]u128{ 0x51, 0x52, 0x53, 0x54, 0x55, 0x56 };
    const step_s: i64 = 6 * std.time.s_per_hour;

    count: u64 = 0,
    /// The time of the last entry, in seconds: an ordinary entry's is
    /// the same, as a log's mutations' never go back.
    timestamp_s: i64 = 0,
    cutoff_newest_ms: i64 = 0,
    table: [users.len]i64 = @splat(0),

    fn next(revokes: *Revokes, prng: *PRNG) struct { cutoff: revocations.Cutoff, timestamp: i64 } {
        revokes.count += 1;
        revokes.timestamp_s += step_s;
        const timestamp = revokes.timestamp_s;
        const user_index = prng.index(&users);
        // Monotone, as the server's are (`Revocations.cutoff`). Taken
        // from the clock, which the entry's time may be ahead of
        // (`StateMachine.mutation_now_ms`): by up to two days here.
        const ahead_s: i64 = if (prng.boolean())
            0
        else
            @intCast(prng.int_inclusive(u64, 8 * step_s));
        const clock_s = @max(timestamp - ahead_s, 1);
        const before_ms = @max(clock_s * std.time.ms_per_s, revokes.cutoff_newest_ms) +
            @as(i64, @intCast(prng.int_inclusive(u64, 999)));
        revokes.cutoff_newest_ms = before_ms;
        const prune_ms = revocations.prune_below_ms(timestamp, before_ms);
        for (&revokes.table) |*row| {
            if (row.* != 0 and row.* < prune_ms) row.* = 0;
        }
        revokes.table[user_index] = @max(revokes.table[user_index], before_ms);
        return .{
            .cutoff = .{ .user = users[user_index], .before_ms = before_ms },
            .timestamp = timestamp,
        };
    }

    /// The table a replay made holds the model, row for row.
    fn check(revokes: *const Revokes, storage: *Storage) void {
        for (users, revokes.table) |user, before_ms| {
            const row = storage.revoked_read(user);
            if (before_ms == 0) assert(row == null) else assert(row.? == before_ms);
        }
    }
};

pub fn main(allocator: std.mem.Allocator, args: FuzzArgs) !void {
    const seed = args.seed;
    const events_max = args.events_max orelse 5_000;
    var prng = PRNG.from_seed(seed);

    // PID + seed scoped — concurrent fuzz processes would otherwise
    // race even at different seeds (one matrix runner reusing its files
    // across re-runs, two same-seed manual replays). PID makes
    // process-collision impossible; seed makes intra-process
    // distinct-fuzzer paths distinct (replay vs codec).
    var path_buf: [paths.path_max]u8 = undefined;
    const wal_path = paths.temporary_seeded(&path_buf, "replay_fuzz", seed, ".wal");
    wt.remove(wal_path);
    defer wt.remove(wal_path);

    marker = .{};

    // entries_log is the independent model phase 4 consumes; phase 1
    // populates it, phase 4 reads it. Heap-allocated so phases share.
    var entries_log = std.ArrayList(EntryRecord).init(allocator);
    defer entries_log.deinit();

    const phase1 = try phase_1_write_entries(&prng, wal_path, events_max, &entries_log);
    const phase2 = try phase_2_replay_writes(wal_path, &phase1.revokes);
    phase_3_verify_pending_index(wal_path, phase1.pending_count);

    log.info("Replay fuzz done: written={d} replayed={d} pending={d} revokes={d}", .{
        phase1.entries_written, phase2.entries_replayed, phase1.pending_count,
        phase1.revokes.count,
    });
    // Generator-coverage gate — at tiny events_max a legit run can
    // produce no entries (every roll lands on .root or !is_mutation).
    if (events_max >= 100) {
        assert(phase1.entries_written > 0);
        assert(phase2.entries_replayed > 0);
        assert(phase1.revokes.count > 0);
    }

    try crash_restart_equivalence(wal_path, &prng, phase2.file_size, entries_log.items, seed);
}

const Phase2Result = struct { file_size: u64, entries_replayed: u64 };

/// Phase 1: write random WAL entries (60% normal / 15% dispatch /
/// 15% completion, of the named operation or the failure operation /
/// 10% dispatch end, neither committed or the run named none). An
/// entry that dispatches carries one to `dispatches_per_handle_max`
/// dispatches, and so may a completion: the submitted operation's
/// handle dispatched the next worker. Records each entry's
/// end_offset and pending-set snapshot in `entries_log` so phase 4 can
/// derive the expected pending state at any truncation.
///
/// **Dual purpose, load-bearing for phase 4:** `model` is the
/// **independent model** that phase 4 asserts WAL recovery matches.
/// Refactoring this loop weakens phase 4's correctness silently if the
/// model drifts from the actual append calls.
///
/// Capacity-matched to recovery: `Wal.PendingIndex` is bounded by
/// `constants.pending_dispatches_max`, and `pending.add()` returns
/// false once at cap. An entry is only given dispatches the model has
/// room for, as a server only logs dispatches its index took.
fn phase_1_write_entries(
    prng: *PRNG,
    wal_path: [:0]const u8,
    events_max: usize,
    entries_log: *std.ArrayList(EntryRecord),
) !Phase1Result {
    var wal = wal_open(wal_path, null);
    var scratch: [8192]u8 = undefined;
    var entries_written: u64 = 0;
    var model: Model = .{};
    var revokes: Revokes = .{};

    for (0..events_max) |i| {
        const op = prng.enum_uniform(Operation);
        if (op == .root) continue;
        if (op.is_worker()) continue;
        assert(op.is_mutation());

        var write_buf: [256]u8 = undefined;
        const writes = write_buf[0..build_write_payload(&write_buf, i)];
        const timestamp = revokes.timestamp_s;

        const roll = prng.range_inclusive(u32, 0, 99);
        if (roll >= 60 and roll < 75 and model.room() > 0) {
            const dispatches = build_dispatches(prng, dispatch_count_random(prng, model.room()));
            wt.append_writes(
                &wal,
                &marker,
                op,
                timestamp,
                writes,
                1,
                dispatches.slice(),
                dispatches.count,
                &scratch,
            );
            model.add_entry(wal.op - 1, &dispatches);
        } else if (roll >= 75 and roll < 90 and model.len > 0) {
            // The operation submitted for the dispatch committed: the
            // one its run named, or its failure operation. Either is an
            // operation of its own, not the worker's.
            const completes = model.remove_random(prng);
            const dispatches = build_dispatches(
                prng,
                if (prng.boolean()) 0 else dispatch_count_random(prng, model.room()),
            );
            const flags: wal_mod.EntryFlags =
                if (prng.boolean()) .completion else .completion_failure;
            wt.append_completion(
                &wal,
                &marker,
                op,
                timestamp,
                writes,
                1,
                dispatches.slice(),
                dispatches.count,
                completes,
                flags,
                &scratch,
            );
            model.add_entry(wal.op - 1, &dispatches);
        } else if (roll >= 90 and model.len > 0) {
            // Resolved in no transaction: neither operation committed,
            // or the run named none.
            const completes = model.remove_random(prng);
            if (prng.boolean()) {
                // Of a log a server of version 4 wrote.
                wt.append_dead_dispatch(&wal, .fuzz_worker, timestamp, completes);
            } else {
                wal.append_dispatch_end(
                    .fuzz_worker,
                    timestamp,
                    completes,
                    .run_named_none,
                    &scratch,
                );
            }
        } else if (roll < 10) {
            const revoke = revokes.next(prng);
            wt.append_writes_revoke(
                &wal,
                &marker,
                op,
                revoke.timestamp,
                writes,
                1,
                revoke.cutoff,
                &scratch,
            );
        } else {
            wt.append_writes(&wal, &marker, op, timestamp, writes, 1, "", 0, &scratch);
        }

        const fstat = std.posix.fstat(wal.fd) catch unreachable;
        try entries_log.append(.{ .end_offset = @intCast(fstat.size), .pending = model });
        entries_written += 1;
    }
    wal.deinit();

    return .{
        .entries_written = entries_written,
        .pending_count = model.len,
        .revokes = revokes,
    };
}

/// Build the deterministic SQL-write payload for a phase-1 entry.
/// Format: u16 sql_len + sql bytes + u8 param_count + u8 type_tag +
/// i64 value. Returns total bytes written.
fn build_write_payload(buf: *[256]u8, i: usize) usize {
    var wpos: usize = 0;
    const sql = "INSERT INTO fuzz_t VALUES (?1)";
    std.mem.writeInt(u16, buf[wpos..][0..2], sql.len, .big);
    wpos += 2;
    stdx.copy_disjoint(.exact, u8, buf[wpos..][0..sql.len], sql);
    wpos += sql.len;
    buf[wpos] = 1;
    wpos += 1;
    buf[wpos] = 0x01;
    wpos += 1;
    std.mem.writeInt(i64, buf[wpos..][0..8], @intCast(i), .little);
    wpos += 8;
    return wpos;
}

/// The dispatch section of one entry, and which of its dispatches name
/// a worker.
const Dispatches = struct {
    buf: [constants.dispatches_per_handle_max * dispatch_payload_max]u8 = undefined,
    len: usize = 0,
    count: u8 = 0,
    names_worker: [constants.dispatches_per_handle_max]bool = @splat(false),

    fn slice(dispatches: *const Dispatches) []const u8 {
        return dispatches.buf[0..dispatches.len];
    }
};

/// Past the id every dispatch's args begin with.
const dispatch_body_max = 32;
const dispatch_args_id_size = @import("framework/pending_dispatch.zig").dispatch_args_id_size;
const dispatch_args_max = dispatch_args_id_size + dispatch_body_max;
/// name_len, name, args_len, args.
const dispatch_payload_max = 1 + @as(usize, constants.worker_name_max) + 2 + dispatch_args_max;

fn dispatch_count_random(prng: *PRNG, room: u8) u8 {
    assert(room > 0);
    return prng.range_inclusive(u8, 1, @min(room, constants.dispatches_per_handle_max));
}

/// `count` dispatches, about one in ten naming no worker.
fn build_dispatches(prng: *PRNG, count: u8) Dispatches {
    assert(count <= constants.dispatches_per_handle_max);
    var dispatches: Dispatches = .{};
    for (0..count) |index| {
        const names_worker = !prng.chance(PRNG.ratio(1, 10));
        dispatches.len += build_dispatch_payload(
            prng,
            dispatches.buf[dispatches.len..],
            if (names_worker) @tagName(Operation.fuzz_worker) else name_no_worker,
        );
        dispatches.names_worker[index] = names_worker;
    }
    dispatches.count = count;
    return dispatches;
}

/// Build a dispatch payload: name_len + name + args_len + args_len
/// bytes of random data. Returns total bytes written.
fn build_dispatch_payload(prng: *PRNG, buf: []u8, name: []const u8) usize {
    assert(buf.len >= 1 + name.len + 2 + dispatch_args_max);
    var dpos: usize = 0;
    buf[dpos] = @intCast(name.len);
    dpos += 1;
    stdx.copy_disjoint(.exact, u8, buf[dpos..][0..name.len], name);
    dpos += name.len;
    const args_len: u16 = prng.range_inclusive(u16, dispatch_args_id_size, dispatch_args_max);
    std.mem.writeInt(u16, buf[dpos..][0..2], args_len, .big);
    dpos += 2;
    for (0..args_len) |_| {
        buf[dpos] = prng.int(u8);
        dpos += 1;
    }
    return dpos;
}

/// Phase 2: replay the WAL against a fresh in-memory SQLite. Returns
/// the file size (used by phase 4 as the truncation upper bound) and
/// the count of entries successfully replayed.
fn phase_2_replay_writes(wal_path: [:0]const u8, revokes: *const Revokes) !Phase2Result {
    var storage = try Storage.init(":memory:");
    defer storage.deinit();

    storage.script_execute("CREATE TABLE fuzz_t (val INTEGER);");

    const fd = std.posix.open(wal_path, .{ .ACCMODE = .RDONLY }, 0) catch unreachable;
    defer std.posix.close(fd);

    const file_size: u64 = @intCast((std.posix.fstat(fd) catch unreachable).size);

    var buf = std.heap.page_allocator.alignedAlloc(
        u8,
        @alignOf(wal_mod.EntryHeader),
        wal_mod.entry_max,
    ) catch unreachable;
    defer std.heap.page_allocator.free(buf);

    // Skip root entry (header only, no writes).
    var offset: u64 = blk: {
        const HdrAlign = @alignOf(wal_mod.EntryHeader);
        var hdr_buf: [@sizeOf(wal_mod.EntryHeader)]u8 align(HdrAlign) = undefined;
        const n = std.posix.pread(fd, &hdr_buf, 0) catch unreachable;
        assert(n == @sizeOf(wal_mod.EntryHeader));
        const hdr: *const wal_mod.EntryHeader = @ptrCast(@alignCast(&hdr_buf));
        break :blk hdr.entry_len;
    };
    var entries_replayed: u64 = 0;

    while (offset < file_size) {
        const HdrAlign = @alignOf(wal_mod.EntryHeader);
        var hdr_buf: [@sizeOf(wal_mod.EntryHeader)]u8 align(HdrAlign) = undefined;
        const n = std.posix.pread(fd, &hdr_buf, offset) catch break;
        if (n < @sizeOf(wal_mod.EntryHeader)) break;
        const hdr: *const wal_mod.EntryHeader = @ptrCast(@alignCast(&hdr_buf));
        if (hdr.entry_len < @sizeOf(wal_mod.EntryHeader) or
            hdr.entry_len > wal_mod.entry_max) break;
        if (offset + hdr.entry_len > file_size) break;

        if (replay.entry_replays(hdr)) {
            const full_n = std.posix.pread(fd, buf[0..hdr.entry_len], offset) catch break;
            if (full_n != hdr.entry_len) break;
            if (replay.replay_entry(&storage, buf[0..hdr.entry_len])) entries_replayed += 1;
        }
        offset += hdr.entry_len;
    }
    revokes.check(&storage);
    return .{ .file_size = file_size, .entries_replayed = entries_replayed };
}

/// Phase 3: rebuild the pending index via `Wal.init` recovery and
/// assert the count matches phase 1's manual tracking.
fn phase_3_verify_pending_index(wal_path: [:0]const u8, expected_pending_count: usize) void {
    var pending = Wal.PendingIndex{};
    var wal2 = wal_open(wal_path, &pending);
    defer wal2.deinit();

    assert(pending.pending_count() == @as(u8, @intCast(expected_pending_count)));
    pending.invariants();
}

/// Truncate the WAL at random offsets and assert recovery is
/// well-formed, semantically equivalent to the model, and
/// deterministic across cold starts.
///
/// Adopts TB's `journal_checker` pattern: maintain an independent
/// in-memory model alongside writes; after a fault, recovery state
/// must equal the model snapshot for whatever entries survived.
/// Without this, the assertions can only check structural validity
/// (TB-flagged audit finding 2026-04-29 — "doesn't crash" was the
/// previous bound, which is positive-space only).
///
/// Per truncation we run:
///
///   1. `pending.invariants()` — structural validity.
///   2. **Equivalence to model:** the largest entries_log record whose
///      `end_offset <= trunc_at` defines the expected pending set
///      (the prefix that fits before the cut). Recovery must reach
///      the same pending count and pending ops set.
///   3. **Cold-start determinism:** copy the source WAL into TWO
///      separate fresh paths, run init on each independently, assert
///      they agree. (The previous implementation re-ran init on the
///      same file — but `Wal.init` mutates the file via tail
///      truncation, so the second run was already against a recovered
///      state, not the original truncated state.)
fn crash_restart_equivalence(
    src_path: [:0]const u8,
    prng: *PRNG,
    file_size: u64,
    entries_log: []const EntryRecord,
    seed: u64,
) !void {
    var a_path_buf: [paths.path_max]u8 = undefined;
    var b_path_buf: [paths.path_max]u8 = undefined;
    const trunc_a_path = paths.temporary_seeded(&a_path_buf, "replay_fuzz", seed, ".crash_a.wal");
    const trunc_b_path = paths.temporary_seeded(&b_path_buf, "replay_fuzz", seed, ".crash_b.wal");
    wt.remove(trunc_a_path);
    wt.remove(trunc_b_path);
    defer wt.remove(trunc_a_path);
    defer wt.remove(trunc_b_path);

    const trunc_offsets = 16;
    var ok_truncations: u32 = 0;
    for (0..trunc_offsets) |_| {
        const trunc_at: u64 = if (file_size == 0) 0 else prng.range_inclusive(u64, 0, file_size);
        // Two independent copies — each gives `Wal.init` a fresh
        // truncation to recover from. Required for an honest
        // determinism comparison; sharing one file would let the
        // first init's tail truncation contaminate the second.
        copy_truncated(src_path, trunc_a_path, file_size, trunc_at);
        copy_truncated(src_path, trunc_b_path, file_size, trunc_at);

        // Independent model — derive expected pending from the largest
        // logged entry that fully fits before `trunc_at`. Entries
        // straddling the cut are dropped (recovery sees them as
        // truncated tail and stops).
        const expected = expected_pending_at(entries_log, trunc_at);

        // First recovery. `assert_pending_matches_model` is strictly
        // stronger than `pending.invariants()` (it enforces structural
        // validity transitively via the model), so no separate
        // invariants call is needed here.
        var pending_a = Wal.PendingIndex{};
        var wal_a = wal_open(trunc_a_path, &pending_a);
        assert_pending_matches_model(&pending_a, expected);
        const op_a = wal_a.op;
        wal_a.deinit();

        // Second recovery — separate fresh-trunc file. Same input,
        // same output: TB's first-class determinism principle. Both
        // recoveries reach `expected`; transitive equality on op is
        // also asserted explicitly below.
        var pending_b = Wal.PendingIndex{};
        var wal_b = wal_open(trunc_b_path, &pending_b);
        defer wal_b.deinit();

        assert_pending_matches_model(&pending_b, expected);
        assert(wal_b.op == op_a);

        ok_truncations += 1;
    }

    log.info(
        "Replay crash-restart done: truncations={d} model-equivalent + deterministic",
        .{ok_truncations},
    );
    assert(ok_truncations == trunc_offsets);
}

/// Return the model's pending state at the moment `trunc_at` would
/// land. Walks the entry log forward; the answer is the snapshot from
/// the largest entry whose `end_offset <= trunc_at`. If no entry fits
/// (e.g., `trunc_at` truncates inside the root), pending is empty.
fn expected_pending_at(entries_log: []const EntryRecord, trunc_at: u64) Model {
    var result: Model = .{};
    for (entries_log) |*rec| {
        if (rec.end_offset > trunc_at) break;
        result = rec.pending;
    }
    return result;
}

/// Compare a recovered PendingIndex to the model snapshot as sets of
/// identities (the entry and the place in it) — order may differ
/// because `recover_dispatches` adds entries in WAL order and the
/// model swap-removes in phase 1. The index holds no identity twice
/// (`pending.invariants`), so equal counts and every recovered one in
/// the model make the sets equal.
///
/// Also lightly validates each recovered entry's payload. Phase 1
/// always writes name = "fuzz_worker" and an id plus 0 to 32 bytes. Any
/// deviation in the recovered state means the binary parser corrupted
/// the payload — bug shape that identity-only set comparison misses.
/// (A stronger per-dispatch `(name, args_len)` map is a tracked
/// follow-up; see todo.md.)
fn assert_pending_matches_model(pending: *const Wal.PendingIndex, expected: Model) void {
    assert(pending.pending_count() == expected.len);
    // Quadratic membership check — n is bounded by max_in_flight (64).
    for (pending.entries[0..pending.len]) |*e| {
        assert(expected.contains(e.id));

        // Payload-shape sanity. Phase 1's generator is the only writer,
        // so any drift from these constants is parser corruption.
        assert(std.mem.eql(u8, e.name_slice(), "fuzz_worker"));
        // The operation that completes it is the worker's, whichever
        // operation's entry dispatched it.
        assert(e.operation == @intFromEnum(Operation.fuzz_worker));
        assert(e.args_len >= dispatch_args_id_size);
        assert(e.args_len <= dispatch_args_max);
    }
}

/// Copy `[0, src_size)` from `src` into a fresh `dst`, then truncate
/// `dst` to `trunc_at`. Each call produces an isolated trunc file the
/// caller can recover against independently.
fn copy_truncated(src: [:0]const u8, dst: [:0]const u8, src_size: u64, trunc_at: u64) void {
    std.fs.cwd().deleteFile(dst) catch {};
    const src_file = std.fs.cwd().openFileZ(src, .{}) catch
        @panic("replay_fuzz: failed to open src WAL for trunc copy");
    defer src_file.close();

    const dst_file = std.fs.cwd().createFileZ(dst, .{ .truncate = true }) catch
        @panic("replay_fuzz: failed to create dst WAL for trunc copy");
    defer dst_file.close();

    var copy_buf: [4096]u8 = undefined;
    var copied: u64 = 0;
    while (copied < src_size) {
        const want: usize = @intCast(@min(copy_buf.len, src_size - copied));
        const n = std.posix.pread(src_file.handle, copy_buf[0..want], copied) catch
            @panic("replay_fuzz: pread from src WAL failed");
        if (n == 0) break;
        _ = std.posix.pwrite(dst_file.handle, copy_buf[0..n], copied) catch
            @panic("replay_fuzz: pwrite to dst WAL failed");
        copied += n;
    }
    // Pair-assertion: silent short-read would leave dst smaller than src and
    // the caller's `trunc_at` would operate on the wrong baseline. Recovery
    // would still pass invariants, just against an unintended state.
    assert(copied == src_size);
    std.posix.ftruncate(dst_file.handle, trunc_at) catch
        @panic("replay_fuzz: ftruncate of dst WAL failed");
}
