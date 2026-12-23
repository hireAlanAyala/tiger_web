//! What a start does with a log and the database's word about it:
//! the lineage, the marker, entries that did not commit, and the file
//! they are set aside to. Each case here is one the model named
//! (`docs/internal/selective-marker-model.py`), run on the real file.
//!
//! The first half stands a `wal_testing.Marker` where the database
//! stands. The second half uses SQLite.

const std = @import("std");
const builtin = @import("builtin");
const stdx = @import("stdx");
const testing = std.testing;
const assert = std.debug.assert;
const wal_mod = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const wt = @import("wal_testing.zig");
const marks = @import("framework/marks.zig");
const storage_mod = @import("framework/storage.zig");
const Storage = storage_mod.SqliteStorageType(null);

const Operation = enum(u16) {
    root = 0,
    create_order = 1,
    charge_payment = 2,

    pub fn from_string(name: []const u8) ?Operation {
        return std.meta.stringToEnum(Operation, name);
    }

    pub fn is_mutation(operation: Operation) bool {
        return operation != .root;
    }

    pub fn is_worker(operation: Operation) bool {
        return operation == .charge_payment;
    }
};

const Wal = wal_mod.WalType(Operation);

/// A log in a directory of its own, and the marker its database would
/// hold.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path: [:0]const u8 = undefined,
    db_buf: [std.fs.max_path_bytes]u8 = undefined,
    db: [:0]const u8 = undefined,
    marker: wt.Marker = .{},
    pending: Wal.PendingIndex = .{},
    scratch: [@sizeOf(wal_mod.EntryHeader) + wal_mod.RunEnded.size_max]u8 = undefined,

    fn init(f: *Fixture) !void {
        f.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }) };
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try f.tmp.dir.realpath(".", &dir_buf);
        f.path = try std.fmt.bufPrintZ(&f.path_buf, "{s}/app.db.wal", .{dir});
        f.db = try std.fmt.bufPrintZ(&f.db_buf, "{s}/app.db", .{dir});
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }

    /// A start: recovery against the marker as it stands.
    fn start(f: *Fixture) Wal.InitError!Wal {
        f.pending = .{};
        return Wal.init(f.path, &f.pending, f.marker.identity());
    }

    fn size(f: *Fixture) !u64 {
        return (try std.fs.cwd().statFile(f.path)).size;
    }

    /// A mutation that touches no worker, committed.
    fn plain(f: *Fixture, wal: *Wal) void {
        wt.append_writes(wal, &f.marker, .create_order, 1, "", 0, "", 0, &f.scratch);
    }

    /// A mutation that dispatches one worker, committed. Its op.
    fn dispatch(f: *Fixture, wal: *Wal) u64 {
        const d = sample_dispatch();
        wt.append_writes(wal, &f.marker, .create_order, 1, "", 0, d.data[0..d.len], 1, &f.scratch);
        return wal.op - 1;
    }

    /// The completion of the dispatch at `op`, committed.
    fn complete(f: *Fixture, wal: *Wal, op: u64) void {
        wt.append_completion(
            wal,
            &f.marker,
            .charge_payment,
            1,
            "",
            0,
            "",
            0,
            .{ .op = op, .index = 0 },
            .completion,
            &f.scratch,
        );
    }

    /// A dispatching mutation whose entry reached the log and whose
    /// COMMIT did not happen: the process died between the two. The
    /// log is closed, as the process's death closes it.
    fn dispatch_uncommitted(f: *Fixture, wal: *Wal) void {
        const d = sample_dispatch();
        wal.prepare_writes(.create_order, 1, "", 0, d.data[0..d.len], 1, null, &f.scratch);
        var lost = f.marker;
        assert(wal.commit_prepared(&lost, &f.scratch) == .written);
        wal.deinit();
    }

    /// The same for a completion.
    fn complete_uncommitted(f: *Fixture, wal: *Wal, op: u64) void {
        wal.prepare_completion(
            .charge_payment,
            1,
            "",
            0,
            "",
            0,
            .{ .op = op, .index = 0 },
            .completion,
            null,
            &f.scratch,
        );
        var lost = f.marker;
        assert(wal.commit_prepared(&lost, &f.scratch) == .written);
        wal.deinit();
    }

    /// The entry of kind `flags` that resolves the dispatch at `op`:
    /// in the transaction of an operation's writes (1, 4), committed,
    /// or on its own (2, 3).
    fn resolve(f: *Fixture, wal: *Wal, op: u64, flags: wal_mod.EntryFlags) void {
        assert(flags != .normal);
        const completes: pd.DispatchId = .{ .op = op, .index = 0 };
        if (flags.in_transaction()) {
            wal.prepare_completion(
                .create_order,
                1,
                "",
                0,
                "",
                0,
                completes,
                flags,
                null,
                &f.scratch,
            );
            assert(wal.commit_prepared(&f.marker, &f.scratch) == .written);
            wal.transaction_committed();
        } else if (flags == .dead_dispatch) {
            // No longer written: as a server of version 4 left it.
            wt.append_dead_dispatch(wal, .charge_payment, 1, completes);
        } else {
            const end: wal_mod.DispatchEnd = switch (flags) {
                .run_named_none => .run_named_none,
                else => unreachable,
            };
            wal.append_dispatch_end(.charge_payment, 1, completes, end, &f.scratch);
        }
    }

    /// The files set aside from the log: how many, and the bytes of
    /// the last one found.
    fn aside(f: *Fixture, bytes: []u8) !struct { count: u32, len: usize } {
        var count: u32 = 0;
        var len: usize = 0;
        var entries = f.tmp.dir.iterate();
        while (try entries.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "app.db.wal" ++ wal_mod.aside_suffix)) continue;
            if (std.mem.endsWith(u8, entry.name, "tmp")) continue;
            count += 1;
            len = (try f.tmp.dir.readFile(entry.name, bytes)).len;
        }
        return .{ .count = count, .len = len };
    }
};

fn sample_dispatch() struct { data: [64]u8, len: usize } {
    var buf: [64]u8 = undefined;
    const name = "charge_payment";
    var pos: usize = 0;
    buf[pos] = name.len;
    pos += 1;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..name.len], name);
    pos += name.len;
    std.mem.writeInt(u16, buf[pos..][0..2], pd.dispatch_args_id_size, .big);
    pos += 2;
    std.mem.writeInt(u128, buf[pos..][0..pd.dispatch_args_id_size], 7, .little);
    pos += pd.dispatch_args_id_size;
    return .{ .data = buf, .len = pos };
}

fn pending_has(pending: *const Wal.PendingIndex, op: u64) bool {
    for (pending.entries[0..pending.len]) |*entry| {
        if (entry.id.op == op) return true;
    }
    return false;
}

test "fs_sync: a file that takes no sync is an error, not a crash" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // /dev/full answers EINVAL to fsync, as a FUSE file system that
    // takes none may: the log is then off (`Wal.sync`).
    const fd = try std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0);
    defer std.posix.close(fd);

    try testing.expectError(error.SyncUnsupported, wal_mod.fs_sync(fd));
}

test "lineage: the log of another database is refused and left as it is" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        _ = f.dispatch(&wal);
    }
    const size_before = try f.size();

    var other = f.marker.identity();
    other.lineage += 1;
    const mark = marks.check("is the log of another database");
    try testing.expectError(error.LineageMismatch, Wal.init(f.path, null, other));
    try mark.expect_hit();
    try testing.expectEqual(size_before, try f.size());

    // Its own database still starts on it.
    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 1), f.pending.len);
}

test "marker: a dispatch whose transaction did not commit is set aside and never runs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var committed: u64 = 0;
    var size_committed: u64 = 0;
    {
        var wal = try f.start();
        f.plain(&wal);
        committed = f.dispatch(&wal);
        f.plain(&wal);
        size_committed = try f.size();
        f.dispatch_uncommitted(&wal);
    }
    const size_crashed = try f.size();
    try testing.expect(size_crashed > size_committed);

    var tail: [4096]u8 = undefined;
    const tail_len = try std.posix.pread(
        (try std.fs.cwd().openFile(f.path, .{})).handle,
        &tail,
        size_committed,
    );
    try testing.expectEqual(size_crashed - size_committed, tail_len);

    const mark = marks.check("set aside");
    var wal = try f.start();
    try mark.expect_hit();

    // The committed dispatch is pending; the other is not, and its
    // place is free again.
    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expect(pending_has(&f.pending, committed));
    try testing.expectEqual(@as(u64, 4), wal.op);
    try testing.expectEqual(@as(u64, 4), wal.recovery.aside_op);
    try testing.expectEqual(size_crashed - size_committed, wal.recovery.aside_bytes);
    try testing.expect(!wal.recovery.marker_missing);

    // The log ends where the committed entries end, and the entry is
    // kept, byte for byte, in a file of its own.
    try testing.expectEqual(size_committed, try f.size());
    var kept: [4096]u8 = undefined;
    const found = try f.aside(&kept);
    try testing.expectEqual(@as(u32, 1), found.count);
    try testing.expectEqualSlices(u8, tail[0..tail_len], kept[0..found.len]);

    // The decision is permanent. Worker transactions commit and move
    // the marker past the number the entry had: no later start takes
    // it for committed, because it is no longer in the log.
    const second = f.dispatch(&wal);
    const third = f.dispatch(&wal);
    try testing.expectEqual(@as(u64, 4), second);
    wal.deinit();

    var again = try f.start();
    defer again.deinit();

    try testing.expectEqual(@as(u8, 3), f.pending.len);
    try testing.expect(pending_has(&f.pending, committed));
    try testing.expect(pending_has(&f.pending, second));
    try testing.expect(pending_has(&f.pending, third));
    try testing.expectEqual(@as(u64, 0), again.recovery.aside_bytes);
    try testing.expectEqual(@as(u32, 1), (try f.aside(&kept)).count);
}

test "marker: a completion whose transaction did not commit leaves its worker pending" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var first: u64 = 0;
    var second: u64 = 0;
    {
        var wal = try f.start();
        first = f.dispatch(&wal);
        second = f.dispatch(&wal);
        f.complete(&wal, first);
        f.complete_uncommitted(&wal, second);
    }

    var wal = try f.start();
    defer wal.deinit();

    // The first is done. The second's completion is not in the
    // database, so the second is not resolved: the server that starts
    // ends it (`Workers.recovered_end`), never running its worker.
    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expect(pending_has(&f.pending, second));
    try testing.expectEqual(@as(u64, 4), wal.recovery.aside_op);
}

test "marker: a plain mutation's entry past the marker is kept" {
    // Only an entry that dispatches or completes a worker is held to
    // the marker. A plain entry at the end may or may not have
    // committed; the log does not say, and no worker depends on it.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        _ = f.dispatch(&wal);
        f.plain(&wal);
        f.plain(&wal);
    }
    const size_before = try f.size();

    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u64, 4), wal.op);
    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
    try testing.expectEqual(size_before, try f.size());
}

test "marker: a dead-dispatch entry past the marker is kept, and its worker stays ended" {
    // A dispatch is given up outside any transaction: the database
    // never hears of it and the marker does not move.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        const op = f.dispatch(&wal);
        f.resolve(&wal, op, .dead_dispatch);
    }
    try testing.expectEqual(@as(u64, 1), f.marker.op);

    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 0), f.pending.len);
    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
    try testing.expectEqual(@as(u64, 3), wal.op);
}

test "recovery: each of the four entries that end a dispatch resolves it, once (I1)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const kinds = [_]wal_mod.EntryFlags{
        .completion,
        .dead_dispatch,
        .run_named_none,
        .completion_failure,
    };
    var ops: [kinds.len]u64 = undefined;
    var open: u64 = 0;
    {
        var wal = try f.start();
        defer wal.deinit();

        for (&ops) |*op| op.* = f.dispatch(&wal);
        open = f.dispatch(&wal);
        for (kinds, ops) |flags, op| f.resolve(&wal, op, flags);
    }

    var wal = try f.start();
    defer wal.deinit();

    // Each resolved its own; the one no entry ends is unresolved.
    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expect(pending_has(&f.pending, open));
    for (ops) |op| try testing.expect(!pending_has(&f.pending, op));
    try testing.expectEqual(@as(u32, 0), wal.recovery.resolves_unmatched);
    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
    // Every entry is kept: four dispatches, the open one, four ends.
    try testing.expectEqual(@as(u64, 2 * kinds.len + 2), wal.op);
    // Each in the format version this server writes, the root's too.
    var versions: [2 * kinds.len + 2]u8 = undefined;
    const found = try log_versions(f.path, &versions);
    try testing.expectEqual(@as(usize, versions.len), found.len);
    for (found) |version| try testing.expectEqual(wal_mod.format_version, version);
}

test "recovery: a second resolve of one dispatch, and one of none, are counted (I1)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        const op = f.dispatch(&wal);
        f.resolve(&wal, op, .dead_dispatch);
        // The same dispatch again: a server that resolved it twice.
        f.resolve(&wal, op, .run_named_none);
        // An entry that dispatched nothing, resolved.
        f.plain(&wal);
        f.resolve(&wal, wal.op - 1, .completion);
    }

    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 0), f.pending.len);
    try testing.expectEqual(@as(u32, 2), wal.recovery.resolves_unmatched);
    // Counted, not refused: the log is read whole, and kept.
    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
    try testing.expectEqual(@as(u64, 6), wal.op);
}

/// The format version of each entry of the log, the root's first.
fn log_versions(path: [:0]const u8, versions: []u8) ![]const u8 {
    const file = try std.fs.cwd().openFileZ(path, .{});
    defer file.close();

    const size = (try file.stat()).size;
    var offset: u64 = 0;
    var count: usize = 0;
    while (offset < size) : (count += 1) {
        var header: [@sizeOf(wal_mod.EntryHeader)]u8 = undefined;
        assert(try file.preadAll(&header, offset) == header.len);
        const entry_len = std.mem.readInt(
            u32,
            header[@offsetOf(wal_mod.EntryHeader, "entry_len")..][0..4],
            .little,
        );
        versions[count] = header[@offsetOf(wal_mod.EntryHeader, "version")];
        offset += entry_len;
    }
    assert(offset == size);
    return versions[0..count];
}

test "version: a log of version 3 is read, and what is appended to it is of version 4" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var completed: u64 = 0;
    var dead: u64 = 0;
    var open: u64 = 0;
    {
        var wal = try f.start();
        defer wal.deinit();

        completed = f.dispatch(&wal);
        dead = f.dispatch(&wal);
        open = f.dispatch(&wal);
        f.resolve(&wal, completed, .completion);
        f.resolve(&wal, dead, .dead_dispatch);
    }
    // As a server of version 3 left it: its kinds only (0 to 2), and
    // every entry, the root's among them, of version 3.
    try wt.log_rewrite(f.path, &f.marker, .{ .version = 3 });
    {
        var wal = try f.start();
        defer wal.deinit();

        // Kinds 1 and 2 of version 3 resolve as they do in 4.
        try testing.expectEqual(@as(u8, 1), f.pending.len);
        try testing.expect(pending_has(&f.pending, open));
        try testing.expectEqual(@as(u32, 0), wal.recovery.resolves_unmatched);
        try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
        try testing.expectEqual(@as(u64, 6), wal.op);
        f.resolve(&wal, open, .run_named_none);
    }

    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 0), f.pending.len);
    try testing.expectEqual(@as(u64, 7), wal.recovery.entries);
    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
    // The root keeps the version the log was begun in.
    var versions: [7]u8 = undefined;
    try testing.expectEqualSlices(
        u8,
        &.{ 3, 3, 3, 3, 3, 3, wal_mod.format_version },
        try log_versions(f.path, &versions),
    );
}

test "version: an entry of a kind its version does not have refuses the start, unchanged" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        const op = f.dispatch(&wal);
        f.resolve(&wal, op, .run_named_none);
    }
    // A kind of 5 in an entry of 4, a kind of no version, then a kind
    // of 4 in an entry of 3: each refused, not skipped.
    const rewrites = [_]wt.Rewrite{
        .{ .version = 4, .kind = .{ .op = 2, .flags = 5 } },
        .{ .kind = .{ .op = 2, .flags = 6 } },
        .{ .version = 3, .kind = .{ .op = 2, .flags = 3 } },
    };
    for (rewrites) |rewrite| {
        try wt.log_rewrite(f.path, &f.marker, rewrite);
        const before = try std.fs.cwd().readFileAlloc(testing.allocator, f.path, 4096);
        defer testing.allocator.free(before);

        const mark = marks.check("which format version");
        try testing.expectError(error.EntryKindUnknown, f.start());
        try mark.expect_hit();
        try testing.expectError(error.EntryKindUnknown, Wal.inspect(f.path, &f.pending));

        const after = try std.fs.cwd().readFileAlloc(testing.allocator, f.path, 4096);
        defer testing.allocator.free(after);

        try testing.expectEqualSlices(u8, before, after);
    }

    // The same entry in this version, where the kind is one: read.
    try wt.log_rewrite(f.path, &f.marker, .{ .version = wal_mod.format_version });
    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 0), f.pending.len);
    try testing.expectEqual(@as(u64, 3), wal.op);
}

test "log off: a worker entry the log cannot take is not committed, and the marker stays" {
    // Nothing worker-related commits without its log entry: the entry
    // whose own write fails, and every worker entry after it, is
    // refused, and its transaction rolls back. An entry with no worker
    // commits: its writes are the database's record of them.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var first: u64 = 0;
    {
        var wal = try f.start();
        defer wal.deinit();

        first = f.dispatch(&wal);
        f.plain(&wal);
        const full = try std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0);
        defer std.posix.close(full);

        try std.posix.dup2(full, wal.fd);
        const d = sample_dispatch();
        wal.prepare_writes(.create_order, 1, "", 0, d.data[0..d.len], 1, null, &f.scratch);
        // The transaction's view of the marker: it rolls back.
        var marker_rolled_back = f.marker;
        try testing.expectEqual(
            Wal.CommitPrepared.log_off,
            wal.commit_prepared(&marker_rolled_back, &f.scratch),
        );
        wal.transaction_rolled_back();
        try testing.expect(wal.disabled);
        const op_off = wal.op;

        wal.prepare_completion(
            .charge_payment,
            1,
            "",
            0,
            "",
            0,
            .{ .op = first, .index = 0 },
            .completion,
            null,
            &f.scratch,
        );
        try testing.expectEqual(
            Wal.CommitPrepared.log_off,
            wal.commit_prepared(&marker_rolled_back, &f.scratch),
        );
        wal.transaction_rolled_back();
        // Refused before it took a place.
        try testing.expectEqual(op_off, wal.op);
        f.plain(&wal);
        try testing.expectEqual(op_off + 1, wal.op);
    }
    try testing.expectEqual(first, f.marker.op);

    var wal = try f.start();
    defer wal.deinit();

    try testing.expect(!wal.recovery.marker_missing);
    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expect(pending_has(&f.pending, first));
}

test "marker: a database restored from an older copy sets aside everything it does not hold" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var first: u64 = 0;
    var marker_old: wt.Marker = .{};
    var size_old: u64 = 0;
    {
        var wal = try f.start();
        defer wal.deinit();

        first = f.dispatch(&wal);
        f.plain(&wal);
        // The copy of the database is taken here.
        marker_old = f.marker;
        size_old = try f.size();
        const later = f.dispatch(&wal);
        f.plain(&wal);
        f.complete(&wal, first);
        f.complete(&wal, later);
    }
    const size_new = try f.size();

    // The older database, the newer log.
    f.marker = marker_old;
    var wal = try f.start();
    defer wal.deinit();

    // What the database holds is what runs: the first dispatch, not
    // done. Four entries went aside together, the plain one among
    // them: nothing after an entry that did not commit did.
    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expect(pending_has(&f.pending, first));
    try testing.expectEqual(@as(u64, 3), wal.op);
    try testing.expectEqual(size_old, try f.size());
    try testing.expectEqual(size_new - size_old, wal.recovery.aside_bytes);
}

const kept_named: pd.PendingDispatch.Named = .{ .operation = 1, .id = 0xc4a7 };
const kept_named_data = "{\"charge_id\":\"ch_1\"}";

/// A log the database lost a worker transaction of, with entries of no
/// transaction after it: the database was last synced after three
/// dispatches (`first`, `second`, `third`); then a fourth dispatched
/// (`lost_op`), and the machine failed before the database synced it.
/// The log, synced before each COMMIT of a worker, holds the fourth,
/// then: the first's run named an operation, the second's named none,
/// the fourth's own run ended (it never was, as its transaction is
/// gone), the third's threw, and a plain mutation, lost with the
/// database.
const LostTail = struct { first: u64, second: u64, third: u64, lost_op: u64, size_kept: u64 };

fn log_with_lost_transaction(f: *Fixture) !LostTail {
    var wal = try f.start();
    defer wal.deinit();

    var tail: LostTail = undefined;
    tail.first = f.dispatch(&wal);
    tail.second = f.dispatch(&wal);
    tail.third = f.dispatch(&wal);
    const synced = f.marker;
    tail.size_kept = try f.size();
    tail.lost_op = f.dispatch(&wal);
    wal.append_run_ended(.charge_payment, 1, .{ .op = tail.first, .index = 0 }, .{
        .reference = 0x51,
        .end = .{ .named = kept_named },
        .data = kept_named_data,
    }, &f.scratch);
    f.resolve(&wal, tail.second, .run_named_none);
    wal.append_run_ended(.charge_payment, 1, .{ .op = tail.lost_op, .index = 0 }, .{
        .reference = 0x52,
        .end = .{ .failed = .{ .ended = .threw } },
        .data = "",
    }, &f.scratch);
    wal.append_run_ended(.charge_payment, 1, .{ .op = tail.third, .index = 0 }, .{
        .reference = 0x53,
        .end = .{ .failed = .{ .ended = .threw } },
        .data = "",
    }, &f.scratch);
    f.plain(&wal);
    // The database is what it was at its last sync.
    f.marker = synced;
    return tail;
}

/// The start after it: the fourth dispatch and the plain mutation are
/// gone; how the first's and third's runs ended, and that the second's
/// named none, are kept.
fn expect_lost_tail_recovered(f: *Fixture, wal: *const Wal, tail: LostTail) !void {
    try testing.expectEqual(@as(u8, 2), f.pending.len);
    const first = f.pending.find(.{ .op = tail.first, .index = 0 }).?;
    try testing.expectEqual(pd.PendingDispatch.State.ended, first.state);
    try testing.expect(first.end == .named);
    try testing.expect(first.end.named.eql(kept_named));
    try testing.expectEqualSlices(u8, kept_named_data, first.end_data_slice());
    try testing.expectEqual(@as(u128, 0x51), first.reference);
    try testing.expect(f.pending.find(.{ .op = tail.second, .index = 0 }) == null);
    const third = f.pending.find(.{ .op = tail.third, .index = 0 }).?;
    try testing.expectEqual(pd.PendingDispatch.State.ended, third.state);
    try testing.expect(third.end == .failed);
    try testing.expectEqual(.threw, third.end.failed.ended);
    try testing.expect(f.pending.find(.{ .op = tail.lost_op, .index = 0 }) == null);
    // Renumbered after the kept entries, from the place of the one
    // that did not commit.
    try testing.expectEqual(tail.lost_op + 3, wal.op);
}

test "machine failure: the database lost a worker's transaction; the runs' ends after it are kept" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const tail = try log_with_lost_transaction(&f);
    const size_crashed = try f.size();
    {
        var wal = try f.start();
        defer wal.deinit();

        try testing.expectEqual(tail.lost_op, wal.recovery.aside_op);
        try testing.expectEqual(size_crashed - tail.size_kept, wal.recovery.aside_bytes);
        try testing.expectEqual(@as(u32, 3), wal.recovery.tail_kept);
        try testing.expectEqual(tail.size_kept + wal.recovery.tail_kept_bytes, try f.size());
        try testing.expectEqual(wal.size, try f.size());
        try testing.expectEqual(wal.size, wal.size_synced);
        try expect_lost_tail_recovered(&f, &wal, tail);
        // The whole tail is in the file set aside.
        var bytes: [8192]u8 = undefined;
        const found = try f.aside(&bytes);
        try testing.expectEqual(@as(u32, 1), found.count);
        try testing.expectEqual(size_crashed - tail.size_kept, found.len);

        // What is appended chains after the kept entries.
        const next = f.dispatch(&wal);
        try testing.expectEqual(tail.lost_op + 3, next);
    }
    // The kept entries are entries of the log like any other: the next
    // start reads them, and sets nothing aside.
    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_bytes);
    try testing.expectEqual(@as(u8, 3), f.pending.len);
}

/// The bytes a full recovery writes back at the cut, learned from a
/// recovery of a copy of the log.
fn tail_kept_learn(f: *Fixture, kept: []u8) !usize {
    try f.tmp.dir.copyFile("app.db.wal", f.tmp.dir, "trial.wal", .{});
    defer f.tmp.dir.deleteFile("trial.wal") catch {};

    var trial_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try f.tmp.dir.realpath(".", &dir_buf);
    const trial = try std.fmt.bufPrintZ(&trial_buf, "{s}/trial.wal", .{dir});
    var pending: Wal.PendingIndex = .{};
    var wal = try Wal.init(trial, &pending, f.marker.identity());
    defer wal.deinit();

    const size_trial = (try std.fs.cwd().statFile(trial)).size;
    const kept_len = wal.recovery.tail_kept_bytes;
    var file = try f.tmp.dir.openFile("trial.wal", .{});
    defer file.close();

    const read = try file.preadAll(kept[0..kept_len], size_trial - kept_len);
    try testing.expectEqual(kept_len, read);
    // The copy's own set-aside file goes: only the log's is looked at.
    var entries = f.tmp.dir.iterate();
    while (try entries.next()) |entry| {
        if (std.mem.startsWith(u8, entry.name, "trial.wal" ++ wal_mod.aside_suffix)) {
            try f.tmp.dir.deleteFile(entry.name);
        }
    }
    return kept_len;
}

test "machine failure: with entries kept, the process dies after any step; the next start ends it" {
    for (0..wal_mod.set_aside_steps.len + 1) |steps_done| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();

        const tail = try log_with_lost_transaction(&f);
        const size_crashed = try f.size();
        var kept: [8192]u8 = undefined;
        const kept_len = try tail_kept_learn(&f, &kept);
        try testing.expect(kept_len > 0);

        try Wal.set_aside(f.path, tail.size_kept, size_crashed, kept[0..kept_len], steps_done);
        for (0..2) |_| {
            var wal = try f.start();
            defer wal.deinit();

            try expect_lost_tail_recovered(&f, &wal, tail);
            try testing.expectEqual(tail.size_kept + kept_len, try f.size());
        }
    }
}

test "machine failure: the entries kept are torn before their sync; the start degrades them" {
    // A second machine failure inside recovery, after the kept entries
    // were written over the tail and before the log was synced: what
    // of them reached the disk is whole entries, then a torn one. The
    // whole ones are read; from the torn one on, the dispatches they
    // were about end `no_answer`. Never a second record: nothing
    // resolves a dispatch twice, and no dispatch is made.
    for (1..8) |eighths| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();

        const tail = try log_with_lost_transaction(&f);
        const size_crashed = try f.size();
        var kept: [8192]u8 = undefined;
        const kept_len = try tail_kept_learn(&f, &kept);
        const rewrite = std.mem.indexOfScalar(
            wal_mod.SetAsideStep,
            &wal_mod.set_aside_steps,
            .log_rewrite,
        ).?;
        try Wal.set_aside(f.path, tail.size_kept, size_crashed, kept[0..kept_len], rewrite + 1);
        {
            const file = try f.tmp.dir.openFile("app.db.wal", .{ .mode = .read_write });
            defer file.close();

            try file.setEndPos(tail.size_kept + kept_len * eighths / 8);
        }

        var wal = try f.start();
        defer wal.deinit();

        try testing.expectEqual(@as(u32, 0), wal.recovery.resolves_unmatched);
        try testing.expect(f.pending.find(.{ .op = tail.lost_op, .index = 0 }) == null);
        try testing.expect(f.pending.find(.{ .op = tail.first, .index = 0 }) != null);
        try testing.expect(f.pending.find(.{ .op = tail.third, .index = 0 }) != null);
    }
}

test "marker: worker work the database committed and the log lost is reported at every start" {
    // The log stopped taking writes at op 3. Three worker
    // transactions committed after that (ops 3, 4, 5), and op 5 is
    // where the marker stands. Which of them dispatched what is not
    // known anywhere: only that the log is short of them.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var first: u64 = 0;
    {
        var wal = try f.start();
        defer wal.deinit();

        first = f.dispatch(&wal);
        f.plain(&wal);
        const kept = (try std.posix.fstat(wal.fd)).size;
        const lost_a = f.dispatch(&wal);
        f.complete(&wal, first);
        f.complete(&wal, lost_a);
        try testing.expectEqual(@as(u64, 6), wal.op);
        // A machine failure: the log loses its end, the database keeps
        // the commits. (A process that dies loses neither; and while
        // the log takes no writes, no worker entry commits.)
        try std.posix.ftruncate(wal.fd, @intCast(kept));
    }
    try testing.expectEqual(@as(u64, 5), f.marker.op);

    {
        const mark = marks.check("the database committed worker work");
        var wal = try f.start();
        defer wal.deinit();

        try mark.expect_hit();
        try testing.expect(wal.recovery.marker_missing);
        // The first dispatch is in the log and its completion is not:
        // its worker runs again. The places 3 to 5 are not given out
        // a second time.
        try testing.expectEqual(@as(u8, 1), f.pending.len);
        try testing.expect(pending_has(&f.pending, first));
        try testing.expectEqual(@as(u64, 6), wal.op);
        f.plain(&wal);
    }
    {
        // The next start: the hole is in the file as a jump in its
        // numbering, found again and said again.
        const gap = marks.check("log gap: ops");
        var wal = try f.start();
        try gap.expect_hit();
        try testing.expectEqual(@as(u32, 1), wal.recovery.gaps);
        try testing.expectEqual(@as(u64, 3), wal.recovery.gap_ops);
        try testing.expect(wal.recovery.marker_missing);
        // A worker transaction commits: the marker names an entry the
        // log holds again.
        _ = f.dispatch(&wal);
        wal.deinit();
    }
    var wal = try f.start();
    defer wal.deinit();

    try testing.expect(!wal.recovery.marker_missing);
    try testing.expectEqual(@as(u32, 1), wal.recovery.gaps);
    try testing.expectEqual(@as(u8, 2), f.pending.len);
}

test "marker: the log holds another entry at the marker's place: refused, nothing changed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        _ = f.dispatch(&wal);
        _ = f.dispatch(&wal);
    }
    const size_before = try f.size();

    // A database of the same lineage whose last worker transaction
    // was another one at that place.
    var diverged = f.marker.identity();
    diverged.marker_checksum +%= 1;
    const mark = marks.check("went separate ways");
    try testing.expectError(error.HistoryMismatch, Wal.init(f.path, null, diverged));
    try mark.expect_hit();
    try testing.expectEqual(size_before, try f.size());

    // A marker without a checksum names an entry the log never took.
    // An entry at that place is not that entry.
    diverged.marker_checksum = 0;
    try testing.expectError(error.HistoryMismatch, Wal.init(f.path, null, diverged));
    try testing.expectEqual(size_before, try f.size());
    var kept: [16]u8 = undefined;
    try testing.expectEqual(@as(u32, 0), (try f.aside(&kept)).count);
}

test "marker: a database past the beginning with no log at all starts, and says what is gone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try f.start();
        defer wal.deinit();

        _ = f.dispatch(&wal);
        _ = f.dispatch(&wal);
    }
    try std.fs.cwd().deleteFile(f.path);

    const mark = marks.check("the database committed worker work");
    var wal = try f.start();
    defer wal.deinit();

    try mark.expect_hit();
    try testing.expect(wal.recovery.marker_missing);
    try testing.expectEqual(@as(u8, 0), f.pending.len);
    try testing.expectEqual(@as(u64, 3), wal.op);
}

test "set aside: an unreadable end is kept too" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var size_first: u64 = 0;
    {
        var wal = try f.start();
        defer wal.deinit();

        _ = f.dispatch(&wal);
        size_first = try f.size();
        _ = f.dispatch(&wal);
    }
    // One byte of the second entry is wrong.
    {
        const file = try std.fs.cwd().openFile(f.path, .{ .mode = .read_write });
        defer file.close();

        try file.pwriteAll("\xff", size_first + 40);
    }
    const size_before = try f.size();

    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(size_first, try f.size());
    try testing.expectEqual(size_before - size_first, wal.recovery.aside_bytes);
    try testing.expectEqual(@as(u64, 0), wal.recovery.aside_op);
    // The database committed that entry: it is missing now, and said.
    try testing.expect(wal.recovery.marker_missing);
    var kept: [4096]u8 = undefined;
    const found = try f.aside(&kept);
    try testing.expectEqual(@as(u32, 1), found.count);
    try testing.expectEqual(size_before - size_first, found.len);
}

/// A log with one committed dispatch and one that did not commit.
/// Returns where the committed entries end.
fn log_with_uncommitted_tail(f: *Fixture) !u64 {
    var wal = try f.start();
    _ = f.dispatch(&wal);
    const size_committed = try f.size();
    f.dispatch_uncommitted(&wal);
    return size_committed;
}

/// After a full recovery: the log is cut, the tail is in exactly one
/// file, and only the committed dispatch is pending.
fn expect_set_aside_done(f: *Fixture, size_committed: u64, tail: []const u8) !void {
    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(size_committed, try f.size());
    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expectEqual(@as(u64, 2), wal.op);
    var kept: [4096]u8 = undefined;
    const found = try f.aside(&kept);
    try testing.expectEqual(@as(u32, 1), found.count);
    try testing.expectEqualSlices(u8, tail, kept[0..found.len]);
}

test "set aside: the process dies after any step; the next start does the rest" {
    for (0..wal_mod.set_aside_steps.len + 1) |steps_done| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();

        const size_committed = try log_with_uncommitted_tail(&f);
        const size_crashed = try f.size();
        var tail_buf: [4096]u8 = undefined;
        const whole = try f.tmp.dir.readFile("app.db.wal", &tail_buf);
        const tail = whole[size_committed..];

        // Recovery gets this far and the process dies. Everything it
        // wrote stays (the machine is up).
        try Wal.set_aside(f.path, size_committed, size_crashed, "", steps_done);

        // Twice: the second start finds nothing left to do.
        try expect_set_aside_done(&f, size_committed, tail);
        try expect_set_aside_done(&f, size_committed, tail);
    }
}

test "set aside: the machine fails after any step; what was not synced is lost" {
    // What a machine failure may take is whatever no sync has covered
    // yet. The worst case for each step is taken here, by hand: the
    // copy's bytes before `archive_sync`, its name before
    // `directory_sync`, the cut before `log_sync`. In none of them is
    // the tail gone from both files.
    const Step = wal_mod.SetAsideStep;
    for (wal_mod.set_aside_steps, 0..) |step_last, index| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();

        const size_committed = try log_with_uncommitted_tail(&f);
        const size_crashed = try f.size();
        var whole_buf: [4096]u8 = undefined;
        const whole = try f.tmp.dir.readFile("app.db.wal", &whole_buf);
        const tail = whole[size_committed..];

        try Wal.set_aside(f.path, size_committed, size_crashed, "", index + 1);

        const temp = "app.db.wal" ++ wal_mod.aside_suffix ++ "tmp";
        switch (step_last) {
            // Written, not synced: the copy is cut short.
            .archive_write => {
                const file = try f.tmp.dir.openFile(temp, .{ .mode = .read_write });
                defer file.close();

                try file.setEndPos(tail.len / 2);
            },
            // Synced under its temporary name; nothing to lose yet.
            .archive_sync => {},
            // Renamed, and the directory not synced: the name is lost,
            // and with it the file.
            .archive_rename => {
                var entries = f.tmp.dir.iterate();
                while (try entries.next()) |entry| {
                    if (std.mem.indexOf(u8, entry.name, wal_mod.aside_suffix) != null) {
                        try f.tmp.dir.deleteFile(entry.name);
                    }
                }
            },
            // The copy is on disk under its name.
            .directory_sync => {},
            // Nothing of this tail is kept: nothing is written.
            .log_rewrite => {},
            // Cut, not synced: the log has its tail again.
            .log_truncate => try f.tmp.dir.writeFile(.{ .sub_path = "app.db.wal", .data = whole }),
            .log_sync => {},
        }

        // Before the cut, the log must still hold the tail whatever
        // was lost; from the cut on, the copy must be on disk.
        const cut_index = std.mem.indexOfScalar(Step, &wal_mod.set_aside_steps, .log_truncate).?;
        if (index < cut_index) try testing.expectEqual(size_crashed, try f.size());

        try expect_set_aside_done(&f, size_committed, tail);
    }
}

test "set aside: when the copy cannot be written the log is left whole and the start refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    _ = try log_with_uncommitted_tail(&f);
    const size_crashed = try f.size();

    // Where the copy is first written there is a directory.
    try f.tmp.dir.makeDir("app.db.wal" ++ wal_mod.aside_suffix ++ "tmp");
    const mark = marks.check("could not be");
    try testing.expectError(error.SetAsideFailed, f.start());
    try mark.expect_hit();
    try testing.expectEqual(size_crashed, try f.size());

    // With the obstacle gone the same start goes through.
    try f.tmp.dir.deleteDir("app.db.wal" ++ wal_mod.aside_suffix ++ "tmp");
    var wal = try f.start();
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 1), f.pending.len);
}

test "set aside: the file is not a log, and no start takes workers from it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    _ = try log_with_uncommitted_tail(&f);
    {
        var wal = try f.start();
        wal.deinit();
    }

    // Find it, and give it to a server as its log.
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var aside_path: ?[:0]const u8 = null;
    var entries = f.tmp.dir.iterate();
    while (try entries.next()) |entry| {
        if (std.mem.indexOf(u8, entry.name, wal_mod.aside_suffix) == null) continue;
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try f.tmp.dir.realpath(".", &dir_buf);
        aside_path = try std.fmt.bufPrintZ(&name_buf, "{s}/{s}", .{ dir, entry.name });
    }
    const size_before = (try std.fs.cwd().statFile(aside_path.?)).size;

    var pending = Wal.PendingIndex{};
    try testing.expectError(error.NotALog, Wal.init(aside_path.?, &pending, f.marker.identity()));
    try testing.expectEqual(@as(u8, 0), pending.len);
    try testing.expectError(error.NotALog, Wal.inspect(aside_path.?, &pending));
    try testing.expectEqual(@as(u8, 0), pending.len);
    try testing.expectEqual(size_before, (try std.fs.cwd().statFile(aside_path.?)).size);
}

// ---------------------------------------------------------------------
// With SQLite: `Wal.open`, and the order a transaction is made in.
// ---------------------------------------------------------------------

const lineage_a: u128 = 0xa1;
const lineage_b: u128 = 0xb2;

/// One dispatching transaction as the server makes it. `dies`: the
/// process ends at COMMIT.
fn transaction_dispatch(f: *Fixture, storage: *Storage, wal: *Wal, dies: bool) bool {
    const d = sample_dispatch();
    storage.begin();
    wal.prepare_writes(.create_order, 1, "", 0, d.data[0..d.len], 1, null, &f.scratch);
    if (wal.commit_prepared(storage, &f.scratch) != .written) {
        wal.transaction_rolled_back();
        storage.rollback();
        return false;
    }
    storage.test_die_at_commit = dies;
    storage.commit();
    if (!dies) wal.transaction_committed();
    return true;
}

test "open: a database and its log begin together, with one lineage" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var storage = try Storage.init(f.db);
        defer storage.deinit();

        var wal = try Wal.open(f.path, &f.pending, &storage, lineage_a);
        defer wal.deinit();

        try testing.expectEqual(lineage_a, (try storage.log_identity_read()).?.lineage);
        try testing.expect(transaction_dispatch(&f, &storage, &wal, false));
    }
    {
        // The next start: the lineage offered is not taken, the
        // database has its own. The dispatch committed and is pending.
        var storage = try Storage.init(f.db);
        defer storage.deinit();

        f.pending = .{};
        var wal = try Wal.open(f.path, &f.pending, &storage, lineage_b);
        defer wal.deinit();

        const identity = (try storage.log_identity_read()).?;
        try testing.expectEqual(lineage_a, identity.lineage);
        try testing.expectEqual(@as(u64, 1), identity.marker_op);
        try testing.expectEqual(@as(u8, 1), f.pending.len);
        try testing.expectEqual(@as(u64, 2), wal.op);
    }
}

test "open: a log beside a database that never had one is refused, and neither is changed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var wal = try Wal.init(f.path, null, .{
            .lineage = lineage_a,
            .marker_op = 0,
            .marker_checksum = 0,
        });
        wal.deinit();
    }
    const size_before = try f.size();

    var storage = try Storage.init(f.db);
    defer storage.deinit();

    const mark = marks.check("the database has never had one");
    try testing.expectError(
        error.DatabaseNotOfThisLog,
        Wal.open(f.path, null, &storage, lineage_b),
    );
    try mark.expect_hit();
    try testing.expectEqual(size_before, try f.size());
    try testing.expectEqual(
        @as(?storage_mod.LogIdentity, null),
        try storage.log_identity_read(),
    );
}

test "open: the log of another database is refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var storage = try Storage.init(f.db);
    defer storage.deinit();

    {
        var wal = try Wal.open(f.path, null, &storage, lineage_a);
        wal.deinit();
    }
    // Another deployment's log is put in its place.
    try std.fs.cwd().deleteFile(f.path);
    {
        var wal = try Wal.init(f.path, null, .{
            .lineage = lineage_b,
            .marker_op = 0,
            .marker_checksum = 0,
        });
        wal.deinit();
    }
    try testing.expectError(error.LineageMismatch, Wal.open(f.path, null, &storage, lineage_b));
}

test "open: a file that is not a log is refused before the database is touched" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try std.fs.cwd().writeFile(.{ .sub_path = f.path, .data = "not a log " ** 20 });
    var storage = try Storage.init(f.db);
    defer storage.deinit();

    try testing.expectError(error.NotALog, Wal.open(f.path, null, &storage, lineage_a));
    try testing.expectEqual(
        @as(?storage_mod.LogIdentity, null),
        try storage.log_identity_read(),
    );
}

/// A log as another version of the server left it: a root entry that
/// is whole, and says format version `version`.
fn log_of_version_write(path: []const u8, version: u8) !void {
    assert(!wal_mod.version_read(version));
    const checksum = @import("framework/checksum.zig");
    var root = std.mem.zeroes(wal_mod.EntryHeader);
    root.entry_len = @sizeOf(wal_mod.EntryHeader);
    root.operation = @intFromEnum(Operation.root);
    root.version = version;
    const bytes = std.mem.asBytes(&root);
    root.checksum = checksum.checksum(bytes[@sizeOf(u128)..]);
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = std.mem.asBytes(&root) });
}

test "open: a log in another format version is refused as that, and kept" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    // The newest version not read.
    try log_of_version_write(f.path, wal_mod.format_version_oldest_read - 1);
    const before = try std.fs.cwd().readFileAlloc(testing.allocator, f.path, 4096);
    defer testing.allocator.free(before);

    var storage = try Storage.init(f.db);
    defer storage.deinit();

    // Before the database is given anything, by a start.
    const mark = marks.check("a write-ahead log in format version");
    try testing.expectError(
        error.LogVersionUnsupported,
        Wal.open(f.path, null, &storage, lineage_a),
    );
    try mark.expect_hit();
    try testing.expectEqual(
        @as(?storage_mod.LogIdentity, null),
        try storage.log_identity_read(),
    );
    // With a database that has a log of its own, and by the tool.
    var pending = Wal.PendingIndex{};
    try testing.expectError(
        error.LogVersionUnsupported,
        Wal.init(f.path, &pending, f.marker.identity()),
    );
    try testing.expectError(error.LogVersionUnsupported, Wal.inspect(f.path, &pending));

    const after = try std.fs.cwd().readFileAlloc(testing.allocator, f.path, 4096);
    defer testing.allocator.free(after);

    try testing.expectEqualSlices(u8, before, after);

    // A root entry of another version that is damaged is no log at all.
    var damaged = try testing.allocator.dupe(u8, before);
    defer testing.allocator.free(damaged);

    damaged[40] ^= 0xff;
    try std.fs.cwd().writeFile(.{ .sub_path = f.path, .data = damaged });
    try testing.expectError(error.NotALog, Wal.inspect(f.path, &pending));
}

test "open: a database whose row was changed from outside is refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var storage = try Storage.init(f.db);
    defer storage.deinit();

    {
        var wal = try Wal.open(f.path, null, &storage, lineage_a);
        wal.deinit();
    }
    storage.script_execute_framework("DELETE FROM tiger_web_log;");
    try testing.expectError(
        error.LogIdentityUnreadable,
        Wal.open(f.path, null, &storage, lineage_a),
    );
}

test "transaction: the process dies at COMMIT; the dispatch is in the log and not in the database" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    {
        var storage = try Storage.init(f.db);
        defer storage.deinit();

        var wal = try Wal.open(f.path, &f.pending, &storage, lineage_a);
        defer wal.deinit();

        try testing.expect(transaction_dispatch(&f, &storage, &wal, false));
        try testing.expect(transaction_dispatch(&f, &storage, &wal, true));
        try testing.expect(storage.test_died);
    }

    var storage = try Storage.init(f.db);
    defer storage.deinit();

    try testing.expectEqual(@as(u64, 1), (try storage.log_identity_read()).?.marker_op);
    f.pending = .{};
    var wal = try Wal.open(f.path, &f.pending, &storage, lineage_a);
    defer wal.deinit();

    try testing.expectEqual(@as(u8, 1), f.pending.len);
    try testing.expect(pending_has(&f.pending, 1));
    try testing.expectEqual(@as(u64, 2), wal.recovery.aside_op);
    try testing.expectEqual(@as(u64, 2), wal.op);
}

test "transaction: a marker that cannot be written fails it before anything is logged" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    var storage = try Storage.init(f.db);
    defer storage.deinit();

    var wal = try Wal.open(f.path, &f.pending, &storage, lineage_a);
    defer wal.deinit();

    // SQLite refuses the write, as it does on a full disk.
    storage.script_execute_framework("CREATE TRIGGER refuse BEFORE UPDATE ON tiger_web_log " ++
        "BEGIN SELECT RAISE(FAIL, 'no room'); END;");
    const size_before = try f.size();
    const mark = marks.check("log marker: write refused");
    try testing.expect(!transaction_dispatch(&f, &storage, &wal, false));
    try mark.expect_hit();
    try testing.expectEqual(size_before, try f.size());
    try testing.expectEqual(@as(u64, 1), wal.op);
    try testing.expect(!wal.disabled);

    // The next transaction is not held back by the failed one.
    storage.script_execute_framework("DROP TRIGGER refuse;");
    try testing.expect(transaction_dispatch(&f, &storage, &wal, false));
    try testing.expectEqual(@as(u64, 2), wal.op);
    try testing.expectEqual(@as(u64, 1), (try storage.log_identity_read()).?.marker_op);
}
