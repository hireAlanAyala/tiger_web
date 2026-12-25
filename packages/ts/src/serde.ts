// Binary row format serde — reads row sets from the framework, writes
// params and text back. One generic reader, one generic writer (the
// statements around them are written by answer.ts).
// No per-type codegen. Must agree exactly with protocol.zig and storage.zig.
// Hand-written SDK. Correctness verified by cross-language tests (serde_test.ts).

// --- Constants and type tags: protocol.zig's, generated from the vectors ---

export { frame_max, columns_max, column_name_max, cell_value_max, TypeTag } from "./protocol_generated.js";
import { columns_max, column_name_max, cell_value_max, TypeTag } from "./protocol_generated.js";
import { checkedMake, checkedPrototype } from "./rows.js";

// --- Row set reader (framework → sidecar) ---

const _decoder = new TextDecoder();

export interface ColumnInfo {
  name: string;
}

export interface RowSet {
  columns: ColumnInfo[];
  rows: Record<string, unknown>[];
}

/**
 * Read a self-describing row set from a binary buffer.
 * Returns the parsed row set and the byte offset after the last row.
 * Reading a column a row does not have throws (rows.ts), and names the
 * row as `what` does: `the row of "order"`.
 *
 * Wire format:
 *   [u16 BE col_count]
 *   [columns: col_count x { u16 BE name_len, name_bytes }]
 *   [u32 BE row_count]
 *   [rows: row_count x { values: col_count x { u8 type_tag, value_bytes } }]
 */
export function readRowSet(
  buf: DataView, offset: number, what = "the row",
): { result: RowSet; offset: number } {
  let pos = offset;

  // Column count — defense-in-depth: framework is trusted but validate anyway.
  const colCount = buf.getUint16(pos, false);
  pos += 2;
  if (colCount > columns_max) throw new Error("column count exceeds max: " + colCount);

  // Column descriptors: a name each. A column has no type: each value
  // carries its own (SQLite's types belong to values).
  const columns: ColumnInfo[] = [];
  for (let i = 0; i < colCount; i++) {
    const nameLen = buf.getUint16(pos, false);
    pos += 2;
    if (nameLen > column_name_max) throw new Error("column name exceeds max: " + nameLen);
    const name = _decoder.decode(new Uint8Array(buf.buffer, buf.byteOffset + pos, nameLen));
    pos += nameLen;
    columns.push({ name });
  }

  // Row count — bounded by remaining buffer size.
  const rowCount = buf.getUint32(pos, false);
  pos += 4;
  // Each value is at least 1 byte: its type tag (all of a NULL).
  // If rowCount * colCount > remaining bytes, the data is truncated/corrupt.
  const remainingBytes = buf.byteLength - pos;
  const minBytesPerRow = colCount > 0 ? colCount : 1;
  if (rowCount > 0 && rowCount * minBytesPerRow > remainingBytes) {
    throw new RangeError(`row_count ${rowCount} exceeds buffer capacity (${remainingBytes} bytes remaining)`);
  }

  // Rows.
  const prototype = checkedPrototype({ what, noun: "column" }, columns.map((col) => col.name));
  const rows: Record<string, unknown>[] = [];
  for (let r = 0; r < rowCount; r++) {
    const row: Record<string, unknown> = {};
    for (const col of columns) {
      let value: unknown;
      [value, pos] = readTypedValue(buf, pos);
      // Set by name, this one would be the row's prototype.
      if (col.name === "__proto__") {
        Object.defineProperty(row, col.name, {
          value, enumerable: true, configurable: true, writable: true,
        });
      }
      else row[col.name] = value;
    }
    checkedMake(row, prototype);
    rows.push(row);
  }

  return { result: { columns, rows }, offset: pos };
}

/**
 * Read a single value from the buffer: its type tag, then the bytes the
 * tag gives it. Returns [value, newOffset].
 */
function readTypedValue(buf: DataView, pos: number): [unknown, number] {
  const typeTag = buf.getUint8(pos);
  pos += 1;
  switch (typeTag) {
    case TypeTag.integer: {
      // i64 little-endian. JS numbers are f64 — safe up to 2^53.
      // For values > 2^53, use BigInt. For now, read as Number.
      const lo = buf.getUint32(pos, true);
      const hi = buf.getInt32(pos + 4, true);
      pos += 8;
      return [hi * 0x100000000 + lo, pos];
    }
    case TypeTag.float: {
      const val = buf.getFloat64(pos, true);
      pos += 8;
      return [val, pos];
    }
    case TypeTag.text: {
      const len = buf.getUint16(pos, false);
      pos += 2;
      if (len > cell_value_max) {
        throw new Error(`a text value of ${len} bytes; the most is ${cell_value_max}`);
      }
      const val = _decoder.decode(new Uint8Array(buf.buffer, buf.byteOffset + pos, len));
      pos += len;
      return [val, pos];
    }
    case TypeTag.blob: {
      const len = buf.getUint16(pos, false);
      pos += 2;
      if (len > cell_value_max) {
        throw new Error(`a blob value of ${len} bytes; the most is ${cell_value_max}`);
      }
      const val = new Uint8Array(buf.buffer, buf.byteOffset + pos, len).slice();
      pos += len;
      return [val, pos];
    }
    case TypeTag.null:
      return [null, pos];
    default:
      throw new Error("unknown type tag: " + typeTag);
  }
}

// --- Param writer (sidecar → framework) ---

const _encoder = new TextEncoder();

/**
 * Write a parameter list into a binary buffer.
 * Returns the number of bytes written.
 *
 * Wire format:
 *   [params: count x { u8 type_tag, typed_value }]
 *
 * The param count is written separately by the caller (it's part of
 * the SQL declaration format, not the param format itself).
 */
export function writeParams(buf: DataView, offset: number, params: unknown[]): number {
  let pos = offset;
  for (const param of params) {
    pos = writeTypedParam(buf, pos, param);
  }
  return pos - offset;
}

/**
 * Write `text` as [length: u16 BE][UTF-8 bytes] at `pos`; returns the
 * position after it. `what` names it in the two errors: longer than
 * 65535 bytes, or more than the buffer has room for. Never cut.
 *
 * Encoded where it goes, behind its length: encoding to an array of
 * its own first costs twenty times as much (0.8 µs a string against
 * 0.04, Node 22). The window ends at the buffer's end or at the
 * longest the text may be, whichever is first, so text that stops
 * short of its own end did not fit one of the two.
 */
export function writeText16(buf: DataView, pos: number, text: string, what: string): number {
  const start = pos + 2;
  const room = Math.min(buf.byteLength - start, 0xFFFF);
  if (room < 0) throw new RangeError(what + ": no room for its length");
  const window = new Uint8Array(buf.buffer, buf.byteOffset + start, room);
  const { read, written } = _encoder.encodeInto(text, window);
  if (read < text.length) {
    if (room < 0xFFFF) throw new RangeError(what + " does not fit the buffer");
    throw new Error(`${what} is ${_encoder.encode(text).length} bytes; the most is 65535`);
  }
  buf.setUint16(pos, written, false);
  return start + written;
}

const I64_MAX = 2n ** 63n - 1n;
const I64_MIN = -(2n ** 63n);

/**
 * Why SQL cannot be given `val` as it is, said after the name of the
 * value ("?2 is undefined; ..."), or null when it can. The one rule of
 * what a developer's value may be, checked at the call that gives it
 * (`statementRefusal`, answer.ts), where the error can point at the
 * line, and again by the writer below.
 *
 * `undefined` is what a misspelt name reads as. Written as NULL it
 * would be stored, and nobody told. NaN is the same loss: SQLite has no
 * NaN and stores NULL for it. The infinities are not lost: SQLite
 * stores them, and gives them back.
 */
export function valueRefusal(val: unknown): string | null {
  switch (typeof val) {
    case "string": case "boolean": case "bigint": return null;
    case "number":
      return Number.isNaN(val)
        ? "is NaN, which SQLite would store as NULL; write null if empty is meant" : null;
    case "undefined":
      return "is undefined, as a misspelt name is; write null if empty is meant";
  }
  if (val === null || val instanceof Uint8Array) return null;
  const what = typeof val === "object" ? (Array.isArray(val) ? "an array" : "an object")
    : `a ${typeof val}`;
  return `is ${what}, and SQL takes null, a number, a string, a boolean, a bigint or a ` +
    `Uint8Array`;
}

/**
 * Write a single typed parameter value.
 * JS type → wire type mapping:
 *   number → integer (if safe integer) or float
 *   string → text (length must fit u16)
 *   boolean → integer (0 or 1)
 *   Uint8Array → blob (length must fit u16)
 *   null → null
 *   bigint → integer (must fit i64)
 * Throws for anything else, undefined and NaN among it (`valueRefusal`).
 */
export function writeTypedParam(buf: DataView, pos: number, val: unknown): number {
  const refusal = valueRefusal(val);
  if (refusal !== null) throw new Error(`a parameter ${refusal}`);

  if (val === null) {
    buf.setUint8(pos, TypeTag.null);
    return pos + 1;
  }

  if (typeof val === "boolean") {
    buf.setUint8(pos, TypeTag.integer);
    pos += 1;
    buf.setInt32(pos, val ? 1 : 0, true);
    buf.setInt32(pos + 4, 0, true);
    return pos + 8;
  }

  if (typeof val === "number") {
    if (Number.isInteger(val) && Math.abs(val) <= Number.MAX_SAFE_INTEGER) {
      buf.setUint8(pos, TypeTag.integer);
      pos += 1;
      const lo = val & 0xFFFFFFFF;
      const hi = Math.floor(val / 0x100000000);
      buf.setUint32(pos, lo >>> 0, true);
      buf.setInt32(pos + 4, hi, true);
      return pos + 8;
    } else {
      buf.setUint8(pos, TypeTag.float);
      pos += 1;
      buf.setFloat64(pos, val, true);
      return pos + 8;
    }
  }

  if (typeof val === "bigint") {
    if (val > I64_MAX || val < I64_MIN) {
      throw new Error("bigint param exceeds i64 range: " + val);
    }
    buf.setUint8(pos, TypeTag.integer);
    pos += 1;
    buf.setBigInt64(pos, val, true);
    return pos + 8;
  }

  if (typeof val === "string") {
    // Its limit, `cell_value_max`, is the length's own (65535): the
    // window `writeText16` encodes into. A shorter one is checked
    // where the statement is made (`statementRefusal`, answer.ts).
    buf.setUint8(pos, TypeTag.text);
    return writeText16(buf, pos + 1, val, "text param");
  }

  if (val instanceof Uint8Array) {
    buf.setUint8(pos, TypeTag.blob);
    pos += 1;
    if (val.length > cell_value_max) {
      throw new Error(`blob param is ${val.length} bytes; the most is ${cell_value_max}`);
    }
    buf.setUint16(pos, val.length, false);
    pos += 2;
    new Uint8Array(buf.buffer, buf.byteOffset + pos, val.length).set(val);
    return pos + val.length;
  }

  throw new Error("unreachable: valueRefusal refused it");
}

// --- Frame IO helpers ---
// Frame format: [payload_len: u32 BE][crc32: u32 LE][payload]
// CRC covers len_bytes(4) ++ payload_bytes.
// Header size: 8 bytes.

export const frame_header_size = 8;

/**
 * Read a frame header (8-byte: len + crc) and return the payload length.
 * Returns -1 if the buffer doesn't have enough bytes for the header.
 * CRC validation is caller's responsibility (use validateFrameCrc).
 */
export function readFrameLength(buf: DataView, offset: number): number {
  if (buf.byteLength - offset < frame_header_size) return -1;
  return buf.getUint32(offset, false);
}

/**
 * Write a frame header (8-byte: len + crc) at the given position.
 * CRC must be computed by the caller covering len(4) ++ payload.
 */
export function writeFrameHeader(buf: DataView, offset: number, payloadLength: number, crc: number): void {
  buf.setUint32(offset, payloadLength, false);    // len: u32 BE
  buf.setUint32(offset + 4, crc, true);           // crc: u32 LE
}
