// What a parameter is on the wire, value by value.
//
// One encoder (writeParams, serde.ts) writes the parameters of a
// handler's writes, of its prefetch and of a worker's queries. These
// are its bytes, and where it refuses.
//
// Run: npx tsx packages/ts/test/serde_params_test.ts

import { writeParams, writeText16 } from "../src/serde.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed++;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** The bytes writeParams writes for `params`, and nothing after them. */
function written(params: unknown[], size = 256): string {
  const bytes = new Uint8Array(size).fill(0xee);
  const length = writeParams(new DataView(bytes.buffer), 0, params);
  for (let i = length; i < size; i++) {
    if (bytes[i] !== 0xee) throw new Error(`wrote past its length at ${i}`);
  }
  return hex(bytes.subarray(0, length));
}

function throws(run: () => void): string {
  try {
    run();
  } catch (e: any) {
    return `${e.constructor.name}: ${e.message}`;
  }
  return "";
}

// Tags: 01 integer, 02 float, 03 text, 04 blob, 05 null.
check("null", written([null]) === "05");
check("undefined is null", written([undefined]) === "05");
check("an integer is 8 bytes, little-endian", written([258]) === "01" + "0201000000000000");
check("a negative integer", written([-1]) === "01" + "ffffffffffffffff");
check("an integer past 32 bits", written([2 ** 40]) === "01" + "0000000000010000");
check("a boolean is the integer 1 or 0",
  written([true, false]) === "01" + "0100000000000000" + "01" + "0000000000000000");
check("a bigint", written([-2n]) === "01" + "feffffffffffffff");
check("a fraction is a float, not cut to a whole number",
  written([2.5]) === "02" + "0000000000000440");
check("text is its length (u16 BE) and its bytes", written(["abc"]) === "03" + "0003" + "616263");
check("empty text", written([""]) === "03" + "0000");
check("text is counted in bytes, not characters",
  written(["é€😀"]) === "03" + "0009" + "c3a9" + "e282ac" + "f09f9880");
check("a blob", written([new Uint8Array([9, 8])]) === "04" + "0002" + "0908");
check("parameters follow one another",
  written([1, "a", null]) === "01" + "0100000000000000" + "03" + "0001" + "61" + "05");

// --- Written where it is told to, and no earlier.
{
  const bytes = new Uint8Array(32).fill(0xee);
  const view = new DataView(bytes.buffer, 4, 24);
  const length = writeParams(view, 2, ["hi"]);
  check("at an offset, in a view that begins inside its buffer",
    length === 5 && hex(bytes.subarray(0, 12)) === "eeeeeeeeeeee" + "03" + "0002" + "6869" + "ee");
}

// --- Where it refuses.
{
  const most = "a".repeat(0xffff);
  const bytes = new Uint8Array(0x10010);
  const length = writeParams(new DataView(bytes.buffer), 0, [most]);
  check("text of 65535 bytes is written whole",
    length === 3 + 0xffff && bytes[1] === 0xff && bytes[2] === 0xff && bytes[3 + 0xfffe] === 0x61);

  const over = throws(() => writeParams(new DataView(bytes.buffer), 0, [most + "a"]));
  check("text of 65536 bytes is refused", over.includes("exceeds u16 max length"), over);

  // 21846 characters of three bytes each: under the limit counted in
  // characters, over it counted in bytes.
  const wide = throws(() => writeParams(new DataView(bytes.buffer), 0, ["€".repeat(21846)]));
  check("and so is text that is too long only in bytes",
    wide.includes("exceeds u16 max length"), wide);

  const small = new DataView(new ArrayBuffer(8));
  const full = throws(() => writeParams(small, 0, ["abcdef"]));
  check("text that does not fit the buffer is refused, not cut",
    full.startsWith("RangeError"), full);
  const exact = new Uint8Array(8);
  check("text that fits it exactly is written",
    writeParams(new DataView(exact.buffer), 0, ["abcde"]) === 8 && exact[7] === 0x65);

  const object = throws(() => writeParams(new DataView(bytes.buffer), 0, [{ a: 1 }]));
  check("a value SQL has no type for is refused", object.includes("unsupported param type"), object);
}

// --- Text with its length, as a status and a statement's SQL are
// written: the same bytes as a text parameter's, without the tag.
{
  const bytes = new Uint8Array(64).fill(0xee);
  const view = new DataView(bytes.buffer);
  const end = writeText16(view, 10, "ok", "status");
  check("a status: its length (u16 BE), its bytes, and its end",
    end === 14 && hex(bytes.subarray(8, 16)) === "eeee" + "0002" + "6f6b" + "eeee");

  const sql = "UPDATE t SET name = 'é' WHERE id = ?1";
  const sqlEnd = writeText16(view, 0, sql, "write SQL");
  const expected = new TextEncoder().encode(sql);
  check("SQL: counted in bytes, written whole, nothing after it",
    sqlEnd === 2 + expected.length && bytes[0] === 0 && bytes[1] === expected.length &&
    hex(bytes.subarray(2, sqlEnd)) === hex(expected) && bytes[sqlEnd] === 0xee);

  check("empty text is a length of 0",
    writeText16(view, 20, "", "status") === 22 && bytes[20] === 0 && bytes[21] === 0);

  const big = new DataView(new ArrayBuffer(0x10010));
  const long = throws(() => writeText16(big, 0, "a".repeat(0x10000), "write SQL"));
  check("65536 bytes are refused, and the error says of what",
    long === "Error: write SQL exceeds u16 max length: 65536", long);
  const full = throws(() => writeText16(new DataView(new ArrayBuffer(6)), 0, "abcde", "status"));
  check("text that does not fit the buffer is refused, not cut",
    full === "RangeError: status does not fit the buffer", full);
  const none = throws(() => writeText16(new DataView(new ArrayBuffer(4)), 3, "", "status"));
  check("as is one with no room for its length", none.startsWith("RangeError"), none);
}

if (failed > 0) {
  console.error(`\n${failed} parameter test(s) failed.`);
  process.exit(1);
}
console.log("\nAll parameter tests passed.");
