// AUTO-GENERATED from packages/vectors/ — do not edit.
// Regenerate: npx tsx packages/ts/src/gen/generate_protocol.ts
//
// Source of truth: primitives.json, shm_layout.json, crc_vectors.json
// Any mismatch between this file and the vectors is a bug.

import { crc32 } from "node:zlib";

// === Type Tags ===
export const TypeTag = {
  integer: 1,
  float: 2,
  text: 3,
  blob: 4,
  null: 5,
} as const;

export const CallTag = {
  call: 16,
  result: 17,
  query: 18,
  query_result: 19,
  ready: 32,
} as const;

export const ResultFlag = {
  success: 0,
  failure: 1,
  route_declined: 2,
  rerouted: 3,
} as const;

export const QueryMode = {
  query: 0,
  query_all: 1,
} as const;

export const WorkerEnded = {
  threw: 1,
  no_answer: 2,
  operation_failed: 3,
} as const;

export const ProcessRole = {
  requests: 1,
  worker: 2,
} as const;

export const ItemKind = {
  html: 1,
  js: 2,
  signals: 3,
  append: 4,
  prepend: 5,
  before: 6,
  after: 7,
  remove: 8,
} as const;

// === Protocol Constants ===
export const frame_max = 262144;
export const columns_max = 32;
export const column_name_max = 128;
export const cell_value_max = 65535;
export const sql_max = 4096;
export const writes_max = 21;
export const protocol_version = 24;
export const ready_frame_size = 48;
export const dispatches_per_handle_max = 4;
export const submitted_dispatches_max = 1;
export const worker_name_max = 64;
export const worker_args_max = 4096;
export const worker_result_max = 4096;
export const worker_queries_max = 64;
export const failure_text_max = 1024;
export const queries_max = 16;
export const declarations_max = 131072;
export const body_max_default = 4096;
export const page_max = 130320;
export const operation_context_size = 92;
export const worker_processes_max = 16;
export const worker_failure_body_max = 8616;
export const items_max = 16;
export const json_depth_max = 16;
export const selector_max = 256;
export const response_large_max = 131072;

// === SHM Region Header (64 bytes) ===
export const RegionHeader = {
  size: 64,
  slot_count: { offset: 0, size: 2 },
  frame_max: { offset: 4, size: 4 },
} as const;

// === SHM Slot Header, the worker region (64 bytes) ===
export const SlotHeader = {
  size: 64,
  server_seq: { offset: 0, size: 4 },
  sidecar_seq: { offset: 4, size: 4 },
  request_len: { offset: 8, size: 4 },
  response_len: { offset: 12, size: 4 },
  request_crc: { offset: 16, size: 4 },
  response_crc: { offset: 20, size: 4 },
  owner: { offset: 32, size: 8 },
} as const;

// === SHM Request Region (rule H: 65536-byte blocks) ===
export const RequestRegion = {
  blockSize: 65536,
  regionHeaderSize: 65536,
  slotHeaderSize: 65536,
  requestAreaOffset: 65536,
  assignment: 0,
  owner: 8,
  cancel: 16,
  reply: 24,
  done: 32,
  turn: 40,
  requestLen: 48,
  requestCrc: 52,
  responseLen: 56,
  responseCrc: 60,
  assignmentFirst: 128n,
  assignmentStep: 128n,
} as const;

// === Frame Builders ===

// Pre-allocated encoder — never allocate in the hot path.
const _encoder = new TextEncoder();

/** Build a CALL frame: [tag:0x10][request_id: u64 BE][name_len: u16 BE][name][args] */
export function buildCallFrame(buf: Uint8Array, requestId: bigint, name: string, args: Uint8Array): number {
  const nameBytes = _encoder.encode(name);
  const needed = 11 + nameBytes.length + args.length;
  if (needed > buf.length) throw new RangeError(`CALL frame (${needed}B) exceeds buffer (${buf.length}B)`);
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let pos = 0;
  buf[pos] = CallTag.call; pos += 1;
  dv.setBigUint64(pos, requestId, false); pos += 8;
  dv.setUint16(pos, nameBytes.length, false); pos += 2;
  buf.set(nameBytes, pos); pos += nameBytes.length;
  buf.set(args, pos); pos += args.length;
  return pos;
}

/** Build a RESULT frame: [tag:0x11][request_id: u64 BE][flag: u8][payload] */
export function buildResultFrame(buf: Uint8Array, requestId: bigint, flag: number, payload: Uint8Array): number {
  const needed = 10 + payload.length;
  if (needed > buf.length) throw new RangeError(`RESULT frame (${needed}B) exceeds buffer (${buf.length}B)`);
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let pos = 0;
  buf[pos] = CallTag.result; pos += 1;
  dv.setBigUint64(pos, requestId, false); pos += 8;
  buf[pos] = flag; pos += 1;
  buf.set(payload, pos); pos += payload.length;
  return pos;
}

/** Build a READY frame: [tag:0x20][version: u16 BE][registry_checksum: u32 BE][process: u64 BE]
 *  [handlers_fingerprint: u128 BE][build_digest: u128 BE][role: u8] */
export function buildReadyFrame(
  buf: Uint8Array, registryChecksumValue: number, processId: bigint, handlersFingerprint: bigint,
  buildDigest: bigint, role: (typeof ProcessRole)[keyof typeof ProcessRole],
): number {
  if (buf.length < ready_frame_size) {
    throw new RangeError(`READY frame requires ${ready_frame_size} bytes`);
  }
  if ((registryChecksumValue >>> 0) !== registryChecksumValue) {
    throw new RangeError(`READY registry checksum must be a u32, got ${registryChecksumValue}`);
  }
  // The process's own id: the server names it in the work it gives
  // this process. 0 is no process.
  if (processId <= 0n || processId > 0xffff_ffff_ffff_ffffn) {
    throw new RangeError(`READY process id must be a non-zero u64, got ${processId}`);
  }
  // The hash of the code this process answers with (fingerprint.ts),
  // which the server copies into each record of a CALL it answers. 0
  // says unknown, which this SDK never is.
  if (handlersFingerprint <= 0n || handlersFingerprint >= 1n << 128n) {
    throw new RangeError(`READY handlers fingerprint must be a non-zero u128, got ${handlersFingerprint}`);
  }
  // The build this process's table was generated in (the generated
  // module's buildDigest): the server refuses another build's.
  if (typeof buildDigest !== "bigint" || buildDigest < 0n || buildDigest >= 1n << 128n) {
    throw new RangeError(`READY build digest must be a u128, got ${buildDigest}`);
  }
  // What the process runs (ProcessRole): the server refuses any other
  // byte.
  if (role !== ProcessRole.requests && role !== ProcessRole.worker) {
    throw new RangeError(`READY role must be a ProcessRole, got ${role}`);
  }
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let pos = 0;
  buf[pos] = CallTag.ready; pos += 1;
  dv.setUint16(pos, protocol_version, false); pos += 2;
  dv.setUint32(pos, registryChecksumValue, false); pos += 4;
  dv.setBigUint64(pos, processId, false); pos += 8;
  dv.setBigUint64(pos, handlersFingerprint >> 64n, false); pos += 8;
  dv.setBigUint64(pos, handlersFingerprint & 0xffff_ffff_ffff_ffffn, false); pos += 8;
  dv.setBigUint64(pos, buildDigest >> 64n, false); pos += 8;
  dv.setBigUint64(pos, buildDigest & 0xffff_ffff_ffff_ffffn, false); pos += 8;
  buf[pos] = role; pos += 1;
  return pos;
}

/**
 * Checksum of an operation registry (name → u16 value), sent in READY.
 * The server refuses a sidecar whose registry differs from the one it
 * was compiled with, because operations cross the wire as bare numbers.
 *
 * Canonical form, matching protocol.zig registry_checksum: CRC32 over
 * [value: u16 BE][name_len: u8][name] per operation, in ascending value
 * order. Throws on a registry the server could not have: these are
 * build errors, not something to send and be refused for.
 */
export function registryChecksum(operationValues: Record<string, number>): number {
  const entries = Object.entries(operationValues).sort((a, b) => a[1] - b[1]);
  if (entries.length === 0) throw new RangeError("operation registry is empty");
  const parts: Uint8Array[] = [];
  let valuePrevious = -1;
  for (const [name, value] of entries) {
    if (!Number.isInteger(value) || value < 0 || value > 65535) {
      throw new RangeError(`operation '${name}' has value ${value}, not a u16`);
    }
    if (value === valuePrevious) {
      throw new RangeError(`operation value ${value} is assigned twice`);
    }
    valuePrevious = value;
    const nameBytes = _encoder.encode(name);
    if (nameBytes.length === 0 || nameBytes.length > 255) {
      throw new RangeError(`operation name '${name}' must be 1..255 bytes`);
    }
    parts.push(Uint8Array.of(value >>> 8, value & 0xff, nameBytes.length), nameBytes);
  }
  return crc32(Buffer.concat(parts)) >>> 0;
}

// === Frame Parsers ===

export interface ParsedCall { requestId: bigint; name: string; args: Uint8Array; }

/** Parse a CALL frame. Returns null if invalid. */
export function parseCallFrame(data: Uint8Array): ParsedCall | null {
  if (data.length < 11) return null;
  if (data[0] !== CallTag.call) return null;
  const dv = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const requestId = dv.getBigUint64(1, false);
  const nameLen = dv.getUint16(9, false);
  if (11 + nameLen > data.length) return null;
  const name = new TextDecoder().decode(data.subarray(11, 11 + nameLen));
  const args = data.subarray(11 + nameLen);
  return { requestId, name, args };
}

export interface ParsedResult { requestId: bigint; flag: number; payload: Uint8Array; }

/** Parse a RESULT frame. Returns null if invalid. */
export function parseResultFrame(data: Uint8Array): ParsedResult | null {
  if (data.length < 10) return null;
  if (data[0] !== CallTag.result) return null;
  const dv = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const requestId = dv.getBigUint64(1, false);
  const flag = data[9];
  const payload = data.subarray(10);
  return { requestId, flag, payload };
}

// === CRC Convention ===
// CRC32-ISO-HDLC (IEEE polynomial 0xEDB88320).
// Computed over: u32le(payload_len) ++ payload_bytes.
// Use: import { crc32 } from "node:zlib";
//      const lenBuf = Buffer.alloc(4); lenBuf.writeUInt32LE(payload.length);
//      const crc = crc32(Buffer.concat([lenBuf, payload]));
