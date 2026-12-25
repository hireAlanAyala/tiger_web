//! Message bus — framed IO transport for socket communication.
//!
//! Two layers, matching TigerBeetle's architecture:
//!
//! - **ConnectionType** — transport primitive. Recv loop, send queue,
//!   frame accumulation, CRC-32 validation, backpressure, 3-phase
//!   termination. Operates on an fd it's given. Knows nothing about
//!   how the fd was obtained.
//!
//! - **MessageBusType** — lifecycle manager. Listen, accept, tick.
//!   Owns one Connection. Hands the accepted fd to the Connection.
//!
//! Protocol logic (CALL/RESULT, QUERY) lives in the consumer, not
//! in the transport.
//!
//! Key decisions:
//! - CRC-32 on every frame, even over Unix sockets. Unix sockets
//!   don't corrupt data, but the CRC catches programming errors
//!   (wrong frame boundaries, stale buffers). TB uses checksums on
//!   all internal transport for the same reason.
//! - 3-phase termination (terminate → terminate_join → terminate_close)
//!   ensures no use-after-close: shutdown signals intent, callbacks
//!   drain, then close. TB pattern from Connection.
//! - Direct `try_accept()` per tick, not epoll. See io.zig for rationale.
//!
//! Buffer ownership follows TB's pattern: a pre-allocated MessagePool
//! holds ref-counted messages. The send queue holds *Message pointers
//! (zero-copy). The recv buffer is a *Message from the pool. Consumers
//! can ref messages to keep data alive past callbacks.

const std = @import("std");
const posix = std.posix;
const assert = std.debug.assert;
const Crc32 = std.hash.crc.Crc32;
const stdx = @import("stdx");
const maybe = stdx.maybe;
const RingBufferType = stdx.RingBufferType;
const MessagePoolType = @import("message_pool.zig").MessagePoolType;
const constants = @import("constants.zig");
const marks = @import("marks.zig");
const log = marks.wrap_log(std.log.scoped(.message_bus));

/// Transport primitive. Recv loop, send queue, frame accumulation,
/// CRC-32 validation, backpressure, 3-phase termination.
///
/// Buffer ownership: send queue holds *Message pointers from the pool.
/// Recv reads into a *Message buffer from the pool. No embedded buffers
/// in the Connection struct — idle connections hold no memory.
///
/// Parameterized at comptime so each consumer states its bounds:
///   const SidecarConn = ConnectionType(IO, .{ .send_queue_max = 2, .frame_max = 256 * 1024 });
pub fn ConnectionType(comptime IO: type, comptime options: Options) type {
    return struct {
        const Connection = @This();

        // --- Frame format ---
        // [payload_len: u32 BE][crc32: u32 LE][payload bytes]
        // CRC covers len_bytes ++ payload_bytes (not just payload).
        pub const frame_header_size: u32 = 8; // 4 len + 4 crc32
        const frame_max: u32 = options.frame_max;
        pub const buf_max: u32 = frame_max + frame_header_size;
        const send_queue_max: u32 = options.send_queue_max;

        pub const Pool = MessagePoolType(buf_max);
        pub const Message = Pool.Message;
        const SendQueue = RingBufferType(*Message, .{ .array = send_queue_max });

        comptime {
            assert(frame_header_size == 8);
            assert(buf_max <= std.math.maxInt(u32));
            assert(send_queue_max >= 2); // CALL + QUERY_RESULT
        }

        pub const State = enum {
            /// Not initialized or closed after terminate.
            closed,
            /// Connected. Recv/send loops active.
            connected,
            /// Terminating. Waiting for in-flight IO to complete.
            /// No new operations. Callbacks call terminate_join().
            terminating,
        };

        /// Why the connection closed. Passed to on_close_fn so the
        /// consumer can log, set metrics, or choose a recovery strategy
        /// (e.g., sidecar: terminate on crc_error, reconnect on eof).
        ///
        /// Design note: we considered making error events non-terminal
        /// ("consumer decides whether to terminate") but rejected it:
        ///
        /// - CRC error: the byte stream is desynchronized. Length-prefixed
        ///   framing has no sync markers — after a CRC failure, the
        ///   Connection can't find the next frame boundary. Continuing
        ///   reads garbage. TB terminates on CRC error for this reason.
        ///
        /// - recv/send error: the socket is broken. Nothing to "stay
        ///   connected" to. Both TB and web servers must terminate.
        ///
        /// - Half-duplex (recv dead, send alive): requires new Connection
        ///   states (recv_dead, send_dead) that the state machine has
        ///   never modeled. The complexity buys nothing — the consumer
        ///   almost always terminates on any error.
        ///
        /// The Connection's terminate-on-error behavior is correct for
        /// framed byte streams. Recovery happens above: MessageBus
        /// re-accepts, server retries. The consumer needs to know WHY
        /// the connection closed (for logging/metrics/kill decisions),
        /// not WHETHER to close it.
        pub const CloseReason = enum {
            /// recv returned 0 — peer closed gracefully.
            eof,
            /// recv returned -1 — socket error.
            recv_error,
            /// send returned <= 0 — socket error.
            send_error,
            /// CRC-32 mismatch — frame corrupted in transit.
            crc_error,
            /// Frame declares length > frame_max — malicious or
            /// protocol mismatch.
            oversized,
            /// recv buffer full with incomplete frame — peer sending
            /// data without completing a frame (slow-fill attack).
            buffer_full,
            /// Consumer called terminate() explicitly.
            shutdown,
        };

        io: *IO,
        pool: *Pool,
        state: State,
        fd: IO.fd_t,

        /// Tick when terminate() was called. If the connection stays
        /// in .terminating for more than terminate_deadline_ticks,
        /// force-close it. Prevents stuck connections when the IO
        /// layer doesn't deliver completions for dead sockets.
        terminate_tick: u32 = 0,

        // --- Recv state ---
        // Recv buffer is a *Message from the pool. Frame data points
        // into this buffer. Consumer can ref it to keep data alive.
        recv_message: ?*Message,
        recv_pos: u32, // bytes received (end of data)
        advance_pos: u32, // bytes validated (checksum-checked)
        process_pos: u32, // bytes consumed by on_frame_fn
        recv_completion: IO.Completion,
        recv_submitted: bool,
        recv_suspended: bool,

        // --- Send state ---
        // Send queue holds *Message pointers from the pool.
        // Zero-copy: caller builds into message buffer, queues pointer.
        // Messages are unref'd when fully sent.
        send_queue: SendQueue,
        send_pos: u32, // bytes sent of current head message
        send_completion: IO.Completion,
        send_submitted: bool,

        // --- Consumer callbacks ---
        //
        // Uses *anyopaque + function pointers, not a typed Consumer
        // struct parameter. We investigated typed consumers
        // (ConnectionType(IO, Consumer, options)) but rejected it:
        // causes comptime cascade — SidecarClientType needs Consumer,
        // SidecarHandlersType needs Consumer, the Server IS the
        // Consumer → circular dependency.
        //
        // TB uses the same pattern: MessageBus stores a typed callback
        // function, not a typed consumer struct. The function pointer
        // breaks the circular dependency. Consumers use @fieldParentPtr
        // to recover themselves from the embedded Connection.
        //
        // on_frame_fn: Called with complete, CRC-validated frame data.
        // Frame data points into recv_message.buffer — valid during
        // this callback only. Consumer must copy data it needs to
        // retain (copy_state pattern). May call send_frame/send_message
        // re-entrantly (QUERY sub-protocol). May call terminate().
        // connection_index: which connection in the bus sent this frame.
        // Stage 1: always 0 (single connection). Stage 2+: slot index.
        on_frame_fn: *const fn (context: *anyopaque, connection_index: u8, frame: []const u8) void,
        // on_close_fn: Called when the connection closes (terminate_close).
        // Consumer should reset any in-flight state (e.g. call_state
        // to .failed). Called once, after all IO is drained.
        // CloseReason tells the consumer WHY — for logging, metrics,
        // or close decisions (sidecar: crc_error → terminate).
        // connection_index: which connection closed.
        // May be null if consumer doesn't need close notification.
        on_close_fn: ?*const fn (
            context: *anyopaque,
            connection_index: u8,
            reason: CloseReason,
        ) void,
        /// Which slot this connection occupies in the bus's connections
        /// array. Passed to on_frame_fn and on_close_fn so the consumer
        /// knows which connection sent the frame or closed.
        /// Stage 1: always 0. Stage 2+: set by MessageBusType.
        connection_index: u8,
        close_reason: CloseReason = .shutdown,
        context: *anyopaque,
        /// The process group of the process on the other end, as the
        /// kernel gave it at accept (`IO.peer_group`); null when it gave
        /// none, and for a connection made from an fd (`connect_fd`).
        /// Read by the server to check that a READY comes from the
        /// group of the process it says it is (a pid is never kept);
        /// cleared when the connection closes.
        peer_group: ?posix.pid_t = null,
        /// The pid of the process on the other end, as the kernel
        /// recorded it when that process connected (`IO.peer_pid`),
        /// read at accept; null as `peer_group` is. The server pairs a
        /// process it started only from that process itself (contract
        /// clause P9). Cleared when the connection closes.
        peer_pid: ?posix.pid_t = null,

        // =====================================================================
        // Public API
        // =====================================================================

        /// Initialize with an fd. Gets a recv message from the pool,
        /// zeros all state, kicks off recv loop.
        /// Called by MessageBus after accept, or directly in tests.
        pub fn init(
            self: *Connection,
            io: *IO,
            pool: *Pool,
            fd: IO.fd_t,
            context: *anyopaque,
            on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
            on_close_fn: ?*const fn (*anyopaque, u8, CloseReason) void,
        ) void {
            assert(self.state == .closed);
            assert(self.recv_message == null);
            // Pair: `terminate_close` clears it, so a group is never
            // carried over from the connection that held this slot.
            assert(self.peer_group == null);
            assert(self.peer_pid == null);
            defer if (constants.verify) self.invariants();

            self.io = io;
            self.pool = pool;
            self.fd = fd;
            self.context = context;
            self.on_frame_fn = on_frame_fn;
            self.on_close_fn = on_close_fn;
            self.recv_message = pool.get_message();
            self.recv_pos = 0;
            self.advance_pos = 0;
            self.process_pos = 0;
            self.recv_submitted = false;
            self.recv_suspended = false;
            self.send_queue = SendQueue.init();
            self.send_pos = 0;
            self.send_submitted = false;
            self.state = .connected;
            self.submit_recv();
        }

        /// Queue a frame for sending. Gets a message from the pool,
        /// copies the payload, adds frame header + CRC, and queues
        /// the message pointer. Convenience wrapper around
        /// send_message for callers that have the payload in a
        /// separate buffer.
        pub fn send_frame(self: *Connection, data: []const u8) void {
            if (self.state != .connected) return;
            assert(data.len <= frame_max);
            assert(!self.send_queue.full());

            const message = self.pool.get_message();
            stdx.copy_disjoint(.exact, u8, message.buffer[frame_header_size..][0..data.len], data);
            self.send_message(message, @intCast(data.len));
        }

        /// Queue a message for sending. The caller built the payload
        /// directly into message.buffer[frame_header_size..] (zero-copy).
        /// This function writes the frame header (len + CRC), takes
        /// ownership of the message (queues it), and kicks the send loop.
        ///
        /// After this call, the caller no longer owns the message.
        /// The bus unrefs it when fully sent.
        ///
        /// TB pattern: caller gets message from pool, builds content,
        /// transfers ownership via send_message. No half-built messages
        /// in the queue.
        pub fn send_message(self: *Connection, message: *Message, payload_len: u32) void {
            assert(message.references > 0); // caller must own the message
            if (self.state != .connected) {
                self.pool.unref(message);
                return;
            }
            defer if (constants.verify) self.invariants();

            assert(payload_len <= frame_max);
            assert(!self.send_queue.full());

            // Write frame header: [len: u32 BE][crc32: u32 LE]
            //
            // CRC pre-image is the **LE-encoded length followed by payload**,
            // matching the codified `shm_layout.crc_frame` convention used by
            // every other CRC site (SHM data plane, worker dispatch, TS
            // sidecar's `shm_layout.crcFrame`). The wire format keeps the
            // length BE for compat with prior framing, but the bytes fed to
            // CRC are LE — this is the convention all other transports agreed
            // on in commit c06ccf1. Earlier code here CRC'd the wire bytes
            // (BE), which silently broke the sidecar's READY handshake.
            std.mem.writeInt(u32, message.buffer[0..4], payload_len, .big);
            var len_le_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_le_bytes, payload_len, .little);
            var crc = Crc32.init();
            crc.update(&len_le_bytes);
            crc.update(message.buffer[frame_header_size..][0..payload_len]);
            std.mem.writeInt(u32, message.buffer[4..8], crc.final(), .little);

            self.send_queue.push_assume_capacity(message);
            if (!self.send_submitted) self.do_send();
        }

        /// Stop submitting io.recv — consumer needs time to process.
        /// Must only be called when recv is not in-flight (recv_submitted
        /// = false). In practice, called from on_frame_fn during
        /// try_drain_recv where recv_submitted is already cleared.
        pub fn suspend_recv(self: *Connection) void {
            assert(self.state == .connected);
            assert(!self.recv_suspended);
            defer if (constants.verify) self.invariants();

            self.recv_suspended = true;
        }

        /// Resume receiving after suspend. Drains any buffered data
        /// first, then re-submits io.recv.
        pub fn resume_recv(self: *Connection) void {
            assert(self.state == .connected);
            assert(self.recv_suspended);
            defer if (constants.verify) self.invariants();

            self.recv_suspended = false;
            self.try_drain_recv();
        }

        /// Initiate 3-phase termination (TB pattern).
        ///
        /// **This is asynchronous.** State transitions to `.terminating`,
        /// not `.closed`. The connection reaches `.closed` only after all
        /// in-flight IO callbacks have fired and called `terminate_join`.
        /// Callers must not assume `.closed` after this returns.
        ///
        /// .shutdown: call posix.shutdown (signal peer, e.g. on error)
        /// .no_shutdown: skip shutdown (peer already closed, orderly)
        pub fn terminate(
            self: *Connection,
            how: enum { shutdown, no_shutdown },
            reason: CloseReason,
        ) void {
            if (self.state == .terminating) return;
            assert(self.state != .closed);
            defer if (constants.verify) self.invariants();

            self.close_reason = reason;
            if (how == .shutdown) {
                self.io.shutdown(self.fd, .both);
            }
            self.state = .terminating;
            self.terminate_tick = current_tick;
            self.terminate_join();
        }

        /// Current tick counter — set by tick_connections().
        var current_tick: u32 = 0;

        /// Max ticks a connection can stay in .terminating before
        /// force-close. 50 ticks = 500ms at 10ms/tick.
        const terminate_deadline_ticks: u32 = 50;

        // =====================================================================
        // Recv internals
        // =====================================================================

        fn recv_buf(self: *Connection) []u8 {
            return self.recv_message.?.buffer;
        }

        fn submit_recv(self: *Connection) void {
            assert(self.state == .connected);
            assert(!self.recv_submitted);
            assert(!self.recv_suspended);
            assert(self.recv_message != null);
            assert(self.recv_pos < buf_max);
            self.recv_submitted = true;
            self.io.recv(
                self.fd,
                self.recv_buf()[self.recv_pos..],
                &self.recv_completion,
                @ptrCast(self),
                recv_callback,
            );
        }

        fn recv_callback(ctx: *anyopaque, result: i32) void {
            const self: *Connection = @ptrCast(@alignCast(ctx));
            defer if (constants.verify) self.invariants();

            self.recv_submitted = false;

            if (self.state == .terminating) {
                self.terminate_join();
                return;
            }
            assert(self.state == .connected);

            if (result < 0) {
                self.terminate(.shutdown, .recv_error);
                return;
            }
            if (result == 0) {
                self.terminate(.no_shutdown, .eof);
                return;
            }

            const bytes: u32 = @intCast(result);
            self.recv_pos += bytes;
            assert(self.recv_pos <= buf_max);

            // Buffer full with incomplete frame — peer is stuck or malicious.
            if (self.recv_pos == buf_max and self.advance_pos < self.recv_pos) {
                self.terminate(.shutdown, .buffer_full);
                return;
            }

            self.advance();
            if (self.state != .connected) return;
            self.try_drain_recv();
        }

        /// Validate as many complete frames as possible.
        fn advance(self: *Connection) void {
            const buf = self.recv_buf();
            while (true) {
                const frame_start = self.advance_pos;

                if (self.recv_pos - frame_start < 4) return;
                const len = std.mem.readInt(u32, buf[frame_start..][0..4], .big);
                if (len > frame_max) {
                    self.terminate(.shutdown, .oversized);
                    return;
                }

                const total = frame_header_size + len;
                if (self.recv_pos - frame_start < total) return;

                // Validate CRC-32. CRC pre-image is **LE-encoded length +
                // payload** to match `shm_layout.crc_frame` and the TS
                // sidecar's `shm_layout.crcFrame`. See the matching comment
                // in the send path above for the convention rationale.
                assert(frame_start + total <= buf_max);
                const stored_crc = std.mem.readInt(u32, buf[frame_start + 4 ..][0..4], .little);
                var len_le_bytes: [4]u8 = undefined;
                std.mem.writeInt(u32, &len_le_bytes, len, .little);
                var crc = Crc32.init();
                crc.update(&len_le_bytes);
                crc.update(buf[frame_start + 8 ..][0 .. total - 8]);
                if (crc.final() != stored_crc) {
                    self.terminate(.shutdown, .crc_error);
                    return;
                }

                self.advance_pos = frame_start + total;
            }
        }

        /// Deliver validated, unconsumed frames to the consumer.
        /// Compacts the recv buffer once after all frames are drained.
        fn try_drain_recv(self: *Connection) void {
            const buf = self.recv_buf();
            while (self.advance_pos > self.process_pos) {
                const len = std.mem.readInt(u32, buf[self.process_pos..][0..4], .big);
                const frame = buf[self.process_pos + 8 ..][0..len];

                self.process_pos += frame_header_size + len;

                self.on_frame_fn(self.context, self.connection_index, frame);

                maybe(self.state == .terminating);
                if (self.state != .connected) return;
                if (self.recv_suspended) return;
            }

            // Compact: move unconsumed data to front of buffer.
            // Preserves the advance_pos offset — validated-but-undelivered
            // frames (between process_pos and advance_pos) stay validated
            // after compaction. Without this, resume_recv would re-validate
            // frames that already passed CRC, or worse, skip them.
            if (self.process_pos > 0) {
                const remaining = self.recv_pos - self.process_pos;
                if (remaining > 0) {
                    stdx.copy_left(
                        .exact,
                        u8,
                        buf[0..remaining],
                        buf[self.process_pos..][0..remaining],
                    );
                }
                self.recv_pos = remaining;
                self.advance_pos -= self.process_pos;
                self.process_pos = 0;
            }

            if (!self.recv_suspended and self.state == .connected) {
                self.submit_recv();
            }
        }

        // =====================================================================
        // Send internals
        // =====================================================================

        /// Read the framed length from a send message's buffer.
        /// The length is encoded in the first 4 bytes (big-endian)
        /// plus the frame_header_size.
        fn send_msg_len(message: *Message) u32 {
            return frame_header_size + std.mem.readInt(u32, message.buffer[0..4], .big);
        }

        fn do_send(self: *Connection) void {
            assert(self.state == .connected);
            self.send_now();
            if (self.state != .connected) return;
            if (self.send_queue.empty()) return;
            self.submit_send();
        }

        fn send_now(self: *Connection) void {
            while (self.send_queue.head()) |message| {
                const total_len = send_msg_len(message);

                while (self.send_pos < total_len) {
                    const n = self.io.send_now(
                        self.fd,
                        message.buffer[self.send_pos..total_len],
                    ) orelse return;
                    self.send_pos += @intCast(n);
                }

                // Frame fully sent. Pop pointer and unref message.
                const sent = self.send_queue.pop().?;
                self.pool.unref(sent);
                self.send_pos = 0;
            }
        }

        fn submit_send(self: *Connection) void {
            assert(!self.send_submitted);
            assert(!self.send_queue.empty());
            const message = self.send_queue.head().?;
            const total_len = send_msg_len(message);
            self.send_submitted = true;
            self.io.send(
                self.fd,
                message.buffer[self.send_pos..total_len],
                &self.send_completion,
                @ptrCast(self),
                send_callback,
            );
        }

        fn send_callback(ctx: *anyopaque, result: i32) void {
            const self: *Connection = @ptrCast(@alignCast(ctx));
            defer if (constants.verify) self.invariants();

            self.send_submitted = false;

            if (self.state == .terminating) {
                self.terminate_join();
                return;
            }
            assert(self.state == .connected);

            if (result <= 0) {
                self.terminate(.no_shutdown, .send_error);
                return;
            }

            self.send_pos += @intCast(result);
            const message = self.send_queue.head().?;
            const total_len = send_msg_len(message);
            assert(self.send_pos <= total_len);
            if (self.send_pos == total_len) {
                const sent = self.send_queue.pop().?;
                self.pool.unref(sent);
                self.send_pos = 0;
            }

            self.do_send();
        }

        // =====================================================================
        // Termination (3-phase, TB pattern)
        // =====================================================================

        fn terminate_join(self: *Connection) void {
            assert(self.state == .terminating);
            if (self.recv_submitted) return;
            if (self.send_submitted) return;
            self.terminate_close();
        }

        fn terminate_close(self: *Connection) void {
            assert(self.state == .terminating);
            assert(!self.recv_submitted);
            assert(!self.send_submitted);
            defer if (constants.verify) self.invariants();

            self.recv_submitted = true;
            self.send_submitted = true;

            // Unref all queued send messages.
            while (self.send_queue.pop()) |message| {
                self.pool.unref(message);
            }

            // Unref recv message.
            if (self.recv_message) |msg| {
                self.pool.unref(msg);
                self.recv_message = null;
            }

            self.io.close(self.fd);

            self.fd = -1;
            self.recv_pos = 0;
            self.advance_pos = 0;
            self.process_pos = 0;
            self.recv_submitted = false;
            self.send_submitted = false;
            self.recv_suspended = false;
            self.send_pos = 0;
            self.peer_group = null;
            self.peer_pid = null;
            self.state = .closed;

            // Notify consumer that the connection closed, with reason.
            if (self.on_close_fn) |on_close| {
                on_close(self.context, self.connection_index, self.close_reason);
            }
        }

        // =====================================================================
        // Invariants
        // =====================================================================

        pub fn invariants(self: *const Connection) void {
            // Position chain.
            assert(self.process_pos <= self.advance_pos);
            assert(self.advance_pos <= self.recv_pos);
            assert(self.recv_pos <= buf_max);

            // Send queue bounds.
            assert(self.send_queue.count <= send_queue_max);
            if (!self.send_queue.empty()) {
                const head_len = send_msg_len(self.send_queue.head().?);
                assert(self.send_pos <= head_len);
            } else {
                assert(self.send_pos == 0);
            }

            // Submitted guards.
            if (self.recv_submitted) assert(self.state == .connected or self.state == .terminating);
            if (self.send_submitted) {
                assert(self.state == .connected or self.state == .terminating);
                assert(!self.send_queue.empty());
            }

            // State consistency.
            switch (self.state) {
                .closed => {
                    assert(self.fd == -1);
                    assert(!self.recv_submitted);
                    assert(!self.send_submitted);
                    assert(self.recv_pos == 0);
                    assert(self.advance_pos == 0);
                    assert(self.process_pos == 0);
                    assert(self.send_queue.empty());
                    assert(self.recv_message == null);
                },
                .connected => {
                    assert(self.fd != -1);
                    assert(self.recv_message != null);
                },
                .terminating => assert(self.fd != -1),
            }

            // Suspension consistency.
            if (self.recv_suspended) assert(!self.recv_submitted);
        }
    };
}

pub const Options = struct {
    /// Max queued outgoing frames per connection. Sidecar: 2 (serial).
    /// Worker: 4 (concurrent dispatch). Must be >= 2 for
    /// CALL + QUERY_RESULT to coexist.
    send_queue_max: u32 = 4,
    /// Max frame payload size. Consumer sets this to match their
    /// protocol's frame_max. No default — must be explicit.
    frame_max: u32,
    /// Max connections. Stage 1: 1 (default). Stage 2: 2 (hot standby).
    /// Stage 3: N (round-robin). Each connection gets its own recv
    /// message and send queue from the shared pool.
    connections_max: u8 = 1,
};

/// Lifecycle manager. Owns N Connections and a shared MessagePool.
/// Handles listen, accept into slots, reconnect-on-disconnect.
/// The Connection doesn't know it exists.
///
/// Parameterized at comptime so each consumer declares its bounds:
///   const SidecarBus = MessageBusType(IO, .{ .send_queue_max = 2, .frame_max = 256 * 1024 });
///   const SidecarBus = MessageBusType(IO, .{
///       .send_queue_max = 2, .frame_max = 256 * 1024, .connections_max = 2,
///   });
pub fn MessageBusType(comptime IO: type, comptime options: Options) type {
    return struct {
        const MessageBus = @This();
        pub const Connection = ConnectionType(IO, options);
        const Pool = Connection.Pool;

        pub const connections_max = options.connections_max;

        io: *IO,
        pool: Pool,
        connections: [connections_max]Connection,

        // Listen/accept — fills all empty slots.
        listen_fd: IO.fd_t,

        /// Which connection to route send_message() to. Set by the
        /// server via set_active(). null = no active connection
        /// (send silently drops). The bus stores active but never
        /// decides its value — the server owns the routing decision.
        active: ?u8,

        // Consumer callbacks — stored here, passed to connection on init.
        on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
        on_close_fn: ?*const fn (*anyopaque, u8, Connection.CloseReason) void,
        context: *anyopaque,

        /// The connections the kernel holds at the socket until they are
        /// accepted, once a tick and only into a closed slot
        /// (`tick_accept`). A sidecar's connect is non-blocking: past
        /// them it fails at once (EAGAIN), and the SDK exits on it
        /// (`controlConnect`), a process lost before it paired and
        /// started again by its supervisor. Each slot's process may
        /// connect while the server is held up or its slots are full,
        /// and a process killed before its connection was accepted
        /// leaves that connection queued beside its replacement's: two
        /// a slot. At a backlog of 1, of the processes a server starts
        /// at once (a request process and four workers), each past the
        /// second to connect between two accepts was lost.
        const listen_backlog: u31 = 2 * @as(u31, connections_max);

        /// Pool sizing: per connection 1 recv buffer + send_queue_max
        /// send entries. Plus 1 shared burst for send_frame allocations.
        /// Public for the memory snapshot (`memory_snapshot_test.zig`).
        pub const messages_max: u32 = connections_max * (1 + options.send_queue_max) + 1;

        comptime {
            assert(connections_max >= 1);
            // Bounded: no unbounded arrays. The server's sidecar bus holds
            // every request process (`sidecar_count`, at most 32) and every
            // worker process (`worker_processes_max`, at most 16).
            assert(connections_max <= 48);
        }

        /// Initialize pool and state. Does NOT start listening.
        /// Call start_listener() after the callback context is available.
        /// Two-phase init: init() sets up memory, start_listener() binds
        /// the socket. This supports cases where the callback context
        /// (e.g., the server) is created after the bus.
        pub fn init_pool(
            self: *MessageBus,
            allocator: std.mem.Allocator,
            io: *IO,
            context: *anyopaque,
            on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
            on_close_fn: ?*const fn (*anyopaque, u8, Connection.CloseReason) void,
        ) !void {
            self.io = io;
            self.pool = try Pool.init(allocator, messages_max);
            for (&self.connections, 0..) |*conn, i| {
                conn.* = .{
                    .io = io,
                    .pool = &self.pool,
                    .state = .closed,
                    .fd = -1,
                    .recv_message = null,
                    .recv_pos = 0,
                    .advance_pos = 0,
                    .process_pos = 0,
                    .recv_completion = .{},
                    .recv_submitted = false,
                    .recv_suspended = false,
                    .send_queue = Connection.SendQueue.init(),
                    .send_pos = 0,
                    .send_completion = .{},
                    .send_submitted = false,
                    .on_frame_fn = on_frame_fn,
                    .on_close_fn = on_close_fn,
                    .connection_index = @intCast(i),
                    .context = context,
                };
            }
            self.listen_fd = -1;
            self.active = null;
            self.on_frame_fn = on_frame_fn;
            self.on_close_fn = on_close_fn;
            self.context = context;
        }

        /// Start listening on the given unix socket path.
        /// Called after init_pool when the callback context wasn't
        /// available at init time (two-phase init).
        pub fn start_listener(self: *MessageBus, path: []const u8) !void {
            try self.listen(path);
        }

        pub fn deinit(self: *MessageBus, allocator: std.mem.Allocator) void {
            for (&self.connections) |*conn| {
                assert(conn.state == .closed);
            }
            self.pool.deinit(allocator);
        }

        /// Create a unix socket listener via the IO layer.
        /// All POSIX syscalls live in IO.open_unix_listener — the bus
        /// never calls posix directly. TB pattern: IO owns the kernel seam.
        ///
        /// Fails when the socket cannot be made (a directory that is
        /// not there, no permission): the caller stops, since no
        /// sidecar could ever connect.
        fn listen(self: *MessageBus, path: []const u8) !void {
            assert(self.listen_fd == -1);
            for (&self.connections) |*conn| assert(conn.state == .closed);
            self.listen_fd = self.io.open_unix_listener(path, listen_backlog) catch |err| {
                log.err("sidecar socket {s}: {}", .{ path, err });
                return err;
            };
            log.info("listening on {s}", .{path});
        }

        /// Tick all connections — force-close stuck terminating connections.
        /// Called every server tick. Cost: O(connections_max) = O(2).
        pub fn tick_connections(self: *MessageBus) void {
            Connection.current_tick +%= 1;
            for (&self.connections) |*conn| {
                if (conn.state != .terminating) continue;
                const elapsed = Connection.current_tick -% conn.terminate_tick;
                if (elapsed >= Connection.terminate_deadline_ticks) {
                    log.warn("force-closing stuck connection fd={d} (stuck {d} ticks)", .{
                        conn.fd, elapsed,
                    });
                    // Force-clear submitted flags so terminate_close can proceed.
                    conn.recv_submitted = false;
                    conn.send_submitted = false;
                    conn.terminate_close();
                }
            }
        }

        /// Accept pending connections — drain until EAGAIN.
        /// Direct non-blocking accept, no epoll. The right primitive
        /// for listen sockets: one fd, poll every tick, no ONESHOT race.
        pub fn tick_accept(self: *MessageBus) void {
            if (self.listen_fd == -1) return;
            for (&self.connections, 0..) |*conn, i| {
                if (conn.state != .closed) continue;
                const accepted_fd = self.io.try_accept(self.listen_fd) orelse return;
                // Asked once, now: the kernel recorded the peer's pid
                // when it connected, and its group is read while the
                // server has the connection; the server checks it at
                // READY.
                const peer_group = self.io.peer_group(accepted_fd);
                const peer_pid = self.io.peer_pid(accepted_fd);
                log.info("accepted fd={d} slot={d} pid={?d} group={?d}", .{
                    accepted_fd,
                    i,
                    peer_pid,
                    peer_group,
                });
                if (peer_group == null) {
                    log.mark.warn("accepted fd={d} slot={d}: the kernel gives no process " ++
                        "group for its peer. A server that started its sidecars pairs no " ++
                        "process on this connection", .{ accepted_fd, i });
                }
                conn.init(
                    self.io,
                    &self.pool,
                    accepted_fd,
                    self.context,
                    self.on_frame_fn,
                    self.on_close_fn,
                );
                conn.peer_group = peer_group;
                conn.peer_pid = peer_pid;
            }
        }

        // --- Active connection routing ---
        //
        // send_message, is_connected, can_send route to connections[active].
        // If active is null, they silently fail (send drops, is_connected
        // returns false). TB pattern: bus.send_message_to_replica(N) drops
        // if replicas[N] is null.

        /// Set which connection send_message routes to.
        /// Called by the server after READY handshake or failover.
        pub fn set_active(self: *MessageBus, index: ?u8) void {
            if (index) |i| {
                assert(i < connections_max);
                assert(self.connections[i].state == .connected);
            }
            self.active = index;
        }

        pub fn send_frame(self: *MessageBus, data: []const u8) void {
            const conn = self.active_connection() orelse return;
            conn.send_frame(data);
        }

        pub fn send_message(
            self: *MessageBus,
            message: *Connection.Message,
            payload_len: u32,
        ) void {
            const conn = self.active_connection() orelse {
                self.pool.unref(message);
                return;
            };
            conn.send_message(message, payload_len);
        }

        pub fn suspend_recv(self: *MessageBus) void {
            const conn = self.active_connection() orelse return;
            conn.suspend_recv();
        }

        pub fn resume_recv(self: *MessageBus) void {
            const conn = self.active_connection() orelse return;
            conn.resume_recv();
        }

        /// Whether the active connection is established.
        pub fn is_connected(self: *const MessageBus) bool {
            const i = self.active orelse return false;
            return self.connections[i].state == .connected;
        }

        /// Whether the active connection's send queue can accept a message.
        pub fn can_send(self: *const MessageBus) bool {
            const i = self.active orelse return false;
            return !self.connections[i].send_queue.full();
        }

        /// Get a message from the shared pool.
        pub fn get_message(self: *MessageBus) *Connection.Message {
            return self.pool.get_message();
        }

        /// Return a message to the shared pool.
        pub fn unref(self: *MessageBus, message: *Connection.Message) void {
            self.pool.unref(message);
        }

        /// Terminate the active connection.
        pub fn terminate(self: *MessageBus) void {
            const conn = self.active_connection() orelse return;
            if (conn.state == .connected) {
                conn.terminate(.shutdown, .shutdown);
            }
        }

        /// Terminate a specific connection by index.
        pub fn terminate_connection(self: *MessageBus, index: u8) void {
            assert(index < connections_max);
            if (self.connections[index].state == .connected) {
                self.connections[index].terminate(.shutdown, .shutdown);
            }
        }

        /// Connect an existing fd to connection slot 0.
        /// Used by fuzzers — single connection only.
        pub fn connect_fd(self: *MessageBus, fd: IO.fd_t) void {
            assert(self.connections[0].state == .closed);
            self.connections[0].init(
                self.io,
                &self.pool,
                fd,
                self.context,
                self.on_frame_fn,
                self.on_close_fn,
            );
            self.active = 0;
        }

        // --- Connection-indexed methods (Stage 3: per-slot dispatch) ---

        /// Send a frame to a specific connection by index.
        pub fn send_frame_to(self: *MessageBus, index: u8, data: []const u8) void {
            assert(index < connections_max);
            self.connections[index].send_frame(data);
        }

        /// Send a message to a specific connection by index.
        pub fn send_message_to(
            self: *MessageBus,
            index: u8,
            message: *Connection.Message,
            payload_len: u32,
        ) void {
            assert(index < connections_max);
            if (self.connections[index].state != .connected) {
                self.pool.unref(message);
                return;
            }
            self.connections[index].send_message(message, payload_len);
        }

        /// Whether a specific connection is established.
        pub fn is_connection_ready(self: *const MessageBus, index: u8) bool {
            assert(index < connections_max);
            return self.connections[index].state == .connected;
        }

        /// Whether a specific connection can accept a message.
        pub fn can_send_to(self: *const MessageBus, index: u8) bool {
            assert(index < connections_max);
            if (self.connections[index].state != .connected) return false;
            return !self.connections[index].send_queue.full();
        }

        /// Suspend recv on a specific connection.
        pub fn suspend_recv_to(self: *MessageBus, index: u8) void {
            assert(index < connections_max);
            self.connections[index].suspend_recv();
        }

        /// Resume recv on a specific connection.
        pub fn resume_recv_to(self: *MessageBus, index: u8) void {
            assert(index < connections_max);
            self.connections[index].resume_recv();
        }

        /// Frame header size — re-exported so consumers don't reach
        /// into Bus.Connection for a constant.
        pub const frame_header_size = Connection.frame_header_size;

        fn active_connection(self: *MessageBus) ?*Connection {
            const i = self.active orelse return null;
            return &self.connections[i];
        }
    };
}

// =========================================================================
// Tests
// =========================================================================

const testing = std.testing;

fn test_socketpair() [2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    const rc = std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.NONBLOCK, 0, &fds);
    assert(rc == 0);
    return fds;
}

/// Build a wire frame (len + crc + payload) into buf. Returns the framed slice.
fn test_build_frame(buf: []u8, payload: []const u8) []const u8 {
    assert(payload.len <= 256 * 1024);
    const len: u32 = @intCast(payload.len);
    const total = 8 + payload.len;
    assert(total <= buf.len);

    std.mem.writeInt(u32, buf[0..4], len, .big);
    stdx.copy_disjoint(.exact, u8, buf[8..][0..payload.len], payload);

    // CRC pre-image is LE-encoded length + payload (shm_layout convention).
    var len_le_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le_bytes, len, .little);
    var crc = Crc32.init();
    crc.update(&len_le_bytes);
    crc.update(buf[8..][0..payload.len]);
    std.mem.writeInt(u32, buf[4..8], crc.final(), .little);

    return buf[0..total];
}

/// Minimal IO for unit tests. Stores completions, caller drives
/// via tick(). Uses real unix sockets for send_now.
///
/// TODO: Delete after Phase 3 (FuzzIO).
const TestIO = struct {
    pub const fd_t = posix.fd_t;
    pub const Completion = struct {
        fd: fd_t = 0,
        operation: Op = .none,
        context: *anyopaque = undefined,
        callback: *const fn (*anyopaque, i32) void = undefined,
        buffer: ?[]u8 = null,
        buffer_const: ?[]const u8 = null,

        const Op = enum { none, recv, send };
    };

    pub fn recv(
        _: *TestIO,
        fd: fd_t,
        buffer: []u8,
        completion: *Completion,
        context: *anyopaque,
        callback: *const fn (*anyopaque, i32) void,
    ) void {
        completion.* = .{
            .fd = fd,
            .operation = .recv,
            .context = context,
            .callback = callback,
            .buffer = buffer,
        };
    }

    pub fn send(
        _: *TestIO,
        fd: fd_t,
        buffer: []const u8,
        completion: *Completion,
        context: *anyopaque,
        callback: *const fn (*anyopaque, i32) void,
    ) void {
        completion.* = .{
            .fd = fd,
            .operation = .send,
            .context = context,
            .callback = callback,
            .buffer_const = buffer,
        };
    }

    pub fn send_now(_: *TestIO, fd: fd_t, buffer: []const u8) ?usize {
        const result = posix.sendto(fd, buffer, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0);
        return result catch null;
    }

    pub fn set_tcp_options(_: fd_t) void {} // no-op in test

    pub fn try_accept(_: *TestIO, _: fd_t) ?fd_t {
        return null; // sim wires connections manually
    }

    pub fn peer_group(_: *TestIO, _: fd_t) ?posix.pid_t {
        unreachable; // `try_accept` accepts nothing
    }

    pub fn peer_pid(_: *TestIO, _: fd_t) ?posix.pid_t {
        unreachable; // `try_accept` accepts nothing
    }

    pub fn shutdown(_: *TestIO, fd: fd_t, how: posix.ShutdownHow) void {
        posix.shutdown(fd, how) catch {};
    }

    pub fn close(_: *TestIO, fd: fd_t) void {
        posix.close(fd);
    }

    fn tick(completion: *Completion) void {
        const op = completion.operation;
        if (op == .none) return;
        completion.operation = .none;

        switch (op) {
            .recv => {
                const buf = completion.buffer.?;
                const result = posix.recv(completion.fd, buf, posix.MSG.DONTWAIT);
                const n: i32 = if (result) |bytes| @intCast(bytes) else |_| -1;
                completion.callback(completion.context, n);
            },
            .send => {
                const buf = completion.buffer_const.?;
                const result = posix.sendto(
                    completion.fd,
                    buf,
                    posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL,
                    null,
                    0,
                );
                const n: i32 = if (result) |bytes| @intCast(bytes) else |_| -1;
                completion.callback(completion.context, n);
            },
            else => {},
        }
    }
};

const test_frame_max = 256 * 1024;
const TestConnection = ConnectionType(
    TestIO,
    .{ .send_queue_max = 4, .frame_max = test_frame_max },
);

/// Test context that records delivered frames.
const TestContext = struct {
    frames: [16][]const u8,
    frame_bufs: [16][1024]u8,
    frame_count: u32,

    fn init() TestContext {
        return .{
            .frames = undefined,
            .frame_bufs = undefined,
            .frame_count = 0,
        };
    }

    fn on_frame(ctx_ptr: *anyopaque, _: u8, frame: []const u8) void {
        const self: *TestContext = @ptrCast(@alignCast(ctx_ptr));
        assert(self.frame_count < 16);
        const i = self.frame_count;
        stdx.copy_disjoint(.exact, u8, self.frame_bufs[i][0..frame.len], frame);
        self.frames[i] = self.frame_bufs[i][0..frame.len];
        self.frame_count += 1;
    }
};

fn test_init_conn(
    conn: *TestConnection,
    io: *TestIO,
    pool: *TestConnection.Pool,
    fd: TestIO.fd_t,
    ctx: *anyopaque,
    on_frame_fn: *const fn (*anyopaque, u8, []const u8) void,
) void {
    conn.state = .closed;
    conn.recv_message = null;
    conn.peer_group = null;
    conn.peer_pid = null;
    conn.init(io, pool, fd, ctx, on_frame_fn, null);
}

test "Connection: send and receive a frame" {
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    var ctx = TestContext.init();
    var conn: TestConnection = undefined;
    test_init_conn(&conn, &io, &pool, pair[0], @ptrCast(&ctx), TestContext.on_frame);

    const payload = "hello, message bus!";
    var frame_buf: [1024]u8 = undefined;
    const frame = test_build_frame(&frame_buf, payload);
    const written = posix.sendto(client_fd, frame, 0, null, 0) catch unreachable;
    assert(written == frame.len);

    TestIO.tick(&conn.recv_completion);

    try testing.expectEqual(@as(u32, 1), ctx.frame_count);
    try testing.expectEqualSlices(u8, payload, ctx.frames[0]);
    conn.invariants();

    posix.close(client_fd);
    TestIO.tick(&conn.recv_completion);
    try testing.expectEqual(TestConnection.State.closed, conn.state);
}

test "Connection: send queue delivers multiple frames in order" {
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    var ctx = TestContext.init();
    var conn: TestConnection = undefined;
    test_init_conn(&conn, &io, &pool, pair[0], @ptrCast(&ctx), TestContext.on_frame);

    conn.send_frame("frame-one");
    conn.send_frame("frame-two");
    conn.send_frame("frame-three");

    var read_buf: [4096]u8 = undefined;
    var total_read: usize = 0;
    for (0..10) |_| {
        const n = posix.recv(client_fd, read_buf[total_read..], posix.MSG.DONTWAIT) catch break;
        if (n == 0) break;
        total_read += n;
    }

    var pos: usize = 0;
    var frame_count: u32 = 0;
    var received_payloads: [4][]const u8 = undefined;
    while (pos + 8 <= total_read) {
        const len = std.mem.readInt(u32, read_buf[pos..][0..4], .big);
        received_payloads[frame_count] = read_buf[pos + 8 ..][0..len];
        frame_count += 1;
        pos += 8 + len;
    }

    try testing.expectEqual(@as(u32, 3), frame_count);
    try testing.expectEqualSlices(u8, "frame-one", received_payloads[0]);
    try testing.expectEqualSlices(u8, "frame-two", received_payloads[1]);
    try testing.expectEqualSlices(u8, "frame-three", received_payloads[2]);

    conn.invariants();

    // Close client fd and drive recv to complete 3-phase termination.
    posix.close(client_fd);
    TestIO.tick(&conn.recv_completion);
    try testing.expectEqual(TestConnection.State.closed, conn.state);
}

test "Connection: CRC mismatch terminates" {
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    var ctx = TestContext.init();
    var conn: TestConnection = undefined;
    test_init_conn(&conn, &io, &pool, pair[0], @ptrCast(&ctx), TestContext.on_frame);

    var frame_buf: [1024]u8 = undefined;
    const frame = test_build_frame(&frame_buf, "corrupted");
    frame_buf[4] ^= 0x01;
    const written = posix.sendto(client_fd, frame, 0, null, 0) catch unreachable;
    assert(written == frame.len);

    TestIO.tick(&conn.recv_completion);

    try testing.expectEqual(TestConnection.State.closed, conn.state);
    try testing.expectEqual(@as(u32, 0), ctx.frame_count);
    posix.close(client_fd);
}

test "Connection: orderly shutdown (0 bytes)" {
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    var ctx = TestContext.init();
    var conn: TestConnection = undefined;
    test_init_conn(&conn, &io, &pool, pair[0], @ptrCast(&ctx), TestContext.on_frame);

    posix.close(client_fd);
    TestIO.tick(&conn.recv_completion);

    try testing.expectEqual(TestConnection.State.closed, conn.state);
}

test "Connection: backpressure suspend and resume" {
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    const SuspendCtx = struct {
        frames: [16][]const u8,
        frame_bufs: [16][1024]u8,
        frame_count: u32,
        conn_ptr: *TestConnection,

        fn on_frame(ctx_ptr: *anyopaque, _: u8, frame: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            const i = self.frame_count;
            stdx.copy_disjoint(.exact, u8, self.frame_bufs[i][0..frame.len], frame);
            self.frames[i] = self.frame_bufs[i][0..frame.len];
            self.frame_count += 1;
            if (self.frame_count == 1) {
                self.conn_ptr.suspend_recv();
            }
        }
    };

    var conn: TestConnection = undefined;
    conn.state = .closed;
    conn.recv_message = null;
    conn.peer_group = null;
    conn.peer_pid = null;
    var ctx = SuspendCtx{
        .frames = undefined,
        .frame_bufs = undefined,
        .frame_count = 0,
        .conn_ptr = &conn,
    };
    conn.init(&io, &pool, pair[0], @ptrCast(&ctx), SuspendCtx.on_frame, null);

    var buf1: [1024]u8 = undefined;
    var buf2: [1024]u8 = undefined;
    _ = posix.sendto(client_fd, test_build_frame(&buf1, "first"), 0, null, 0) catch unreachable;
    _ = posix.sendto(client_fd, test_build_frame(&buf2, "second"), 0, null, 0) catch unreachable;

    TestIO.tick(&conn.recv_completion);

    try testing.expectEqual(@as(u32, 1), ctx.frame_count);
    try testing.expectEqualSlices(u8, "first", ctx.frames[0]);
    try testing.expect(conn.recv_suspended);

    conn.resume_recv();

    if (ctx.frame_count == 1) {
        TestIO.tick(&conn.recv_completion);
    }

    try testing.expectEqual(@as(u32, 2), ctx.frame_count);
    try testing.expectEqualSlices(u8, "second", ctx.frames[1]);

    conn.invariants();

    posix.close(client_fd);
    TestIO.tick(&conn.recv_completion);
    try testing.expectEqual(TestConnection.State.closed, conn.state);
}

test "Connection: send_message zero-copy path" {
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    var ctx = TestContext.init();
    var conn: TestConnection = undefined;
    test_init_conn(&conn, &io, &pool, pair[0], @ptrCast(&ctx), TestContext.on_frame);

    // Zero-copy: get message from pool, build payload directly, send.
    const message = pool.get_message();
    const payload = "zero-copy!";
    stdx.copy_disjoint(
        .exact,
        u8,
        message.buffer[TestConnection.frame_header_size..][0..payload.len],
        payload,
    );
    conn.send_message(message, payload.len);

    // Read from client side and verify.
    var read_buf: [1024]u8 = undefined;
    var total_read: usize = 0;
    for (0..10) |_| {
        const n = posix.recv(client_fd, read_buf[total_read..], posix.MSG.DONTWAIT) catch break;
        if (n == 0) break;
        total_read += n;
    }

    try testing.expect(total_read >= 8 + payload.len);
    const recv_len = std.mem.readInt(u32, read_buf[0..4], .big);
    try testing.expectEqual(@as(u32, payload.len), recv_len);
    try testing.expectEqualSlices(u8, payload, read_buf[8..][0..payload.len]);

    // Verify CRC. Pre-image is LE length + payload (shm_layout convention).
    const stored_crc = std.mem.readInt(u32, read_buf[4..8], .little);
    var len_le_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_le_bytes, @as(u32, payload.len), .little);
    var crc = Crc32.init();
    crc.update(&len_le_bytes);
    crc.update(read_buf[8..][0..payload.len]);
    try testing.expectEqual(crc.final(), stored_crc);

    conn.invariants();
    posix.close(client_fd);
    TestIO.tick(&conn.recv_completion);
    try testing.expectEqual(TestConnection.State.closed, conn.state);
}

test "Connection: invariants hold in closed state" {
    var conn: TestConnection = undefined;
    conn.state = .closed;
    conn.fd = -1;
    conn.recv_message = null;
    conn.recv_pos = 0;
    conn.advance_pos = 0;
    conn.process_pos = 0;
    conn.recv_submitted = false;
    conn.send_submitted = false;
    conn.recv_suspended = false;
    conn.send_queue = TestConnection.SendQueue.init();
    conn.send_pos = 0;
    conn.invariants();
}

test "Connection: re-entrancy — send_frame from on_frame" {
    // Exercises the try_drain_recv → on_frame_fn → send_frame path.
    // This is the QUERY sub-protocol pattern: the consumer sends a
    // response frame while receiving a request frame.
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    const ReentrantSendCtx = struct {
        send_count: u32 = 0,
        conn_ptr: *TestConnection,
        pool_ptr: *TestConnection.Pool,

        fn on_frame(ctx_ptr: *anyopaque, _: u8, _frame: []const u8) void {
            _ = _frame;
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            // Re-entrant: send a frame from inside on_frame.
            if (self.conn_ptr.state == .connected and
                self.conn_ptr.send_queue.count < 4)
            {
                self.conn_ptr.send_frame("reply");
                self.send_count += 1;
            }
        }
    };

    var conn: TestConnection = undefined;
    conn.state = .closed;
    conn.recv_message = null;
    conn.peer_group = null;
    conn.peer_pid = null;
    var ctx = ReentrantSendCtx{ .conn_ptr = &conn, .pool_ptr = &pool };
    conn.init(&io, &pool, pair[0], @ptrCast(&ctx), ReentrantSendCtx.on_frame, null);

    // Inject a valid frame from the client side.
    const payload = "request";
    var frame_buf: [1024]u8 = undefined;
    const frame = test_build_frame(&frame_buf, payload);
    const written = posix.sendto(client_fd, frame, 0, null, 0) catch unreachable;
    assert(written == frame.len);

    // Tick recv — delivers the frame, on_frame sends a reply.
    TestIO.tick(&conn.recv_completion);

    // Assert re-entrant send happened.
    try testing.expectEqual(@as(u32, 1), ctx.send_count);
    try testing.expect(conn.state == .connected);
    conn.invariants();

    // Verify reply was sent to client.
    var read_buf: [1024]u8 = undefined;
    var total_read: usize = 0;
    for (0..10) |_| {
        const n = posix.recv(client_fd, read_buf[total_read..], posix.MSG.DONTWAIT) catch break;
        if (n == 0) break;
        total_read += n;
    }
    // Reply frame: 8 header + 5 ("reply")
    try testing.expect(total_read >= 8 + 5);
    try testing.expectEqualSlices(u8, "reply", read_buf[8..13]);

    // Clean up.
    posix.close(client_fd);
    TestIO.tick(&conn.recv_completion);
    try testing.expectEqual(TestConnection.State.closed, conn.state);
}

test "Connection: re-entrancy — terminate from on_frame" {
    // Exercises the try_drain_recv → on_frame_fn → terminate path.
    // After terminate, try_drain_recv must stop iterating (checks
    // state != .connected after on_frame_fn returns).
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    const TerminateCtx = struct {
        terminated: bool = false,
        conn_ptr: *TestConnection,

        fn on_frame(ctx_ptr: *anyopaque, _: u8, _frame: []const u8) void {
            _ = _frame;
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (self.conn_ptr.state == .connected) {
                self.conn_ptr.terminate(.no_shutdown, .shutdown);
                self.terminated = true;
            }
        }
    };

    var conn: TestConnection = undefined;
    conn.state = .closed;
    conn.recv_message = null;
    conn.peer_group = null;
    conn.peer_pid = null;
    var ctx = TerminateCtx{ .conn_ptr = &conn };
    conn.init(&io, &pool, pair[0], @ptrCast(&ctx), TerminateCtx.on_frame, null);

    // Inject TWO valid frames. The first triggers terminate.
    // The second must NOT be delivered (try_drain_recv stops).
    var buf1: [1024]u8 = undefined;
    var buf2: [1024]u8 = undefined;
    _ = posix.sendto(client_fd, test_build_frame(&buf1, "first"), 0, null, 0) catch unreachable;
    _ = posix.sendto(client_fd, test_build_frame(&buf2, "second"), 0, null, 0) catch unreachable;

    // Tick recv — delivers first frame, on_frame terminates.
    TestIO.tick(&conn.recv_completion);

    // Assert terminate happened and only one frame was delivered.
    try testing.expect(ctx.terminated);
    // Connection should be .closed (terminate_close runs because
    // recv_submitted was cleared before try_drain_recv, and
    // send_submitted is false — no in-flight IO to wait for).
    try testing.expectEqual(TestConnection.State.closed, conn.state);

    posix.close(client_fd);
}

test "Connection: peer death delivers recv completion within 1 tick" {
    // Verifies the IO layer delivers a recv completion when the socket
    // peer closes. This is the foundation for sidecar reconnection:
    // if the completion doesn't arrive, the connection stays in
    // .terminating and the bus slot is stuck.
    //
    // The bus termination deadline (50 ticks) is defense-in-depth.
    // This test proves it's not needed for the happy path.
    var io = TestIO{};
    var pool = try TestConnection.Pool.init(testing.allocator, 8);
    defer pool.deinit(testing.allocator);

    const pair = test_socketpair();
    const client_fd = pair[1];

    var close_reason: ?TestConnection.CloseReason = null;
    const CloseCtx = struct {
        reason: *?TestConnection.CloseReason,

        fn on_frame(_: *anyopaque, _: u8, _: []const u8) void {}
        fn on_close(ctx_ptr: *anyopaque, _: u8, reason: TestConnection.CloseReason) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.reason.* = reason;
        }
    };

    var ctx = CloseCtx{ .reason = &close_reason };
    var conn: TestConnection = undefined;
    conn.state = .closed;
    conn.recv_message = null;
    conn.peer_group = null;
    conn.peer_pid = null;
    conn.init(&io, &pool, pair[0], @ptrCast(&ctx), CloseCtx.on_frame, CloseCtx.on_close);

    // Connection has a pending recv. Kill the peer.
    try testing.expect(conn.recv_submitted);
    try testing.expectEqual(TestConnection.State.connected, conn.state);

    posix.close(client_fd);

    // One tick: recv fires with 0 (EOF) → terminate → close.
    TestIO.tick(&conn.recv_completion);

    try testing.expectEqual(TestConnection.State.closed, conn.state);
    try testing.expectEqual(TestConnection.CloseReason.eof, close_reason.?);
}
