// Tiger Web codegen — reads the annotation manifest from the scanner
// and generates handlers.generated.ts.
//
// Library function — called by bin/tigerweb-codegen.ts.
// Generates: one import per function an annotation binds, the phases
// table, route table, prefetch key map, OperationValues, worker
// functions, crons, and the build's digest.
//
// The digest is the scanner's (manifest.json's `build_digest`, of the
// project file the server is compiled with and of the manifest), copied
// as it is: nothing here hashes. The sidecar states it in READY, and a
// server of another build refuses the table.
//
// An annotation binds the function under it, by the name the scanner
// read there (the manifest's `function`): `// [handle] .save_item` above
// `export function save(` makes `save` the handle of save_item. Nothing
// here looks a phase up by a fixed name, so two operations can share a
// file and one operation's phases can be in several.
//
// The tables are exact: every operation of the sidecar's (a native
// one is the server's, and is not here) has in the phases table
// exactly the keys of its kind (`phasesRequired`), a skipped handle as
// `handle: null`, and every table keyed by operation is an object with
// no prototype (`table`), so a name that is no operation is undefined.
// The sidecar checks the same when it loads them (`registryCheck`,
// dispatch.ts). Every string the manifest gives is written as
// JSON.stringify writes it.

import { readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, relative, resolve, sep } from "node:path";
// The keys of the phases table, in the order it lists them, and the
// ones each kind of operation has: the ones the sidecar reads it by.
import {
  invariant as assert, phaseList, phaseNames, phasesRequired, type OperationKind, type PhaseName,
} from "./types.js";

export interface CodegenArgs {
  manifestPath: string;
  outputPath: string;
  opsRegistryPath?: string;
  opsOutputPath?: string;
  /** The directory the manifest's `file`s are relative to: the
   *  project's, where the build runs. Default: the process's. */
  projectDir?: string;
}

/** A failure of the developer's setup, not of the framework: a path in
 *  `build =` in `.tigerweb` (the command the build runs, which names
 *  the manifest and the files written) that leads to no manifest, to a
 *  file that is not one, to an older build's, or to where nothing can
 *  be written. Its message says what, which path, and what to do. Any
 *  other failure of the codegen is the framework's: the build checked
 *  every handler before it, so what is left is the build's own files
 *  disagreeing (`codegenFailureSay`). */
export class CodegenSetupError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "CodegenSetupError";
  }
}

/** Where `build =` is, which names the manifest and the outputs. */
const buildLineHelp = "The paths are the ones `build =` in `.tigerweb` gives " +
  "`tigerweb-codegen`; the scaffold's is `build = npx tigerweb-codegen tigerweb/manifest.json " +
  "tigerweb/handlers.generated.ts tigerweb/operations.json tigerweb/operations.ts`.";

/** Why the file system refused, in words: Node's code, or its message. */
function fileSystemReason(error: unknown, writing: boolean): string {
  const code = (error as { code?: unknown } | null)?.code;
  switch (code) {
    case "ENOENT": return writing ? "its directory does not exist" : "it does not exist";
    case "EACCES":
    case "EPERM": return "permission denied";
    case "EISDIR": return "it is a directory";
    case "ENOTDIR": return "a part of its path is a file, not a directory";
    case "EROFS": return "the file system is read-only";
    case "ENOSPC": return "the disk is full";
    default: return error instanceof Error ? error.message : String(error);
  }
}

/** The manifest the build wrote, read and parsed: a setup error when it
 *  is not there or is not a manifest. */
function manifestRead(manifestPath: string): Record<string, unknown> {
  let text: string;
  try {
    text = readFileSync(manifestPath, "utf-8");
  } catch (error) {
    throw new CodegenSetupError(`cannot read the manifest ${manifestPath}: ` +
      `${fileSystemReason(error, false)}. \`tiger-web build\` writes it before it runs ` +
      `\`build =\`; check that \`build =\` names it where the build writes it. ${buildLineHelp}`);
  }
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    value = undefined;
  }
  if (value === null || typeof value !== "object" || Array.isArray(value) ||
    !Array.isArray((value as { annotations?: unknown }).annotations)) {
    throw new CodegenSetupError(`${manifestPath} is not a manifest the build wrote: check ` +
      `that \`build =\` names the manifest first. ${buildLineHelp}`);
  }
  return value as Record<string, unknown>;
}

/** `text` written to `path` in one step: beside it (`<path>.next`), then
 *  renamed over it, as the build puts the copy of the handlers in place
 *  (`swap`, src/annotation_client.zig). The processes that load it are
 *  started again while a build runs (`tiger-web dev`, a process that
 *  failed to start, after its backoff): each finds the module the last
 *  build wrote or this one, whole. Written in place, one that read it
 *  between its truncation and its bytes loaded it empty, and failed for
 *  that, another reason, said as one. A setup error when it cannot be. */
function outputWrite(path: string, text: string): void {
  const next = `${path}.next`;
  try {
    writeFileSync(next, text);
    renameSync(next, path);
  } catch (error) {
    try {
      rmSync(next, { force: true });
    } catch {
      // The error said is the write's.
    }
    throw new CodegenSetupError(`cannot write ${path}: ${fileSystemReason(error, true)}. ` +
      `Check that its directory exists and can be written. ${buildLineHelp}`);
  }
}

/** A manifest from an older tiger-web: the developer's to build again. */
function olderManifest(what: string): CodegenSetupError {
  return new CodegenSetupError(`${what}: the manifest is from an older tiger-web. Build ` +
    `again with this one, and check that \`build =\` names the manifest this build writes. ` +
    buildLineHelp);
}

/** What the codegen's command says when it fails: the developer's
 *  setup plainly, anything else as the framework's fault, with its
 *  cause. Without a stack: the developer cannot act on one. */
export function codegenFailureSay(error: unknown): string {
  if (error instanceof CodegenSetupError) return `error: ${error.message}`;
  const message = error instanceof Error ? error.message : String(error);
  return "error: the framework failed to write your project's generated files. This is a " +
    "fault in the framework, not in your code; please report it with the cause below.\n" +
    `  cause: ${message}`;
}

export type ManifestPhase = "translate" | "prefetch" | "execute" | "render" | "worker" | "cron";

export interface ManifestAnnotation {
  phase: ManifestPhase;
  operation: string;
  file: string;
  /** Where the function runs: `sidecar` (this adapter's) or `native`
   *  (Zig, compiled into the server). Only the sidecar's are generated. */
  runtime: "sidecar" | "native";
  /** Whether a function is under the annotation: false for a `[cron]`,
   *  which annotates none, and for a `[handle]` the project skipped. */
  has_body: boolean;
  /** The name of the function under the annotation; there exactly when
   *  `has_body` is true. */
  function?: string;
  route_match?: { method: string; pattern: string; query_params?: string[] };
  /** Worker only: how long a run of it may take, in milliseconds, its
   *  `// timeout` directive's. */
  timeout_ms?: number;
  /** Worker only: the operation the framework submits when a run of it
   *  fails, its `// failed` directive's. */
  failed?: string;
  /** Worker only: the operations its body names, `action.<name>(`,
   *  in the order it first names them. */
  operations?: string[];
  /** Prefetch only: the queries the server runs itself (one round trip). */
  queries?: Array<{ params: unknown[] }>;
  /** Prefetch only: the names its queries are returned under, in order. */
  keys?: Array<{ key: string; mode: "query" | "queryAll" }>;
  /** Cron only: its interval in milliseconds, its `// every` directive's. */
  every_ms?: number;
  /** A handle's statuses, `ok` among them. */
  statuses?: string[];
}

/** Each manifest phase's key in the phases table; `worker` and `cron`
 *  are not phases of a request. */
const manifestPhaseKeys: Record<ManifestPhase, PhaseName | null> = {
  translate: "route",
  prefetch: "prefetch",
  execute: "handle",
  render: "render",
  worker: null,
  cron: null,
};

/** The manifest's `build_digest`, as the generated module writes it:
 *  32 lower-case hex digits. Refused before anything is written: a
 *  table without it would be refused by every server. */
export function manifestBuildDigest(value: unknown, manifestPath: string): string {
  if (value === undefined) throw olderManifest(`manifest: ${manifestPath} has no build_digest`);
  if (typeof value !== "string" || !/^[0-9a-f]{32}$/.test(value)) {
    throw new Error(`manifest: ${manifestPath}: build_digest is not 32 lower-case hex digits`);
  }
  return value;
}

/** The annotation as the source writes it: `[route]` for `translate`,
 *  `[handle]` for `execute`. */
function annotationName(phase: ManifestPhase): string {
  return phase === "translate" ? "route" : phase === "execute" ? "handle" : phase;
}

const functionNamePattern = /^[A-Za-z_$][A-Za-z0-9_$]*$/;
const operationPattern = /^[a-z_][a-z0-9_]*$/;

/** Whether `file` is a path inside the project, as the generated module
 *  can import it: relative, no `..`, and none of the characters that
 *  would make its import specifier mean something else (a query, a
 *  fragment, an escape, a quote, a control character). */
function projectPathIs(file: unknown): boolean {
  if (typeof file !== "string" || file.length === 0) return false;
  if (file.startsWith("/") || /^[A-Za-z]:/.test(file)) return false;
  if (/[\x00-\x1f\x7f\\"?#%]/.test(file)) return false;
  return !file.split("/").includes("..");
}

/** An operation's name in the generated tables, which are objects:
 *  `__proto__` in an object literal is no key. */
function operationNameRefuse(source: string, operation: string): void {
  if (operation === "__proto__") {
    throw new Error(`${source}: an action cannot be named \`__proto__\` in a ` +
      "TypeScript project");
  }
}

/** Refuse a manifest the generated module could not be built from: one
 *  from a scanner that names no functions, an annotation twice, an
 *  operation that is not a name, a file outside the project, an
 *  operation whose phases are not its kind's. The scanner refuses all
 *  of these; this is the codegen's check of what it was given. */
export function manifestAnnotationsCheck(
  annotations: unknown[],
): asserts annotations is ManifestAnnotation[] {
  const seen = new Set<string>();
  annotations.forEach((value, i) => {
    if (value === null || typeof value !== "object" || Array.isArray(value)) {
      throw new Error(`manifest.json: annotation ${i} is not an object`);
    }
    const ann = value as ManifestAnnotation;
    const where = `[${annotationName(ann.phase)}] .${ann.operation} in ${ann.file}`;
    if (!Object.hasOwn(manifestPhaseKeys, ann.phase)) {
      throw new Error(`manifest: ${where}: \`${ann.phase}\` is not a phase`);
    }
    if (typeof ann.operation !== "string" || !operationPattern.test(ann.operation)) {
      throw new Error(`manifest: ${where}: the action is not a name of lower-case letters, ` +
        "digits and underscores");
    }
    operationNameRefuse("manifest.json", ann.operation);
    if (!projectPathIs(ann.file)) {
      throw new Error(`manifest.json: annotation ${i}: its file \`${ann.file}\` is not a path ` +
        "inside the project");
    }
    if (ann.runtime !== "sidecar" && ann.runtime !== "native") {
      throw new Error(`manifest.json: annotation ${i}: its runtime \`${ann.runtime}\` is ` +
        "neither sidecar nor native");
    }
    if (typeof ann.has_body !== "boolean") {
      throw new Error(`manifest: ${where}: has_body is not true or false`);
    }
    if (ann.has_body) {
      if (typeof ann.function !== "string") {
        throw olderManifest(`manifest: ${where} has a function and no name for it`);
      }
      if (!functionNamePattern.test(ann.function)) {
        throw new Error(`manifest.json: annotation ${i}: \`${ann.function}\` is not a ` +
          "function's name");
      }
    } else if (ann.function !== undefined) {
      throw new Error(`manifest: ${where} has no function, and names one, \`${ann.function}\``);
    }
    // A worker is the function under its annotation; a cron annotates
    // none (the scanner's phases_check and cron_take).
    if (ann.phase === "worker" && !ann.has_body) {
      throw new Error(`manifest: ${where} has no function, and a worker is one`);
    }
    if (ann.phase === "cron" && ann.has_body) {
      throw new Error(`manifest: ${where} has a function, and a cron annotates none`);
    }
    if (ann.phase === "worker") workerDirectivesCheck(ann, where);
    const key = `${ann.phase} ${ann.operation}`;
    if (seen.has(key)) throw new Error(`manifest: ${where}: the annotation is there twice`);
    seen.add(key);
  });
  const operations = operationsOf(annotations as ManifestAnnotation[]);
  for (const operation of operations) operationShapeCheck(operation);
  workerTargetsCheck(annotations as ManifestAnnotation[], operations);
}

/** A worker's `timeout_ms`, `failed` and `operations`, as the scanner
 *  writes them: each worker says how long it may run and what runs
 *  when it fails (the scanner's `worker_directives_check`), and names
 *  operations by their names. */
function workerDirectivesCheck(ann: ManifestAnnotation, where: string): void {
  if (!Number.isInteger(ann.timeout_ms) || (ann.timeout_ms as number) <= 0) {
    throw new Error(`manifest: ${where} has no timeout_ms: a worker says how long it may run`);
  }
  if (typeof ann.failed !== "string" || !operationPattern.test(ann.failed)) {
    throw new Error(`manifest: ${where} has no failed: a worker says what runs when it fails`);
  }
  operationNameRefuse("manifest.json", ann.failed);
  if (!Array.isArray(ann.operations)) {
    throw olderManifest(`manifest: ${where} has no operations`);
  }
  const named = new Set<string>();
  for (const name of ann.operations) {
    if (typeof name !== "string" || !operationPattern.test(name)) {
      throw new Error(`manifest: ${where}: \`${name}\` in its operations is not an ` +
        "action's name");
    }
    operationNameRefuse("manifest.json", name);
    if (named.has(name)) throw new Error(`manifest: ${where} names .${name} twice`);
    named.add(name);
  }
}

/** The operations a worker names, `failed` first and then its body's
 *  `operations`: each one the sidecar's, and one the framework can
 *  submit (the scanner's `worker_targets_check`). */
function workerTargetsCheck(
  annotations: ManifestAnnotation[], operations: OperationShape[],
): void {
  const byName = new Map(operations.map((operation) => [operation.name, operation]));
  const failures = new Set<string>();
  for (const ann of annotations) {
    if (ann.phase === "worker") failures.add(ann.failed as string);
  }
  for (const ann of annotations) {
    if (ann.phase !== "worker") continue;
    const targets = [ann.failed as string, ...(ann.operations as string[])];
    targets.forEach((name, i) => {
      const says = i === 0 ? `says \`// failed .${name}\`` : `calls action.${name}`;
      const where = `manifest.json: [worker] .${ann.operation} ${says}`;
      const target = byName.get(name);
      if (target === undefined) {
        throw new Error(`${where}, and .${name} is no action of the sidecar's`);
      }
      if (target.kind === "worker" || target.kind === "cron") {
        throw new Error(`${where}, and .${name} is a ${target.kind}`);
      }
      if (i > 0 && failures.has(name)) {
        throw new Error(`${where}, and .${name} is what runs when a worker fails`);
      }
    });
  }
}

/** One operation of the sidecar's, as its annotations make it: what it
 *  is, and the annotation of each of its phases. */
interface OperationShape {
  name: string;
  kind: OperationKind;
  /** Both [cron] and [worker]: refused (`operationShapeCheck`). */
  cronAndWorker: boolean;
  phases: Partial<Record<PhaseName, ManifestAnnotation>>;
}

/** The sidecar's operations, by name: a native one is the server's.
 *  An operation is a cron or a worker by its annotation; one with a
 *  [route] is a request; one with none that a worker names (`failed`
 *  or `operations`) is submitted, by the framework, for a worker's
 *  run: the scanner's `operation_kind`. */
function operationsOf(annotations: ManifestAnnotation[]): OperationShape[] {
  const targets = new Set<string>();
  for (const ann of annotations) {
    if (ann.phase !== "worker") continue;
    if (typeof ann.failed === "string") targets.add(ann.failed);
    for (const name of ann.operations ?? []) targets.add(name);
  }
  const byName = new Map<string, OperationShape>();
  for (const ann of annotations) {
    if (ann.runtime !== "sidecar") continue;
    let operation = byName.get(ann.operation);
    if (operation === undefined) {
      operation = { name: ann.operation, kind: "request", cronAndWorker: false, phases: {} };
      byName.set(ann.operation, operation);
    }
    const key = manifestPhaseKeys[ann.phase];
    if (key !== null) {
      operation.phases[key] = ann;
    } else if (ann.phase === "cron") {
      operation.cronAndWorker ||= operation.kind === "worker";
      operation.kind = "cron";
    } else {
      assert(ann.phase === "worker", "a phase with no key is a worker's or a cron's");
      operation.cronAndWorker ||= operation.kind === "cron";
      if (operation.kind !== "cron") operation.kind = "worker";
    }
  }
  for (const operation of byName.values()) {
    if (operation.kind !== "request") continue;
    if (operation.phases.route !== undefined) continue;
    if (targets.has(operation.name)) operation.kind = "submitted";
  }
  return [...byName.values()].sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
}

/** The phases an operation has against the ones its kind has exactly:
 *  the sidecar's own check at load (`registryCheck`, dispatch.ts), in
 *  its words. */
function operationShapeCheck(operation: OperationShape): void {
  const { name, kind } = operation;
  if (operation.cronAndWorker) throw new Error(`manifest.json: ${name}: it is a cron and a worker`);
  const found = phaseNames.filter((phase) => operation.phases[phase] !== undefined);
  const required = phasesRequired(kind);
  if (found.join() !== required.join()) {
    throw new Error(`manifest.json: ${name}: its phases are ${phaseList(found)}, and a ${kind} ` +
      `has exactly ${phaseList(required)}`);
  }
  for (const phase of found) {
    if (operation.phases[phase]!.has_body) continue;
    if (kind === "request" && phase === "handle") continue;
    throw new Error(`manifest.json: ${name}: its ${phase} is skipped, and only a request's ` +
      "handle may be");
  }
}

/** The name the generated module imports an annotation's function
 *  under: its phase's and its operation's, `handle__save_item`, so no
 *  two clash whatever the functions are called. */
function bindingAlias(ann: ManifestAnnotation): string {
  const prefix = ann.phase === "worker" ? "worker" : manifestPhaseKeys[ann.phase];
  if (prefix === null) throw new Error(`manifest: [${ann.phase}] binds no function`);
  return `${prefix}__${ann.operation}`;
}

/** One import per sidecar annotation that binds a function, in the
 *  manifest's order: `import { save as handle__save_item } from
 *  "<path>";`, the path of src/save_item.ts relative to the generated
 *  file, written with `/` whatever the platform's separator. `run`, when
 *  the manifest has it, is the directory of the copy of the handlers
 *  the build rewrote the pages of (`src/annotation_client.zig`): the
 *  files imported are the copies, under the same paths. */
function bindingImports(
  annotations: ManifestAnnotation[], projectDir: string, outputPath: string, run: string,
): string {
  const outputDir = dirname(resolve(outputPath));
  const aliases = new Set<string>();
  let out = "";
  for (const ann of annotations) {
    if (ann.runtime !== "sidecar" || !ann.has_body) continue;
    let path = relative(outputDir, resolve(projectDir, run, ann.file)).split(sep).join("/");
    if (!path.startsWith(".")) path = "./" + path;
    const alias = bindingAlias(ann);
    assert(!aliases.has(alias), `the alias ${alias} is imported once`);
    aliases.add(alias);
    out += `import { ${ann.function} as ${alias} } from ${JSON.stringify(path)};\n`;
  }
  const bound = annotations.filter((ann) => ann.runtime === "sidecar" && ann.has_body).length;
  assert(aliases.size === bound, "one import for each sidecar annotation that binds a function");
  return out;
}

/** The phases table: every operation of the sidecar's, by name, with
 *  exactly the keys its kind has (`phasesRequired`), in that order,
 *  each the function its annotation binds; a skipped handle is
 *  `handle: null`. */
function phasesTable(operations: OperationShape[]): string {
  let out = `
export interface OperationPhases {
  route?: (req: any) => any | null;
  prefetch?: (ctx: any, db: any) => any;
  /** A status, or a status and a session. null: the request's handle
   *  is skipped. */
  handle?: ((ctx: any, db: any) => unknown) | null;
  /** The page, a string, or a list of html, js and signals. */
  render?: (ctx: any, page: any) => unknown;
}

export const phases = table<OperationPhases>({\n`;
  for (const operation of operations) {
    const keys: PhaseName[] = [];
    const bound: string[] = [];
    for (const phase of phasesRequired(operation.kind)) {
      const ann = operation.phases[phase];
      assert(ann !== undefined, `${operation.name} has its ${phase}`);
      assert(ann.has_body || (operation.kind === "request" && phase === "handle"),
        `${operation.name}: only a request's handle is skipped`);
      keys.push(phase);
      bound.push(`${phase}: ${ann.has_body ? bindingAlias(ann) : "null"}`);
    }
    assert(keys.join() === phasesRequired(operation.kind).join(),
      `${operation.name}: its keys are its kind's`);
    // A worker has no phase here: it is the one function of
    // `workerFunctions`.
    const entry = bound.length === 0 ? "{}" : `{ ${bound.join(", ")} }`;
    out += `  ${JSON.stringify(operation.name)}: ${entry},\n`;
  }
  return out + "});\n";
}

/** What every operation-keyed table is built with, in the generated
 *  module: an object with no prototype, so that a name that is not an
 *  operation (`constructor`) is undefined, frozen. */
const tableFunction = `
/** A table with no inherited keys: a name that is not in it is undefined. */
function table<T>(entries: Record<string, T>): Readonly<Record<string, T>> {
  return Object.freeze(Object.assign(Object.create(null), entries));
}
`;

export function runCodegen(args: CodegenArgs): void {

const { manifestPath, outputPath, opsRegistryPath, opsOutputPath } = args;
const projectDir = args.projectDir ?? process.cwd();

// Read manifest. `body_max` is there only when the project sets it
// (`body_max` in .tigerweb).
const manifest = manifestRead(manifestPath) as {
  build_digest?: unknown; run?: unknown; body_max?: number; annotations: unknown[];
};
// The copy of the handlers that runs: absent when the project writes
// none of the client's syntax, and the handlers run as they are.
if (manifest.run !== undefined && !projectPathIs(manifest.run)) {
  throw new Error(`manifest.json: its run \`${String(manifest.run)}\` is not a path inside ` +
    "the project");
}
const run = (manifest.run as string | undefined) ?? "";
const buildDigest = manifestBuildDigest(manifest.build_digest, manifestPath);
const annotations: unknown[] = manifest.annotations;
manifestAnnotationsCheck(annotations);
const operations = operationsOf(annotations);
// The sidecar's annotations: a native one is the server's.
const sidecarAnnotations = annotations.filter((ann) => ann.runtime === "sidecar");

// Build route table from match directives.
interface RouteEntry { operation: string; method: string; pattern: string; query_params: string[]; }
const routeTable: RouteEntry[] = [];
for (const ann of sidecarAnnotations) {
  if (ann.phase === "translate" && ann.route_match) {
    routeTable.push({
      operation: ann.operation,
      method: ann.route_match.method,
      pattern: ann.route_match.pattern,
      query_params: ann.route_match.query_params || [],
    });
  }
}

// Sort routes by specificity.
function routeSpecificity(pattern: string): number[] {
  if (pattern === "/") return [0];
  return pattern.slice(1).split("/").map(seg =>
    seg.startsWith(":") ? 0 : 1
  );
}

routeTable.sort((a, b) => {
  if (a.method !== b.method) return a.method < b.method ? -1 : 1;
  const specA = routeSpecificity(a.pattern);
  const specB = routeSpecificity(b.pattern);
  if (specA.length !== specB.length) return specB.length - specA.length;
  for (let i = 0; i < specA.length; i++) {
    if (specA[i] !== specB[i]) return specB[i] - specA[i];
  }
  return a.operation < b.operation ? -1 : 1;
});

// Generate output. Every string the manifest gives is written as
// JSON.stringify writes it: a quote or a backslash in a pattern is the
// pattern's, not the generated module's.
let out = `// Auto-generated by the TypeScript adapter — do not edit.
//
// The functions the annotations bind, the phases table, and the route
// table for the CALL/RESULT sidecar runtime. Generated from the
// annotation scanner's manifest.json.

`;
out += bindingImports(sidecarAnnotations, projectDir, outputPath, run);
out += tableFunction;
out += phasesTable(operations);
out += `
export interface RouteTableEntry {
  operation: string;
  method: string;
  pattern: string;
  query_params: string[];
}

export const routeTable: RouteTableEntry[] = [\n`;
for (const r of routeTable) {
  out += `  ${JSON.stringify(r)},\n`;
}
out += `];\n`;

// The project's body limit, for the sidecar to refuse at `route` what
// the server refuses (sidecar.ts). Written only when set: without it
// the sidecar has the framework's default.
if (manifest.body_max !== undefined) {
  if (!Number.isInteger(manifest.body_max)) {
    throw new Error(`manifest: body_max ${manifest.body_max} is not a number of bytes`);
  }
  out += `
/** \`body_max\` in .tigerweb: the most bytes of JSON a \`route\` may return. */
export const bodyMax = ${manifest.body_max};
`;
}

// The names each prefetch returns its queries under, in the order it
// makes them, as the scanner read them (annotation_body_checks.zig, "What a
// sidecar handler's `prefetch` may be"). The sidecar names the row sets
// of a request by this list.
interface PrefetchKeyInfo { key: string; mode: "query" | "queryAll"; }
const prefetchKeyMapData: Record<string, PrefetchKeyInfo[]> = {};
for (const ann of sidecarAnnotations) {
  if (ann.phase === "prefetch" && ann.keys) prefetchKeyMapData[ann.operation] = ann.keys;
}

// The queries the server runs itself, per operation, as the scanner
// extracted them. The sidecar checks the server's parameters against
// them (route_request.ts: prefetchParamsMatch).
const prefetchParamsData: Record<string, Array<{ params: unknown[] }>> = {};
for (const ann of sidecarAnnotations) {
  if (ann.phase === "prefetch" && ann.queries) prefetchParamsData[ann.operation] = ann.queries;
}

// Generate OperationValues from operations.json — ensures new operations
// are available to the sidecar runtime without editing a type by hand.
let opsJson: Record<string, number> = {};
if (opsRegistryPath) {
  try { opsJson = JSON.parse(readFileSync(opsRegistryPath, "utf-8")); } catch { /* no ops registry */ }
} else {
  // Fallback: look next to manifest, then next to output.
  try { opsJson = JSON.parse(readFileSync(resolve(dirname(resolve(manifestPath)), "operations.json"), "utf-8")); } catch {
    try { opsJson = JSON.parse(readFileSync(resolve(dirname(resolve(outputPath)), "operations.json"), "utf-8")); } catch { /* no ops registry */ }
  }
}
// JSON.parse makes `__proto__` a key of its own; the object literal
// written below would not.
for (const name of Object.keys(opsJson)) operationNameRefuse("operations.json", name);

// Generate Operation type union from operations.json — gives IDE type
// checking for new operations without editing a type by hand.
const opNames = Object.keys(opsJson).filter(k => k !== "root");
const opType = opNames.length > 0
  ? opNames.map(n => JSON.stringify(n)).join(" | ")
  : "string";

out += `
export interface PrefetchKeyInfo { key: string; mode: "query" | "queryAll"; }
export const prefetchKeyMap = table<PrefetchKeyInfo[]>(${JSON.stringify(prefetchKeyMapData)});
export const prefetchParams = table<Array<{ params: any[] }>>(${JSON.stringify(prefetchParamsData)});

// Generated from operations.json — always includes new operations.
export const OperationValues = table<number>(${JSON.stringify(opsJson)});
export type Operation = ${opType};
`;

// Worker functions — one entry per [worker] annotation, the table
// written whether or not there is one: the function, how long a run
// of it may take, the operation the framework submits when a run
// fails, and the operations its body names (each checked by
// `manifestAnnotationsCheck`).
out += `
export interface WorkerFunction {
  fn: (...args: any[]) => Promise<any>;
  /** How long a run may take, in milliseconds: \`// timeout\`. */
  timeout_ms: number;
  /** The operation submitted when a run fails: \`// failed\`. */
  failed: string;
  /** The operations its body names, \`operation.<name>(\`. */
  operations: readonly string[];
}

export const workerFunctions = table<WorkerFunction>({\n`;
for (const ann of sidecarAnnotations) {
  if (ann.phase !== "worker") continue;
  out += `  ${JSON.stringify(ann.operation)}: { fn: ${bindingAlias(ann)}, ` +
    `timeout_ms: ${ann.timeout_ms}, failed: ${JSON.stringify(ann.failed)}, ` +
    `operations: ${JSON.stringify(ann.operations)} },\n`;
}
out += `});\n`;

// The crons, by operation, with each one's interval in milliseconds.
// The server keeps the schedule; the sidecar needs to know only which
// operations are crons: it runs no `render` for one, and refuses at
// load one whose phases are not a prefetch and a handle (dispatch.ts,
// `registryCheck`).
const cronsData: Record<string, number> = {};
for (const ann of sidecarAnnotations) {
  if (ann.phase !== "cron") continue;
  if (!Number.isInteger(ann.every_ms)) {
    throw new Error(`manifest: cron ${ann.operation} has no every_ms`);
  }
  cronsData[ann.operation] = ann.every_ms as number;
}
out += `
/** The crons, by operation: each one's interval in milliseconds. */
export const crons = table<number>(${JSON.stringify(cronsData)});
`;

// The statuses of each operation with a handle, as the build read them
// in its returns, with "ok". The sidecar and the server hold what a
// handle returns to them (dispatch.ts, `sidecar_answer.zig`).
const statusesData: Record<string, string[]> = {};
for (const ann of sidecarAnnotations) {
  if (ann.phase !== "execute") continue;
  if (!Array.isArray(ann.statuses) || !ann.statuses.includes("ok")) {
    throw new Error(`manifest: the handle of ${ann.operation} has no statuses`);
  }
  statusesData[ann.operation] = ann.statuses;
}
out += `
/** The statuses each operation's handle may return, as the build read
 *  them: one it returns that is not here fails the operation. */
export const statuses = table<readonly string[]>(${JSON.stringify(statusesData)});
`;

// The build this table is of: the scanner's digest, as the manifest
// gives it.
out += `
/** The build this table was generated in: the scanner's digest of the
 *  project file the server is compiled with and of the manifest. The
 *  sidecar states it in READY; a server of another build refuses it. */
export const buildDigest = 0x${buildDigest}n;
`;

outputWrite(outputPath, out);
console.log(`Generated: ${outputPath}`);

// Generate operations.ts as a separate file (if output path given).
if (opsOutputPath && Object.keys(opsJson).length > 0) {
  const opNames = Object.keys(opsJson).filter(k => k !== "root");
  const opUnion = opNames.length > 0
    ? opNames.map(n => JSON.stringify(n)).join(" | ")
    : "string";
  const opsOut =
    `// Generated from operations.json — do not edit.\n` +
    `export type Operation = ${opUnion};\n` +
    `export const OperationValues: Record<string, number> = ${JSON.stringify(opsJson)};\n`;
  outputWrite(opsOutputPath, opsOut);
  console.log(`Generated: ${opsOutputPath}`);
}

} // end runCodegen
