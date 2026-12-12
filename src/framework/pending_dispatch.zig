//! In-memory pending dispatch index — tracks unresolved worker dispatches.
//!
//! Rebuilt from WAL on startup. Updated on dispatch commit, completion
//! commit, and dead-dispatch resolution. Bounded by in_flight_workers_max
//! (comptime constant, static allocation).
//!
//! The WAL is the source of truth. This index is derived state — it can
//! always be rebuilt by replaying the WAL. The server owns the index;
//! the WAL populates it during recovery.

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
    /// The operation that completes it: the worker's.
    operation: protocol.OperationValue,
    name: [constants.worker_name_max]u8, // worker name (ASCII)
    name_len: u8, // length of name
    args: [constants.worker_args_max]u8, // serialized args (opaque)
    args_len: u16, // length of args
    dispatched_at: i64, // timestamp from WAL entry
    state: State,
    /// How many times its worker has been started by this server
    /// process (`constants.worker_runs_max`). Not in the log: a server
    /// that restarts counts again.
    runs: u8 = 0,

    pub const State = enum(u8) {
        pending = 0, // dispatch recorded, no completion
        in_flight = 1, // CALL sent to sidecar, awaiting RESULT
        completed = 2, // completion entry committed
        failed = 3, // completion entry committed (a worker that did not return)
        dead = 4, // dead-dispatch entry committed
    };

    /// The entry for one dispatch read from a handler's RESULT or from
    /// the log. The only place one is made, so that a dispatch means
    /// the same before and after a restart: `operation` is the one
    /// that completes it (`completion_operation`). Null when the name
    /// is not one of the project's workers.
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
        const operation = completion_operation(Operation, parsed.name) orelse return null;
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

    pub fn name_slice(self: *const PendingDispatch) []const u8 {
        assert(self.name_len > 0);
        assert(self.name_len <= constants.worker_name_max);
        return self.name[0..self.name_len];
    }

    pub fn args_slice(self: *const PendingDispatch) []const u8 {
        assert(self.args_len <= constants.worker_args_max);
        return self.args[0..self.args_len];
    }

    /// The id the handler dispatched: the completion handler's `ctx.id`.
    pub fn entity_id(self: *const PendingDispatch) u128 {
        return args_entity_id(self.args_slice());
    }
};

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

        /// Resolve a dispatch — transition to completed, failed, or dead.
        /// Removes the entry from the active set by swapping with the last.
        pub fn resolve(self: *PendingIndex, id: DispatchId, state: PendingDispatch.State) void {
            assert(id.valid());
            assert(state == .completed or state == .failed or state == .dead);
            // Note: self.len may be 0 during WAL recovery (resolve for
            // a dispatch that was already resolved in a prior entry).

            for (self.entries[0..self.len], 0..) |*e, i| {
                if (e.id.eql(id)) {
                    // Swap-remove: replace with last entry.
                    self.len -= 1;
                    if (i < self.len) {
                        self.entries[i] = self.entries[self.len];
                    }
                    return;
                }
            }
            // Dispatch not found — WAL has a completion for an already-resolved
            // or unknown dispatch. This can happen during recovery if the WAL
            // contains entries from before a crash that already resolved.
            // Not an error — skip silently.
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

            // All active entries have valid ids.
            for (self.entries[0..self.len]) |*e| {
                assert(e.id.valid());
                assert(e.name_len > 0);
                assert(e.name_len <= constants.worker_name_max);
                assert(e.args_len <= constants.worker_args_max);
            }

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

/// Which operation completes a dispatch: the worker's own. A worker is
/// an operation of the project (its `[worker]` phase runs outside the
/// server, its `[handle]` and `[render]` run when it has answered), and
/// a dispatch names it. Null when the name is no operation, or an
/// operation that is not a worker.
pub fn completion_operation(comptime Operation: type, name: []const u8) ?Operation {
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
/// reads the id to give the completion handler, and never the body.
pub const dispatch_args_id_size = @sizeOf(u128);

pub const ParsedDispatch = struct {
    name: []const u8,
    args: []const u8,

    /// The id the handler dispatched: the completion handler's `ctx.id`.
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

    // Resolve middle entry.
    index.resolve(.{ .op = 20, .index = 0 }, .completed);
    try std.testing.expectEqual(@as(u8, 2), index.len);
    try std.testing.expect(index.find(.{ .op = 20, .index = 0 }) == null);
    try std.testing.expect(index.find(.{ .op = 10, .index = 0 }) != null);
    try std.testing.expect(index.find(.{ .op = 30, .index = 0 }) != null);

    index.invariants();
}

test "PendingIndex: resolve unknown op is silent" {
    const PendingIndex = PendingIndexType(4);
    var index = PendingIndex{};
    assert(index.add(make_test_dispatch(10, "a")));

    // Resolving an unknown op should not crash.
    index.resolve(.{ .op = 999, .index = 0 }, .dead);
    try std.testing.expectEqual(@as(u8, 1), index.len);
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

    index.resolve(.{ .op = 10, .index = 0 }, .completed);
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
