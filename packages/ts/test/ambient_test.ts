// The sources a phase is not given (src/ambient.ts): each one throws
// when a phase reaches it, directly, through a helper, or through a
// reference taken before the phase, and works as before outside one.
// What a phase is given keeps working inside it: a date of a given time,
// `instanceof Date`, the operation's randomness and the HMAC under it.
//
// Run: npx tsx packages/ts/test/ambient_test.ts

import { createRequire } from "node:module";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
// Bound before the wrappers are installed: an ESM named import of a
// builtin is a live binding, and the install updates it.
import { createHmac, randomBytes as randomBytesImportedEarly } from "node:crypto";
import { readFileSync } from "node:fs";
import {
  AmbientError, ambientInstall, ambientInstalled, phaseRun, type Phase,
} from "../src/ambient.ts";
import { HandlerRandom } from "../src/random.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

/** What `fn` threw when run as `phase`, or null when it did not throw. */
function refusedIn(phase: Phase, fn: () => unknown): Error | null {
  try {
    phaseRun(phase, fn);
  } catch (e: any) {
    return e;
  }
  return null;
}

/** Whether `fn` runs outside a phase without throwing. */
function works(fn: () => unknown): boolean {
  try {
    fn();
    return true;
  } catch {
    return false;
  }
}

const OriginalDate = Date;
ambientInstall();
check("installed", ambientInstalled());
const InstalledDate = Date;
ambientInstall();
check("a second install changes nothing", Date === InstalledDate && Date !== OriginalDate);

// Taken after the install, as the sidecar's bin loads handler modules
// after it: a module's `const now = Date.now`.
const capturedNow = Date.now;
const require = createRequire(import.meta.url);
const nodeCrypto = require("node:crypto");

// --- Each source: refused in a phase, the same outside ---------------------
const clock = "reads the machine's clock: use `ctx.now`, the operation's time";
const random = "is not the operation's randomness: use `ctx.random`";
const outside = "reaches outside the server: do it in a [worker]";
const wait = "waits: work that waits belongs in a [worker]";
const sources: Array<[string, () => unknown, string]> = [
  ["`Date.now()`", () => Date.now(), clock],
  ["`new Date()`", () => new Date(), clock],
  ["`Date()`", () => Date(), clock],
  ["`performance.now()`", () => performance.now(), clock],
  ["`process.hrtime()`", () => process.hrtime(), clock],
  ["`process.hrtime.bigint()`", () => process.hrtime.bigint(), clock],
  ["`Math.random()`", () => Math.random(), random],
  ["`crypto.randomUUID()`", () => crypto.randomUUID(), random],
  ["`crypto.getRandomValues()`", () => crypto.getRandomValues(new Uint8Array(4)), random],
  ["`crypto.randomBytes()`", () => nodeCrypto.randomBytes(4), random],
  ["`crypto.randomInt()`", () => nodeCrypto.randomInt(10), random],
  ["`crypto.randomUUID()`", () => nodeCrypto.randomUUID(), random],
  ["`crypto.randomFillSync()`", () => nodeCrypto.randomFillSync(Buffer.alloc(4)), random],
  // node:crypto's own is a getter that calls the Web Crypto's.
  ["`crypto.getRandomValues()`", () => nodeCrypto.getRandomValues(new Uint8Array(4)), random],
  ["`crypto.randomBytes()`", () => randomBytesImportedEarly(4), random],
  ["`setTimeout()`", () => clearTimeout(setTimeout(() => {}, 1)), wait],
  ["`setInterval()`", () => clearInterval(setInterval(() => {}, 1000)), wait],
  ["`setImmediate()`", () => clearImmediate(setImmediate(() => {})), wait],
  ["`queueMicrotask()`", () => queueMicrotask(() => {}), wait],
];
for (const [form, reach, why] of sources) {
  const error = refusedIn("handle", reach);
  check(`${form} is refused in a phase`,
    error instanceof AmbientError && error.message === `uses ${form}, which ${why}`,
    String(error?.message));
  check(`${form} works outside a phase`, works(reach));
}
// `fetch` is not called outside: it would reach for the network. A
// `data:` URL answers without it.
{
  const error = refusedIn("handle", () => fetch("data:,x"));
  check("`fetch()` is refused in a phase", error?.message === `uses \`fetch()\`, which ${outside}`,
    String(error?.message));
  check("`fetch()` works outside a phase", (await (await fetch("data:,x")).text()) === "x");
}

// --- Named in the phase's own words, as the build names them ---------------
check("route: `req.now`", refusedIn("route", () => Date.now())?.message ===
  "uses `Date.now()`, which reads the machine's clock: use `req.now`, the operation's time");
check("prefetch: `msg.random`", refusedIn("prefetch", () => Math.random())?.message ===
  "uses `Math.random()`, which is not the operation's randomness: use `msg.random`");
check("render: `ctx.now`",
  refusedIn("render", () => new Date())?.message?.includes("`ctx.now`") === true);

// --- Through a helper, and through a reference taken before the phase ------
function helperThatReadsTheClock(): number {
  return Date.now();
}
{
  const error = refusedIn("handle", () => helperThatReadsTheClock() + 1);
  check("a helper's `Date.now()` is refused", error instanceof AmbientError);
  // The stack starts at the line that reached it, not in the wrapper.
  const first = String(error?.stack).split("\n")[1] ?? "";
  check("its stack starts in the helper", first.includes("helperThatReadsTheClock"), first);
  check("a reference taken before the phase is refused",
    refusedIn("handle", () => capturedNow()) instanceof AmbientError);
  check("a date's own constructor is refused",
    refusedIn("handle", () => new (new Date(0).constructor as DateConstructor)())
      instanceof AmbientError);
  class Stamp extends Date {}
  check("a subclass of Date is refused with no argument",
    refusedIn("handle", () => new Stamp()) instanceof AmbientError);
  check("a subclass of Date with a time works",
    phaseRun("handle", () => new Stamp(5).getTime()) === 5);
}

// --- Caught by the handler: still refused ----------------------------------
{
  const swallowed = refusedIn("handle", () => {
    try { Math.random(); } catch { /* the handler goes on */ }
    return "ok";
  });
  check("a refusal the handler caught still fails the phase", swallowed instanceof AmbientError,
    String(swallowed));
  const replaced = refusedIn("handle", () => {
    try { Date.now(); } catch { throw new Error("the handler's own"); }
  });
  check("and is thrown in place of the handler's own error", replaced instanceof AmbientError,
    String(replaced));
}

// --- The flag is cleared after a throw, and phases do not nest -------------
{
  refusedIn("handle", () => { throw new Error("thrown"); });
  check("after a phase that threw, the clock works", works(() => Date.now()));
  refusedIn("handle", () => Date.now());
  check("after a phase that was refused, the clock works", works(() => Date.now()));
  const own = refusedIn("handle", () => { throw new Error("its own"); });
  check("a handler's own error is thrown as it is",
    !(own instanceof AmbientError) && own?.message === "its own");
  check("a phase returns what the handler returned",
    phaseRun("render", (a: string, b: string) => a + b, "x", "y") === "xy");
  const nested = refusedIn("handle", () => phaseRun("render", () => "page"));
  check("a phase inside a phase is refused", String(nested?.message).includes("do not nest"),
    String(nested?.message));
  check("and the flag is cleared after it", works(() => Date.now()));
}

// --- What a phase is given keeps working -----------------------------------
{
  const given = phaseRun("handle", () => {
    const date = new Date(123);
    return {
      time: date.getTime(),
      isDate: date instanceof Date,
      iso: new Date(1_765_000_000_123).toISOString(),
      parsed: Date.parse("2026-12-12T00:00:00Z"),
      utc: Date.UTC(2026, 11, 12),
      name: Date.name,
    };
  });
  check("`new Date(123)` works in a phase", given.time === 123);
  check("`instanceof Date` works in a phase", given.isDate);
  check("a date's methods work in a phase", given.iso === "2025-12-06T05:46:40.123Z", given.iso);
  check("`Date.parse` and `Date.UTC` work in a phase",
    given.parsed === OriginalDate.parse("2026-12-12T00:00:00Z") &&
    given.utc === OriginalDate.UTC(2026, 11, 12));
  check("Date keeps its name and prototype",
    given.name === "Date" && Date.prototype === OriginalDate.prototype);
  check("a date made outside is still a Date", new OriginalDate(1) instanceof Date);
  check("properties of a wrapped function are kept",
    Math.random.name === "random" && typeof process.hrtime.bigint === "function");

  const vectors = JSON.parse(readFileSync(
    new URL("../../vectors/random_vectors.json", import.meta.url), "utf-8"));
  const handlerRandom = new HandlerRandom();
  handlerRandom.seedSet(Buffer.from(vectors.seed, "hex"));
  const expected = vectors.id.find((v: any) => v.name === "order").id;
  check("`ctx.random` draws in a phase",
    phaseRun("handle", () => handlerRandom.id("order")) === expected);
  check("`createHmac` works in a phase", phaseRun("handle", () =>
    createHmac("sha256", "key").update("x").digest("hex")) ===
    createHmac("sha256", "key").update("x").digest("hex"));
  // Node's streams call `process.nextTick`, which is why it is not one
  // of the sources: a handler's `console.log` must not throw.
  check("`console.log` works in a phase", works(() =>
    phaseRun("handle", () => console.log("  (written from inside a phase)"))));
}

// --- A module loaded after the install: ESM named imports and require ------
{
  const dir = mkdtempSync(join(tmpdir(), "tiger-ambient-test-"));
  try {
    const esm = join(dir, "handler.mjs");
    writeFileSync(esm, [
      'import { randomBytes, randomInt, randomUUID, randomFillSync } from "node:crypto";',
      "const now = Date.now;",
      "export const reach = {",
      "  randomBytes: () => randomBytes(4), randomInt: () => randomInt(4),",
      "  randomUUID: () => randomUUID(), randomFillSync: () => randomFillSync(Buffer.alloc(4)),",
      "  now: () => now(),",
      "};",
    ].join("\n"));
    const cjs = join(dir, "handler.cjs");
    writeFileSync(cjs, [
      'const { randomBytes, randomInt, randomUUID, randomFillSync } = require("node:crypto");',
      "const now = Date.now;",
      "module.exports.reach = {",
      "  randomBytes: () => randomBytes(4), randomInt: () => randomInt(4),",
      "  randomUUID: () => randomUUID(), randomFillSync: () => randomFillSync(Buffer.alloc(4)),",
      "  now: () => now(),",
      "};",
    ].join("\n"));
    const loaded: Array<[string, Record<string, () => unknown>]> = [
      ["ESM", (await import(pathToFileURL(esm).href)).reach],
      ["CommonJS", require(cjs).reach],
    ];
    for (const [kind, reach] of loaded) {
      for (const [name, fn] of Object.entries(reach)) {
        check(`${kind}: ${name} taken at load is refused in a phase`,
          refusedIn("handle", fn) instanceof AmbientError);
        check(`${kind}: ${name} taken at load works outside`, works(fn));
      }
    }
  } finally {
    rmSync(dir, { recursive: true });
  }
}

if (failed > 0) {
  console.error(`\n${failed} ambient test(s) failed.`);
  process.exit(1);
}
console.log("\nAll ambient tests passed.");
