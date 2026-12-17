//! Worker dispatch — concurrent CALL/RESULT over shared memory.
//!
//! Manages a separate SHM region for worker dispatch (distinct from
//! the HTTP request ShmBus). The server sends CALLs when dispatching
//! workers, and polls for RESULTs when workers complete.
//!
//! Same SHM layout as ShmBus (SlotHeader, SlotPair, RegionHeader,
//! Region), same CRC convention, same seq protocol. Leading 24 bytes
//! of SlotHeader and the RegionHeader are the shared substrate — see
//! framework/shm_layout.zig.
//!
//! **Why a separate region, not multiplexed into ShmBus.** The two
//! transports look identical at the byte layout but diverge on
//! semantics:
//!
//!   - ShmBus: HTTP request dispatch. Bounded latency (handler must
//!     finish within a request deadline), strict write ordering
//!     (CALL → RESULT is a pair, no re-use of a slot until RESULT is
//!     consumed), and the slot is pinned 1:1 to a pipeline slot. The
//!     SlotHeader carries an explicit `slot_state` enum because the
//!     lifecycle is short-lived and crash-safety depends on it.
//!   - Worker dispatch: background work. Unbounded latency (a worker
//!     may block on an external API for seconds), no write ordering
//!     requirement, and the slot is pinned 1:1 to a WAL dispatch entry
//!     so the server knows which pending dispatch a RESULT completes.
//!     Lifecycle lives in `Entry.State` on the server side. What the
//!     slot says is one thing: which sidecar process its CALL is for
//!     (`SlotHeader.owner`), or that it holds none.
//!
//! **The server owns a worker's state; a sidecar process runs what it
//! is given.** A process runs a CALL only if the slot names it, and the
//! server takes the name away the moment the worker's run is over
//! (answered, past its deadline, or its process gone). So a process
//! that starts later finds nothing left over to run, and two processes
//! never run one worker. What happens to a worker whose process ended
//! is the server's decision (`Server.workers_of_ended_process`), not a
//! consequence of what bytes were left in the slot.
//!
//! Multiplexing would force one lifecycle model onto the other — the
//! HTTP path would pay the cost of Entry.State indirection, or the
//! worker path would pay the cost of slot_state round-trips. Two
//! regions with a shared substrate (shm_layout) is the right primitive.
//!
//! Both sides busy-poll per-slot sequence numbers. No futex dependency.
//! (See shm_bus.zig header for why busy-poll, not io_uring FUTEX_WAIT.)

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const posix = std.posix;
const constants = @import("constants.zig");
const DispatchId = @import("pending_dispatch.zig").DispatchId;
const shm_layout = @import("shm_layout.zig");

const protocol = @import("protocol.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.worker_dispatch));

/// The frames are the request region's (`protocol.zig`): one layout,
/// one request id width. A worker's RESULT says less than a handler's:
/// it worked or it did not.
pub const ResultFlag = enum(u8) {
    success = 0x00,
    failure = 0x01,
};

comptime {
    assert(@intFromEnum(ResultFlag.success) == @intFromEnum(protocol.ResultFlag.success));
    assert(@intFromEnum(ResultFlag.failure) == @intFromEnum(protocol.ResultFlag.failure));
}

pub fn WorkerDispatchType(comptime max_entries: u8) type {
    return struct {
        const WorkerDispatch = @This();

        // =============================================================
        // SHM layout — identical to ShmBus, standalone to avoid
        // IoUring dependency. Same extern struct sizes.
        // =============================================================

        /// NOTE: No slot_state field — unlike shm_bus.zig's SlotHeader which
        /// has an explicit SlotState enum. Worker dispatch uses Entry.State for
        /// lifecycle tracking (free, in_flight, completed, stopping), not a
        /// shared-memory field. Different SHM region, different protocol. The shared leading
        /// 24 bytes are pair-asserted against shm_layout — drift there would
        /// silently break the TS sidecar reader.
        pub const SlotHeader = extern struct {
            server_seq: u32 = 0,
            sidecar_seq: u32 = 0,
            request_len: u32 = 0,
            response_len: u32 = 0,
            request_crc: u32 = 0,
            response_crc: u32 = 0,
            /// Where the request region keeps its state byte.
            _reserved: [8]u8 = [_]u8{0} ** 8,
            /// The sidecar process the CALL in this slot is for: the id
            /// it gave in READY. 0: there is no CALL to run here.
            /// Written by the server only, with the CALL and before
            /// `server_seq`; taken away when the worker's run is over.
            owner: u64 = 0,
            _pad: [24]u8 = [_]u8{0} ** 24,

            comptime {
                shm_layout.assert_slot_header_layout(SlotHeader);
            }
        };

        const slot_data_size = constants.frame_max;
        /// The largest CALL: tag, request id, name length, name, args.
        const call_size_max = 1 + 8 + 2 + constants.worker_name_max + constants.worker_args_max;

        pub const SlotPair = extern struct {
            header: SlotHeader,
            request: [slot_data_size]u8,
            response: [slot_data_size]u8,
        };

        pub const RegionHeader = shm_layout.RegionHeader;

        pub const Region = extern struct {
            header: RegionHeader,
            slots: [max_entries]SlotPair,

            comptime {
                assert(@sizeOf(Region) == 64 + @as(usize, max_entries) * @sizeOf(SlotPair));
            }
        };

        // =============================================================
        // Entry — per-slot worker dispatch state
        // =============================================================

        pub const Entry = struct {
            state: State = .free,
            /// Wide enough never to wrap, so a late frame from an
            /// earlier use of the slot can never match a later one
            /// (as the request region's: `decision-runtime-topology.md`,
            /// decision B).
            request_id: u64 = 0,
            /// Which dispatch this is: with `dispatch_index`, its entry
            /// in the pending index (`dispatch_id`).
            dispatch_op: u64 = 0,
            dispatch_index: u8 = 0,
            /// The worker process the run was given to
            /// (`SlotHeader.owner`). Kept after the run is over, until
            /// the entry is free: a process with an entry that is not
            /// free is not idle (`idle`, I7).
            owner: u64 = 0,
            /// The server's tick count when the CALL was sent: the
            /// run's timeout counts from it.
            dispatched_tick: u32 = 0,
            /// The server's tick count when its answer arrived: a
            /// RESULT, or the QUERY past its most that ended it
            /// (`poll_completions`). With `dispatched_tick`, how long its
            /// record says the run took (`failure_record.Duration`).
            answered_tick: u32 = 0,
            /// The worker's timeout, in ticks: its operation's, given
            /// by the server with the CALL (`dispatch`). Past it the
            /// caller ends the run (`expire_past_deadline`, `stop`).
            timeout_ticks: u32 = 0,
            /// What the RESULT said, when `completed` with
            /// `run_failure` none or threw: `protocol.WorkerResult`,
            /// whose slices are copied here (`result_data`).
            result_kind: ResultKind = .none,
            result_operation: protocol.OperationValue = 0,
            result_id: u128 = 0,
            /// A named operation's data, or the text the worker threw.
            result_data: [constants.worker_result_max]u8 = undefined,
            result_len: u16 = 0,
            /// How many queries the worker has been answered.
            queries: u8 = 0,
            /// The run's reference (`failure_record.zig`), in its log
            /// lines and its record when it does not return: set by the
            /// server once the CALL is out (`Server.Workers`). Each run
            /// has its own; in memory only, never in the log or a frame.
            reference: u128 = 0,
            /// Why the run failed: the server's refusals here are told
            /// apart from the worker's own failure, whose text is its
            /// result.
            run_failure: RunFailure = .none,
            /// When `stopping`: the tick `stop` was called and the
            /// grace the process has to answer. `stop_grace_ticks` is
            /// not zero exactly when `stopping`; the two are kept apart
            /// (not one deadline) so the comparison wraps as the tick
            /// count does.
            stop_tick: u32 = 0,
            stop_grace_ticks: u32 = 0,
            /// The grace passed and the server was asked to kill the
            /// process (`stop_overdue`): once (I9).
            kill_asked: bool = false,

            pub const ResultKind = enum(u8) { none, named, threw };

            pub const RunFailure = enum(u8) {
                none,
                /// The worker answered with the failure flag.
                threw,
                /// It asked more than `constants.worker_queries_max`.
                queries_too_many,
                /// Its RESULT is not a worker's
                /// (`protocol.parse_worker_result` refused it).
                answer_malformed,
            };

            pub fn dispatch_id(entry: *const Entry) DispatchId {
                assert(entry.state != .free);
                return .{ .op = entry.dispatch_op, .index = entry.dispatch_index };
            }

            pub fn result_data_slice(entry: *const Entry) []const u8 {
                assert(entry.state == .completed);
                assert(entry.result_len <= constants.worker_result_max);
                return entry.result_data[0..entry.result_len];
            }

            pub const State = enum(u8) {
                free = 0,
                /// The CALL is out; the worker has not answered.
                in_flight = 1,
                /// The worker answered (or failed in a way this side
                /// sees: `run_failure`). The answer waits here for the
                /// server to take it (`take_completed`, `release`).
                completed = 2,
                /// The run is over without an answer (its deadline):
                /// the slot no longer names the process, and the entry
                /// waits for the process to say it is free (an answer,
                /// not read), its close, or its kill. Never given to
                /// another dispatch until then.
                stopping = 3,
            };
        };

        // =============================================================
        // Dispatch state
        // =============================================================

        entries: [max_entries]Entry = [_]Entry{.{}} ** max_entries,
        next_request_id: u64 = 1,
        region: ?*Region = null,
        shm_fd: posix.fd_t = -1,
        server_seqs: [max_entries]u32 = [_]u32{0} ** max_entries,

        // =============================================================
        // Init / deinit
        // =============================================================

        /// Create the worker SHM region.
        pub fn create(self: *WorkerDispatch, name: []const u8) !void {
            assert(self.region == null);
            assert(name.len > 0);

            // Build null-terminated path: "/name"
            var path_buf: [128]u8 = undefined;
            const path = std.fmt.bufPrintZ(
                &path_buf,
                "/{s}",
                .{name},
            ) catch return error.NameTooLong;

            // Clean stale region.
            _ = std.c.shm_unlink(path.ptr);

            // Create shared memory — POSIX flags, cross-platform.
            const fd = std.c.shm_open(
                path.ptr,
                @bitCast(posix.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }),
                0o600,
            );
            if (fd < 0) return error.ShmOpenFailed;
            self.shm_fd = fd;

            posix.ftruncate(fd, @sizeOf(Region)) catch return error.FtruncateFailed;

            const ptr = posix.mmap(
                null,
                @sizeOf(Region),
                posix.PROT.READ | posix.PROT.WRITE,
                .{ .TYPE = .SHARED },
                fd,
                0,
            ) catch return error.MmapFailed;
            self.region = @ptrCast(@alignCast(ptr));

            // Zero the region, then write header fields.
            // Struct defaults don't apply to mmap'd memory.
            const region = self.region.?;
            @memset(@as([*]u8, @ptrCast(region))[0..@sizeOf(Region)], 0);
            region.header.slot_count = max_entries;
            region.header.frame_max = slot_data_size;

            log.info("worker shm: region={d}B, {d} slots", .{ @sizeOf(Region), max_entries });
        }

        pub fn deinit(self: *WorkerDispatch) void {
            if (self.region) |r| {
                const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(r));
                posix.munmap(ptr[0..@sizeOf(Region)]);
                self.region = null;
            }
            if (self.shm_fd >= 0) {
                posix.close(self.shm_fd);
                self.shm_fd = -1;
            }
        }

        /// Create a test-only instance backed by anonymous mmap (no /dev/shm).
        pub fn init_test() WorkerDispatch {
            var self = WorkerDispatch{};
            const ptr = posix.mmap(
                null,
                @sizeOf(Region),
                posix.PROT.READ | posix.PROT.WRITE,
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            ) catch @panic("worker_dispatch: test mmap failed");
            self.region = @ptrCast(@alignCast(ptr));
            const region = self.region.?;
            @memset(@as([*]u8, @ptrCast(region))[0..@sizeOf(Region)], 0);
            region.header.slot_count = max_entries;
            region.header.frame_max = slot_data_size;
            return self;
        }

        pub fn deinit_test(self: *WorkerDispatch) void {
            if (self.region) |r| {
                const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(r));
                posix.munmap(ptr[0..@sizeOf(Region)]);
                self.region = null;
            }
        }

        // =============================================================
        // Operations
        // =============================================================

        /// Find the first free slot. Returns null if all slots occupied.
        pub fn acquire_slot(self: *const WorkerDispatch) ?u8 {
            assert(self.region != null);
            for (&self.entries, 0..) |*entry, i| {
                if (entry.state == .free) return @intCast(i);
            }
            return null;
        }

        /// Dispatch a worker CALL to the given SHM slot. The largest
        /// name and args a dispatch can have fit a slot (below), so
        /// there is no CALL that cannot be sent.
        pub fn dispatch(
            self: *WorkerDispatch,
            slot_index: u8,
            name: []const u8,
            args: []const u8,
            id: DispatchId,
            owner: u64,
            tick: u32,
            timeout_ticks: u32,
        ) void {
            comptime assert(call_size_max <= slot_data_size);
            comptime assert(constants.worker_name_max <= protocol.function_name_max);
            assert(slot_index < max_entries);
            assert(self.region != null);
            assert(self.entries[slot_index].state == .free);
            // Pair: free state implies no active dispatch.
            assert(self.entries[slot_index].dispatch_op == 0);
            assert(name.len > 0);
            assert(name.len <= constants.worker_name_max);
            assert(args.len <= constants.worker_args_max);
            assert(id.valid());
            assert(owner != 0);
            assert(timeout_ticks >= constants.worker_timeout_min_ms / constants.tick_ms);
            assert(timeout_ticks <= constants.worker_timeout_max_ticks);

            const region = self.region.?;
            var slot = &region.slots[slot_index];

            // Build CALL frame directly into SHM request area.
            const payload_len = protocol.build_call(
                &slot.request,
                self.next_request_id,
                name,
                args,
            ).?;
            assert(payload_len <= call_size_max);

            // CRC convention (len ++ payload) is defined in shm_layout.
            const len32: u32 = @intCast(payload_len);
            slot.header.request_len = len32;
            slot.header.request_crc = shm_layout.crc_frame(len32, &slot.request);
            @atomicStore(u64, &slot.header.owner, owner, .release);

            // Bump server_seq (release — visible to worker).
            self.server_seqs[slot_index] +%= 1;
            @atomicStore(u32, &slot.header.server_seq, self.server_seqs[slot_index], .release);

            // Mark entry.
            self.entries[slot_index] = .{
                .state = .in_flight,
                .request_id = self.next_request_id,
                .dispatch_op = id.op,
                .dispatch_index = id.index,
                .owner = owner,
                .dispatched_tick = tick,
                .timeout_ticks = timeout_ticks,
            };

            self.next_request_id += 1;
        }

        /// Poll the slots for frames from worker processes. For an
        /// `in_flight` entry: a RESULT ends the exchange (entry →
        /// `completed`); a QUERY is run and answered (entry stays
        /// `in_flight`). For a `stopping` entry, an answer only says
        /// that the process is free: the entry is released and nothing
        /// in the slot is read (I8). `tick` is the server's tick count,
        /// for `Entry.answered_tick`.
        pub fn poll_completions(self: *WorkerDispatch, storage: anytype, tick: u32) void {
            const region = self.region orelse return;

            for (&self.entries, 0..) |*entry, i| {
                if (entry.state != .in_flight and entry.state != .stopping) continue;

                // An active entry has had a CALL: a non-zero server_seq.
                assert(self.server_seqs[i] > 0);

                const slot = &region.slots[i];
                const sidecar_seq = @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
                if (sidecar_seq < self.server_seqs[i]) continue;

                if (entry.state == .stopping) {
                    self.stop_answered(entry, slot);
                    continue;
                }

                const bytes = validate_response(slot) orelse continue;
                // Anything but a RESULT or a QUERY for this dispatch is
                // not an answer to it: ignored, and the deadline ends
                // the run if no answer comes.
                const frame = protocol.parse_sidecar_frame(bytes) orelse continue;
                if (frame.request_id != entry.request_id) continue;
                switch (frame.tag) {
                    .result => handle_result(entry, frame.payload),
                    .query => self.handle_query(entry, slot, frame, @intCast(i), storage),
                    .call, .query_result, .ready => unreachable, // `parse_sidecar_frame`.
                }
                if (entry.state != .in_flight) {
                    assert(entry.state == .completed);
                    entry.answered_tick = tick;
                    withdraw(slot);
                }
            }
        }

        /// A `stopping` entry's process has written to the slot since
        /// the last frame the server sent. The answer of a stopped run
        /// is empty (`response_len` 0): the process has settled the
        /// run's function and runs nothing, so the entry is freed.
        /// Only the length is looked at, never the bytes: a non-empty
        /// answer is a frame the process wrote before the stop (a
        /// QUERY the server did not read in time, or a RESULT that
        /// came after the deadline) and the process may still be in
        /// the run (waiting for that QUERY's answer); it is waited on
        /// until it writes the empty answer, its connection closes, or
        /// the grace passes and it is killed.
        fn stop_answered(self: *WorkerDispatch, entry: *Entry, slot: *const SlotPair) void {
            assert(entry.state == .stopping);
            assert(entry.stop_grace_ticks > 0);
            if (@atomicLoad(u32, &slot.header.response_len, .acquire) != 0) return;
            log.debug("ref={x:0>32}: worker slot {d}: the stopped run's process is free", .{
                entry.reference,
                self.entry_index(entry),
            });
            self.release(entry);
        }

        /// The worker's run in this slot is over: no process is to run
        /// what the slot holds. Every way out of `in_flight` passes
        /// here.
        ///
        /// Nothing is asserted of the header here or anywhere: the
        /// region is memory a sidecar process can write, so what it
        /// holds is input. What the server gave out is `Entry.owner`.
        fn withdraw(slot: *SlotPair) void {
            @atomicStore(u64, &slot.header.owner, 0, .release);
        }

        /// The run in `entry` is over without an answer (its deadline):
        /// its process is told so by the slot no longer naming it, and
        /// has `grace_ticks` to stop and say it is free. The entry keeps
        /// its owner: the process is not idle until then (I7).
        pub fn stop(self: *WorkerDispatch, entry: *Entry, tick: u32, grace_ticks: u32) void {
            assert(entry.state == .in_flight);
            assert(entry.owner != 0);
            assert(grace_ticks > 0);
            assert(!entry.kill_asked);
            withdraw(&self.region.?.slots[self.entry_index(entry)]);
            entry.state = .stopping;
            entry.stop_tick = tick;
            entry.stop_grace_ticks = grace_ticks;
        }

        /// The first `stopping` entry whose grace has passed and whose
        /// process the server has not yet been asked to kill, or null.
        /// It is marked asked: the kill is asked for once (I9). The
        /// entry is freed when the killed process's connection closes
        /// (`entry_of`).
        pub fn stop_overdue(self: *WorkerDispatch, tick: u32) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state != .stopping) continue;
                if (entry.kill_asked) continue;
                assert(entry.stop_grace_ticks > 0);
                if (tick -% entry.stop_tick < entry.stop_grace_ticks) continue;
                assert(!entry.kill_asked);
                entry.kill_asked = true;
                return entry;
            }
            return null;
        }

        /// The process `owner` holds no entry: no run is out to it, no
        /// answer of its waits to be taken, and no run of its is being
        /// stopped. A process runs one run at a time (I7).
        pub fn idle(self: *const WorkerDispatch, owner: u64) bool {
            assert(owner != 0);
            for (&self.entries) |*entry| {
                if (entry.state != .free and entry.owner == owner) return false;
            }
            return true;
        }

        /// The entry whose run is out to the process `owner` and not
        /// answered (`in_flight`), or being stopped (`stopping`), or
        /// null. For the server to decide what becomes of it when that
        /// process has ended (`Workers.workers_of_ended_process`), which
        /// frees it. A `completed` entry is not one: its answer came,
        /// and is taken as any other.
        pub fn entry_of(self: *WorkerDispatch, owner: u64) ?*Entry {
            assert(owner != 0);
            for (&self.entries) |*entry| {
                if (entry.owner != owner) continue;
                if (entry.state == .in_flight or entry.state == .stopping) return entry;
            }
            return null;
        }

        /// The process of an `in_flight` entry ended: no answer will
        /// come, and nothing is left to stop. The slot is given back.
        pub fn end_lost(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .in_flight or entry.state == .stopping);
            withdraw(&self.region.?.slots[self.entry_index(entry)]);
            self.release(entry);
        }

        /// Validate CRC and bounds on the response area. Returns the frame
        /// slice on success, null on failure (CRC mismatch, zero length, etc.).
        fn validate_response(slot: *const SlotPair) ?[]const u8 {
            const response_length = slot.header.response_len;
            if (response_length == 0 or response_length > slot_data_size) return null;
            if (shm_layout.crc_frame(response_length, &slot.response) != slot.header.response_crc) {
                return null;
            }
            return slot.response[0..response_length];
        }

        /// Handle a RESULT: the entry is `completed`, with what the
        /// worker answered copied in. A RESULT that is not a worker's
        /// (`protocol.parse_worker_result`) completes it too, failed:
        /// an answer came, and it is not one the server can act on.
        fn handle_result(entry: *Entry, payload: []const u8) void {
            assert(entry.state == .in_flight);
            assert(entry.result_len == 0);
            entry.state = .completed;
            const result = protocol.parse_worker_result(payload) orelse {
                log.warn("ref={x:0>32}: worker RESULT of {d} bytes is not a worker's " ++
                    "answer: taken as a failure", .{ entry.reference, payload.len });
                entry.run_failure = .answer_malformed;
                return;
            };
            const data: []const u8 = switch (result) {
                .none => "",
                .named => |named| named.data,
                .threw => |text| text,
            };
            // `parse_worker_result` refuses data over the limit.
            assert(data.len <= constants.worker_result_max);
            switch (result) {
                .none => entry.result_kind = .none,
                .named => |named| {
                    assert(named.data.len > 0);
                    entry.result_kind = .named;
                    entry.result_operation = named.operation;
                    entry.result_id = named.id;
                },
                .threw => {
                    entry.result_kind = .threw;
                    entry.run_failure = .threw;
                },
            }
            stdx.copy_disjoint(.exact, u8, entry.result_data[0..data.len], data);
            entry.result_len = @intCast(data.len);
        }

        /// Handle a QUERY frame — execute SQL, write QUERY_RESULT, bump seq.
        /// The entry stays in_flight; the worker continues after receiving
        /// the QUERY_RESULT.
        fn handle_query(
            self: *WorkerDispatch,
            entry: *Entry,
            slot: *SlotPair,
            frame: protocol.SidecarFrame,
            slot_index: u8,
            storage: anytype,
        ) void {
            assert(entry.state == .in_flight);
            assert(slot_index < max_entries);
            assert(frame.tag == .query);
            assert(frame.request_id == entry.request_id);

            const query = protocol.parse_query_payload(frame.payload) orelse {
                log.warn("worker slot {d}: QUERY cut short or of an unknown mode, skipping.", .{
                    slot_index,
                });
                return;
            };

            // A worker has a fixed number of queries. One more and it
            // has failed: it is told so (a QUERY_RESULT with no row
            // set is a query that could not run), the database is not
            // asked, and nothing it sends after this is looked at.
            assert(entry.queries <= constants.worker_queries_max);
            const over_limit = entry.queries == constants.worker_queries_max;
            if (over_limit) {
                log.warn("ref={x:0>32}: worker slot {d}: more than {d} queries: taken as " ++
                    "a failure", .{
                    entry.reference,
                    slot_index,
                    constants.worker_queries_max,
                });
            }

            // Sized so that whatever the query returns fits the frame
            // with its header: [tag:1][request_id:8][query_id:2].
            var query_result_buffer: [slot_data_size - (1 + 8 + 2)]u8 = undefined;
            const row_set = if (over_limit)
                null
            else
                query_run(query, slot_index, storage, &query_result_buffer);

            // Build QUERY_RESULT into the slot's request area.
            const payload_len = protocol.build_query_result(
                &slot.request,
                frame.request_id,
                query.query_id,
                row_set orelse "",
            ).?;
            const len32: u32 = @intCast(payload_len);
            slot.header.request_len = len32;
            slot.header.request_crc = shm_layout.crc_frame(len32, &slot.request);

            // Bump server_seq (release — visible to worker).
            self.server_seqs[slot_index] +%= 1;
            @atomicStore(u32, &slot.header.server_seq, self.server_seqs[slot_index], .release);

            if (over_limit) {
                entry.run_failure = .queries_too_many;
                entry.result_len = 0;
                entry.state = .completed;
            } else {
                entry.queries += 1;
            }
        }

        /// The row set of one of a worker's queries, or null when it
        /// failed. SQL that is empty or longer than `protocol.sql_max`
        /// fails here, where the QUERY is read, and never reaches the
        /// database. Not in `parse_query_payload`: a QUERY that does not
        /// parse is not answered at all, and this one is answered as
        /// any query that could not run.
        ///
        /// A `query` (one row) that has a second row fails: a worker's
        /// reads are not one snapshot, and taking the first of several
        /// rows would hide a question that has more than one answer.
        /// The storage's `query` takes the first row and stops, so the
        /// read is run as `query_all` and its count looked at.
        fn query_run(
            query: protocol.QueryPayload,
            slot_index: u8,
            storage: anytype,
            buffer: []u8,
        ) ?[]const u8 {
            assert(slot_index < max_entries);
            if (query.sql.len == 0) {
                log.mark.warn("worker slot {d}: QUERY with no SQL: a failed query", .{
                    slot_index,
                });
                return null;
            }
            if (query.sql.len > protocol.sql_max) {
                log.mark.warn("worker slot {d}: QUERY with SQL of {d} bytes, " ++
                    "the limit is {d}: a failed query", .{
                    slot_index,
                    query.sql.len,
                    protocol.sql_max,
                });
                return null;
            }
            const QueryMode = @TypeOf(storage.*).QueryMode;
            // Null when the database refuses the SQL, a value is over
            // `protocol.cell_value_max`, or the rows do not fit what a
            // QUERY_RESULT carries (`buffer`): never a part of them.
            const rows = storage.query_raw(
                query.sql,
                query.params_buf,
                query.param_count,
                @as(QueryMode, .query_all),
                buffer,
            ) orelse {
                log.mark.warn("worker slot {d}: query failed, its rows given {d} bytes: " ++
                    "answered as a failed query; the warning before this one says why", .{
                    slot_index,
                    buffer.len,
                });
                return null;
            };
            if (query.mode == .query) {
                const row_count = row_set_count(rows);
                if (row_count > 1) {
                    log.mark.warn("worker slot {d}: query for one row found {d}: " ++
                        "answered as a failed query (read a list with queryAll)", .{
                        slot_index,
                        row_count,
                    });
                    return null;
                }
            }
            return rows;
        }

        /// The number of rows in a row set the storage wrote.
        fn row_set_count(rows: []const u8) u32 {
            const header = protocol.read_row_set_header(rows, 0).?;
            return protocol.read_row_count(rows, header.pos).?.count;
        }

        /// Return the first completed entry, or null.
        pub fn take_completed(self: *WorkerDispatch) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state == .completed) return entry;
            }
            return null;
        }

        /// The first `in_flight` entry whose run is past its own
        /// timeout (its deadline), or null. The caller ends the run
        /// (`no_answer`) and stops it (`stop`), which takes it out of
        /// this search: an answer that comes later is not read.
        /// `current_tick` is the server's monotonic tick count.
        pub fn expire_past_deadline(self: *WorkerDispatch, current_tick: u32) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state != .in_flight) continue;
                // Pair: `dispatch` set it, in range.
                assert(entry.timeout_ticks > 0);
                if (current_tick -% entry.dispatched_tick < entry.timeout_ticks) continue;
                return entry;
            }
            return null;
        }

        /// Release an entry back to free.
        pub fn release(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state != .free); // Negative space: releasing a free entry is a bug.
            assert(entry.dispatch_op > 0); // Pair: active entries always have a dispatch op.
            const idx = self.entry_index(entry);
            assert(idx < max_entries);
            self.entries[idx] = .{};
            assert(self.entries[idx].state == .free); // Post-condition: entry is now free.
        }

        /// Get the entry index from a pointer (pointer arithmetic).
        pub fn entry_index(self: *const WorkerDispatch, entry: *const Entry) u8 {
            const base = @intFromPtr(&self.entries);
            const ptr = @intFromPtr(entry);
            assert(ptr >= base);
            const offset = ptr - base;
            assert(offset % @sizeOf(Entry) == 0);
            return @intCast(offset / @sizeOf(Entry));
        }

        pub fn invariants(self: *const WorkerDispatch) void {
            for (&self.entries, 0..) |*entry, i| {
                if (entry.state == .free) {
                    assert(entry.request_id == 0);
                    assert(entry.dispatch_op == 0);
                    assert(entry.owner == 0);
                    assert(entry.queries == 0);
                    assert(entry.result_len == 0);
                    assert(entry.stop_grace_ticks == 0);
                    assert(!entry.kill_asked);
                    continue;
                }
                assert(entry.request_id > 0);
                assert(entry.dispatch_op > 0);
                assert(entry.owner != 0);
                assert(entry.timeout_ticks > 0);
                assert(entry.timeout_ticks <= constants.worker_timeout_max_ticks);
                assert(entry.queries <= constants.worker_queries_max);
                // `stop_grace_ticks` is set exactly when stopping.
                assert((entry.state == .stopping) == (entry.stop_grace_ticks > 0));
                if (entry.kill_asked) assert(entry.state == .stopping);
                if (entry.state != .completed) {
                    assert(entry.result_len == 0);
                    assert(entry.run_failure == .none);
                }
                if (entry.state == .completed) {
                    if (entry.result_kind == .named) {
                        assert(entry.result_operation != 0);
                        assert(entry.result_len > 0);
                    }
                    if (entry.result_kind == .none) assert(entry.result_len == 0);
                    if (entry.result_kind == .threw) assert(entry.run_failure == .threw);
                }
                for (self.entries[i + 1 ..]) |*other| {
                    if (other.state == .free) continue;
                    // No dispatch twice among active entries.
                    assert(!other.dispatch_id().eql(entry.dispatch_id()));
                    // A process runs one run at a time (I7).
                    assert(other.owner != entry.owner);
                }
            }
        }
    };
}

// =========================================================================
// Tests
// =========================================================================

const testing = std.testing;

/// The worker processes these tests give their runs to.
const test_owner: u64 = 0x51DE;
const test_owner_other: u64 = 0x51DF;
/// A worker's timeout, 30 seconds: any in range would do.
const test_timeout_ticks: u32 = 3000;
/// The grace a stopped run's process is given.
const test_grace_ticks: u32 = 500;

const TestDispatch = WorkerDispatchType(4);
const EntryState = TestDispatch.Entry.State;

// Local DummyStorage for tests — can't import fuzz_lib.zig (outside module path).
const DummyStorage = struct {
    pub const QueryMode = enum { query, query_all };
    pub fn query_raw(
        _: *const DummyStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        _: []u8,
    ) ?[]const u8 {
        @panic("DummyStorage.query_raw called — test should not generate QUERY frames");
    }
};

test "WorkerDispatch: create and deinit" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    try testing.expect(wd.region != null);
    try testing.expectEqual(@as(?u8, 0), wd.acquire_slot());
}

test "WorkerDispatch: header init — slot_count and frame_max written after memset" {
    // Regression: mmap'd memory doesn't get struct defaults. If create/init_test
    // zeroes the region but forgets to write header fields, the sidecar reads
    // slot_count=0 and maps a 64-byte region (header only, no slots).
    var wd = WorkerDispatchType(8).init_test();
    defer wd.deinit_test();

    const region = wd.region.?;
    try testing.expectEqual(@as(u16, 8), region.header.slot_count);
    try testing.expectEqual(@as(u32, constants.frame_max), region.header.frame_max);
}

test "WorkerDispatch: dispatch writes CALL to SHM" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    const slot: u8 = 0;
    wd.dispatch(
        slot,
        "charge_payment",
        "test_args",
        .{ .op = 1, .index = 0 },
        test_owner,
        100,
        test_timeout_ticks,
    );

    try testing.expectEqual(EntryState.in_flight, wd.entries[slot].state);
    try testing.expectEqual(@as(u64, 1), wd.entries[slot].request_id);
    try testing.expectEqual(@as(u64, 1), wd.entries[slot].dispatch_op);
    try testing.expectEqual(@as(u32, 100), wd.entries[slot].dispatched_tick);
    try testing.expectEqual(test_owner, wd.region.?.slots[slot].header.owner);
    try testing.expect(!wd.idle(test_owner));
    try testing.expect(wd.idle(test_owner_other));

    // Verify CALL frame in SHM.
    const request = wd.region.?.slots[slot].request;
    try testing.expectEqual(@as(u8, 0x10), request[0]); // call tag
    const request_id = std.mem.readInt(u64, request[1..9], .big);
    try testing.expectEqual(@as(u64, 1), request_id);

    // Next slot should be 1 (slot 0 is in_flight).
    try testing.expectEqual(@as(?u8, 1), wd.acquire_slot());
}

test "WorkerDispatch: a RESULT naming an operation completes the run" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(
        0,
        "process_image",
        "",
        .{ .op = 5, .index = 0 },
        test_owner,
        200,
        test_timeout_ticks,
    );
    simulate_named(&wd, 0, 1, 7, 0xAB, "{\"ok\":true}");
    wd.poll_completions(&DummyStorage{}, 250);

    const entry = &wd.entries[0];
    try testing.expectEqual(EntryState.completed, entry.state);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.named, entry.result_kind);
    try testing.expectEqual(@as(protocol.OperationValue, 7), entry.result_operation);
    try testing.expectEqual(@as(u128, 0xAB), entry.result_id);
    try testing.expectEqualSlices(u8, "{\"ok\":true}", entry.result_data_slice());
    try testing.expectEqual(TestDispatch.Entry.RunFailure.none, entry.run_failure);
    try testing.expectEqual(@as(u32, 250), entry.answered_tick);
    // The slot no longer names the process; the process is not idle
    // until the answer is taken.
    try testing.expectEqual(@as(u64, 0), wd.region.?.slots[0].header.owner);
    try testing.expect(!wd.idle(test_owner));
    wd.invariants();

    try testing.expect(wd.take_completed().? == entry);
    wd.release(entry);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expect(wd.idle(test_owner));
    try testing.expectEqual(@as(?u8, 0), wd.acquire_slot());
    wd.invariants();
}

test "WorkerDispatch: a RESULT naming none, one that threw, and one that is no worker's" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(0, "a", "", .{ .op = 1, .index = 0 }, test_owner, 10, test_timeout_ticks);
    wd.dispatch(1, "b", "", .{ .op = 2, .index = 0 }, test_owner_other, 10, test_timeout_ticks);
    wd.dispatch(2, "c", "", .{ .op = 3, .index = 0 }, 0x5E00, 10, test_timeout_ticks);

    simulate_result(&wd, 0, 1, .success, &.{ 0, 0 }); // operation 0: none.
    simulate_result(&wd, 1, 2, .failure, "error: card declined");
    simulate_result(&wd, 2, 3, .success, &.{0}); // cut short.
    wd.poll_completions(&DummyStorage{}, 20);
    wd.invariants();

    try testing.expectEqual(EntryState.completed, wd.entries[0].state);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.none, wd.entries[0].result_kind);
    try testing.expectEqual(TestDispatch.Entry.RunFailure.none, wd.entries[0].run_failure);
    try testing.expectEqual(@as(usize, 0), wd.entries[0].result_data_slice().len);

    try testing.expectEqual(TestDispatch.Entry.ResultKind.threw, wd.entries[1].result_kind);
    try testing.expectEqual(TestDispatch.Entry.RunFailure.threw, wd.entries[1].run_failure);
    try testing.expectEqualSlices(u8, "error: card declined", wd.entries[1].result_data_slice());

    try testing.expectEqual(EntryState.completed, wd.entries[2].state);
    try testing.expectEqual(
        TestDispatch.Entry.RunFailure.answer_malformed,
        wd.entries[2].run_failure,
    );
    try testing.expectEqual(@as(usize, 0), wd.entries[2].result_data_slice().len);
}

test "WorkerDispatch: a run past its deadline is stopped; nothing in its slot is read" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(
        0,
        "slow_worker",
        "",
        .{ .op = 20, .index = 0 },
        test_owner,
        100,
        test_timeout_ticks,
    );

    // Not past its deadline yet.
    try testing.expect(wd.expire_past_deadline(100 + test_timeout_ticks - 1) == null);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);

    // Past it: returned, and still the caller's to stop.
    const expired = wd.expire_past_deadline(100 + test_timeout_ticks).?;
    try testing.expectEqual(@as(u64, 20), expired.dispatch_op);
    try testing.expectEqual(EntryState.in_flight, expired.state);
    wd.stop(expired, 100 + test_timeout_ticks, test_grace_ticks);
    try testing.expectEqual(EntryState.stopping, expired.state);
    try testing.expectEqual(@as(u64, 0), wd.region.?.slots[0].header.owner);
    try testing.expect(wd.expire_past_deadline(9000) == null);
    try testing.expect(wd.take_completed() == null);
    // The slot is not given out, and the process is not idle.
    try testing.expect(!wd.idle(test_owner));
    try testing.expectEqual(@as(?u8, 1), wd.acquire_slot());
    wd.invariants();

    // The worker's RESULT comes after all: not read, and the process
    // may still be in its run, so the entry waits.
    simulate_named(&wd, 0, 1, 7, 1, "{}");
    wd.poll_completions(&DummyStorage{}, 3200);
    try testing.expectEqual(EntryState.stopping, wd.entries[0].state);
    try testing.expectEqual(@as(u16, 0), wd.entries[0].result_len);

    // The process says it is free: the empty answer.
    simulate_stopped_answer(&wd, 0);
    wd.poll_completions(&DummyStorage{}, 3201);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expect(wd.idle(test_owner));
    try testing.expect(wd.stop_overdue(1_000_000) == null);
    wd.invariants();
}

test "WorkerDispatch: a stopped run's process that does not answer is killed once" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(0, "stuck", "", .{ .op = 21, .index = 0 }, test_owner, 0, test_timeout_ticks);
    const stop_tick = test_timeout_ticks;
    wd.stop(wd.expire_past_deadline(stop_tick).?, stop_tick, test_grace_ticks);

    try testing.expect(wd.stop_overdue(stop_tick + test_grace_ticks - 1) == null);
    const overdue = wd.stop_overdue(stop_tick + test_grace_ticks).?;
    try testing.expect(overdue.kill_asked);
    try testing.expectEqual(test_owner, overdue.owner);
    // Asked once (I9).
    try testing.expect(wd.stop_overdue(stop_tick + 2 * test_grace_ticks) == null);
    wd.invariants();

    // Its connection closes: the entry is freed.
    const lost = wd.entry_of(test_owner).?;
    try testing.expect(lost == overdue);
    wd.end_lost(lost);
    try testing.expect(wd.entry_of(test_owner) == null);
    try testing.expect(wd.idle(test_owner));
    wd.invariants();
}

test "WorkerDispatch: a stop's grace is counted across the tick count's wrap" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    const start: u32 = std.math.maxInt(u32) - 100;
    wd.dispatch(0, "late", "", .{ .op = 22, .index = 0 }, test_owner, start, test_timeout_ticks);
    const stop_tick = start +% test_timeout_ticks;
    try testing.expect(wd.expire_past_deadline(stop_tick -% 1) == null);
    wd.stop(wd.expire_past_deadline(stop_tick).?, stop_tick, test_grace_ticks);
    try testing.expect(wd.stop_overdue(stop_tick +% test_grace_ticks -% 1) == null);
    try testing.expect(wd.stop_overdue(stop_tick +% test_grace_ticks) != null);
}

test "WorkerDispatch: each run is past its deadline at its own timeout" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    const timeout_short_ticks = constants.worker_timeout_min_ms / constants.tick_ms;
    const timeout_long_ticks = constants.worker_timeout_max_ticks;
    // Sent at different ticks, the longer first; the shorter's ends
    // first, then the longer's, each at exactly its own.
    wd.dispatch(0, "long_job", "", .{ .op = 40, .index = 0 }, test_owner, 100, timeout_long_ticks);
    wd.dispatch(
        1,
        "short_job",
        "",
        .{ .op = 41, .index = 0 },
        test_owner_other,
        200,
        timeout_short_ticks,
    );
    wd.invariants();

    try testing.expect(wd.expire_past_deadline(200 + timeout_short_ticks - 1) == null);
    const short = wd.expire_past_deadline(200 + timeout_short_ticks).?;
    try testing.expectEqual(@as(u64, 41), short.dispatch_op);
    wd.stop(short, 200 + timeout_short_ticks, test_grace_ticks);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);

    // Everything short of its own: still running.
    try testing.expect(wd.expire_past_deadline(100 + timeout_long_ticks - 1) == null);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
    const long = wd.expire_past_deadline(100 + timeout_long_ticks).?;
    try testing.expectEqual(@as(u64, 40), long.dispatch_op);
    wd.stop(long, 100 + timeout_long_ticks, test_grace_ticks);
    try testing.expect(wd.expire_past_deadline(100 + 2 * timeout_long_ticks) == null);
    wd.invariants();
}

/// Answers every query with a row set of no columns and `rows` rows
/// (a row of no columns writes nothing), and counts them.
const CountingStorage = struct {
    pub const QueryMode = enum { query, query_all };
    calls: *u32,
    rows: u32 = 0,

    pub fn query_raw(
        storage: *const CountingStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        mode: QueryMode,
        out: []u8,
    ) ?[]const u8 {
        // The worker's reads ask for every row.
        assert(mode == .query_all);
        storage.calls.* += 1;
        std.mem.writeInt(u16, out[0..2], 0, .big); // column_count.
        std.mem.writeInt(u32, out[2..6], storage.rows, .big); // row_count.
        return out[0..6];
    }
};

/// Play the worker asking the database something.
fn simulate_query(
    wd: anytype,
    slot_index: u8,
    request_id: u64,
    query_id: u16,
    mode: protocol.QueryMode,
) void {
    const sql = "SELECT 1";
    const slot = &wd.region.?.slots[slot_index];
    var pos: usize = 0;
    slot.response[pos] = @intFromEnum(protocol.CallTag.query);
    pos += 1;
    std.mem.writeInt(u64, slot.response[pos..][0..8], request_id, .big);
    pos += 8;
    std.mem.writeInt(u16, slot.response[pos..][0..2], query_id, .big);
    pos += 2;
    std.mem.writeInt(u16, slot.response[pos..][0..2], sql.len, .big);
    pos += 2;
    stdx.copy_disjoint(.exact, u8, slot.response[pos..][0..sql.len], sql);
    pos += sql.len;
    slot.response[pos] = @intFromEnum(mode);
    slot.response[pos + 1] = 0; // param_count.
    pos += 2;

    const response_len: u32 = @intCast(pos);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
    @atomicStore(u32, &slot.header.sidecar_seq, wd.server_seqs[slot_index], .release);
}

test "WorkerDispatch: a worker's queries are answered up to the limit, and one more ends it" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    var calls: u32 = 0;
    const storage = CountingStorage{ .calls = &calls };
    const slot = &wd.region.?.slots[0];

    wd.dispatch(
        0,
        "asks_a_lot",
        "",
        .{ .op = 30, .index = 0 },
        test_owner,
        100,
        test_timeout_ticks,
    );
    const request_id = wd.entries[0].request_id;

    for (0..constants.worker_queries_max) |query| {
        const query_id: u16 = @intCast(query);
        simulate_query(&wd, 0, request_id, query_id, .query);
        wd.poll_completions(&storage, 0);

        try testing.expectEqual(@as(u32, query_id) + 1, calls);
        try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
        // The answer: [tag][request_id][query_id][row set of 6 bytes].
        try testing.expectEqual(@as(u32, 1 + 8 + 2 + 6), slot.header.request_len);
        try testing.expectEqual(@intFromEnum(protocol.CallTag.query_result), slot.request[0]);
        try testing.expectEqual(query_id, std.mem.readInt(u16, slot.request[9..11], .big));
        wd.invariants();
    }

    // One more. The database is not asked; the worker is told its
    // query failed (no row set), and has failed.
    simulate_query(&wd, 0, request_id, constants.worker_queries_max, .query);
    wd.poll_completions(&storage, 0);
    try testing.expectEqual(@as(u32, constants.worker_queries_max), calls);
    try testing.expectEqual(EntryState.completed, wd.entries[0].state);
    try testing.expectEqual(
        TestDispatch.Entry.RunFailure.queries_too_many,
        wd.entries[0].run_failure,
    );
    try testing.expectEqual(@as(u16, 0), wd.entries[0].result_len);
    try testing.expectEqual(@as(u32, 1 + 8 + 2), slot.header.request_len);
    try testing.expectEqual(
        @as(u16, constants.worker_queries_max),
        std.mem.readInt(u16, slot.request[9..11], .big),
    );

    // Whatever it then returns is not its result.
    simulate_named(&wd, 0, request_id, 7, 1, "{}");
    wd.poll_completions(&storage, 0);
    try testing.expectEqual(
        TestDispatch.Entry.RunFailure.queries_too_many,
        wd.entries[0].run_failure,
    );
    try testing.expectEqual(TestDispatch.Entry.ResultKind.none, wd.entries[0].result_kind);
    try testing.expectEqual(@as(u32, constants.worker_queries_max), calls);
    wd.invariants();
}

test "WorkerDispatch: a read of one row that finds two fails; a list may hold any number" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    var calls: u32 = 0;
    const slot = &wd.region.?.slots[0];
    wd.dispatch(0, "reads", "", .{ .op = 31, .index = 0 }, test_owner, 100, test_timeout_ticks);
    const request_id = wd.entries[0].request_id;

    // One row, or none: the row set.
    for ([_]u32{ 0, 1 }) |rows| {
        simulate_query(&wd, 0, request_id, @intCast(rows), .query);
        wd.poll_completions(&CountingStorage{ .calls = &calls, .rows = rows }, 0);
        try testing.expectEqual(@as(u32, 1 + 8 + 2 + 6), slot.header.request_len);
    }
    // Two: a failed query, answered with no row set. The run goes on.
    simulate_query(&wd, 0, request_id, 2, .query);
    wd.poll_completions(&CountingStorage{ .calls = &calls, .rows = 2 }, 0);
    try testing.expectEqual(@as(u32, 1 + 8 + 2), slot.header.request_len);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
    // A list of two: the row set.
    simulate_query(&wd, 0, request_id, 3, .query_all);
    wd.poll_completions(&CountingStorage{ .calls = &calls, .rows = 2 }, 0);
    try testing.expectEqual(@as(u32, 1 + 8 + 2 + 6), slot.header.request_len);
    try testing.expectEqual(@as(u32, 4), calls);
    wd.invariants();
}

test "WorkerDispatch: a process that ended loses its run" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(0, "a", "", .{ .op = 1, .index = 0 }, test_owner, 10, test_timeout_ticks);
    wd.dispatch(1, "b", "", .{ .op = 2, .index = 0 }, test_owner_other, 20, test_timeout_ticks);
    wd.invariants();

    const lost = wd.entry_of(test_owner).?;
    try testing.expectEqual(@as(u64, 1), lost.dispatch_op);
    wd.end_lost(lost);
    try testing.expect(wd.entry_of(test_owner) == null);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expectEqual(EntryState.in_flight, wd.entries[1].state);

    // An answered run is not lost with its process: its answer is
    // taken as any other.
    simulate_result(&wd, 1, 2, .failure, "boom");
    wd.poll_completions(&DummyStorage{}, 30);
    try testing.expect(wd.entry_of(test_owner_other) == null);
    try testing.expect(!wd.idle(test_owner_other));
    wd.release(wd.take_completed().?);
    wd.invariants();
}

test "CRC32 cross-language test vector" {
    // This test vector MUST match the TS worker SHM client and the
    // C SHM addon (shm.c). Calling shm_layout.crc_frame here turns any
    // silent divergence in the helper into an immediate test failure —
    // pair-assertion across the cross-language boundary.
    //
    // Convention: CRC32 covers len_bytes(4 LE) ++ payload_bytes.
    // Payload: "hello" (5 bytes). len = 5 (u32 LE = 0x05000000).
    const payload = "hello";
    const result = shm_layout.crc_frame(payload.len, payload);

    // Verified: matches Node zlib.crc32 and shm.c (zlib).
    // Regenerate in Node:
    //   const {crc32} = require("zlib");
    //   const buf = Buffer.from([0x05,0x00,0x00,0x00,0x68,0x65,0x6c,0x6c,0x6f]);
    //   console.log('0x' + (crc32(buf) >>> 0).toString(16).toUpperCase());
    //   // => 0x5CAC007A
    try testing.expectEqual(@as(u32, 0x5CAC007A), result);
}

// =========================================================================
// Test helpers
// =========================================================================

fn simulate_result(
    wd: anytype,
    slot_index: u8,
    request_id: u64,
    flag: ResultFlag,
    data: []const u8,
) void {
    const region = wd.region.?;
    var slot = &region.slots[slot_index];

    const pos = protocol.build_result(
        &slot.response,
        request_id,
        @enumFromInt(@intFromEnum(flag)),
        data,
    ).?;

    // Set response metadata.
    const response_len: u32 = @intCast(pos);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);

    // Bump sidecar_seq to signal response ready.
    @atomicStore(u32, &slot.header.sidecar_seq, wd.server_seqs[slot_index], .release);
}

/// A worker's RESULT that names `operation` with `id` and `data`.
fn simulate_named(
    wd: anytype,
    slot_index: u8,
    request_id: u64,
    operation: protocol.OperationValue,
    id: u128,
    data: []const u8,
) void {
    var bytes: [2 + 16 + 64]u8 = undefined;
    assert(data.len <= 64);
    std.mem.writeInt(protocol.OperationValue, bytes[0..2], operation, .big);
    std.mem.writeInt(u128, bytes[2..18], id, .little);
    stdx.copy_disjoint(.exact, u8, bytes[18..][0..data.len], data);
    simulate_result(wd, slot_index, request_id, .success, bytes[0 .. 18 + data.len]);
}

/// A stopped run's process says it is free: nothing, and the checksum
/// of nothing, at the server's sequence number.
fn simulate_stopped_answer(wd: anytype, slot_index: u8) void {
    const slot = &wd.region.?.slots[slot_index];
    slot.header.response_len = 0;
    slot.header.response_crc = shm_layout.crc_frame(0, &slot.response);
    @atomicStore(u32, &slot.header.sidecar_seq, wd.server_seqs[slot_index], .release);
}
