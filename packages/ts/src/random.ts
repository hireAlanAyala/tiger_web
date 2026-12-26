// The randomness a handler is given: `ctx.random` (`req.random` in
// route). Values are drawn by name from the
// operation's seed, which every CALL of the operation carries
// (answer.ts, operationContextRead). The derivation is the framework's,
// specified in src/framework/handler_random.zig and
// docs/internal/decision-handler-random.md; this file implements it and
// passes the vectors that file writes (packages/vectors/random_vectors.json).
//
//   block(kind, name, counter) = HMAC-SHA256(key = seed,
//       message = [kind] ++ u16_be(len(name)) ++ name ++ u32_be(counter))
//
//   id(name)       kind 1: 16 bytes of block(1, name, 0) as 32 hex digits
//                  (counter 1, 2, 3 if they are all zero: the zero id)
//   bytes(name, n) kind 2: the first n bytes of block(2, name, 0) ++ ...
//   int(name, n)   kind 3: 8 bytes of block(3, name, 0), big-endian, mod n
//
// No state is kept between calls: the same call gives the same value in
// every phase of one operation. One object serves every operation: the
// sidecar copies each CALL's seed into it before any phase runs
// (`seedSet`), as it reuses the handler contexts. A call allocates what
// `createHmac` and its digest do, and for `bytes` the array it returns;
// nothing else.

import { limitError } from "./failure.js";
import { createHmac } from "node:crypto";
import type { Random } from "./types.js";

/** The bytes of an operation's seed. */
export const random_seed_size = 32;
/** The longest name, in bytes of UTF-8 (handler_random.zig, `name_max`). */
export const random_name_max = 64;
/** The most bytes one `bytes` call gives (`bytes_max`). */
export const random_bytes_max = 256;
/** The largest `n` of `int` (`int_bound_max`): 2^32. */
export const random_int_bound_max = 2 ** 32;

/** The kind byte of each block (handler_random.zig, `Kind`). */
const kindId = 1;
const kindBytes = 2;
const kindInt = 3;

/** Counters `id` tries for a nonzero id: four zero ids in a row do not
 *  happen (2^-512), and a loop needs a bound. */
const idCountersMax = 4;

const blockSize = 32;
const hexDigits: string[] = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

/** An operation's randomness, bound to the seed last given it. */
export class HandlerRandom implements Random {
  private readonly seed = Buffer.alloc(random_seed_size);
  // [kind:1][name_len:2 BE], and [counter:4 BE]: written per call.
  private readonly head = Buffer.alloc(3);
  private readonly counter = Buffer.alloc(4);

  /** Bind to an operation's seed: 32 bytes, copied. */
  seedSet(seed: Uint8Array): void {
    if (seed.length !== random_seed_size) {
      throw new Error(`a seed is ${random_seed_size} bytes, not ${seed.length}`);
    }
    this.seed.set(seed);
  }

  id(name: string): string {
    const length = nameCheck("id", name);
    for (let counter = 0; counter < idCountersMax; counter++) {
      const block = this.block(kindId, name, length, counter);
      let id = "";
      let zero = true;
      for (let i = 0; i < 16; i++) {
        if (block[i] !== 0) zero = false;
        id += hexDigits[block[i]];
      }
      if (!zero) return id;
    }
    throw new Error(`ctx.random.id("${name}"): ${idCountersMax} zero ids in a row`);
  }

  int(name: string, n: number): number {
    const length = nameCheck("int", name);
    if (!Number.isInteger(n) || n < 1 || n > random_int_bound_max) {
      throw limitError(new Error(
        `ctx.random.int("${name}", ${n}): n is a whole number from 1 to 2^32 ` +
        `(${random_int_bound_max}, random_int_bound_max)`));
    }
    const block = this.block(kindInt, name, length, 0);
    // 64 bits mod n: the bias is below 2^-32 (handler_random.zig, `int`).
    return Number(block.readBigUInt64BE(0) % BigInt(n));
  }

  bytes(name: string, n: number): Uint8Array {
    const length = nameCheck("bytes", name);
    if (!Number.isInteger(n) || n < 1 || n > random_bytes_max) {
      throw limitError(new Error(
        `ctx.random.bytes("${name}", ${n}): n is a whole number from 1 to ${random_bytes_max} ` +
        "(random_bytes_max)"));
    }
    const out = new Uint8Array(n);
    for (let counter = 0, filled = 0; filled < n; counter++) {
      const block = this.block(kindBytes, name, length, counter);
      const take = Math.min(blockSize, n - filled);
      out.set(block.subarray(0, take), filled);
      filled += take;
    }
    return out;
  }

  private block(kind: number, name: string, length: number, counter: number): Buffer {
    this.head[0] = kind;
    this.head.writeUInt16BE(length, 1);
    this.counter.writeUInt32BE(counter, 0);
    return createHmac("sha256", this.seed)
      .update(this.head).update(name, "utf8").update(this.counter).digest();
  }
}

/** A name is a string of 1 to `random_name_max` bytes of UTF-8, well
 *  formed (no lone surrogate, which UTF-8 cannot carry). Returns its
 *  length in bytes; throws, naming the limit, otherwise. */
function nameCheck(what: string, name: unknown): number {
  if (typeof name !== "string") {
    throw new Error(`ctx.random.${what}: the name is a string, not ${typeof name}`);
  }
  // `isWellFormed` is Node 20's (ES2024); the build's lib is ES2022.
  if (!(name as unknown as { isWellFormed(): boolean }).isWellFormed()) {
    throw new Error(`ctx.random.${what}("${name}"): the name has a lone surrogate`);
  }
  const length = Buffer.byteLength(name, "utf8");
  if (length < 1 || length > random_name_max) {
    throw limitError(new Error(
      `ctx.random.${what}("${name}"): a name is 1 to ${random_name_max} bytes of UTF-8 ` +
      `(random_name_max), not ${length}`));
  }
  return length;
}
