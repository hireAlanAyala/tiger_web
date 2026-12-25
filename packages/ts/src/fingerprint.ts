// The handlers' fingerprint: a hash of the code a sidecar process
// answers with, taken once when it starts, before its READY, which
// carries it (protocol 14). The server copies it into the failure
// record of each CALL the process answers; replay's process states its
// own the same way, and replay compares the two
// (docs/internal/decision-failure-record.md, "The handlers'
// fingerprint"): an answer that differs with the same code comes from
// something a handler read that it was not given; with another code,
// the code changed. It is never a reason to refuse anything.
//
// What is hashed, from the project's directory (the process's working
// directory, where the bins load `tigerweb/handlers.generated.ts`):
//
// 1. The project's own source the handlers load: the generated
//    registry, then every file a relative import reaches from it, one
//    file after another (`import ... from`, `export ... from`,
//    `import "..."`, `import("...")` with a literal path that begins
//    with `.` and a `/`). Read from the text, not from Node's loader:
//    the same files on every machine and in every process, whatever
//    was loaded first, with no hook in the loader. An import in a
//    comment is followed too: a file more, never one less.
// 2. The project's lockfiles (`package-lock.json` and the others
//    below), which stand for `node_modules`: its packages are never
//    walked.
// 3. The SDK's own source: every `.ts` file under this file's
//    directory. Its version is no use: it is 0.1.0 whatever changed.
//
// Not seen, and so not told apart: an import whose path is computed,
// or is not relative (a `paths` alias of tsconfig, the package's own
// name); a file outside the project's directory (a library beside it
// in a monorepo); a package installed with no lockfile, or changed in
// `node_modules` by hand; files a handler reads, and the environment
// (those are what a difference with the same code points to); the
// native addon, which carries CALLs and answers no handler; Node and
// tsx themselves, when not in the lockfile.
//
// Deterministic across machines: paths are relative to their root,
// with `/`, the files are sorted by path, and only their bytes count
// (no modification times). Each file is framed by its path's length,
// its path, its length and its bytes, and each part by a tag and its
// count, so no two sets of files give the same bytes to the hash. The
// hash is SHA-256, its first 16 bytes read big-endian; 0 means unknown
// on the wire, so a hash of 0 is taken as 1.

import { createHash } from "node:crypto";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { dirname, join, relative, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

/** The most files hashed: the project's, its lockfiles and the SDK's.
 *  The example has 29 handlers and a registry, the SDK 27 files: 4,096
 *  is seventy times that. Past it the process refuses to start,
 *  saying so: a project that large is a project to measure first. */
export const fingerprint_files_max = 4096;

/** The most bytes hashed. Measured 2026-12-12 (Node 22): the example's
 *  registry and 29 handlers (128 KiB), its lockfile (17 KiB) and the
 *  SDK's 27 files (207 KiB) take 2 ms at a start, the first call, 1 to
 *  1.5 ms after. SHA-256 hashes about 1 GiB a second, so 64 MiB, two
 *  hundred times the example, is about 60 ms: the most a start is made
 *  to wait for. Past it the process refuses to start. */
export const fingerprint_bytes_max = 64 * 1024 * 1024;

/** The registry the bins load, and where the walk begins. */
export const fingerprint_root = "tigerweb/handlers.generated.ts";

/** The lockfiles hashed when present, each a package manager's. */
export const fingerprint_lockfiles = [
  "bun.lock", "npm-shrinkwrap.json", "package-lock.json", "pnpm-lock.yaml", "yarn.lock",
];

const domain = "tiger-web handlers fingerprint 1\n";

const enum Part { project = 1, lockfiles = 2, sdk = 3 }

/** A file hashed: its path relative to its root, with `/`, and its
 *  bytes. */
interface Hashed {
  path: string;
  bytes: Buffer;
}

/** The SDK's source directory: this file's. */
export function sdkSourceDirectory(): string {
  return dirname(fileURLToPath(import.meta.url));
}

/** The fingerprint of the handlers in `projectDirectory`, with the SDK
 *  whose source is in `sdkDirectory`. Throws past the bounds above, or
 *  when the registry cannot be read. */
export function handlersFingerprint(
  projectDirectory: string, sdkDirectory: string = sdkSourceDirectory(),
): bigint {
  const budget = { files: 0, bytes: 0 };
  const project = projectSources(resolve(projectDirectory), budget);
  const lockfiles: Hashed[] = [];
  for (const name of fingerprint_lockfiles) {
    const bytes = fileRead(join(projectDirectory, name));
    if (bytes !== null) lockfiles.push(counted({ path: name, bytes }, budget));
  }
  const sdk = sdkSources(resolve(sdkDirectory), budget);
  return fingerprintOf([
    [Part.project, project], [Part.lockfiles, lockfiles], [Part.sdk, sdk],
  ]);
}

/** The hash of the parts, as specified above. */
export function fingerprintOf(parts: Array<[number, Hashed[]]>): bigint {
  const hash = createHash("sha256");
  hash.update(domain);
  for (const [tag, files] of parts) {
    const sorted = [...files].sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
    const head = Buffer.alloc(5);
    head.writeUInt8(tag, 0);
    head.writeUInt32LE(sorted.length, 1);
    hash.update(head);
    for (const file of sorted) {
      const path = Buffer.from(file.path, "utf8");
      const lengths = Buffer.alloc(12);
      lengths.writeUInt32LE(path.length, 0);
      lengths.writeBigUInt64LE(BigInt(file.bytes.length), 4);
      hash.update(lengths.subarray(0, 4));
      hash.update(path);
      hash.update(lengths.subarray(4));
      hash.update(file.bytes);
    }
  }
  const digest = hash.digest();
  const fingerprint = digest.readBigUInt64BE(0) << 64n | digest.readBigUInt64BE(8);
  return fingerprint === 0n ? 1n : fingerprint;
}

function counted(file: Hashed, budget: { files: number; bytes: number }): Hashed {
  budget.files += 1;
  budget.bytes += file.bytes.length;
  if (budget.files > fingerprint_files_max) {
    throw new Error(`the handlers' fingerprint: more than ${fingerprint_files_max} files ` +
      `(fingerprint_files_max, fingerprint.ts)`);
  }
  if (budget.bytes > fingerprint_bytes_max) {
    throw new Error(`the handlers' fingerprint: more than ${fingerprint_bytes_max} bytes ` +
      `(fingerprint_bytes_max, fingerprint.ts)`);
  }
  return file;
}

function fileRead(path: string): Buffer | null {
  try {
    if (!statSync(path).isFile()) return null;
    return readFileSync(path);
  } catch {
    return null;
  }
}

// A relative module path after `from`, `import` or `import(`, in either
// quote: the second group.
export const importPattern = /(?:\bfrom\s*|\bimport\s*\(?\s*)(["'])(\.\.?\/[^"'\n]*)\1/g;

/** The registry and every file of the project a relative import
 *  reaches from it, once each. */
function projectSources(root: string, budget: { files: number; bytes: number }): Hashed[] {
  const rootFile = join(root, fingerprint_root);
  const rootBytes = fileRead(rootFile);
  if (rootBytes === null) {
    throw new Error(`the handlers' fingerprint: ${rootFile} cannot be read`);
  }
  const seen = new Set<string>([rootFile]);
  const pending: Array<[string, Buffer]> = [[rootFile, rootBytes]];
  const files: Hashed[] = [];
  // Each pass takes a file not seen before, and the files are bounded.
  while (pending.length > 0) {
    const [path, bytes] = pending.pop()!;
    files.push(counted({ path: relative(root, path).split(sep).join("/"), bytes }, budget));
    for (const match of bytes.toString("utf8").matchAll(importPattern)) {
      const target = importResolve(dirname(path), match[2]);
      if (target === null || seen.has(target)) continue;
      const inside = relative(root, target);
      if (inside.startsWith("..") || inside.split(sep).includes("node_modules")) continue;
      const targetBytes = fileRead(target);
      if (targetBytes === null) continue;
      seen.add(target);
      pending.push([target, targetBytes]);
    }
  }
  return files;
}

/** The file a relative import names, as Node with tsx finds it: the path
 *  itself, a `.js` path's TypeScript source, the path with an extension,
 *  or its directory's index. Null when there is none. */
export function importResolve(directory: string, specifier: string): string | null {
  const base = resolve(directory, specifier.split("?")[0]);
  const candidates = [base];
  const javascript = base.match(/^(.*)\.(js|jsx|mjs|cjs)$/);
  if (javascript !== null) {
    const typescript = { js: "ts", jsx: "tsx", mjs: "mts", cjs: "cts" }[javascript[2]]!;
    candidates.push(`${javascript[1]}.${typescript}`);
  }
  for (const extension of [".ts", ".tsx", ".mts", ".js", ".mjs"]) candidates.push(base + extension);
  candidates.push(join(base, "index.ts"), join(base, "index.js"));
  for (const candidate of candidates) {
    try {
      if (statSync(candidate).isFile()) return candidate;
    } catch {
      // Not this one.
    }
  }
  return null;
}

/** Every `.ts` file under the SDK's source directory. */
function sdkSources(root: string, budget: { files: number; bytes: number }): Hashed[] {
  const files: Hashed[] = [];
  const directories = [root];
  while (directories.length > 0) {
    const directory = directories.pop()!;
    for (const entry of readdirSync(directory, { withFileTypes: true })) {
      const path = join(directory, entry.name);
      if (entry.isDirectory()) {
        directories.push(path);
      } else if (entry.isFile() && entry.name.endsWith(".ts")) {
        const bytes = readFileSync(path);
        files.push(counted({ path: relative(root, path).split(sep).join("/"), bytes }, budget));
      }
    }
  }
  return files;
}
