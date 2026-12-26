// What a parameter is on the wire, value by value.
//
// One encoder (writeParams, serde.ts) writes the parameters of a
// handler's writes, of its prefetch and of a worker's queries. These
// are its bytes, and where it refuses.
//
// Run: npx tsx packages/ts/test/serde_params_test.ts

import { readFileSync } from "node:fs";
import { writeParams, writeText16, readRowSet, cell_value_max } from "../src/serde.ts";
import { statementRefusal } from "../src/answer.ts";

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
  check("text of 65536 bytes is refused, naming its size and the limit",
    over === "Error: text param is 65536 bytes; the most is 65535", over);

  // 21846 characters of three bytes each: under the limit counted in
  // characters, over it counted in bytes.
  const wide = throws(() => writeParams(new DataView(bytes.buffer), 0, ["€".repeat(21846)]));
  check("and so is text that is too long only in bytes",
    wide === "Error: text param is 65538 bytes; the most is 65535", wide);

  const blobOver = throws(() => writeParams(new DataView(bytes.buffer), 0,
    [new Uint8Array(0x10000)]));
  check("a blob of 65536 bytes is refused",
    blobOver === "Error: blob param is 65536 bytes; the most is 65535", blobOver);

  const small = new DataView(new ArrayBuffer(8));
  const full = throws(() => writeParams(small, 0, ["abcdef"]));
  check("text that does not fit the buffer is refused, not cut",
    full.startsWith("RangeError"), full);
  const exact = new Uint8Array(8);
  check("text that fits it exactly is written",
    writeParams(new DataView(exact.buffer), 0, ["abcde"]) === 8 && exact[7] === 0x65);

  const object = throws(() => writeParams(new DataView(bytes.buffer), 0, [{ a: 1 }]));
  check("a value SQL has no type for is refused", object === "Error: a parameter is an object, " +
    "and SQL takes null, a number, a string, a boolean, a bigint or a Uint8Array", object);
  // What would be stored as NULL, and nobody told: refused, and nothing
  // written for it.
  for (const [value, what] of [[undefined, "is undefined"], [NaN, "is NaN"]] as const) {
    const said = throws(() => written([value]));
    check(`${String(value)} is refused, not written as NULL`,
      said.startsWith(`Error: a parameter ${what}`), said);
  }
  check("an infinity is a float: SQLite stores it and gives it back",
    written([Infinity, -Infinity]) === "02" + "000000000000f07f" + "02" + "000000000000f0ff");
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
    long === "Error: write SQL is 65536 bytes; the most is 65535", long);
  const full = throws(() => writeText16(new DataView(new ArrayBuffer(6)), 0, "abcde", "status"));
  check("text that does not fit the buffer is refused, not cut",
    full === "RangeError: status does not fit the buffer", full);
  const none = throws(() => writeText16(new DataView(new ArrayBuffer(4)), 3, "", "status"));
  check("as is one with no room for its length", none.startsWith("RangeError"), none);
}

// --- One limit for a value, read or written: `cell_value_max`.
{
  check("the limit of a value is the length's own", cell_value_max === 0xffff);

  // A row set of one column and one row whose value is at the limit,
  // as the server writes it: [cols][name_len]["v"][rows][tag][len][bytes].
  for (const [tag, kind] of [[0x03, "text"], [0x04, "blob"]] as const) {
    const bytes = new Uint8Array(2 + 2 + 1 + 4 + 1 + 2 + cell_value_max);
    const view = new DataView(bytes.buffer);
    view.setUint16(0, 1, false);
    view.setUint16(2, 1, false);
    bytes[4] = 0x76;
    view.setUint32(5, 1, false);
    bytes[9] = tag;
    view.setUint16(10, cell_value_max, false);
    bytes.fill(0x61, 12);
    const { result, offset } = readRowSet(view, 0);
    const value = result.rows[0].v as string | Uint8Array;
    check(`a ${kind} value of 65535 bytes is read whole`,
      offset === bytes.length && value.length === cell_value_max);
  }

  // Refused at the call that made the statement, naming the parameter,
  // its size and the limit; at the limit, taken.
  const most = "a".repeat(cell_value_max);
  check("a text parameter of 65535 bytes is taken",
    statementRefusal("SELECT ?1", [most]) === null);
  // Each a limit (class `limit`, failure.ts), named.
  const text = statementRefusal("UPDATE t SET a = ?1 WHERE id = ?2", [1, most + "a"]);
  check("a text parameter of 65536 bytes is refused at the call, a limit",
    text?.text === "parameter 2 is text of 65536 bytes; the most is 65535 (cell_value_max)" &&
      text.limit, JSON.stringify(text));
  const blob = statementRefusal("SELECT ?1", [new Uint8Array(cell_value_max + 1)]);
  check("a blob parameter of 65536 bytes is refused at the call, a limit",
    blob?.text === "parameter 1 is a blob of 65536 bytes; the most is 65535 (cell_value_max)" &&
      blob.limit, JSON.stringify(blob));
  const wide = statementRefusal("SELECT ?1", ["€".repeat(21846)]);
  check("text is counted in bytes at the call too",
    wide?.text === "parameter 1 is text of 65538 bytes; the most is 65535 (cell_value_max)",
    JSON.stringify(wide));

  // A value SQL cannot be given: its place, what it is, what to write,
  // and the statement, on one line and cut.
  const sql = "INSERT INTO items (id, price)\n  VALUES (?1, ?2)";
  const shown = "The SQL: INSERT INTO items (id, price) VALUES (?1, ?2)";
  const refusals: Array<[string, unknown, string]> = [
    ["undefined", undefined,
      "?2 is undefined, as a misspelt name is; write null if empty is meant. "],
    ["NaN", NaN,
      "?2 is NaN, which SQLite would store as NULL; write null if empty is meant. "],
    ["an object", { a: 1 }, "?2 is an object, and SQL takes null, a number, a string, a " +
      "boolean, a bigint or a Uint8Array. "],
    ["an array", [1], "?2 is an array, and SQL takes "],
    ["a function", () => 1, "?2 is a function, and SQL takes "],
    ["a symbol", Symbol("s"), "?2 is a symbol, and SQL takes "],
  ];
  for (const [what, value, said] of refusals) {
    const refused = statementRefusal(sql, ["a", value]);
    const refusal = String(refused?.text);
    // Not a limit: a throw (class `threw`).
    check(`${what} is refused at the call, with its place and the SQL`,
      refusal.startsWith(said) && refusal.endsWith(shown) && refused?.limit === false, refusal);
  }
  const long = String(statementRefusal("SELECT " + "x".repeat(4000), [undefined])?.text);
  check("a long statement is cut in the error", long.length < 320 && long.endsWith("x..."), long);
  for (const value of [null, 0, -0, 1.5, "", false, 1n, Infinity, new Uint8Array(0)]) {
    check(`${typeof value} ${String(value)} is taken`, statementRefusal(sql, ["a", value]) === null);
  }
}

// --- param_vectors.json (src/framework/prefetch_params.zig): each value's
// bytes, the bytes a one-trip prefetch's server binds from each source
// (the SDK's own parameters must be these, or the CALL takes two trips),
// and a list as one parameter, its JSON text.
{
  type Typed = null | { integer: string } | { float_bits: string } | { text: string } |
    { blob: string } | { boolean: boolean };
  /** The value as a handler gives it: an integer a number holds exactly
   *  is a number, any other a bigint; a float whose value is a whole
   *  number has no form of its own here (a number is written as an
   *  integer when it is one), so it is not given. */
  function given(value: Typed): { value: unknown } | null {
    if (value === null) return { value: null };
    if ("integer" in value) {
      const n = BigInt(value.integer);
      return { value: n >= -(2n ** 53n) && n <= 2n ** 53n ? Number(n) : n };
    }
    if ("float_bits" in value) {
      const float = Buffer.from(value.float_bits, "hex").readDoubleBE(0);
      return Number.isInteger(float) ? null : { value: float };
    }
    if ("text" in value) return { value: value.text };
    if ("blob" in value) return { value: new Uint8Array(Buffer.from(value.blob, "hex")) };
    return { value: value.boolean };
  }
  const vectors = JSON.parse(readFileSync(
    new URL("../../vectors/param_vectors.json", import.meta.url), "utf-8"));
  let rows = 0;
  for (const row of [...vectors.values, ...vectors.sources]) {
    const value = given(row.value);
    if (value === null) continue;
    check(`vector: ${row.name}`, written([value.value], 4096) === row.hex, written([value.value], 4096));
    rows += 1;
  }
  for (const row of vectors.lists) {
    // The list a handler holds, as JSON.stringify writes it, is the
    // vectors' text: then SQLite reads its elements as they say.
    const text = JSON.stringify(JSON.parse(row.json));
    if (text === row.json) check(`list vector: ${row.name}`, written([text], 4096) === row.hex);
    rows += 1;
  }
  check("every vector row read", rows >= 30, String(rows));
}

if (failed > 0) {
  console.error(`\n${failed} parameter test(s) failed.`);
  process.exit(1);
}
console.log("\nAll parameter tests passed.");
