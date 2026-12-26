//! Worker dispatch — concurrent CALL/RESULT over shared memory.
//!
//! Manages a separate SHM region for worker dispatch (distinct from
//! the HTTP request ShmBus). The server sends CALLs when dispatching
//! workers, and polls for RESULTs when workers complete.
//!
//! The same layout as ShmBus, under the same rule: rule H, the hand-off
//! (`shm_layout.zig`; docs/guide/sidecar-protocol.md). A slot is the
//! server's or one process's, and changes hands by one store of one word:
//!
//!   - the server gives it with `assignment = g` (`dispatch`), after the
//!     CALL, its length and CRC, and `owner`;
//!   - inside the run the two sides take turns: the process hands over
//!     with `turn = g + k` (its k-th QUERY stands in the answer area),
//!     the server hands back with `reply = g + k` (the QUERY_RESULT
//!     stands in the request area: `query_take`);
//!   - the process gives the slot back with `done = g`, its last store
//!     for the run, whatever happened (`poll_completions`);
//!   - a stop is `cancel = g`, one store (`stop`): it asks, and takes
//!     nothing away. The server then looks at `done` alone;
//!   - a process gone before `done` holds the slot until its reap
//!     (`end_lost`, `process_reaped`).
//!
//! **Why a separate region, not multiplexed into ShmBus.** The two
//! transports share their layout but not their semantics:
//!
//!   - ShmBus: HTTP request dispatch. Bounded latency (handler must
//!     finish within a request deadline), one CALL and one answer a
//!     hand-off, and the slot is pinned to a pipeline slot.
//!   - Worker dispatch: background work. Unbounded latency (a worker
//!     may block on an external API for seconds), the run's queries
//!     inside one hand-off, and the slot is pinned 1:1 to a WAL
//!     dispatch entry so the server knows which pending dispatch a
//!     RESULT completes. Lifecycle lives in `Entry.State` on the server
//!     side; nothing is decided by reading a state out of shared memory.
//!
//! **The server owns a worker's state; a sidecar process runs what it
//! is given.** A process runs a CALL only if the slot's `owner` names
//! it, and the number it came under is new (`assignment`). So a process
//! that starts later finds nothing left over to run, and two processes
//! never run one worker. What happens to a worker whose process ended
//! is the server's decision (`Server.workers_of_ended_process`), not a
//! consequence of what bytes were left in the slot.
//!
//! Both sides busy-poll the words. No futex dependency.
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
        // SHM layout: rule H's, the request region's too
        // =============================================================

        /// Rule H's slot header (`shm_layout.HandoffSlotHeader`): six
        /// words, the frames' lengths and CRCs, a 64 KiB block. Read by
        /// no one in the server as an invariant: a process can write it.
        pub const SlotHeader = shm_layout.HandoffSlotHeader;

        const slot_data_size = constants.frame_max;
        /// The largest CALL: tag, request id, name length, name, args.
        const call_size_max = 1 + 8 + 2 + constants.worker_name_max + constants.worker_args_max;

        pub const SlotPair = shm_layout.HandoffSlotType(slot_data_size);

        pub const RegionHeader = shm_layout.RegionHeader;

        pub const Region = extern struct {
            header: shm_layout.HandoffRegionHeader,
            slots: [max_entries]SlotPair,

            comptime {
                assert(@offsetOf(Region, "slots") == shm_layout.handoff_block_size);
                assert(@sizeOf(Region) == shm_layout.handoff_block_size +
                    @as(usize, max_entries) * @sizeOf(SlotPair));
                // 16 slots: 9.06 MiB, of which 1.06 MiB is the blocks.
                assert(@sizeOf(Region) <= 16 * 1024 * 1024);
            }
        };

        // =============================================================
        // Entry — per-slot worker dispatch state
        // =============================================================

        pub const Entry = struct {
            state: State = .free,
            /// The run's assignment (rule H): the number its CALL was
            /// published under, whose exchanges are `g + 1` on
            /// (`shm_layout.exchange`). Kept until the entry is free,
            /// after the slot is reclaimed too.
            assignment: u64 = 0,
            /// Wide enough never to wrap, so a late frame from an
            /// earlier use of the slot can never match a later one
            /// (as the request region's: `decision-runtime-topology.md`,
            /// decision B).
            request_id: u64 = 0,
            /// Which dispatch this is: with `dispatch_index`, its entry
            /// in the pending index (`dispatch_id`).
            dispatch_op: u64 = 0,
            dispatch_index: u8 = 0,
            /// The worker process the run was given to (`owner`). Kept
            /// after the run is over, until the entry is free: a
            /// process with an entry that is not free is not idle
            /// (`idle`, I7).
            owner: u64 = 0,
            /// The server's tick count when the CALL was sent: the
            /// run's timeout counts from it.
            dispatched_tick: u32 = 0,
            /// The server's tick count when its answer arrived: a
            /// RESULT, or the QUERY that cut it short
            /// (`poll_completions`). With `dispatched_tick`, how long its
            /// record says the run took (`failure_record.Duration`).
            answered_tick: u32 = 0,
            /// The worker's timeout, in ticks: its operation's, given
            /// by the server with the CALL (`dispatch`). Past it the
            /// caller ends the run (`expire_past_deadline`, `stop`).
            timeout_ticks: u32 = 0,
            /// What the RESULT said, when `completed` with
            /// `run_failure` none or failed: `protocol.WorkerResult`,
            /// whose slices are copied here (`result_data`).
            result_kind: ResultKind = .none,
            result_operation: protocol.OperationValue = 0,
            result_id: u128 = 0,
            /// A named operation's data, or the text of the worker's
            /// failure.
            result_data: [constants.worker_result_max]u8 = undefined,
            result_len: u16 = 0,
            /// A failure's class (protocol 26): set exactly when
            /// `result_kind` is `failed`. Null by default, so that a free
            /// entry is all zeros and is let go by a memset
            /// (`src/write_ledger.txt`).
            result_class: ?protocol.FailureClass = null,
            /// How many queries the worker has been answered: its next
            /// QUERY stands at `turn = g + queries + 1`.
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
            /// grace the process has to finish. `stop_grace_ticks` is
            /// not zero exactly when `stopping`; the two are kept apart
            /// (not one deadline) so the comparison wraps as the tick
            /// count does.
            stop_tick: u32 = 0,
            stop_grace_ticks: u32 = 0,
            /// The grace passed and the server was asked to kill the
            /// process (`stop_overdue`): once (I9). From then on the
            /// slot is not looked at: its process's close and reap free
            /// the entry.
            kill_asked: bool = false,
            /// When `stopping`: the process stored `done = g` (rule H),
            /// its last store for the run: the slot is the server's
            /// again, reclaimed in the poll that saw it. The entry waits
            /// for the server to free it and to replace the process
            /// (`take_settled`), in that same poll.
            settled: bool = false,
            /// Its process was reaped by its supervisor before the server
            /// ended the run (`process_reaped`): it reads and writes
            /// nothing any more, so `end_lost` frees the entry at once.
            owner_reaped: bool = false,

            pub const ResultKind = enum(u8) { none, named, failed };

            pub const RunFailure = enum(u8) {
                none,
                /// The worker answered with the failure flag, of the
                /// class `result_class`.
                failed,
                /// It asked more than `constants.worker_queries_max`.
                /// Not an answer: the server ends the run on its own
                /// word, as at a deadline (`take_cut_short`, `stop`),
                /// and the run's entry is never `completed`.
                queries_too_many,
                /// It handed the turn over (`turn = g + k`) with no
                /// QUERY of this run in the answer area: a length past
                /// the area, a CRC that does not match the server's
                /// copy, another tag or request id, or a payload that
                /// does not parse. Not answered; cut short as a query
                /// past the most is (`take_cut_short`), its process
                /// waiting on `cancel`.
                query_malformed,
                /// It finished (`done = g`) with no RESULT of this run
                /// (no answer, a length past the area, a CRC that does
                /// not match, another tag or request id), or with one
                /// that is not a worker's (`protocol.parse_worker_result`
                /// refused it).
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

            /// A run the server cut short on its own word, in the poll
            /// that read its QUERY (`take_cut_short`).
            pub fn cut_short(entry: *const Entry) bool {
                return entry.run_failure == .queries_too_many or
                    entry.run_failure == .query_malformed;
            }

            pub const State = enum(u8) {
                free = 0,
                /// Assignment `g` stands; the worker has not finished.
                /// With `run_failure` set (`cut_short`) the server has
                /// cut the run short, and ends it in the same poll
                /// (`take_cut_short`): nothing more of the slot is read.
                in_flight = 1,
                /// The worker finished (`done = g`): its RESULT, read
                /// whole into the entry, or the failure that it is not
                /// one (`answer_malformed`). The slot is reclaimed. The
                /// answer waits here for the server to take it
                /// (`take_completed`, `release`).
                completed = 2,
                /// The server ended the run without its process's word
                /// (its deadline, or a query cut short) and stored
                /// `cancel = g`. The slot is still the process's, and
                /// the entry waits for its `done = g` (`settled`), its
                /// close, or its kill. Nothing of the answer area is
                /// read, and the slot is given to no other run until
                /// then.
                stopping = 3,
                /// The run ended because its process is gone (its
                /// connection closed, after its kill was asked or not:
                /// `end_lost`) before it stored `done`, and that process
                /// is not yet reaped: it may still run, and read and
                /// write the slot. Nothing in the slot is read, and the
                /// slot is given to no other run, until its reap
                /// (`process_reaped`).
                gone = 4,
            };
        };

        // =============================================================
        // Dispatch state
        // =============================================================

        entries: [max_entries]Entry = [_]Entry{.{}} ** max_entries,
        next_request_id: u64 = 1,
        region: ?*Region = null,
        shm_fd: posix.fd_t = -1,
        /// The region's assignment counter (`shm_layout.Assignments`).
        assignments_next: shm_layout.Assignments = .{},
        /// Each slot's standing assignment, as published: 0 once
        /// reclaimed (`assignment = 0`). The server's own record, which
        /// it trusts; the region's word is memory a process can write.
        assignments: [max_entries]u64 = [_]u64{0} ** max_entries,
        /// The server's copy of the frame it is reading from a slot:
        /// every check and parse reads these bytes, which no other
        /// process can write. One buffer: a frame is read, acted on and
        /// done with inside one slot's turn of `poll_completions`
        /// (`result_take` copies what it keeps into its entry).
        /// Heap-allocated, `frame_max` bytes.
        answer: ?*[slot_data_size]u8 = null,

        // =============================================================
        // Init / deinit
        // =============================================================

        /// Create the worker SHM region. Rule H rests on the region being
        /// fresh (its assignment numbers start again at every start): the
        /// name is unlinked, opened exclusively and zeroed, so a process
        /// of an earlier server keeps the old, unlinked object and never
        /// sees this one (`fresh`, after the memset).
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
            self.answer = std.heap.page_allocator.create([slot_data_size]u8) catch
                return error.OutOfMemory;

            if (!self.region_init()) {
                log.err("worker shm: {s}: a word of the region was written between its " ++
                    "creation and its check: another process of this user opened it; not " ++
                    "started", .{path});
                return error.RegionNotFresh;
            }
            log.info("worker shm: region={d}B, {d} slots", .{ @sizeOf(Region), max_entries });
        }

        /// Zero the region, check it fresh, then write its header's
        /// fields. Struct defaults don't apply to mmap'd memory. False,
        /// the header unwritten, when it is not fresh.
        fn region_init(self: *WorkerDispatch) bool {
            const region = self.region.?;
            @memset(@as([*]u8, @ptrCast(region))[0..@sizeOf(Region)], 0);
            if (!self.fresh()) return false;
            region.header.header.slot_count = max_entries;
            region.header.header.frame_max = slot_data_size;
            return true;
        }

        /// Rule H's precondition: the region is fresh, every word of
        /// every slot 0, so that no `done` left by a process of an
        /// earlier server can match this server's first assignment.
        /// Checked right after the region is zeroed, before its name is
        /// given to any process: from then on the words are memory a
        /// process can write, and the server trusts only its own record
        /// (`assignments`). The name is known (`tiger-<port>-workers`),
        /// and a process of the same user could open it once it exists
        /// and write into it between the memset and this check: then the
        /// check fails, and the server refuses to start (`create`)
        /// rather than stop on an assertion; a region that only another
        /// process wrote into is the operator's to look at, not a bug of
        /// the server's.
        fn fresh(self: *const WorkerDispatch) bool {
            const region = self.region.?;
            for (&region.slots, self.assignments) |*slot, assignment| {
                assert(assignment == 0);
                inline for (.{ "assignment", "owner", "cancel", "reply", "done", "turn" }) |word| {
                    if (@atomicLoad(u64, &@field(slot.header, word), .seq_cst) != 0) return false;
                }
            }
            return true;
        }

        pub fn deinit(self: *WorkerDispatch) void {
            if (self.answer) |answer| {
                std.heap.page_allocator.destroy(answer);
                self.answer = null;
            }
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
            self.answer = std.heap.page_allocator.create([slot_data_size]u8) catch
                @panic("worker_dispatch: test answer alloc failed");
            // Anonymous and private: nothing else can write it.
            assert(self.region_init());
            return self;
        }

        pub fn deinit_test(self: *WorkerDispatch) void {
            if (self.answer) |answer| {
                std.heap.page_allocator.destroy(answer);
                self.answer = null;
            }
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
                if (entry.state == .free) {
                    // Pair: a free entry's slot was reclaimed (`free`).
                    assert(self.assignments[i] == 0);
                    return @intCast(i);
                }
            }
            return null;
        }

        /// Dispatch a worker CALL to the given SHM slot: publish it to
        /// `owner` (rule H). The frame's bytes, length and CRC in the
        /// request area, then `owner`, then `assignment = g`, a number
        /// never used before in this region: that store is the publish.
        /// From then until `done = g` or the process's reap the server
        /// stores into the slot only `cancel`, and, on its turn in the
        /// run, a QUERY_RESULT with its `reply`. The largest name and
        /// args a dispatch can have fit a slot (below), so there is no
        /// CALL that cannot be sent.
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
            // Pair: free state implies no active dispatch, and the slot
            // reclaimed: the server's own record, trusted (a process can
            // write the region's `assignment`).
            assert(self.entries[slot_index].dispatch_op == 0);
            assert(self.assignments[slot_index] == 0);
            assert(name.len > 0);
            assert(name.len <= constants.worker_name_max);
            assert(args.len <= constants.worker_args_max);
            assert(id.valid());
            assert(owner != 0);
            assert(timeout_ticks >= constants.worker_timeout_min_ms / constants.tick_ms);
            assert(timeout_ticks <= constants.worker_timeout_max_ticks);

            const region = self.region.?;
            const slot = &region.slots[slot_index];

            // Build CALL frame directly into SHM request area: the slot
            // is the server's.
            const payload_len = protocol.build_call(
                &slot.request,
                self.next_request_id,
                name,
                args,
            ).?;
            assert(payload_len <= call_size_max);

            const assignment = self.assignments_next.take();
            self.assignments[slot_index] = assignment;

            // CRC convention (len ++ payload) is defined in shm_layout.
            const len32: u32 = @intCast(payload_len);
            slot.header.request_len = len32;
            slot.header.request_crc = shm_layout.crc_frame(len32, &slot.request);
            // `owner` only while `assignment` is 0: a process that loads
            // `assignment` twice around its load of `owner` and finds
            // the same number knows `owner` was not stored in between.
            @atomicStore(u64, &slot.header.owner, owner, .seq_cst);
            @atomicStore(u64, &slot.header.assignment, assignment, .seq_cst);

            // Mark entry.
            self.entries[slot_index] = .{
                .state = .in_flight,
                .assignment = assignment,
                .request_id = self.next_request_id,
                .dispatch_op = id.op,
                .dispatch_index = id.index,
                .owner = owner,
                .dispatched_tick = tick,
                .timeout_ticks = timeout_ticks,
            };

            self.next_request_id += 1;
        }

        /// Poll the slots (rule H). For an `in_flight` entry: `done = g`
        /// ends the run, its RESULT read from the server's copy (entry →
        /// `completed`, the slot reclaimed); otherwise `turn = g + k`,
        /// for the QUERY the server expects next, is the server's turn:
        /// the QUERY is read, run and answered with `reply = g + k`
        /// (`query_take`), and one past the most, or one that is not
        /// one, cuts the run short (`take_cut_short`). For a `stopping`
        /// entry only `done = g` is looked at: the run's process has
        /// finished with the slot (`settled`), and nothing of what it
        /// wrote is read (I8). An entry that waits for the server (cut
        /// short, settled) or for its process's close (`kill_asked`) is
        /// not looked at. `tick` is the server's tick count, for
        /// `Entry.answered_tick`.
        pub fn poll_completions(self: *WorkerDispatch, storage: anytype, tick: u32) void {
            const region = self.region orelse return;

            for (&self.entries, 0..) |*entry, i| {
                switch (entry.state) {
                    .free, .completed, .gone => continue,
                    .in_flight => if (entry.run_failure != .none) continue,
                    .stopping => if (entry.settled or entry.kill_asked) continue,
                }
                const slot_index: u8 = @intCast(i);
                const assignment = self.assignments[i];
                // Pair: an active entry's slot stands assigned, under its
                // own number.
                assert(assignment != 0);
                assert(assignment == entry.assignment);

                const slot = &region.slots[i];
                if (@atomicLoad(u64, &slot.header.done, .seq_cst) == assignment) {
                    if (entry.state == .stopping) {
                        log.debug("ref={x:0>32}: worker slot {d}: the stopped run's process " ++
                            "has finished with its slot", .{ entry.reference, slot_index });
                        entry.settled = true;
                    } else {
                        self.result_take(entry, slot, slot_index);
                        assert(entry.state == .completed);
                        entry.answered_tick = tick;
                    }
                    self.reclaim(slot_index);
                    continue;
                }
                if (entry.state == .stopping) continue;

                // Equality only: a stale `turn` matches nothing.
                const expected = shm_layout.exchange(assignment, @as(u64, entry.queries) + 1);
                if (@atomicLoad(u64, &slot.header.turn, .seq_cst) != expected) continue;
                self.query_take(entry, slot, slot_index, storage);
                if (entry.run_failure != .none) {
                    assert(entry.state == .in_flight);
                    assert(entry.cut_short());
                    entry.answered_tick = tick;
                }
            }
        }

        /// The slot is the server's again: `assignment = 0`, one store,
        /// once its process stored `done = g` or was reaped. `owner`, the
        /// lengths and both areas keep their old bytes until the next
        /// publish replaces them, and a process that reads 0 skips the
        /// slot.
        fn reclaim(self: *WorkerDispatch, slot_index: u8) void {
            assert(slot_index < max_entries);
            assert(self.assignments[slot_index] != 0);
            self.assignments[slot_index] = 0;
            const slot = &self.region.?.slots[slot_index];
            @atomicStore(u64, &slot.header.assignment, 0, .seq_cst);
        }

        /// The server has ended the run in `entry` without its
        /// process's word: its deadline passed (`expire_past_deadline`),
        /// or it was cut short (`take_cut_short`). `cancel = g`, one
        /// store: it asks the process to stop, and takes nothing away.
        /// The slot stays the process's until it stores `done = g`
        /// (`settled`), or it is killed after `grace_ticks`
        /// (`stop_overdue`), and reaped. The entry keeps its owner: the
        /// process is not idle until then (I7).
        pub fn stop(self: *WorkerDispatch, entry: *Entry, tick: u32, grace_ticks: u32) void {
            assert(entry.state == .in_flight);
            assert(entry.run_failure == .none or entry.cut_short());
            assert(entry.result_len == 0);
            assert(entry.owner != 0);
            assert(grace_ticks > 0);
            assert(!entry.kill_asked);
            assert(!entry.settled);
            const slot_index = self.entry_index(entry);
            assert(self.assignments[slot_index] == entry.assignment);
            const slot = &self.region.?.slots[slot_index];
            @atomicStore(u64, &slot.header.cancel, entry.assignment, .seq_cst);
            entry.state = .stopping;
            entry.stop_tick = tick;
            entry.stop_grace_ticks = grace_ticks;
        }

        /// The first `stopping` entry whose grace has passed and whose
        /// process the server has not yet been asked to kill, or null.
        /// It is marked asked: the kill is asked for once (I9). The
        /// entry is freed when the killed process's connection closes
        /// and it is reaped (`entry_of`, `end_lost`, `process_reaped`).
        pub fn stop_overdue(self: *WorkerDispatch, tick: u32) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state != .stopping) continue;
                if (entry.kill_asked) continue;
                // Taken in the poll that saw it (`take_settled`).
                assert(!entry.settled);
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
        /// finished (`in_flight`), or being stopped (`stopping`), or
        /// null. For the server to decide what becomes of it when that
        /// process has ended (`Workers.workers_of_ended_process`), which
        /// frees it. None is `completed`, cut short or settled: those
        /// are taken in the poll that made them, and a close is never
        /// between that poll and its take.
        pub fn entry_of(self: *WorkerDispatch, owner: u64) ?*Entry {
            assert(owner != 0);
            for (&self.entries) |*entry| {
                if (entry.owner != owner) continue;
                if (entry.state == .in_flight or entry.state == .stopping) {
                    if (entry.state == .in_flight) assert(entry.run_failure == .none);
                    assert(!entry.settled);
                    return entry;
                }
            }
            return null;
        }

        /// The process of an `in_flight` entry is gone (its connection
        /// closed, read before the poll that would have seen its `done`),
        /// and it stored `done = g` first: it finished its run, and its
        /// RESULT stands whole in the slot, stored before `done` and not
        /// touched after it. Taken as `poll_completions` takes it (the
        /// entry `completed`, the slot reclaimed), so that a run that
        /// answered is not ended as one that did not. False, and nothing
        /// read but `done`, when it had not finished.
        pub fn lost_answer_take(self: *WorkerDispatch, entry: *Entry, tick: u32) bool {
            assert(entry.state == .in_flight);
            assert(entry.run_failure == .none);
            const slot_index = self.entry_index(entry);
            const assignment = self.assignments[slot_index];
            assert(assignment == entry.assignment);
            const slot = &self.region.?.slots[slot_index];
            if (@atomicLoad(u64, &slot.header.done, .seq_cst) != assignment) return false;
            self.result_take(entry, slot, slot_index);
            assert(entry.state == .completed);
            entry.answered_tick = tick;
            self.reclaim(slot_index);
            return true;
        }

        /// The process of an `in_flight` or `stopping` entry is gone (its
        /// connection closed): no answer will come, and nothing is left
        /// to stop. If it stored `done = g` before it went, it stores
        /// nothing more, and the slot is the server's: the entry is free
        /// now (what it wrote is not read). So too if it was reaped
        /// already (`owner_reaped`). Otherwise it is held (`gone`) until
        /// its reap (`process_reaped`): until then the process may still
        /// run and touch the slot, and a run given the slot would be
        /// read by it.
        pub fn end_lost(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .in_flight or entry.state == .stopping);
            const slot_index = self.entry_index(entry);
            const assignment = self.assignments[slot_index];
            assert(assignment == entry.assignment);
            const slot = &self.region.?.slots[slot_index];
            const done = @atomicLoad(u64, &slot.header.done, .seq_cst) == assignment;
            if (done or entry.owner_reaped) return self.free(entry);
            entry.state = .gone;
            entry.stop_grace_ticks = 0;
            entry.kill_asked = false;
            entry.run_failure = .none;
        }

        /// The process `owner` was reaped by its supervisor: it reads
        /// and writes nothing any more. Its entry held after its run
        /// ended (`gone`) is freed, its slot reclaimed; one whose run the
        /// server has not ended yet (its close not read) is freed when it
        /// is (`end_lost`).
        pub fn process_reaped(self: *WorkerDispatch, owner: u64) void {
            assert(owner != 0);
            for (&self.entries) |*entry| {
                if (entry.state == .free or entry.owner != owner) continue;
                switch (entry.state) {
                    .gone => self.free(entry),
                    .in_flight, .stopping, .completed => entry.owner_reaped = true,
                    .free => unreachable,
                }
            }
        }

        /// The RESULT of a run whose process stored `done = g`, copied
        /// into the server's own buffer (`answer`) and checked there: its
        /// length within the area, its CRC, a RESULT's tag and this run's
        /// request id. The process stores nothing more after `done`, so
        /// the length and CRC are loaded once and are what it stored. One
        /// that is not whole fails the run now, as an answer that is not
        /// a worker's (`answer_malformed`): the process said it had
        /// finished, so there is nothing to wait for.
        fn result_take(
            self: *WorkerDispatch,
            entry: *Entry,
            slot: *const SlotPair,
            slot_index: u8,
        ) void {
            assert(entry.state == .in_flight);
            assert(slot_index < max_entries);
            const answer = self.answer.?;
            const response_len = slot.header.response_len;
            const response_crc = slot.header.response_crc;
            const why: []const u8 = why: {
                if (response_len == 0) break :why "it finished with no answer";
                if (response_len > slot_data_size) break :why "a length past the area";
                const bytes = answer[0..response_len];
                stdx.copy_disjoint(.exact, u8, bytes, slot.response[0..response_len]);
                if (shm_layout.crc_frame(response_len, bytes) != response_crc) {
                    break :why "a CRC that does not match";
                }
                const frame = protocol.parse_sidecar_frame(bytes) orelse
                    break :why "not a frame";
                if (frame.tag != .result) break :why "not a RESULT";
                if (frame.request_id != entry.request_id) break :why "another request's";
                return handle_result(entry, frame.payload);
            };
            log.mark.warn("ref={x:0>32}: worker slot {d}: its run finished with no RESULT " ++
                "of its own ({s}): taken as a failure", .{ entry.reference, slot_index, why });
            entry.state = .completed;
            entry.run_failure = .answer_malformed;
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
                .failed => |failed| failed.text,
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
                .failed => |failed| {
                    entry.result_kind = .failed;
                    entry.run_failure = .failed;
                    entry.result_class = failed.class;
                },
            }
            stdx.copy_disjoint(.exact, u8, entry.result_data[0..data.len], data);
            entry.result_len = @intCast(data.len);
        }

        /// The server's turn in a run (`turn = g + k`): the k-th QUERY,
        /// copied out of the answer area into the server's buffer and
        /// checked there, then run, and its QUERY_RESULT written in the
        /// request area with its length and CRC; then `reply = g + k`,
        /// last: the turn is the process's again. The entry stays
        /// `in_flight`. A QUERY that is not one is not answered, and
        /// cuts the run short (`query_malformed`). The one past the most
        /// is answered with no row set and cuts it short
        /// (`queries_too_many`).
        fn query_take(
            self: *WorkerDispatch,
            entry: *Entry,
            slot: *SlotPair,
            slot_index: u8,
            storage: anytype,
        ) void {
            assert(entry.state == .in_flight);
            assert(entry.run_failure == .none);
            assert(slot_index < max_entries);
            assert(entry.queries <= constants.worker_queries_max);
            const k: u64 = @as(u64, entry.queries) + 1;

            const query = self.query_copy(entry, slot, slot_index) orelse {
                entry.run_failure = .query_malformed;
                return;
            };

            // A worker has a fixed number of queries. One more and it
            // has failed: it is told so (a QUERY_RESULT with no row
            // set is a query that could not run), the database is not
            // asked, and nothing it sends after this is read as its
            // run's. The server ends the run on its own word, as at a
            // deadline (`take_cut_short`): the process is still in its
            // function, which may catch the failed query and go on.
            const over_limit = entry.queries == constants.worker_queries_max;
            if (over_limit) {
                log.warn("ref={x:0>32}: worker slot {d}: more than {d} queries: taken as " ++
                    "a failure", .{
                    entry.reference,
                    slot_index,
                    constants.worker_queries_max,
                });
            }

            // The QUERY_RESULT is built where it is sent, in the slot's
            // request area, which no process writes: the rows behind
            // the room for its header, so whatever the query returns
            // fits the frame, then the header. The process reads none
            // of it until `reply`, below, and `query` is the server's
            // copy of its QUERY. A failed query sends the header alone,
            // whatever it wrote behind it.
            const header_size = protocol.query_result_header_size;
            const row_set = if (over_limit)
                null
            else
                query_run(query, slot_index, storage, slot.request[header_size..]);
            if (row_set) |rows| assert(rows.ptr == slot.request[header_size..].ptr);
            const row_set_len = if (row_set) |rows| rows.len else 0;
            const header_len = protocol.query_result_header_write(
                &slot.request,
                entry.request_id,
                query.query_id,
            );
            assert(header_len == header_size);
            const len32: u32 = @intCast(header_len + row_set_len);
            assert(len32 <= slot_data_size);
            slot.header.request_len = len32;
            slot.header.request_crc = shm_layout.crc_frame(len32, &slot.request);
            const reply = shm_layout.exchange(entry.assignment, k);
            @atomicStore(u64, &slot.header.reply, reply, .seq_cst);

            if (over_limit) {
                assert(entry.result_len == 0);
                entry.run_failure = .queries_too_many;
            } else {
                entry.queries += 1;
            }
        }

        /// The QUERY the process handed the turn over with, copied into
        /// the server's buffer (`answer`) and parsed from the copy: the
        /// process stores nothing while the turn is the server's, so its
        /// length and CRC are loaded once. Null, with one warning, when
        /// it is not a QUERY of this run.
        fn query_copy(
            self: *WorkerDispatch,
            entry: *const Entry,
            slot: *const SlotPair,
            slot_index: u8,
        ) ?protocol.QueryPayload {
            const answer = self.answer.?;
            const response_len = slot.header.response_len;
            const response_crc = slot.header.response_crc;
            const why: []const u8 = why: {
                if (response_len > slot_data_size) break :why "a length past the area";
                const bytes = answer[0..response_len];
                stdx.copy_disjoint(.exact, u8, bytes, slot.response[0..response_len]);
                if (shm_layout.crc_frame(response_len, bytes) != response_crc) {
                    break :why "a CRC that does not match";
                }
                const frame = protocol.parse_sidecar_frame(bytes) orelse
                    break :why "not a frame";
                if (frame.tag != .query) break :why "not a QUERY";
                if (frame.request_id != entry.request_id) break :why "another request's";
                if (protocol.parse_query_payload(frame.payload)) |query| return query;
                break :why "cut short, or of an unknown mode";
            };
            log.mark.warn("ref={x:0>32}: worker slot {d}: its turn handed over with no QUERY " ++
                "of its own ({s}): taken as a failure", .{ entry.reference, slot_index, why });
            return null;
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
        /// The storage's own `query` stops at the second; run here as
        /// `query_all`, the warning says how many there are.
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
            const rows = storage.query_raw_worker(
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

        /// The first `in_flight` entry the server cut short (a query
        /// past its most, or a turn handed over with no QUERY:
        /// `Entry.cut_short`), or null. The caller ends the run and
        /// stops it (`stop`), as at a deadline, which takes it out of
        /// this search. Never `release`d from here: its process has not
        /// finished with the slot.
        pub fn take_cut_short(self: *WorkerDispatch) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state != .in_flight) continue;
                if (entry.run_failure == .none) continue;
                assert(entry.cut_short());
                return entry;
            }
            return null;
        }

        /// The first `stopping` entry whose process stored `done = g`
        /// (`settled`), or null. The caller releases it.
        pub fn take_settled(self: *WorkerDispatch) ?*Entry {
            for (&self.entries) |*entry| {
                if (entry.state != .stopping) continue;
                if (!entry.settled) continue;
                assert(!entry.kill_asked);
                return entry;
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
                // A run cut short is ended in the poll that cut it.
                assert(entry.run_failure == .none);
                // Pair: `dispatch` set it, in range.
                assert(entry.timeout_ticks > 0);
                if (current_tick -% entry.dispatched_tick < entry.timeout_ticks) continue;
                return entry;
            }
            return null;
        }

        /// Release an entry whose process has finished with its slot
        /// (`done = g`): its run's answer was taken (`completed`), or the
        /// stopped run's process finished (`settled`). Either way the
        /// slot was reclaimed in the poll that saw it, and can be given
        /// to another run (I7, I8). An entry whose process is gone is
        /// given back by `end_lost` or `process_reaped`; no other is
        /// freed.
        pub fn release(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state == .completed or (entry.state == .stopping and entry.settled));
            self.free(entry);
        }

        /// The entry is free, and its slot the server's: reclaimed now if
        /// it was not (a process gone, then reaped, or one that finished
        /// before its close was read).
        fn free(self: *WorkerDispatch, entry: *Entry) void {
            assert(entry.state != .free); // Negative space: releasing a free entry is a bug.
            assert(entry.dispatch_op > 0); // Pair: active entries always have a dispatch op.
            const idx = self.entry_index(entry);
            assert(idx < max_entries);
            if (self.assignments[idx] != 0) {
                assert(self.assignments[idx] == entry.assignment);
                self.reclaim(idx);
            }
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
                    assert(self.assignments[i] == 0);
                    assert(entry.assignment == 0);
                    assert(entry.request_id == 0);
                    assert(entry.dispatch_op == 0);
                    assert(entry.owner == 0);
                    assert(entry.queries == 0);
                    assert(entry.result_len == 0);
                    assert(entry.stop_grace_ticks == 0);
                    assert(!entry.kill_asked);
                    assert(!entry.settled);
                    assert(!entry.owner_reaped);
                    continue;
                }
                assert(entry.request_id > 0);
                assert(entry.assignment >= shm_layout.assignment_first);
                assert(entry.assignment % shm_layout.assignment_step == 0);
                // The slot stands assigned under the run's number until
                // its process finished (`completed`, `settled`: reclaimed
                // in that poll) or is reaped.
                const reclaimed = entry.state == .completed or entry.settled;
                assert(self.assignments[i] == if (reclaimed) 0 else entry.assignment);
                assert(entry.dispatch_op > 0);
                assert(entry.owner != 0);
                assert(entry.timeout_ticks > 0);
                assert(entry.timeout_ticks <= constants.worker_timeout_max_ticks);
                assert(entry.queries <= constants.worker_queries_max);
                // `stop_grace_ticks` is set exactly when stopping.
                assert((entry.state == .stopping) == (entry.stop_grace_ticks > 0));
                if (entry.kill_asked) assert(entry.state == .stopping);
                if (entry.settled) {
                    assert(entry.state == .stopping);
                    assert(!entry.kill_asked);
                }
                switch (entry.state) {
                    .free => unreachable,
                    // Nothing of an answer is read into a run the server
                    // ends on its own word (I8); its one reason to keep
                    // is a query past the most.
                    .in_flight, .stopping => {
                        assert(entry.result_len == 0);
                        assert(entry.result_kind == .none);
                        assert(entry.run_failure == .none or entry.cut_short());
                    },
                    // Held for a process that is gone: freed at its reap.
                    .gone => {
                        assert(entry.result_len == 0);
                        assert(entry.result_kind == .none);
                        assert(entry.run_failure == .none);
                        assert(!entry.owner_reaped);
                    },
                    .completed => {
                        assert(!entry.cut_short());
                        if (entry.result_kind == .named) {
                            assert(entry.result_operation != 0);
                            assert(entry.result_len > 0);
                        }
                        if (entry.result_kind == .none) assert(entry.result_len == 0);
                        if (entry.result_kind == .failed) assert(entry.run_failure == .failed);
                        assert((entry.result_kind == .failed) == (entry.result_class != null));
                    },
                }
                for (self.entries[i + 1 ..]) |*other| {
                    if (other.state == .free) continue;
                    // No assignment twice.
                    assert(other.assignment != entry.assignment);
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
//
// The process's side is played here by stores of its words
// (`simulate_*`), as `shm_process.zig` makes them; the two sides
// together, and 2.2's stop table row by row, are tested there.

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
    pub fn query_raw_worker(
        _: *const DummyStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        _: []u8,
    ) ?[]const u8 {
        @panic("DummyStorage.query_raw_worker called — test should not generate QUERY frames");
    }
};

fn test_word(wd: *const TestDispatch, slot_index: u8, comptime name: []const u8) u64 {
    return @atomicLoad(u64, &@field(wd.region.?.slots[slot_index].header, name), .seq_cst);
}

test "WorkerDispatch: create and deinit" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    try testing.expect(wd.region != null);
    try testing.expectEqual(@as(?u8, 0), wd.acquire_slot());
}

test "WorkerDispatch: header init — slot_count and frame_max written after memset" {
    // Regression: mmap'd memory doesn't get struct defaults. If create/init_test
    // zeroes the region but forgets to write header fields, the sidecar reads
    // slot_count=0 and maps a region with no slots.
    var wd = WorkerDispatchType(8).init_test();
    defer wd.deinit_test();

    const region = wd.region.?;
    try testing.expectEqual(@as(u16, 8), region.header.header.slot_count);
    try testing.expectEqual(@as(u32, constants.frame_max), region.header.header.frame_max);
    // Both areas of every slot on a block boundary.
    const base = @intFromPtr(region);
    for (&region.slots) |*slot| {
        try testing.expectEqual(@as(usize, 0), (@intFromPtr(&slot.request) - base) %
            shm_layout.handoff_block_size);
        try testing.expectEqual(@as(usize, 0), (@intFromPtr(&slot.response) - base) %
            shm_layout.handoff_block_size);
    }
}

test "WorkerDispatch: dispatch publishes the CALL: frame, owner, then a new assignment" {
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

    const entry = &wd.entries[slot];
    try testing.expectEqual(EntryState.in_flight, entry.state);
    try testing.expectEqual(@as(u64, 1), entry.request_id);
    try testing.expectEqual(@as(u64, 1), entry.dispatch_op);
    try testing.expectEqual(@as(u32, 100), entry.dispatched_tick);
    try testing.expectEqual(shm_layout.assignment_first, entry.assignment);
    try testing.expectEqual(shm_layout.assignment_first, test_word(&wd, slot, "assignment"));
    try testing.expectEqual(test_owner, test_word(&wd, slot, "owner"));
    // Nothing else is stored: the process's words and the stop are 0.
    inline for (.{ "cancel", "reply", "done", "turn" }) |name| {
        try testing.expectEqual(@as(u64, 0), test_word(&wd, slot, name));
    }
    try testing.expect(!wd.idle(test_owner));
    try testing.expect(wd.idle(test_owner_other));

    // Verify CALL frame in SHM.
    const header = &wd.region.?.slots[slot].header;
    const request = &wd.region.?.slots[slot].request;
    try testing.expectEqual(@as(u8, 0x10), request[0]); // call tag
    try testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, request[1..9], .big));
    try testing.expectEqual(shm_layout.crc_frame(header.request_len, request), header.request_crc);

    // Next slot should be 1 (slot 0 is in_flight); its number the next.
    try testing.expectEqual(@as(?u8, 1), wd.acquire_slot());
    wd.dispatch(1, "b", "", .{ .op = 2, .index = 0 }, test_owner_other, 100, test_timeout_ticks);
    try testing.expectEqual(
        shm_layout.assignment_first + shm_layout.assignment_step,
        test_word(&wd, 1, "assignment"),
    );
    wd.invariants();
}

test "WorkerDispatch: a RESULT naming an operation completes the run, and the slot is reclaimed" {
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
    // Its RESULT stands, done not yet stored: not read.
    simulate_named_write(&wd, 0, 1, 7, 0xAB, "{\"ok\":true}");
    wd.poll_completions(&DummyStorage{}, 240);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
    simulate_done(&wd, 0);
    wd.poll_completions(&DummyStorage{}, 250);

    const entry = &wd.entries[0];
    try testing.expectEqual(EntryState.completed, entry.state);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.named, entry.result_kind);
    try testing.expectEqual(@as(protocol.OperationValue, 7), entry.result_operation);
    try testing.expectEqual(@as(u128, 0xAB), entry.result_id);
    try testing.expectEqualSlices(u8, "{\"ok\":true}", entry.result_data_slice());
    try testing.expectEqual(TestDispatch.Entry.RunFailure.none, entry.run_failure);
    try testing.expectEqual(@as(u32, 250), entry.answered_tick);
    // Reclaimed: one store, assignment 0; owner stays. The process is
    // not idle until the answer is taken.
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
    try testing.expectEqual(test_owner, test_word(&wd, 0, "owner"));
    try testing.expect(!wd.idle(test_owner));
    wd.invariants();

    // What the entry holds is the server's, whatever the slot holds now.
    const slot = &wd.region.?.slots[0];
    @memset(slot.response[0..slot.header.response_len], 0xAA);
    try testing.expectEqualSlices(u8, "{\"ok\":true}", entry.result_data_slice());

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
    simulate_result(&wd, 1, 2, .failure, "\x02error: card declined"); // class assertion.
    simulate_result(&wd, 2, 3, .success, &.{0}); // cut short.
    wd.poll_completions(&DummyStorage{}, 20);
    wd.invariants();

    try testing.expectEqual(EntryState.completed, wd.entries[0].state);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.none, wd.entries[0].result_kind);
    try testing.expectEqual(TestDispatch.Entry.RunFailure.none, wd.entries[0].run_failure);
    try testing.expectEqual(@as(usize, 0), wd.entries[0].result_data_slice().len);

    try testing.expectEqual(TestDispatch.Entry.ResultKind.failed, wd.entries[1].result_kind);
    try testing.expectEqual(TestDispatch.Entry.RunFailure.failed, wd.entries[1].run_failure);
    try testing.expectEqual(protocol.FailureClass.assertion, wd.entries[1].result_class.?);
    try testing.expectEqualSlices(u8, "error: card declined", wd.entries[1].result_data_slice());

    try testing.expectEqual(EntryState.completed, wd.entries[2].state);
    try testing.expectEqual(
        TestDispatch.Entry.RunFailure.answer_malformed,
        wd.entries[2].run_failure,
    );
    try testing.expectEqual(@as(usize, 0), wd.entries[2].result_data_slice().len);
}

test "WorkerDispatch: a finished run with no whole RESULT fails at once" {
    // The process stored done = g: it has finished, so there is nothing
    // to wait for. What it left is not a RESULT of its run, and the run
    // fails in the poll that saw it, as a RESULT that is no worker's.
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    const Fault = enum { nothing, length, crc, request_id, tag, short };
    for (std.enums.values(Fault), 1..) |fault, op| {
        wd.dispatch(0, "a", "", .{ .op = op, .index = 0 }, test_owner, 10, test_timeout_ticks);
        const request_id = wd.entries[0].request_id;
        const slot = &wd.region.?.slots[0];
        switch (fault) {
            .nothing => simulate_finished_nothing(&wd, 0),
            .length => {
                simulate_named_write(&wd, 0, request_id, 7, 1, "{}");
                slot.header.response_len = constants.frame_max + 1;
                simulate_done(&wd, 0);
            },
            .crc => {
                simulate_named_write(&wd, 0, request_id, 7, 1, "{}");
                slot.header.response_crc +%= 1;
                simulate_done(&wd, 0);
            },
            .request_id => simulate_named(&wd, 0, request_id + 1, 7, 1, "{}"),
            .tag => {
                simulate_named_write(&wd, 0, request_id, 7, 1, "{}");
                slot.response[0] = @intFromEnum(protocol.CallTag.query);
                slot.header.response_crc =
                    shm_layout.crc_frame(slot.header.response_len, &slot.response);
                simulate_done(&wd, 0);
            },
            .short => {
                slot.response[0] = @intFromEnum(protocol.CallTag.result);
                slot.header.response_len = 5;
                slot.header.response_crc = shm_layout.crc_frame(5, &slot.response);
                simulate_done(&wd, 0);
            },
        }
        wd.poll_completions(&DummyStorage{}, 20);
        const entry = &wd.entries[0];
        try testing.expectEqual(EntryState.completed, entry.state);
        try testing.expectEqual(TestDispatch.Entry.RunFailure.answer_malformed, entry.run_failure);
        try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
        wd.invariants();
        wd.release(wd.take_completed().?);
    }
}

test "WorkerDispatch: a run past its deadline is stopped by cancel = g; it settles on done alone" {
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
    const assignment = wd.entries[0].assignment;

    // Not past its deadline yet.
    try testing.expect(wd.expire_past_deadline(100 + test_timeout_ticks - 1) == null);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);

    // Past it: returned, and still the caller's to stop.
    const expired = wd.expire_past_deadline(100 + test_timeout_ticks).?;
    try testing.expectEqual(@as(u64, 20), expired.dispatch_op);
    try testing.expectEqual(EntryState.in_flight, expired.state);
    wd.stop(expired, 100 + test_timeout_ticks, test_grace_ticks);
    try testing.expectEqual(EntryState.stopping, expired.state);
    // One store: cancel. The slot stays the process's: assignment and
    // owner as they were.
    try testing.expectEqual(assignment, test_word(&wd, 0, "cancel"));
    try testing.expectEqual(assignment, test_word(&wd, 0, "assignment"));
    try testing.expectEqual(test_owner, test_word(&wd, 0, "owner"));
    try testing.expect(wd.expire_past_deadline(9000) == null);
    try testing.expect(wd.take_completed() == null);
    // The slot is not given out, and the process is not idle.
    try testing.expect(!wd.idle(test_owner));
    try testing.expectEqual(@as(?u8, 1), wd.acquire_slot());
    wd.invariants();

    // A QUERY it wrote before it saw the stop: not answered (the turn
    // is not looked at), and the entry waits.
    simulate_query(&wd, 0, 1, 0, .query);
    wd.poll_completions(&DummyStorage{}, 3200);
    try testing.expectEqual(EntryState.stopping, wd.entries[0].state);
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "reply"));
    try testing.expect(wd.take_settled() == null);
    // Its RESULT, written and not finished: the same.
    simulate_named_write(&wd, 0, 1, 7, 1, "{}");
    wd.poll_completions(&DummyStorage{}, 3200);
    try testing.expect(wd.take_settled() == null);

    // done = g: the process has finished with the slot. Reclaimed, and
    // not free until the server takes it; nothing of its RESULT read.
    simulate_done(&wd, 0);
    wd.poll_completions(&DummyStorage{}, 3201);
    try testing.expectEqual(EntryState.stopping, wd.entries[0].state);
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
    try testing.expect(!wd.idle(test_owner));
    wd.invariants();
    const settled = wd.take_settled().?;
    try testing.expect(settled == &wd.entries[0]);
    try testing.expectEqual(@as(u16, 0), settled.result_len);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.none, settled.result_kind);
    wd.release(settled);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expect(wd.idle(test_owner));
    try testing.expect(wd.stop_overdue(1_000_000) == null);
    wd.invariants();
}

test "WorkerDispatch: a stopped run does not settle before done, its last store" {
    // The interleaving the sequence numbers settled early on: a QUERY
    // stands, the stop lands, and the process begins its stopped answer.
    // There the server settled on the first of its three stores (a
    // length of 0, as the QUERY's number already matched) and gave the
    // slot away with two stores to come. Here only done = g, stored last,
    // settles it.
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(0, "racy", "", .{ .op = 25, .index = 0 }, test_owner, 0, test_timeout_ticks);
    const assignment = wd.entries[0].assignment;
    const slot = &wd.region.?.slots[0];

    // 1. A QUERY stands: its bytes, length, CRC, turn = g + 1.
    simulate_query(&wd, 0, 1, 0, .query);
    // 2. The stop lands before the server reads it.
    wd.stop(wd.expire_past_deadline(test_timeout_ticks).?, test_timeout_ticks, test_grace_ticks);
    // 3. The process's wait ends on cancel; it finishes with nothing, one
    // store at a time, the server polling between each.
    slot.header.response_len = 0;
    wd.poll_completions(&DummyStorage{}, test_timeout_ticks + 1);
    try testing.expect(wd.take_settled() == null);
    try testing.expectEqual(assignment, test_word(&wd, 0, "assignment"));
    slot.header.response_crc = shm_layout.crc_frame(0, &slot.response);
    wd.poll_completions(&DummyStorage{}, test_timeout_ticks + 2);
    try testing.expect(wd.take_settled() == null);
    try testing.expectEqual(@as(?u8, 1), wd.acquire_slot());
    @atomicStore(u64, &slot.header.done, assignment, .seq_cst);
    wd.poll_completions(&DummyStorage{}, test_timeout_ticks + 3);
    wd.release(wd.take_settled().?);
    try testing.expectEqual(@as(?u8, 0), wd.acquire_slot());
    wd.invariants();
}

test "WorkerDispatch: a stopped run's process that does not finish is killed once" {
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

    // Its connection closes: the run is over, and the entry is held,
    // its slot given to no run, until the process is reaped. A kill is
    // a signal sent, not a death.
    const lost = wd.entry_of(test_owner).?;
    try testing.expect(lost == overdue);
    wd.end_lost(lost);
    try testing.expect(wd.entry_of(test_owner) == null);
    try testing.expectEqual(EntryState.gone, lost.state);
    try testing.expect(!wd.idle(test_owner));
    try testing.expect(wd.acquire_slot().? != 0);
    try testing.expect(test_word(&wd, 0, "assignment") != 0);
    wd.poll_completions(&DummyStorage{}, stop_tick + 3 * test_grace_ticks);
    wd.invariants();
    wd.process_reaped(test_owner);
    try testing.expectEqual(EntryState.free, lost.state);
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
    try testing.expect(wd.idle(test_owner));
    try testing.expectEqual(@as(?u8, 0), wd.acquire_slot());
    wd.invariants();

    // Once its kill is asked the slot is not looked at: a done stored
    // then is not a settle. At its close the server finds the done, and
    // the slot is its own at once: the process stores nothing more.
    wd.dispatch(0, "late", "", .{ .op = 26, .index = 0 }, test_owner, 0, test_timeout_ticks);
    wd.stop(wd.expire_past_deadline(stop_tick).?, stop_tick, test_grace_ticks);
    try testing.expect(wd.stop_overdue(stop_tick + test_grace_ticks) != null);
    simulate_finished_nothing(&wd, 0);
    wd.poll_completions(&DummyStorage{}, stop_tick + test_grace_ticks + 1);
    try testing.expect(wd.take_settled() == null);
    wd.end_lost(wd.entry_of(test_owner).?);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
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

    pub fn query_raw_worker(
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

/// Play the worker asking the database something: its QUERY in the
/// answer area, its length and CRC, then `turn = g + k` for the run's
/// next exchange (the server's count of answered queries, plus one).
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
    simulate_turn(wd, slot_index);
}

/// The turn handed to the server for the run's next exchange.
fn simulate_turn(wd: anytype, slot_index: u8) void {
    const entry = &wd.entries[slot_index];
    const k: u64 = @as(u64, entry.queries) + 1;
    const turn = shm_layout.exchange(entry.assignment, k);
    @atomicStore(u64, &wd.region.?.slots[slot_index].header.turn, turn, .seq_cst);
}

test "WorkerDispatch: queries are answered on their turns up to the limit, one more ends it" {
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
    const assignment = wd.entries[0].assignment;

    for (0..constants.worker_queries_max) |query| {
        const query_id: u16 = @intCast(query);
        simulate_query(&wd, 0, request_id, query_id, .query);
        wd.poll_completions(&storage, 0);

        try testing.expectEqual(@as(u32, query_id) + 1, calls);
        try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
        // The answer: [tag][request_id][query_id][row set of 6 bytes],
        // under reply = g + k: the turn is the process's again.
        try testing.expectEqual(assignment + query + 1, test_word(&wd, 0, "reply"));
        try testing.expectEqual(@as(u32, 1 + 8 + 2 + 6), slot.header.request_len);
        try testing.expectEqual(@intFromEnum(protocol.CallTag.query_result), slot.request[0]);
        try testing.expectEqual(query_id, std.mem.readInt(u16, slot.request[9..11], .big));
        // The same turn polled again: answered once.
        wd.poll_completions(&storage, 0);
        try testing.expectEqual(@as(u32, query_id) + 1, calls);
        wd.invariants();
    }

    // One more. The database is not asked; the worker is told its
    // query failed (no row set), and the run is cut short: the server
    // ends it, and the process, still in its function, is not idle.
    simulate_query(&wd, 0, request_id, constants.worker_queries_max, .query);
    wd.poll_completions(&storage, 40);
    try testing.expectEqual(@as(u32, constants.worker_queries_max), calls);
    try testing.expectEqual(assignment + shm_layout.exchanges_max, test_word(&wd, 0, "reply"));
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
    try testing.expect(wd.take_completed() == null);
    try testing.expect(!wd.idle(test_owner));
    const cut = wd.take_cut_short().?;
    try testing.expect(cut == &wd.entries[0]);
    try testing.expectEqual(TestDispatch.Entry.RunFailure.queries_too_many, cut.run_failure);
    try testing.expectEqual(@as(u32, 40), cut.answered_tick);
    try testing.expectEqual(@as(u16, 0), cut.result_len);
    try testing.expectEqual(@as(u32, 1 + 8 + 2), slot.header.request_len);
    try testing.expectEqual(
        @as(u16, constants.worker_queries_max),
        std.mem.readInt(u16, slot.request[9..11], .big),
    );
    wd.invariants();

    // Whatever it writes before the stop is not read.
    simulate_named(&wd, 0, request_id, 7, 1, "{}");
    wd.poll_completions(&storage, 41);
    try testing.expect(wd.take_completed() == null);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.none, cut.result_kind);

    // Stopped as at a deadline: cancel = g, and its done (stored when it
    // finished with its RESULT) says it has finished. Only then is the
    // entry released.
    wd.stop(cut, 42, test_grace_ticks);
    try testing.expectEqual(assignment, test_word(&wd, 0, "cancel"));
    try testing.expect(!wd.idle(test_owner));
    wd.invariants();
    wd.poll_completions(&storage, 43);
    const settled = wd.take_settled().?;
    try testing.expect(settled == cut);
    try testing.expectEqual(TestDispatch.Entry.ResultKind.none, settled.result_kind);
    wd.release(settled);
    try testing.expect(wd.idle(test_owner));
    try testing.expectEqual(@as(u32, constants.worker_queries_max), calls);
    wd.invariants();
}

test "WorkerDispatch: a turn with no QUERY of its run cuts the run short, unanswered" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    const Fault = enum { length, crc, request_id, tag, payload, mode };
    for (std.enums.values(Fault), 1..) |fault, op| {
        wd.dispatch(0, "a", "", .{ .op = op, .index = 0 }, test_owner, 10, test_timeout_ticks);
        const request_id = wd.entries[0].request_id;
        const slot = &wd.region.?.slots[0];
        switch (fault) {
            .request_id => simulate_query(&wd, 0, request_id + 1, 0, .query),
            else => {
                simulate_query(&wd, 0, request_id, 0, .query);
                switch (fault) {
                    .length => slot.header.response_len = constants.frame_max + 1,
                    .crc => slot.header.response_crc +%= 1,
                    .tag => slot.response[0] = @intFromEnum(protocol.CallTag.result),
                    // A QUERY of its tag and request id alone.
                    .payload => slot.header.response_len = 1 + 8,
                    .mode => slot.response[1 + 8 + 2 + 2 + "SELECT 1".len] = 0xFF,
                    .request_id => unreachable,
                }
                if (fault != .length and fault != .crc) {
                    slot.header.response_crc =
                        shm_layout.crc_frame(slot.header.response_len, &slot.response);
                }
            },
        }
        wd.poll_completions(&DummyStorage{}, 20);
        const entry = &wd.entries[0];
        try testing.expectEqual(EntryState.in_flight, entry.state);
        try testing.expectEqual(TestDispatch.Entry.RunFailure.query_malformed, entry.run_failure);
        try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "reply"));
        try testing.expectEqual(@as(u32, 20), entry.answered_tick);
        const cut = wd.take_cut_short().?;
        try testing.expect(cut == entry);
        wd.stop(cut, 20, test_grace_ticks);
        wd.invariants();
        simulate_finished_nothing(&wd, 0);
        wd.poll_completions(&DummyStorage{}, 21);
        wd.release(wd.take_settled().?);
        wd.region.?.slots[0].header.turn = 0;
        wd.invariants();
    }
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

/// Answers a query with rows of its own bytes, `rows` of them, or fails
/// it after writing them.
const PatternStorage = struct {
    pub const QueryMode = enum { query, query_all };
    rows: []const u8,
    fails: bool,

    pub fn query_raw_worker(
        storage: *const PatternStorage,
        _: []const u8,
        _: []const u8,
        _: u8,
        _: QueryMode,
        out: []u8,
    ) ?[]const u8 {
        // As much room as a QUERY_RESULT has for its rows.
        assert(out.len == protocol.frame_max - protocol.query_result_header_size);
        stdx.copy_disjoint(.exact, u8, out[0..storage.rows.len], storage.rows);
        return if (storage.fails) null else out[0..storage.rows.len];
    }
};

test "WorkerDispatch: a QUERY_RESULT in place is what protocol.build_query_result builds" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    const slot = &wd.region.?.slots[0];
    wd.dispatch(0, "reads", "", .{ .op = 32, .index = 0 }, test_owner, 100, test_timeout_ticks);
    const request_id = wd.entries[0].request_id;

    const expected = try testing.allocator.alloc(u8, protocol.frame_max);
    defer testing.allocator.free(expected);

    const rows = try testing.allocator.alloc(u8, protocol.frame_max - 11);
    defer testing.allocator.free(rows);

    for (rows, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    // No rows and no columns (`query_run` reads the count): zeros.
    @memset(rows[0..6], 0);
    for ([_]usize{ rows.len, 6, 40 }, 0..) |rows_len, query| {
        for ([_]bool{ false, true }) |fails| {
            const query_id: u16 = @intCast(0x0100 + 2 * query + @intFromBool(fails));
            const storage: PatternStorage = .{ .rows = rows[0..rows_len], .fails = fails };
            simulate_query(&wd, 0, request_id, query_id, .query_all);
            wd.poll_completions(&storage, 0);

            // A failed query: the header alone, whatever it wrote.
            const answer = if (fails) "" else storage.rows;
            const len =
                protocol.build_query_result(expected, request_id, query_id, answer).?;
            const frame = slot.request[0..slot.header.request_len];
            try testing.expectEqualSlices(u8, expected[0..len], frame);
            try testing.expectEqual(
                shm_layout.crc_frame(slot.header.request_len, &slot.request),
                slot.header.request_crc,
            );
        }
    }
    wd.invariants();
}

test "WorkerDispatch: a process that ended loses its run; one that finished first frees it" {
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(0, "a", "", .{ .op = 1, .index = 0 }, test_owner, 10, test_timeout_ticks);
    wd.dispatch(1, "b", "", .{ .op = 2, .index = 0 }, test_owner_other, 20, test_timeout_ticks);
    wd.invariants();

    // Closed, then reaped: held between the two.
    const lost = wd.entry_of(test_owner).?;
    try testing.expectEqual(@as(u64, 1), lost.dispatch_op);
    wd.end_lost(lost);
    try testing.expect(wd.entry_of(test_owner) == null);
    try testing.expectEqual(EntryState.gone, wd.entries[0].state);
    try testing.expect(test_word(&wd, 0, "assignment") != 0);
    wd.process_reaped(test_owner);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
    try testing.expectEqual(EntryState.in_flight, wd.entries[1].state);

    // Reaped, then closed: free at the close.
    wd.dispatch(0, "c", "", .{ .op = 3, .index = 0 }, test_owner, 25, test_timeout_ticks);
    wd.process_reaped(test_owner);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
    try testing.expect(wd.entries[0].owner_reaped);
    wd.end_lost(wd.entry_of(test_owner).?);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    wd.invariants();

    // Finished (done = g), then closed before the server polled: it
    // stores nothing more, so the slot is the server's at once; what it
    // wrote is not read.
    wd.dispatch(0, "d", "", .{ .op = 4, .index = 0 }, test_owner, 25, test_timeout_ticks);
    simulate_named(&wd, 0, wd.entries[0].request_id, 7, 1, "{}");
    wd.end_lost(wd.entry_of(test_owner).?);
    try testing.expectEqual(EntryState.free, wd.entries[0].state);
    try testing.expectEqual(@as(u64, 0), test_word(&wd, 0, "assignment"));
    wd.invariants();

    // An answered run is not lost with its process: its answer is
    // taken as any other.
    simulate_result(&wd, 1, 2, .failure, "\x01boom");
    wd.poll_completions(&DummyStorage{}, 30);
    try testing.expect(wd.entry_of(test_owner_other) == null);
    try testing.expect(!wd.idle(test_owner_other));
    wd.release(wd.take_completed().?);
    wd.invariants();
}

test "WorkerDispatch: a stale word of an earlier run matches nothing" {
    // Every value a word takes names one thing in the region: a done or
    // a turn left by the run before on this slot is not this run's.
    var wd = TestDispatch.init_test();
    defer wd.deinit_test();

    wd.dispatch(0, "a", "", .{ .op = 1, .index = 0 }, test_owner, 10, test_timeout_ticks);
    simulate_query(&wd, 0, 1, 0, .query);
    simulate_named(&wd, 0, 1, 7, 1, "{}");
    wd.poll_completions(&DummyStorage{}, 20);
    wd.release(wd.take_completed().?);

    // The next run on the slot: done and turn still hold the last run's.
    wd.dispatch(0, "b", "", .{ .op = 2, .index = 0 }, test_owner, 30, test_timeout_ticks);
    try testing.expect(test_word(&wd, 0, "done") != 0);
    try testing.expect(test_word(&wd, 0, "turn") != 0);
    wd.poll_completions(&DummyStorage{}, 40);
    try testing.expectEqual(EntryState.in_flight, wd.entries[0].state);
    try testing.expectEqual(TestDispatch.Entry.RunFailure.none, wd.entries[0].run_failure);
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

/// The run in `slot_index` has finished: `done = g`, the process's last
/// store.
fn simulate_done(wd: anytype, slot_index: u8) void {
    const assignment = wd.entries[slot_index].assignment;
    @atomicStore(u64, &wd.region.?.slots[slot_index].header.done, assignment, .seq_cst);
}

/// A RESULT for `request_id`, written: its bytes, length and CRC, and
/// no `done` yet.
fn simulate_result_write(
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

    const response_len: u32 = @intCast(pos);
    slot.header.response_len = response_len;
    slot.header.response_crc = shm_layout.crc_frame(response_len, &slot.response);
}

/// A RESULT for `request_id`, and the run finished (`done = g`).
fn simulate_result(
    wd: anytype,
    slot_index: u8,
    request_id: u64,
    flag: ResultFlag,
    data: []const u8,
) void {
    simulate_result_write(wd, slot_index, request_id, flag, data);
    simulate_done(wd, slot_index);
}

/// A worker's RESULT that names `operation` with `id` and `data`,
/// written and not finished.
fn simulate_named_write(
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
    simulate_result_write(wd, slot_index, request_id, .success, bytes[0 .. 18 + data.len]);
}

/// A worker's RESULT that names `operation`, and the run finished.
fn simulate_named(
    wd: anytype,
    slot_index: u8,
    request_id: u64,
    operation: protocol.OperationValue,
    id: u128,
    data: []const u8,
) void {
    simulate_named_write(wd, slot_index, request_id, operation, id, data);
    simulate_done(wd, slot_index);
}

/// The process finishes with nothing: a length of 0, its CRC, then
/// `done = g`.
fn simulate_finished_nothing(wd: anytype, slot_index: u8) void {
    const slot = &wd.region.?.slots[slot_index];
    slot.header.response_len = 0;
    slot.header.response_crc = shm_layout.crc_frame(0, &slot.response);
    simulate_done(wd, slot_index);
}
