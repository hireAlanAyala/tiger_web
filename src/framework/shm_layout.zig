//! Shared memory layout primitives — the wire format common to every
//! SHM transport (shm_bus for sidecar CALL/RESULT, worker_dispatch for
//! background workers).
//!
//! **Two slot layouts, for now.** The request region (shm_bus) follows
//! rule H, the hand-off: `HandoffSlotHeader`, a 64 KiB block of words
//! before each slot's two areas (docs/guide/sidecar-protocol.md). The
//! worker region (worker_dispatch) still speaks the sequence numbers of
//! the protocol before it (`assert_slot_header_layout`, `sequence_next`)
//! until it moves to rule H too.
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

/// Assert that the worker region's SlotHeader (the sequence-number
/// protocol, before rule H) places its fields at the canonical
/// offsets (`SequenceSlotHeader`). Called in a comptime block: if the
/// layout drifts, the build fails.
///
/// Offsets are frozen by the cross-language contract in
/// packages/vectors/shm_layout.json. The TS sidecar reads these offsets
/// directly; drifting them silently breaks dispatch.
pub fn assert_slot_header_layout(comptime T: type) void {
    comptime {
        assert(@sizeOf(T) == 64);
        assert(@offsetOf(T, "server_seq") == 0);
        assert(@offsetOf(T, "sidecar_seq") == 4);
        assert(@offsetOf(T, "request_len") == 8);
        assert(@offsetOf(T, "response_len") == 12);
        assert(@offsetOf(T, "request_crc") == 16);
        assert(@offsetOf(T, "response_crc") == 20);
        assert(@offsetOf(T, "owner") == slot_owner_offset);
        assert(@FieldType(T, "owner") == u64);
    }
}

/// Where a slot's header names the sidecar process its CALL is for
/// (u64, little-endian, as the header's other fields): 0 for none. The
/// worker region's (the request region's is `HandoffSlotHeader.owner`).
/// Written by the server only, with the CALL and before
/// `server_seq`, and set back to 0 when the server is done with the
/// CALL. A process runs the CALL of a slot that names it, and no
/// other: so each CALL is run by one process however many there are,
/// and a process that starts later runs nothing that was not given to
/// it.
pub const slot_owner_offset = 32;

/// The worker region's slot header (`worker_dispatch.zig`). No
/// slot_state field, unlike the request region's: worker dispatch uses
/// Entry.State for lifecycle tracking (free, in_flight, completed,
/// stopping), not a shared-memory field. Different SHM region,
/// different protocol.
pub const SequenceSlotHeader = extern struct {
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
        assert_slot_header_layout(SequenceSlotHeader);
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
// Rule H: the hand-off (the request region)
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
    // One run's exchanges, its 64 queries and the one past them, fit
    // between two assignments.
    assert(64 + 1 < assignment_step);
    assert(assignment_limit % assignment_step == 0);
}

/// The assignment after `assignment`, which the server takes next, or
/// null when it would reach `assignment_limit`: the server then stops
/// (`ShmBus.assignment_take`) rather than wrap, so no number is ever
/// used twice in a region.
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

// =====================================================================
// The worker region's sequence numbers (until it moves to rule H)
// =====================================================================

/// The number a slot's sequence takes next: one more, wrapping, and 0
/// skipped. 0 is the number of a slot that has never held a frame
/// (the region is zeroed), so a reader that starts at 0 takes nothing
/// from it. Every writer of `server_seq` and `sidecar_seq`, in every
/// language, moves it this way (packages/vectors/shm_layout.json:
/// sequence), and every reader asks only whether it is a number it has
/// not taken (`sequence_new`), never whether it is greater: a slot
/// sees 2^32 frames in about 50 days at 1,000 a second, and an order
/// compare stops it there for good.
pub fn sequence_next(sequence: u32) u32 {
    const next = sequence +% 1;
    const result = if (next == 0) 1 else next;
    assert(result != 0);
    assert(result != sequence);
    return result;
}

/// Whether a reader that last took `seen` has a frame to look at:
/// a number that is not 0 and not the one it took. Equality only
/// (`sequence_next`).
pub fn sequence_new(sequence: u32, seen: u32) bool {
    return sequence != 0 and sequence != seen;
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

test "assert_slot_header_layout accepts a SlotHeader with no state byte" {
    // worker_dispatch shape: 6 u32s, 8 bytes unused, the owner, padding.
    const PadOnly = extern struct {
        server_seq: u32,
        sidecar_seq: u32,
        request_len: u32,
        response_len: u32,
        request_crc: u32,
        response_crc: u32,
        _reserved: [8]u8,
        owner: u64,
        _pad: [24]u8,
    };
    comptime assert_slot_header_layout(PadOnly);
}

test "sequence_next wraps past the most and skips 0" {
    try std.testing.expectEqual(@as(u32, 1), sequence_next(0));
    try std.testing.expectEqual(@as(u32, 2), sequence_next(1));
    const most = std.math.maxInt(u32);
    try std.testing.expectEqual(most, sequence_next(most - 1));
    try std.testing.expectEqual(@as(u32, 1), sequence_next(most));
}

test "sequence_new is equality, not order" {
    // A slot never written: nothing to take.
    try std.testing.expect(!sequence_new(0, 0));
    // The number taken last: nothing new.
    try std.testing.expect(!sequence_new(7, 7));
    try std.testing.expect(sequence_new(8, 7));
    // Across the wrap: smaller, and new.
    const most = std.math.maxInt(u32);
    try std.testing.expect(sequence_new(sequence_next(most), most));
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

    // The request region: rule H.
    try writer.writeAll("  \"request_region\": {\n");
    try writer.writeAll("    \"description\": \"Rule H, the hand-off. Either the server or " ++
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
            "Worker region only: g + k once the request area holds the reply to QUERY k. " ++
                "0 in the request region.",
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
            "Worker region only: g + k once the answer area holds QUERY k. " ++
                "0 in the request region.",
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
        "rather than reach limit. No value of a word means two things in one region, and " ++
        "words are compared only for equality.\" }}\n", .{
        assignment_first,
        assignment_step,
        assignment_limit,
    });
    try writer.writeAll("  },\n");

    // The worker region: the sequence numbers.
    try writer.writeAll("  \"slot_header\": {\n");
    try writer.writeAll("    \"description\": \"The worker region's slot header (sequence " ++
        "numbers, until it moves to rule H). slot_pair: 64 + frame_max + frame_max; region: " ++
        "64 + slot_count * (64 + frame_max * 2).\",\n");
    try writer.print("    \"size\": {d},\n    \"fields\": {{\n", .{@sizeOf(SequenceSlotHeader)});
    try layout_fields(writer, SequenceSlotHeader, .{
        .server_seq = "Server moves it to its next number (see sequence) after writing a " ++
            "frame to the request area.",
        .sidecar_seq = "The process writes the server_seq of the frame it answers.",
        .request_len = "Byte length of the frame in the request area.",
        .response_len = "Byte length of the frame in the response area.",
        .request_crc = "CRC32 of (request_len as LE bytes ++ request payload).",
        .response_crc = "CRC32 of (response_len as LE bytes ++ response payload).",
        .owner = "The worker process the run is for: the id it sent in READY. 0 for none. " ++
            "Written by the server only, before server_seq.",
    }, "      ");
    try writer.writeAll("    }\n  },\n");
    try writer.writeAll("  \"crc_convention\": {\n    \"description\": \"CRC32 is computed " ++
        "over: u32 LE payload_len bytes ++ payload bytes\",\n    \"example\": \"For a " ++
        "11-byte payload: crc32([0x0B, 0x00, 0x00, 0x00] ++ payload[0..11])\"\n  },\n");
    try writer.writeAll("  \"sequence\": {\n    \"next\": \"Worker region. One more, " ++
        "wrapping past 2^32 - 1, and 0 skipped: 0xFFFFFFFF -> 1. 0 is a slot that has never " ++
        "held a frame.\",\n    \"new\": \"A reader takes a frame when the number is not 0 " ++
        "and differs from the one it took last. Equality only: an order compare stops a slot " ++
        "at the wrap.\",\n");
    const most = std.math.maxInt(u32);
    try writer.print("    \"examples\": " ++
        "[[0, {d}], [1, {d}], [{d}, {d}], [{d}, {d}]]\n  }}\n}}\n", .{
        sequence_next(0),
        sequence_next(1),
        most - 1,
        sequence_next(most - 1),
        most,
        sequence_next(most),
    });
}

test "shm_layout.json is generated from these declarations" {
    var buf: [16 * 1024]u8 = undefined;
    var stream = std.io.fixedBufferStream(&buf);
    try layout_json(stream.writer());
    const vectors = @import("vectors.zig");
    try vectors.check("packages/vectors/shm_layout.json", .text, stream.getWritten());
}
