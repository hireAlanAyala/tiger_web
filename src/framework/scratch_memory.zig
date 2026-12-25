// cp-discipline: from tigerbeetle@5d934474:src/lsm/scratch_memory.zig, whole.
//! ScratchMemory is a page-aligned scratch buffer meant for situations where a buffer is required
//! (e.g., radix sort) and can be shared between components.
//! The buffer is page-aligned so that smaller alignments are trivially satisfied. See:
//! https://ziglang.org/documentation/0.14.1/#Alignment
//!
const std = @import("std");
const stdx = @import("stdx");
const constants = @import("constants.zig");
const assert = std.debug.assert;

buffer: []align(std.heap.page_size_min) u8,
state: enum { free, busy },

pub const ScratchMemory = @This();

pub fn init(gpa: std.mem.Allocator, size: usize) !ScratchMemory {
    assert(size > 0);

    var scratch: ScratchMemory = .{
        .buffer = undefined,
        .state = .free,
    };

    scratch.buffer = try gpa.alignedAlloc(u8, std.heap.page_size_min, size);
    errdefer gpa.free(scratch.buffer);

    return scratch;
}

pub fn deinit(scratch: *ScratchMemory, gpa: std.mem.Allocator) void {
    assert(scratch.state == .free);
    gpa.free(scratch.buffer);
    scratch.* = undefined;
}

pub fn acquire(scratch: *ScratchMemory, T: type, count: usize) []T {
    // A pointer with a larger alignment can be cast into one with a smaller alignment.
    comptime assert(@alignOf(T) < std.heap.page_size_min);
    assert(scratch.state == .free);
    assert(count * @sizeOf(T) <= scratch.buffer.len);
    defer assert(scratch.state == .busy);

    scratch.state = .busy;
    const scratch_size = count * @sizeOf(T);
    const scratch_typed = stdx.bytes_as_slice(
        .exact,
        T,
        scratch.buffer[0..scratch_size],
    );
    assert(std.mem.isAligned(@intFromPtr(scratch_typed.ptr), @alignOf(T)));
    return scratch_typed;
}

pub fn release(scratch: *ScratchMemory, T: type, slice: []T) void {
    comptime assert(@alignOf(T) < std.heap.page_size_min);
    assert(scratch.state == .busy);
    assert(@intFromPtr(slice.ptr) == @intFromPtr(scratch.buffer.ptr));
    assert(slice.len * @sizeOf(T) <= scratch.buffer.len);
    assert(std.mem.isAligned(@intFromPtr(slice.ptr), @alignOf(T)));
    defer assert(scratch.state == .free);

    scratch.state = .free;
    // Ours, not TigerBeetle's: the buffer held one visitor's rows, and
    // the next CALL is another's. Whoever reads past what they wrote
    // reads garbage, in the builds that check (`message_pool.zig`'s
    // `unref` does the same for a message).
    if (constants.verify) @memset(scratch.buffer, undefined);
}

test "ScratchMemory basic" {
    const testing = std.testing;

    const gpa = testing.allocator;
    const size = @sizeOf(u64) * 10;

    var scratch: ScratchMemory = try .init(
        gpa,
        size,
    );
    defer scratch.deinit(gpa);

    const slice = scratch.acquire(u64, 10);

    for (0..10) |n| {
        const ptr = &slice[n];
        try testing.expect(std.mem.isAligned(@intFromPtr(ptr), @alignOf(u64)));
        ptr.* = n;
    }
    scratch.release(u64, slice);
}

// Ours, for the fill in `release`: nothing of one holder's is left for the next.
test "ScratchMemory release fills the buffer in a build that checks" {
    if (!constants.verify) return error.SkipZigTest;
    const gpa = std.testing.allocator;

    var scratch: ScratchMemory = try .init(gpa, 64);
    defer scratch.deinit(gpa);

    // A part of the buffer held, all of it filled.
    const held = scratch.acquire(u8, 16);
    @memset(held, 'x');
    scratch.release(u8, held);
    try std.testing.expect(std.mem.allEqual(u8, scratch.buffer, 0xAA));
}
