//! Shared memory layout primitives — the wire format common to every
//! SHM transport (shm_bus for sidecar CALL/RESULT, worker_dispatch for
//! background workers).
//!
//! **One source of truth, referenced by name.** Both transports declare
//! their own SlotHeader (they diverge on the trailing byte: shm_bus
//! carries an explicit slot_state enum, worker_dispatch does not), but
//! the shared leading 24 bytes, the RegionHeader, and the CRC convention
//! live here. A header-offset bug once had to be fixed twice — see
//! commit 7fe537e — which is what this module exists to prevent.
//!
//! Pair-assert via `assert_slot_header_layout(T)`: each transport's
//! SlotHeader calls it in a comptime block, which proves the common
//! fields are at the canonical offsets. Both slot headers are declared
//! here (`RequestSlotHeader`, `SequenceSlotHeader`), and the
//! cross-language contract, packages/vectors/shm_layout.json, is written
//! from these declarations by a test (`shm_layout.json is generated`),
//! which fails when the committed file differs.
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

/// Assert that a transport-specific SlotHeader places the shared leading
/// fields at the canonical offsets. Every SlotHeader calls this in a
/// comptime block — if the layout drifts, the build fails.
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
/// (u64, little-endian, as the header's other fields): 0 for none. In
/// both regions. Written by the server only, with the CALL and before
/// `server_seq`, and set back to 0 when the server is done with the
/// CALL. A process runs the CALL of a slot that names it, and no
/// other: so each CALL is run by one process however many there are,
/// and a process that starts later runs nothing that was not given to
/// it.
pub const slot_owner_offset = 32;

/// The request region's slot lifecycle byte (`RequestSlotHeader.slot_state`).
/// The state is the source of truth for where the slot is in the
/// CALL/RESULT cycle. Sequence numbers are for ordering and wake
/// detection; state is for safety invariants.
pub const RequestSlotState = enum(u8) {
    /// No active request. Safe to write a new CALL.
    free = 0,
    /// Server wrote CALL + CRC, bumped server_seq. Sidecar can read.
    call_written = 1,
    /// Sidecar wrote RESULT + CRC, bumped sidecar_seq. Server can read.
    result_written = 2,
};

/// The request region's slot header (`shm_bus.zig`).
pub const RequestSlotHeader = extern struct {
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
    slot_state: RequestSlotState = .free,
    _reserved: [7]u8 = [_]u8{0} ** 7,
    /// The sidecar process the CALL in this slot is for: the id
    /// it gave in READY. 0: there is no CALL to run here.
    /// Written by the server only (`slot_owner_offset`).
    /// Read by no one in the server: the header is memory a
    /// sidecar can write.
    owner: u64 = 0,
    _pad: [24]u8 = [_]u8{0} ** 24,

    comptime {
        assert_slot_header_layout(RequestSlotHeader);
        assert(@offsetOf(RequestSlotHeader, "slot_state") == 24);
    }
};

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

test "assert_slot_header_layout accepts a canonical SlotHeader" {
    // Transport-shaped: 6 u32s, the state byte, the owner, padding.
    const Canonical = extern struct {
        server_seq: u32,
        sidecar_seq: u32,
        request_len: u32,
        response_len: u32,
        request_crc: u32,
        response_crc: u32,
        slot_state: u8,
        _reserved: [7]u8,
        owner: u64,
        _pad: [24]u8,
    };
    comptime assert_slot_header_layout(Canonical);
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

/// The JSON type of a header field, from its Zig type: little-endian
/// integers, the state byte, and none for reserved bytes.
fn layout_type(comptime T: type) ?[]const u8 {
    return switch (T) {
        u16 => "u16 LE",
        u32 => "u32 LE",
        u64 => "u64 LE",
        RequestSlotState => "u8",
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
/// The request region's header is described; the worker region's is
/// the same but for its state byte, which it keeps reserved.
fn layout_json(writer: anytype) !void {
    try writer.writeAll("{\n  \"description\": \"SHM region memory layout, written from " ++
        "src/framework/shm_layout.zig: offsets for cross-language implementation\",\n");
    try writer.print("  \"region_header\": {{\n    \"size\": {d},\n    \"fields\": {{\n", .{
        @sizeOf(RegionHeader),
    });
    try layout_fields(writer, RegionHeader, .{
        .slot_count = "Number of slot pairs in region.",
        .frame_max = "Maximum frame payload size (bytes).",
    }, "      ");
    try writer.writeAll("    }\n  },\n");

    try writer.print("  \"slot_header\": {{\n    \"size\": {d},\n    \"fields\": {{\n", .{
        @sizeOf(RequestSlotHeader),
    });
    try layout_fields(writer, RequestSlotHeader, .{
        .server_seq = "Server moves it to its next number (see sequence) after writing CALL " ++
            "to request area.",
        .sidecar_seq = "Request region: the sidecar moves it to its next number (see " ++
            "sequence) after writing RESULT to response area. Worker region: the process " ++
            "writes the server_seq of the frame it answers.",
        .request_len = "Byte length of CALL frame in request area.",
        .response_len = "Byte length of RESULT frame in response area.",
        .request_crc = "CRC32 of (request_len as LE bytes ++ request payload).",
        .response_crc = "CRC32 of (response_len as LE bytes ++ response payload).",
        .slot_state = "Request region only (the worker region reserves this byte). Explicit " ++
            "lifecycle state: 0=free, 1=call_written, 2=result_written. Written by both " ++
            "server and sidecar at state transitions.",
        .owner = "The sidecar process the CALL is for: the id it sent in READY. 0 for none. " ++
            "In both regions. Written by the server only, before server_seq, and set to 0 " ++
            "when the server is done with the CALL. A process runs only the CALL of a slot " ++
            "that names it.",
    }, "      ");
    try writer.writeAll("    }\n  },\n");

    const header_size = @sizeOf(RequestSlotHeader);
    const region_header_size = @sizeOf(RegionHeader);
    try writer.print("  \"slot_pair\": {{\n    \"description\": \"slot_header + request_area + " ++
        "response_area\",\n    \"size_formula\": \"{d} + frame_max + frame_max\",\n" ++
        "    \"request_area_offset\": {d},\n    \"response_area_offset\": \"{d} + frame_max\"\n" ++
        "  }},\n", .{ header_size, header_size, header_size });
    try writer.print("  \"region\": {{\n    \"description\": \"region_header + slot_pairs\",\n" ++
        "    \"total_size_formula\": \"{d} + slot_count * ({d} + frame_max * 2)\",\n" ++
        "    \"first_slot_offset\": {d},\n" ++
        "    \"slot_n_offset_formula\": \"{d} + n * ({d} + frame_max * 2)\"\n  }},\n", .{
        region_header_size, header_size, region_header_size,
        region_header_size, header_size,
    });
    try writer.writeAll("  \"crc_convention\": {\n    \"description\": \"CRC32 is computed " ++
        "over: u32 LE payload_len bytes ++ payload bytes\",\n    \"example\": \"For a " ++
        "11-byte payload: crc32([0x0B, 0x00, 0x00, 0x00] ++ payload[0..11])\"\n  },\n");
    try writer.writeAll("  \"coordination\": {\n    \"server_to_sidecar\": \"Server writes " ++
        "request area + request_len + request_crc + slot_state + owner, then moves server_seq " ++
        "to its next number with release ordering. Sidecar busy-polls server_seq.\",\n" ++
        "    \"sidecar_to_server\": \"Sidecar writes response area + response_len + " ++
        "response_crc + slot_state, then moves sidecar_seq to its next number with release " ++
        "ordering. Server busy-polls sidecar_seq.\"\n  },\n");
    try writer.writeAll("  \"sequence\": {\n    \"next\": \"One more, wrapping past " ++
        "2^32 - 1, and 0 skipped: 0xFFFFFFFF -> 1. 0 is a slot that has never held a " ++
        "frame.\",\n    \"new\": \"A reader takes a frame when the number is not 0 and " ++
        "differs from the one it took last. Equality only: an order compare stops a slot " ++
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
