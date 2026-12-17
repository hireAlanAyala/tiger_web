// The handlers' fingerprint (src/fingerprint.ts): what a sidecar's
// READY says of the code it answers with.
//
// The same files give the same value, wherever the project lies; a
// changed byte in a handler or in a file it imports, a renamed file, and
// a changed or added lockfile each change it; the order files are found
// in does not; files nothing imports, and files in node_modules, are not
// in it; the framing keeps a path and its bytes apart. A vector pins the
// encoding, and the bounds are refused past.
//
// Run: npx tsx packages/ts/test/fingerprint_test.ts

import { cpSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  fingerprintOf, fingerprint_bytes_max, fingerprint_files_max, handlersFingerprint,
} from "../src/fingerprint.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

/** A relative module path, built so the repository's import check does
 *  not take the fixtures' imports for this file's own. */
function relative(path: string): string {
  return "." + "/" + path;
}

const scratch = mkdtempSync(join(tmpdir(), "tigerweb-fingerprint-test-"));

/** A project: a registry importing two handlers' functions by name, as
 *  the generated one does, one of which imports a helper, with a
 *  lockfile and a file nothing imports. */
function project(name: string): string {
  const root = join(scratch, name);
  mkdirSync(join(root, "tigerweb"), { recursive: true });
  mkdirSync(join(root, "handlers"), { recursive: true });
  mkdirSync(join(root, "node_modules/left"), { recursive: true });
  writeFileSync(join(root, "tigerweb/handlers.generated.ts"),
    `import { render as render__a } from '.${relative("handlers/a.ts")}';\n` +
    `import { load as handle__b } from ".${relative("handlers/b")}";\n` +
    "function table(entries) { return Object.freeze(Object.assign(Object.create(null), " +
    "entries)); }\n" +
    "export const phases = table({ \"a\": { render: render__a }, \"b\": { handle: handle__b } });\n");
  writeFileSync(join(root, "handlers/a.ts"),
    `import { greet } from "${relative("lib/greet.js")}";\n` +
    `import { pad } from "${".." + "/node_modules/left/index.ts"}";\n` +
    `export function render() { return greet(pad("a")); }\n`);
  mkdirSync(join(root, "handlers/lib"), { recursive: true });
  writeFileSync(join(root, "handlers/lib/greet.ts"),
    "export function greet(name: string) { return `hello ${name}`; }\n");
  writeFileSync(join(root, "handlers/b.ts"),
    `// import { gone } from "${relative("gone.ts")}";\n` +
    `export async function load() { return import("${relative("lib/greet.ts")}"); }\n`);
  writeFileSync(join(root, "node_modules/left/index.ts"), "export const pad = (s) => s;\n");
  writeFileSync(join(root, "handlers/unused.ts"), "export const unused = 1;\n");
  writeFileSync(join(root, "package-lock.json"), "{\"lockfileVersion\": 3}\n");
  return root;
}

/** An SDK's source of its own, so the values below do not move with
 *  this repository's. */
const sdk = join(scratch, "sdk");
mkdirSync(join(sdk, "bin"), { recursive: true });
writeFileSync(join(sdk, "index.ts"), "export const sdk = 1;\n");
writeFileSync(join(sdk, "bin/start.ts"), "export const start = 1;\n");
writeFileSync(join(sdk, "README.md"), "not source\n");

const base = project("base");
const value = handlersFingerprint(base, sdk);

// --- The same files, the same value.
check("the same files give the same value", handlersFingerprint(base, sdk) === value);
cpSync(base, join(scratch, "elsewhere/deeper/copy"), { recursive: true });
check("a copy elsewhere gives the same value: no absolute path is in it",
  handlersFingerprint(join(scratch, "elsewhere/deeper/copy"), sdk) === value);
check("it is a u128, never 0", value > 0n && value < 1n << 128n);

/** The value after `change` is made to a fresh copy of the project. */
function after(name: string, change: (root: string) => void, sdkDirectory = sdk): bigint {
  const root = project(name);
  change(root);
  return handlersFingerprint(root, sdkDirectory);
}

// --- What changes it.
check("a changed byte in a handler changes it",
  after("handler_byte", (root) => writeFileSync(join(root, "handlers/b.ts"),
    `// import { gone } from "${relative("gone.ts")}";\n` +
    `export async function load() { return import("${relative("lib/greet.ts")}"); }\n `)) !== value);
check("a changed byte in a file a handler imports changes it",
  after("helper_byte", (root) => writeFileSync(join(root, "handlers/lib/greet.ts"),
    "export function greet(name: string) { return `hullo ${name}`; }\n")) !== value);
check("a renamed file changes it",
  after("renamed", (root) => {
    renameSync(join(root, "handlers/lib/greet.ts"), join(root, "handlers/lib/greeting.ts"));
    writeFileSync(join(root, "handlers/a.ts"),
      `import { greet } from "${relative("lib/greeting.js")}";\n` +
      `import { pad } from "${".." + "/node_modules/left/index.ts"}";\n` +
      `export function render() { return greet(pad("a")); }\n`);
    writeFileSync(join(root, "handlers/b.ts"),
      `// import { gone } from "${relative("gone.ts")}";\n` +
      `export async function load() { return import("${relative("lib/greeting.ts")}"); }\n`);
  }) !== value);
check("a changed lockfile changes it",
  after("lockfile", (root) => writeFileSync(join(root, "package-lock.json"),
    "{\"lockfileVersion\": 2}\n")) !== value);
check("a second lockfile changes it",
  after("lockfile_added", (root) => writeFileSync(join(root, "yarn.lock"), "# yarn\n")) !== value);
check("a lockfile removed changes it",
  after("lockfile_removed", (root) => rmSync(join(root, "package-lock.json"))) !== value);
const sdkOther = join(scratch, "sdk_other");
cpSync(sdk, sdkOther, { recursive: true });
writeFileSync(join(sdkOther, "bin/start.ts"), "export const start = 2;\n");
check("a changed byte in the SDK changes it", after("project_sdk_changed", () => {}, sdkOther) !== value);


// --- What does not.
check("a file nothing imports is not in it",
  after("unused", (root) => writeFileSync(join(root, "handlers/unused.ts"), "changed\n")) === value);
check("a file in node_modules is not in it (the lockfile stands for it)",
  after("node_modules", (root) => writeFileSync(join(root, "node_modules/left/index.ts"),
    "export const pad = (s) => s + s;\n")) === value);
check("a file of the SDK that is not TypeScript is not in it",
  after("project_sdk_readme", () => {}, (() => {
    const other = join(scratch, "sdk_readme");
    cpSync(sdk, other, { recursive: true });
    writeFileSync(join(other, "README.md"), "changed\n");
    return other;
  })()) === value);

// --- The order files are found in, and the framing.
const files = [
  { path: "tigerweb/handlers.generated.ts", bytes: Buffer.from("registry") },
  { path: "handlers/a.ts", bytes: Buffer.from("a") },
  { path: "handlers/b.ts", bytes: Buffer.from("b") },
];
const forward = fingerprintOf([[1, files], [2, []], [3, []]]);
check("the order files are found in does not change it",
  fingerprintOf([[1, [...files].reverse()], [2, []], [3, []]]) === forward);
check("a path and its bytes are kept apart",
  fingerprintOf([[1, [{ path: "a", bytes: Buffer.from("bc") }]], [2, []], [3, []]]) !==
  fingerprintOf([[1, [{ path: "ab", bytes: Buffer.from("c") }]], [2, []], [3, []]]));
check("two files are not one",
  fingerprintOf([[1, [{ path: "a", bytes: Buffer.from("") }, { path: "b", bytes: Buffer.from("") }]],
    [2, []], [3, []]]) !==
  fingerprintOf([[1, [{ path: "a", bytes: Buffer.from("b") }]], [2, []], [3, []]]));
check("a file is not the same in another part",
  fingerprintOf([[1, files], [2, []], [3, []]]) !== fingerprintOf([[1, []], [2, files], [3, []]]));

// --- The vector: the encoding pinned. A change to it changes every
// fingerprint, so a record of before reads as "changed": bump the
// domain's version with it. The value was computed apart from this
// SDK, from the specification in fingerprint.ts (Python's hashlib:
// SHA-256 of the domain, then per part [tag: u8][count: u32 LE], per
// file sorted by path [path_len: u32 LE][path][len: u64 LE][bytes];
// the first 16 bytes).
const vector = fingerprintOf([
  [1, files],
  [2, [{ path: "package-lock.json", bytes: Buffer.from("{}") }]],
  [3, [{ path: "index.ts", bytes: Buffer.from("export {};") }]],
]);
check("the vector", vector === 0x5255dbc3ab41a9bbb819046eb4e0654fn, `0x${vector.toString(16)}`);

// --- The bounds.
{
  const crowded = join(scratch, "sdk_crowded");
  mkdirSync(crowded);
  for (let index = 0; index < fingerprint_files_max; index += 1) {
    writeFileSync(join(crowded, `f${index}.ts`), "");
  }
  let refused = "";
  try {
    handlersFingerprint(base, crowded);
  } catch (e: any) {
    refused = String(e?.message ?? e);
  }
  check(`more than ${fingerprint_files_max} files are refused`,
    refused.includes("fingerprint_files_max"), refused);
}
{
  const heavy = project("heavy");
  writeFileSync(join(heavy, "package-lock.json"), Buffer.alloc(fingerprint_bytes_max + 1));
  let refused = "";
  try {
    handlersFingerprint(heavy, sdk);
  } catch (e: any) {
    refused = String(e?.message ?? e);
  }
  check(`more than ${fingerprint_bytes_max} bytes are refused`,
    refused.includes("fingerprint_bytes_max"), refused);
}
{
  let refused = "";
  try {
    handlersFingerprint(join(scratch, "nowhere"), sdk);
  } catch (e: any) {
    refused = String(e?.message ?? e);
  }
  check("a project without its registry is refused", refused.includes("cannot be read"), refused);
}

rmSync(scratch, { recursive: true });

if (failed > 0) {
  console.error(`\n${failed} fingerprint test(s) failed.`);
  process.exit(1);
}
console.log("\nAll fingerprint tests passed.");
