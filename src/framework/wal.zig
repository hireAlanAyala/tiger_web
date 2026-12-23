//! Write-ahead log — append-only event log of committed mutations.
//!
//! **One role: durable event log.** Each entry records one mutation's
//! effects — SQL writes plus any worker dispatches it declared — along
//! with the kind of event (`EntryFlags`). Replay
//! re-executes the SQL; no handlers or sidecar needed.
//!
//! Do **not** think of this module as "a WAL plus a dispatch queue" —
//! it is a log. The pending-dispatch queue is a derived in-memory index
//! (framework/pending_dispatch.zig) built by filtering this log on
//! recovery. Separating the log (source of truth) from the queue
//! (derived state) is deliberate; an earlier framing that called the
//! WAL a "dispatch queue" conflated the two and hid when dispatches
//! become durable (at log append) versus observable (at index rebuild).
//!
//! Entry kinds (entry_flags):
//!   - normal             — mutation: SQL writes + optional dispatches
//!   - completion         — the operation a worker's run named committed:
//!                          its SQL writes, the dispatches it made, and
//!                          which dispatch it ends (completes_op,
//!                          completes_index)
//!   - dead_dispatch      — neither the named operation nor the worker's
//!                          failure operation committed. Read in logs of
//!                          format 4; no longer written (held instead,
//!                          `docs/internal/lifecycles.md`)
//!   - run_named_none     — the run returned having named no operation
//!   - completion_failure — the worker's failure operation committed: as
//!                          `completion`, for the failure operation
//!   - run_ended          — how a run ended (named, or failed), so that a
//!                          restart submits what it came to; it resolves
//!                          nothing (`RunEnded`)
//! Every dispatch is resolved by exactly one entry of kinds 1 to 4.
//!
//! A dispatch is known by the entry that recorded it and its place
//! among that entry's dispatches: (op, index). One handler can dispatch
//! several workers, and they share an entry.
//!
//! The first entry is the root: op 0, and its body is the lineage.
//!
//! Entry header: 80 bytes (extern struct, no padding).
//!   [u128 checksum]       Aegis128L over everything after checksum
//!   [u128 parent]         previous entry's checksum (hash chain)
//!   [u64 op]              sequential counter
//!   [i64 timestamp]       seconds since the epoch: the operation's time
//!                         (`PipelineSlot.now_ms`), or the server's clock
//!                         for a dispatch's end it records itself
//!   [u64 completes_op]    dispatch op this entry resolves (0 = none)
//!   [u32 entry_len]       total bytes including this header
//!   [u16 operation]       Operation enum value
//!   [u8 write_count]      number of SQL write statements
//!   [u8 dispatch_count]   number of worker dispatch entries
//!   [u8 entry_flags]      `EntryFlags`: 0 to 5; 0 to 4 in a version-4 entry,
//!                         0 to 2 in a version-3
//!   [u8 completes_index]  with completes_op: which of that entry's dispatches
//!   [u8 version]          the format version the entry was written in
//!   [u8 revoke]           1: the body ends with a revocation; else 0
//!   [12 bytes reserved]   zero
//!
//! Body: variable-size, sections in order.
//!   [writes...]           write_count × { u16 sql_len, sql, u8 param_count, params }
//!   [dispatches...]       dispatch_count × { u8 name_len, name, u16 args_len, args }
//!   [revocation]          with `revoke`: { u128 user LE, i64 before_ms LE }
//!                         (`revocations.record_size`, 24): the cutoff the
//!                         handle's transaction wrote to `tiger_web_revoked`
//! A `run_ended` entry's body is its own (`RunEnded`), and no writes or
//! dispatches.
//!
//! Design decisions:
//!
//! **SQL writes, not handler inputs.** The original WAL stored Messages
//! (operation + id + typed body). Replay re-executed handlers. This
//! required the sidecar to serialize typed bodies — bringing per-type
//! serde back into the protocol. SQL-write WAL eliminates the body
//! format question: replay re-executes SQL, no handlers needed.
//!
//! **Two kinds of consumers, one log.** Two independent views read
//! these entries, but they share the file:
//!   - `replay.zig`     — diagnostic: inspect what actually committed.
//!   - `PendingIndex`   — operational: rebuild the in-flight dispatch
//!                        set at startup by filtering dispatch and
//!                        completion entries.
//! SQLite is the authority for *data*; the WAL is the authority for
//! *dispatch lifecycle observability*. Neither role makes the WAL
//! a queue — the queue is reconstructed, not stored.
//!
//! **A sync for a worker's entries only.** An entry that dispatches or
//! resolves a dispatch in its transaction is synced before its COMMIT
//! (`commit_prepared`), and the runs' ends (3, 5) once a tick
//! (`ends_sync`); every other entry reaches the disk with the next sync
//! or the kernel's writeback, as SQLite's commits do with its
//! checkpoints. After a machine failure the file keeps its bytes up to
//! a point at or past its last sync (`size_synced`). A process that
//! dies loses nothing. See docs/internal/decision-wal-dispatch-crash.md,
//! "Decision: exactly once through a machine failure".
//!
//! **Why not input replay?** TigerBeetle stores inputs because replay
//! IS the replication protocol. We don't replicate. SQLite handles
//! crash recovery. This log is for replay/debug and dispatch recovery.
//!
//! **The order of a transaction:** its SQL; for an entry that
//! dispatches or completes a worker, the marker (`Identity`), in the
//! same transaction; the entry, written here; COMMIT. So an entry can
//! be in the log while its transaction is not in the database (the
//! process died before COMMIT), and the marker is what tells: it names
//! the last worker entry whose transaction committed. The next start
//! reads the log against it before the server accepts work (`recover`):
//! a worker runs only for a dispatch the database holds, and counts as
//! done only when the database holds its completion. Entries that
//! touch no worker do not move the marker and cost the database
//! nothing.
//!
//! **One history.** The database and the log are given the same
//! `lineage` when they begin, in the database's row and in the log's
//! root entry. A start on two files that do not share it is refused.

const std = @import("std");
const builtin = @import("builtin");
const stdx = @import("stdx");
const assert = std.debug.assert;
const cs = @import("checksum.zig");
const pd = @import("pending_dispatch.zig");
const protocol = @import("protocol.zig");
const constants = @import("constants.zig");
const revocations = @import("revocations.zig");

const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.wal));

/// Make what was written to `fd` durable: TigerBeetle's `fs_sync`
/// (`io/darwin.zig`). Darwin's `fsync` does not flush past the
/// drive's cache, and `F_FULLFSYNC` does. Where the file system does
/// not take `F_FULLFSYNC` (some external and network ones) it falls
/// back to `fsync`, as TigerBeetle and SQLite (`full_fsync`) both do:
/// such a drive keeps what its cache keeps, which is a limit of the
/// guarantee, not a failure of the sync
/// (`decision-wal-dispatch-crash.md`, "Machine failure"). Linux's
/// `fsync` reaches the drive, its cache flushed where the drive says
/// it has one.
pub fn fs_sync(fd: std.posix.fd_t) !void {
    if (comptime builtin.target.os.tag.isDarwin()) {
        _ = std.posix.fcntl(fd, std.posix.F.FULLFSYNC, 1) catch return fsync(fd);
        return;
    }
    try fsync(fd);
}

/// `std.posix.fsync`, but a file that takes no sync is an error, not
/// unreachable: a special file or some FUSE file system answers
/// EINVAL, and what was written to it is not durable, as after a
/// sync that failed. The log is then off (`Wal.sync`), or the start
/// refuses it (`init`); neither is a reason to crash.
fn fsync(fd: std.posix.fd_t) !void {
    switch (std.posix.errno(std.posix.system.fsync(fd))) {
        .SUCCESS => {},
        .BADF => unreachable,
        .INVAL, .ROFS => return error.SyncUnsupported,
        .IO => return error.InputOutput,
        .NOSPC => return error.NoSpaceLeft,
        .DQUOT => return error.DiskQuota,
        else => |err| return stdx.unexpected_errno("fsync", err),
    }
}

/// The most bytes of an entry's body: what one handle wrote and
/// dispatched, a sidecar's or a native handler's, and nothing else.
///
/// Why `frame_max`: a sidecar's writes and dispatches are logged as
/// the bytes its RESULT frame carried. `WriteView.execute_raw` records
/// each write in its wire form (`[sql_len u16][sql][param_count u8]
/// [params]`, nothing added), and the dispatches are copied as they
/// came, without their count byte. A RESULT is at most
/// `protocol.frame_max` bytes: the shared-memory slot that holds it,
/// where `shm_bus` refuses a longer one. At least 14 bytes of every
/// RESULT are not logged (tag, request id, flag, status length,
/// session action, write count), and the dispatch count, which the
/// server's parser requires, makes 15: the bound has 15 to spare. They
/// are not subtracted: one bound for the frame and the entry body is
/// simpler to check than a figure that follows the RESULT's layout.
/// A revocation's record (24 bytes) is logged for a RESULT whose
/// session byte names a user (16 bytes, not logged as such): such a
/// RESULT has 31 bytes not logged, so its body fits the bound too.
/// The operation submitted for a worker's run answers with a RESULT of
/// the same layout. An entry that ends a dispatch outside a transaction
/// (`run_named_none`) has no body, the root entry 16 bytes, and an
/// entry that says how a run ended (`run_ended`) at most
/// `RunEnded.size_max`, 4,134.
///
/// A native handler is held to the same bound: its writes, as they
/// are recorded (`WriteView.writes_size_max`, this size), and its
/// dispatches together; a handle over it fails its request before
/// anything is logged (`native_handle_refused` in `server.zig`).
///
/// What a body over it gets: the server stops. Entries are made only
/// from handles within the budget, so a longer one is a bug, and
/// `entry_prepare` asserts it fits the buffer (`wal_scratch`, of
/// `entry_max`). Checked again where entries are read (`entry_read`,
/// `replay.zig`): a length over `entry_max` is not an entry. The
/// statements about it are asserted in `protocol.zig`.
pub const body_max = protocol.frame_max;

/// The most bytes of an entry: its header and the largest body,
/// 80 + 262,144 = 262,224. It sizes the server's scratch buffer and
/// every reader's. Nothing on disk records it: a larger bound reads
/// every entry a smaller one wrote.
pub const entry_max = @sizeOf(EntryHeader) + body_max;

/// The kind of an entry. Every kind but `normal` and `run_ended`
/// resolves the dispatch `completes_op`, `completes_index` names: the
/// log says which way each dispatch ended, explicitly. `completion` and
/// `completion_failure` are written in the transaction of the
/// operation's writes (`prepare_completion`) and move the marker;
/// `run_named_none` and `run_ended` belong to no transaction
/// (`append_dispatch_end`, `append_run_ended`), and `dead_dispatch` is
/// read, and no longer written.
pub const EntryFlags = enum(u8) {
    /// A mutation: writes only, or writes and dispatches.
    normal = 0,
    /// The operation a worker's run named committed.
    completion = 1,
    /// Neither the named operation nor the failure operation committed.
    dead_dispatch = 2,
    /// The run returned having named no operation.
    run_named_none = 3,
    /// The worker's failure operation committed.
    completion_failure = 4,
    /// How the run of the dispatch named ended: it named an operation,
    /// or it failed (`RunEnded`). Resolves nothing: the dispatch waits
    /// for the operation submitted for that end, and a restart submits
    /// it again with the end recorded, not `no_answer`.
    run_ended = 5,

    /// Written in the transaction of an operation's writes.
    pub fn in_transaction(flags: EntryFlags) bool {
        return flags == .completion or flags == .completion_failure;
    }
};

/// The kinds `append_dispatch_end` writes: a dispatch resolved outside
/// any transaction. `dead_dispatch` is not one: no server of this
/// version writes it (a failure operation that does not commit is held,
/// `PendingDispatch.held`), so the type cannot say it.
pub const DispatchEnd = enum(u8) {
    run_named_none = @intFromEnum(EntryFlags.run_named_none),

    pub fn flags(end: DispatchEnd) EntryFlags {
        return @enumFromInt(@intFromEnum(end));
    }
};

/// The body of a `run_ended` entry: how a run ended, written when its
/// end is set (`Workers.run_end`, `recovered_end`, and its named
/// operation failing for good), so that a restart submits what the run
/// came to and not `no_answer`. Little-endian, as a handle_render
/// CALL's id is:
///
///   [u8 end]            1 named, 2 failed
///   [u128 reference]    the run's reference, so records after a restart join up
///   named:  [u16 operation][u128 id][u16 data_len][data]
///   failed: [u8 WorkerEnded]
///           with operation_failed: [u16 operation][u128 id][u16 data_len][data]
///
/// A lost one degrades to `no_answer` at the next start; it never makes
/// a second record.
pub const RunEnded = struct {
    reference: u128,
    end: pd.PendingDispatch.End,
    /// The named operation's data, or empty.
    data: []const u8,

    const end_named: u8 = 1;
    const end_failed: u8 = 2;
    const named_size = 2 + 16 + 2;

    /// The most bytes of the body: a failure that keeps what it named,
    /// at the most data.
    pub const size_max = 1 + 16 + 1 + named_size + constants.worker_result_max;

    comptime {
        assert(size_max == 4_134);
    }

    /// Write the body into `buf`, and return its length.
    pub fn write(run_ended: RunEnded, buf: []u8) usize {
        assert(buf.len >= size_max);
        assert(run_ended.reference != 0);
        assert(pd.PendingDispatch.end_valid(run_ended.end, run_ended.data));
        var pos: usize = 0;
        buf[pos] = if (run_ended.end == .named) end_named else end_failed;
        pos += 1;
        std.mem.writeInt(u128, buf[pos..][0..16], run_ended.reference, .little);
        pos += 16;
        const named: ?pd.PendingDispatch.Named = switch (run_ended.end) {
            .none => unreachable,
            .named => |named| named,
            .failed => |failed| named: {
                buf[pos] = @intFromEnum(failed.ended);
                pos += 1;
                break :named failed.named;
            },
        };
        if (named) |call| {
            std.mem.writeInt(u16, buf[pos..][0..2], call.operation, .little);
            std.mem.writeInt(u128, buf[pos + 2 ..][0..16], call.id, .little);
            std.mem.writeInt(u16, buf[pos + 18 ..][0..2], @intCast(run_ended.data.len), .little);
            pos += named_size;
            stdx.copy_disjoint(.exact, u8, buf[pos..][0..run_ended.data.len], run_ended.data);
            pos += run_ended.data.len;
        } else {
            assert(run_ended.data.len == 0);
        }
        assert(pos <= size_max);
        return pos;
    }

    /// The body read back, or null when it is not one: read from disk,
    /// so checked. `data` is a slice of `body`.
    pub fn read(body: []const u8) ?RunEnded {
        if (body.len < 1 + 16) return null;
        const kind = body[0];
        const reference = std.mem.readInt(u128, body[1..17], .little);
        if (reference == 0) return null;
        var pos: usize = 17;
        var ended: ?protocol.WorkerEnded = null;
        switch (kind) {
            end_named => {},
            end_failed => {
                if (body.len < pos + 1) return null;
                ended = std.meta.intToEnum(protocol.WorkerEnded, body[pos]) catch return null;
                pos += 1;
                if (ended.? != .operation_failed) {
                    if (body.len != pos) return null;
                    const end: pd.PendingDispatch.End = .{ .failed = .{ .ended = ended.? } };
                    return .{ .reference = reference, .end = end, .data = "" };
                }
            },
            else => return null,
        }
        if (body.len < pos + named_size) return null;
        const named: pd.PendingDispatch.Named = .{
            .operation = std.mem.readInt(u16, body[pos..][0..2], .little),
            .id = std.mem.readInt(u128, body[pos + 2 ..][0..16], .little),
        };
        const data_len = std.mem.readInt(u16, body[pos + 18 ..][0..2], .little);
        pos += named_size;
        if (body.len != pos + data_len) return null;
        const data = body[pos..][0..data_len];
        const end: pd.PendingDispatch.End = if (ended) |failed_ended|
            .{ .failed = .{ .ended = failed_ended, .named = named } }
        else
            .{ .named = named };
        if (!pd.PendingDispatch.end_valid(end, data)) return null;
        return .{ .reference = reference, .end = end, .data = data };
    }
};

/// The layout of an entry: this header, the two body sections, and the
/// entry kinds. It changes whenever a byte of any of them means
/// something else, a kind included: a server that read a kind it does
/// not have would resolve a dispatch wrongly, or not at all, and run a
/// worker again. Version 1 was the first to be numbered: the 80-byte
/// header with a two-byte operation. Version 2: the root entry carries
/// the lineage. Version 3: the `revoke` byte and the revocation that
/// ends a body. Version 4: kinds 3 and 4 (`run_named_none`,
/// `completion_failure`); kind 1 is the operation a run named, and
/// kind 2 a dispatch whose named and failure operations did not
/// commit, where in 3 they were a worker's completion handler and a
/// dispatch that would not complete. To recovery both do what they
/// did: resolve the dispatch named, and kind 1 adds its own
/// dispatches. Version 5: kind 5 (`run_ended`), how a run ended; kind
/// 2 is read and no longer written. A server of version 4 reads a log
/// this server appended to up to its first entry of version 5, which
/// it does not take for an entry, and sets it and all after it aside
/// (`kind_unknown` refuses a whole entry of a kind its version lacks;
/// an entry of a version it does not read is not whole to it): a
/// downgrade is not supported.
///
/// Entries are written in this version. A log is read when its root
/// and each of its entries are of a version from
/// `format_version_oldest_read` to this one (`version_read`), each
/// entry holding only the kinds of its own version
/// (`entry_kind_known`). A log a server of version 3 began keeps its
/// root, and the entries this server appends to it are of version 4:
/// one log can hold both.
///
/// A server of version 3 refuses a log this server began: it reads a
/// root of its own version only, and says `LogVersionUnsupported`. On
/// a log it began and this server appended to, it reads up to the
/// first entry of version 4, which it does not take for an entry, and
/// sets that entry and all after it aside: a downgrade on such a log
/// is not supported.
pub const format_version: u8 = 5;

/// The oldest version a log is read in: 3, the version of the logs
/// written before the entry kinds of 4 (`format_version`), which a
/// start reads as it reads its own. Their dispatches that no entry
/// resolves are ended at the start as any others.
pub const format_version_oldest_read: u8 = 3;

/// A log, or an entry, of `version` is read.
pub fn version_read(version: u8) bool {
    return version >= format_version_oldest_read and version <= format_version;
}

/// `flags`, read from disk, is an entry kind of `version`. A kind past
/// them is not skipped: a start that meets one refuses
/// (`EntryKindUnknown`).
pub fn entry_kind_known(version: u8, flags: u8) bool {
    assert(version_read(version));
    const last: EntryFlags = switch (version) {
        3 => .dead_dispatch,
        4 => .completion_failure,
        5 => .run_ended,
        else => unreachable,
    };
    return flags <= @intFromEnum(last);
}

comptime {
    assert(format_version_oldest_read <= format_version);
    // A kind added to `EntryFlags` is a kind of no version until the
    // version that writes it is named above: bump `format_version`.
    for (std.enums.values(EntryFlags)) |kind| {
        assert(entry_kind_known(format_version, @intFromEnum(kind)));
    }
    assert(!entry_kind_known(format_version, std.enums.values(EntryFlags).len));
    assert(!entry_kind_known(3, @intFromEnum(EntryFlags.run_named_none)));
    assert(!entry_kind_known(4, @intFromEnum(EntryFlags.run_ended)));
}

/// What the database says about this log (`storage.zig`,
/// `LogIdentity`), given to `init`.
pub const Identity = struct {
    /// The value this log's root entry must carry. Not zero.
    lineage: u128,
    /// The last entry that dispatched or completed a worker and whose
    /// transaction committed; 0 when there has been none.
    marker_op: u64,
    /// That entry's checksum; 0 when the log could not take the entry.
    marker_checksum: u128,
};

/// What a start found in the log and did about it.
pub const Recovery = struct {
    /// Entries kept, the root among them.
    entries: u64 = 0,
    /// Places where the numbering jumps, and how many entries those
    /// jumps leave out: entries a log that could not be written never
    /// took, or a tail that a machine failure took. Found and reported
    /// at every start.
    gaps: u32 = 0,
    gap_ops: u64 = 0,
    /// The database committed worker work whose entry is not in the
    /// log: a dispatch that will not run, or the operation that ended a
    /// dispatch, which then ends again (`no_answer`). It cannot be
    /// rebuilt: what was dispatched is only in the entry that is
    /// missing.
    marker_missing: bool = false,
    /// Entries that resolve a dispatch that no entry before them left
    /// unresolved: resolved already (I1: a dispatch is resolved once),
    /// or skipped by recovery (not a worker of this project, no room).
    resolves_unmatched: u32 = 0,
    /// Bytes moved from the end of the log to a file of their own.
    aside_bytes: u64 = 0,
    /// The first entry moved, when the tail began with a worker entry
    /// whose transaction did not commit; 0 when it was unreadable.
    aside_op: u64 = 0,
    /// Entries of the tail written back after the cut, and their
    /// bytes: what runs came to, for dispatches the kept log made and
    /// leaves unresolved (`tail_kept`). Their copies are in the set
    /// aside file too.
    tail_kept: u32 = 0,
    tail_kept_bytes: u64 = 0,
};

/// Setting a tail aside, in the order it must happen: the copy is on
/// disk under its final name before a byte of the log is given up.
/// The order is data so that tests can stop after any step, as a
/// crash would, and start again.
///
/// `log_rewrite` writes the tail's entries that are kept
/// (`Recovery.tail_kept`) at the cut, over the tail's first bytes, and
/// `log_truncate` cuts the log after them. Stopped between the two,
/// the log holds the kept entries and then what is left of the old
/// tail, which chains to nothing: the next start keeps the entries,
/// and sets the rest aside. A machine failure before `log_sync` can
/// leave the kept entries torn: the next start sets them aside too,
/// and the dispatches they were about end `no_answer`, as before this
/// step existed (never a second record).
pub const SetAsideStep = enum {
    archive_write,
    archive_sync,
    archive_rename,
    directory_sync,
    log_rewrite,
    log_truncate,
    log_sync,
};

pub const set_aside_steps = [_]SetAsideStep{
    .archive_write,
    .archive_sync,
    .archive_rename,
    .directory_sync,
    .log_rewrite,
    .log_truncate,
    .log_sync,
};

comptime {
    // The log is written over, and cut, only after the copy's bytes,
    // its name and the directory entry of that name are synced.
    const rewrite = std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .log_rewrite).?;
    const cut = std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .log_truncate).?;
    assert(rewrite < cut);
    for ([_]SetAsideStep{ .archive_write, .archive_sync, .archive_rename, .directory_sync }) |s| {
        assert(std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, s).? < rewrite);
    }
    assert(std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .archive_write).? <
        std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .archive_sync).?);
    assert(std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .archive_sync).? <
        std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .archive_rename).?);
    assert(std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .archive_rename).? <
        std.mem.indexOfScalar(SetAsideStep, &set_aside_steps, .directory_sync).?);
    assert(set_aside_steps.len == std.enums.values(SetAsideStep).len);
}

/// What follows the log's path in the name of a file of set-aside
/// entries. Such a file does not begin with a root entry, and no
/// server opens a path it did not derive from `--db`: it is read by
/// people, never by recovery.
pub const aside_suffix = ".aside-";

/// WAL entry header. Extern struct, largest-alignment-first to avoid padding.
/// 80 bytes: all fields packed, no tail padding.
pub const EntryHeader = extern struct {
    checksum: u128, // 16 bytes, @0, align 16
    parent: u128, // 16 bytes, @16
    op: u64, // 8 bytes, @32
    timestamp: i64, // 8 bytes, @40
    completes_op: u64, // 8 bytes, @48 — dispatch op this entry resolves (0 = none)
    entry_len: u32, // 4 bytes, @56
    operation: protocol.OperationValue, // 2 bytes, @60
    write_count: u8, // 1 byte, @62
    dispatch_count: u8 = 0, // 1 byte, @63 — number of worker dispatch entries
    entry_flags: EntryFlags = .normal, // 1 byte, @64
    /// With `completes_op`: which of that entry's dispatches this
    /// entry resolves. Zero in a normal entry.
    completes_index: u8 = 0, // 1 byte, @65
    /// The format version the entry was written in: `format_version`
    /// for every entry this server writes. The root entry carries the
    /// version the log was begun in, so a log begun in a version this
    /// server does not read is refused whole
    /// (`error.LogVersionUnsupported`), not misread.
    version: u8 = format_version, // 1 byte, @66
    /// 1: the handle revoked a user's sessions, and the body ends with
    /// the revocation (`revocations.record_size`); 0 otherwise. Only a
    /// normal entry, or one in an operation's transaction, has one. Read
    /// from disk as a number.
    revoke: u8 = 0, // 1 byte, @67
    /// Zero. Room for the header to grow without moving a field.
    reserved: [12]u8 = [_]u8{0} ** 12, // 12 bytes, @68

    comptime {
        // Fields: 16+16+8+8+8+4+2+1+1+1+1+1+1+12 = 80 bytes, no tail padding.
        assert(@sizeOf(EntryHeader) == 80);
        assert(@offsetOf(EntryHeader, "operation") == 60);
        assert(@offsetOf(EntryHeader, "completes_index") == 65);
        assert(@offsetOf(EntryHeader, "version") == 66);
        assert(@offsetOf(EntryHeader, "revoke") == 67);
        assert(@offsetOf(EntryHeader, "reserved") == 68);
        assert(stdx.no_padding(EntryHeader));
    }

    /// The dispatch an entry of any kind but `normal` resolves.
    pub fn completes(self: *const EntryHeader) pd.DispatchId {
        assert(self.entry_flags != .normal);
        return .{ .op = self.completes_op, .index = self.completes_index };
    }

    /// The entry dispatches a worker, or ends a dispatch in its
    /// operation's transaction: the kinds whose transaction moves the
    /// marker. The two kinds that end a dispatch outside a transaction
    /// do not: the database knows nothing of them, so recovery must not
    /// hold one past the marker to be uncommitted. Read from disk too,
    /// so the flag is compared as a number.
    pub fn worker_related(self: *const EntryHeader) bool {
        if (self.dispatch_count > 0) return true;
        const flags = @intFromEnum(self.entry_flags);
        return flags == @intFromEnum(EntryFlags.completion) or
            flags == @intFromEnum(EntryFlags.completion_failure);
    }

    /// The body's writes and dispatches: the body without the
    /// revocation that ends it. Null when the entry, read from disk,
    /// says it has one and is too short for it, or has a `revoke` byte
    /// that is neither 0 nor 1.
    pub fn body_sections(self: *const EntryHeader, full_entry: []const u8) ?[]const u8 {
        assert(full_entry.len == self.entry_len);
        assert(self.entry_len >= @sizeOf(EntryHeader));
        const body = full_entry[@sizeOf(EntryHeader)..];
        return switch (self.revoke) {
            0 => body,
            1 => if (body.len < revocations.record_size)
                null
            else
                body[0 .. body.len - revocations.record_size],
            else => null,
        };
    }

    /// The revocation the entry's transaction wrote, or null when it
    /// has none or the record is not one (`revocations.record_read`).
    pub fn revocation(self: *const EntryHeader, full_entry: []const u8) ?revocations.Cutoff {
        assert(full_entry.len == self.entry_len);
        if (self.revoke != 1) return null;
        if (full_entry.len < @sizeOf(EntryHeader) + revocations.record_size) return null;
        const record = full_entry[full_entry.len - revocations.record_size ..];
        return revocations.record_read(record[0..revocations.record_size]);
    }

    pub fn valid_checksum(self: *const EntryHeader, full_entry: []const u8) bool {
        assert(full_entry.len >= @sizeOf(EntryHeader));
        assert(full_entry.len == self.entry_len);
        // Checksum covers everything after the checksum field.
        const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
        const checksummed = full_entry[checksum_offset..];
        return self.checksum == cs.checksum(checksummed);
    }
};

pub fn WalType(comptime Operation: type) type {
    comptime {
        // An entry stores the operation's number in a field of this
        // width; a narrower enum would be stored as if it were this.
        assert(@typeInfo(Operation).@"enum".tag_type == protocol.OperationValue);
    }
    comptime {
        // A revoke's record is logged after the RESULT's writes and
        // dispatches (`body_max`): the RESULT's bytes that are not
        // logged pay for it. Tag, request id, flag, status length,
        // session byte, write count and dispatch count
        // (`result_prefix_size`, `handle_result_min_size`), and the user
        // the session byte names, which the record holds again. Here,
        // in the type, and not at the top of the file: a file that
        // takes `EntryHeader` alone (`project_tests.zig`) is compiled
        // without the build's options, which `revocations.zig` reaches.
        const result_unlogged = protocol.result_prefix_size + protocol.handle_result_min_size +
            protocol.session_user_size;
        assert(result_unlogged == 31);
        assert(result_unlogged >= revocations.record_size);
    }
    return struct {
        const Wal = @This();
        /// The operations its entries name.
        pub const EntryOperation = Operation;
        fd: std.posix.fd_t,
        /// The place the next entry takes. It advances with every
        /// entry, written or not: see `disabled`.
        op: u64,
        parent: u128,
        /// A write to the file failed, or a sync of it did, and from
        /// then on nothing is written to it by this process: the server
        /// runs on without its log (owner, 2026-12-05; TigerBeetle
        /// stops here, and a cluster carries on without the replica,
        /// which one server cannot). Every entry still takes its place:
        /// `op` goes on counting, because a dispatch is known by the
        /// place of its entry, and two entries with one place would be
        /// two dispatches with one identity. While it is set the server
        /// refuses a handle that dispatches (`dispatches_have_log` in
        /// `server.zig`): the only entry past `op_unwritten_first` that
        /// dispatches is the last of them, whose write or sync failed
        /// (every other entry that dispatches was synced before its
        /// COMMIT, `commit_prepared`).
        ///
        /// What the file holds from `op_unwritten_first` on is not
        /// known to outlast a machine failure: nothing when a write
        /// failed, and what a failed sync left in doubt (after a
        /// failed `fsync` the kernel may have dropped the pages it
        /// could not write; a second `fsync` can report success for
        /// them, so none is tried). What that costs is in
        /// `decision-wal-dispatch-crash.md`.
        disabled: bool,
        /// The place of the first entry the file is not known to hold
        /// durably: not written, or written after the last sync that
        /// succeeded, when a sync failed. 0 while the log is being
        /// written.
        op_unwritten_first: u64,
        /// How many entries took a place from `op_unwritten_first` on.
        entries_unwritten: u64,

        /// The file's length, as this process has written it: what the
        /// start kept, and every entry written since.
        size: u64,
        /// The bytes of the file known to be on disk: through the last
        /// sync that succeeded (`sync`). A machine failure can take
        /// what lies past it, and nothing before it.
        size_synced: u64,
        /// The place after the last entry the file holds durably: `op`
        /// as it was at the last sync that succeeded.
        op_synced: u64,
        /// An entry of no transaction (3 or 5: how a run ended) was
        /// written since the last sync: `ends_sync` syncs it at the end
        /// of the server's tick. A run's end is the one record of what
        /// its worker did outside (what it named, the charge's id), so
        /// a machine failure must not take one the server learned in a
        /// tick that has ended.
        sync_wanted: bool,
        /// Syncs this process made of the file after its start: one for
        /// each entry of a worker's (`commit_prepared`), and one for the
        /// runs' ends of each call into the server that took some
        /// (`ends_sync`). None for any other entry.
        syncs: u64,

        /// What this start found in the file (`Recovery`).
        recovery: Recovery,
        /// An entry assembled and not yet written: between
        /// `prepare_*` and `commit_prepared`.
        prepared: ?Prepared,
        /// The entry appended inside the transaction that is open:
        /// its COMMIT has not returned. 0 when there is none. No other
        /// entry is appended until it has (`transaction_committed`).
        op_uncommitted: u64,
        /// That entry dispatches or completes a worker: it was synced
        /// before its COMMIT (`commit_prepared`).
        op_uncommitted_worker: bool,

        /// An assembled entry: its place, and the checksum the marker
        /// is given (0 while the log takes no writes).
        pub const Prepared = struct {
            op: u64,
            checksum: u128,
            entry_len: u32,
            worker: bool,
        };

        /// The first entry: a sentinel at op 0 that carries the
        /// lineage. Its checksum anchors the chain, so every entry
        /// after it belongs to this lineage and no other.
        pub const RootEntry = extern struct {
            header: EntryHeader,
            lineage: u128,

            comptime {
                assert(@sizeOf(RootEntry) == 96);
                assert(@offsetOf(RootEntry, "lineage") == @sizeOf(EntryHeader));
                assert(stdx.no_padding(RootEntry));
            }
        };

        pub fn root_entry(lineage: u128) RootEntry {
            return root_entry_of_version(lineage, format_version);
        }

        /// The root entry a server of `version` begins a log with: but
        /// for the version byte and the checksum, the same in every
        /// version read.
        pub fn root_entry_of_version(lineage: u128, version: u8) RootEntry {
            assert(lineage != 0);
            assert(version_read(version));
            var root = RootEntry{
                .header = .{
                    .entry_len = @sizeOf(RootEntry),
                    .checksum = 0,
                    .parent = 0,
                    .op = 0,
                    .timestamp = 0,
                    .completes_op = 0,
                    .operation = @intFromEnum(@as(Operation, .root)),
                    .write_count = 0,
                    .version = version,
                },
                .lineage = lineage,
            };
            const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
            const bytes = std.mem.asBytes(&root);
            root.header.checksum = cs.checksum(bytes[checksum_offset..]);
            // The root's checksum anchors the parent chain — a zero
            // checksum would clash with the uninitialized disk region.
            assert(root.header.checksum != 0);
            return root;
        }

        pub const PendingIndex = pd.PendingIndexType(constants.pending_dispatches_max);

        /// The format this log writes, and the oldest it reads, for
        /// whoever reports `error.LogVersionUnsupported`.
        pub const entry_format_version = format_version;
        pub const entry_format_version_oldest_read = format_version_oldest_read;

        /// Static recovery buffer — avoids heap allocation during init.
        /// Sized to entry_max. Used only during recovery scan.
        var recovery_buffer: [entry_max]u8 align(@alignOf(EntryHeader)) = undefined;

        /// Recovery state returned by `recover` and `create_new`.
        const RecoveryResult = struct {
            op: u64,
            parent: u128,
            recovery: Recovery,
            /// The file's length once the start is done with it, all
            /// of it synced.
            size: u64,
        };

        /// Nothing was changed by a start that ends in one of these.
        ///
        /// - `NotALog`: the file does not begin with a root entry.
        /// - `LogVersionUnsupported`: it is a log, in the format of
        ///   another version of the server, not one this server reads.
        /// - `EntryKindUnknown`: it is a log of a version this server
        ///   reads, and an entry in it is of a kind its version does
        ///   not have. What that entry did to a dispatch cannot be
        ///   known: skipped, its dispatch would be ended wrongly, or a
        ///   dispatch it made lost.
        /// - `LineageMismatch`: it is a log, of another database.
        /// - `HistoryMismatch`: it is this database's log, and at the
        ///   marker's place it holds another entry than the one the
        ///   database committed: the two went separate ways.
        /// - `SetAsideFailed`: entries had to be moved out of the log
        ///   and could not be (the copy could not be written or
        ///   synced). The log still holds them.
        pub const InitError = error{
            NotALog,
            LogVersionUnsupported,
            EntryKindUnknown,
            LineageMismatch,
            HistoryMismatch,
            SetAsideFailed,
        };

        pub const OpenError = InitError || error{
            /// The database's row about its log is not one this
            /// server wrote.
            LogIdentityUnreadable,
            /// There is a log, and the database has never had one.
            DatabaseNotOfThisLog,
        };

        /// Open the log of the database `storage`, at `path`: the one
        /// way a server gets its log.
        ///
        /// A database that has never had a log is given `lineage_new`
        /// (synced to disk), and then its log is begun. One that has
        /// is given no choice: the log must be its own (`init`).
        pub fn open(
            path: [:0]const u8,
            pending: ?*PendingIndex,
            storage: anytype,
            lineage_new: u128,
        ) OpenError!Wal {
            assert(lineage_new != 0);
            if (try storage.log_identity_read()) |row| {
                return init(path, pending, .{
                    .lineage = row.lineage,
                    .marker_op = row.marker_op,
                    .marker_checksum = row.marker_checksum,
                });
            }
            switch (try probe(path)) {
                .absent => {},
                .log => {
                    log.mark.warn("{s}: is a log, and the database has never had one. They " ++
                        "are not one history. Nothing was changed", .{path});
                    return error.DatabaseNotOfThisLog;
                },
            }
            // The database first, and on disk: see
            // `Storage.log_identity_create`.
            storage.log_identity_create(lineage_new);
            return init(path, pending, .{
                .lineage = lineage_new,
                .marker_op = 0,
                .marker_checksum = 0,
            });
        }

        /// What is at the log's path, without changing it.
        const FormatError = error{ NotALog, LogVersionUnsupported };

        fn probe(path: [:0]const u8) FormatError!enum { absent, log } {
            const read_fd = std.posix.open(path, .{ .ACCMODE = .RDONLY }, 0) catch |err| {
                switch (err) {
                    error.FileNotFound => return .absent,
                    else => {
                        log.warn("{s}: cannot be read ({}). It is left as it is", .{ path, err });
                        return error.NotALog;
                    },
                }
            };
            defer std.posix.close(read_fd);

            const stat = std.posix.fstat(read_fd) catch return error.NotALog;
            if (stat.size == 0) return .absent;
            if (root_read(read_fd) != null) return .log;
            return format_refused(path, read_fd, @intCast(stat.size));
        }

        /// Why a file that does not begin with this version's root
        /// entry is not read, said in the log output: it is a log in
        /// another version's format, or it is not a log.
        fn format_refused(path: []const u8, read_fd: std.posix.fd_t, file_size: u64) FormatError {
            if (root_version_other(read_fd, file_size)) |version| {
                log.mark.warn("{s}: a write-ahead log in format version {d}. This server " ++
                    "reads versions {d} to {d}. The file is left as it is", .{
                    path,
                    version,
                    format_version_oldest_read,
                    format_version,
                });
                return error.LogVersionUnsupported;
            }
            log.warn("{s}: not a write-ahead log of this server: it does not begin with " ++
                "the root entry. The file is left as it is", .{path});
            return error.NotALog;
        }

        /// The format version of a log that another version of the
        /// server wrote: its first entry is whole and is a root entry
        /// (every version's header begins the same way, up to and
        /// including the version byte), and says a version not read.
        fn root_version_other(read_fd: std.posix.fd_t, file_size: u64) ?u8 {
            if (file_size == 0) return null;
            const hdr = entry_read_any_version(read_fd, 0, file_size) orelse return null;
            if (hdr.op != 0) return null;
            if (hdr.operation != @intFromEnum(@as(Operation, .root))) return null;
            if (version_read(hdr.version)) return null;
            return hdr.version;
        }

        /// Initialize a WAL from the given path. If `pending` is non-null,
        /// the recovery scan populates the pending dispatch index.
        ///
        /// The log is checked against `identity` before the server
        /// accepts work (`recover`). See `InitError`: a file that is
        /// not this database's log is left as it is. (It used to be
        /// deleted and a new log begun: whatever was at the path was
        /// destroyed.)
        pub fn init(
            path: [:0]const u8,
            pending: ?*PendingIndex,
            identity: Identity,
        ) InitError!Wal {
            assert(path.len > 0);
            assert(identity.lineage != 0);
            if (identity.marker_op == 0) assert(identity.marker_checksum == 0);
            const fd = std.posix.open(
                path,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
                0o644,
            ) catch |err| {
                log.err("open failed: {}", .{err});
                @panic("wal: failed to open file");
            };

            // Synced before it is read, as TigerBeetle syncs its data
            // file at open (`io/linux.zig`, `open_data_file`): a process
            // that died left its last writes in the kernel's cache, and
            // a start must not decide on bytes that a machine failure
            // can still take.
            fs_sync(fd) catch |err| {
                log.err("{s}: the log could not be synced before it is read ({})", .{
                    path,
                    err,
                });
                @panic("wal: failed to sync the log at open");
            };
            const stat = std.posix.fstat(fd) catch |err| {
                log.err("fstat failed: {}", .{err});
                @panic("wal: failed to stat file");
            };
            const file_size: u64 = @intCast(stat.size);

            const result = if (file_size > 0)
                recover(path, fd, file_size, pending, identity) catch |err| {
                    std.posix.close(fd);
                    return err;
                }
            else
                create_new(path, fd, identity);

            var wal = Wal{
                .fd = fd,
                .op = result.op,
                .parent = result.parent,
                .disabled = false,
                .op_unwritten_first = 0,
                .entries_unwritten = 0,
                .size = result.size,
                .size_synced = result.size,
                .op_synced = result.op,
                .sync_wanted = false,
                .syncs = 0,
                .recovery = result.recovery,
                .prepared = null,
                .op_uncommitted = 0,
                .op_uncommitted_worker = false,
            };
            wal.invariants();
            return wal;
        }

        pub const InspectError = FormatError || error{EntryKindUnknown};

        /// Read a log without changing it and without a database: for
        /// tools. The marker is not known, so nothing is held to be
        /// uncommitted, and an unreadable tail is counted, not cut. An
        /// entry of a kind its version does not have is refused, as a
        /// start refuses it.
        pub fn inspect(path: [:0]const u8, pending: ?*PendingIndex) InspectError!Recovery {
            assert(path.len > 0);
            const read_fd = std.posix.open(path, .{ .ACCMODE = .RDONLY }, 0) catch {
                return error.NotALog;
            };
            defer std.posix.close(read_fd);

            const stat = std.posix.fstat(read_fd) catch return error.NotALog;
            const file_size: u64 = @intCast(stat.size);
            if (root_read(read_fd) == null) return format_refused(path, read_fd, file_size);
            const scan = scan_entries(read_fd, file_size, pending, null);
            if (scan.kind_unknown) |unknown| {
                kind_unknown_report(path, unknown);
                return error.EntryKindUnknown;
            }
            return .{
                .entries = scan.entries,
                .gaps = scan.gaps,
                .gap_ops = scan.gap_ops,
                .aside_bytes = file_size - scan.end,
                .resolves_unmatched = scan.resolves_unmatched,
            };
        }

        /// Create a new WAL file: write the root entry, and sync it
        /// and its name. A database whose marker is past the
        /// beginning has lost its whole log.
        fn create_new(path: [:0]const u8, fd: std.posix.fd_t, identity: Identity) RecoveryResult {
            assert(fd > 0);
            const root = root_entry(identity.lineage);
            write_all(fd, std.mem.asBytes(&root)) catch |err| {
                log.err("root write failed: {}", .{err});
                @panic("wal: failed to write root entry");
            };
            fs_sync(fd) catch |err| {
                log.err("root sync failed: {}", .{err});
                @panic("wal: failed to sync root entry");
            };
            directory_sync(path) catch |err| {
                log.warn("{s}: its directory could not be synced ({}): a machine failure " ++
                    "now may lose the new log's name", .{ path, err });
            };
            log.info("created new WAL", .{});

            var recovery = Recovery{ .entries = 1 };
            if (identity.marker_op > 0) {
                recovery.marker_missing = true;
                marker_missing_report(identity.marker_op, 0);
            }
            // First user op is 1; op 0 is the root sentinel. A marker
            // names places that were given out: they are not given
            // out again.
            return .{
                .op = identity.marker_op + 1,
                .parent = root.header.checksum,
                .recovery = recovery,
                .size = @sizeOf(RootEntry),
            };
        }

        /// Recover an existing log, before the server accepts work.
        ///
        /// 1. The root must carry the database's lineage.
        /// 2. Entries are read while they are whole, chained and
        ///    numbered upwards. A jump in the numbering is a gap,
        ///    reported.
        /// 3. The entry at the marker's place must be the one the
        ///    database committed (its checksum).
        /// 4. The first entry past the marker that dispatches or
        ///    completes a worker did not commit: the database keeps a
        ///    prefix of its commits, and the marker would have moved.
        ///    Neither did anything after it. From there the log is
        ///    moved to a file of its own (`set_aside`), so that no
        ///    later start can read it as committed once the marker has
        ///    moved past its number. An unreadable tail goes the same
        ///    way.
        /// 5. A marker whose entry the log does not hold: committed
        ///    worker work is missing. Reported; the server starts.
        /// 6. Numbering goes on after the larger of the log's last
        ///    entry and the marker.
        ///
        /// Nothing is written to the database, and step 4 is a copy
        /// followed by a cut, so a start that is interrupted anywhere
        /// is followed by the same recovery.
        ///
        /// What this rests on, and is not checked here (it is asserted
        /// where it is made true): one transaction at a time
        /// (`Server.mutation_turn`); an entry is written only after
        /// its transaction's SQL and marker succeeded, and no other
        /// until its COMMIT has returned (`commit_prepared`,
        /// `op_uncommitted`); a COMMIT that fails stops the process
        /// (`Storage.commit`); and SQLite and this file each keep a
        /// prefix of what they were given.
        fn recover(
            path: [:0]const u8,
            fd: std.posix.fd_t,
            file_size: u64,
            pending: ?*PendingIndex,
            identity: Identity,
        ) InitError!RecoveryResult {
            assert(fd > 0);
            assert(file_size > 0);
            const read_fd = std.posix.open(
                path,
                .{ .ACCMODE = .RDONLY },
                0,
            ) catch |err| {
                log.err("open for recovery failed: {}", .{err});
                @panic("wal: failed to open file for recovery");
            };
            defer std.posix.close(read_fd);

            if (root_unfinished(read_fd, file_size, identity.lineage)) {
                // The server died while it wrote the first entry of a
                // new log. Nothing was in it: begin it again.
                log.warn("{s}: holds {d} bytes of an unfinished root entry, starting it again", .{
                    path,
                    file_size,
                });
                std.posix.ftruncate(fd, 0) catch |err| {
                    log.err("ftruncate failed: {}", .{err});
                    @panic("wal: failed to truncate an unfinished log");
                };
                return create_new(path, fd, identity);
            }

            const lineage = root_read(read_fd) orelse {
                return format_refused(path, read_fd, file_size);
            };
            if (lineage != identity.lineage) {
                log.mark.warn("{s}: is the log of another database (lineage {x:0>32}, and " ++
                    "this database's is {x:0>32}). Nothing was changed", .{
                    path,
                    lineage,
                    identity.lineage,
                });
                return error.LineageMismatch;
            }

            // The kept entries' dispatches decide which of the tail's
            // entries are kept (`tail_kept`): read into an index even
            // when the caller wants none.
            const index = pending orelse index: {
                recovery_index = .{};
                break :index &recovery_index;
            };
            const scan = scan_entries(read_fd, file_size, index, .{
                .op = identity.marker_op,
                .checksum = identity.marker_checksum,
            });
            if (scan.kind_unknown) |unknown| {
                kind_unknown_report(path, unknown);
                return error.EntryKindUnknown;
            }
            if (scan.marker_conflict) {
                log.mark.warn("{s}: at op {d} the log holds another entry than the one the " ++
                    "database committed. The two files are of one beginning and went " ++
                    "separate ways (one of them was restored from a copy). Nothing was " ++
                    "changed", .{ path, identity.marker_op });
                return error.HistoryMismatch;
            }
            return recover_finish(path, read_fd, file_size, index, identity, &scan);
        }

        /// Steps 4 to 6 of `recover`.
        fn recover_finish(
            path: [:0]const u8,
            read_fd: std.posix.fd_t,
            file_size: u64,
            index: *PendingIndex,
            identity: Identity,
            scan: *const Scan,
        ) InitError!RecoveryResult {
            assert(scan.kind_unknown == null);
            assert(!scan.marker_conflict);
            assert(scan.end <= file_size);
            var recovery = Recovery{
                .entries = scan.entries,
                .gaps = scan.gaps,
                .gap_ops = scan.gap_ops,
                .resolves_unmatched = scan.resolves_unmatched,
            };
            const op_last_kept = @max(scan.op_last, identity.marker_op);
            var kept: TailKept = .{
                .bytes = 0,
                .entries = 0,
                .op_last = op_last_kept,
                .checksum_last = scan.checksum_last,
            };
            if (scan.end < file_size) {
                // Only behind a worker entry that did not commit can
                // the tail hold whole entries of this chain.
                if (scan.uncommitted_op != 0) {
                    kept = tail_kept(read_fd, file_size, index, scan, op_last_kept);
                }
                try set_aside(
                    path,
                    scan.end,
                    file_size,
                    tail_kept_buffer[0..kept.bytes],
                    set_aside_steps.len,
                );
                recovery.aside_bytes = file_size - scan.end;
                recovery.aside_op = scan.uncommitted_op;
                recovery.tail_kept = kept.entries;
                recovery.tail_kept_bytes = kept.bytes;
                recovery.entries += kept.entries;
            }
            if (identity.marker_op > 0 and !scan.marker_found) {
                recovery.marker_missing = true;
                marker_missing_report(identity.marker_op, scan.op_last);
            }
            log.info("recovered: entries={d} next_op={d}", .{ recovery.entries, kept.op_last + 1 });
            return .{
                .op = kept.op_last + 1,
                .parent = kept.checksum_last,
                .recovery = recovery,
                .size = scan.end + kept.bytes,
            };
        }

        /// What of a tail is written back after the cut: its entries
        /// of no transaction (kinds 2, 3 and 5: a run named none, how
        /// a run ended) about dispatches the kept log made and leaves
        /// unresolved, each one renumbered and chained after the kept
        /// entries (`tail_kept_buffer`).
        const TailKept = struct {
            bytes: usize,
            entries: u32,
            op_last: u64,
            checksum_last: u128,
        };

        /// The most entries a tail gives back: one for each dispatch
        /// the index can hold, its last word (its resolution, else its
        /// last end), of at most a `run_ended` entry's size.
        const tail_kept_entry_max: usize = @sizeOf(EntryHeader) + RunEnded.size_max;
        const tail_kept_max = @as(usize, constants.pending_dispatches_max) * tail_kept_entry_max;

        /// The entries `tail_kept` gives back, as they are written at
        /// the cut (`set_aside`): 32 × 4,214 = 134,848 bytes, static.
        var tail_kept_buffer: [tail_kept_max]u8 = undefined;

        /// The index `recover` reads the kept entries into when its
        /// caller asks for none.
        var recovery_index: PendingIndex = .{};

        /// The tail begins with a worker entry whose transaction is
        /// not in the database (`scan.uncommitted_op`): the database
        /// lost it, or the process died at its COMMIT. Every
        /// transaction's entry after it was lost with it (the database
        /// keeps a prefix of its commits). An entry of no transaction
        /// is not: a run named none (3), how a run ended (5), a
        /// dispatch that came to nothing (2, written by version 4) say
        /// what happened outside the database, and a machine failure
        /// that took the transaction left them true. Those about a
        /// dispatch the kept entries made and leave unresolved are
        /// applied to `index` and kept: the last of each dispatch (its
        /// resolution, which ends it; else its last end, which a later
        /// end of a run supersedes, `end_recovered`), in the order they
        /// were written, renumbered from `op_last + 1`, chained after
        /// the kept entries, into `tail_kept_buffer`. Without this, a
        /// run that named its operation, after a machine failure that
        /// took a later transaction, ended `no_answer` and its failure
        /// operation ran: a false record of a failure. The rest of the
        /// tail, the dispatches its transactions made among it, goes
        /// aside as before. Reads only.
        fn tail_kept(
            read_fd: std.posix.fd_t,
            file_size: u64,
            index: *PendingIndex,
            scan: *const Scan,
            op_last: u64,
        ) TailKept {
            assert(scan.uncommitted_op != 0);
            assert(scan.end < file_size);
            const Chosen = struct { id: pd.DispatchId, offset: u64, len: u32 };
            var chosen: [constants.pending_dispatches_max]Chosen = undefined;
            var chosen_count: usize = 0;

            var offset = scan.end;
            var parent = scan.checksum_last;
            var op_previous = scan.op_last;
            // Bounded by the file: every entry moves `offset` on.
            while (offset < file_size) {
                const hdr = entry_read(read_fd, offset, file_size) orelse break;
                if (hdr.parent != parent) break;
                if (hdr.op <= op_previous) break;
                const flags = @intFromEnum(hdr.entry_flags);
                if (!entry_kind_known(hdr.version, flags)) break;
                if (offset == scan.end) assert(hdr.op == scan.uncommitted_op);
                parent = hdr.checksum;
                op_previous = hdr.op;
                const entry_offset = offset;
                offset += hdr.entry_len;

                const of_no_transaction = flags == @intFromEnum(EntryFlags.dead_dispatch) or
                    flags == @intFromEnum(EntryFlags.run_named_none) or
                    flags == @intFromEnum(EntryFlags.run_ended);
                if (!of_no_transaction) continue;
                if (hdr.entry_len > tail_kept_entry_max) continue;
                const completes = recover_completes(hdr) orelse continue;
                // A dispatch of the tail's own transactions, which never
                // were, or one resolved already.
                if (index.find(completes) == null) continue;
                if (!recover_dispatches(index, hdr, recovery_buffer[0..hdr.entry_len])) continue;

                const at = for (chosen[0..chosen_count], 0..) |*kept, at| {
                    if (kept.id.eql(completes)) break at;
                } else at: {
                    assert(chosen_count < chosen.len);
                    chosen_count += 1;
                    break :at chosen_count - 1;
                };
                chosen[at] = .{ .id = completes, .offset = entry_offset, .len = hdr.entry_len };
            }

            std.mem.sort(Chosen, chosen[0..chosen_count], {}, struct {
                fn less(_: void, a: Chosen, b: Chosen) bool {
                    return a.offset < b.offset;
                }
            }.less);
            var kept: TailKept = .{
                .bytes = 0,
                .entries = 0,
                .op_last = op_last,
                .checksum_last = scan.checksum_last,
            };
            for (chosen[0..chosen_count]) |entry| {
                const bytes = tail_kept_buffer[kept.bytes..][0..entry.len];
                const read = std.posix.pread(read_fd, bytes, entry.offset) catch unreachable;
                // Read whole a moment ago, and the file is not written
                // between.
                assert(read == entry.len);
                // Entries are not aligned in the buffer: the header is
                // copied out, changed, and copied back.
                var hdr = std.mem.bytesToValue(EntryHeader, bytes[0..@sizeOf(EntryHeader)]);
                hdr.op = kept.op_last + 1;
                hdr.parent = kept.checksum_last;
                const header_bytes = bytes[0..@sizeOf(EntryHeader)];
                stdx.copy_disjoint(.exact, u8, header_bytes, std.mem.asBytes(&hdr));
                const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
                hdr.checksum = cs.checksum(bytes[checksum_offset..]);
                assert(hdr.checksum != 0);
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    bytes[@offsetOf(EntryHeader, "checksum")..][0..@sizeOf(u128)],
                    std.mem.asBytes(&hdr.checksum),
                );
                assert(hdr.valid_checksum(bytes));
                assert(!hdr.worker_related());
                kept.op_last = hdr.op;
                kept.checksum_last = hdr.checksum;
                kept.bytes += entry.len;
                kept.entries += 1;
            }
            assert(kept.bytes <= file_size - scan.end);
            return kept;
        }

        fn marker_missing_report(marker_op: u64, op_last: u64) void {
            assert(marker_op > 0);
            log.mark.warn("the database committed worker work at op {d} that the log does " ++
                "not hold (the log's last entry is op {d}). What is missing cannot be " ++
                "rebuilt: a worker dispatched there will not run, and a dispatch whose end " ++
                "was recorded there ends again, with no answer. Look for rows left in a " ++
                "waiting state", .{
                marker_op,
                op_last,
            });
        }

        /// The file is shorter than a root entry and is the beginning
        /// of this lineage's, in a version read: a log whose creation
        /// was cut short. Any other short file is not ours.
        fn root_unfinished(read_fd: std.posix.fd_t, file_size: u64, lineage: u128) bool {
            assert(read_fd > 0);
            assert(file_size > 0);
            if (file_size >= @sizeOf(RootEntry)) return false;
            var prefix: [@sizeOf(RootEntry)]u8 = undefined;
            const read = std.posix.pread(read_fd, prefix[0..file_size], 0) catch return false;
            if (read != file_size) return false;
            for (format_version_oldest_read..format_version + 1) |version| {
                const expected = root_entry_of_version(lineage, @intCast(version));
                if (std.mem.eql(u8, prefix[0..read], std.mem.asBytes(&expected)[0..read])) {
                    return true;
                }
            }
            return false;
        }

        /// The lineage of the log that begins this file, or null when
        /// no log of a version read does.
        pub fn root_read(read_fd: std.posix.fd_t) ?u128 {
            const root = root_read_entry(read_fd) orelse return null;
            return root.lineage;
        }

        /// The root entry that begins this file, as it is there, or
        /// null when no log of a version read begins it. Its checksum
        /// is the parent of the first entry after it.
        pub fn root_read_entry(read_fd: std.posix.fd_t) ?RootEntry {
            assert(read_fd > 0);
            var root_buf: [@sizeOf(RootEntry)]u8 align(@alignOf(RootEntry)) = undefined;
            const root_n = std.posix.pread(read_fd, &root_buf, 0) catch 0;
            if (root_n < @sizeOf(RootEntry)) return null;

            // Every byte: but for its lineage and its version the root
            // entry is a constant, so anything else at the start of the
            // file is not it.
            const found: *const RootEntry = @ptrCast(&root_buf);
            if (found.lineage == 0) return null;
            if (!version_read(found.header.version)) return null;
            const expected = root_entry_of_version(found.lineage, found.header.version);
            if (!std.mem.eql(u8, &root_buf, std.mem.asBytes(&expected))) return null;
            return found.*;
        }

        const Marker = struct { op: u64, checksum: u128 };

        const Scan = struct {
            op_last: u64 = 0,
            checksum_last: u128,
            /// Where the kept entries end.
            end: u64,
            entries: u64 = 1,
            gaps: u32 = 0,
            gap_ops: u64 = 0,
            marker_found: bool = false,
            marker_conflict: bool = false,
            /// The worker entry past the marker that ended the scan.
            uncommitted_op: u64 = 0,
            /// `Recovery.resolves_unmatched`.
            resolves_unmatched: u32 = 0,
            /// The entry of a kind its version does not have that ended
            /// the scan: the start is refused.
            kind_unknown: ?KindUnknown = null,
        };

        const KindUnknown = struct { op: u64, version: u8, flags: u8 };

        fn kind_unknown_report(path: []const u8, unknown: KindUnknown) void {
            assert(version_read(unknown.version));
            assert(!entry_kind_known(unknown.version, unknown.flags));
            log.mark.warn("{s}: the entry at op {d} is of kind {d}, which format version " ++
                "{d} does not have: what it did to a dispatch is not known. Nothing was " ++
                "changed", .{ path, unknown.op, unknown.flags, unknown.version });
        }

        /// Forward-scan the entries after the root: checksums, the
        /// parent chain, the numbering, each entry's kind against its
        /// version, and, when `marker` is given, the entry at its place
        /// and the first worker entry past it. Rebuilds the pending
        /// dispatch index from the entries kept. Reads only.
        fn scan_entries(
            read_fd: std.posix.fd_t,
            file_size: u64,
            pending: ?*PendingIndex,
            marker: ?Marker,
        ) Scan {
            assert(read_fd > 0);
            assert(file_size >= @sizeOf(RootEntry)); // `root_read` passed.
            const root = entry_read(read_fd, 0, file_size).?;
            assert(root.op == 0);
            var scan = Scan{ .checksum_last = root.checksum, .end = root.entry_len };

            while (scan.end < file_size) {
                const hdr = entry_read(read_fd, scan.end, file_size) orelse break;
                if (hdr.parent != scan.checksum_last) break;
                // Numbered upwards: an entry at a place already seen
                // was not written by this log's server.
                if (hdr.op <= scan.op_last) break;

                // Pair-assertion (read side): every accepted entry has a
                // non-zero checksum, anchoring the chain. Matches the
                // write-side assertion in `entry_prepare`.
                assert(hdr.checksum != 0);
                assert(hdr.parent != 0);

                // A whole entry of this log, of a kind its version does
                // not have: not a tail to set aside, and not one to
                // skip. Before the marker's checks, which read the kind.
                const flags = @intFromEnum(hdr.entry_flags);
                if (!entry_kind_known(hdr.version, flags)) {
                    scan.kind_unknown = .{ .op = hdr.op, .version = hdr.version, .flags = flags };
                    return scan;
                }

                if (marker) |m| {
                    if (hdr.op == m.op and hdr.checksum != m.checksum) {
                        scan.marker_conflict = true;
                        return scan;
                    }
                    if (hdr.op > m.op and hdr.worker_related()) {
                        scan.uncommitted_op = hdr.op;
                        break;
                    }
                    if (hdr.op == m.op) scan.marker_found = true;
                }
                if (hdr.op != scan.op_last + 1) scan_gap(&scan, hdr.op);
                if (pending) |idx| {
                    if (!recover_dispatches(idx, hdr, recovery_buffer[0..hdr.entry_len])) {
                        scan.resolves_unmatched += 1;
                    }
                }

                scan.checksum_last = hdr.checksum;
                scan.op_last = hdr.op;
                scan.entries += 1;
                scan.end += hdr.entry_len;
            }
            return scan;
        }

        /// The numbering jumps from the last entry kept to `op`.
        fn scan_gap(scan: *Scan, op: u64) void {
            assert(op > scan.op_last + 1);
            scan.gaps += 1;
            scan.gap_ops += op - scan.op_last - 1;
            // A line for each of the first few; the count says the rest.
            if (scan.gaps <= 8) {
                log.mark.warn("log gap: ops {d} to {d} are not in the log (it could not be " ++
                    "written then, or lost its end to a machine failure)", .{
                    scan.op_last + 1,
                    op - 1,
                });
            }
        }

        /// The whole entry at `offset`, in the recovery buffer, or
        /// null when what is there is not one: cut short, of a wrong
        /// length, with a wrong checksum, or of a format not read.
        fn entry_read(read_fd: std.posix.fd_t, offset: u64, file_size: u64) ?*const EntryHeader {
            const hdr = entry_read_any_version(read_fd, offset, file_size) orelse return null;
            if (!version_read(hdr.version)) return null;
            return hdr;
        }

        /// An entry that is whole, in whichever version's format.
        fn entry_read_any_version(
            read_fd: std.posix.fd_t,
            offset: u64,
            file_size: u64,
        ) ?*const EntryHeader {
            assert(offset < file_size);
            const entry_buf = &recovery_buffer;
            const n = std.posix.pread(
                read_fd,
                entry_buf[0..@sizeOf(EntryHeader)],
                offset,
            ) catch return null;
            if (n < @sizeOf(EntryHeader)) return null;

            const hdr: *const EntryHeader = @ptrCast(@alignCast(entry_buf.ptr));
            if (hdr.entry_len < @sizeOf(EntryHeader) or hdr.entry_len > entry_max) return null;
            if (offset + hdr.entry_len > file_size) return null;

            const full_n = std.posix.pread(
                read_fd,
                entry_buf[0..hdr.entry_len],
                offset,
            ) catch return null;
            if (full_n != hdr.entry_len) return null;

            const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
            const computed = cs.checksum(entry_buf[checksum_offset..hdr.entry_len]);
            if (computed != hdr.checksum) return null;
            // Written as zero by every version that writes this
            // header; anything else was not written by one.
            if (!stdx.zeroed(&hdr.reserved)) return null;
            return hdr;
        }

        /// The path of the file a tail is set aside to. It names what
        /// it holds (where it began, how long, and a checksum of its
        /// beginning), so setting the same tail aside again writes the
        /// same file, and another tail never replaces it.
        fn aside_path(
            buf: *[std.fs.max_path_bytes]u8,
            path: [:0]const u8,
            read_fd: std.posix.fd_t,
            offset: u64,
            file_size: u64,
        ) error{SetAsideFailed}![:0]const u8 {
            assert(offset < file_size);
            const head_len: usize = @intCast(@min(file_size - offset, entry_max));
            const read = std.posix.pread(read_fd, recovery_buffer[0..head_len], offset) catch {
                return error.SetAsideFailed;
            };
            if (read != head_len) return error.SetAsideFailed;
            return std.fmt.bufPrintZ(buf, "{s}" ++ aside_suffix ++ "{d}-{d}-{x:0>32}", .{
                path,
                offset,
                file_size - offset,
                cs.checksum(recovery_buffer[0..head_len]),
            }) catch error.SetAsideFailed;
        }

        /// Move the log from `offset` to its end into a file of its
        /// own, in the order of `set_aside_steps`. `steps_count` is
        /// all of them, except in tests, which stop early as a crash
        /// would.
        ///
        /// What a machine failure can leave is the reason for the
        /// order. Until `directory_sync` has returned, the copy may be
        /// missing, short, or without its name; the log is untouched,
        /// and the next start does all of it again. From then on the
        /// copy is on disk, and losing the cut (it is synced last)
        /// only means cutting again.
        pub fn set_aside(
            path: [:0]const u8,
            offset: u64,
            file_size: u64,
            kept: []const u8,
            steps_count: usize,
        ) error{SetAsideFailed}!void {
            assert(offset >= @sizeOf(RootEntry));
            assert(offset < file_size);
            assert(kept.len <= file_size - offset);
            assert(steps_count <= set_aside_steps.len);
            const read_fd = std.posix.open(path, .{ .ACCMODE = .RDONLY }, 0) catch {
                return error.SetAsideFailed;
            };
            defer std.posix.close(read_fd);

            var final_buf: [std.fs.max_path_bytes]u8 = undefined;
            const final = try aside_path(&final_buf, path, read_fd, offset, file_size);
            var temp_buf: [std.fs.max_path_bytes]u8 = undefined;
            const temp = std.fmt.bufPrintZ(
                &temp_buf,
                "{s}" ++ aside_suffix ++ "tmp",
                .{path},
            ) catch return error.SetAsideFailed;

            for (set_aside_steps[0..steps_count]) |step| {
                const result = switch (step) {
                    .archive_write => archive_write(temp, read_fd, offset, file_size),
                    .archive_sync => file_sync(temp),
                    .archive_rename => std.posix.rename(temp, final),
                    .directory_sync => directory_sync(path),
                    .log_rewrite => log_rewrite(path, offset, kept),
                    .log_truncate => log_truncate(path, offset + kept.len),
                    .log_sync => file_sync(path),
                };
                result catch |err| {
                    log.mark.warn("{s}: entries from byte {d} must be set aside, and could " ++
                        "not be ({s}: {}). The log still holds them", .{
                        path,
                        offset,
                        @tagName(step),
                        err,
                    });
                    return error.SetAsideFailed;
                };
            }
            if (steps_count == set_aside_steps.len) {
                log.mark.warn("set aside {d} bytes of the log, from byte {d}, to {s}: a " ++
                    "worker entry whose transaction is not in the database and what " ++
                    "followed it, or an unreadable end. Kept for reading; no start reads it. " ++
                    "Of it, {d} bytes are kept in the log too: how runs of dispatches the " ++
                    "log holds ended", .{
                    file_size - offset,
                    offset,
                    final,
                    kept.len,
                });
            }
        }

        /// Write the kept entries at the cut, over the tail.
        fn log_rewrite(path: [:0]const u8, offset: u64, kept: []const u8) !void {
            if (kept.len == 0) return;
            const fd = try std.posix.open(path, .{ .ACCMODE = .WRONLY }, 0);
            defer std.posix.close(fd);

            var written: usize = 0;
            while (written < kept.len) {
                const n = try std.posix.pwrite(fd, kept[written..], offset + written);
                if (n == 0) return error.WroteNothing;
                written += n;
            }
        }

        fn archive_write(
            temp: [:0]const u8,
            read_fd: std.posix.fd_t,
            offset: u64,
            file_size: u64,
        ) !void {
            const temp_fd = try std.posix.open(
                temp,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
                0o644,
            );
            defer std.posix.close(temp_fd);

            var at = offset;
            while (at < file_size) {
                const want: usize = @intCast(@min(file_size - at, recovery_buffer.len));
                const read = try std.posix.pread(read_fd, recovery_buffer[0..want], at);
                if (read == 0) return error.WroteNothing;
                try write_all(temp_fd, recovery_buffer[0..read]);
                at += read;
            }
        }

        fn log_truncate(path: [:0]const u8, offset: u64) !void {
            const fd = try std.posix.open(path, .{ .ACCMODE = .WRONLY }, 0);
            defer std.posix.close(fd);

            try std.posix.ftruncate(fd, offset);
        }

        fn file_sync(path: [:0]const u8) !void {
            const fd = try std.posix.open(path, .{ .ACCMODE = .RDONLY }, 0);
            defer std.posix.close(fd);

            try fs_sync(fd);
        }

        /// Sync the directory `path` is in: what makes a new name, or
        /// a rename, outlast a machine failure.
        fn directory_sync(path: [:0]const u8) !void {
            const directory = std.fs.path.dirname(path) orelse ".";
            const fd = try std.posix.open(directory, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
            defer std.posix.close(fd);

            try fs_sync(fd);
        }

        /// Update the pending index from one entry: a normal entry adds
        /// its dispatches; the other four resolve the dispatch they
        /// name, and the two written in an operation's transaction add
        /// that operation's dispatches too. Called by the recovery scan
        /// for each entry kept. False when the entry resolves a
        /// dispatch the index does not hold (`resolves_unmatched`, I1).
        fn recover_dispatches(
            idx: *PendingIndex,
            hdr: *const EntryHeader,
            entry_data: []const u8,
        ) bool {
            assert(entry_data.len == hdr.entry_len);
            assert(entry_data.len >= @sizeOf(EntryHeader));
            // Switch on raw u8 — entry_flags is read from disk (untrusted).
            // An exhaustive enum switch would be UB on a corrupt value.
            // `scan_entries` refused the log before an entry of a kind
            // its version does not have came here. A version-3 entry of
            // kind 1 or 2 is read as one of version 4.
            const flags = @intFromEnum(hdr.entry_flags);
            assert(entry_kind_known(hdr.version, flags));
            switch (flags) {
                @intFromEnum(EntryFlags.normal) => {
                    recover_entry_dispatches(idx, hdr, entry_data);
                    return true;
                },
                @intFromEnum(EntryFlags.completion),
                @intFromEnum(EntryFlags.completion_failure),
                => {
                    const completes = recover_completes(hdr) orelse return true;
                    const matched = recover_resolve(idx, hdr, completes);
                    // The operation may have dispatched the next worker:
                    // its entry carries dispatches of its own.
                    recover_entry_dispatches(idx, hdr, entry_data);
                    return matched;
                },
                @intFromEnum(EntryFlags.dead_dispatch),
                @intFromEnum(EntryFlags.run_named_none),
                => {
                    const completes = recover_completes(hdr) orelse return true;
                    return recover_resolve(idx, hdr, completes);
                },
                @intFromEnum(EntryFlags.run_ended) => {
                    const completes = recover_completes(hdr) orelse return true;
                    return recover_run_ended(idx, hdr, entry_data, completes);
                },
                else => unreachable,
            }
        }

        /// The end a `run_ended` entry gives the dispatch it names
        /// (`PendingIndex.end_recovered`), and the run's reference.
        /// False, with a warning, when the body is not one, no
        /// unresolved dispatch has the id, or the end is not one it can
        /// take: it resolves nothing either way.
        fn recover_run_ended(
            idx: *PendingIndex,
            hdr: *const EntryHeader,
            entry_data: []const u8,
            completes: pd.DispatchId,
        ) bool {
            assert(completes.valid());
            assert(completes.op < hdr.op);
            const body = hdr.body_sections(entry_data[0..hdr.entry_len]) orelse return false;
            const run_ended = if (hdr.write_count == 0 and hdr.dispatch_count == 0)
                RunEnded.read(body)
            else
                null;
            if (run_ended) |ended| {
                if (idx.end_recovered(completes, ended.end, ended.data)) {
                    idx.find_mut(completes).?.reference = ended.reference;
                    return true;
                }
            }
            log.warn("recovery: op={d} says how the run of dispatch op={d} index={d} ended, " ++
                "and is not taken (not unresolved, an end it cannot come to, or not read)", .{
                hdr.op,
                completes.op,
                completes.index,
            });
            return false;
        }

        /// Resolve the dispatch an entry names. False, with a warning,
        /// when no unresolved dispatch has its id.
        fn recover_resolve(
            idx: *PendingIndex,
            hdr: *const EntryHeader,
            completes: pd.DispatchId,
        ) bool {
            assert(completes.valid());
            assert(completes.op < hdr.op);
            if (idx.resolve_recovered(completes)) return true;
            log.warn("recovery: op={d} resolves dispatch op={d} index={d}, which is not " ++
                "unresolved (resolved before, or skipped)", .{
                hdr.op,
                completes.op,
                completes.index,
            });
            return false;
        }

        /// The dispatch an entry of any kind but `normal` resolves, or
        /// null (with a warning) when the entry names none that can
        /// exist: read from disk, so checked and not asserted.
        fn recover_completes(hdr: *const EntryHeader) ?pd.DispatchId {
            const completes: pd.DispatchId = .{
                .op = hdr.completes_op,
                .index = hdr.completes_index,
            };
            if (!completes.valid() or completes.op >= hdr.op) {
                log.warn("corrupt entry at op={d}: it resolves dispatch op={d} index={d}, " ++
                    "which cannot exist. Skipping", .{ hdr.op, completes.op, completes.index });
                return null;
            }
            return completes;
        }

        /// Add the dispatches an entry carries to the pending index.
        fn recover_entry_dispatches(
            idx: *PendingIndex,
            hdr: *const EntryHeader,
            entry_data: []const u8,
        ) void {
            // Entries with zero dispatches are common (most are pure
            // SQL writes). Document the non-determinism instead of
            // leaving the early-return implicit.
            stdx.maybe(hdr.dispatch_count == 0);
            if (hdr.dispatch_count == 0) return;
            if (hdr.dispatch_count > constants.dispatches_per_handle_max) {
                log.warn("corrupt entry at op={d}: {d} dispatches, the limit is {d}. Skipping", .{
                    hdr.op,
                    hdr.dispatch_count,
                    constants.dispatches_per_handle_max,
                });
                return;
            }
            // Skip past the writes section to reach dispatches.
            const body = hdr.body_sections(entry_data[0..hdr.entry_len]) orelse return;
            var pos = skip_writes_section(body, hdr.write_count) orelse return;
            for (0..hdr.dispatch_count) |index| {
                const parsed = pd.parse_one_dispatch(body, &pos) orelse break;
                const id: pd.DispatchId = .{ .op = hdr.op, .index = @intCast(index) };
                // Read from disk, so not trusted: a server refuses such
                // a dispatch before it is logged, but this log may be
                // another project's, or from before a worker was
                // removed.
                const dispatch = pd.PendingDispatch.init(
                    Operation,
                    id,
                    parsed,
                    hdr.timestamp,
                ) orelse {
                    log.warn("recovery: op={d} dispatches '{s}', which is not a worker " ++
                        "of this project. Skipped: it can never complete", .{
                        hdr.op,
                        parsed.name,
                    });
                    continue;
                };
                if (!idx.add(dispatch)) {
                    log.warn("recovery: skipping dispatch op={d} index={d} (full or duplicate)", .{
                        id.op,
                        id.index,
                    });
                    break;
                }
            }
        }

        /// Skip past write_count SQL write entries in the body, returning the
        /// offset where the dispatch section begins. Returns null on malformed data.
        pub fn skip_writes_section(body: []const u8, write_count: u8) ?usize {
            // A non-zero write_count requires at least one byte to parse;
            // zero writes return 0 without reading. Either way pos stays ≤ body.len.
            // Both branches occur in normal operation: completion entries
            // legitimately carry zero writes (the original mutation already
            // wrote them); regular mutation entries always carry writes.
            stdx.maybe(write_count == 0);
            if (write_count > 0) assert(body.len > 0);
            var pos: usize = 0;
            for (0..write_count) |_| {
                // sql: [u16 BE sql_len][sql_bytes]
                if (pos + 2 > body.len) return null;
                const sql_len = std.mem.readInt(u16, body[pos..][0..2], .big);
                pos += 2 + sql_len;
                if (pos >= body.len) return null;

                // params: [u8 param_count][params...]
                const param_count = body[pos];
                pos += 1;
                pos = protocol.skip_params(body, pos, param_count) orelse return null;
            }
            assert(pos <= body.len);
            return pos;
        }

        pub fn deinit(wal: *Wal) void {
            assert(wal.fd > 0);
            std.posix.close(wal.fd);
            wal.* = undefined;
        }

        /// Assemble a mutation's entry (writes + optional dispatches).
        /// It is written by `commit_prepared`.
        pub fn prepare_writes(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            writes_data: []const u8,
            write_count: u8,
            dispatches_data: []const u8,
            dispatch_count: u8,
            revoke: ?revocations.Cutoff,
            buf: []u8,
        ) void {
            assert(operation.is_mutation());
            assert(wal.op > 0);
            assert(dispatch_count <= constants.dispatches_per_handle_max);
            // Buffer must hold the full entry — header plus the body's sections.
            const record_len: usize = if (revoke == null) 0 else revocations.record_size;
            assert(buf.len >= @sizeOf(EntryHeader) + writes_data.len + dispatches_data.len +
                record_len);
            var hdr = EntryHeader{
                .entry_len = undefined, // set by entry_prepare
                .checksum = 0,
                .parent = wal.parent,
                .op = wal.op,
                .timestamp = timestamp,
                .completes_op = 0,
                .operation = @intFromEnum(operation),
                .write_count = write_count,
                .dispatch_count = dispatch_count,
                .entry_flags = .normal,
            };
            wal.entry_prepare(&hdr, writes_data, dispatches_data, revoke, buf);
        }

        /// Assemble the entry of an operation submitted for a worker's
        /// run: the operation it named (`completion`), or its failure
        /// operation (`completion_failure`). Carries the writes, the
        /// dispatches it made, and the dispatch it ends. It is written
        /// by `commit_prepared`.
        pub fn prepare_completion(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            writes_data: []const u8,
            write_count: u8,
            dispatches_data: []const u8,
            dispatch_count: u8,
            completes: pd.DispatchId,
            flags: EntryFlags,
            revoke: ?revocations.Cutoff,
            buf: []u8,
        ) void {
            assert(operation.is_mutation());
            assert(flags.in_transaction());
            assert(completes.valid());
            assert(completes.op < wal.op);
            assert(dispatch_count <= constants.dispatches_per_handle_max);
            var hdr = EntryHeader{
                .entry_len = undefined,
                .checksum = 0,
                .parent = wal.parent,
                .op = wal.op,
                .timestamp = timestamp,
                .completes_op = completes.op,
                .completes_index = completes.index,
                .operation = @intFromEnum(operation),
                .write_count = write_count,
                .dispatch_count = dispatch_count,
                .entry_flags = flags,
            };
            wal.entry_prepare(&hdr, writes_data, dispatches_data, revoke, buf);
        }

        /// Write the prepared entry, inside the transaction it
        /// records and after that transaction's SQL succeeded. This
        /// is the one place the order is made:
        ///
        /// 1. An entry that dispatches or completes a worker first
        ///    moves the marker to its own place, in the transaction
        ///    (`Storage.log_marker_advance`). Any other entry does not
        ///    touch the database.
        /// 2. The entry is written to the file. One that dispatches or
        ///    completes a worker is synced, with everything before it:
        ///    after a machine failure the database may hold its
        ///    transaction only if the log holds its entry. Without the
        ///    sync, a dispatch the database committed could be lost
        ///    from the log and never run nor end, and an operation that
        ///    resolved a dispatch could be lost from it and its
        ///    dispatch end again: a second record of one failure. Any
        ///    other entry is not synced: its writes are in the
        ///    database, which is their record.
        /// 3. The caller commits, and says so (`transaction_committed`).
        ///
        /// `marker_refused`: the marker could not be written. Nothing
        /// was logged and the caller rolls back. `log_off`: the entry
        /// dispatches or completes a worker, and the file takes no
        /// writes, or its write failed now: the caller rolls back, so
        /// that nothing worker-related commits without its entry
        /// (`docs/internal/decision-wal-dispatch-crash.md`, part D of
        /// the worker gaps). A failed write of any other entry is not a
        /// failure of the transaction (`disabled`): its writes are in
        /// the database, which is their record.
        pub fn commit_prepared(wal: *Wal, storage: anytype, buf: []const u8) CommitPrepared {
            const prepared = wal.prepared.?;
            assert(prepared.op == wal.op);
            assert(wal.op_uncommitted == 0);
            assert(storage.in_transaction());
            if (prepared.worker and wal.disabled) {
                // Not given a place: nothing of it is anywhere.
                wal.prepared = null;
                return .log_off;
            }
            if (prepared.worker) {
                if (!storage.log_marker_advance(prepared.op, prepared.checksum)) {
                    wal.prepared = null;
                    return .marker_refused;
                }
            }
            wal.entry_write(buf);
            if (prepared.worker and wal.disabled) {
                // Its own write failed: it took its place unwritten, and
                // the marker moved with the transaction that rolls back.
                assert(wal.op_unwritten_first == prepared.op);
                return .log_off;
            }
            if (prepared.worker and !wal.sync()) {
                // Its sync failed: whether it is on the disk is not known,
                // and it is rolled back as if its write had failed. A
                // copy the kernel still holds is past the marker at the
                // next start, and set aside.
                assert(wal.disabled);
                assert(wal.op_unwritten_first <= prepared.op);
                assert(wal.op == prepared.op + 1);
                return .log_off;
            }
            if (prepared.worker) assert(wal.op_synced == wal.op);
            wal.op_uncommitted = prepared.op;
            wal.op_uncommitted_worker = prepared.worker;
            return .written;
        }

        /// Sync the file: every byte written so far is on the disk
        /// when it returns true. False when the sync failed: the log
        /// is off from then on (`disabled`), the entries since the last
        /// sync that succeeded in doubt (`op_unwritten_first`).
        ///
        /// It blocks the event loop, as every write to the log does
        /// (`write_all`): the server makes it only for a worker's
        /// entries (`commit_prepared`, `ends_sync`), never for an
        /// ordinary request's.
        fn sync(wal: *Wal) bool {
            assert(!wal.disabled);
            assert(wal.prepared == null);
            assert(wal.size_synced <= wal.size);
            assert(wal.op_synced <= wal.op);
            fs_sync(wal.fd) catch |err| {
                log.mark.warn("sync failed ({}) at op {d}: the server keeps running without " ++
                    "its log, as after a write that failed, and the entries from op {d} on are " ++
                    "not known to be on the disk", .{ err, wal.op, wal.op_synced });
                assert(wal.op > wal.op_synced);
                wal.disabled = true;
                wal.sync_wanted = false;
                wal.op_unwritten_first = wal.op_synced;
                wal.entries_unwritten = wal.op - wal.op_synced;
                return false;
            };
            wal.size_synced = wal.size;
            wal.op_synced = wal.op;
            wal.sync_wanted = false;
            wal.syncs += 1;
            return true;
        }

        /// Sync the runs' ends written since the last sync (entries 3
        /// and 5, `sync_wanted`), all of them at once: the server calls
        /// it at the end of each tick (`Workers.ends_sync`), so that an
        /// end is on the disk within a tick of the server learning it.
        /// A worker's transaction in between synced them already
        /// (`commit_prepared`), and none is made.
        pub fn ends_sync(wal: *Wal) void {
            assert(wal.prepared == null);
            assert(wal.op_uncommitted == 0);
            if (!wal.sync_wanted) return;
            assert(!wal.disabled);
            _ = wal.sync();
            assert(!wal.sync_wanted);
        }

        pub const CommitPrepared = enum { written, marker_refused, log_off };

        /// The transaction of the entry last written has committed.
        /// A mutation that logged nothing (no writes, no workers)
        /// commits too.
        pub fn transaction_committed(wal: *Wal) void {
            assert(wal.prepared == null);
            stdx.maybe(wal.op_uncommitted == 0);
            if (wal.op_uncommitted != 0) assert(wal.op_uncommitted == wal.op - 1);
            // Pair with `commit_prepared`: a worker's entry was on the
            // disk before its COMMIT, and nothing was written since.
            if (wal.op_uncommitted_worker) {
                assert(wal.op_uncommitted != 0);
                assert(wal.op_synced == wal.op);
                assert(wal.size_synced == wal.size);
            }
            wal.op_uncommitted = 0;
            wal.op_uncommitted_worker = false;
        }

        /// A transaction is rolled back only before its entry is
        /// written: afterwards there is the COMMIT and nothing else,
        /// and a COMMIT that fails stops the process.
        pub fn transaction_rolled_back(wal: *const Wal) void {
            assert(wal.prepared == null);
            assert(wal.op_uncommitted == 0);
            assert(!wal.op_uncommitted_worker);
        }

        /// Append the entry that ends a dispatch outside a transaction:
        /// its run named no operation (`run_named_none`). It belongs to
        /// no transaction and does not move the marker: the database
        /// knows nothing of it.
        pub fn append_dispatch_end(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            completes: pd.DispatchId,
            end: DispatchEnd,
            buf: []u8,
        ) void {
            const flags = end.flags();
            assert(flags == .run_named_none);
            assert(!flags.in_transaction());
            assert(completes.valid());
            assert(completes.op < wal.op);
            var hdr = EntryHeader{
                .entry_len = undefined,
                .checksum = 0,
                .parent = wal.parent,
                .op = wal.op,
                .timestamp = timestamp,
                .completes_op = completes.op,
                .completes_index = completes.index,
                .operation = @intFromEnum(operation),
                .write_count = 0,
                .dispatch_count = 0,
                .entry_flags = flags,
            };
            wal.entry_prepare(&hdr, "", "", null, buf);
            assert(!wal.prepared.?.worker);
            wal.entry_write(buf);
            // Synced before the server goes back to its loop (`ends_sync`).
            if (!wal.disabled) wal.sync_wanted = true;
        }

        /// Append the entry that says how the run of a dispatch ended
        /// (`run_ended`), outside any transaction: it moves no marker
        /// and resolves nothing. Written where the end is set, so that
        /// a restart submits what the run came to. Not written while the
        /// file takes no writes (it takes its place, as any entry): the
        /// end is then in memory only, and `no_answer` after a restart.
        pub fn append_run_ended(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            completes: pd.DispatchId,
            run_ended: RunEnded,
            buf: []u8,
        ) void {
            assert(operation.is_worker());
            assert(completes.valid());
            assert(completes.op < wal.op);
            assert(buf.len >= @sizeOf(EntryHeader) + RunEnded.size_max);
            var hdr = EntryHeader{
                .entry_len = undefined,
                .checksum = 0,
                .parent = wal.parent,
                .op = wal.op,
                .timestamp = timestamp,
                .completes_op = completes.op,
                .completes_index = completes.index,
                .operation = @intFromEnum(operation),
                .write_count = 0,
                .dispatch_count = 0,
                .entry_flags = .run_ended,
            };
            var body: [RunEnded.size_max]u8 = undefined;
            const body_len = run_ended.write(&body);
            wal.entry_prepare(&hdr, body[0..body_len], "", null, buf);
            assert(!wal.prepared.?.worker);
            wal.entry_write(buf);
            // Synced before the server goes back to its loop (`ends_sync`).
            if (!wal.disabled) wal.sync_wanted = true;
        }

        /// Shared entry assembly: header + body sections → checksum.
        fn entry_prepare(
            wal: *Wal,
            hdr: *EntryHeader,
            section_a: []const u8,
            section_b: []const u8,
            revoke: ?revocations.Cutoff,
            buf: []u8,
        ) void {
            assert(wal.op > 0);
            assert(hdr.op == wal.op);
            assert(wal.prepared == null);
            assert(hdr.revoke == 0);
            if (revoke) |cutoff| {
                assert(hdr.entry_flags == .normal or hdr.entry_flags.in_transaction());
                assert(cutoff.user != 0);
                assert(cutoff.before_ms > 0);
                hdr.revoke = 1;
            }
            // The entry before this one is committed: were it not, a
            // crash now would leave two entries the database does not
            // hold, and recovery reads the first as the last.
            assert(wal.op_uncommitted == 0);

            if (wal.disabled) {
                wal.prepared = .{
                    .op = wal.op,
                    .checksum = 0,
                    .entry_len = 0,
                    .worker = hdr.worker_related(),
                };
                return;
            }

            const record_len: usize = if (revoke == null) 0 else revocations.record_size;
            const body_len = section_a.len + section_b.len + record_len;
            const entry_len: u32 = @intCast(@sizeOf(EntryHeader) + body_len);
            assert(entry_len <= buf.len);
            hdr.entry_len = entry_len;

            // Assemble entry in buf: header + sections.
            stdx.copy_disjoint(.exact, u8, buf[0..@sizeOf(EntryHeader)], std.mem.asBytes(hdr));
            if (section_a.len > 0) {
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    buf[@sizeOf(EntryHeader)..][0..section_a.len],
                    section_a,
                );
            }
            if (section_b.len > 0) {
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    buf[@sizeOf(EntryHeader) + section_a.len ..][0..section_b.len],
                    section_b,
                );
            }
            if (revoke) |cutoff| {
                const record = buf[entry_len - revocations.record_size ..];
                revocations.record_write(record[0..revocations.record_size], cutoff);
            }

            // Compute checksum over everything after the checksum field.
            const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
            hdr.checksum = cs.checksum(buf[checksum_offset..entry_len]);

            // Pair-assertion (write side): every non-zero entry produces
            // a non-zero checksum, anchoring the parent chain. The
            // matching read-side assertion lives in `scan_entries`.
            // A zero checksum here means our checksum function is broken
            // OR the body is empty AND zero-prefix-collides with
            // Aegis-128L's all-zero output — neither should happen.
            assert(hdr.checksum != 0);
            assert(hdr.parent != 0); // chained from root_entry's non-zero checksum.

            // Write checksum back into buf.
            stdx.copy_disjoint(
                .exact,
                u8,
                buf[@offsetOf(EntryHeader, "checksum")..][0..@sizeOf(u128)],
                std.mem.asBytes(&hdr.checksum),
            );
            wal.prepared = .{
                .op = wal.op,
                .checksum = hdr.checksum,
                .entry_len = entry_len,
                .worker = hdr.worker_related(),
            };
        }

        /// Write the prepared entry to the file, or count it when the
        /// file takes no writes.
        fn entry_write(wal: *Wal, buf: []const u8) void {
            defer if (constants.verify) wal.invariants();

            const prepared = wal.prepared.?;
            wal.prepared = null;
            assert(prepared.op == wal.op);

            if (wal.disabled) {
                wal.entry_unwritten();
                return;
            }
            assert(prepared.checksum != 0);
            assert(prepared.entry_len <= buf.len);

            write_all(wal.fd, buf[0..prepared.entry_len]) catch |err| {
                log.mark.warn("write failed ({}) at op {d}: the server keeps running without " ++
                    "its log, and nothing more is written to it until the server is " ++
                    "started again. Until then: a request whose handler dispatches a " ++
                    "worker is refused, nothing of it applied; no worker runs, and nothing " ++
                    "is submitted for one that ended, so that nothing of a worker's is " ++
                    "committed without its entry: each waits for the restart (a run out " ++
                    "now ends no_answer there); and the log holds no write from op {d} on. " ++
                    "The next start reports worker work that is missing from it", .{
                    err,
                    wal.op,
                    wal.op,
                });
                wal.disabled = true;
                wal.sync_wanted = false;
                wal.op_unwritten_first = wal.op;
                wal.entry_unwritten();
                return;
            };

            wal.parent = prepared.checksum;
            wal.op += 1;
            wal.size += prepared.entry_len;
        }

        /// An entry that is not written takes its place all the same.
        fn entry_unwritten(wal: *Wal) void {
            assert(wal.disabled);
            assert(wal.op_unwritten_first > 0);
            assert(wal.op == wal.op_unwritten_first + wal.entries_unwritten);
            wal.entries_unwritten += 1;
            wal.op += 1;
        }

        pub fn invariants(wal: *const Wal) void {
            assert(wal.fd > 0);
            assert(wal.op > 0);
            assert(wal.parent != 0);
            if (wal.prepared) |prepared| assert(prepared.op == wal.op);
            if (wal.op_uncommitted != 0) assert(wal.op_uncommitted == wal.op - 1);
            if (wal.op_uncommitted_worker) assert(wal.op_uncommitted != 0);
            assert(wal.size >= @sizeOf(RootEntry));
            assert(wal.size_synced <= wal.size);
            assert(wal.op_synced <= wal.op);
            if (wal.op_synced == wal.op) assert(wal.size_synced == wal.size);
            if (wal.sync_wanted) {
                assert(!wal.disabled);
                assert(wal.op_synced < wal.op);
            }
            if (wal.disabled) {
                assert(wal.op_unwritten_first > 0);
                assert(wal.entries_unwritten > 0);
                assert(wal.op == wal.op_unwritten_first + wal.entries_unwritten);
            } else {
                assert(wal.op_unwritten_first == 0);
                assert(wal.entries_unwritten == 0);
            }
        }

        fn write_all(
            fd: std.posix.fd_t,
            bytes: []const u8,
        ) (std.posix.WriteError || error{WroteNothing})!void {
            assert(fd > 0);
            assert(bytes.len > 0);
            var written: usize = 0;
            while (written < bytes.len) {
                const n = try std.posix.write(fd, bytes[written..]);
                if (n == 0) return error.WroteNothing;
                written += n;
            }
        }
    };
}
