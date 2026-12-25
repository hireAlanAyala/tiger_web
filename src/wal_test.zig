const std = @import("std");
const paths = @import("framework/testing/paths.zig");
const stdx = @import("stdx");
const testing = std.testing;
const assert = std.debug.assert;
const wal_mod = @import("framework/wal.zig");
const Wal = wal_mod.WalType(Operation);
const pd = @import("framework/pending_dispatch.zig");
const wt = @import("wal_testing.zig");
const checksum = @import("framework/checksum.zig").checksum;

/// The log and the pending index are the framework's and take any
/// project's operations. These are this file's own: two that dispatch,
/// and the workers they name.
const Operation = enum(u16) {
    root = 0,
    create_product = 1,
    create_order = 2,
    charge_payment = 3,
    process_image = 4,
    slow_worker = 5,
    worker_a = 6,
    /// Past one byte: an operation's number is two.
    worker_b = 300,

    pub fn from_string(name: []const u8) ?Operation {
        return std.meta.stringToEnum(Operation, name);
    }

    /// Everything here writes: a handler that dispatches, and a
    /// worker's completion.
    pub fn is_mutation(operation: Operation) bool {
        return operation != .root;
    }

    pub fn is_worker(operation: Operation) bool {
        return switch (operation) {
            .charge_payment, .process_image, .slow_worker, .worker_a, .worker_b => true,
            .root, .create_product, .create_order => false,
        };
    }
};

fn test_path() [:0]const u8 {
    // The process's id in the name: two test binaries, or the gates of
    // two checkouts on one machine, run at once without sharing a log.
    const static = struct {
        var buf: [paths.path_max]u8 = undefined;
    };
    return paths.temporary(&static.buf, "web_wal_test", ".wal");
}

/// The marker a database would hold for the log under test.
var marker = wt.Marker{};

fn cleanup() void {
    wt.remove(test_path());
    marker = .{};
}

// Sample SQL writes for testing — same format as sidecar protocol.
fn sample_writes() struct { data: [128]u8, len: usize } {
    var buf: [128]u8 = undefined;
    var pos: usize = 0;
    // Write 1: "INSERT INTO t VALUES (?1)" with 1 integer param (42).
    const sql = "INSERT INTO t VALUES (?1)";
    std.mem.writeInt(u16, buf[pos..][0..2], sql.len, .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..sql.len], sql);
    pos += sql.len;
    buf[pos] = 1; // 1 param
    pos += 1;
    buf[pos] = 0x01; // integer tag
    pos += 1;
    std.mem.writeInt(i64, buf[pos..][0..8], 42, .little);
    pos += 8;
    return .{ .data = buf, .len = pos };
}

test "WAL create and recover" {
    cleanup();
    defer cleanup();

    // Create a new WAL, write some entries.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 1), wal.op);
        try testing.expect(!wal.disabled);
        wal.invariants();

        const writes = sample_writes();
        var scratch: [4096]u8 = undefined;
        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            1000,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        wal.invariants();
        try testing.expectEqual(@as(u64, 2), wal.op);

        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            1001,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        wal.invariants();
        try testing.expectEqual(@as(u64, 3), wal.op);
    }

    // Reopen — should recover op=3.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 3), wal.op);
        try testing.expect(!wal.disabled);
        wal.invariants();

        // Can continue appending.
        const writes = sample_writes();
        var scratch: [4096]u8 = undefined;
        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            1002,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        try testing.expectEqual(@as(u64, 4), wal.op);
    }
}

test "WAL: a file that is not a log is refused and left as it is" {
    cleanup();
    defer cleanup();

    // As long as a root entry, so it is not mistaken for an unfinished one.
    const contents = "somebody else's file, or a log of another version. " ** 4;
    comptime assert(contents.len >= @sizeOf(Wal.RootEntry));
    try std.fs.cwd().writeFile(.{ .sub_path = test_path(), .data = contents });

    try testing.expectError(error.NotALog, Wal.init(test_path(), null, marker.identity()));

    var buffer: [512]u8 = undefined;
    const kept = try std.fs.cwd().readFile(test_path(), &buffer);
    try testing.expectEqualStrings(contents, kept);

    // Shorter than a root entry and not the beginning of one: refused too.
    try std.fs.cwd().writeFile(.{ .sub_path = test_path(), .data = "short" });
    try testing.expectError(error.NotALog, Wal.init(test_path(), null, marker.identity()));
    try testing.expectEqualStrings("short", try std.fs.cwd().readFile(test_path(), &buffer));
}

test "WAL: a root entry cut short is a log whose creation did not finish" {
    cleanup();
    defer cleanup();

    const root = Wal.root_entry(wt.lineage);
    const root_bytes = std.mem.asBytes(&root);
    for ([_]usize{ 1, 16, root_bytes.len - 1 }) |length| {
        try std.fs.cwd().writeFile(.{ .sub_path = test_path(), .data = root_bytes[0..length] });

        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 1), wal.op);
        const stat = try std.fs.cwd().statFile(test_path());
        try testing.expectEqual(@as(u64, root_bytes.len), stat.size);
    }
}

test "WAL root deterministic" {
    const a = Wal.root_entry(wt.lineage);
    const b = Wal.root_entry(wt.lineage);
    try testing.expectEqual(a.header.checksum, b.header.checksum);
    try testing.expect(a.header.checksum != 0);

    // Another lineage is another root, and so another chain.
    const other = Wal.root_entry(wt.lineage + 1);
    try testing.expect(other.header.checksum != a.header.checksum);
}

test "WAL hash chain" {
    cleanup();
    defer cleanup();

    var wal = try Wal.init(test_path(), null, marker.identity());
    defer wal.deinit();

    const root_checksum = Wal.root_entry(wt.lineage).header.checksum;
    try testing.expectEqual(wal.parent, root_checksum);

    const writes = sample_writes();
    var scratch: [4096]u8 = undefined;

    // After first entry, parent should have changed.
    const parent_before = wal.parent;
    wt.append_writes(
        &wal,
        &marker,
        .create_product,
        100,
        writes.data[0..writes.len],
        1,
        "",
        0,
        &scratch,
    );
    try testing.expect(wal.parent != parent_before);

    // After second entry, parent should be different again.
    const parent_after_1 = wal.parent;
    wt.append_writes(
        &wal,
        &marker,
        .create_product,
        101,
        writes.data[0..writes.len],
        1,
        "",
        0,
        &scratch,
    );
    try testing.expect(wal.parent != parent_after_1);
}

test "WAL truncation recovery" {
    cleanup();
    defer cleanup();

    var expected_op: u64 = undefined;

    // Write some entries.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        const writes = sample_writes();
        var scratch: [4096]u8 = undefined;
        for (0..5) |i| {
            wt.append_writes(
                &wal,
                &marker,
                .create_product,
                @intCast(i),
                writes.data[0..writes.len],
                1,
                "",
                0,
                &scratch,
            );
        }
        expected_op = wal.op;
    }

    // Append garbage (partial write from a crash).
    {
        const fd = std.posix.open(
            test_path(),
            .{ .ACCMODE = .WRONLY, .APPEND = true },
            0,
        ) catch unreachable;
        defer std.posix.close(fd);

        const garbage = [_]u8{0xDE} ** 100;
        _ = std.posix.write(fd, &garbage) catch unreachable;
    }

    // Recover — should ignore the garbage and resume from the last valid entry.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(wal.op, expected_op);
        wal.invariants();
    }
}

test "WAL empty writes (read-only mutation)" {
    cleanup();
    defer cleanup();

    var wal = try Wal.init(test_path(), null, marker.identity());
    defer wal.deinit();

    // Append entry with zero writes — technically a mutation that decided
    // not to write (e.g., handler returned early with an error status).
    var scratch: [4096]u8 = undefined;
    wt.append_writes(&wal, &marker, .create_product, 1000, "", 0, "", 0, &scratch);

    try testing.expectEqual(@as(u64, 2), wal.op);
    wal.invariants();
}

test "WAL seeded corruption recovery" {
    // Write entries, corrupt random bytes, verify recovery doesn't crash
    // and resumes from the last valid entry before corruption. A log
    // whose root entry was hit is refused: it is no longer known to be
    // a log, and it is not deleted.
    const PRNG = @import("stdx").PRNG;
    const iterations = 100;
    var prng = PRNG.from_seed(42);
    var recovered: u32 = 0;
    var refused: u32 = 0;

    for (0..iterations) |_| {
        cleanup();

        const writes = sample_writes();
        var scratch: [4096]u8 = undefined;
        const num_entries = prng.range_inclusive(u32, 1, 10);
        var last_op: u64 = 0;

        // Write entries.
        {
            var wal = try Wal.init(test_path(), null, marker.identity());
            for (0..num_entries) |i| {
                wt.append_writes(
                    &wal,
                    &marker,
                    .create_product,
                    @intCast(i),
                    writes.data[0..writes.len],
                    1,
                    "",
                    0,
                    &scratch,
                );
            }
            last_op = wal.op;
            wal.deinit();
        }

        // Corrupt random bytes in the file.
        {
            const fd = std.posix.open(test_path(), .{ .ACCMODE = .WRONLY }, 0) catch continue;
            defer std.posix.close(fd);

            const stat = std.posix.fstat(fd) catch continue;
            const file_size: u64 = @intCast(stat.size);
            if (file_size < 2) continue;

            const num_corruptions = prng.range_inclusive(u32, 1, 5);
            for (0..num_corruptions) |_| {
                const offset = prng.range_inclusive(u64, 0, file_size - 1);
                const bad = [_]u8{prng.int(u8)};
                _ = std.posix.pwrite(fd, &bad, offset) catch {};
            }
        }

        // Recovery must not crash. Op may be anything from 1 (only root
        // survived) to last_op (corruption missed all entries).
        {
            const size_before = (try std.fs.cwd().statFile(test_path())).size;
            var wal = Wal.init(test_path(), null, marker.identity()) catch |err| switch (err) {
                error.NotALog => {
                    const size_after = (try std.fs.cwd().statFile(test_path())).size;
                    try testing.expectEqual(size_before, size_after);
                    refused += 1;
                    continue;
                },
                else => return err,
            };
            defer wal.deinit();

            wal.invariants();
            // Recovery must produce a valid state. Op is at least 1 (root).
            // May differ from last_op — corruption can shorten or (rarely)
            // misalign entries making recovery see different boundaries.
            try testing.expect(wal.op >= 1);
            try testing.expect(wal.op <= last_op);
            recovered += 1;
        }
    }
    cleanup();
    // The seed is fixed: both outcomes are exercised.
    try testing.expect(recovered > 0);
    try testing.expect(refused > 0);
}

// =========================================================================
// Worker dispatch tests
// =========================================================================

// Build a sample dispatch section: [name_len:1][name][args_len:2 BE][args]
test "WAL: a write that fails stops the writing, not the counting" {
    // The server runs on when its log cannot be written. Every entry
    // still takes a place (a dispatch is known by its entry's place),
    // and the file holds exactly what was written before the failure:
    // nothing torn, nothing after.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    var scratch: [4096]u8 = undefined;
    var size_written: u64 = 0;
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            1000,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        try testing.expectEqual(@as(u64, 2), wal.op);
        size_written = @intCast((try std.posix.fstat(wal.fd)).size);
        const parent_written = wal.parent;

        // Every write fails from here, as on a full disk.
        const full = try std.posix.open("/dev/full", .{ .ACCMODE = .WRONLY }, 0);
        try std.posix.dup2(full, wal.fd);
        std.posix.close(full);

        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            1001,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        try testing.expect(wal.disabled);
        try testing.expectEqual(@as(u64, 2), wal.op_unwritten_first);
        wal.append_dispatch_end(
            .charge_payment,
            1002,
            .{ .op = 1, .index = 0 },
            .run_named_none,
            &scratch,
        );
        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            1003,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        wal.invariants();

        try testing.expectEqual(@as(u64, 5), wal.op);
        try testing.expectEqual(@as(u64, 3), wal.entries_unwritten);
        // The chain stays where the file ends.
        try testing.expectEqual(parent_written, wal.parent);
    }

    const stat = try std.fs.cwd().statFile(test_path());
    try testing.expectEqual(size_written, stat.size);

    // The next start reads what the file holds. These were plain
    // mutations: no worker's transaction is missing, the marker did
    // not move, and nothing says that three entries are gone
    // (`decision-wal-dispatch-crash.md`, "What it does not do").
    var wal = try Wal.init(test_path(), null, marker.identity());
    defer wal.deinit();

    try testing.expectEqual(@as(u64, 2), wal.op);
    try testing.expect(!wal.disabled);
}

/// The id every sample dispatch names.
const sample_id: u128 = 0x0123456789abcdef0123456789abcdef;
const sample_id_size = pd.dispatch_args_id_size;

/// One dispatch: its args are `sample_id`, then `body`.
fn sample_dispatch(name: []const u8, body: []const u8) struct { data: [256]u8, len: usize } {
    var buf: [256]u8 = undefined;
    var pos: usize = 0;
    buf[pos] = @intCast(name.len);
    pos += 1;
    stdx.copy_disjoint(.exact, u8, buf[pos..][0..name.len], name);
    pos += name.len;
    std.mem.writeInt(u16, buf[pos..][0..2], @intCast(sample_id_size + body.len), .big);
    pos += 2;
    std.mem.writeInt(u128, buf[pos..][0..sample_id_size], sample_id, .little);
    pos += sample_id_size;
    if (body.len > 0) {
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..body.len], body);
        pos += body.len;
    }
    return .{ .data = buf, .len = pos };
}

test "WAL dispatch entry: writes + dispatches" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const dispatch = sample_dispatch("charge_payment", "test_args_123");
    var scratch: [4096]u8 = undefined;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            2000,
            writes.data[0..writes.len],
            1,
            dispatch.data[0..dispatch.len],
            1,
            &scratch,
        );
        try testing.expectEqual(@as(u64, 2), wal.op);
    }

    // Recover and verify dispatch section is preserved in the hash chain.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 2), wal.op);
    }
}

test "WAL dispatch recovery builds pending index" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const dispatch = sample_dispatch("process_image", "img_data");
    var scratch: [4096]u8 = undefined;

    // Write a dispatch entry.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            3000,
            writes.data[0..writes.len],
            1,
            dispatch.data[0..dispatch.len],
            1,
            &scratch,
        );
        // op=1 was the dispatch entry.
        try testing.expectEqual(@as(u64, 2), wal.op);
    }

    // Recover with pending index — should find the dispatch.
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 1), pending.pending_count());
        const found = pending.find(.{ .op = 1, .index = 0 });
        try testing.expect(found != null);
        try testing.expectEqualSlices(u8, "process_image", found.?.name_slice());
        try testing.expectEqualSlices(u8, "img_data", found.?.args_slice()[sample_id_size..]);
        try testing.expectEqual(sample_id, found.?.entity_id());
        // The operation that completes it is the worker's, not the
        // operation that dispatched it.
        try testing.expectEqual(@intFromEnum(Operation.process_image), found.?.operation);
    }
}

/// Writes in the wire form, each one statement with one blob, that
/// fill `buf` exactly. Returns how many.
fn writes_filling(buf: []u8) u8 {
    const sql = "INSERT INTO t VALUES (?1)";
    const write_overhead = 2 + sql.len + 1 + 1 + 2; // sql_len, sql, param_count, tag, blob_len
    var pos: usize = 0;
    var count: u8 = 0;
    while (pos < buf.len) : (count += 1) {
        assert(buf.len - pos > write_overhead);
        const blob_len: u16 = @intCast(@min(
            std.math.maxInt(u16),
            buf.len - pos - write_overhead,
        ));
        std.mem.writeInt(u16, buf[pos..][0..2], sql.len, .big);
        pos += 2;
        stdx.copy_disjoint(.exact, u8, buf[pos..][0..sql.len], sql);
        pos += sql.len;
        buf[pos] = 1; // one param
        pos += 1;
        buf[pos] = 0x04; // blob
        pos += 1;
        std.mem.writeInt(u16, buf[pos..][0..2], blob_len, .big);
        pos += 2;
        @memset(buf[pos..][0..blob_len], count +% 0xa5);
        pos += blob_len;
    }
    assert(pos == buf.len);
    return count;
}

test "WAL: an entry of the largest body round-trips, and is over the old 256 KiB" {
    cleanup();
    defer cleanup();

    // The bound before it was derived: 256 KiB for the whole entry.
    const entry_max_before = 256 * 1024;
    const header_size = @sizeOf(wal_mod.EntryHeader);
    comptime assert(wal_mod.entry_max > entry_max_before);

    const dispatch = sample_dispatch("charge_payment", "{}");
    // The largest body, writes and a dispatch; then an entry one byte
    // over the old bound, writes only.
    const body_sizes = [_]usize{ wal_mod.body_max, entry_max_before + 1 - header_size };
    const body = try testing.allocator.alloc(u8, wal_mod.body_max);
    defer testing.allocator.free(body);

    const header_align = @alignOf(wal_mod.EntryHeader);
    const scratch = try testing.allocator.alignedAlloc(u8, header_align, wal_mod.entry_max);
    defer testing.allocator.free(scratch);

    const written = try testing.allocator.alloc(u8, wal_mod.entry_max * body_sizes.len);
    defer testing.allocator.free(written);

    var written_len: usize = 0;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        for (body_sizes, 0..) |body_size, index| {
            const dispatches = if (index == 0) dispatch.data[0..dispatch.len] else "";
            const writes_size = body_size - dispatches.len;
            const write_count = writes_filling(body[0..writes_size]);
            wt.append_writes(
                &wal,
                &marker,
                .create_order,
                4000 + @as(i64, @intCast(index)),
                body[0..writes_size],
                write_count,
                dispatches,
                @intFromBool(dispatches.len > 0),
                scratch,
            );
            const entry_len = header_size + body_size;
            const hdr: *const wal_mod.EntryHeader = @ptrCast(@alignCast(scratch.ptr));
            try testing.expectEqual(entry_len, hdr.entry_len);
            try testing.expect(entry_len > entry_max_before);
            stdx.copy_disjoint(
                .exact,
                u8,
                written[written_len..][0..entry_len],
                scratch[0..entry_len],
            );
            written_len += entry_len;
        }
        try testing.expectEqual(wal_mod.entry_max, header_size + body_sizes[0]);
        try testing.expectEqual(@as(u64, 3), wal.op);
    }

    // The next start reads both whole: neither is taken for a cut tail.
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 3), wal.op);
        try testing.expectEqual(@as(u8, 1), pending.pending_count());
        const found = pending.find(.{ .op = 1, .index = 0 });
        try testing.expect(found != null);
        try testing.expectEqualSlices(u8, "charge_payment", found.?.name_slice());
    }

    // The file holds the entries byte for byte, after the root.
    const file = try std.fs.cwd().openFile(test_path(), .{});
    defer file.close();

    const root_size = @sizeOf(Wal.RootEntry);
    try testing.expectEqual(root_size + written_len, try file.getEndPos());
    const read_back = try testing.allocator.alloc(u8, written_len);
    defer testing.allocator.free(read_back);

    try testing.expectEqual(written_len, try file.preadAll(read_back, root_size));
    try testing.expectEqualSlices(u8, written[0..written_len], read_back);
}

test "WAL dispatch recovery skips a dispatch that names no worker" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    var scratch: [4096]u8 = undefined;

    // A server refuses these before they are logged. A log can still
    // hold one: written by another project's server, or before a
    // worker was removed from this one.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        inline for (.{ "create_product", "no_such_worker", "charge_payment" }) |name| {
            const dispatch = sample_dispatch(name, "");
            wt.append_writes(
                &wal,
                &marker,
                .create_order,
                3000,
                writes.data[0..writes.len],
                1,
                dispatch.data[0..dispatch.len],
                1,
                &scratch,
            );
        }
    }

    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 1), pending.pending_count());
        const found = pending.find(.{ .op = 3, .index = 0 }).?;
        try testing.expectEqualSlices(u8, "charge_payment", found.name_slice());
    }
}

test "WAL completion resolves dispatch in pending index" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const dispatch = sample_dispatch("charge_payment", "pay_args");
    var scratch: [4096]u8 = undefined;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        // Op 1: dispatch entry.
        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            4000,
            writes.data[0..writes.len],
            1,
            dispatch.data[0..dispatch.len],
            1,
            &scratch,
        );

        // Op 2: completion entry referencing dispatch at op 1.
        wt.append_completion(
            &wal,
            &marker,
            .charge_payment,
            4001,
            writes.data[0..writes.len],
            1,
            "",
            0,
            .{ .op = 1, .index = 0 },
            .completion,
            &scratch,
        );
        try testing.expectEqual(@as(u64, 3), wal.op);
    }

    // Recover — dispatch should be resolved, pending index empty.
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 0), pending.pending_count());
        try testing.expect(pending.find(.{ .op = 1, .index = 0 }) == null);
    }
}

test "WAL dead-dispatch resolves dispatch in pending index" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const dispatch = sample_dispatch("slow_worker", "");
    var scratch: [4096]u8 = undefined;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        // Op 1: dispatch entry.
        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            5000,
            writes.data[0..writes.len],
            1,
            dispatch.data[0..dispatch.len],
            1,
            &scratch,
        );

        // Op 2: dead-dispatch entry referencing dispatch at op 1.
        wt.append_dead_dispatch(&wal, .slow_worker, 5100, .{ .op = 1, .index = 0 });
        try testing.expectEqual(@as(u64, 3), wal.op);
    }

    // Recover — dispatch should be resolved dead, pending index empty.
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 0), pending.pending_count());
    }
}

test "WAL mixed entries: dispatch + complete + dispatch stays pending" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const d1 = sample_dispatch("worker_a", "a1");
    const d2 = sample_dispatch("worker_b", "b1");
    var scratch: [4096]u8 = undefined;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        // Op 1: first dispatch.
        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            6000,
            writes.data[0..writes.len],
            1,
            d1.data[0..d1.len],
            1,
            &scratch,
        );

        // Op 2: second dispatch.
        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            6001,
            writes.data[0..writes.len],
            1,
            d2.data[0..d2.len],
            1,
            &scratch,
        );

        // Op 3: complete first dispatch.
        wt.append_completion(
            &wal,
            &marker,
            .worker_a,
            6002,
            writes.data[0..writes.len],
            1,
            "",
            0,
            .{ .op = 1, .index = 0 },
            .completion,
            &scratch,
        );
    }

    // Recover — only the second dispatch should be pending.
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 1), pending.pending_count());
        try testing.expect(pending.find(.{ .op = 1, .index = 0 }) == null); // resolved
        const found = pending.find(.{ .op = 2, .index = 0 });
        try testing.expect(found != null);
        try testing.expectEqualSlices(u8, "worker_b", found.?.name_slice());
        try testing.expectEqual(@as(u16, 300), found.?.operation);
    }
}

/// Two dispatch sections, one after the other, as one handler's entry
/// carries them.
fn sample_dispatch_pair(
    first: []const u8,
    second: []const u8,
) struct { data: [512]u8, len: usize } {
    const a = sample_dispatch(first, "first");
    const b = sample_dispatch(second, "second");
    var buf: [512]u8 = undefined;
    stdx.copy_disjoint(.exact, u8, buf[0..a.len], a.data[0..a.len]);
    stdx.copy_disjoint(.exact, u8, buf[a.len..][0..b.len], b.data[0..b.len]);
    return .{ .data = buf, .len = a.len + b.len };
}

test "WAL: the dispatches of one entry are recovered and resolved one by one" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const pair = sample_dispatch_pair("charge_payment", "process_image");
    var scratch: [4096]u8 = undefined;

    // Op 1 dispatches two workers.
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            7000,
            writes.data[0..writes.len],
            1,
            pair.data[0..pair.len],
            2,
            &scratch,
        );
    }
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 2), pending.pending_count());
        const first = pending.find(.{ .op = 1, .index = 0 }).?;
        const second = pending.find(.{ .op = 1, .index = 1 }).?;
        try testing.expectEqualSlices(u8, "charge_payment", first.name_slice());
        try testing.expectEqualSlices(u8, "first", first.args_slice()[sample_id_size..]);
        try testing.expectEqualSlices(u8, "process_image", second.name_slice());
        try testing.expectEqualSlices(u8, "second", second.args_slice()[sample_id_size..]);

        // The second one completes. The first is still owed.
        wt.append_completion(
            &wal,
            &marker,
            .process_image,
            7001,
            writes.data[0..writes.len],
            1,
            "",
            0,
            .{ .op = 1, .index = 1 },
            .completion,
            &scratch,
        );
    }
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 1), pending.pending_count());
        try testing.expect(pending.find(.{ .op = 1, .index = 1 }) == null);
        const first = pending.find(.{ .op = 1, .index = 0 }).?;
        try testing.expectEqualSlices(u8, "charge_payment", first.name_slice());

        // The first one is given up on.
        wt.append_dead_dispatch(&wal, .charge_payment, 7002, .{ .op = 1, .index = 0 });
    }
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 0), pending.pending_count());
    }
}

test "WAL: a dispatch made by a completion is recovered" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    const dispatch = sample_dispatch("charge_payment", "pay");
    const pair = sample_dispatch_pair("process_image", "worker_a");
    var scratch: [4096]u8 = undefined;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        // Op 1 dispatches a worker.
        wt.append_writes(
            &wal,
            &marker,
            .create_order,
            8000,
            writes.data[0..writes.len],
            1,
            dispatch.data[0..dispatch.len],
            1,
            &scratch,
        );
        // Op 2 completes it, and its handler dispatches two more.
        wt.append_completion(
            &wal,
            &marker,
            .charge_payment,
            8001,
            writes.data[0..writes.len],
            1,
            pair.data[0..pair.len],
            2,
            .{ .op = 1, .index = 0 },
            .completion,
            &scratch,
        );
    }
    {
        var pending = Wal.PendingIndex{};
        var wal = try Wal.init(test_path(), &pending, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u8, 2), pending.pending_count());
        try testing.expect(pending.find(.{ .op = 1, .index = 0 }) == null);
        const first = pending.find(.{ .op = 2, .index = 0 }).?;
        const second = pending.find(.{ .op = 2, .index = 1 }).?;
        try testing.expectEqualSlices(u8, "process_image", first.name_slice());
        try testing.expectEqual(@intFromEnum(Operation.process_image), first.operation);
        try testing.expectEqualSlices(u8, "worker_a", second.name_slice());
        try testing.expectEqual(@as(i64, 8001), second.dispatched_at);
    }
}

test "WAL: an entry whose reserved bytes are not zero ends the log" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    var scratch: [4096]u8 = undefined;
    var second_offset: u64 = 0;

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            9000,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        second_offset = @intCast((try std.posix.fstat(wal.fd)).size);
        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            9001,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        try testing.expectEqual(@as(u64, 3), wal.op);
    }

    // Set one reserved byte of the second entry and give the entry a
    // checksum that matches: not damage, but a header this version did
    // not write and cannot read.
    {
        const file = try std.fs.cwd().openFileZ(test_path(), .{ .mode = .read_write });
        defer file.close();

        var entry: [4096]u8 align(@alignOf(wal_mod.EntryHeader)) = undefined;
        const size = try file.pread(&entry, second_offset);
        const hdr: *wal_mod.EntryHeader = @ptrCast(&entry);
        try testing.expectEqual(@as(usize, hdr.entry_len), size);
        try testing.expect(hdr.valid_checksum(entry[0..size]));

        hdr.reserved[hdr.reserved.len - 1] = 1;
        try testing.expect(!hdr.valid_checksum(entry[0..size]));
        const checksum_offset = @offsetOf(wal_mod.EntryHeader, "checksum") + @sizeOf(u128);
        hdr.checksum = checksum(entry[checksum_offset..size]);
        try testing.expect(hdr.valid_checksum(entry[0..size]));
        try file.pwriteAll(entry[0..size], second_offset);
    }

    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 2), wal.op);
    }
}

/// Change one header byte of the entry at `offset` and give the entry
/// a checksum that matches: not damage, but an entry this version did
/// not write.
fn entry_rewrite(offset: u64, field_offset: usize, value: u8) !void {
    const file = try std.fs.cwd().openFileZ(test_path(), .{ .mode = .read_write });
    defer file.close();

    var entry: [4096]u8 align(@alignOf(wal_mod.EntryHeader)) = undefined;
    const size = try file.pread(&entry, offset);
    const hdr: *wal_mod.EntryHeader = @ptrCast(&entry);
    assert(hdr.entry_len <= size);
    const bytes = entry[0..hdr.entry_len];
    assert(hdr.valid_checksum(bytes));

    assert(bytes[field_offset] != value);
    bytes[field_offset] = value;
    const checksum_offset = @offsetOf(wal_mod.EntryHeader, "checksum") + @sizeOf(u128);
    hdr.checksum = checksum(bytes[checksum_offset..]);
    assert(hdr.valid_checksum(bytes));
    try file.pwriteAll(bytes, offset);
}

test "WAL: a log in another format version is refused, not misread" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    var scratch: [4096]u8 = undefined;
    var second_offset: u64 = 0;
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            9100,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
        second_offset = @intCast((try std.posix.fstat(wal.fd)).size);
        wt.append_writes(
            &wal,
            &marker,
            .create_product,
            9101,
            writes.data[0..writes.len],
            1,
            "",
            0,
            &scratch,
        );
    }
    const version_offset = @offsetOf(wal_mod.EntryHeader, "version");

    // An entry of another version after this version's root: the log
    // ends before it.
    try entry_rewrite(second_offset, version_offset, wal_mod.format_version + 1);
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 2), wal.op);
    }

    // A root of another version: the whole file is another version's.
    try entry_rewrite(0, version_offset, wal_mod.format_version + 1);
    const size_before = (try std.fs.cwd().statFile(test_path())).size;
    try testing.expectError(
        error.LogVersionUnsupported,
        Wal.init(test_path(), null, marker.identity()),
    );
    try testing.expectEqual(size_before, (try std.fs.cwd().statFile(test_path())).size);
}

test "WAL: an entry says the migration of its tables, from format version 6 on" {
    cleanup();
    defer cleanup();

    const writes = sample_writes();
    var scratch: [4096]u8 = undefined;
    var offsets: [2]u64 = undefined;
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u32, 0), wal.migration);
        wal.migration = 3;
        for (&offsets) |*offset| {
            offset.* = @intCast((try std.posix.fstat(wal.fd)).size);
            const written = writes.data[0..writes.len];
            wt.append_writes(&wal, &marker, .create_product, 9200, written, 1, "", 0, &scratch);
        }
    }
    const file = try std.fs.cwd().openFileZ(test_path(), .{});
    defer file.close();

    // The root is written before the migrations are applied.
    for ([_]u64{ 0, offsets[0], offsets[1] }, [_]u32{ 0, 3, 3 }) |offset, migration| {
        var hdr: wal_mod.EntryHeader = undefined;
        const size = try file.preadAll(std.mem.asBytes(&hdr), offset);
        try testing.expectEqual(@as(usize, @sizeOf(wal_mod.EntryHeader)), size);
        try testing.expectEqual(migration, hdr.migration);
    }
    {
        var wal = try Wal.init(test_path(), null, marker.identity());
        defer wal.deinit();

        try testing.expectEqual(@as(u64, 3), wal.op);
    }

    // No server of version 5 wrote these bytes: they were zero.
    const version_offset = @offsetOf(wal_mod.EntryHeader, "version");
    try entry_rewrite(offsets[1], version_offset, wal_mod.format_version_migration - 1);
    var wal = try Wal.init(test_path(), null, marker.identity());
    defer wal.deinit();

    try testing.expectEqual(@as(u64, 2), wal.op);
}

test "skip_writes_section: a parameter that runs past the body is refused" {
    // One write: [sql_len: u16 BE][sql][param_count][params]. Each
    // parameter cut short used to give back a position past the body.
    const integer: u8 = 0x01;
    const text: u8 = 0x03;
    const integer_cut = [_]u8{ 0, 1, 'x', 1, integer, 1, 2, 3 };
    try testing.expect(Wal.skip_writes_section(&integer_cut, 1) == null);
    const text_cut = [_]u8{ 0, 1, 'x', 1, text, 0, 9, 'a', 'b' };
    try testing.expect(Wal.skip_writes_section(&text_cut, 1) == null);
    // Whole, the write is read to its end.
    const whole = [_]u8{ 0, 1, 'x', 1, text, 0, 2, 'a', 'b' };
    try testing.expectEqual(@as(?usize, whole.len), Wal.skip_writes_section(&whole, 1));
}
