// worker_result_vectors.json: a worker's RESULT payload, from its flag
// on, as the worker host writes it (worker_host.ts, workerResultEncode)
// and the server reads it (protocol.zig, parse_worker_result). Every
// row the server accepts is written here byte for byte; what it refuses
// and the encoder could be asked for (data of one byte, data or text
// past worker_result_max) the encoder refuses to write.
//
// Run: npx tsx packages/ts/test/worker_result_vectors_test.ts

import { readFileSync } from "node:fs";
import { workerResultEncode, type WorkerResult } from "../src/worker_host.ts";
import { worker_result_max } from "../src/protocol_generated.ts";
import type { FailureClassName } from "../src/failure.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

interface Row {
  name: string;
  hex: string;
  refused?: true;
  result?: {
    kind: "none" | "named" | "failed"; operation?: number; id?: string; data?: string;
    class?: FailureClassName;
  };
}

const rows: Row[] = JSON.parse(readFileSync(
  new URL("../../vectors/worker_result_vectors.json", import.meta.url), "utf-8"));
const encoder = new TextEncoder();

/** An id as the vectors write it, 32 hex characters, as the wire carries
 *  it: 16 bytes little-endian. */
function idBytes(hex: string): Uint8Array {
  const bytes = new Uint8Array(16);
  for (let i = 0; i < 16; i++) bytes[i] = parseInt(hex.substring(30 - 2 * i, 32 - 2 * i), 16);
  return bytes;
}

/** The result a row describes, as the worker host has it. */
function resultOf(row: Row): WorkerResult {
  const result = row.result!;
  switch (result.kind) {
    case "none":
      return { kind: "none" };
    case "named":
      return {
        kind: "named", operation: result.operation!, id: idBytes(result.id!),
        data: encoder.encode(result.data!),
      };
    case "failed":
      return { kind: "failed", failureClass: result.class!, text: encoder.encode(result.data!) };
  }
}

/** The encoding of `result`, as hex; or what the encoder threw. */
function encoded(result: WorkerResult): string {
  const buf = new Uint8Array(1 + 2 + 16 + worker_result_max * 2);
  try {
    return Buffer.from(buf.subarray(0, workerResultEncode(buf, 0, result))).toString("hex");
  } catch (e: any) {
    return `threw: ${e?.message ?? e}`;
  }
}

const accepted = rows.filter((row) => row.refused !== true);
const refused = rows.filter((row) => row.refused === true);
check("the vectors have rows of each kind, and refusals",
  ["none", "named", "failed"].every((kind) => accepted.some((row) => row.result?.kind === kind)) &&
  ["threw", "assertion", "limit", "call_unreadable"].every((name) =>
    accepted.some((row) => row.result?.class === name)) &&
  refused.length > 0, `${accepted.length} accepted, ${refused.length} refused`);
for (const row of accepted) {
  const hex = encoded(resultOf(row));
  check(`${row.name}: written byte for byte`, hex === row.hex,
    `${hex.slice(0, 80)} not ${row.hex.slice(0, 80)}`);
}

// What the server refuses that the encoder could be asked to write.
const id = idBytes("0102030405060708090a0b0c0d0e0f10");
const refusals: Array<[string, WorkerResult]> = [
  ["named with one byte of data", { kind: "named", operation: 1, id, data: encoder.encode("{") }],
  ["named with data over worker_result_max",
    { kind: "named", operation: 7, id, data: new Uint8Array(worker_result_max + 1) }],
  ["named with operation 0, which is none",
    { kind: "named", operation: 0, id, data: encoder.encode("{}") }],
  ["named with an id cut short",
    { kind: "named", operation: 1, id: id.subarray(0, 15), data: encoder.encode("{}") }],
];
for (const [name, result] of refusals) {
  const hex = encoded(result);
  check(`${name}: not written`, hex.startsWith("threw: "), hex.slice(0, 80));
}
for (const name of ["named with one byte of data", "named with data over worker_result_max",
  "failed with text over worker_result_max", "failed with no class"]) {
  check(`the vectors refuse it too: ${name}`, refused.some((row) => row.name === name));
}

// A failure's text past worker_result_max is cut, on a character, where
// the server refuses one over it: what is written is what it accepts.
{
  const long = encoded({ kind: "failed", failureClass: "threw", text: new Uint8Array(
    worker_result_max + 1).fill(0x61) });
  check("a failure's text past worker_result_max is cut to it, after the class",
    long.length === 2 * (2 + worker_result_max) && long.startsWith("0101"), String(long.length));
  // "é" is two bytes: at the cut it is left whole or not at all.
  const text = encoder.encode("a" + "é".repeat(worker_result_max));
  const cut = encoded({ kind: "failed", failureClass: "limit", text });
  check("cut on a character, never inside one", cut.length === 2 * (2 + worker_result_max - 1) &&
    cut.startsWith("0103"), String(cut.length));
}

if (failed > 0) {
  console.error(`worker_result_vectors_test: ${failed} failed`);
  process.exit(1);
}
console.log("worker_result_vectors_test: all passed");
