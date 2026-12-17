// Tiger Web codegen — reads the annotation manifest from the scanner
// and generates handlers.generated.ts.
//
// Library function — called by bin/tigerweb-codegen.ts.
// Generates: one import per function an annotation binds, the phases
// table, route table, prefetch key map, OperationValues, worker
// functions, crons.
//
// An annotation binds the function under it, by the name the scanner
// read there (the manifest's `function`): `// [handle] .save_item` above
// `export function save(` makes `save` the handle of save_item. Nothing
// here looks a phase up by a fixed name, so two operations can share a
// file and one operation's phases can be in several.

import { readFileSync, writeFileSync } from "node:fs";
import { dirname, relative, resolve } from "node:path";
// The keys of the phases table, in the order it lists them: the ones
// the sidecar reads it by.
import { phaseNames, type PhaseName } from "./types.ts";

export interface CodegenArgs {
  manifestPath: string;
  outputPath: string;
  opsRegistryPath?: string;
  opsOutputPath?: string;
  /** The directory the manifest's `file`s are relative to: the
   *  project's, where the build runs. Default: the process's. */
  projectDir?: string;
}

export type ManifestPhase = "translate" | "prefetch" | "execute" | "render" | "worker" | "cron";

export interface ManifestAnnotation {
  phase: ManifestPhase;
  operation: string;
  file: string;
  /** Whether a function is under the annotation: false for a `[cron]`,
   *  which annotates none, and for a `[handle]` the project skipped. */
  has_body: boolean;
  /** The name of the function under the annotation; there exactly when
   *  `has_body` is true. */
  function?: string;
  route_match?: { method: string; pattern: string; query_params?: string[] };
  returns?: string;
  /** Prefetch only: the queries the server runs itself (one round trip). */
  queries?: Array<{ params: unknown[] }>;
  /** Prefetch only: the names its queries are returned under, in order. */
  keys?: Array<{ key: string; mode: "query" | "queryAll" }>;
  /** Cron only: its interval in milliseconds, its `// every` directive's. */
  every_ms?: number;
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

/** The annotation as the source writes it: `[route]` for `translate`,
 *  `[handle]` for `execute`. */
function annotationName(phase: ManifestPhase): string {
  return phase === "translate" ? "route" : phase === "execute" ? "handle" : phase;
}

const functionNamePattern = /^[A-Za-z_$][A-Za-z0-9_$]*$/;
const operationPattern = /^[a-z_][a-z0-9_]*$/;

/** Refuse a manifest the generated module could not be built from: one
 *  from a scanner that names no functions, an annotation twice, an
 *  operation that is not a name. The scanner refuses all of these; this
 *  is the codegen's check of what it was given. */
export function manifestAnnotationsCheck(annotations: ManifestAnnotation[]): void {
  const seen = new Set<string>();
  for (const ann of annotations) {
    const where = `[${annotationName(ann.phase)}] .${ann.operation} in ${ann.file}`;
    if (!Object.hasOwn(manifestPhaseKeys, ann.phase)) {
      throw new Error(`manifest: ${where}: \`${ann.phase}\` is not a phase`);
    }
    if (typeof ann.operation !== "string" || !operationPattern.test(ann.operation)) {
      throw new Error(`manifest: ${where}: the operation is not a name of lower-case letters, ` +
        "digits and underscores");
    }
    if (typeof ann.has_body !== "boolean") {
      throw new Error(`manifest: ${where}: has_body is not true or false`);
    }
    if (ann.has_body) {
      if (typeof ann.function !== "string" || !functionNamePattern.test(ann.function)) {
        throw new Error(`manifest: ${where} has a function and no name for it: ` +
          "the manifest is from an older tiger-web. Build again with this one");
      }
    } else if (ann.function !== undefined) {
      throw new Error(`manifest: ${where} has no function, and names one, \`${ann.function}\``);
    }
    // A worker is the function under its annotation; a cron annotates
    // none (the scanner's worker_check and cron_take).
    if (ann.phase === "worker" && !ann.has_body) {
      throw new Error(`manifest: ${where} has no function, and a worker is one`);
    }
    if (ann.phase === "cron" && ann.has_body) {
      throw new Error(`manifest: ${where} has a function, and a cron annotates none`);
    }
    const key = `${ann.phase} ${ann.operation}`;
    if (seen.has(key)) throw new Error(`manifest: ${where}: the annotation is there twice`);
    seen.add(key);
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

/** One import per annotation that binds a function, in the manifest's
 *  order: `import { save as handle__save_item } from "<path>";`, the
 *  path of src/save_item.ts relative to the generated file. */
function bindingImports(
  annotations: ManifestAnnotation[], projectDir: string, outputPath: string,
): string {
  const outputDir = dirname(resolve(outputPath));
  let out = "";
  for (const ann of annotations) {
    if (!ann.has_body) continue;
    let path = relative(outputDir, resolve(projectDir, ann.file));
    if (!path.startsWith(".")) path = "./" + path;
    out += `import { ${ann.function} as ${bindingAlias(ann)} } from ${JSON.stringify(path)};\n`;
  }
  return out;
}

/** The phases table: every operation the manifest names, by name, with
 *  the functions its annotations bind, in the order of `phaseNames`. A
 *  skipped handle has no `handle` key. */
function phasesTable(annotations: ManifestAnnotation[]): string {
  const operations = [...new Set(annotations.map((ann) => ann.operation))].sort();
  let out = `
export interface OperationPhases {
  route?: (req: any) => any | null;
  prefetch?: (msg: any, db: any) => any;
  handle?: (ctx: any, db: any) => string;
  render?: (ctx: any, db?: any) => string;
}

export const phases: Record<string, OperationPhases> = {\n`;
  for (const operation of operations) {
    const bound: string[] = [];
    for (const phase of phaseNames) {
      const ann = annotations.find((candidate) => candidate.operation === operation &&
        candidate.has_body && manifestPhaseKeys[candidate.phase] === phase);
      if (ann !== undefined) bound.push(`${phase}: ${bindingAlias(ann)}`);
    }
    out += `  ${JSON.stringify(operation)}: { ${bound.join(", ")} },\n`;
  }
  return out + "};\n";
}

export function runCodegen(args: CodegenArgs): void {

const { manifestPath, outputPath, opsRegistryPath, opsOutputPath } = args;
const projectDir = args.projectDir ?? process.cwd();

// Read manifest. `body_max` is there only when the project sets it
// (`body_max` in .tigerweb).
const manifest: { body_max?: number; annotations: ManifestAnnotation[] } = JSON.parse(
  readFileSync(manifestPath, "utf-8")
);
if (!Array.isArray(manifest.annotations)) {
  throw new Error(`manifest: ${manifestPath} has no annotations`);
}
manifestAnnotationsCheck(manifest.annotations);

// Build route table from match directives.
interface RouteEntry { operation: string; method: string; pattern: string; query_params: string[]; }
const routeTable: RouteEntry[] = [];
for (const ann of manifest.annotations) {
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

// Generate output.
let out = `// Auto-generated by the TypeScript adapter — do not edit.
//
// The functions the annotations bind, the phases table, and the route
// table for the CALL/RESULT sidecar runtime. Generated from the
// annotation scanner's manifest.json.

`;
out += bindingImports(manifest.annotations, projectDir, outputPath);
out += phasesTable(manifest.annotations);
out += `
export interface RouteTableEntry {
  operation: string;
  method: string;
  pattern: string;
  query_params: string[];
}

export const routeTable: RouteTableEntry[] = [\n`;
for (const r of routeTable) {
  const qp = r.query_params.length > 0
    ? `[${r.query_params.map((q: string) => `'${q}'`).join(', ')}]`
    : `[]`;
  out += `  { operation: '${r.operation}', method: '${r.method}', pattern: '${r.pattern}', query_params: ${qp} },\n`;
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
for (const ann of manifest.annotations) {
  if (ann.phase === "prefetch" && ann.keys) prefetchKeyMapData[ann.operation] = ann.keys;
}

// The queries the server runs itself, per operation, as the scanner
// extracted them. The sidecar checks the server's parameters against
// them (route_request.ts: prefetchParamsMatch).
const prefetchParamsData: Record<string, Array<{ params: unknown[] }>> = {};
for (const ann of manifest.annotations) {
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

// Generate Operation type union from operations.json — gives IDE type
// checking for new operations without editing a type by hand.
const opNames = Object.keys(opsJson).filter(k => k !== "root");
const opType = opNames.length > 0
  ? opNames.map(n => `"${n}"`).join(" | ")
  : "string";

out += `
export interface PrefetchKeyInfo { key: string; mode: "query" | "queryAll"; }
export const prefetchKeyMap: Record<string, PrefetchKeyInfo[]> = ${JSON.stringify(prefetchKeyMapData)};
export const prefetchParams: Record<string, Array<{ params: any[] }>> = ${JSON.stringify(prefetchParamsData)};

// Generated from operations.json — always includes new operations.
export const OperationValues: Record<string, number> = ${JSON.stringify(opsJson)};
export type Operation = ${opType};
`;

// Worker functions — one entry per [worker] annotation.
const workerAnnotations = manifest.annotations.filter(a => a.phase === "worker");
if (workerAnnotations.length > 0) {
  out += `
export interface WorkerFunction {
  fn: (...args: any[]) => Promise<any>;
  returns: string;
}

export const workerFunctions: Record<string, WorkerFunction> = {\n`;
  for (const ann of workerAnnotations) {
    out += `  ${JSON.stringify(ann.operation)}: { fn: ${bindingAlias(ann)}, ` +
      `returns: '${ann.returns || ''}' },\n`;
  }
  out += `};\n`;
}

// The crons, by operation, with each one's interval in milliseconds.
// The server keeps the schedule; the sidecar needs to know only which
// operations are crons: it runs no `render` for one, and refuses at
// load a cron module that has a `route` or `render`, or lacks a
// `prefetch` or `handle` (sidecar.ts).
const cronsData: Record<string, number> = {};
for (const ann of manifest.annotations) {
  if (ann.phase !== "cron") continue;
  if (!Number.isInteger(ann.every_ms)) {
    throw new Error(`manifest: cron ${ann.operation} has no every_ms`);
  }
  cronsData[ann.operation] = ann.every_ms as number;
}
out += `
/** The crons, by operation: each one's interval in milliseconds. */
export const crons: Record<string, number> = ${JSON.stringify(cronsData)};
`;

writeFileSync(outputPath, out);
console.log(`Generated: ${outputPath}`);

// Generate operations.ts as a separate file (if output path given).
if (opsOutputPath && Object.keys(opsJson).length > 0) {
  const opNames = Object.keys(opsJson).filter(k => k !== "root");
  const opUnion = opNames.length > 0
    ? opNames.map(n => `"${n}"`).join(" | ")
    : "string";
  const opsOut =
    `// Generated from operations.json — do not edit.\n` +
    `export type Operation = ${opUnion};\n` +
    `export const OperationValues: Record<string, number> = ${JSON.stringify(opsJson)};\n`;
  writeFileSync(opsOutputPath, opsOut);
  console.log(`Generated: ${opsOutputPath}`);
}

} // end runCodegen
