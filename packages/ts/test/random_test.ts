// The handlers' randomness (src/random.ts) against the vectors the
// framework's own implementation writes (src/framework/handler_random.zig
// writes packages/vectors/random_vectors.json in `zig build unit-test`):
// every id, integer and byte, byte for byte. Then what a call refuses.
//
// Run: npx tsx packages/ts/test/random_test.ts

import { createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  HandlerRandom, random_bytes_max, random_int_bound_max, random_name_max, random_seed_size,
} from "../src/random.ts";

const __dirname = dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(
  readFileSync(resolve(__dirname, "../../vectors/random_vectors.json"), "utf-8"));

let passed = 0;
function assert(condition: boolean, message: string): void {
  if (!condition) { console.error(`FAIL: ${message}`); process.exit(1); }
  passed++;
}
function assertEq(actual: unknown, expected: unknown, message: string): void {
  assert(actual === expected, `${message}: expected ${expected}, got ${actual}`);
}
function throws(f: () => unknown, mentions: string, message: string): void {
  try {
    f();
  } catch (e: any) {
    assert(String(e?.message).includes(mentions), `${message}: "${e?.message}" names ${mentions}`);
    return;
  }
  assert(false, `${message}: did not throw`);
}

const hex = (bytes: Uint8Array) => Buffer.from(bytes).toString("hex");

// --- The limits are the framework's ---------------------------------------
assertEq(random_name_max, vectors.name_max, "name_max");
assertEq(random_bytes_max, vectors.bytes_max, "bytes_max");
assertEq(random_int_bound_max, vectors.int_bound_max, "int_bound_max");

// --- The seed: HMAC(key, label ++ [0] ++ reference LE), as the server takes it
{
  const reference = Buffer.from(vectors.reference, "hex").reverse(); // u128 → 16 bytes LE
  const message = Buffer.concat([Buffer.from(vectors.label, "ascii"), Buffer.of(0), reference]);
  const seed = createHmac("sha256", Buffer.from(vectors.key, "hex")).update(message).digest();
  assertEq(seed.toString("hex"), vectors.seed, "the seed from the key and the reference");
  assertEq(seed.length, random_seed_size, "a seed's size");
}

const random = new HandlerRandom();
random.seedSet(Buffer.from(vectors.seed, "hex"));

// --- The vectors, every one -------------------------------------------------
for (const v of vectors.id) assertEq(random.id(v.name), v.id, `id("${v.name}")`);
for (const v of vectors.int) assertEq(random.int(v.name, v.n), v.value, `int("${v.name}", ${v.n})`);
for (const v of vectors.bytes) {
  const bytes = random.bytes(v.name, v.n);
  assert(bytes instanceof Uint8Array, `bytes("${v.name}", ${v.n}) is a Uint8Array`);
  assertEq(bytes.length, v.n, `bytes("${v.name}", ${v.n}): its length`);
  assertEq(hex(bytes), v.hex, `bytes("${v.name}", ${v.n})`);
}
assert(vectors.id.length >= 6 && vectors.int.length >= 30 && vectors.bytes.length >= 30,
  "the vectors hold every case");

// --- No state between calls; names and kinds apart --------------------------
assertEq(random.id("order"), random.id("order"), "the same call, the same id");
assertEq(random.int("die", 6), random.int("die", 6), "the same call, the same integer");
assertEq(hex(random.bytes("token", 32)), hex(random.bytes("token", 32)), "the same bytes");
assert(random.id("a") !== random.id("b"), "another name, another id");
assert(random.id("x") !== hex(random.bytes("x", 16)), "id and bytes of one name differ");
assertEq(typeof random.int("x", 2), "number", "an integer is a number");

// --- Another seed, other values; the seed is copied ------------------------
{
  const seed = Buffer.from(vectors.seed, "hex");
  const other = new HandlerRandom();
  other.seedSet(seed);
  seed[0] ^= 1;
  assertEq(other.id("order"), random.id("order"), "the seed was copied, not kept");
  other.seedSet(seed);
  assert(other.id("order") !== random.id("order"), "another seed, another id");
}

// --- What a call refuses, naming the limit ---------------------------------
throws(() => random.id(""), "1 to 64 bytes", "an empty name");
throws(() => random.id("n".repeat(65)), "1 to 64 bytes", "a name of 65 bytes");
throws(() => random.id("é".repeat(33)), "not 66", "a name of 33 characters, 66 bytes");
throws(() => random.id(7 as any), "a string", "a name that is not a string");
throws(() => random.id("\ud800"), "lone surrogate", "a name UTF-8 cannot carry");
random.id("n".repeat(64));
random.id("x");
throws(() => random.int("x", 0), "1 to 2^32", "int with n = 0");
throws(() => random.int("x", random_int_bound_max + 1), "1 to 2^32", "int with n = 2^32 + 1");
throws(() => random.int("x", 1.5), "1 to 2^32", "int with n = 1.5");
throws(() => random.int("x", Number.NaN), "1 to 2^32", "int with n = NaN");
throws(() => random.int("x", "6" as any), "1 to 2^32", "int with n a string");
assertEq(random.int("x", 1), 0, "int with n = 1");
throws(() => random.bytes("x", 0), "1 to 256", "bytes with n = 0");
throws(() => random.bytes("x", 257), "1 to 256", "bytes with n = 257");
throws(() => random.bytes("x", 2.5), "1 to 256", "bytes with n = 2.5");
throws(() => random.seedSet(new Uint8Array(31)), "32 bytes", "a seed of 31 bytes");

console.log(`random_test: ${passed} assertions passed`);
