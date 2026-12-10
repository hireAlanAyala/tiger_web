//! The large response buffers: a fixed number of buffers of
//! `http.response_large_max` (128 KiB), allocated once at startup and
//! lent to the responses whose page is over a connection's own send
//! buffer (`http.send_buf_max`, 64 KiB). How many is
//! `constants.response_large_buffers_max`, which says what was measured
//! and when the count is to be revisited.
//!
//! Ownership: a buffer has exactly one holder at a time.
//!
//!   free ──acquire──▶ pipeline slot ──render──▶ connection ──send ends──▶ free
//!
//! - A pipeline slot holds it from the moment the server accepts the
//!   handle RESULT whose page needs it (`page_buffer_reserve`, before
//!   any write is applied) until the render hands it to the connection
//!   (`commit_render_sidecar`). A slot that is reset holding one
//!   releases it (`pipeline_reset`).
//! - The connection holds it from the render until its send ends:
//!   completed (`send_complete`, before the next pipelined request is
//!   dispatched) or the connection closed (`do_close`, every other
//!   exit). Then it is free.
//!
//! Each hand-over asserts that the giver held it and the taker did not;
//! `release` asserts the buffer is one of the pool's and is held. The
//! server's `invariants` (under `constants.verify`) checks the whole:
//! free + held by slots + held by connections == count, and no buffer
//! held twice.
//!
//! The shape of TigerBeetle's `message_pool.zig`: every buffer
//! allocated in `init` from the init allocator, never after; `acquire`
//! and `release` touch no allocator and take no lock (one thread). What
//! is ours, and why:
//! - `acquire` returns null when every buffer is held, where TB's
//!   `get_message` asserts one is free: TB sizes its pool so that a
//!   replica can always progress, while here running out is ordinary
//!   load (large pages from slow clients), answered by refusing the
//!   request before anything of it is applied.
//! - The free set is a bit set, not TB's intrusive free list: the
//!   buffers are bare bytes with no header to link through, and a bit
//!   set makes the check that a released buffer is held one load.
//! - No reference counts: one holder at a time. (`message_pool.zig`,
//!   TB's pool as the message bus uses it, is not reused for that
//!   reason and the first: it counts references and asserts on
//!   exhaustion.)
//! - Buffers are not sector-aligned: they go to `send`, not Direct I/O.
//! - `deinit` does not assert every buffer is free (TB's does): the
//!   server has no shutdown procedure and is killed; a test that stops
//!   it may find a client still being sent to.
const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx");

const constants = @import("constants.zig");
const http = @import("http.zig");

pub const ResponsePool = struct {
    pub const count: u8 = constants.response_large_buffers_max;
    pub const Buffer = [http.response_large_max]u8;

    /// The buffers, `count` of them, on the heap. The slice never moves:
    /// a holder keeps a pointer to its buffer.
    buffers: []Buffer,
    /// Bit i is set while buffer i is held (by a slot or a connection).
    busy: stdx.BitSetType(count) = .{},

    comptime {
        assert(count >= 1);
        assert(http.response_large_max > http.send_buf_max);
    }

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!ResponsePool {
        const buffers = try allocator.alloc(Buffer, count);
        assert(buffers.len == count);
        return .{ .buffers = buffers };
    }

    pub fn deinit(pool: *ResponsePool, allocator: std.mem.Allocator) void {
        assert(pool.buffers.len == count);
        allocator.free(pool.buffers);
        pool.* = undefined;
    }

    /// A free buffer, now held by the caller; null when all are held.
    pub fn acquire(pool: *ResponsePool) ?*Buffer {
        const index = pool.busy.first_unset() orelse {
            assert(pool.busy.full());
            return null;
        };
        assert(index < count);
        pool.busy.set(index);
        return &pool.buffers[index];
    }

    /// Give back a buffer `acquire` returned. The caller held it, and no
    /// longer does.
    pub fn release(pool: *ResponsePool, buffer: *Buffer) void {
        const index = pool.index_of(buffer);
        assert(pool.busy.is_set(index));
        pool.busy.unset(index);
        // TB's `unref` does the same: whoever reads a buffer after
        // giving it back reads garbage, in the builds that check.
        if (constants.verify) @memset(buffer, undefined);
    }

    /// Whether `buffer`, one of the pool's, is held.
    pub fn held(pool: *const ResponsePool, buffer: *const Buffer) bool {
        return pool.busy.is_set(pool.index_of(buffer));
    }

    pub fn free_count(pool: *const ResponsePool) u8 {
        const busy = pool.busy.count();
        assert(busy <= count);
        return @intCast(count - busy);
    }

    /// The buffer's place in the pool. Asserts it is one of the pool's,
    /// at the start of a buffer.
    pub fn index_of(pool: *const ResponsePool, buffer: *const Buffer) u8 {
        const first = @intFromPtr(pool.buffers.ptr);
        const address = @intFromPtr(buffer);
        assert(address >= first);
        const offset = address - first;
        assert(offset % @sizeOf(Buffer) == 0);
        const index = offset / @sizeOf(Buffer);
        assert(index < count);
        return @intCast(index);
    }
};

test "response pool: every buffer is lent once, then refused, then lent again" {
    var pool = try ResponsePool.init(std.testing.allocator);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(ResponsePool.count, pool.free_count());

    var lent: [ResponsePool.count]*ResponsePool.Buffer = undefined;
    for (&lent, 0..) |*buffer, index| {
        buffer.* = pool.acquire().?;
        try std.testing.expect(pool.held(buffer.*));
        const free_expected: u8 = @intCast(ResponsePool.count - index - 1);
        try std.testing.expectEqual(free_expected, pool.free_count());
        // Distinct: no buffer is lent twice.
        for (lent[0..index]) |other| try std.testing.expect(other != buffer.*);
    }
    try std.testing.expectEqual(@as(?*ResponsePool.Buffer, null), pool.acquire());
    try std.testing.expectEqual(@as(u8, 0), pool.free_count());

    // A buffer given back is the one lent next, whole.
    const middle = lent[ResponsePool.count / 2];
    pool.release(middle);
    try std.testing.expect(!pool.held(middle));
    try std.testing.expectEqual(@as(u8, 1), pool.free_count());
    const again = pool.acquire().?;
    try std.testing.expectEqual(middle, again);
    try std.testing.expectEqual(@as(usize, http.response_large_max), again.len);

    for (lent) |buffer| pool.release(buffer);
    try std.testing.expectEqual(ResponsePool.count, pool.free_count());
}
