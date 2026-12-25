#!/usr/bin/env -S npx tsx
// Protocol codegen — generates TypeScript constants and types from
// the committed protocol vectors (primitives.json, shm_layout.json).
//
// The vectors are the source of truth. This script reads them and
// produces protocol_generated.ts with all constants, enums, offsets,
// and frame builder/parser functions.
//
// Run: npx tsx packages/ts/src/gen/generate_protocol.ts
// Output: packages/ts/src/protocol_generated.ts
//
// When to re-run: after any change to packages/vectors/*.json.
// CI asserts the generated output matches committed — same governance
// as the binary vectors themselves.

import { readFileSync, writeFileSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const vectorsDir = resolve(__dirname, "../../../vectors");
const outputPath = resolve(__dirname, "../protocol_generated.ts");

// Read vector sources.
const primitives = JSON.parse(readFileSync(resolve(vectorsDir, "primitives.json"), "utf-8"));
const shmLayout = JSON.parse(readFileSync(resolve(vectorsDir, "shm_layout.json"), "utf-8"));

let out = `// AUTO-GENERATED from packages/vectors/ — do not edit.
// Regenerate: npx tsx packages/ts/src/gen/generate_protocol.ts
//
// Source of truth: primitives.json, shm_layout.json, crc_vectors.json
// Any mismatch between this file and the vectors is a bug.

import { crc32 } from "node:zlib";

`;

// --- Enums ---
out += `// === Type Tags ===\n`;
out += `export const TypeTag = {\n`;
for (const [name, value] of Object.entries(primitives.type_tags)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;

out += `export const CallTag = {\n`;
for (const [name, value] of Object.entries(primitives.call_tags)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;

out += `export const ResultFlag = {\n`;
for (const [name, value] of Object.entries(primitives.result_flags)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;

out += `export const QueryMode = {\n`;
for (const [name, value] of Object.entries(primitives.query_modes)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;

// How a worker's run failed, by the name its failure operation is
// given (\`ended\`), and the byte of a process's role in READY.
out += `export const WorkerEnded = {\n`;
for (const [name, value] of Object.entries(primitives.worker_ended)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;

out += `export const ProcessRole = {\n`;
for (const [name, value] of Object.entries(primitives.process_roles)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;

// The kind of an item of a render's list (protocol 19).
out += `export const ItemKind = {\n`;
for (const [name, value] of Object.entries(primitives.item_kinds)) {
  out += `  ${name}: ${value},\n`;
}
out += `} as const;\n\n`;


// --- Constants ---
out += `// === Protocol Constants ===\n`;
for (const [name, value] of Object.entries(primitives.constants)) {
  out += `export const ${name} = ${value};\n`;
}
out += `\n`;

// --- SHM Layout Offsets ---
out += `// === SHM Region Header (${shmLayout.region_header.size} bytes) ===\n`;
out += `export const RegionHeader = {\n`;
out += `  size: ${shmLayout.region_header.size},\n`;
for (const [name, field] of Object.entries(shmLayout.region_header.fields) as [string, any][]) {
  if (name.startsWith("_")) continue;
  out += `  ${name}: { offset: ${field.offset}, size: ${field.size} },\n`;
}
out += `} as const;\n\n`;

out += `// === SHM Slot Header, the worker region (${shmLayout.slot_header.size} bytes) ===\n`;
out += `export const SlotHeader = {\n`;
out += `  size: ${shmLayout.slot_header.size},\n`;
for (const [name, field] of Object.entries(shmLayout.slot_header.fields) as [string, any][]) {
  if (name.startsWith("_")) continue;
  out += `  ${name}: { offset: ${field.offset}, size: ${field.size} },\n`;
}
out += `} as const;\n\n`;

// The request region: rule H, the hand-off (shm_layout.json,
// request_region). What the native poll is given and compares with its
// own (shm_handoff.h, `handoff_layout_check`).
{
  const region = shmLayout.request_region;
  const fields = region.slot_header.fields;
  const camel = (name: string) => name.replace(/_([a-z])/g, (_m, c: string) => c.toUpperCase());
  out += `// === SHM Request Region (rule H: ${region.block_size}-byte blocks) ===\n`;
  out += `export const RequestRegion = {\n`;
  out += `  blockSize: ${region.block_size},\n`;
  out += `  regionHeaderSize: ${region.region_header_size},\n`;
  out += `  slotHeaderSize: ${region.slot_header.size},\n`;
  out += `  requestAreaOffset: ${region.request_area_offset},\n`;
  for (const [name, field] of Object.entries(fields) as [string, any][]) {
    out += `  ${camel(name)}: ${field.offset},\n`;
  }
  out += `  assignmentFirst: ${region.assignment.first}n,\n`;
  out += `  assignmentStep: ${region.assignment.step}n,\n`;
  out += `} as const;\n\n`;
}

// --- Frame Builders ---
out += `// === Frame Builders ===\n\n`;
out += `// Pre-allocated encoder — never allocate in the hot path.\n`;
out += `const _encoder = new TextEncoder();\n\n`;

out += `/** Build a CALL frame: [tag:0x10][request_id: u64 BE][name_len: u16 BE][name][args] */
export function buildCallFrame(buf: Uint8Array, requestId: bigint, name: string, args: Uint8Array): number {
  const nameBytes = _encoder.encode(name);
  const needed = 11 + nameBytes.length + args.length;
  if (needed > buf.length) throw new RangeError(\`CALL frame (\${needed}B) exceeds buffer (\${buf.length}B)\`);
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let pos = 0;
  buf[pos] = CallTag.call; pos += 1;
  dv.setBigUint64(pos, requestId, false); pos += 8;
  dv.setUint16(pos, nameBytes.length, false); pos += 2;
  buf.set(nameBytes, pos); pos += nameBytes.length;
  buf.set(args, pos); pos += args.length;
  return pos;
}

`;

out += `/** Build a RESULT frame: [tag:0x11][request_id: u64 BE][flag: u8][payload] */
export function buildResultFrame(buf: Uint8Array, requestId: bigint, flag: number, payload: Uint8Array): number {
  const needed = 10 + payload.length;
  if (needed > buf.length) throw new RangeError(\`RESULT frame (\${needed}B) exceeds buffer (\${buf.length}B)\`);
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let pos = 0;
  buf[pos] = CallTag.result; pos += 1;
  dv.setBigUint64(pos, requestId, false); pos += 8;
  buf[pos] = flag; pos += 1;
  buf.set(payload, pos); pos += payload.length;
  return pos;
}

`;

out += `/** Build a READY frame: [tag:0x20][version: u16 BE][registry_checksum: u32 BE][process: u64 BE]
 *  [handlers_fingerprint: u128 BE][build_digest: u128 BE][role: u8] */
export function buildReadyFrame(
  buf: Uint8Array, registryChecksumValue: number, processId: bigint, handlersFingerprint: bigint,
  buildDigest: bigint, role: (typeof ProcessRole)[keyof typeof ProcessRole],
): number {
  if (buf.length < ready_frame_size) {
    throw new RangeError(\`READY frame requires \${ready_frame_size} bytes\`);
  }
  if ((registryChecksumValue >>> 0) !== registryChecksumValue) {
    throw new RangeError(\`READY registry checksum must be a u32, got \${registryChecksumValue}\`);
  }
  // The process's own id: the server names it in the work it gives
  // this process. 0 is no process.
  if (processId <= 0n || processId > 0xffff_ffff_ffff_ffffn) {
    throw new RangeError(\`READY process id must be a non-zero u64, got \${processId}\`);
  }
  // The hash of the code this process answers with (fingerprint.ts),
  // which the server copies into each record of a CALL it answers. 0
  // says unknown, which this SDK never is.
  if (handlersFingerprint <= 0n || handlersFingerprint >= 1n << 128n) {
    throw new RangeError(\`READY handlers fingerprint must be a non-zero u128, got \${handlersFingerprint}\`);
  }
  // The build this process's table was generated in (the generated
  // module's buildDigest): the server refuses another build's.
  if (typeof buildDigest !== "bigint" || buildDigest < 0n || buildDigest >= 1n << 128n) {
    throw new RangeError(\`READY build digest must be a u128, got \${buildDigest}\`);
  }
  // What the process runs (ProcessRole): the server refuses any other
  // byte.
  if (role !== ProcessRole.requests && role !== ProcessRole.worker) {
    throw new RangeError(\`READY role must be a ProcessRole, got \${role}\`);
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
      throw new RangeError(\`operation '\${name}' has value \${value}, not a u16\`);
    }
    if (value === valuePrevious) {
      throw new RangeError(\`operation value \${value} is assigned twice\`);
    }
    valuePrevious = value;
    const nameBytes = _encoder.encode(name);
    if (nameBytes.length === 0 || nameBytes.length > 255) {
      throw new RangeError(\`operation name '\${name}' must be 1..255 bytes\`);
    }
    parts.push(Uint8Array.of(value >>> 8, value & 0xff, nameBytes.length), nameBytes);
  }
  return crc32(Buffer.concat(parts)) >>> 0;
}

`;

// --- Frame Parsers ---
out += `// === Frame Parsers ===\n\n`;

out += `export interface ParsedCall { requestId: bigint; name: string; args: Uint8Array; }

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

`;

out += `export interface ParsedResult { requestId: bigint; flag: number; payload: Uint8Array; }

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

`;

out += `// === CRC Convention ===\n`;
out += `// CRC32-ISO-HDLC (IEEE polynomial 0xEDB88320).\n`;
out += `// Computed over: u32le(payload_len) ++ payload_bytes.\n`;
out += `// Use: import { crc32 } from "node:zlib";\n`;
out += `//      const lenBuf = Buffer.alloc(4); lenBuf.writeUInt32LE(payload.length);\n`;
out += `//      const crc = crc32(Buffer.concat([lenBuf, payload]));\n`;

writeFileSync(outputPath, out);
console.log(`Generated: ${outputPath} (${out.length} bytes)`);
