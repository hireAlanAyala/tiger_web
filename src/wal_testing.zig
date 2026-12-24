//! For tests, fuzzers and benchmarks that write a log without a
//! database: the marker row the database would hold, kept in memory,
//! and appends that go through the same order a server's do
//! (`Wal.commit_prepared`).

const std = @import("std");
const assert = std.debug.assert;
const wal_mod = @import("framework/wal.zig");
const pd = @import("framework/pending_dispatch.zig");
const revocations = @import("framework/revocations.zig");
const checksum = @import("framework/checksum.zig").checksum;

/// Any value but zero: these logs belong to no database.
pub const lineage: u128 = 0x7469676572_5f776562_5f74657374;

/// Stands where the database stands for a log: it holds the marker and
/// is always inside a transaction that commits.
pub const Marker = struct {
    op: u64 = 0,
    checksum: u128 = 0,

    pub fn in_transaction(_: *const Marker) bool {
        return true;
    }

    pub fn log_marker_advance(marker: *Marker, op: u64, op_checksum: u128) bool {
        assert(op > marker.op);
        marker.op = op;
        marker.checksum = op_checksum;
        return true;
    }

    /// What a start is told about the log.
    pub fn identity(marker: *const Marker) wal_mod.Identity {
        return .{
            .lineage = lineage,
            .marker_op = marker.op,
            .marker_checksum = marker.checksum,
        };
    }
};

/// A mutation's entry, committed.
pub fn append_writes(
    wal: anytype,
    marker: *Marker,
    operation: anytype,
    timestamp: i64,
    writes_data: []const u8,
    write_count: u8,
    dispatches_data: []const u8,
    dispatch_count: u8,
    buf: []u8,
) void {
    wal.prepare_writes(
        operation,
        timestamp,
        writes_data,
        write_count,
        dispatches_data,
        dispatch_count,
        null,
        buf,
    );
    const written = wal.commit_prepared(marker, buf);
    assert(written == .written);
    wal.transaction_committed();
}

/// A mutation's entry that revokes a user's sessions, committed: its
/// writes and the revocation (`EntryHeader.revoke`).
pub fn append_writes_revoke(
    wal: anytype,
    marker: *Marker,
    operation: anytype,
    timestamp: i64,
    writes_data: []const u8,
    write_count: u8,
    revoke: revocations.Cutoff,
    buf: []u8,
) void {
    wal.prepare_writes(operation, timestamp, writes_data, write_count, "", 0, revoke, buf);
    const written = wal.commit_prepared(marker, buf);
    assert(written == .written);
    wal.transaction_committed();
}

/// The entry of the operation a worker's run named, committed.
pub fn append_completion(
    wal: anytype,
    marker: *Marker,
    operation: anytype,
    timestamp: i64,
    writes_data: []const u8,
    write_count: u8,
    dispatches_data: []const u8,
    dispatch_count: u8,
    completes: pd.DispatchId,
    flags: wal_mod.EntryFlags,
    buf: []u8,
) void {
    assert(flags.in_transaction());
    wal.prepare_completion(
        operation,
        timestamp,
        writes_data,
        write_count,
        dispatches_data,
        dispatch_count,
        completes,
        flags,
        null,
        buf,
    );
    const written = wal.commit_prepared(marker, buf);
    assert(written == .written);
    wal.transaction_committed();
}

/// What `log_rewrite` changes.
pub const Rewrite = struct {
    /// Every entry's format version, the root's among them.
    version: ?u8 = null,
    /// The kind of the entry at `op`, as the number on disk.
    kind: ?struct { op: u64, flags: u8 } = null,
};

/// Change the log at `path` as `rewrite` says, and give every entry a
/// checksum and a parent that match: not damage, but a log another
/// server wrote (a server of another version, or one with a fault).
/// The marker follows its entry's new checksum, as the database of
/// that server would hold it. Entries of at most 4 KiB, all whole.
pub fn log_rewrite(path: [:0]const u8, marker: *Marker, rewrite: Rewrite) !void {
    const file = try std.fs.cwd().openFileZ(path, .{ .mode = .read_write });
    defer file.close();

    const size = (try file.stat()).size;
    var entry: [4096]u8 align(@alignOf(wal_mod.EntryHeader)) = undefined;
    var offset: u64 = 0;
    var parent: u128 = 0;
    var kind_done = rewrite.kind == null;
    while (offset < size) {
        const read = try file.preadAll(&entry, offset);
        const hdr: *wal_mod.EntryHeader = @ptrCast(&entry);
        assert(hdr.entry_len <= read);
        const bytes = entry[0..hdr.entry_len];
        assert(hdr.valid_checksum(bytes));

        // Read and written as bytes: the kinds written may be none of
        // `EntryFlags`.
        if (hdr.op > 0) hdr.parent = parent;
        if (rewrite.version) |version| bytes[@offsetOf(wal_mod.EntryHeader, "version")] = version;
        if (rewrite.kind) |kind| {
            if (kind.op == hdr.op) {
                assert(kind.op > 0);
                bytes[@offsetOf(wal_mod.EntryHeader, "entry_flags")] = kind.flags;
                kind_done = true;
            }
        }
        const checksum_offset = @offsetOf(wal_mod.EntryHeader, "checksum") + @sizeOf(u128);
        hdr.checksum = checksum(bytes[checksum_offset..]);
        assert(hdr.valid_checksum(bytes));
        if (hdr.op == marker.op and marker.op > 0) marker.checksum = hdr.checksum;
        try file.pwriteAll(bytes, offset);

        parent = hdr.checksum;
        offset += hdr.entry_len;
    }
    assert(offset == size);
    assert(kind_done);
}

/// Remove a log and the files set aside from it.
pub fn remove(path: [:0]const u8) void {
    std.posix.unlink(path) catch {};
    const directory = std.fs.path.dirname(path) orelse ".";
    const name = std.fs.path.basename(path);
    var dir = std.fs.cwd().openDir(directory, .{ .iterate = true }) catch return;
    defer dir.close();

    var entries = dir.iterate();
    while (entries.next() catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, name)) continue;
        if (!std.mem.startsWith(u8, entry.name[name.len..], wal_mod.aside_suffix)) continue;
        dir.deleteFile(entry.name) catch {};
    }
}

/// An entry of kind 2 (`dead_dispatch`), which no server of this
/// version writes (`wal.DispatchEnd`): a log a server of version 4
/// left, to be read. Appended as `append_dispatch_end` would, outside
/// any transaction, in the chain of `wal`.
pub fn append_dead_dispatch(
    wal: anytype,
    operation: @TypeOf(wal.*).EntryOperation,
    timestamp: i64,
    completes: pd.DispatchId,
) void {
    assert(completes.valid());
    assert(completes.op < wal.op);
    assert(!wal.disabled);
    var hdr = wal_mod.EntryHeader{
        .entry_len = @sizeOf(wal_mod.EntryHeader),
        .checksum = 0,
        .parent = wal.parent,
        .op = wal.op,
        .timestamp = timestamp,
        .completes_op = completes.op,
        .completes_index = completes.index,
        .operation = @intFromEnum(operation),
        .write_count = 0,
        .dispatch_count = 0,
        .entry_flags = .dead_dispatch,
    };
    const bytes = std.mem.asBytes(&hdr);
    const checksum_offset = @offsetOf(wal_mod.EntryHeader, "checksum") + @sizeOf(u128);
    hdr.checksum = checksum(bytes[checksum_offset..]);
    assert(hdr.valid_checksum(bytes));
    var written: usize = 0;
    while (written < bytes.len) {
        written += std.posix.write(wal.fd, bytes[written..]) catch unreachable;
    }
    wal.parent = hdr.checksum;
    wal.op += 1;
}
