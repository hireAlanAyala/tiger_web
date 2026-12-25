//! Shared memory layout primitives — the wire format common to every
//! SHM transport (shm_bus for sidecar CALL/RESULT, worker_dispatch for
//! background workers).
//!
//! **One slot layout, both regions.** The request region (shm_bus) and
//! the worker region (worker_dispatch) follow rule H, the hand-off:
//! `HandoffSlotHeader`, a 64 KiB block of words before each slot's two
//! areas (docs/guide/sidecar-protocol.md). In the worker region two of
//! the words, `turn` and `reply`, carry a run's queries.
//!
//! **One source of truth, referenced by name.** The offsets, the RegionHeader,
//! the CRC convention and the assignment numbers live here, and the
//! cross-language contract (packages/vectors/shm_layout.json) is written
//! from them by a test (`shm_layout.json is generated`), which fails
//! when the committed file differs. A header-offset bug once had to be
//! fixed twice — see commit 7fe537e — which is what this module exists
//! to prevent.
//!
//! TB reference: vsr/checksum.zig — one named primitive, reused by name
//! from every call site. No generic container, no wrapper around the
//! extern struct. Just the substrate.

const std = @import("std");
const assert = std.debug.assert;
const Crc32 = std.hash.crc.Crc32;

/// RegionHeader — 64-byte capacity metadata at the start of every SHM
/// region. Identical layout for every transport. Readers (including the
/// TS sidecar) interpret this header first to learn slot_count and
/// frame_max before mapping the full region.
///
/// Field default policy (deliberately mixed):
///   - `slot_count` and `frame_max` have **no defaults** — they carry
///     semantic meaning per region and must be set explicitly at the
///     call site (TB: "explicitly pass options... instead of relying
///     on the defaults").
///   - `_reserved` and `_pad` **default to zero** — the protocol
///     requires them zero, and mmap'd regions come pre-zeroed by
///     @memset. Defaults match the wire contract.
///
/// This isn't an inconsistency; it's the right behavior per field. The
/// invariant "semantic fields require caller intent, reserved bytes are
/// always zero" is stronger than a blanket all-or-nothing default rule.
pub const RegionHeader = extern struct {
    slot_count: u16,
    _reserved: u16 = 0,
    frame_max: u32,
    _pad: [56]u8 = [_]u8{0} ** 56,

    comptime {
        assert(@sizeOf(@This()) == 64);
        assert(@offsetOf(@This(), "slot_count") == 0);
        assert(@offsetOf(@This(), "_reserved") == 2);
        assert(@offsetOf(@This(), "frame_max") == 4);
        assert(@offsetOf(@This(), "_pad") == 8);
    }
};

/// Compute the CRC32 of a frame: CRC(u32 LE payload_len ++ payload).
///
/// The length-prefix then payload convention is part of the
/// cross-language contract (packages/vectors/shm_layout.json:
/// crc_convention). A corrupted length produces a CRC mismatch rather
/// than a garbage read — matches TB's convention for disk writes.
///
/// `inline` because this is called on every CALL write, every RESULT
/// read, and every worker dispatch — the function body is ~5 instructions
/// plus the Crc32 loop and inlining lets the compiler fold the `len`
/// bytes into the CRC state directly.
pub inline fn crc_frame(len: u32, payload: []const u8) u32 {
    // The caller's buffer must hold at least `len` bytes — otherwise
    // we'd CRC garbage beyond the declared frame.
    assert(payload.len >= len);

    var crc = Crc32.init();
    crc.update(std.mem.asBytes(&len));
    crc.update(payload[0..len]);
    return crc.final();
}

// =====================================================================
// Rule H: the hand-off (both regions)
// =====================================================================
//
// A slot, with both of its areas, is held either by the server or by a
// single process. Holding moves only through a one-word store. The
// server hands the slot over with `assignment = g`, where `g` is unique
// for the region's lifetime. The process hands it back with
// `done = g`, written after everything else it writes for `g`, however
// the CALL went. A process that dies first keeps the slot until the
// supervisor has reaped it. `cancel = g` is only a request to stop:
// the slot stays with the process. The server therefore never writes a
// request area a process might be reading, never reads an answer area
// a process might be writing, and a process never writes into a slot
// whose CALL is no longer its own.
//
// The six words are atomics, loaded and stored sequentially consistent
// (`.seq_cst`) on both sides; lengths, CRCs and the areas are plain
// memory, ordered by the words (each side writes them only while it
// holds the slot). No compare-and-swap, no fence.

/// An 8-byte atomic implemented with a lock is only atomic within the
/// process holding the lock; across two processes it guarantees
/// nothing. The targets this framework builds
/// for (x86-64 and aarch64, little-endian) have lock-free 8-byte loads
/// and stores (`mov`; `ldar`/`stlr`); any other target is refused here,
/// at compile time, as `shm.c` refuses it with
/// `__atomic_always_lock_free(8, 0)`.
pub fn assert_atomics_lock_free() void {
    comptime {
        const arch = @import("builtin").target.cpu.arch;
        assert(arch == .x86_64 or arch == .aarch64);
        assert(@import("builtin").target.cpu.arch.endian() == .little);
        assert(@sizeOf(u64) == 8 and @alignOf(u64) == 8);
    }
}

comptime {
    assert_atomics_lock_free();
}

/// A slot's header and the region's header are each a block of this
/// size. With 4, 16 or 64 KiB pages alike, each area then begins on its
/// own page, which lets a process map its request areas read-only
/// from a read-only descriptor, where `mprotect` cannot make them
/// writable. `frame_max` is a multiple of it.
pub const handoff_block_size = 64 * 1024;

/// A slot's header under rule H: six words, the two frames' lengths and
/// CRCs, and the rest of the block zero and unused.
pub const HandoffSlotHeader = extern struct {
    /// 0 while the slot is free; `g` while assignment `g` is in force
    /// and the slot belongs to the process it names. Server-stored.
    assignment: u64 = 0,
    /// Which process assignment `g` goes to (the id sent in READY).
    /// Server-stored, and only while `assignment` reads 0.
    owner: u64 = 0,
    /// `g`: assignment `g` is cancelled. Stored by the server.
    cancel: u64 = 0,
    /// Worker region only (always 0 here): `g + k` once the request
    /// area holds the reply to QUERY number k of the run.
    reply: u64 = 0,
    /// `g` once the process is through with `g`; it is the process's
    /// final store for that assignment.
    done: u64 = 0,
    /// Worker region only (always 0 here): `g + k` once the answer
    /// area holds QUERY number k of the run.
    turn: u64 = 0,
    /// The frame in the request area: stored by the server while it
    /// holds the slot.
    request_len: u32 = 0,
    request_crc: u32 = 0,
    /// The frame in the answer area: stored by the process while it
    /// holds the slot.
    response_len: u32 = 0,
    response_crc: u32 = 0,
    _block: [handoff_block_size - 64]u8 = @splat(0),

    comptime {
        assert(@sizeOf(@This()) == handoff_block_size);
        assert(@offsetOf(@This(), "assignment") == 0);
        assert(@offsetOf(@This(), "owner") == 8);
        assert(@offsetOf(@This(), "cancel") == 16);
        assert(@offsetOf(@This(), "reply") == 24);
        assert(@offsetOf(@This(), "done") == 32);
        assert(@offsetOf(@This(), "turn") == 40);
        assert(@offsetOf(@This(), "request_len") == 48);
        assert(@offsetOf(@This(), "request_crc") == 52);
        assert(@offsetOf(@This(), "response_len") == 56);
        assert(@offsetOf(@This(), "response_crc") == 60);
    }
};

/// The region's header, padded to a block: the first slot starts on a
/// page boundary too.
pub const HandoffRegionHeader = extern struct {
    header: RegionHeader,
    _block: [handoff_block_size - @sizeOf(RegionHeader)]u8 = @splat(0),

    comptime {
        assert(@sizeOf(@This()) == handoff_block_size);
        assert(@offsetOf(@This(), "header") == 0);
    }
};

/// A slot under rule H: `[header block][request area][answer area]`.
pub fn HandoffSlotType(comptime frame_max: u32) type {
    comptime assert(frame_max % handoff_block_size == 0);
    return extern struct {
        header: HandoffSlotHeader,
        request: [frame_max]u8,
        response: [frame_max]u8,

        comptime {
            assert(@offsetOf(@This(), "request") == handoff_block_size);
            assert(@offsetOf(@This(), "response") == handoff_block_size + frame_max);
            assert(@sizeOf(@This()) == handoff_block_size + 2 * @as(usize, frame_max));
        }
    };
}

/// The numbers of a region's assignments: the next multiple of
/// `assignment_step`, from `assignment_first`. A run's exchanges
/// (worker region) are named `g + 1` to `g + worker_queries_max + 1`,
/// so no value of `assignment`, `cancel`, `done`, `turn` or `reply`
/// ever means two different things in one region, and the words are
/// only ever compared for equality. 0 is none. The server keeps the
/// counter in its own memory, starts it at every start (the region is
/// always fresh: `create` unlinks, opens exclusively and zeroes, and
/// the server asserts every word 0 in `create`, after it zeroes), and
/// stops rather than wrap: below 2^63, which at a million assignments
/// a second is 2,000 years away.
pub const assignment_first: u64 = 128;
pub const assignment_step: u64 = 128;
pub const assignment_limit: u64 = 1 << 63;

comptime {
    assert(assignment_first % assignment_step == 0);
    assert(assignment_first > 0);
    // One run's exchanges, its queries and the one past them, fit
    // between two assignments (`exchanges_max`).
    assert(assignment_limit % assignment_step == 0);
}

/// The assignment after `assignment`, which the server takes next, or
/// null when it would reach `assignment_limit`: the server then stops
/// (`Assignments.take`) rather than wrap, so no number is ever used
/// twice in a region.
pub fn assignment_next(assignment: u64) ?u64 {
    assert(assignment >= assignment_first);
    assert(assignment % assignment_step == 0);
    assert(assignment < assignment_limit);
    if (assignment >= assignment_limit - assignment_step) return null;
    const next = assignment + assignment_step;
    assert(next > assignment);
    assert(next < assignment_limit);
    return next;
}

/// A region's assignment counter, in the server's own memory: the number
/// the next publish takes, or null once the last number below the limit
/// has been taken. Each region's server keeps one (`shm_bus.zig`,
/// `worker_dispatch.zig`).
pub const Assignments = struct {
    next: ?u64 = assignment_first,

    /// The next assignment number, and the counter moved past it. Every
    /// number below the limit is used, the last one too
    /// (`assignment_next` gives null after it); the publish after it
    /// stops the server rather than use a number twice.
    pub fn take(assignments: *Assignments) u64 {
        const assignment = assignments.next orelse
            @panic("shm: the region's assignment numbers are exhausted (2^63): " ++
                "the server stops rather than use one twice");
        assert(assignment >= assignment_first);
        assert(assignment % assignment_step == 0);
        assert(assignment < assignment_limit);
        assignments.next = assignment_next(assignment);
        return assignment;
    }
};

/// The words of a run's k-th exchange (worker region): `turn = g + k`
/// stands for its k-th QUERY, `reply = g + k` for the answer to it. `k`
/// counts from 1, and the one past the most is the run's last
/// (`worker_queries_max + 1`), answered and then stopped.
pub fn exchange(assignment: u64, k: u64) u64 {
    assert(assignment >= assignment_first);
    assert(assignment % assignment_step == 0);
    assert(k >= 1);
    assert(k <= exchanges_max);
    return assignment + k;
}

/// The exchanges one run can have: its queries, and the one past them.
pub const exchanges_max = @import("protocol.zig").worker_queries_max + 1;

comptime {
    assert(exchanges_max < assignment_step);
}

// =====================================================================
// Tests
// =====================================================================

test "RegionHeader size and offsets" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(RegionHeader));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(RegionHeader, "slot_count"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(RegionHeader, "frame_max"));
}

test "crc_frame is a deterministic LE-len ++ payload CRC" {
    // Empty payload: CRC over four zero bytes.
    try std.testing.expectEqual(Crc32.hash(&[_]u8{ 0, 0, 0, 0 }), crc_frame(0, &[_]u8{}));

    // One-byte payload: CRC over 4-byte length ++ payload byte.
    const one = [_]u8{0xAB};
    try std.testing.expectEqual(
        Crc32.hash(&[_]u8{ 1, 0, 0, 0, 0xAB }),
        crc_frame(1, &one),
    );

    // Length prefix matters: same payload, different declared length
    // produces a different CRC (guards against length-forgery).
    const two = [_]u8{ 0xAB, 0xCD };
    const c1 = crc_frame(1, &two);
    const c2 = crc_frame(2, &two);
    try std.testing.expect(c1 != c2);
}

test "assignment_next: multiples of the step, from the first, and none at the limit" {
    try std.testing.expectEqual(@as(?u64, 256), assignment_next(assignment_first));
    try std.testing.expectEqual(@as(?u64, 384), assignment_next(256));
    const last = assignment_limit - assignment_step;
    try std.testing.expectEqual(@as(?u64, last), assignment_next(last - assignment_step));
    // The counter's exhaustion: the server stops here instead of taking
    // a number of 2^63 or one it has used.
    try std.testing.expectEqual(@as(?u64, null), assignment_next(last));
}

test "HandoffSlotType: both areas on a 64 KiB boundary" {
    const Slot = HandoffSlotType(256 * 1024);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Slot, "request") % handoff_block_size);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Slot, "response") % handoff_block_size);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(Slot) % handoff_block_size);
}

/// The JSON type of a header field, from its Zig type: little-endian
/// integers, and none for reserved bytes.
fn layout_type(comptime T: type) ?[]const u8 {
    return switch (T) {
        u16 => "u16 LE",
        u32 => "u32 LE",
        u64 => "u64 LE",
        else => null,
    };
}

/// One header's fields, in declaration order, each at its offset and
/// size as declared. Every named field has a description in
/// `descriptions`; a field that starts with `_` is reserved and has
/// none (both checked at compile time).
fn layout_fields(
    writer: anytype,
    comptime T: type,
    comptime descriptions: anytype,
    comptime indent: []const u8,
) !void {
    const fields = std.meta.fields(T);
    inline for (fields, 0..) |field, index| {
        const separator = if (index + 1 == fields.len) "" else ",";
        const offset = @offsetOf(T, field.name);
        const size = @sizeOf(field.type);
        if (field.name[0] == '_') {
            comptime assert(!@hasField(@TypeOf(descriptions), field.name));
            try writer.print(indent ++ "\"{s}\": {{ \"offset\": {d}, \"size\": {d} }}{s}\n", .{
                field.name, offset, size, separator,
            });
        } else {
            const description: []const u8 = @field(descriptions, field.name);
            const type_name = comptime layout_type(field.type).?;
            try writer.print(indent ++ "\"{s}\": {{ \"offset\": {d}, \"size\": {d}, " ++
                "\"type\": \"{s}\", \"description\": \"{s}\" }}{s}\n", .{
                field.name, offset, size, type_name, description, separator,
            });
        }
    }
}

/// The cross-language contract file, written from the declarations
/// above: what every other language's reader checks itself against
/// (`packages/ts/test/round_trip_test.ts`, `generate_protocol.ts`).
fn layout_json(writer: anytype) !void {
    const frame_max = @import("protocol.zig").frame_max;
    const Slot = HandoffSlotType(frame_max);
    try writer.writeAll("{\n");
    try writer.writeAll("  \"description\": \"SHM region memory layout, written from " ++
        "src/framework/shm_layout.zig: offsets for cross-language implementation\",\n");
    try writer.print("  \"region_header\": {{\n    \"size\": {d},\n    \"fields\": {{\n", .{
        @sizeOf(RegionHeader),
    });
    try layout_fields(writer, RegionHeader, .{
        .slot_count = "Number of slot pairs in region.",
        .frame_max = "Maximum frame payload size (bytes).",
    }, "      ");
    try writer.writeAll("    }\n  },\n");

    // Both regions: rule H.
    try writer.writeAll("  \"handoff_region\": {\n");
    try writer.writeAll("    \"description\": \"Rule H, the hand-off, the layout of the " ++
        "request region and the worker region alike. Either the server or " ++
        "one process holds a slot, and holding moves by a single store: the server stores " ++
        "owner while assignment is 0, then assignment = g; the process stores done = g as " ++
        "its final store; cancel = g is a request only. The six u64 words are " ++
        "atomics, sequentially consistent on both sides; lengths, CRCs and the areas are " ++
        "plain memory. Request areas are mapped read-only, from a descriptor opened " ++
        "read-only.\",\n");
    try writer.print("    \"block_size\": {d},\n", .{handoff_block_size});
    try writer.print("    \"region_header_size\": {d},\n", .{@sizeOf(HandoffRegionHeader)});
    try writer.print("    \"slot_header\": {{\n      \"size\": {d},\n      \"fields\": {{\n", .{
        @sizeOf(HandoffSlotHeader),
    });
    const words = .{
        .{
            "assignment",
            "u64 LE atomic",
            "server",
            "0 while free; g while assignment g is in force and the slot is its process's.",
        },
        .{
            "owner",
            "u64 LE atomic",
            "server",
            "The id of the process g is for. Stored only while assignment is 0.",
        },
        .{
            "cancel",
            "u64 LE atomic",
            "server",
            "g: the server gave assignment g up. The slot stays the process's until done = g.",
        },
        .{
            "reply",
            "u64 LE atomic",
            "server",
            "Worker region only: g + k once the request area holds the QUERY_RESULT of " ++
                "QUERY k; the turn is the process's again. 0 in the request region.",
        },
        .{
            "done",
            "u64 LE atomic",
            "process",
            "g: the process has finished with g and stores nothing more, and reads nothing " ++
                "more of the slot.",
        },
        .{
            "turn",
            "u64 LE atomic",
            "process",
            "Worker region only: g + k once the answer area holds QUERY k; the turn is " ++
                "the server's. 0 in the request region.",
        },
        .{
            "request_len",
            "u32 LE",
            "server",
            "Byte length of the CALL in the request area. Stored while the server holds the slot.",
        },
        .{
            "request_crc",
            "u32 LE",
            "server",
            "CRC32 of (request_len as LE bytes ++ request area).",
        },
        .{
            "response_len",
            "u32 LE",
            "process",
            "Byte length of the answer in the answer area; 0: finished with nothing. Stored " ++
                "while the process holds the slot.",
        },
        .{
            "response_crc",
            "u32 LE",
            "process",
            "CRC32 of (response_len as LE bytes ++ answer area).",
        },
    };
    inline for (words, 0..) |word, index| {
        const size = @sizeOf(@FieldType(HandoffSlotHeader, word[0]));
        try writer.print("        \"{s}\": {{ \"offset\": {d}, \"size\": {d}, \"type\": " ++
            "\"{s}\", \"stored_by\": \"{s}\", \"description\": \"{s}\" }}{s}\n", .{
            word[0],
            @offsetOf(HandoffSlotHeader, word[0]),
            size,
            word[1],
            word[2],
            word[3],
            if (index + 1 == words.len) "" else ",",
        });
    }
    try writer.writeAll("      }\n    },\n");
    try writer.print("    \"request_area_offset\": {d},\n", .{@offsetOf(Slot, "request")});
    try writer.writeAll("    \"response_area_offset_formula\": \"block_size + frame_max\",\n");
    try writer.writeAll("    \"slot_size_formula\": \"block_size + frame_max * 2\",\n");
    try writer.writeAll("    \"slot_n_offset_formula\": " ++
        "\"region_header_size + n * (block_size + frame_max * 2)\",\n");
    try writer.print("    \"assignment\": {{ \"first\": {d}, \"step\": {d}, \"limit\": {d}, " ++
        "\"description\": \"The server takes the next multiple of step, from first, and stops " ++
        "rather than reach limit. A worker's run names its exchanges g + 1 to g + 65 (its " ++
        "queries, and the one past them). No value of a word means two things in one region, " ++
        "and words are compared only for equality.\" }},\n", .{
        assignment_first,
        assignment_step,
        assignment_limit,
    });
    try writer.writeAll("    \"worker_query\": \"Worker region. The process holds the slot " ++
        "from its take; for its k-th QUERY (k from 1) it loads cancel (g: stopped, nothing " ++
        "stored), writes the QUERY in the answer area, its length and CRC, then turn = g + k: " ++
        "the turn is the server's. The server reads the QUERY when turn = g + k, writes the " ++
        "QUERY_RESULT in the request area, its length and CRC, then reply = g + k: the turn " ++
        "is the process's again. The process waits on cancel and reply. A stop is cancel = g " ++
        "alone; the server then reads done only.\"\n");
    try writer.writeAll("  },\n");

    try writer.writeAll("  \"crc_convention\": {\n    \"description\": \"CRC32 is computed " ++
        "over: u32 LE payload_len bytes ++ payload bytes\",\n    \"example\": \"For a " ++
        "11-byte payload: crc32([0x0B, 0x00, 0x00, 0x00] ++ payload[0..11])\"\n  }\n}\n");
}

test "shm_layout.json is generated from these declarations" {
    var buf: [16 * 1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try layout_json(stream.writer());
    const vectors = @import("vectors.zig");
    try vectors.check("packages/vectors/shm_layout.json", .text, stream.getWritten());
}
