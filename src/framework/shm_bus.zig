//! Shared memory bus — mmap + busy-poll transport.
//!
//! Drop-in replacement for MessageBusType when used with the v2 dispatch.
//! Same interface: send_message_to, is_connection_ready, can_send_to,
//! get_message, unref.
//!
//! Layout per slot pair:
//!   [Header 64B][Request frame_max][Response frame_max]
//!
//! Signaling: both sides busy-poll per-slot sequence numbers.
//! Server polls sidecar_seq in the tick loop (run_for_ns(0) when pending).
//! Sidecar polls server_seq via C addon (setImmediate when active,
//! setTimeout(1ms) when idle). No futex, no io_uring dependency.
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

        pub const frame_header_size: u32 = 0;

        // =============================================================
        // Shared memory layout — extern struct, comptime-verified
        // =============================================================

        /// Slot state — explicit lifecycle tracking for crash safety analysis.
        /// The state is the source of truth for where the slot is in the
        /// CALL/RESULT cycle. Sequence numbers are for ordering and wake
        /// detection; state is for safety invariants.
        pub const SlotState = enum(u8) {
            /// No active request. Safe to write a new CALL.
            free = 0,
            /// Server wrote CALL + CRC, bumped server_seq. Sidecar can read.
            call_written = 1,
            /// Sidecar wrote RESULT + CRC, bumped sidecar_seq. Server can read.
            result_written = 2,
        };

        pub const SlotHeader = extern struct {
            server_seq: u32 = 0,
            sidecar_seq: u32 = 0,
            request_len: u32 = 0,
            response_len: u32 = 0,
            request_crc: u32 = 0,
            response_crc: u32 = 0,
            /// Explicit slot lifecycle state. Written by both sides:
            ///   server: free → call_written (after CALL write)
            ///   sidecar: call_written → result_written (after RESULT write)
            ///   server: result_written → free (after RESULT read)
            ///   server: call_written → free (CALL withdrawn)
            /// Crash safety: if sidecar crashes in call_written, server
            /// times out and withdraws the CALL. If server crashes in
            /// result_written, sidecar's RESULT is lost (acceptable —
            /// client retries).
            ///
            /// The sidecar writes this byte too, and the sidecar is the
            /// user's code. The server reads it as input (is a RESULT
            /// there to look at?) and never as an invariant: whether a
            /// slot is the server's to use is `call_outstanding`, which
            /// only the server can write.
            slot_state: SlotState = .free,
            _reserved: [7]u8 = [_]u8{0} ** 7,
            /// The sidecar process the CALL in this slot is for: the id
            /// it gave in READY. 0: there is no CALL to run here.
            /// Written by the server only (`shm_layout.slot_owner_offset`).
            /// Read by no one in the server: the header is memory a
            /// sidecar can write.
            owner: u64 = 0,
            _pad: [24]u8 = [_]u8{0} ** 24,

            // Freeze the leading-field offsets against the cross-language
            // contract in packages/vectors/shm_layout.json. Drift here
            // silently breaks the TS sidecar reader.
            comptime {
                shm_layout.assert_slot_header_layout(SlotHeader);
            }
        };

        const slot_data_size = protocol.frame_max;

        pub const SlotPair = extern struct {
            header: SlotHeader,
            request: [slot_data_size]u8,
            response: [slot_data_size]u8,
        };

        pub const RegionHeader = shm_layout.RegionHeader;

        pub const Region = extern struct {
            header: RegionHeader,
            slots: [slot_count]SlotPair,

            comptime {
                assert(@sizeOf(Region) == 64 + @as(usize, slot_count) * @sizeOf(SlotPair));
                assert(@sizeOf(Region) <= 32 * 1024 * 1024);
            }
        };

        // =============================================================
        // Message — bus interface compat
        // =============================================================

        pub const Message = struct {
            buffer: [protocol.frame_max]u8,
            references: u32,
            slot_index: u8,
            /// The sidecar process the CALL is for.
            owner: u64,
        };

        pub const Connection = struct {
            pub const CloseReason = enum { eof, recv_error, shutdown };
        };

        /// The process a slot's CALL was given to, as the server knows
        /// it. A process whose connection ended, or whose kill the
        /// server asked, before its answer was taken may still run, and
        /// read and write the slot: its slot is held until the process
        /// is reaped, and only then free (`process_gone`,
        /// `process_reaped`). The reaped process is the one that maps
        /// the region (contract clause P9). Closed and reaped come in
        /// either order: a process that exits is reaped by its
        /// supervisor's tick, which may come before the server reads
        /// its socket's close.
        pub const OwnerState = enum(u8) {
            /// As far as the server knows, it runs and is connected.
            live,
            /// Gone, not reaped: the slot is held. For a server that
            /// supervises nothing, for good (quarantined).
            gone,
            /// Reaped: the slot is free as soon as the server stops
            /// waiting for its answer (`release`).
            reaped,
        };

        /// A slot's answer header, as it was loaded: what a refused
        /// answer is remembered by.
        const Refused = struct {
            sidecar_seq: u32 = 0,
            response_len: u32 = 0,
            response_crc: u32 = 0,
            slot_state: u8 = 0,
            set: bool = false,
        };

        // =============================================================
        // Bus state
        // =============================================================

        region: ?*Region = null,
        shm_fd: posix.fd_t = -1,

        server_seqs: [slot_count]u32 = [_]u32{0} ** slot_count,
        /// A CALL was sent on the slot and its RESULT has not been
        /// taken, nor the CALL withdrawn. The server's own record of
        /// which slots are in use, kept out of shared memory.
        call_outstanding: [slot_count]bool = [_]bool{false} ** slot_count,
        /// The process each slot's last CALL was given to (`owner`), in
        /// the server's memory: set with the CALL, 0 once the slot is
        /// free again. A slot is free for a new CALL only then
        /// (`slot_available`), which is not when the server stops
        /// waiting for its answer (`call_outstanding`) if that process
        /// is gone (`owner_states`).
        owners: [slot_count]u64 = [_]u64{0} ** slot_count,
        /// What the server knows of the process in `owners`.
        owner_states: [slot_count]OwnerState = [_]OwnerState{.live} ** slot_count,
        /// The slot's `sidecar_seq` as last looked at: when the CALL was
        /// sent, or at a RESULT that was examined and skipped. A RESULT
        /// is new when the counter has moved from this. Not compared
        /// with `server_seqs`: the sidecar counts its answers, and a
        /// CALL that was never answered (its sidecar died) leaves that
        /// count behind the server's for good.
        sidecar_seqs_seen: [slot_count]u32 = [_]u32{0} ** slot_count,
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
        /// write. A sidecar process can write the response area at any
        /// time, and an answer checked there and then read there again
        /// could have changed in between (a torn read, or a frame the
        /// parser trusts with assertions on bytes it did not check).
        /// Heap-allocated at create, `slot_count * frame_max` bytes.
        answers: ?*[slot_count][slot_data_size]u8 = null,
        /// The header of the last answer refused on each slot (a CRC
        /// that did not match, a length out of range, a state other
        /// than written): the same header is not copied and checked
        /// again on every tick. A sidecar that writes its answer again
        /// changes one of these words.
        refused: [slot_count]Refused = [_]Refused{.{}} ** slot_count,

        // Message pool — heap-allocated to avoid 4MB inline in Server struct.
        message_pool: ?[*]Message = null,
        next_message: u8 = 0,

        ready: bool = false,

        on_frame_fn: ?*const fn (*anyopaque, u8, []const u8) void = null,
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
            context: *anyopaque,
        ) !void {
            // Double-init catches the "create on a live bus" bug — would
            // leak the previous region and confuse the sidecar.
            assert(self.region == null);
            assert(self.message_pool == null);
            assert(name.len > 0);
            assert(name.len < self.shm_name.len);

            self.on_frame_fn = on_frame_fn;
            self.context = context;

            // Allocate message pool on the heap (16 × 256KB = 4MB).
            const pool_count = slot_count * 2;
            const pool = std.heap.page_allocator.alloc(
                Message,
                pool_count,
            ) catch return error.PoolAllocFailed;
            for (pool) |*m| {
                m.references = 0;
                m.slot_index = 0;
                m.owner = 0;
            }
            self.message_pool = pool.ptr;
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
            region.header.slot_count = slot_count;
            region.header.frame_max = slot_data_size;

            log.info("shm bus: region={d}B, {d} slots, name={s}", .{
                @sizeOf(Region), slot_count, name,
            });
        }

        pub fn deinit(self: *SharedMemoryBus) void {
            if (self.message_pool) |pool| {
                std.heap.page_allocator.free(pool[0 .. slot_count * 2]);
                self.message_pool = null;
            }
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
            assert(self.message_pool == null);
            assert(self.answers == null);
            assert(self.shm_fd == -1);
        }

        /// Create a test-only instance backed by anonymous mmap (no /dev/shm).
        /// Same layout as create() but no filesystem involvement.
        pub fn create_test(
            self: *SharedMemoryBus,
            on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
            context: *anyopaque,
        ) void {
            assert(self.region == null);
            assert(self.message_pool == null);
            self.on_frame_fn = on_frame_fn;
            self.context = context;

            // Message pool.
            const pool_count = slot_count * 2;
            const pool = std.heap.page_allocator.alloc(Message, pool_count) catch
                @panic("shm_bus: test pool alloc failed");
            for (pool) |*m| {
                m.references = 0;
                m.slot_index = 0;
                m.owner = 0;
            }
            self.message_pool = pool.ptr;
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
            region.header.slot_count = slot_count;
            region.header.frame_max = slot_data_size;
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

        pub fn get_message(self: *SharedMemoryBus) *Message {
            const pool = self.message_pool orelse @panic("shm bus: message pool not initialized");
            const idx = self.next_message;
            // Ring index must always be in bounds of the pool.
            assert(idx < slot_count * 2);
            self.next_message = (self.next_message + 1) % (slot_count * 2);
            pool[idx].references = 1;
            return &pool[idx];
        }

        pub fn unref(_: *SharedMemoryBus, _: *Message) void {}

        /// Get direct write access to a slot's request buffer.
        /// Caller writes the CALL frame directly, then calls finalize_slot_send.
        /// Eliminates intermediate buffer copies.
        pub fn get_slot_request_buf(self: *SharedMemoryBus, slot_index: u8) ?[]u8 {
            assert(slot_index < slot_count);
            const region = self.region orelse return null;
            // The slot must be free — dispatching a CALL to a slot that
            // already carries one would overwrite the pending request,
            // and one held for a process that is gone may be read by it.
            assert(self.slot_available(slot_index));
            return &region.slots[slot_index].request;
        }

        /// Finalize a direct-write send: compute CRC, name the process
        /// the CALL is for, bump seq.
        /// Call after writing payload into the buffer returned by get_slot_request_buf.
        pub fn finalize_slot_send(
            self: *SharedMemoryBus,
            slot_index: u8,
            payload_len: u32,
            owner: u64,
        ) void {
            const region = self.region orelse return;
            assert(slot_index < slot_count);
            assert(owner != 0);
            const slot = &region.slots[slot_index];

            // Precondition: slot must be free. If this fires, the server
            // dispatched two CALLs to the same slot — a logic bug that would
            // silently overwrite the first request.
            assert(self.slot_available(slot_index));
            self.call_outstanding[slot_index] = true;
            self.owners[slot_index] = owner;
            self.sidecar_seqs_seen[slot_index] =
                @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
            self.refused[slot_index] = .{};

            // Extract request_id from CALL frame (offset 1, u64 BE) for
            // verification when the RESULT comes back.
            assert(payload_len >= 9); // tag + request_id minimum
            assert(payload_len <= slot_data_size);
            self.sent_request_ids[slot_index] = std.mem.readInt(u64, slot.request[1..9], .big);
            self.sent_request_lens[slot_index] = payload_len;
            self.delivered_response_lens[slot_index] = 0;

            slot.header.request_len = payload_len;
            slot.header.request_crc = shm_layout.crc_frame(payload_len, &slot.request);
            slot.header.slot_state = .call_written;
            @atomicStore(u64, &slot.header.owner, owner, .release);

            self.server_seqs[slot_index] = shm_layout.sequence_next(self.server_seqs[slot_index]);
            const seq_ptr: *u32 = &slot.header.server_seq;
            @atomicStore(u32, seq_ptr, self.server_seqs[slot_index], .release);
        }

        /// Write a CALL payload to shared memory for the given slot.
        /// The slot is determined by message.slot_index — pinned 1:1
        /// to dispatch entries. No round-robin, no collisions.
        pub fn send_message_to(
            self: *SharedMemoryBus,
            _: u8,
            message: *Message,
            payload_len: u32,
        ) void {
            const region = self.region orelse return;
            const slot_index = message.slot_index;
            assert(slot_index < slot_count);
            assert(message.owner != 0);
            var slot = &region.slots[slot_index];

            // Precondition: slot must be free before writing a new CALL.
            assert(self.slot_available(slot_index));
            self.call_outstanding[slot_index] = true;
            self.owners[slot_index] = message.owner;
            self.sidecar_seqs_seen[slot_index] =
                @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
            self.refused[slot_index] = .{};

            // Write payload to request area.
            stdx.copy_disjoint(
                .exact,
                u8,
                slot.request[0..payload_len],
                message.buffer[0..payload_len],
            );

            // Extract request_id from CALL frame for response verification.
            assert(payload_len >= 9);
            assert(payload_len <= slot_data_size);
            self.sent_request_ids[slot_index] = std.mem.readInt(u64, slot.request[1..9], .big);
            self.sent_request_lens[slot_index] = payload_len;
            self.delivered_response_lens[slot_index] = 0;

            // Update header (non-atomic — only seq needs ordering).
            // CRC convention (len ++ payload) is defined in shm_layout.
            slot.header.request_len = payload_len;
            slot.header.request_crc = shm_layout.crc_frame(payload_len, &slot.request);
            slot.header.slot_state = .call_written;
            @atomicStore(u64, &slot.header.owner, message.owner, .release);

            // Increment seq with release ordering — all payload stores
            // are visible before the seq update.
            self.server_seqs[slot_index] = shm_layout.sequence_next(self.server_seqs[slot_index]);
            const seq_ptr: *u32 = &slot.header.server_seq;
            @atomicStore(u32, seq_ptr, self.server_seqs[slot_index], .release);
        }

        /// Check for responses. Called from poll_responses in the
        /// server tick loop — checks if sidecar wrote a new sidecar_seq.
        pub fn check_response(self: *SharedMemoryBus, slot_index: u8) void {
            assert(slot_index < slot_count);
            const region = self.region orelse return;
            const slot = &region.slots[slot_index];

            const answer = self.answer_take(slot, slot_index) orelse return;
            assert(answer.len <= slot_data_size);
            if (!self.verify_response_request_id(slot, slot_index, answer)) return;

            // Free the slot BEFORE the callback — the callback may send
            // a new CALL on this same slot. Freeing after would undo
            // that send.
            //
            // If the callback panics, the slot is left free but with
            // unfinished work — acceptable because a callback panic means
            // the server is crashing anyway (assert failure).
            self.slot_free(slot, slot_index);
            self.delivered_response_lens[slot_index] = @intCast(answer.len);

            // The callback reads the server's copy, never shared memory:
            // what it parses is what was checked.
            if (self.on_frame_fn) |cb| {
                cb(self.context.?, slot_index, answer);
            }
        }

        /// Take the slot's answer, if a new one is there: copied into
        /// the server's own buffer (`answers`), and checked there.
        /// Returns the copy, or null.
        ///
        /// Each header word is loaded once, and the checks and the copy
        /// use those values: a sidecar process can write the header at
        /// any time, and a length checked and then loaded again could be
        /// another length. The bytes are copied before the CRC is
        /// computed, so the CRC covers what is parsed.
        ///
        /// The gate has three layers:
        ///   Ownership — the server has a CALL out on this slot
        ///     (`call_outstanding`, server memory). Without one there
        ///     is nothing to answer, whatever shared memory says.
        ///   Seq check (ORDERING) — `sidecar_seq` has moved since it
        ///     was last looked at, so a response was written since our
        ///     CALL. Low-cost atomic load, primary detection mechanism.
        ///   State check (SAFETY) — `slot_state == result_written`
        ///     confirms the sidecar completed the full write sequence
        ///     (data → len → CRC → state → seq). Seq bumped but state
        ///     disagreeing means memory corruption or a broken write
        ///     order — refuse to read either way.
        /// A refused answer is remembered by its header words
        /// (`refused`), and not copied again until one of them changes.
        fn answer_take(self: *SharedMemoryBus, slot: *const SlotPair, slot_index: u8) ?[]const u8 {
            assert(slot_index < slot_count);
            assert(self.server_seqs.len == slot_count);
            const answers = self.answers.?;

            // Nothing was asked on this slot: whatever is in it is a
            // RESULT that came late or was never asked for.
            if (!self.call_outstanding[slot_index]) return null;
            // The server gave up on the process (its connection ended,
            // or its kill was asked): nothing it writes is read. Nor once
            // it is reaped, a RESULT it wrote before it died included:
            // the request has ended with its process, or does at its
            // close, and an answer not taken then is not taken at all
            // (the safe side: nothing is applied that the server did not
            // see while the process was live).
            if (self.owner_states[slot_index] != .live) return null;
            const sidecar_seq = @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
            if (sidecar_seq == self.sidecar_seqs_seen[slot_index]) return null;

            // Every word once, after the acquire above.
            const header: Refused = .{
                .sidecar_seq = sidecar_seq,
                .response_len = @atomicLoad(u32, &slot.header.response_len, .monotonic),
                .response_crc = @atomicLoad(u32, &slot.header.response_crc, .monotonic),
                .slot_state = @intFromEnum(
                    @atomicLoad(SlotState, &slot.header.slot_state, .monotonic),
                ),
                .set = true,
            };
            if (std.meta.eql(header, self.refused[slot_index])) return null;

            if (header.slot_state != @intFromEnum(SlotState.result_written)) {
                return self.answer_refused(slot_index, header);
            }
            if (header.response_len > slot_data_size) {
                log.warn(
                    "shm: invalid response_len {d} on slot {d}",
                    .{ header.response_len, slot_index },
                );
                return self.answer_refused(slot_index, header);
            }
            // CRC=0 sentinel: "not yet written" (partial crash). A
            // computed CRC that happens to equal 0 is treated as invalid
            // — one-in-2^32 false-positive rejection, acceptable cost.
            if (header.response_crc == 0) return self.answer_refused(slot_index, header);

            const answer = answers[slot_index][0..header.response_len];
            stdx.copy_disjoint(.exact, u8, answer, slot.response[0..header.response_len]);
            if (shm_layout.crc_frame(header.response_len, answer) != header.response_crc) {
                log.warn("shm: CRC mismatch on slot {d}", .{slot_index});
                return self.answer_refused(slot_index, header);
            }
            self.refused[slot_index] = .{};
            return answer;
        }

        fn answer_refused(self: *SharedMemoryBus, slot_index: u8, header: Refused) ?[]const u8 {
            assert(slot_index < slot_count);
            assert(header.set);
            self.refused[slot_index] = header;
            return null;
        }

        /// Verify the RESULT's request_id matches what this slot sent.
        /// On mismatch the RESULT is skipped and the slot goes on
        /// waiting for its own (which a dispatch timeout bounds).
        /// Returns true on match. `answer` is the server's copy.
        ///
        /// RESULT frame layout: [tag:1][request_id:8 BE][flag:1][payload].
        fn verify_response_request_id(
            self: *SharedMemoryBus,
            slot: *SlotPair,
            slot_index: u8,
            answer: []const u8,
        ) bool {
            assert(slot_index < slot_count);
            assert(answer.len <= slot_data_size);

            if (answer.len < 9) return true; // too short to carry a request_id

            const resp_request_id = std.mem.readInt(u64, answer[1..9], .big);
            if (resp_request_id == self.sent_request_ids[slot_index]) return true;

            // Not this CALL's answer: a late RESULT for a CALL that was
            // withdrawn. Skip it and go on waiting; the answer, if it
            // comes, moves the counter again. Remembering the counter
            // keeps this from being looked at, and logged, on every
            // poll.
            log.mark.warn("shm: request_id mismatch on slot {d}: sent {d}, got {d}. " ++
                "Skipped.", .{ slot_index, self.sent_request_ids[slot_index], resp_request_id });
            self.sidecar_seqs_seen[slot_index] =
                @atomicLoad(u32, &slot.header.sidecar_seq, .acquire);
            // The sidecar marked the slot as holding a RESULT; it holds
            // a CALL again.
            slot.header.slot_state = .call_written;
            return false;
        }

        /// The slot's CALL is over: answered, refused or withdrawn.
        ///
        /// The CALL is also taken out of shared memory, by zeroing its
        /// CRC, which every sidecar reads as "no CALL here". A sidecar
        /// process that starts later has seen nothing and would
        /// otherwise find the CALL still lying there, take it for new,
        /// and run the handler again for a request that was answered
        /// long ago.
        fn slot_free(self: *SharedMemoryBus, slot: *SlotPair, slot_index: u8) void {
            assert(slot_index < slot_count);
            assert(self.owners[slot_index] != 0);
            // Pair: a slot whose process is gone is given back at its
            // reap, and at no other time.
            assert(self.owner_states[slot_index] != .gone);
            self.call_outstanding[slot_index] = false;
            self.owners[slot_index] = 0;
            self.owner_states[slot_index] = .live;
            @atomicStore(u64, &slot.header.owner, 0, .release);
            slot.header.request_crc = 0;
            slot.header.slot_state = .free;
        }

        /// Withdraw the slot's CALL, if one is outstanding: the server
        /// has given up on the request (its sidecar closed or timed
        /// out). A RESULT that still arrives for it is ignored. A slot
        /// with nothing outstanding is left alone, so this can be
        /// called for every request that ends. A slot whose process is
        /// gone is not written and not free: it is held until the
        /// process is reaped (`process_reaped`), since until then that
        /// process may still read the CALL and write the answer area,
        /// and a CALL published there for another would be read by it.
        pub fn release(self: *SharedMemoryBus, slot_index: u8) void {
            assert(slot_index < slot_count);
            const region = self.region orelse return;
            if (!self.call_outstanding[slot_index]) return;
            if (self.owner_states[slot_index] == .gone) {
                self.call_outstanding[slot_index] = false;
                assert(self.slot_held(slot_index));
                return;
            }
            self.slot_free(&region.slots[slot_index], slot_index);
        }

        /// A set of slots.
        pub const Slots = std.bit_set.IntegerBitSet(slot_count);

        /// The process `owner` is gone: its connection ended, or the
        /// server asked its kill. Each slot whose CALL is out to it is
        /// held from now on, until its reap. Which, of those not held
        /// already.
        pub fn process_gone(self: *SharedMemoryBus, owner: u64) Slots {
            assert(owner != 0);
            var gone = Slots.initEmpty();
            for (self.owners, &self.owner_states, self.call_outstanding, 0..) |o, *state, out, i| {
                if (o != owner or state.* != .live) continue;
                // Pair: a slot names a process from its CALL to its free.
                assert(out);
                state.* = .gone;
                gone.set(i);
            }
            return gone;
        }

        /// The answer just taken from `slot_index` (`check_response`,
        /// which freed the slot) broke the protocol, and the server gives
        /// up on `owner`, which wrote it: the slot is held for it again,
        /// as one whose CALL was out to it when it went (`process_gone`),
        /// until its reap. Nothing is written to shared memory: the slot
        /// is free there, and it is given no CALL while held
        /// (`slot_available`).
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
                    self.owner_states[slot_index] = .reaped;
                } else {
                    assert(self.slot_held(slot_index));
                    self.owner_states[slot_index] = .reaped;
                    self.slot_free(&self.region.?.slots[slot_index], slot_index);
                }
            }
            // What still names it is waited for, and free at its release.
            for (self.owners, self.owner_states, self.call_outstanding) |o, state, out| {
                if (o == owner) assert(out and state == .reaped);
            }
        }

        /// Whether the slot may be given a new CALL: none out, and none
        /// held for a process that is gone.
        pub fn slot_available(self: *const SharedMemoryBus, slot_index: u8) bool {
            assert(slot_index < slot_count);
            if (self.owners[slot_index] == 0) {
                assert(!self.call_outstanding[slot_index]);
                assert(self.owner_states[slot_index] == .live);
                return true;
            }
            return false;
        }

        /// Whether the slot is held: the server no longer waits for its
        /// answer, and the process it went to is gone and not reaped.
        pub fn slot_held(self: *const SharedMemoryBus, slot_index: u8) bool {
            assert(slot_index < slot_count);
            const held = !self.call_outstanding[slot_index] and self.owners[slot_index] != 0;
            if (held) assert(self.owner_states[slot_index] == .gone);
            return held;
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

        /// A request's CALL and the RESULT delivered for it, where they
        /// are: for the failure record (`server_failures.zig`), when the
        /// request fails. Both are empty unless the slot's last CALL is
        /// `request_id`'s, and the answer is empty until one was
        /// delivered. They are read from shared memory, which a sidecar
        /// can write: a record holds them as the sidecar left them.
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
            // Not this request's CALL any more, written over by a sidecar.
            if (std.mem.readInt(u64, slot.request[1..9], .big) != request_id) return .{};
            // The answer is the server's copy of what it delivered, not
            // the response area, which the sidecar may have written since.
            return .{
                .call = slot.request[0..call_len],
                .answer = self.answers.?[slot_index][0..answer_len],
            };
        }

        pub const Frames = struct {
            call: []const u8 = "",
            answer: []const u8 = "",
        };

        /// Poll all slots for new responses. Called from the server
        /// tick loop. Cost: slot_count atomic loads per tick.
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
    /// The frame the callback was given, as it read it then, and the
    /// slice itself, to look at again after the response area changed.
    first: [64]u8 = undefined,
    slice: []const u8 = "",
    /// Rewrite the slot's response area and length while the callback
    /// runs: a sidecar process writing at any moment.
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
};

fn test_call(bus: *TestBus, slot_index: u8, request_id: u64) void {
    const request = bus.get_slot_request_buf(slot_index).?;
    request[0] = @intFromEnum(protocol.CallTag.call);
    std.mem.writeInt(u64, request[1..9], request_id, .big);
    bus.finalize_slot_send(slot_index, 9, 0x77);
}

/// A RESULT for `request_id`, written into the slot as a sidecar does:
/// bytes, length, CRC, state, then the count. `crc` null: the right one.
fn test_answer(bus: *TestBus, slot_index: u8, request_id: u64, crc: ?u32) void {
    const slot = &bus.region.?.slots[slot_index];
    slot.response[0] = @intFromEnum(protocol.CallTag.result);
    std.mem.writeInt(u64, slot.response[1..9], request_id, .big);
    slot.response[9] = 0;
    @memset(slot.response[10..20], 0x5C);
    slot.header.response_len = 20;
    slot.header.response_crc = crc orelse shm_layout.crc_frame(20, &slot.response);
    slot.header.slot_state = .result_written;
    const answers = @atomicLoad(u32, &slot.header.sidecar_seq, .monotonic);
    @atomicStore(u32, &slot.header.sidecar_seq, shm_layout.sequence_next(answers), .release);
}

test "shm_bus: the server reads an answer from its own copy, not shared memory" {
    var seen: TestSeen = .{};
    var bus: TestBus = .{};
    bus.create_test(TestSeen.on_frame, &seen);
    defer bus.deinit();

    seen.bus = &bus;

    test_call(&bus, 0, 41);
    test_answer(&bus, 0, 41, null);
    bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 1), seen.frames);

    // The sidecar wrote over the response area and its length while the
    // frame was being read: the slice the server was given is its own,
    // and still the frame that was checked.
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

test "shm_bus: a refused answer is not taken; the sidecar's answer written again is" {
    var seen: TestSeen = .{};
    var bus: TestBus = .{};
    bus.create_test(TestSeen.on_frame, &seen);
    defer bus.deinit();

    test_call(&bus, 1, 42);
    test_answer(&bus, 1, 42, 0xDEAD_BEEF);
    bus.poll_responses();
    bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 0), seen.frames);
    try std.testing.expect(bus.refused[1].set);

    // The same header is not copied again; a new write is.
    test_answer(&bus, 1, 42, null);
    bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 1), seen.frames);
    try std.testing.expect(!bus.refused[1].set);
}

test "shm_bus: a length past the slot is refused without a copy" {
    var seen: TestSeen = .{};
    var bus: TestBus = .{};
    bus.create_test(TestSeen.on_frame, &seen);
    defer bus.deinit();

    test_call(&bus, 0, 43);
    test_answer(&bus, 0, 43, null);
    bus.region.?.slots[0].header.response_len = protocol.frame_max + 1;
    bus.poll_responses();
    try std.testing.expectEqual(@as(u32, 0), seen.frames);
    try std.testing.expectEqual(@as(u32, protocol.frame_max + 1), bus.refused[0].response_len);
}
