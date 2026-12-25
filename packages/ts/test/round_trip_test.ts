// Round-trip test — validates generated protocol code against committed vectors.
//
// 1. Build frames with generated builders → parse back → assert equality
// 2. Parse committed vectors/frames.bin with generated parsers → assert values
// 3. Verify constants match primitives.json
//
// Run: npx tsx packages/ts/test/round_trip_test.ts

import { readFileSync } from "node:fs";
import { HEADER_OFFSETS, sequenceNext } from "../src/shm_layout.ts";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import {
  TypeTag, CallTag, ResultFlag, QueryMode,
  frame_max, columns_max, column_name_max, cell_value_max, sql_max, writes_max,
  RegionHeader, SlotHeader, RequestRegion,
  protocol_version, ready_frame_size, ProcessRole,
  buildCallFrame, buildResultFrame, buildReadyFrame, registryChecksum,
  parseCallFrame, parseResultFrame,
} from "../src/protocol_generated.ts";

const __dirname = dirname(fileURLToPath(import.meta.url));
const vectorsDir = resolve(__dirname, "../../vectors");

function assert(condition: boolean, msg: string) {
  if (!condition) { console.error(`FAIL: ${msg}`); process.exit(1); }
}

let passed = 0;

// === 1. Constants match primitives.json ===
{
  const primitives = JSON.parse(readFileSync(resolve(vectorsDir, "primitives.json"), "utf-8"));

  assert(TypeTag.integer === primitives.type_tags.integer, "TypeTag.integer");
  assert(TypeTag.float === primitives.type_tags.float, "TypeTag.float");
  assert(TypeTag.text === primitives.type_tags.text, "TypeTag.text");
  assert(TypeTag.blob === primitives.type_tags.blob, "TypeTag.blob");
  assert(TypeTag.null === primitives.type_tags.null, "TypeTag.null");

  assert(CallTag.call === primitives.call_tags.call, "CallTag.call");
  assert(CallTag.result === primitives.call_tags.result, "CallTag.result");
  assert(CallTag.query === primitives.call_tags.query, "CallTag.query");
  assert(CallTag.query_result === primitives.call_tags.query_result, "CallTag.query_result");
  assert(CallTag.ready === primitives.call_tags.ready, "CallTag.ready");

  assert(frame_max === primitives.constants.frame_max, "frame_max");
  assert(columns_max === primitives.constants.columns_max, "columns_max");
  assert(column_name_max === primitives.constants.column_name_max, "column_name_max");
  assert(cell_value_max === primitives.constants.cell_value_max, "cell_value_max");
  assert(sql_max === primitives.constants.sql_max, "sql_max");
  assert(writes_max === primitives.constants.writes_max, "writes_max");

  passed++;
  console.log("  Constants match primitives.json: OK");
}

// === 2. SHM layout offsets match shm_layout.json ===
{
  const layout = JSON.parse(readFileSync(resolve(vectorsDir, "shm_layout.json"), "utf-8"));

  assert(RegionHeader.size === layout.region_header.size, "RegionHeader.size");
  assert(RegionHeader.slot_count.offset === layout.region_header.fields.slot_count.offset, "slot_count offset");
  assert(RegionHeader.frame_max.offset === layout.region_header.fields.frame_max.offset, "frame_max offset");

  assert(SlotHeader.size === layout.slot_header.size, "SlotHeader.size");
  assert(SlotHeader.server_seq.offset === layout.slot_header.fields.server_seq.offset, "server_seq offset");
  assert(SlotHeader.sidecar_seq.offset === layout.slot_header.fields.sidecar_seq.offset, "sidecar_seq offset");
  assert(SlotHeader.request_len.offset === layout.slot_header.fields.request_len.offset, "request_len offset");
  assert(SlotHeader.response_len.offset === layout.slot_header.fields.response_len.offset, "response_len offset");
  assert(SlotHeader.request_crc.offset === layout.slot_header.fields.request_crc.offset, "request_crc offset");
  assert(SlotHeader.response_crc.offset === layout.slot_header.fields.response_crc.offset, "response_crc offset");
  assert(SlotHeader.owner.offset === layout.slot_header.fields.owner.offset, "owner offset");
  assert(HEADER_OFFSETS.OWNER === layout.slot_header.fields.owner.offset, "HEADER_OFFSETS.OWNER");

  // The request region, rule H: the generated constants are the file's.
  const request = layout.request_region;
  assert(RequestRegion.blockSize === request.block_size, "RequestRegion.blockSize");
  assert(RequestRegion.regionHeaderSize === request.region_header_size, "regionHeaderSize");
  assert(RequestRegion.requestAreaOffset === request.request_area_offset, "requestAreaOffset");
  for (const [name, field] of Object.entries(request.slot_header.fields) as [string, any][]) {
    const camel = name.replace(/_([a-z])/g, (_m, c: string) => c.toUpperCase());
    assert((RequestRegion as any)[camel] === field.offset, `RequestRegion.${camel}`);
  }
  assert(RequestRegion.assignmentFirst === BigInt(request.assignment.first), "assignmentFirst");
  assert(RequestRegion.assignmentStep === BigInt(request.assignment.step), "assignmentStep");

  for (const [sequence, next] of layout.sequence.examples as [number, number][]) {
    assert(sequenceNext(sequence) === next, `sequenceNext(${sequence})`);
  }

  passed++;
  console.log("  SHM layout matches shm_layout.json: OK");
}

// === 3. Round-trip: build CALL → parse → assert ===
{
  const buf = new Uint8Array(256);
  const args = new TextEncoder().encode("test_args");
  const len = buildCallFrame(buf, 42n, "handle_render", args);

  const parsed = parseCallFrame(buf.subarray(0, len));
  assert(parsed !== null, "CALL round-trip parse");
  assert(parsed!.requestId === 42n, "CALL requestId");
  assert(parsed!.name === "handle_render", "CALL name");
  assert(new TextDecoder().decode(parsed!.args) === "test_args", "CALL args");

  passed++;
  console.log("  CALL frame round-trip: OK");
}

// === 4. Round-trip: build RESULT → parse → assert ===
{
  const buf = new Uint8Array(256);
  const payload = new TextEncoder().encode("ok_data");
  const len = buildResultFrame(buf, 99n, ResultFlag.success, payload);

  const parsed = parseResultFrame(buf.subarray(0, len));
  assert(parsed !== null, "RESULT round-trip parse");
  assert(parsed!.requestId === 99n, "RESULT requestId");
  assert(parsed!.flag === ResultFlag.success, "RESULT flag");
  assert(new TextDecoder().decode(parsed!.payload) === "ok_data", "RESULT payload");

  passed++;
  console.log("  RESULT frame round-trip: OK");
}

// === 5. Round-trip: build READY → verify bytes ===
{
  const primitives = JSON.parse(readFileSync(resolve(vectorsDir, "primitives.json"), "utf-8"));
  assert(protocol_version === primitives.constants.protocol_version, "protocol_version");
  assert(ready_frame_size === primitives.constants.ready_frame_size, "ready_frame_size");

  const buf = new Uint8Array(48);
  const fingerprint = 0x1112131415161718_191a1b1c1d1e1f20n;
  const digest = 0x2122232425262728_292a2b2c2d2e2f30n;
  const len = buildReadyFrame(
    buf, 0xDEADBEEF, 0x0102030405060708n, fingerprint, digest, ProcessRole.worker);
  assert(len === ready_frame_size, "READY frame length");
  assert(len === 48, "READY is 48 bytes: the 47 of protocol 15, then the role");
  assert(buf[0] === CallTag.ready, "READY tag");
  const dv = new DataView(buf.buffer);
  assert(dv.getUint16(1, false) === protocol_version, "READY version");
  // READY's process is the id the supervisor started it with since
  // protocol 22; 23 added the placement and remove items; 24 is rule H
  // in the request region's header.
  assert(protocol_version === 24, "protocol 24: READY is protocol 22's");
  assert(dv.getUint32(3, false) === 0xDEADBEEF, "READY registry checksum");
  assert(dv.getBigUint64(7, false) === 0x0102030405060708n, "READY process id");
  // The fingerprint, big-endian, as protocol.zig's test builds it.
  assert(buf[15] === 0x11 && buf[30] === 0x20, "READY handlers fingerprint bytes");
  assert((dv.getBigUint64(15, false) << 64n | dv.getBigUint64(23, false)) === fingerprint,
    "READY handlers fingerprint");
  // The build's digest, big-endian, after the fingerprint, as
  // protocol.zig's test builds it.
  assert(buf[31] === 0x21 && buf[46] === 0x30, "READY build digest bytes");
  assert((dv.getBigUint64(31, false) << 64n | dv.getBigUint64(39, false)) === digest,
    "READY build digest");
  // The role, last: what the server may give the process.
  assert(buf[47] === 2 && ProcessRole.worker === 2, "READY role: worker is 2");
  buildReadyFrame(buf, 1, 1n, 1n, 1n, ProcessRole.requests);
  assert(buf[47] === 1 && ProcessRole.requests === 1, "READY role: requests is 1");
  const refuses = (build: () => number) => {
    try { build(); } catch { return true; }
    return false;
  };
  assert(refuses(() => buildReadyFrame(buf, 1, 0n, 1n, 1n, ProcessRole.requests)),
    "READY refuses the process id 0");
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 0n, 1n, ProcessRole.requests)),
    "READY refuses the fingerprint 0: the SDK always knows its code");
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 1n << 128n, 1n, ProcessRole.requests)),
    "READY refuses a fingerprint past 128 bits");
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 1n, -1n, ProcessRole.requests)),
    "READY refuses a negative build digest");
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 1n, 1n << 128n, ProcessRole.requests)),
    "READY refuses a build digest past 128 bits");
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 1n, 1 as unknown as bigint,
    ProcessRole.requests)), "READY refuses a build digest that is a number, not a bigint");
  // A role is one of the two: the server refuses any other READY.
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 1n, 1n, 0 as never)),
    "READY refuses the role 0");
  assert(refuses(() => buildReadyFrame(buf, 1, 1n, 1n, 1n, 3 as never)),
    "READY refuses the role 3");
  // 0 is no sentinel: a digest is any 128 bits.
  assert(buildReadyFrame(buf, 1, 1n, 1n, 0n, ProcessRole.requests) === ready_frame_size,
    "READY takes the digest 0");
  assert(buf.subarray(31, 47).every((byte) => byte === 0), "READY build digest 0 bytes");

  passed++;
  console.log("  READY frame build: OK");
}

// === 5b. Registry checksum: cross-language vector ===
// registry_checksum.json is written by a protocol.zig test from the
// Operation enum compiled into the server, with the value the server
// expects in READY. The sidecar's own function must reproduce it.
{
  const vector = JSON.parse(readFileSync(resolve(vectorsDir, "registry_checksum.json"), "utf-8"));
  assert(vector.entries.length > 0, "registry vector has entries");
  const fromVector: Record<string, number> = {};
  for (const entry of vector.entries) fromVector[entry.name] = entry.value;
  const actual = registryChecksum(fromVector);
  assert(actual === vector.checksum,
    `registry checksum: TS 0x${actual.toString(16)} != Zig ${vector.checksum_hex}`);

  // Order of keys must not matter: the canonical order is by value.
  const reversed: Record<string, number> = {};
  for (const entry of [...vector.entries].reverse()) reversed[entry.name] = entry.value;
  assert(registryChecksum(reversed) === vector.checksum, "registry checksum ignores key order");

  // Pair check on the real file: the registry the native build and the
  // ecommerce example are generated from hashes to the server's value.
  const registryPath = resolve(__dirname, "../../../examples/ecommerce-zig/generated/operations.json");
  const registry = JSON.parse(readFileSync(registryPath, "utf-8"));
  assert(registryChecksum(registry) === vector.checksum, "examples/ecommerce-zig/generated/operations.json checksum");

  // Negative space: a renumbered or renamed operation changes the value.
  const first = vector.entries[0];
  const last = vector.entries[vector.entries.length - 1];
  const renumbered = { ...fromVector, [last.name]: last.value + 1 };
  assert(registryChecksum(renumbered) !== vector.checksum, "renumbering changes the checksum");
  const renamed = { ...fromVector };
  delete renamed[first.name];
  renamed[first.name + "x"] = first.value;
  assert(registryChecksum(renamed) !== vector.checksum, "renaming changes the checksum");

  // A registry the server could never have is a build error.
  let threw = false;
  try { registryChecksum({ a: 1, b: 1 }); } catch { threw = true; }
  assert(threw, "duplicate value throws");
  threw = false;
  try { registryChecksum({ a: 65536 }); } catch { threw = true; }
  assert(threw, "value past u16 throws");

  passed++;
  console.log("  Registry checksum vector: OK");
}

// === 6. Parse committed frames.bin with generated parsers ===
{
  const data = readFileSync(resolve(vectorsDir, "frames.bin"));
  const dv = new DataView(data.buffer, data.byteOffset, data.byteLength);

  const frameCount = data[0];
  assert(frameCount === 5, "frames.bin frame count");
  let pos = 1;

  // Frame 0: CALL
  const callLen = dv.getUint32(pos, false); pos += 4;
  const callData = data.subarray(pos, pos + callLen); pos += callLen;
  const call = parseCallFrame(callData);
  assert(call !== null, "frames.bin CALL parse");
  assert(call!.requestId === 1n, "frames.bin CALL requestId");
  assert(call!.name === "prefetch", "frames.bin CALL name");

  // Frame 1: RESULT
  const resultLen = dv.getUint32(pos, false); pos += 4;
  const resultData = data.subarray(pos, pos + resultLen); pos += resultLen;
  const result = parseResultFrame(resultData);
  assert(result !== null, "frames.bin RESULT parse");
  assert(result!.requestId === 1n, "frames.bin RESULT requestId");
  assert(result!.flag === ResultFlag.success, "frames.bin RESULT flag");

  passed++;
  console.log("  Committed frames.bin validated: OK");
}

// === 7. Parser rejects garbage ===
{
  assert(parseCallFrame(new Uint8Array(0)) === null, "empty CALL");
  assert(parseCallFrame(new Uint8Array([0xFF])) === null, "wrong tag CALL");
  // CALL header: tag(1) + request_id(8) + name_len(2) = 11 bytes; name_len 0xFFFF declares 65535 bytes that aren't there.
  assert(parseCallFrame(new Uint8Array([0x10, 0, 0, 0, 0, 0, 0, 0, 1, 0xFF, 0xFF])) === null, "truncated CALL name");
  assert(parseResultFrame(new Uint8Array(0)) === null, "empty RESULT");
  assert(parseResultFrame(new Uint8Array([0xFF])) === null, "wrong tag RESULT");

  passed++;
  console.log("  Parser rejection tests: OK");
}

console.log(`\nAll ${passed} round-trip tests passed.`);
