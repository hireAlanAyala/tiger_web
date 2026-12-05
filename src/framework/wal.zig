//! Write-ahead log — append-only event log of committed mutations.
//!
//! **One role: durable event log.** Each entry records one mutation's
//! effects — SQL writes plus any worker dispatches it declared — along
//! with the kind of event (normal / completion / dead_dispatch). Replay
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
//!   - normal        — mutation: SQL writes + optional dispatches
//!   - completion    — a worker's completion handler committed: its SQL
//!                     writes, the dispatches it made, and which dispatch
//!                     it ends (completes_op, completes_index)
//!   - dead_dispatch — a dispatch that will not complete (deadline, or
//!                     its completion could not commit)
//!
//! A dispatch is known by the entry that recorded it and its place
//! among that entry's dispatches: (op, index). One handler can dispatch
//! several workers, and they share an entry.
//!
//! Entry header: 80 bytes (extern struct, no padding).
//!   [u128 checksum]       Aegis128L over everything after checksum
//!   [u128 parent]         previous entry's checksum (hash chain)
//!   [u64 op]              sequential counter
//!   [i64 timestamp]       wall clock from set_time()
//!   [u64 completes_op]    dispatch op this entry resolves (0 = none)
//!   [u32 entry_len]       total bytes including this header
//!   [u16 operation]       Operation enum value
//!   [u8 write_count]      number of SQL write statements
//!   [u8 dispatch_count]   number of worker dispatch entries
//!   [u8 entry_flags]      0=normal, 1=completion, 2=dead_dispatch
//!   [u8 completes_index]  with completes_op: which of that entry's dispatches
//!   [u8 version]          `format_version`, in every entry
//!   [13 bytes reserved]   zero
//!
//! Body: variable-size, two sections in order.
//!   [writes...]           write_count × { u16 sql_len, sql, u8 param_count, params }
//!   [dispatches...]       dispatch_count × { u8 name_len, name, u16 args_len, args }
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
//! **No fsync — dispatch is best-effort.** The kernel flushes on its
//! own schedule. If the process crashes after SQLite commits but before
//! the WAL entry reaches disk, the dispatch is lost. The SQL writes
//! survive (SQLite fsyncs), but no worker runs. The application
//! recovers orphans via schema-level checks (e.g., orders stuck in
//! "processing"). See docs/internal/decision-wal-dispatch-crash.md.
//!
//! **Why not input replay?** TigerBeetle stores inputs because replay
//! IS the replication protocol. We don't replicate. SQLite handles
//! crash recovery. This log is for replay/debug and dispatch recovery.
//!
//! **Append ordering:** DB first, then WAL. A missing entry is obvious
//! and safe (detectable gap). A phantom entry is silent and dangerous
//! (WAL lies).

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const cs = @import("checksum.zig");
const pd = @import("pending_dispatch.zig");
const protocol = @import("protocol.zig");
const constants = @import("constants.zig");

const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.wal));

/// Maximum WAL entry size: header + worst-case SQL writes.
/// Exported so the server can size its scratch buffer.
/// The actual max depends on protocol constants — but since the WAL
/// is in the framework (no protocol dependency), we use a fixed bound
/// and the server asserts it's sufficient at comptime.
pub const entry_max = 256 * 1024;

/// Entry flags — distinguishes normal mutations from completion/dead-dispatch entries.
pub const EntryFlags = enum(u8) {
    normal = 0, // regular mutation (writes only, or writes + dispatches)
    completion = 1, // completion entry (references dispatch via completes_op)
    dead_dispatch = 2, // deadline expiry (references dispatch via completes_op)
};

/// The layout of an entry: this header and the two body sections. It
/// changes whenever a byte of either means something else. Version 1
/// is the first to be numbered: the 80-byte header with a two-byte
/// operation.
pub const format_version: u8 = 1;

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
    /// `format_version`. The root entry carries it too, so a log in
    /// another version's layout does not begin with this version's
    /// root and is refused whole (`error.NotALog`), not misread.
    version: u8 = format_version, // 1 byte, @66
    /// Zero. Room for the header to grow without moving a field.
    reserved: [13]u8 = [_]u8{0} ** 13, // 13 bytes, @67

    comptime {
        // Fields: 16+16+8+8+8+4+2+1+1+1+1+1+13 = 80 bytes, no tail padding.
        assert(@sizeOf(EntryHeader) == 80);
        assert(@offsetOf(EntryHeader, "operation") == 60);
        assert(@offsetOf(EntryHeader, "completes_index") == 65);
        assert(@offsetOf(EntryHeader, "version") == 66);
        assert(@offsetOf(EntryHeader, "reserved") == 67);
        assert(stdx.no_padding(EntryHeader));
    }

    /// The dispatch a completion or dead-dispatch entry resolves.
    pub fn completes(self: *const EntryHeader) pd.DispatchId {
        assert(self.entry_flags != .normal);
        return .{ .op = self.completes_op, .index = self.completes_index };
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
    return struct {
        const Wal = @This();
        fd: std.posix.fd_t,
        /// The place the next entry takes. It advances with every
        /// entry, written or not: see `disabled`.
        op: u64,
        parent: u128,
        /// A write to the file failed, and from then on nothing is
        /// written to it by this process: the server runs on without
        /// its log (owner, 2026-12-05; TigerBeetle stops here, and a
        /// cluster carries on without the replica, which one server
        /// cannot). Every entry still takes its place: `op` goes on
        /// counting, because a dispatch is known by the place of its
        /// entry, and two entries with one place would be two
        /// dispatches with one identity.
        ///
        /// The file ends before `op_unwritten_first`. What that costs
        /// is in `decision-wal-dispatch-crash.md`.
        disabled: bool,
        /// The place of the first entry that was not written; 0 while
        /// the log is being written.
        op_unwritten_first: u64,
        /// How many entries took a place and were not written.
        entries_unwritten: u64,

        // Root entry — deterministic sentinel at op 0.
        // Operation .root, zero writes. Checksum anchors the chain.
        pub fn root_entry() EntryHeader {
            var hdr = EntryHeader{
                .entry_len = @sizeOf(EntryHeader),
                .checksum = 0,
                .parent = 0,
                .op = 0,
                .timestamp = 0,
                .completes_op = 0,
                .operation = @intFromEnum(@as(Operation, .root)),
                .write_count = 0,
            };
            const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
            const bytes = std.mem.asBytes(&hdr);
            hdr.checksum = cs.checksum(bytes[checksum_offset..]);
            // The root's checksum anchors the parent chain — a zero
            // checksum would clash with the uninitialized disk region.
            assert(hdr.checksum != 0);
            return hdr;
        }

        pub const PendingIndex = pd.PendingIndexType(constants.in_flight_workers_max);

        /// The format this log reads and writes, for whoever reports
        /// `error.NotALog`.
        pub const entry_format_version = format_version;

        /// Static recovery buffer — avoids heap allocation during init.
        /// Sized to entry_max (256KB). Used only during recovery scan.
        var recovery_buffer: [entry_max]u8 align(@alignOf(EntryHeader)) = undefined;

        /// Recovery state returned by scan_entries.
        const RecoveryResult = struct {
            op: u64,
            parent: u128,
        };

        /// Initialize a WAL from the given path. If `pending` is non-null,
        /// the recovery scan populates the pending dispatch index.
        ///
        /// `error.NotALog`: the file exists and does not begin with the
        /// root entry. It is left as it is. (It used to be deleted and a
        /// new log begun: whatever was at the path was destroyed.)
        pub fn init(path: [:0]const u8, pending: ?*PendingIndex) error{NotALog}!Wal {
            assert(path.len > 0);
            const fd = std.posix.open(
                path,
                .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
                0o644,
            ) catch |err| {
                log.err("open failed: {}", .{err});
                @panic("wal: failed to open file");
            };

            const stat = std.posix.fstat(fd) catch |err| {
                log.err("fstat failed: {}", .{err});
                @panic("wal: failed to stat file");
            };
            const file_size: u64 = @intCast(stat.size);

            const result = if (file_size > 0)
                recover(path, fd, file_size, pending) catch |err| {
                    std.posix.close(fd);
                    return err;
                }
            else
                create_new(fd);

            var wal = Wal{
                .fd = fd,
                .op = result.op,
                .parent = result.parent,
                .disabled = false,
                .op_unwritten_first = 0,
                .entries_unwritten = 0,
            };
            wal.invariants();
            return wal;
        }

        /// Create a new WAL file — write the root entry.
        fn create_new(fd: std.posix.fd_t) RecoveryResult {
            assert(fd > 0);
            const root_hdr = root_entry();
            write_all(fd, std.mem.asBytes(&root_hdr)) catch |err| {
                log.err("root write failed: {}", .{err});
                @panic("wal: failed to write root entry");
            };
            log.info("created new WAL", .{});
            // First user op is 1; op 0 is the root sentinel.
            return .{ .op = 1, .parent = root_hdr.checksum };
        }

        /// Recover an existing WAL — verify root, scan entries.
        fn recover(
            path: [:0]const u8,
            fd: std.posix.fd_t,
            file_size: u64,
            pending: ?*PendingIndex,
        ) error{NotALog}!RecoveryResult {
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

            if (root_unfinished(read_fd, file_size)) {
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
                return create_new(fd);
            }

            if (!verify_root(read_fd)) {
                log.warn("{s}: not a write-ahead log of this server: it does not begin " ++
                    "with the root entry. The file is left as it is", .{path});
                return error.NotALog;
            }

            return scan_entries(read_fd, fd, file_size, pending);
        }

        /// The file is shorter than a root entry and is the beginning of
        /// one: a log whose creation was cut short. Any other short file
        /// is not ours.
        fn root_unfinished(read_fd: std.posix.fd_t, file_size: u64) bool {
            assert(read_fd > 0);
            assert(file_size > 0);
            if (file_size >= @sizeOf(EntryHeader)) return false;
            var prefix: [@sizeOf(EntryHeader)]u8 = undefined;
            const read = std.posix.pread(read_fd, prefix[0..file_size], 0) catch return false;
            if (read != file_size) return false;
            const expected = root_entry();
            return std.mem.eql(u8, prefix[0..read], std.mem.asBytes(&expected)[0..read]);
        }

        /// Verify the root entry matches the expected deterministic sentinel.
        fn verify_root(read_fd: std.posix.fd_t) bool {
            assert(read_fd > 0);
            var root_buf: [@sizeOf(EntryHeader)]u8 align(@alignOf(EntryHeader)) = undefined;
            const root_n = std.posix.pread(read_fd, &root_buf, 0) catch 0;
            if (root_n < @sizeOf(EntryHeader)) return false;

            // Every byte: the root entry is a constant, so anything else
            // at the start of the file is not it.
            const expected = root_entry();
            assert(expected.checksum != 0);
            return std.mem.eql(u8, &root_buf, std.mem.asBytes(&expected));
        }

        /// Forward-scan all entries, verify checksums + parent chain,
        /// rebuild pending dispatch index, truncate corrupt tail.
        fn scan_entries(
            read_fd: std.posix.fd_t,
            write_fd: std.posix.fd_t,
            file_size: u64,
            pending: ?*PendingIndex,
        ) RecoveryResult {
            assert(read_fd > 0);
            assert(write_fd > 0);
            assert(file_size >= @sizeOf(EntryHeader)); // root entry must fit
            const expected_root = root_entry();
            var scan_offset: u64 = 0;
            var last_valid_checksum: u128 = expected_root.checksum;
            var last_valid_op: u64 = 0;
            var last_valid_end: u64 = @sizeOf(EntryHeader);
            var entries_read: u64 = 0;
            const entry_buf = &recovery_buffer;

            while (scan_offset < file_size) {
                const n = std.posix.pread(
                    read_fd,
                    entry_buf[0..@sizeOf(EntryHeader)],
                    scan_offset,
                ) catch break;
                if (n < @sizeOf(EntryHeader)) break;

                const hdr: *const EntryHeader = @ptrCast(@alignCast(entry_buf.ptr));
                if (hdr.entry_len < @sizeOf(EntryHeader) or hdr.entry_len > entry_max) break;
                if (scan_offset + hdr.entry_len > file_size) break;

                const full_n = std.posix.pread(
                    read_fd,
                    entry_buf[0..hdr.entry_len],
                    scan_offset,
                ) catch break;
                if (full_n != hdr.entry_len) break;

                if (hdr.parent != last_valid_checksum and entries_read > 0) break;

                const checksum_offset = @offsetOf(EntryHeader, "checksum") + @sizeOf(u128);
                const computed = cs.checksum(entry_buf[checksum_offset..hdr.entry_len]);
                if (computed != hdr.checksum) break;
                // Written as zero by every version that writes this
                // header; anything else was not written by one.
                if (!stdx.zeroed(&hdr.reserved)) break;
                if (hdr.version != format_version) break;

                // Pair-assertion (read side): every accepted entry has a
                // non-zero checksum, anchoring the chain. Matches the
                // write-side assertion in `append_entry`. The root
                // entry (entries_read == 0) intentionally has parent=0;
                // every subsequent entry's parent is a prior checksum
                // and thus non-zero.
                assert(hdr.checksum != 0);
                if (entries_read > 0) assert(hdr.parent != 0);

                if (pending) |idx| {
                    recover_dispatches(idx, hdr, entry_buf[0..hdr.entry_len]);
                }

                last_valid_checksum = hdr.checksum;
                last_valid_op = hdr.op;
                entries_read += 1;
                last_valid_end = scan_offset + hdr.entry_len;
                scan_offset += hdr.entry_len;
            }

            if (last_valid_end < file_size) {
                log.warn("truncating {d} corrupt bytes at tail", .{file_size - last_valid_end});
                std.posix.ftruncate(write_fd, last_valid_end) catch {};
            }
            log.info("recovered: entries={d} next_op={d}", .{ entries_read, last_valid_op + 1 });

            return .{ .op = last_valid_op + 1, .parent = last_valid_checksum };
        }

        /// Parse dispatch/completion/dead entries and update the pending index.
        /// Called during init() recovery scan for each valid entry.
        fn recover_dispatches(
            idx: *PendingIndex,
            hdr: *const EntryHeader,
            entry_data: []const u8,
        ) void {
            assert(entry_data.len == hdr.entry_len);
            assert(entry_data.len >= @sizeOf(EntryHeader));
            // Switch on raw u8 — entry_flags is read from disk (untrusted).
            // Exhaustive enum switch would be UB on corrupt values outside 0/1/2.
            switch (@intFromEnum(hdr.entry_flags)) {
                @intFromEnum(EntryFlags.normal) => {
                    recover_entry_dispatches(idx, hdr, entry_data);
                },
                @intFromEnum(EntryFlags.completion) => {
                    const completes = recover_completes(hdr) orelse return;
                    idx.resolve(completes, .completed);
                    // A completion handler may have dispatched the next
                    // worker: its entry carries dispatches of its own.
                    recover_entry_dispatches(idx, hdr, entry_data);
                },
                @intFromEnum(EntryFlags.dead_dispatch) => {
                    const completes = recover_completes(hdr) orelse return;
                    idx.resolve(completes, .dead);
                },
                else => {
                    log.warn(
                        "unknown entry_flags={d} at op={d}, skipping",
                        .{ @intFromEnum(hdr.entry_flags), hdr.op },
                    );
                    return;
                },
            }
        }

        /// The dispatch a completion or dead-dispatch entry resolves, or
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
            const body = entry_data[@sizeOf(EntryHeader)..hdr.entry_len];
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
                for (0..param_count) |_| {
                    if (pos >= body.len) return null;
                    const tag = body[pos];
                    pos += 1;
                    switch (tag) {
                        0x01, 0x02 => pos += 8, // integer, float
                        0x03, 0x04 => { // text, blob
                            if (pos + 2 > body.len) return null;
                            const vlen = std.mem.readInt(u16, body[pos..][0..2], .big);
                            pos += 2 + vlen;
                        },
                        0x05 => {}, // null
                        else => return null,
                    }
                }
            }
            return pos;
        }

        pub fn deinit(wal: *Wal) void {
            assert(wal.fd > 0);
            std.posix.close(wal.fd);
            wal.* = undefined;
        }

        /// Append a mutation entry to the WAL (writes + optional dispatches).
        pub fn append_writes(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            writes_data: []const u8,
            write_count: u8,
            dispatches_data: []const u8,
            dispatch_count: u8,
            buf: []u8,
        ) void {
            assert(operation.is_mutation());
            assert(wal.op > 0);
            assert(dispatch_count <= constants.dispatches_per_handle_max);
            // Buffer must hold the full entry — header plus both body sections.
            assert(buf.len >= @sizeOf(EntryHeader) + writes_data.len + dispatches_data.len);
            var hdr = EntryHeader{
                .entry_len = undefined, // set by append_entry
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
            wal.append_entry(&hdr, writes_data, dispatches_data, buf);
        }

        /// Append a completion entry: a worker's completion handler
        /// committed. Carries its writes, the dispatches it made, and
        /// the dispatch it ends.
        pub fn append_completion(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            writes_data: []const u8,
            write_count: u8,
            dispatches_data: []const u8,
            dispatch_count: u8,
            completes: pd.DispatchId,
            buf: []u8,
        ) void {
            assert(operation.is_mutation());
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
                .entry_flags = .completion,
            };
            wal.append_entry(&hdr, writes_data, dispatches_data, buf);
        }

        /// Append a dead-dispatch entry — marks a dispatch resolved-dead (deadline).
        pub fn append_dead_dispatch(
            wal: *Wal,
            operation: Operation,
            timestamp: i64,
            completes: pd.DispatchId,
            buf: []u8,
        ) void {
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
                .entry_flags = .dead_dispatch,
            };
            wal.append_entry(&hdr, "", "", buf);
        }

        /// Shared entry assembly: header + body sections → checksum → write.
        fn append_entry(
            wal: *Wal,
            hdr: *EntryHeader,
            section_a: []const u8,
            section_b: []const u8,
            buf: []u8,
        ) void {
            assert(wal.op > 0);
            defer if (constants.verify) wal.invariants();

            if (wal.disabled) {
                wal.entry_unwritten();
                return;
            }

            const body_len = section_a.len + section_b.len;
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

            // Write entry to file.
            write_all(wal.fd, buf[0..entry_len]) catch |err| {
                log.mark.warn("write failed ({}) at op {d}: the server keeps running without " ++
                    "its log, and nothing more is written to it until the server is " ++
                    "started again. Until then: a worker dispatched from now on runs, but " ++
                    "is lost if the server stops before it has finished; a worker that " ++
                    "finishes is not recorded as finished, so one dispatched before now " ++
                    "runs again after a restart; and the log holds no write from op {d} " ++
                    "on, without saying so", .{ err, wal.op, wal.op });
                wal.disabled = true;
                wal.op_unwritten_first = wal.op;
                wal.entry_unwritten();
                return;
            };

            wal.parent = hdr.checksum;
            wal.op += 1;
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
