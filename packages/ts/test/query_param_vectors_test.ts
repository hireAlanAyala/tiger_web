// A `// query` parameter as the sidecar's `route` is given it, the
// reference for the server's own reading (src/framework/query_string.zig),
// which a one-trip prefetch's parameter is built with.
//
// The sidecar is sent the request target's bytes, decodes them as text
// (`TextDecoder`, as dispatch.ts does: bytes that are not UTF-8 become
// U+FFFD), and `route` gets `URLSearchParams(...).get(name)` of what
// follows the first `?` (runRoute, route_request.ts). This file computes
// that, with the sidecar's own code, for a list of query strings written
// to show each rule (`+`, `%XX`, a `%` that is not an escape, bytes that
// are not UTF-8 after decoding, a repeated name, a name escaped, `?` and
// `#` in the value) and for a seeded random set, and keeps the answers in
// packages/vectors/query_param_vectors.json. The Zig test reads the same
// file and asserts the server reads every one byte for byte, or, where
// the query is not ASCII, says it cannot (the request then takes two
// trips).
//
// Run:            npx tsx packages/ts/test/query_param_vectors_test.ts
// Write vectors:  npx tsx packages/ts/test/query_param_vectors_test.ts --write
// Without --write it fails when the file is not what this code computes.

import { readFileSync, writeFileSync } from "node:fs";
import { queryValues } from "../src/route_request.ts";

const vectorsPath = new URL("../../vectors/query_param_vectors.json", import.meta.url);

interface Vector {
  /** The bytes after the target's first `?`, in hex. */
  query: string;
  name: string;
  /** The query's bytes are ASCII, as HTTP has a request target be: the
   *  server reads only those (src/framework/query_string.zig). */
  ascii: boolean;
  /** What `route` gets, its UTF-8 in hex; null when the name is absent. */
  value: string | null;
}

const hex = (bytes: Uint8Array) => Buffer.from(bytes).toString("hex");
const encoder = new TextEncoder();

function vector(query: Uint8Array, name: string): Vector {
  // As dispatch.ts decodes the route section's path.
  const path = new TextDecoder().decode(Buffer.concat([encoder.encode("/p?"), query]));
  const ascii = query.every((byte) => byte < 0x80);
  const values = queryValues(path, [name]);
  const value = Object.hasOwn(values, name) ? hex(encoder.encode(values[name])) : null;
  return { query: hex(query), name, ascii, value };
}

const written: string[] = [
  "", "q", "q=", "q=a", "q=a%20b", "q=a+b", "q=a%2Bb", "q=%", "q=%2", "q=%zz", "q=%%41",
  "q=%41%42", "q=%c3%a9", "q=%C3%A9", "q=%c3", "q=%c3x", "q=%ff", "q=%ed%a0%80",
  "q=%f0%9f%98%80", "q=%f0%9f%98", "q=%e0%80%80", "q=%f4%90%80%80", "q=%c0%af",
  "q=first&q=second", "x=1&q=2", "&&q=3&&", "q=a=b", "=x&q=y", "%71=escaped",
  "Q=upper", "q+=space", "q%3D=x", "?q=lead", "q=a?b", "q=a#b", "q=café",
  "q=\u{1F600}", "q=%00", "q=a;b", "qq=1", "aq=1&q=2", "q=%2526",
];
const raw: number[][] = [
  [0x71, 0x3d, 0xff], [0x71, 0x3d, 0xc3], [0x71, 0x3d, 0xc3, 0x25, 0x61, 0x39],
  [0x78, 0x3d, 0xff, 0x26, 0x71, 0x3d, 0x31],
];

// A seeded generator (splitmix32 over a 32-bit state), so the file is
// the same on every machine.
let state = 0x9e3779b9;
function next(): number {
  state = (state + 0x9e3779b9) >>> 0;
  let z = state;
  z = Math.imul(z ^ (z >>> 16), 0x85ebca6b) >>> 0;
  z = Math.imul(z ^ (z >>> 13), 0xc2b2ae35) >>> 0;
  return (z ^ (z >>> 16)) >>> 0;
}
// A query of one to four parts, most named q (some with the name
// escaped), each value a run of the pieces each rule turns on; now and
// then a byte that is not ASCII, which the server does not read.
const names = ["q", "q", "q", "x", "%71", "q+", "", "Q"];
const pieces = [
  "%", "%2", "%41", "%c3", "%a9", "%ff", "%e2%82", "%ac", "%f0%9f", "%98%80", "%ed%a0",
  "%80", "%c0", "%f4%90", "+", "a", "b", "?", "#", "=", "x", "%3D", "%26", "%2B", "%25",
  "%00", "&", "",
];
function randomQuery(): Uint8Array {
  const parts: Uint8Array[] = [];
  const partCount = 1 + (next() % 4);
  for (let part = 0; part < partCount; part++) {
    if (part > 0) parts.push(encoder.encode("&"));
    parts.push(encoder.encode(names[next() % names.length]));
    if (next() % 8 === 0) continue;
    parts.push(encoder.encode("="));
    const length = next() % 8;
    for (let i = 0; i < length; i++) {
      if (next() % 32 === 0) {
        parts.push(Uint8Array.of(0x80 + (next() % 0x80)));
      } else {
        parts.push(encoder.encode(pieces[next() % pieces.length]));
      }
    }
  }
  return Buffer.concat(parts);
}

const vectors: Vector[] = [];
for (const query of written) {
  for (const name of ["q", "x"]) vectors.push(vector(encoder.encode(query), name));
}
for (const bytes of raw) vectors.push(vector(Uint8Array.from(bytes), "q"));
for (let i = 0; i < 1000; i++) vectors.push(vector(randomQuery(), "q"));

const text = JSON.stringify({
  _comment: "A `// query` parameter as the sidecar's route gets it (URLSearchParams after " +
    "TextDecoder), written by packages/ts/test/query_param_vectors_test.ts --write; " +
    "src/framework/query_string.zig is tested against every one.",
  vectors,
}, null, 1) + "\n";

if (process.argv.includes("--write")) {
  writeFileSync(vectorsPath, text);
  console.log(`query_param_vectors: wrote ${vectors.length} vectors`);
} else {
  const committed = readFileSync(vectorsPath, "utf-8");
  if (committed !== text) {
    console.error("FAIL: packages/vectors/query_param_vectors.json is not what the sidecar " +
      "computes now: run this file with --write and read the diff");
    process.exit(1);
  }
  console.log(`query_param_vectors: ${vectors.length} vectors, as the sidecar computes them`);
}
