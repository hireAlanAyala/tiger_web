//! Shared memory bus — mmap + busy-poll transport.
//!
//! A CALL is written where it is sent: the caller builds the frame in
//! the slot's request area (get_slot_request_buf) and publishes it
//! (finalize_slot_send). There is no queue and no buffer between.
//!
//! Layout (rule H, `shm_layout.zig`):
//!   [Region header 64 KiB][per slot: Header 64 KiB][Request frame_max][Response frame_max]
//!
//! Signaling: rule H, the hand-off. The server publishes an assignment
//! (`assignment = g`, after the frame and `owner`); the process gives
//! the slot back with `done = g`; a CALL given up is `cancel = g`, and
//! the slot stays the process's until its `done` or its reap. Both sides
//! busy-poll those words. Server polls `done` in the tick loop
//! (run_for_ns(0) when pending). Sidecar polls `assignment` via C addon
//! (setImmediate when active, setTimeout(1ms) when idle). No futex, no
//! io_uring dependency.
//!
//! **Why busy-poll, not io_uring FUTEX_WAIT.** An event-driven wake via
//! io_uring_prep_futex_wait was attempted in commit 5ff1088 and reverted
//! in 687761f after it collapsed throughput from 57K req/s to 362 req/s.
//! The regression turned out to be elsewhere (commit 1215ba4 moved
//! poll_shm into the tick loop without preserving the run_for_ns(0)
//! drain); but the attempt proved that event-driven wake adds per-request
//! syscall cost that busy-poll avoids. **Do not re-attempt without a
//! benchmark that beats busy-poll + run_for_ns(0)-when-pending** — the
//! current default mix sustains ~64K req/s (2026-04-22).
//!
//! CRC covers len_bytes ++ payload_bytes (TB convention — corrupted
//! length produces CRC mismatch, not garbage read). See
//! framework/shm_layout.zig:crc_frame for the shared helper.

const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const posix = std.posix;
const protocol = @import("protocol.zig");
const shm_layout = @import("shm_layout.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.shm_bus));

pub fn SharedMemoryBusType(comptime options: Options) type {
    return struct {
        const SharedMemoryBus = @This();
        pub const slot_count = options.slot_count;

        // =============================================================
        // Shared memory layout — extern struct, comptime-verified
        // =============================================================

        /// Rule H's slot header (`shm_layout.HandoffSlotHeader`): six
        /// words, the lengths and CRCs, a 64 KiB block. Read by no one
        /// in the server as an invariant: a process can write it.
        pub const SlotHeader = shm_layout.HandoffSlotHeader;

        const slot_data_size = protocol.frame_max;

        pub const SlotPair = shm_layout.HandoffSlotType(slot_data_size);

        pub const RegionHeader = shm_layout.RegionHeader;

        pub const Region = extern struct {
            header: shm_layout.HandoffRegionHeader,
            slots: [slot_count]SlotPair,

            comptime {
                assert(@offsetOf(Region, "slots") == shm_layout.handoff_block_size);
                assert(@sizeOf(Region) == shm_layout.handoff_block_size +
                    @as(usize, slot_count) * @sizeOf(SlotPair));
                // 32 slots: 18.06 MiB, of which 2.06 MiB is the blocks.
                assert(@sizeOf(Region) <= 32 * 1024 * 1024);
            }
        };

        pub const Connection = struct {
            pub const CloseReason = enum { eof, recv_error, shutdown };
        };

        /// What the server knows of the process a slot's assignment
        /// is for. Together with `assignments` and `call_outstanding`
        /// this is the slot's rule H state. It lives in the server's
        /// private memory; no decision reads a state from the region:
        ///
        ///   free       `assignments` 0.
        ///   assigned   published, the server waits for the answer
        ///              (`call_outstanding`); `live`.
        ///   abandoned  `cancel = g` stored (the CALL was given up); the server
        ///              now only waits for `done == g`; `live`, not
        ///              outstanding.
        ///   gone       the process's connection ended, or its kill was
        ///              asked, before it stored `done`: held until its
        ///              reap (P9 makes the reaped process the one that
        ///              maps the region). For a server that supervises
        ///              nothing, for good (quarantined).
        ///   ended      the process stores nothing more into the slot
        ///              (reaped, or it stored `done` as it went), and the
        ///              server still waits on the CALL: free at `release`.
        ///
        /// Closed and reaped come in either order: a process that exits
        /// is reaped by its supervisor's tick, which may come before the
        /// server reads its socket's close.
        pub const OwnerState = enum(u8) {
            live,
            gone,
            ended,
        };

        // =============================================================
        // Bus state
        // =============================================================

        region: ?*Region = null,
        shm_fd: posix.fd_t = -1,

        /// The number the next publish takes (`shm_layout.assignment_next`),
        /// or null once the last number below the limit has been taken:
        /// the region's numbers are exhausted, and a publish stops the
        /// server.
        assignment_next: ?u64 = shm_layout.assignment_first,
        /// Each slot's standing assignment, as published: 0 when free.
        assignments: [slot_count]u64 = [_]u64{0} ** slot_count,
        /// The server waits for the answer of the slot's assignment: it
        /// has not been read, nor the CALL given up (`release`).
        call_outstanding: [slot_count]bool = [_]bool{false} ** slot_count,
        /// The process each slot's assignment is for (`owner`), in the
        /// server's memory: set at the publish, 0 once the slot is free.
        owners: [slot_count]u64 = [_]u64{0} ** slot_count,
        /// What the server knows of the process in `owners`.
        owner_states: [slot_count]OwnerState = [_]OwnerState{.live} ** slot_count,
        /// The tick of each slot's publish: its CALL's limit runs from
        /// it, per bus slot, and keeps running after the CALL is given
        /// up (`overdue`).
        published_ticks: [slot_count]u32 = [_]u32{0} ** slot_count,
        /// The server's tick, as last told (`ticks_set`).
        ticks: u32 = 0,
        /// Tracks the request_id sent in each slot's CALL. Verified against
        /// the RESULT's request_id on response — catches sidecar bugs that
        /// respond to the wrong request (silent data corruption).
        sent_request_ids: [slot_count]u64 = [_]u64{0} ** slot_count,
        /// The length of the CALL last written in each slot, as the
        /// server wrote it, and of the RESULT delivered for that CALL (0
        /// until one is): kept out of shared memory, where a sidecar can
        /// write the header's lengths, for the failure record (`frames`).
        sent_request_lens: [slot_count]u32 = [_]u32{0} ** slot_count,
        delivered_response_lens: [slot_count]u32 = [_]u32{0} ** slot_count,

        /// Each slot's answer, copied out of shared memory before
        /// anything in it is checked: the CRC, the request id and every
        /// parse after them read these bytes, which no other process can
        /// write. Heap-allocated at create, `slot_count * frame_max` bytes.
        answers: ?*[slot_count][slot_data_size]u8 = null,

        ready: bool = false,

        /// A whole answer to the slot's CALL, the server's copy.
        on_frame_fn: ?*const fn (*anyopaque, u8, []const u8) void = null,
        /// The slot's process finished (`done == g`) with no whole
        /// answer to its CALL: none, a length past the area, a CRC that
        /// does not match, another request's id. The CALL failed, now:
        /// there is nothing to wait for.
        on_broken_fn: ?*const fn (*anyopaque, u8) void = null,
        context: ?*anyopaque = null,

        shm_name: [64]u8 = undefined,
        shm_name_len: u8 = 0,

        // =============================================================
        // Init / deinit
        // =============================================================

        pub fn create(
            self: *SharedMemoryBus,
            name: []const u8,
            on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
            on_broken_fn: *const fn (*anyopaque, u8) void,
            context: *anyopaque,
        ) !void {
            // Double-init catches the "create on a live bus" bug — would
            // leak the previous region and confuse the sidecar.
            assert(self.region == null);
            assert(name.len > 0);
            assert(name.len < self.shm_name.len);

            self.on_frame_fn = on_frame_fn;
            self.on_broken_fn = on_broken_fn;
            self.context = context;

            self.answers = std.heap.page_allocator.create([slot_count][slot_data_size]u8) catch
                return error.PoolAllocFailed;

            stdx.copy_disjoint(.exact, u8, self.shm_name[0..name.len], name);
            self.shm_name_len = @intCast(name.len);

            // Build null-terminated path: "/name"
            var path_buf: [128]u8 = undefined;
            const path = std.fmt.bufPrintZ(
                &path_buf,
                "/{s}",
                .{name},
            ) catch return error.NameTooLong;

            // Clean stale region. Rule H rests on the region being
            // fresh (its assignment numbers start again at every start):
            // the name is unlinked, opened exclusively and zeroed, so a
            // process of an earlier server keeps the old, unlinked object
            // and never sees this one (`fresh_assert`, after the memset).
            _ = std.c.shm_unlink(path.ptr);

            // Create shared memory — POSIX flags, cross-platform.
            const fd = std.c.shm_open(
                path.ptr,
                @bitCast(posix.O{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }),
                0o600,
            );
            if (fd < 0) return error.ShmOpenFailed;
            self.shm_fd = fd;

            // Size the region.
            posix.ftruncate(fd, @sizeOf(Region)) catch return error.FtruncateFailed;

            // Map it.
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
            // Struct defaults don't apply to mmap'd memory — must be explicit.
            const region = self.region.?;
            @memset(@as([*]u8, @ptrCast(region))[0..@sizeOf(Region)], 0);
            self.fresh_assert();
            region.header.header.slot_count = slot_count;
            region.header.header.frame_max = slot_data_size;

            log.info("shm bus: region={d}B, {d} slots, name={s}", .{
                @sizeOf(Region), slot_count, name,
            });
        }

        pub fn deinit(self: *SharedMemoryBus) void {
            if (self.answers) |answers| {
                std.heap.page_allocator.destroy(answers);
                self.answers = null;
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
            // Unlink named SHM (no-op for anonymous test regions).
            if (self.shm_name_len > 0) {
                var path_buf: [128]u8 = undefined;
                const name_slice = self.shm_name[0..self.shm_name_len];
                if (std.fmt.bufPrintZ(&path_buf, "/{s}", .{name_slice})) |path| {
                    _ = std.c.shm_unlink(path.ptr);
                } else |_| {}
            }
            // Post: the bus is fully torn down — any re-use requires create() again.
            assert(self.region == null);
            assert(self.answers == null);
            assert(self.shm_fd == -1);
        }

        /// Create a test-only instance backed by anonymous mmap (no /dev/shm).
        /// Same layout as create() but no filesystem involvement.
        pub fn create_test(
            self: *SharedMemoryBus,
            on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
            on_broken_fn: *const fn (*anyopaque, u8) void,
            context: *anyopaque,
        ) void {
            assert(self.region == null);
            self.on_frame_fn = on_frame_fn;
            self.on_broken_fn = on_broken_fn;
            self.context = context;

            self.answers = std.heap.page_allocator.create([slot_count][slot_data_size]u8) catch
                @panic("shm_bus: test answers alloc failed");

            // Anonymous mmap — no /dev/shm, no cleanup needed.
            const ptr = posix.mmap(
                null,
                @sizeOf(Region),
                posix.PROT.READ | posix.PROT.WRITE,
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            ) catch @panic("shm_bus: test mmap failed");
            self.region = @ptrCast(@alignCast(ptr));
            const region = self.region.?;
            @memset(@as([*]u8, @ptrCast(region))[0..@sizeOf(Region)], 0);
            self.fresh_assert();
            region.header.header.slot_count = slot_count;
            region.header.header.frame_max = slot_data_size;
        }

        pub fn set_ready(self: *SharedMemoryBus) void {
            // Only transition once per bus lifetime. A double-set would
            // indicate a reconnection path we have not yet designed for.
            assert(!self.ready);
            assert(self.region != null);
            self.ready = true;
        }

        // =============================================================
        // Bus interface
        // =============================================================

        pub fn is_connection_ready(self: *const SharedMemoryBus, _: u8) bool {
            return self.ready;
        }

        pub fn can_send_to(self: *const SharedMemoryBus, _: u8) bool {
            return self.region != null and self.ready;
        }

        /// The server's tick, for the CALLs' limits (`overdue`): told
        /// by the server at each tick, before anything is published in
        /// it.
        pub fn ticks_set(self: *SharedMemoryBus, ticks: u32) void {
            self.ticks = ticks;
        }

        /// Get direct write access to a slot's request buffer.
        /// Caller writes the CALL frame directly, then calls finalize_slot_send.
        /// Eliminates intermediate buffer copies. The slot is the
        /// server's: free, so no process reads it.
        pub fn get_slot_request_buf(self: *SharedMemoryBus, slot_index: u8) ?[]u8 {
            assert(slot_index < slot_count);
            const region = self.region orelse return null;
            // The slot must be free — dispatching a CALL to a slot that
            // already carries one would overwrite the pending request,
            // and one a process still holds may be read by it.
            assert(self.slot_available(slot_index));
            return &region.slots[slot_index].request;
        }

        /// Finalize a direct-write send: the CALL in the request area is
        /// published to `owner` (`publish`).
        /// Call after writing payload into the buffer returned by get_slot_request_buf.
        pub fn finalize_slot_send(
            self: *SharedMemoryBus,
            slot_index: u8,
            payload_len: u32,
            owner: u64,
        ) void {
            if (self.region == null) return;
            self.publish(slot_index, payload_len, owner);
        }

        /// Give the slot to `owner` (rule H): the frame's bytes are in
        /// the request area; its length and CRC, then `owner`, then
        /// `assignment = g`, a number never used before in this region.
        /// Storing `assignment` is what publishes. From then until
        /// `done = g` or the process's reap, `cancel` is the only word
        /// the server may store in the slot. Each store of a word is
        /// sequentially consistent, so a process that loads `g` sees
        /// every byte stored before it.
        fn publish(self: *SharedMemoryBus, slot_index: u8, payload_len: u32, owner: u64) void {
            const region = self.region.?;
            assert(slot_index < slot_count);
            assert(owner != 0);
            assert(payload_len >= 9); // tag + request_id minimum
            assert(payload_len <= slot_data_size);
            // Precondition: slot must be free. If this fires, the server
            // dispatched two CALLs to the same slot — a logic bug that would
            // overwrite a request a process may be reading.
            // The server's own record says free (`assignments`), and is
            // trusted: `assignment` in the region is a word a process can
            // write once it has mapped the region, so it is not asserted.
            assert(self.slot_available(slot_index));
            const slot = &region.slots[slot_index];

            const assignment = self.assignment_take();
            self.assignments[slot_index] = assignment;
            self.call_outstanding[slot_index] = true;
            self.owners[slot_index] = owner;
            self.owner_states[slot_index] = .live;
            self.published_ticks[slot_index] = self.ticks;
            // Extract request_id from CALL frame (offset 1, u64 BE) for
            // verification when the RESULT comes back.
            self.sent_request_ids[slot_index] = std.mem.readInt(u64, slot.request[1..9], .big);
            self.sent_request_lens[slot_index] = payload_len;
            self.delivered_response_lens[slot_index] = 0;

            // CRC convention (len ++ payload) is defined in shm_layout.
            slot.header.request_len = payload_len;
            slot.header.request_crc = shm_layout.crc_frame(payload_len, &slot.request);
            // `owner` only while `assignment` is 0: a process that loads
            // `assignment` twice around its load of `owner` and finds
            // the same number knows `owner` was not stored in between.
            @atomicStore(u64, &slot.header.owner, owner, .seq_cst);
            @atomicStore(u64, &slot.header.assignment, assignment, .seq_cst);
        }

        /// The next assignment number, and the counter moved past it.
        /// Every number below the limit is used, the last one too
        /// (`shm_layout.assignment_next` gives null after it); the
        /// publish after it stops the server rather than use a number
        /// twice.
        fn assignment_take(self: *SharedMemoryBus) u64 {
            const assignment = self.assignment_next orelse
                @panic("shm bus: the region's assignment numbers are exhausted (2^63): " ++
                    "the server stops rather than use one twice");
            assert(assignment >= shm_layout.assignment_first);
            assert(assignment % shm_layout.assignment_step == 0);
            assert(assignment < shm_layout.assignment_limit);
            self.assignment_next = shm_layout.assignment_next(assignment);
            return assignment;
        }

        /// Rule H's precondition: the region is fresh, every word of
        /// every slot 0, so that no `done` left by a process of an earlier
        /// server can match this server's first assignment. Checked in
        /// `create` right after the region is zeroed, before its name is
        /// given to any process: from then on the words are memory a
        /// process can write, and the server trusts only its own record
        /// (`assignments`). It holds because `create` unlinks the name,
        /// opens it exclusively and zeroes it.
        fn fresh_assert(self: *const SharedMemoryBus) void {
            const region = self.region.?;
            for (&region.slots, self.assignments) |*slot, assignment| {
                assert(assignment == 0);
                inline for (.{ "assignment", "owner", "cancel", "reply", "done", "turn" }) |word| {
                    assert(@atomicLoad(u64, &@field(slot.header, word), .seq_cst) == 0);
                }
            }
        }

        /// Look at the slot's assignment: when its process has stored
        /// `done = g`, the slot is the server's again. If the server
        /// still waits for the answer, it is copied into the server's
        /// own buffer and checked there, the slot reclaimed, and the
        /// copy given to the callback (`on_frame_fn`), or the CALL
        /// failed if it is not whole (`on_broken_fn`). If the CALL was
        /// given up, nothing is read. Called from poll_responses in the
        /// server tick loop.
        pub fn check_response(self: *SharedMemoryBus, slot_index: u8) void {
            assert(slot_index < slot_count);
            const region = self.region orelse return;
            const assignment = self.assignments[slot_index];
            if (assignment == 0) return;
            // Gone: given back at the reap, and nothing it wrote is read.
            // Ended: given back at the release.
            if (self.owner_states[slot_index] != .live) return;
            const slot = &region.slots[slot_index];
            const done = @atomicLoad(u64, &slot.header.done, .seq_cst);
            if (done != assignment) return;

            if (!self.call_outstanding[slot_index]) {
                // Abandoned: its answer, if any, is not read.
                self.reclaim(slot_index);
                return;
            }
            const answer = self.answer_copy(slot, slot_index);
            // Free the slot BEFORE the callback — the callback may send
            // a new CALL on this same slot.
            self.reclaim(slot_index);
            if (answer) |frame| {
                self.delivered_response_lens[slot_index] = @intCast(frame.len);
                // The callback reads the server's copy, never shared
                // memory: what it parses is what was checked.
                if (self.on_frame_fn) |callback| callback(self.context.?, slot_index, frame);
            } else {
                if (self.on_broken_fn) |callback| callback(self.context.?, slot_index);
            }
        }

        /// The answer of a slot whose process stored `done = g`, copied
        /// into the server's own buffer (`answers`) and checked there:
        /// its length within the area, its CRC, and its request id the
        /// CALL's. Null when it is not whole: a length of 0 (the process
        /// finished with nothing), or any check that fails. The process
        /// stores nothing more after `done`, so the length and CRC are
        /// loaded once and are what it stored.
        fn answer_copy(self: *SharedMemoryBus, slot: *const SlotPair, slot_index: u8) ?[]const u8 {
            assert(slot_index < slot_count);
            assert(self.call_outstanding[slot_index]);
            const answers = self.answers.?;
            const response_len = slot.header.response_len;
            const response_crc = slot.header.response_crc;
            if (response_len == 0) {
                log.mark.warn("shm: slot {d}: its process finished with no answer", .{slot_index});
                return null;
            }
            if (response_len > slot_data_size) {
                log.mark.warn("shm: slot {d}: an answer of {d} bytes, past the area", .{
                    slot_index, response_len,
                });
                return null;
            }
            const answer = answers[slot_index][0..response_len];
            stdx.copy_disjoint(.exact, u8, answer, slot.response[0..response_len]);
            if (shm_layout.crc_frame(response_len, answer) != response_crc) {
                log.mark.warn("shm: slot {d}: CRC mismatch", .{slot_index});
                return null;
            }
            // RESULT frame layout: [tag:1][request_id:8 BE][flag:1][payload].
            if (answer.len < 9) {
                log.mark.warn(
                    "shm: slot {d}: an answer of {d} bytes, too short for a request id",
                    .{ slot_index, answer.len },
                );
                return null;
            }
            const request_id = std.mem.readInt(u64, answer[1..9], .big);
            if (request_id != self.sent_request_ids[slot_index]) {
                log.mark.warn("shm: slot {d}: request_id mismatch: sent {d}, got {d}", .{
                    slot_index, self.sent_request_ids[slot_index], request_id,
                });
                return null;
            }
            return answer;
        }

        /// The slot is the server's again: `assignment = 0`, one store.
        /// Only from abandoned or assigned after `done == g`, from gone
        /// after the reap, or from ended. That one word is all: `owner`,
        /// the lengths and both areas keep their old bytes until a later
        /// publish replaces them, and a process that reads 0 skips the
        /// slot.
        fn reclaim(self: *SharedMemoryBus, slot_index: u8) void {
            assert(slot_index < slot_count);
            assert(self.assignments[slot_index] != 0);
            assert(self.owners[slot_index] != 0);
            const slot = &self.region.?.slots[slot_index];
            self.assignments[slot_index] = 0;
            self.call_outstanding[slot_index] = false;
            self.owners[slot_index] = 0;
            self.owner_states[slot_index] = .live;
            @atomicStore(u64, &slot.header.assignment, 0, .seq_cst);
            assert(self.slot_available(slot_index));
        }

        /// The server gives the slot's CALL up, if one is outstanding:
        /// the request has ended (its client closed, a deadline, a
        /// failure). `cancel = g`: it asks the process to stop, and
        /// takes nothing away. The slot is abandoned: the process still
        /// holds it until it stores `done = g` (`check_response`
        /// reclaims it then, and reads nothing), or until it is killed
        /// at the CALL's limit, which keeps running (`overdue`), and
        /// reaped. A slot with nothing outstanding is left alone, so
        /// this can be called for every request that ends. A slot whose
        /// process is gone is held until the reap; one whose process
        /// ended is free now.
        pub fn release(self: *SharedMemoryBus, slot_index: u8) void {
            assert(slot_index < slot_count);
            const region = self.region orelse return;
            if (!self.call_outstanding[slot_index]) return;
            const assignment = self.assignments[slot_index];
            assert(assignment != 0);
            switch (self.owner_states[slot_index]) {
                .gone => {
                    self.call_outstanding[slot_index] = false;
                    assert(self.slot_held(slot_index));
                },
                .ended => self.reclaim(slot_index),
                .live => {
                    self.call_outstanding[slot_index] = false;
                    const slot = &region.slots[slot_index];
                    @atomicStore(u64, &slot.header.cancel, assignment, .seq_cst);
                    assert(self.slot_abandoned(slot_index));
                },
            }
        }

        /// A set of slots.
        pub const Slots = std.bit_set.IntegerBitSet(slot_count);

        /// The process `owner` is gone: its connection ended, or the
        /// server asked its kill. Each slot assigned to it is held from
        /// now on, until its reap, unless it has stored `done` already:
        /// then it stores nothing more, and the slot is the server's
        /// (free now, or at its release). Which were held, of those not
        /// held already.
        pub fn process_gone(self: *SharedMemoryBus, owner: u64) Slots {
            assert(owner != 0);
            const region = self.region orelse return Slots.initEmpty();
            var gone = Slots.initEmpty();
            for (self.owners, 0..) |o, index| {
                if (o != owner or self.owner_states[index] != .live) continue;
                const slot_index: u8 = @intCast(index);
                // Pair: a slot names a process from its publish to its
                // reclaim.
                assert(self.assignments[index] != 0);
                const done = @atomicLoad(u64, &region.slots[index].header.done, .seq_cst);
                if (done == self.assignments[index]) {
                    if (self.call_outstanding[index]) {
                        self.owner_states[index] = .ended;
                    } else {
                        self.reclaim(slot_index);
                    }
                    continue;
                }
                self.owner_states[index] = .gone;
                gone.set(index);
            }
            return gone;
        }

        /// The answer just taken from `slot_index` (`check_response`,
        /// which reclaimed the slot) broke the protocol, and the server
        /// gives up on `owner`, which wrote it: the slot is held for it
        /// again, as one whose CALL was out to it when it went
        /// (`process_gone`), until its reap. Nothing is written to
        /// shared memory: the slot is free there (`assignment` 0, which
        /// a process takes nothing from), and it is given no CALL while
        /// held (`slot_available`).
        pub fn answer_hold(self: *SharedMemoryBus, slot_index: u8, owner: u64) void {
            assert(slot_index < slot_count);
            assert(owner != 0);
            assert(self.slot_available(slot_index));
            self.owners[slot_index] = owner;
            self.owner_states[slot_index] = .gone;
            assert(self.slot_held(slot_index));
        }

        /// The process `owner` was reaped by its supervisor: it reads
        /// and writes nothing any more. Each slot held for it is free
        /// now, and one whose answer the server still waits for is free
        /// as soon as it stops waiting (`release`).
        pub fn process_reaped(self: *SharedMemoryBus, owner: u64) void {
            assert(owner != 0);
            for (self.owners, 0..) |o, index| {
                if (o != owner) continue;
                const slot_index: u8 = @intCast(index);
                if (self.call_outstanding[slot_index]) {
                    self.owner_states[slot_index] = .ended;
                } else if (self.assignments[slot_index] == 0) {
                    // Held after a broken answer (`answer_hold`): free in
                    // shared memory already.
                    assert(self.slot_held(slot_index));
                    self.owners[slot_index] = 0;
                    self.owner_states[slot_index] = .live;
                } else {
                    self.reclaim(slot_index);
                }
            }
            // What still names it is waited for, and free at its release.
            for (self.owners, self.owner_states, self.call_outstanding) |o, state, out| {
                if (o == owner) assert(out and state == .ended);
            }
        }

        /// For a server that supervises nothing, which sees no reap: a
        /// slot held for a gone process (`process_gone`) whose process
        /// has since stored `done = g` is the server's again, since by
        /// rule H that is the process's last store for `g`. Reclaimed
        /// now (nothing of it is read), or, if the server still waits on
        /// the CALL, ended (free at its `release`). Which came back.
        /// Without it a process that finishes a CALL after its connection
        /// ended (a slow handler past its limit, which such a server
        /// cannot kill) would quarantine its slot for good. A slot held
        /// after a broken answer (`answer_hold`) is not looked at: it is
        /// free in shared memory already, and its process is not trusted.
        /// A server that supervises waits for the reap instead
        /// (`process_reaped`), which comes for every process it gives up.
        pub fn gone_finished(self: *SharedMemoryBus) Slots {
            const region = self.region orelse return Slots.initEmpty();
            var back = Slots.initEmpty();
            for (self.owner_states, 0..) |state, index| {
                if (state != .gone) continue;
                const assignment = self.assignments[index];
                if (assignment == 0) continue;
                const done = @atomicLoad(u64, &region.slots[index].header.done, .seq_cst);
                if (done != assignment) continue;
                back.set(index);
                if (self.call_outstanding[index]) {
                    self.owner_states[index] = .ended;
                } else {
                    self.reclaim(@intCast(index));
                }
            }
            return back;
        }

        /// Whether the slot may be given a new CALL: free, and held for
        /// no process.
        pub fn slot_available(self: *const SharedMemoryBus, slot_index: u8) bool {
            assert(slot_index < slot_count);
            if (self.owners[slot_index] == 0) {
                assert(self.assignments[slot_index] == 0);
                assert(!self.call_outstanding[slot_index]);
                assert(self.owner_states[slot_index] == .live);
                return true;
            }
            return false;
        }

        /// Whether the slot is held for a process that is gone and not
        /// reaped, with the server no longer waiting for its answer.
        pub fn slot_held(self: *const SharedMemoryBus, slot_index: u8) bool {
            assert(slot_index < slot_count);
            const held = !self.call_outstanding[slot_index] and
                self.owners[slot_index] != 0 and
                self.owner_states[slot_index] == .gone;
            return held;
        }

        /// Whether the slot's CALL was given up and its process, live as
        /// far as the server knows, still holds it (`cancel = g`).
        pub fn slot_abandoned(self: *const SharedMemoryBus, slot_index: u8) bool {
            assert(slot_index < slot_count);
            return self.assignments[slot_index] != 0 and
                !self.call_outstanding[slot_index] and
                self.owner_states[slot_index] == .live;
        }

        /// How many slots name a process that is gone and not reaped:
        /// held, or about to be once the server stops waiting.
        pub fn slots_gone_count(self: *const SharedMemoryBus) u8 {
            var count: u8 = 0;
            for (self.owner_states) |state| {
                if (state == .gone) count += 1;
            }
            return count;
        }

        /// How many slots `process` holds: published to it and not
        /// free, whether the server still waits on them or gave them
        /// up. `ready_channel` sends new CALLs by this count, so slots a
        /// process has been given up on still make it busy.
        pub fn slots_held_by(self: *const SharedMemoryBus, process: u64) u8 {
            assert(process != 0);
            var count: u8 = 0;
            for (self.owners) |owner| {
                if (owner == process) count += 1;
            }
            return count;
        }

        /// Whether the slot's CALL has passed its limit: `limit_ticks`
        /// from its publish, whether the server still waits on it or
        /// gave it up, while its process is live as far as the server
        /// knows (a gone one's kill was asked already).
        pub fn overdue(self: *const SharedMemoryBus, slot_index: u8, limit_ticks: u32) bool {
            assert(slot_index < slot_count);
            assert(limit_ticks > 0);
            if (self.assignments[slot_index] == 0) return false;
            if (self.owner_states[slot_index] != .live) return false;
            return self.ticks -% self.published_ticks[slot_index] >= limit_ticks;
        }

        /// A request's CALL and the RESULT delivered for it, where they
        /// are: for the failure record (`server_failures.zig`), when the
        /// request fails. Both are empty unless the slot's last CALL is
        /// `request_id`'s, and the answer is empty until one was
        /// delivered. The CALL is the request area as the server wrote
        /// it (no process can write it: it maps request areas
        /// read-only); the answer is the server's copy.
        pub fn frames(self: *const SharedMemoryBus, slot_index: u8, request_id: u64) Frames {
            assert(slot_index < slot_count);
            const region = self.region orelse return .{};
            if (request_id == 0) return .{};
            if (self.sent_request_ids[slot_index] != request_id) return .{};
            const slot = &region.slots[slot_index];
            const call_len = self.sent_request_lens[slot_index];
            const answer_len = self.delivered_response_lens[slot_index];
            assert(call_len >= 9);
            assert(call_len <= slot_data_size);
            assert(answer_len <= slot_data_size);
            // Not this request's CALL any more.
            if (std.mem.readInt(u64, slot.request[1..9], .big) != request_id) return .{};
            return .{
                .call = slot.request[0..call_len],
                .answer = self.answers.?[slot_index][0..answer_len],
            };
        }

        pub const Frames = struct {
            call: []const u8 = "",
            answer: []const u8 = "",
        };

        /// Poll all slots for finished assignments. Called from the
        /// server tick loop. Cost: one atomic load per slot in use.
        pub fn poll_responses(self: *SharedMemoryBus) void {
            comptime assert(slot_count > 0);
            comptime assert(slot_count <= std.math.maxInt(u8));
            for (0..slot_count) |i| {
                self.check_response(@intCast(i));
            }
        }
    };
}

pub const Options = struct {
    slot_count: u8 = 8,
};

// =====================================================================
// Tests
// =====================================================================

const TestBus = SharedMemoryBusType(.{ .slot_count = 2 });

const TestSeen = struct {
    frames: u32 = 0,
    broken: u32 = 0,
    /// The frame the callback was given, as it read it then, and the
    /// slice itself, to look at again after the response area changed.
    first: [64]u8 = undefined,
    slice: []const u8 = "",
    /// Rewrite the slot's response area and length while the callback
    /// runs: a wrong process writing out of turn.
    bus: ?*TestBus = null,

    fn on_frame(context: *anyopaque, slot_index: u8, frame: []const u8) void {
        const seen: *TestSeen = @ptrCast(@alignCast(context));
        seen.frames += 1;
        assert(frame.len <= seen.first.len);
        stdx.copy_disjoint(.exact, u8, seen.first[0..frame.len], frame);
        seen.slice = frame;
        if (seen.bus) |bus| {
            const slot = &bus.region.?.slots[slot_index];
            @memset(slot.response[0..frame.len], 0xAA);
            slot.header.response_len = 3;
        }
    }

    fn on_broken(context: *anyopaque, _: u8) void {
        const seen: *TestSeen = @ptrCast(@alignCast(context));
        seen.broken += 1;
    }
};

fn test_call(bus: *TestBus, slot_index: u8, request_id: u64) void {
    const request = bus.get_slot_request_buf(slot_index).?;
    request[0] = @intFromEnum(protocol.CallTag.call);
    std.mem.writeInt(u64, request[1..9], request_id, .big);
    bus.finalize_slot_send(slot_index, 9, 0x77);
}

/// A RESULT for `request_id`, written into the slot as a process
/// finishes (`shm_process.call_answer`): bytes, length, CRC, then
/// `done`.
fn test_answer(bus: *TestBus, slot_index: u8, request_id: u64) void {
    const slot = &bus.region.?.slots[slot_index];
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], request_id, .big);
    slot.response[9] = 0;
    @memset(slot.response[10..20], 0x5C);
    slot.header.response_len = 20;
    slot.header.response_crc = shm_layout.crc_frame(20, &slot.response);
    const assignment = @atomicLoad(u64, &slot.header.assignment, .seq_cst);
    @atomicStore(u64, &slot.header.done, assignment, .seq_cst);
}

test "shm_bus: the server reads an answer from its own copy, not shared memory" {
    var seen: TestSeen = .{};
    var bus: TestBus = .{};
    bus.create_test(TestSeen.on_frame, TestSeen.on_broken, &seen);
    defer bus.deinit();

    seen.bus = &bus;

    test_call(&bus, 0, 41);
    test_answer(&bus, 0, 41);
    bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 1), seen.frames);

    // The answer area and its length were written over while the frame
    // was being read: the slice the server was given is its own, and
    // still the frame that was checked.
    try std.testing.expectEqual(@as(usize, 20), seen.slice.len);
    try std.testing.expectEqualSlices(u8, seen.first[0..20], seen.slice);
    const region_start = @intFromPtr(bus.region.?);
    const region_end = region_start + @sizeOf(TestBus.Region);
    try std.testing.expect(@intFromPtr(seen.slice.ptr) < region_start or
        @intFromPtr(seen.slice.ptr) >= region_end);

    // The failure record reads the same copy.
    const frames = bus.frames(0, 41);
    try std.testing.expectEqualSlices(u8, seen.first[0..20], frames.answer);
}

test "shm_bus: assignments are new multiples of 128; owner before assignment, in the slot" {
    var seen: TestSeen = .{};
    var bus: TestBus = .{};
    bus.create_test(TestSeen.on_frame, TestSeen.on_broken, &seen);
    defer bus.deinit();

    var expected: u64 = shm_layout.assignment_first;
    for (0..6) |round| {
        const slot_index: u8 = @intCast(round % 2);
        test_call(&bus, slot_index, 50 + round);
        const slot = &bus.region.?.slots[slot_index];
        try std.testing.expectEqual(expected, slot.header.assignment);
        try std.testing.expectEqual(@as(u64, 0x77), slot.header.owner);
        try std.testing.expectEqual(@as(u32, 9), slot.header.request_len);
        try std.testing.expectEqual(
            shm_layout.crc_frame(9, &slot.request),
            slot.header.request_crc,
        );
        test_answer(&bus, slot_index, 50 + round);
        bus.poll_responses();
        // Reclaimed: one store, assignment 0; owner and the rest stay.
        try std.testing.expectEqual(@as(u64, 0), slot.header.assignment);
        try std.testing.expectEqual(@as(u64, 0x77), slot.header.owner);
        expected += shm_layout.assignment_step;
    }
    try std.testing.expectEqual(@as(u32, 6), seen.frames);
    try std.testing.expectEqual(@as(u32, 0), seen.broken);
}
