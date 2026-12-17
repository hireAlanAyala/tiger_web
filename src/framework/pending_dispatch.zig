//! In-memory pending dispatch index — tracks unresolved worker dispatches.
//!
//! Rebuilt from WAL on startup. Updated on dispatch commit and on the
//! one terminal entry that resolves a dispatch (`wal.EntryFlags`: the
//! named operation committed, the failure operation committed, the run
//! named none, or neither operation committed). Bounded by
//! in_flight_workers_max (comptime constant, static allocation).
//!
//! The WAL is the source of truth. This index is derived state — it can
//! always be rebuilt by replaying the WAL. The server owns the index;
//! the WAL populates it during recovery.
//!
//! A dispatch's life here (`PendingDispatch.State`): `pending` until a
//! worker process runs it, `running` while it runs, `ended` once the run
//! has come to its end (`End`), which waits here until the operation
//! submitted for it commits, or the dispatch ends without one. A
//! dispatch read from the log at start was not resolved before the
//! server stopped: it is `recovered`, and goes from `pending` straight
//! to `ended` with `no_answer` (its worker is never run again).

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const protocol = @import("protocol.zig");

/// Which dispatch: the log entry that recorded it, and its place among
/// that entry's dispatches. One handler can dispatch several workers
/// (`dispatches_per_handle_max`), and they share an entry.
pub const DispatchId = struct {
    op: u64,
    index: u8,

    pub fn eql(a: DispatchId, b: DispatchId) bool {
        return a.op == b.op and a.index == b.index;
    }

    pub fn valid(id: DispatchId) bool {
        // Op 0 is the log's root entry, which dispatches nothing.
        return id.op > 0 and id.index < constants.dispatches_per_handle_max;
    }
};

pub const PendingDispatch = struct {
    id: DispatchId,
    /// The worker's operation.
    operation: protocol.OperationValue,
    name: [constants.worker_name_max]u8, // worker name (ASCII)
    name_len: u8, // length of name
    args: [constants.worker_args_max]u8, // serialized args (opaque)
    args_len: u16, // length of args
    dispatched_at: i64, // timestamp from WAL entry
    state: State,
    /// Read from the log at start: its run, if it had one, ended with
    /// the server that started it. Never run here.
    recovered: bool = false,
    /// Valid when `state == .ended`.
    end: End = .none,
    /// A named operation's data. `end_data_len` is 0 for other ends.
    end_data: [constants.worker_result_max]u8 = undefined,
    end_data_len: u16 = 0,
    /// A pipeline slot is running the operation submitted for it.
    in_slot: bool = false,
    /// The run's reference, for the failure record of what follows it.
    reference: u128 = 0,

    pub const State = enum(u8) {
        /// Recorded; no worker process runs it yet.
        pending = 0,
        /// Its CALL is with a worker process.
        running = 1,
        /// Its run has ended (`end`); the operation submitted for it
        /// has not committed yet.
        ended = 2,
    };

    /// What a run comes to: it returned having named one operation,
    /// or none, or it failed. Exactly one per dispatch; only `named`
    /// is ever changed, to `failed(operation_failed)`, when the named
    /// operation does not commit (`end_fail_named`).
    pub const End = union(enum) {
        none,
        named: struct { operation: protocol.OperationValue, id: u128 },
        failed: protocol.WorkerEnded,
    };

    /// The entry for one dispatch read from a handler's RESULT or from
    /// the log. The only place one is made, so that a dispatch means
    /// the same before and after a restart: `operation` is the
    /// worker's own (`worker_operation`). Null when the name is not
    /// one of the project's workers.
    pub fn init(
        comptime Operation: type,
        id: DispatchId,
        parsed: ParsedDispatch,
        dispatched_at: i64,
    ) ?PendingDispatch {
        assert(id.valid());
        assert(parsed.name.len > 0);
        assert(parsed.name.len <= constants.worker_name_max);
        assert(parsed.args.len <= constants.worker_args_max);
        assert(parsed.args.len >= dispatch_args_id_size);
        const operation = worker_operation(Operation, parsed.name) orelse return null;
        var dispatch = PendingDispatch{
            .id = id,
            .operation = @intFromEnum(operation),
            .name = undefined,
            .name_len = @intCast(parsed.name.len),
            .args = undefined,
            .args_len = @intCast(parsed.args.len),
            .dispatched_at = dispatched_at,
            .state = .pending,
        };
        stdx.copy_disjoint(.exact, u8, dispatch.name[0..parsed.name.len], parsed.name);
        stdx.copy_disjoint(.exact, u8, dispatch.args[0..parsed.args.len], parsed.args);
        return dispatch;
    }

    /// The run has come to its end: a RESULT, its deadline, its
    /// process's close; or, for a dispatch read from the log at start,
    /// the server that ran it stopping (`no_answer`). `data` is a
    /// named operation's, and empty for any other end. Set once (I3):
    /// only `end_fail_named` changes it afterwards.
    pub fn end_set(self: *PendingDispatch, end: End, data: []const u8) void {
        assert(!self.in_slot);
        assert(self.end_data_len == 0);
        if (self.recovered) {
            assert(self.state == .pending);
            assert(end == .failed);
            assert(end.failed == .no_answer);
        } else {
            assert(self.state == .running);
        }
        assert(data.len <= constants.worker_result_max);
        switch (end) {
            .named => |named| {
                assert(named.operation != 0);
                assert(data.len > 0);
            },
            .none => assert(data.len == 0),
            .failed => |ended| {
                assert(data.len == 0);
                // Only a named operation that did not commit is
                // `operation_failed` (`end_fail_named`): a run never
                // ends so.
                assert(ended != .operation_failed);
            },
        }
        self.state = .ended;
        self.end = end;
        stdx.copy_disjoint(.exact, u8, self.end_data[0..data.len], data);
        self.end_data_len = @intCast(data.len);
    }

    /// The named operation was submitted and did not commit: the
    /// dispatch is to be submitted again, once, as its worker's failure
    /// operation, which is given the dispatched data and not the
    /// worker's (rule 4).
    pub fn end_fail_named(self: *PendingDispatch) void {
        assert(self.state == .ended);
        assert(self.end == .named);
        assert(!self.in_slot);
        assert(!self.recovered);
        self.end = .{ .failed = .operation_failed };
        self.end_data_len = 0;
    }

    pub fn end_data_slice(self: *const PendingDispatch) []const u8 {
        assert(self.state == .ended);
        assert(self.end_data_len <= constants.worker_result_max);
        if (self.end != .named) assert(self.end_data_len == 0);
        return self.end_data[0..self.end_data_len];
    }

    pub fn name_slice(self: *const PendingDispatch) []const u8 {
        assert(self.name_len > 0);
        assert(self.name_len <= constants.worker_name_max);
        return self.name[0..self.name_len];
    }

    pub fn args_slice(self: *const PendingDispatch) []const u8 {
        assert(self.args_len <= constants.worker_args_max);
        return self.args[0..self.args_len];
    }

    /// The dispatched data: the args after the id.
    pub fn body_slice(self: *const PendingDispatch) []const u8 {
        assert(self.args_len >= dispatch_args_id_size);
        return self.args_slice()[dispatch_args_id_size..];
    }

    /// The id the handler dispatched: the failure operation's `ctx.id`.
    pub fn entity_id(self: *const PendingDispatch) u128 {
        return args_entity_id(self.args_slice());
    }

    /// What holds of one entry whatever its state: the pair
    /// assertions of `end_set`, `end_fail_named` and the server's
    /// submission (`in_slot`).
    pub fn invariants(self: *const PendingDispatch) void {
        assert(self.id.valid());
        assert(self.name_len > 0);
        assert(self.name_len <= constants.worker_name_max);
        assert(self.args_len <= constants.worker_args_max);
        assert(self.end_data_len <= constants.worker_result_max);
        if (self.in_slot) assert(self.state == .ended);
        if (self.recovered) assert(self.state != .running);
        if (self.state != .ended) {
            assert(self.end_data_len == 0);
            assert(!self.in_slot);
        }
        if (self.state == .ended and self.end != .named) assert(self.end_data_len == 0);
        if (self.state == .ended and self.end == .named) assert(self.end_data_len > 0);
        if (self.recovered and self.state == .ended) {
            assert(self.end == .failed);
            assert(self.end.failed == .no_answer);
        }
    }
};

/// {"worker":"<name>","ended":"<tag>","data":<body>} into `buf`: the
/// body of a worker's failure operation. `body` is the dispatched
/// JSON, copied as it is: the server never parses it. Were it not JSON
/// the failure operation's sidecar would fail to parse its body, and
/// the dispatch would end by entry 2: contained, and recorded. `name`
/// is an operation's name (`worker_operation`), so it needs no
/// escaping.
pub fn failure_body_build(
    buf: []u8,
    name: []const u8,
    ended: protocol.WorkerEnded,
    body: []const u8,
) usize {
    assert(buf.len >= protocol.worker_failure_body_max);
    assert(name.len > 0);
    assert(name.len <= constants.worker_name_max);
    assert(body.len <= constants.worker_args_max - dispatch_args_id_size);
    if (constants.verify) {
        for (name) |byte| assert(byte != '"' and byte != '\\');
    }
    const tag = @tagName(ended);
    const parts = [_][]const u8{
        "{\"worker\":\"", name, "\",\"ended\":\"", tag, "\",\"data\":", body, "}",
    };
    var pos: usize = 0;
    for (parts) |part| {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..part.len], part);
        pos += part.len;
    }
    assert(pos <= protocol.worker_failure_body_max);
    assert(pos == name.len + tag.len + body.len + failure_body_envelope_size);
    return pos;
}

/// The bytes `failure_body_build` adds to a name, a tag and a body.
const failure_body_envelope_size = "{\"worker\":\"\",\"ended\":\"\",\"data\":}".len;

comptime {
    var longest: usize = 0;
    for (std.enums.values(protocol.WorkerEnded)) |ended| {
        longest = @max(longest, @tagName(ended).len);
    }
    assert(failure_body_envelope_size + longest <= protocol.worker_failure_envelope_max);
}

pub fn PendingIndexType(comptime max_in_flight: u8) type {
    return struct {
        const PendingIndex = @This();

        entries: [max_in_flight]PendingDispatch = undefined,
        len: u8 = 0,

        /// Add a new dispatch to the index. Returns false if full or duplicate
        /// (recovery tolerance — corrupt WAL may produce duplicates).
        pub fn add(self: *PendingIndex, dispatch: PendingDispatch) bool {
            assert(dispatch.id.valid());
            assert(dispatch.state == .pending);
            assert(dispatch.name_len > 0); // A dispatch without a name is invalid.
            if (self.len >= max_in_flight) return false;

            // Reject a duplicate (corrupt WAL recovery or server bug).
            for (self.entries[0..self.len]) |*e| {
                if (e.id.eql(dispatch.id)) return false;
            }

            self.entries[self.len] = dispatch;
            self.len += 1;
            return true;
        }

        /// Resolve a dispatch: its terminal entry was written (or, with
        /// the log off, would have been). Removes the entry by swapping
        /// with the last. Outside recovery the dispatch is here, and has
        /// ended (I1): a dispatch is resolved once, after its run.
        pub fn resolve(self: *PendingIndex, id: DispatchId) void {
            assert(id.valid());
            assert(self.len > 0);
            const index = self.index_of(id).?;
            assert(self.entries[index].state == .ended);
            self.remove_at(index);
        }

        /// Resolve a dispatch as recovery reads its terminal entry back.
        /// Read from disk, so tolerant: false when no unresolved
        /// dispatch has the id (resolved by an earlier entry, or one
        /// recovery skipped: not a worker of this project, or no room),
        /// which the log's recovery counts (`Recovery.resolves_unmatched`,
        /// I1).
        pub fn resolve_recovered(self: *PendingIndex, id: DispatchId) bool {
            assert(id.valid());
            // Note: self.len may be 0 during WAL recovery.
            const index = self.index_of(id) orelse return false;
            // Recovery adds dispatches as they were recorded, and runs
            // none of them.
            assert(self.entries[index].state == .pending);
            assert(!self.entries[index].recovered);
            self.remove_at(index);
            return true;
        }

        fn index_of(self: *const PendingIndex, id: DispatchId) ?u8 {
            assert(self.len <= max_in_flight);
            for (self.entries[0..self.len], 0..) |*e, i| {
                if (e.id.eql(id)) return @intCast(i);
            }
            return null;
        }

        fn remove_at(self: *PendingIndex, index: u8) void {
            assert(index < self.len);
            self.len -= 1;
            if (index < self.len) self.entries[index] = self.entries[self.len];
        }

        /// Find a dispatch. Returns null if not found.
        pub fn find(self: *const PendingIndex, id: DispatchId) ?*const PendingDispatch {
            assert(id.valid());
            assert(self.len <= max_in_flight);
            for (self.entries[0..self.len]) |*e| {
                if (e.id.eql(id)) return e;
            }
            return null;
        }

        /// Find a mutable dispatch.
        pub fn find_mut(self: *PendingIndex, id: DispatchId) ?*PendingDispatch {
            assert(id.valid());
            assert(self.len <= max_in_flight);
            for (self.entries[0..self.len]) |*e| {
                if (e.id.eql(id)) return e;
            }
            return null;
        }

        /// Number of dispatches in the given state.
        pub fn count_by_state(self: *const PendingIndex, state: PendingDispatch.State) u8 {
            assert(self.len <= max_in_flight);
            var n: u8 = 0;
            for (self.entries[0..self.len]) |*e| {
                if (e.state == state) n += 1;
            }
            return n;
        }

        /// Number of active (unresolved) dispatches.
        pub fn pending_count(self: *const PendingIndex) u8 {
            assert(self.len <= max_in_flight);
            return self.len;
        }

        /// Whether the index is at capacity.
        pub fn is_full(self: *const PendingIndex) bool {
            assert(self.len <= max_in_flight);
            return self.len >= max_in_flight;
        }

        pub fn invariants(self: *const PendingIndex) void {
            assert(self.len <= max_in_flight);

            for (self.entries[0..self.len]) |*e| e.invariants();

            // No duplicates.
            for (self.entries[0..self.len], 0..) |*a, i| {
                for (self.entries[i + 1 .. self.len]) |*b| {
                    assert(!a.id.eql(b.id));
                }
            }
        }
    };
}

// =========================================================================
// Dispatch section parser — shared by WAL recovery and replay tool.
// =========================================================================

/// The worker a dispatch names, as an operation. A worker is an
/// operation of the project whose one phase, `[worker]`, runs in a
/// worker process; what its run names (or its failure operation) is
/// what runs in the server afterwards. Null when the name is no
/// operation, or an operation that is not a worker.
pub fn worker_operation(comptime Operation: type, name: []const u8) ?Operation {
    assert(name.len > 0);
    const operation = Operation.from_string(name) orelse return null;
    if (!operation.is_worker()) return null;
    return operation;
}

/// A dispatch's arguments are `(id, body)`:
///
///   args := [id: 16 bytes LE][body: JSON, the remaining bytes]
///
/// the id in the encoding of a handle_render CALL's. Known at design
/// time, so it is a layout and not a list of tagged values: the server
/// reads the id to give the failure operation, and never the body.
pub const dispatch_args_id_size = @sizeOf(u128);

pub const ParsedDispatch = struct {
    name: []const u8,
    args: []const u8,

    /// The id the handler dispatched: the worker's `ctx.id`.
    pub fn entity_id(dispatch: ParsedDispatch) u128 {
        return args_entity_id(dispatch.args);
    }
};

pub fn args_entity_id(args: []const u8) u128 {
    assert(args.len >= dispatch_args_id_size);
    assert(args.len <= constants.worker_args_max);
    return std.mem.readInt(u128, args[0..dispatch_args_id_size], .little);
}

/// Parse a single dispatch entry from the binary dispatch section.
/// Returns the dispatch data and advances `pos` past it.
/// Format: [u8 name_len][name][u16 BE args_len][args]
/// Null when it is cut short, over a size limit, or its args do not
/// begin with an id.
pub fn parse_one_dispatch(data: []const u8, pos: *usize) ?ParsedDispatch {
    if (pos.* >= data.len) return null;

    // name_len
    const name_len = data[pos.*];
    pos.* += 1;
    if (name_len == 0 or name_len > constants.worker_name_max) return null;
    if (pos.* + name_len > data.len) return null;
    const name = data[pos.*..][0..name_len];
    pos.* += name_len;

    // args_len
    if (pos.* + 2 > data.len) return null;
    const args_len = std.mem.readInt(u16, data[pos.*..][0..2], .big);
    pos.* += 2;
    if (args_len > constants.worker_args_max) return null;
    if (args_len < dispatch_args_id_size) return null;
    if (pos.* + args_len > data.len) return null;
    const args = data[pos.*..][0..args_len];
    pos.* += args_len;

    return .{ .name = name, .args = args };
}

// =========================================================================
// Tests
// =========================================================================

test "PendingIndex: add and find" {
    const PendingIndex = PendingIndexType(4);
    var index = PendingIndex{};

    const d1 = make_test_dispatch(10, "charge_payment");
    assert(index.add(d1));
    try std.testing.expectEqual(@as(u8, 1), index.len);

    const found = index.find(.{ .op = 10, .index = 0 });
    try std.testing.expect(found != null);
    try std.testing.expectEqualSlices(u8, "charge_payment", found.?.name_slice());

    try std.testing.expect(index.find(.{ .op = 99, .index = 0 }) == null);
}

test "PendingIndex: resolve removes entry" {
    const PendingIndex = PendingIndexType(4);
    var index = PendingIndex{};

    assert(index.add(make_test_dispatch(10, "a")));
    assert(index.add(make_test_dispatch(20, "b")));
    assert(index.add(make_test_dispatch(30, "c")));
    try std.testing.expectEqual(@as(u8, 3), index.len);

    // Resolve the middle entry, once its run has ended.
    const middle = index.find_mut(.{ .op = 20, .index = 0 }).?;
    middle.state = .running;
    middle.end_set(.none, "");
    index.resolve(.{ .op = 20, .index = 0 });
    try std.testing.expectEqual(@as(u8, 2), index.len);
    try std.testing.expect(index.find(.{ .op = 20, .index = 0 }) == null);
    try std.testing.expect(index.find(.{ .op = 10, .index = 0 }) != null);
    try std.testing.expect(index.find(.{ .op = 30, .index = 0 }) != null);

    index.invariants();
}

test "PendingIndex: resolve_recovered of an unknown dispatch is counted, not fatal" {
    const PendingIndex = PendingIndexType(4);
    var index = PendingIndex{};
    assert(index.add(make_test_dispatch(10, "a")));

    // A terminal entry read back for a dispatch that is not here.
    try std.testing.expect(!index.resolve_recovered(.{ .op = 999, .index = 0 }));
    try std.testing.expectEqual(@as(u8, 1), index.len);

    // Its own terminal entry resolves it; a second one is unmatched (I1).
    try std.testing.expect(index.resolve_recovered(.{ .op = 10, .index = 0 }));
    try std.testing.expectEqual(@as(u8, 0), index.len);
    try std.testing.expect(!index.resolve_recovered(.{ .op = 10, .index = 0 }));
    index.invariants();
}

test "PendingDispatch: a run's end, and a named operation that did not commit" {
    var dispatch = make_test_dispatch(10, "charge_payment");
    dispatch.invariants();
    try std.testing.expectEqual(PendingDispatch.State.pending, dispatch.state);

    dispatch.state = .running;
    dispatch.invariants();
    dispatch.end_set(.{ .named = .{ .operation = 7, .id = 42 } }, "{\"ok\":true}");
    dispatch.invariants();
    try std.testing.expectEqual(PendingDispatch.State.ended, dispatch.state);
    try std.testing.expectEqualSlices(u8, "{\"ok\":true}", dispatch.end_data_slice());

    // Submitted and not committed: its failure operation is next, with
    // the dispatched data and not the worker's.
    dispatch.in_slot = true;
    dispatch.invariants();
    dispatch.in_slot = false;
    dispatch.end_fail_named();
    dispatch.invariants();
    try std.testing.expectEqual(
        PendingDispatch.End{ .failed = .operation_failed },
        dispatch.end,
    );
    try std.testing.expectEqual(@as(usize, 0), dispatch.end_data_slice().len);

    // A run that threw, or never answered, carries no data.
    for ([_]protocol.WorkerEnded{ .threw, .no_answer }) |ended| {
        var failed = make_test_dispatch(11, "charge_payment");
        failed.state = .running;
        failed.end_set(.{ .failed = ended }, "");
        failed.invariants();
        try std.testing.expectEqual(PendingDispatch.End{ .failed = ended }, failed.end);
    }
}

test "PendingDispatch: a recovered dispatch ends with no answer, from pending" {
    var dispatch = make_test_dispatch(10, "charge_payment");
    dispatch.recovered = true;
    dispatch.invariants();
    dispatch.end_set(.{ .failed = .no_answer }, "");
    dispatch.invariants();
    try std.testing.expectEqual(PendingDispatch.State.ended, dispatch.state);

    const PendingIndex = PendingIndexType(2);
    var index = PendingIndex{};
    assert(index.add(make_test_dispatch(10, "charge_payment")));
    const entry = index.find_mut(.{ .op = 10, .index = 0 }).?;
    entry.recovered = true;
    entry.end_set(.{ .failed = .no_answer }, "");
    index.invariants();
    index.resolve(.{ .op = 10, .index = 0 });
    try std.testing.expectEqual(@as(u8, 0), index.len);
}

test "failure_body_build: the body at its largest fits" {
    var buf: [protocol.worker_failure_body_max]u8 = undefined;
    const name = [_]u8{'w'} ** constants.worker_name_max;
    const body_max = constants.worker_args_max - dispatch_args_id_size;
    const body = [_]u8{'1'} ** body_max;

    // Every tag at the largest name and body.
    for (std.enums.values(protocol.WorkerEnded)) |ended| {
        const len = failure_body_build(&buf, &name, ended, &body);
        try std.testing.expect(len <= protocol.worker_failure_body_max);
        try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "{\"worker\":\"www"));
        try std.testing.expect(std.mem.endsWith(u8, buf[0..len], "111}"));
    }

    // The layout, at its smallest.
    const small = failure_body_build(&buf, "charge_payment", .threw, "{}");
    try std.testing.expectEqualSlices(
        u8,
        "{\"worker\":\"charge_payment\",\"ended\":\"threw\",\"data\":{}}",
        buf[0..small],
    );
    const failed = failure_body_build(&buf, "a", .operation_failed, "[1]");
    try std.testing.expectEqualSlices(
        u8,
        "{\"worker\":\"a\",\"ended\":\"operation_failed\",\"data\":[1]}",
        buf[0..failed],
    );
}

test "PendingIndex: the dispatches of one entry are separate" {
    const PendingIndex = PendingIndexType(4);
    var index = PendingIndex{};

    var first = make_test_dispatch(10, "charge_payment");
    var second = make_test_dispatch(10, "send_order_email");
    second.id.index = 1;
    assert(index.add(first));
    assert(index.add(second));
    // The same dispatch twice is still refused.
    assert(!index.add(second));
    first.id.index = 1;
    assert(!index.add(first));
    try std.testing.expectEqual(@as(u8, 2), index.len);

    const resolved = index.find_mut(.{ .op = 10, .index = 0 }).?;
    resolved.state = .running;
    resolved.end_set(.{ .failed = .threw }, "");
    index.resolve(.{ .op = 10, .index = 0 });
    try std.testing.expectEqual(@as(u8, 1), index.len);
    try std.testing.expect(index.find(.{ .op = 10, .index = 0 }) == null);
    try std.testing.expectEqualSlices(
        u8,
        "send_order_email",
        index.find(.{ .op = 10, .index = 1 }).?.name_slice(),
    );
    index.invariants();
}

test "PendingIndex: is_full" {
    const PendingIndex = PendingIndexType(2);
    var index = PendingIndex{};

    try std.testing.expect(!index.is_full());
    assert(index.add(make_test_dispatch(1, "a")));
    try std.testing.expect(!index.is_full());
    assert(index.add(make_test_dispatch(2, "b")));
    try std.testing.expect(index.is_full());
}

test "parse_one_dispatch: round trip" {
    // Build a dispatch entry: [name_len:1][name][args_len:2 BE][args]
    var buf: [256]u8 = undefined;
    var pos: usize = 0;
    const name = "process_image";
    const args = "0123456789abcdef" ++ "{\"n\":1}";

    buf[pos] = @intCast(name.len);
    pos += 1;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..name.len], name);
    pos += name.len;
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(args.len), .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..args.len], args);
    pos += args.len;

    // Parse it back.
    var read_pos: usize = 0;
    const result = parse_one_dispatch(buf[0..pos], &read_pos);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, name, result.?.name);
    try std.testing.expectEqualSlices(u8, args, result.?.args);
    try std.testing.expectEqual(pos, read_pos);
    try std.testing.expectEqual(
        std.mem.readInt(u128, "0123456789abcdef", .little),
        result.?.entity_id(),
    );

    // Args that do not hold an id are not a dispatch: one byte short
    // of one, and none at all.
    for ([_]u16{ dispatch_args_id_size - 1, 0 }) |args_len| {
        std.mem.writeInt(u16, buf[1 + name.len ..][0..2], args_len, .big);
        read_pos = 0;
        const short = buf[0 .. 1 + name.len + 2 + args_len];
        try std.testing.expect(parse_one_dispatch(short, &read_pos) == null);
    }
}

fn make_test_dispatch(op: u64, name: []const u8) PendingDispatch {
    var d = PendingDispatch{
        .id = .{ .op = op, .index = 0 },
        .operation = 1, // test value
        .name = undefined,
        .name_len = @intCast(name.len),
        .args = undefined,
        .args_len = 0,
        .dispatched_at = 0,
        .state = .pending,
    };
    stdx.copy_disjoint(.exact, u8, d.name[0..name.len], name);
    return d;
}
