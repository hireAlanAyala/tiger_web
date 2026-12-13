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
        /// lifecycle tracking (in-flight/completed/free), not a shared-memory
        /// field. Different SHM region, different protocol. The shared leading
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
            /// The sidecar process the worker was given to
            /// (`SlotHeader.owner`). Kept after the run is over.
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
            /// by the server with the CALL (`dispatch`). The run is
            /// ended when it passes (`expire_past_deadline`).
            timeout_ticks: u32 = 0,
            /// How it ended. `no_answer`: no answer by the deadline,
            /// or before its process ended its last run.
            outcome: protocol.WorkerOutcome = .returned,
            result_data: [constants.worker_result_max]u8 = undefined,
            result_len: usize = 0,
            /// How many times the result was handed to the completion
            /// handler (`deliver`).
            deliveries: u8 = 0,
            /// How many queries the worker has been answered.
            queries: u8 = 0,
            /// The run's reference (`failure_record.zig`), in its log
            /// lines and its record when it does not return: set by the
            /// server once the CALL is out (`Server.Workers`). Each run
            /// has its own; in memory only, never in the log or a frame.
            reference: u128 = 0,
            /// Why the run failed, when `outcome` is `failed`: the
            /// server's refusals here are told apart from the worker's
            /// own failure, whose text is its result.
            run_failure: RunFailure = .none,

            pub const RunFailure = enum(u8) {
                none,
                /// The worker answered with the failure flag.
                threw,
                /// Its result was over `constants.worker_result_max`.
                result_too_large,
                /// It asked more than `constants.worker_queries_max`.
                queries_too_many,
            };

            pub fn dispatch_id(entry: *const Entry) DispatchId {
                assert(entry.state != .free);
                return .{ .op = entry.dispatch_op, .index = entry.dispatch_index };
            }

            pub const State = enum(u8) {
                free = 0,
                /// The CALL is out; the worker has not answered.
                in_flight = 1,
                /// The worker answered, or its deadline passed. The
                /// result waits here, the only copy, for a completion
                /// handler to take it.
                completed = 2,
                /// The result is with a completion handler that has
                /// not committed yet. From here: `release` when it
                /// commits, `redeliver` when it does not.
                delivering = 3,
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

        /// Poll all in-flight slots for RESULT or QUERY frames from the sidecar.
        /// RESULT terminates the exchange (entry → completed).
        /// QUERY executes SQL and writes QUERY_RESULT (entry stays in_flight).
        /// `tick` is the server's tick count, for `Entry.answered_tick`.
        pub fn poll_completions(self: *WorkerDispatch, storage: anytype, tick: u32) void {
            const region = self.region orelse return;

            for (&self.entries, 0..) |*entry, i| {
                if (entry.state != .in_flight) continue;

                // In-flight entries must have a non-zero server_seq.
                assert(self.server_seqs[i] > 0);

                const slot = &region.slots[i];
                const sidecar_seq = @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
                if (sidecar_seq < self.server_seqs[i]) continue;

                const bytes = validate_response(slot) orelse continue;
                // Anything but a RESULT or a QUERY for this dispatch is
                // not an answer to it: ignored, and the deadline ends
                // the dispatch if no answer comes.
                const frame = protocol.parse_sidecar_frame(bytes) orelse continue;
                if (frame.request_id != entry.request_id) continue;
                switch (frame.tag) {
                    .result => handle_result(entry, frame.payload),
                    .query => self.handle_query(entry, slot, frame, @intCast(i), storage),
                    .call, .query_result, .ready => unreachable, // `parse_sidecar_frame`.
                }
                if (entry.state != .in_flight) {
                    entry.answered_tick = tick;
                    withdraw(slot);
                }
            }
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

        /// The first worker that is running in the process `owner`, or
        /// null. For the server to decide what becomes of each when
        /// that process has ended: `run_again` or `end_dead`, either of
        /// which takes it out of this search.
        pub fn in_flight_owned_by(self: *WorkerDispatch, owner: u64) ?*Entry {
            assert(owner != 0);
            for (&self.entries) |*entry| {
                if (entry.state == .in_flight and entry.owner == owner) return entry;
            }
            return null;
        }

        /// How many workers are running in the process `owner`.
        pub fn in_flight_count(self: *const WorkerDispatch, owner: u64) u8 {
            assert(owner != 0);
            var count: u8 = 0;
            for (&self.entries) |*entry| {
                if (entry.state == .in_flight and entry.owner == owner) count += 1;
            }
            return count;
        }

        /// The worker's process ended and the worker is to be run
        /// again: its slot is given back, and the dispatch is the
        /// caller's to send out anew.
        pub fn run_again(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .in_flight);
            withdraw(&self.region.?.slots[self.entry_index(entry)]);
            self.release(entry);
        }

        /// The worker's process ended and the worker is not run again:
        /// it ends as one past its deadline does, with the outcome
        /// `no_answer` and no result.
        pub fn end_dead(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .in_flight);
            assert(entry.deliveries == 0);
            withdraw(&self.region.?.slots[self.entry_index(entry)]);
            entry.outcome = .no_answer;
            entry.result_len = 0;
            entry.state = .completed;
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

        /// Handle a RESULT — mark the entry completed with result data.
        fn handle_result(entry: *Entry, payload: []const u8) void {
            assert(entry.state == .in_flight);
            const result = protocol.parse_result_payload(payload) orelse return;
            const flag = std.meta.intToEnum(ResultFlag, @intFromEnum(result.flag)) catch return;

            // A result that does not fit is not cut to size: half a
            // document is not what the worker returned. The worker
            // failed to return something its completion can be given.
            if (result.data.len > constants.worker_result_max) {
                log.warn("ref={x:0>32}: worker result is {d} bytes, the limit is {d}: " ++
                    "taken as a failure", .{
                    entry.reference,
                    result.data.len,
                    constants.worker_result_max,
                });
                entry.outcome = .failed;
                entry.run_failure = .result_too_large;
                entry.result_len = 0;
                entry.state = .completed;
                return;
            }
            entry.outcome = switch (flag) {
                .success => .returned,
                .failure => .failed,
            };
            if (flag == .failure) entry.run_failure = .threw;
            stdx.copy_disjoint(
                .exact,
                u8,
                entry.result_data[0..result.data.len],
                result.data,
            );
            entry.result_len = @intCast(result.data.len);
            entry.state = .completed;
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
                entry.outcome = .failed;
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
            return storage.query_raw(
                query.sql,
                query.params_buf,
                query.param_count,
                switch (query.mode) {
                    .query => @as(QueryMode, .query),
                    .query_all => @as(QueryMode, .query_all),
                },
                buffer,
            ) orelse {
                log.mark.warn("worker slot {d}: query failed, its rows given {d} bytes: " ++
                    "answered as a failed query; the warning before this one says why", .{
                    slot_index,
                    buffer.len,
                });
                return null;
            };
        }

        /// Return the first completed entry, or null.
        pub fn take_completed(self: *WorkerDispatch) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state == .completed) return entry;
            }
            return null;
        }

        /// End the first in-flight entry whose run is past its own
        /// timeout (its deadline), and return it, or null. It ends as
        /// an answered one does, with the outcome `no_answer` and no
        /// result: its completion handler runs, and an answer that comes later
        /// finds nobody waiting. `current_tick` is the server's
        /// monotonic tick count.
        pub fn expire_past_deadline(self: *WorkerDispatch, current_tick: u32) ?*const Entry {
            for (&self.entries) |*entry| {
                if (entry.state != .in_flight) continue;
                // Pair: `dispatch` set it, in range.
                assert(entry.timeout_ticks > 0);
                if (current_tick -% entry.dispatched_tick < entry.timeout_ticks) continue;
                self.end_dead(entry);
                return entry;
            }
            return null;
        }

        /// The result is handed to a completion handler. The entry keeps
        /// it until that handler's writes are committed.
        pub fn deliver(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .completed);
            assert(entry.dispatch_op > 0);
            assert(entry.deliveries < constants.worker_completion_deliveries_max);
            assert(self.entry_index(entry) < max_entries);
            entry.state = .delivering;
            entry.deliveries += 1;
        }

        /// The completion handler did not commit: the result is to be
        /// delivered again.
        pub fn redeliver(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .delivering);
            assert(entry.deliveries >= 1);
            assert(entry.deliveries < constants.worker_completion_deliveries_max);
            assert(self.entry_index(entry) < max_entries);
            entry.state = .completed;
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
            var in_flight: u8 = 0;
            var completed: u8 = 0;
            for (&self.entries, 0..) |*entry, i| {
                if (entry.state == .in_flight) assert(entry.owner != 0);
                switch (entry.state) {
                    .free => {
                        assert(entry.request_id == 0);
                        assert(entry.dispatch_op == 0);
                        assert(entry.queries == 0);
                    },
                    .in_flight => {
                        assert(entry.request_id > 0);
                        assert(entry.dispatch_op > 0);
                        assert(entry.timeout_ticks > 0);
                        assert(entry.timeout_ticks <= constants.worker_timeout_max_ticks);
                        in_flight += 1;
                        // No dispatch twice among active entries.
                        for (self.entries[i + 1 ..]) |*other| {
                            if (other.state == .free) continue;
                            assert(!other.dispatch_id().eql(entry.dispatch_id()));
                        }
                    },
                    .completed => {
                        assert(entry.request_id > 0);
                        assert(entry.dispatch_op > 0);
                        assert(entry.deliveries < constants.worker_completion_deliveries_max);
                        completed += 1;
                    },
                    .delivering => {
                        assert(entry.request_id > 0);
                        assert(entry.dispatch_op > 0);
                        assert(entry.deliveries >= 1);
                        assert(entry.deliveries <= constants.worker_completion_deliveries_max);
                        completed += 1;
                    },
                }
            }
            assert(in_flight + completed <= max_entries);
        }
    };
}

// =========================================================================
// Tests
// =========================================================================

const testing = std.testing;

/// The sidecar process these tests give their workers to.
const test_owner: u64 = 0x51DE;
/// The default timeout: what a worker that declares none is given.
const test_timeout_ticks: u32 = constants.worker_timeout_default_ticks;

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
    var wd = WorkerDispatchType(4).init_test();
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
    var wd = WorkerDispatchType(4).init_test();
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

    try testing.expectEqual(WorkerDispatchType(4).Entry.State.in_flight, wd.entries[slot].state);
    try testing.expectEqual(@as(u64, 1), wd.entries[slot].request_id);
    try testing.expectEqual(@as(u64, 1), wd.entries[slot].dispatch_op);
    try testing.expectEqual(@as(u32, 100), wd.entries[slot].dispatched_tick);

    // Verify CALL frame in SHM.
    const region = wd.region.?;
    const request = region.slots[slot].request;
    try testing.expectEqual(@as(u8, 0x10), request[0]); // call tag
    const request_id = std.mem.readInt(u64, request[1..9], .big);
    try testing.expectEqual(@as(u64, 1), request_id);

    // Next slot should be 1 (slot 0 is in_flight).
    try testing.expectEqual(@as(?u8, 1), wd.acquire_slot());
}

test "WorkerDispatch: poll detects completion" {
    var wd = WorkerDispatchType(4).init_test();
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

    // Simulate sidecar writing a RESULT.
    simulate_result(&wd, 0, 1, .success, "result_data_123");

    wd.poll_completions(&DummyStorage{}, 0);

    try testing.expectEqual(WorkerDispatchType(4).Entry.State.completed, wd.entries[0].state);
    try testing.expectEqual(protocol.WorkerOutcome.returned, wd.entries[0].outcome);
    try testing.expectEqualSlices(
        u8,
        "result_data_123",
        wd.entries[0].result_data[0..wd.entries[0].result_len],
    );
}

test "WorkerDispatch: take_completed returns entry" {
    var wd = WorkerDispatchType(4).init_test();
    defer wd.deinit_test();

    // No completed entries yet.
    try testing.expect(wd.take_completed() == null);

    wd.dispatch(0, "worker_a", "", .{ .op = 10, .index = 0 }, test_owner, 300, test_timeout_ticks);
    simulate_result(&wd, 0, 1, .success, "done");
    wd.poll_completions(&DummyStorage{}, 0);

    const entry = wd.take_completed();
    try testing.expect(entry != null);
    try testing.expectEqual(@as(u64, 10), entry.?.dispatch_op);

    // Release and verify it's free.
    wd.release(entry.?);
    try testing.expectEqual(WorkerDispatchType(4).Entry.State.free, wd.entries[0].state);
    try testing.expectEqual(@as(?u8, 0), wd.acquire_slot());
}

test "WorkerDispatch: failure result" {
    var wd = WorkerDispatchType(4).init_test();
    defer wd.deinit_test();

    wd.dispatch(
        0,
        "flaky_worker",
        "",
        .{ .op = 15, .index = 0 },
        test_owner,
        400,
        test_timeout_ticks,
    );
    simulate_result(&wd, 0, 1, .failure, "error: timeout");
    wd.poll_completions(&DummyStorage{}, 0);

    try testing.expectEqual(protocol.WorkerOutcome.failed, wd.entries[0].outcome);
    try testing.expectEqualSlices(
        u8,
        "error: timeout",
        wd.entries[0].result_data[0..wd.entries[0].result_len],
    );
}

test "WorkerDispatch: a dispatch past its deadline ends as dead, and a late answer is ignored" {
    var wd = WorkerDispatchType(4).init_test();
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

    comptime assert(test_timeout_ticks == 3000);
    try testing.expectEqual(test_timeout_ticks, wd.entries[0].timeout_ticks);

    // Not past deadline yet.
    try testing.expect(wd.expire_past_deadline(3099) == null);
    try testing.expectEqual(WorkerDispatchType(4).Entry.State.in_flight, wd.entries[0].state);

    // Past deadline: it ends as an answered one does.
    const expired = wd.expire_past_deadline(3100).?;
    try testing.expectEqual(@as(u64, 20), expired.dispatch_op);
    try testing.expectEqual(protocol.WorkerOutcome.no_answer, expired.outcome);
    try testing.expectEqual(@as(usize, 0), expired.result_len);
    try testing.expect(wd.take_completed().? == expired);
    // Once.
    try testing.expect(wd.expire_past_deadline(9000) == null);

    // The worker answers after all.
    simulate_result(&wd, 0, 1, .success, "late");
    wd.poll_completions(&DummyStorage{}, 0);
    try testing.expectEqual(protocol.WorkerOutcome.no_answer, wd.entries[0].outcome);
    try testing.expectEqual(@as(usize, 0), wd.entries[0].result_len);
    wd.invariants();
}

test "WorkerDispatch: each dispatch is ended at its own timeout" {
    // There was one deadline for every worker. Each now has its
    // operation's, given with its CALL.
    var wd = WorkerDispatchType(4).init_test();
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
        test_owner,
        200,
        timeout_short_ticks,
    );
    wd.invariants();

    try testing.expect(wd.expire_past_deadline(200 + timeout_short_ticks - 1) == null);
    const short = wd.expire_past_deadline(200 + timeout_short_ticks).?;
    try testing.expectEqual(@as(u64, 41), short.dispatch_op);
    try testing.expectEqual(protocol.WorkerOutcome.no_answer, short.outcome);
    try testing.expectEqual(WorkerDispatchType(4).Entry.State.in_flight, wd.entries[0].state);

    // Past the default and everything short of its own: still running.
    try testing.expect(wd.expire_past_deadline(100 + test_timeout_ticks) == null);
    try testing.expect(wd.expire_past_deadline(100 + timeout_long_ticks - 1) == null);
    try testing.expectEqual(WorkerDispatchType(4).Entry.State.in_flight, wd.entries[0].state);
    const long = wd.expire_past_deadline(100 + timeout_long_ticks).?;
    try testing.expectEqual(@as(u64, 40), long.dispatch_op);
    try testing.expectEqual(protocol.WorkerOutcome.no_answer, long.outcome);
    try testing.expect(wd.expire_past_deadline(100 + 2 * timeout_long_ticks) == null);
    wd.invariants();
}

/// Answers every query with a row set of no columns and no rows, and
/// counts them.
const CountingStorage = struct {
    pub const QueryMode = enum { query, query_all };
    calls: *u32,

    pub fn query_raw(
        storage: *const CountingStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        out: []u8,
    ) ?[]const u8 {
        storage.calls.* += 1;
        @memset(out[0..6], 0); // column_count: u16, row_count: u32.
        return out[0..6];
    }
};

/// Play the worker asking the database something.
fn simulate_query(wd: anytype, slot_index: u8, request_id: u64, query_id: u16) void {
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
    slot.response[pos] = 0x00; // mode: one row.
    slot.response[pos + 1] = 0; // param_count.
    pos += 2;

    const response_len: u32 = @intCast(pos);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
    @atomicStore(u32, &slot.header.sidecar_seq, wd.server_seqs[slot_index], .release);
}

test "WorkerDispatch: a worker's queries are answered up to the limit, and one more ends it" {
    var wd = WorkerDispatchType(4).init_test();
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
        simulate_query(&wd, 0, request_id, query_id);
        wd.poll_completions(&storage, 0);

        try testing.expectEqual(@as(u32, query_id) + 1, calls);
        try testing.expectEqual(WorkerDispatchType(4).Entry.State.in_flight, wd.entries[0].state);
        // The answer: [tag][request_id][query_id][row set of 6 bytes].
        try testing.expectEqual(@as(u32, 1 + 8 + 2 + 6), slot.header.request_len);
        try testing.expectEqual(@intFromEnum(protocol.CallTag.query_result), slot.request[0]);
        try testing.expectEqual(query_id, std.mem.readInt(u16, slot.request[9..11], .big));
        wd.invariants();
    }

    // One more. The database is not asked; the worker is told its
    // query failed (no row set), and has failed.
    simulate_query(&wd, 0, request_id, constants.worker_queries_max);
    wd.poll_completions(&storage, 0);
    try testing.expectEqual(@as(u32, constants.worker_queries_max), calls);
    try testing.expectEqual(WorkerDispatchType(4).Entry.State.completed, wd.entries[0].state);
    try testing.expectEqual(protocol.WorkerOutcome.failed, wd.entries[0].outcome);
    try testing.expectEqual(@as(usize, 0), wd.entries[0].result_len);
    try testing.expectEqual(@as(u32, 1 + 8 + 2), slot.header.request_len);
    try testing.expectEqual(
        @as(u16, constants.worker_queries_max),
        std.mem.readInt(u16, slot.request[9..11], .big),
    );

    // Whatever it then returns is not its result.
    simulate_result(&wd, 0, request_id, .success, "{}");
    wd.poll_completions(&storage, 0);
    try testing.expectEqual(protocol.WorkerOutcome.failed, wd.entries[0].outcome);
    try testing.expectEqual(@as(u32, constants.worker_queries_max), calls);
    wd.invariants();
}

test "WorkerDispatch: invariants" {
    var wd = WorkerDispatchType(4).init_test();
    defer wd.deinit_test();

    wd.invariants();

    wd.dispatch(0, "a", "", .{ .op = 1, .index = 0 }, test_owner, 10, test_timeout_ticks);
    wd.dispatch(1, "b", "", .{ .op = 2, .index = 0 }, test_owner, 20, test_timeout_ticks);
    wd.invariants();

    simulate_result(&wd, 0, 1, .success, "");
    wd.poll_completions(&DummyStorage{}, 0);
    wd.invariants();

    wd.release(&wd.entries[0]);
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
