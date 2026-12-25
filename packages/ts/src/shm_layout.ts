// Shared memory layout primitives — the TS mirror of framework/shm_layout.zig.
//
// One source of truth, referenced by name. Every CALL/RESULT write and
// every CRC check routes through `crcFrame` and `HEADER_OFFSETS` here
// so the Zig↔C↔TS wire contract can only drift in one place.
//
// Pair assertion: `selfTest` runs on module load and recomputes the
// canonical cross-language test vector. If it diverges from the Zig
// or C implementation the process aborts — matches the CRC self-test
// in shm.c (init-time) and worker_dispatch.zig ("CRC32 cross-language
// test vector" test).

import { crc32 } from "node:zlib";

/// Length-prefix CRC convention: CRC32(LE u32 len ++ payload[0..len]).
///
/// A corrupted length produces a CRC mismatch rather than a garbage
/// read. Matches Zig's `framework/shm_layout.zig:crc_frame` and C's
/// `packages/ts/native/shm.c:compute_crc`.
export function crcFrame(len: number, payload: Uint8Array): number {
  if ((len >>> 0) !== len) {
    throw new Error(`crcFrame: len must be a u32, got ${len}`);
  }
  if (payload.length < len) {
    throw new Error(`crcFrame: payload.length=${payload.length} < len=${len}`);
  }
  const lenBuf = Buffer.alloc(4);
  lenBuf.writeUInt32LE(len, 0);
  return crc32(Buffer.concat([lenBuf, payload.subarray(0, len)])) >>> 0;
}

/// Canonical field offsets inside a slot header of the worker region
/// (the sequence numbers; the request region is rule H's,
/// `RequestRegion` in protocol_generated.ts). Mirrors the contract in
/// `packages/vectors/shm_layout.json` (slot_header) and the
/// pair-assertion in `framework/shm_layout.zig:assert_slot_header_layout`.
/**
 * The number a slot's sequence takes next: one more, wrapping past
 * 2^32, and 0 skipped (shm_layout.zig, sequence_next). A reader asks
 * only whether a number differs from the one it took, never whether it
 * is greater, or it stops at the wrap.
 */
export function sequenceNext(sequence: number): number {
  if (!Number.isInteger(sequence) || sequence < 0 || sequence > 0xffff_ffff) {
    throw new Error(`a sequence number of 32 bits, not ${sequence}`);
  }
  const next = (sequence + 1) >>> 0;
  return next === 0 ? 1 : next;
}

export const HEADER_OFFSETS = Object.freeze({
  SERVER_SEQ: 0,
  SIDECAR_SEQ: 4,
  REQUEST_LEN: 8,
  RESPONSE_LEN: 12,
  REQUEST_CRC: 16,
  RESPONSE_CRC: 20,
  OWNER: 32, // u64 LE: the process the slot's run is for, 0 for none.
  SLOT_HEADER_SIZE: 64,
});

/// Region header offsets. 64 bytes of capacity metadata at offset 0
/// of every SHM region (in the request region, padded to a 64 KiB
/// block: `RequestRegion.regionHeaderSize`).
export const REGION_OFFSETS = Object.freeze({
  SLOT_COUNT: 0,      // u16 LE
  FRAME_MAX: 4,       // u32 LE
  REGION_HEADER_SIZE: 64,
});

/// Canonical cross-language CRC test vector: payload "hello" (5 bytes),
/// framed as [0x05, 0x00, 0x00, 0x00, 0x68, 0x65, 0x6c, 0x6c, 0x6f].
/// Expected CRC32 = 0x5CAC007A.
///
/// Identical vector is asserted in:
///   - framework/worker_dispatch.zig : test "CRC32 cross-language test vector"
///   - packages/ts/native/shm.c      : verify_crc_table (init-time)
///
/// If any language's implementation drifts, this three-way check fails.
export const CROSS_LANGUAGE_VECTOR = Object.freeze({
  payload: "hello",
  expectedCrc: 0x5CAC007A,
});

/// Startup pair-assertion. Run once at module load; throws (not silent
/// return) if the CRC doesn't match, since a silent mismatch would
/// drop every SHM frame with no visible error.
function selfTest(): void {
  const payload = new TextEncoder().encode(CROSS_LANGUAGE_VECTOR.payload);
  const actual = crcFrame(payload.length, payload);
  if (actual !== CROSS_LANGUAGE_VECTOR.expectedCrc) {
    throw new Error(
      `shm_layout: CRC self-test failed. Got 0x${actual.toString(16).toUpperCase()}, ` +
      `expected 0x${CROSS_LANGUAGE_VECTOR.expectedCrc.toString(16).toUpperCase()}. ` +
      `node:zlib crc32 has diverged from the Zig/C contract — all SHM frames would fail.`,
    );
  }
}

selfTest();
