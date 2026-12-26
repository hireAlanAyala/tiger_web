// An annotation binds the function under it (docs: the phase-binding
// design): `// [handle] .save_item` above `export function save(` makes
// `save` the operation's handle, whatever the function is called.
//
// Each case builds a project in a directory of its own: a hand-written
// tigerweb/manifest.json (the scanner's, with each annotation's
// `function`) and the handler files. It runs the codegen, imports the
// module it generated, and answers CALLs with the sidecar's dispatch.
//
// Run: npx tsx packages/ts/test/binding_test.ts

import {
  closeSync, existsSync, mkdtempSync, mkdirSync, openSync, readFileSync, rmSync, symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { CodegenSetupError, codegenFailureSay, runCodegen } from "../src/codegen.ts";
import {
  generatedLoad, registryCheck, registryFrom, sidecarDispatch, submittedOf,
} from "../src/dispatch.ts";
import { replayAnswer } from "../src/replay.ts";
import { buildCallFrame, operation_context_size, ResultFlag } from "../src/protocol_generated.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();
/** This package, which a project imports as "tigerweb-node". */
const sdkRoot = fileURLToPath(new URL("..", import.meta.url));

/** A project in a directory of its own: `files` by their path in it,
 *  and a package.json that makes its files modules, as a project's
 *  does (`"type": "module"`, the scaffold's and the example's). */
function projectMake(files: Record<string, string>, type: "module" | "commonjs" = "module"): string {
  const project = mkdtempSync(join(tmpdir(), "tigerweb-binding-test-"));
  const all = { "package.json": JSON.stringify({ private: true, type }), ...files };
  for (const [path, text] of Object.entries(all)) {
    mkdirSync(dirname(join(project, path)), { recursive: true });
    writeFileSync(join(project, path), text);
  }
  return project;
}

/** Generate the project's tigerweb/handlers.generated.ts. `projectDir`
 *  given, or (`cwd`) left to its default, the process's directory, run
 *  from the project's as the build does. */
function codegen(project: string, how: "projectDir" | "cwd" = "projectDir"): string {
  const outputPath = join(project, "tigerweb/handlers.generated.ts");
  const args = {
    manifestPath: join(project, "tigerweb/manifest.json"),
    outputPath,
    opsRegistryPath: join(project, "tigerweb/operations.json"),
  };
  if (how === "projectDir") {
    runCodegen({ ...args, projectDir: project });
    return outputPath;
  }
  const cwd = process.cwd();
  process.chdir(project);
  try {
    runCodegen(args);
  } finally {
    process.chdir(cwd);
  }
  return outputPath;
}

/** Generate the project's handlers and import the generated module. */
async function generate(project: string, how: "projectDir" | "cwd" = "projectDir"): Promise<any> {
  return import(pathToFileURL(codegen(project, how)).href);
}

/** Import one of the project's own files, as the generated module does. */
async function projectImport(project: string, path: string): Promise<any> {
  return import(pathToFileURL(join(project, path)).href);
}

/** A manifest annotation as the scanner writes one: a function under it
 *  is named; a `[cron]` or a skipped `[handle]` names none. */
function annotation(
  phase: string, operation: string, file: string, fn: string | null,
  extra: Record<string, unknown> = {},
): Record<string, unknown> {
  const bound = fn === null ? { has_body: false } : { has_body: true, function: fn };
  const statuses = phase === "execute" ? { statuses: ["ok"] } : {};
  return { phase, operation, file, runtime: "sidecar", ...bound, ...statuses, ...extra };
}

/** The build digest these tests' manifests give: the scanner's is of the
 *  project file and the manifest; the codegen copies it as it is. */
const buildDigestText = "00000000000000000000000000000001";

/** The project's manifest and operation numbers, for these annotations. */
function manifestFiles(annotations: Array<Record<string, unknown>>): Record<string, string> {
  const operations: Record<string, number> = {};
  for (const ann of annotations) {
    if (ann === null) continue;
    const operation = ann.operation as string;
    if (!Object.hasOwn(operations, operation)) {
      operations[operation] = Object.keys(operations).length + 1;
    }
  }
  return {
    "tigerweb/manifest.json": JSON.stringify({ build_digest: buildDigestText, annotations }),
    "tigerweb/operations.json": JSON.stringify(operations),
  };
}

/** What `fn` threw, or "" when it returned. */
async function thrown(fn: () => unknown): Promise<string> {
  try {
    await fn();
  } catch (e: any) {
    return String(e?.message ?? e);
  }
  return "";
}

/** A handle_render CALL frame of the operation numbered `operationValue`,
 *  the route already run: the context, then [operation:2][id:16]
 *  [route_len:2][params_len:2][body_len:2][body][row_set_count:1]
 *  [row_sets]. */
function handleRenderFrame(
  requestId: bigint, operationValue: number, body: string,
  who: "request" | "cron" | "submitted" = "request", rowSets: Buffer[] = [],
): Uint8Array {
  const bodyBytes = encoder.encode(body);
  const rows = Buffer.concat(rowSets);
  const args = Buffer.alloc(
    operation_context_size + 2 + 16 + 2 + 2 + 2 + bodyBytes.length + 1 + rows.length);
  let pos = contextWrite(args, who === "request");
  pos = args.writeUInt16BE(operationValue, pos);
  args[pos] = 0x07; pos += 16; // the id
  pos += 2 + 2; // no route, no parameters
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos); pos += bodyBytes.length;
  args[pos] = rowSets.length; pos += 1;
  rows.copy(args, pos);
  const frame = new Uint8Array(11 + 13 + args.length);
  return frame.subarray(0, buildCallFrame(frame, requestId, "handle_render", args));
}

/** A row set of one row: one column, an integer. As the row format
 *  writes it: [column_count:2][name_len:2][name][row_count:4]
 *  [tag 0x01][i64 LE]. */
function rowSetInteger(name: string, value: number): Buffer {
  const set = Buffer.alloc(2 + 2 + name.length + 4 + 1 + 8);
  let pos = set.writeUInt16BE(1, 0);
  pos = set.writeUInt16BE(name.length, pos);
  pos += set.write(name, pos);
  pos = set.writeUInt32BE(1, pos);
  set[pos] = 0x01; pos += 1;
  set.writeBigInt64LE(BigInt(value), pos);
  return set;
}

/** The operation's context at the start of a CALL's args: its time, a
 *  visitor when it is a request's (a cron's run and a submitted
 *  operation have none), and its seed. Returns where the args after it
 *  begin. */
function contextWrite(args: Buffer, visitor: boolean): number {
  args.writeBigUInt64BE(1_765_000_000_123n, 0);
  if (visitor) args[8] = 0xab;
  args.fill(0x5e, 40, 72); // the seed
  return operation_context_size;
}

/** A route_prefetch CALL frame: the context, then [method:1]
 *  [path_len:2][path][body_len:2][body]. The method is POST (2). */
function routePrefetchFrame(requestId: bigint, path: string, body: string): Uint8Array {
  const pathBytes = encoder.encode(path);
  const bodyBytes = encoder.encode(body);
  const args = Buffer.alloc(operation_context_size + 1 + 2 + pathBytes.length + 2 + bodyBytes.length);
  let pos = contextWrite(args, true);
  args[pos] = 2; pos += 1;
  pos = args.writeUInt16BE(pathBytes.length, pos);
  args.set(pathBytes, pos); pos += pathBytes.length;
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos);
  const frame = new Uint8Array(11 + 14 + args.length);
  return frame.subarray(0, buildCallFrame(frame, requestId, "route_prefetch", args));
}

/** A submitted_prefetch CALL frame: the context (no visitor), then
 *  [operation:2][id:16][body_len:2][body]. */
function submittedPrefetchFrame(
  requestId: bigint, operationValue: number, body: string,
): Uint8Array {
  const bodyBytes = encoder.encode(body);
  const args = Buffer.alloc(operation_context_size + 2 + 16 + 2 + bodyBytes.length);
  let pos = contextWrite(args, false);
  pos = args.writeUInt16BE(operationValue, pos);
  args[pos] = 0x07; pos += 16; // the id
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos);
  const frame = new Uint8Array(11 + 18 + args.length);
  return frame.subarray(0, buildCallFrame(frame, requestId, "submitted_prefetch", args));
}

/** A worker's annotation, with what the scanner writes of it: its
 *  timeout, its failure operation and the operations its body names. */
function workerAnnotation(
  operation: string, file: string, fn: string | null, failed: string,
  operations: string[] = [], extra: Record<string, unknown> = {},
): Record<string, unknown> {
  return annotation("worker", operation, file, fn,
    { timeout_ms: 30000, failed, operations, ...extra });
}

/** The prefetch and handle of an operation a worker submits, in `file`,
 *  named after `prefix`; its prefetch makes the queries `keys` names. */
function submitted(
  operation: string, file: string, prefix: string, keys: string[] = [],
): Array<Record<string, unknown>> {
  const declared = keys.map((key) => ({ key, mode: "query" }));
  return [
    annotation("prefetch", operation, file, `${prefix}Reads`, { keys: declared }),
    annotation("execute", operation, file, `${prefix}Save`),
  ];
}

/** What a handle answer says: its flag, status, write count, and the
 *  whole RESULT as text (the page is at its end). Layout after the
 *  flag: [status_len:2 BE][status][session:1][keep:1][write_count:1]... */
function answerRead(result: Uint8Array): {
  flag: number; status: string; writeCount: number; text: string;
} {
  const data = Buffer.from(result.subarray(10));
  const flag = result[9];
  if (flag !== ResultFlag.success) {
    // A failure's text is after its class (protocol 26).
    const text = flag === ResultFlag.failure ? data.subarray(1) : data;
    return { flag, status: "", writeCount: -1, text: decoder.decode(text) };
  }
  const statusLength = data.readUInt16BE(0);
  const status = decoder.decode(data.subarray(2, 2 + statusLength));
  return { flag, status, writeCount: data[2 + statusLength + 2], text: decoder.decode(data) };
}

const reports: string[] = [];
const report = (reason: string) => { reports.push(reason); };

// --- The reproduction: a [handle] bound to a function named `save`.
// Generated from the project's directory, as the build runs it (no
// projectDir: the process's). Before annotations named their functions,
// this answered "ok" with no write and no page.
{
  console.log("a [handle] above a function that is not named `handle`:");
  const project = projectMake({
    ...manifestFiles([
      annotation("translate", "save_item", "src/save_item.ts", "accept",
        { route_match: { method: "post", pattern: "/items" }, live: false }),
      annotation("prefetch", "save_item", "src/save_item.ts", "reads", { keys: [] }),
      annotation("execute", "save_item", "src/save_item.ts", "save", { statuses: ["ok"] }),
      annotation("render", "save_item", "src/save_item.ts", "page"),
    ]),
    "src/save_item.ts": `
// [route] .save_item
// match POST /items
export function accept(req) { return { data: JSON.parse(req.body) }; }

// [prefetch] .save_item
export function reads(ctx, db) { return {}; }

// [handle] .save_item
export function save(ctx, db) {
  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", ctx.id, ctx.data.name);
  return "ok";
}

// [render] .save_item
export function page(ctx, page) { page.html("<p>saved " + ctx.data.name + "</p>"); }
`,
  });
  const generated = await generate(project, "cwd");
  const fixture = await projectImport(project, "src/save_item.ts");
  const answer = sidecarDispatch(registryFrom(generated), report);
  const result = answerRead(replayAnswer(answer, handleRenderFrame(1n, 1, "{\"name\":\"pear\"}")));
  rmSync(project, { recursive: true });
  console.log(`  answer: flag ${result.flag}, status "${result.status}", ` +
    `${result.writeCount} writes, page ${result.text.includes("<p>saved pear</p>") ? "rendered" : "missing"}`);
  check("the handle's write is answered", result.flag === ResultFlag.success &&
    result.writeCount === 1, `${result.writeCount} writes`);
  check("the render's page is answered", result.text.includes("<p>saved pear</p>"), result.text);
  const phases = generated.phases.save_item;
  check("each phase is the function under its annotation", phases.route === fixture.accept &&
    phases.prefetch === fixture.reads && phases.handle === fixture.save &&
    phases.render === fixture.page);
  check("the phases are listed in order: route, prefetch, handle, render",
    Object.keys(phases).join() === "route,prefetch,handle,render", Object.keys(phases).join());
}

/** The route and prefetch of a request a case reaches only through
 *  handle_render with the route already run: a request has all four
 *  phases. In `file`, named after `prefix`. */
function unrouted(operation: string, file: string, prefix: string): Array<Record<string, unknown>> {
  return [
    annotation("translate", operation, file, `${prefix}Accept`, { live: false }),
    annotation("prefetch", operation, file, `${prefix}Reads`, { keys: [] }),
  ];
}

/** Their functions, as `unrouted` names them. */
function unroutedSource(operation: string, prefix: string): string {
  return `
// [route] .${operation}
export function ${prefix}Accept(req) { return null; }

// [prefetch] .${operation}
export function ${prefix}Reads(ctx, db) { return {}; }
`;
}

// --- Two operations in one file: each answers with its own writes and page.
{
  console.log("two operations in one file:");
  const file = "src/pair.ts";
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("pair_left", file, "left"),
      annotation("execute", "pair_left", file, "leftSave"),
      annotation("render", "pair_left", file, "leftPage"),
      ...unrouted("pair_right", file, "right"),
      annotation("execute", "pair_right", file, "rightSave"),
      annotation("render", "pair_right", file, "rightPage"),
    ]),
    [file]: unroutedSource("pair_left", "left") + unroutedSource("pair_right", "right") + `
// [handle] .pair_left
export function leftSave(ctx, db) {
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  return "ok";
}

// [render] .pair_left
export function leftPage(ctx, page) { page.html("<p>left</p>"); }

// [handle] .pair_right
export function rightSave(ctx, db) {
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  return "ok";
}

// [render] .pair_right
export function rightPage(ctx, page) { page.html("<p>right</p>"); }
`,
  });
  const answer = sidecarDispatch(registryFrom(await generate(project)), report);
  const left = answerRead(replayAnswer(answer, handleRenderFrame(2n, 1, "")));
  const right = answerRead(replayAnswer(answer, handleRenderFrame(3n, 2, "")));
  rmSync(project, { recursive: true });
  check("the first operation: its one write and its page", left.writeCount === 1 &&
    left.text.endsWith("<p>left</p>"), `${left.writeCount} ${left.text}`);
  check("the second operation: its two writes and its page", right.writeCount === 2 &&
    right.text.endsWith("<p>right</p>"), `${right.writeCount} ${right.text}`);
}

// --- One operation's phases in two files: all of them run.
{
  console.log("one operation's phases in two files:");
  const project = projectMake({
    ...manifestFiles([
      annotation("translate", "split_note", "src/split_a.ts", "accept",
        { route_match: { method: "post", pattern: "/notes" }, live: false }),
      annotation("prefetch", "split_note", "src/split_a.ts", "reads",
        { keys: [{ key: "note", mode: "query" }] }),
      annotation("execute", "split_note", "src/split_b.ts", "save"),
      annotation("render", "split_note", "src/split_b.ts", "page"),
    ]),
    "src/split_a.ts": `
// [route] .split_note
// match POST /notes
export function accept(req) { return { data: { name: "fig" } }; }

// [prefetch] .split_note
export function reads(ctx, db) {
  return { note: db.query("SELECT id FROM notes WHERE name = ?1", ctx.data.name) };
}
`,
    "src/split_b.ts": `
// [handle] .split_note
export function save(ctx, db) {
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  return "ok";
}

// [render] .split_note
export function page(ctx, page) { page.html("<p>split " + ctx.data.name + " " + ctx.prefetched.note.id + "</p>"); }
`,
  });
  const answer = sidecarDispatch(registryFrom(await generate(project)), report);
  // A copy: the next CALL's answer is built in the same buffer.
  const routed = Uint8Array.from(replayAnswer(answer, routePrefetchFrame(4n, "/notes", "{}")));
  const routedText = decoder.decode(routed.subarray(10));
  const handled = answerRead(replayAnswer(answer,
    handleRenderFrame(5n, 1, "{\"name\":\"fig\"}", "request", [rowSetInteger("id", 7)])));
  rmSync(project, { recursive: true });
  check("route_prefetch: the route in one file accepted", routed[9] === ResultFlag.success,
    `flag ${routed[9]} ${routedText}`);
  check("route_prefetch: the prefetch beside it declared its query",
    routedText.includes("SELECT id FROM notes WHERE name = ?1") && routedText.includes("fig"),
    routedText);
  check("handle_render: the handle and render in the other file ran",
    handled.writeCount === 1 && handled.text.endsWith("<p>split fig 7</p>"),
    `${handled.writeCount} ${handled.text}`);
}

// --- Two files that export `handle`, for two operations: no clash.
{
  console.log("two files that both export `handle`:");
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("one", "src/one.ts", "one"),
      annotation("execute", "one", "src/one.ts", "handle"),
      annotation("render", "one", "src/one.ts", "render"),
      ...unrouted("two", "src/two.ts", "two"),
      annotation("execute", "two", "src/two.ts", "handle"),
      annotation("render", "two", "src/two.ts", "render"),
    ]),
    "src/one.ts": unroutedSource("one", "one") + `
// [handle] .one
export function handle(ctx, db) { db.execute("INSERT INTO t (id) VALUES (?1)", ctx.id); return "ok"; }
// [render] .one
export function render(ctx, page) { page.html("<p>one</p>"); }
`,
    "src/two.ts": unroutedSource("two", "two") + `
// [handle] .two
export function handle(ctx, db) { return "ok"; }
// [render] .two
export function render(ctx, page) { page.html("<p>two</p>"); }
`,
  });
  const generated = await generate(project);
  const one = await projectImport(project, "src/one.ts");
  const two = await projectImport(project, "src/two.ts");
  const answer = sidecarDispatch(registryFrom(generated), report);
  const first = answerRead(replayAnswer(answer, handleRenderFrame(6n, 1, "")));
  const second = answerRead(replayAnswer(answer, handleRenderFrame(7n, 2, "")));
  rmSync(project, { recursive: true });
  check("each operation's handle is its own file's", generated.phases.one.handle === one.handle &&
    generated.phases.two.handle === two.handle && one.handle !== two.handle);
  check("each answers with its own writes and page", first.writeCount === 1 &&
    first.text.endsWith("<p>one</p>") && second.writeCount === 0 &&
    second.text.endsWith("<p>two</p>"), `${first.text} | ${second.text}`);
}

// --- A function named `handle` that no annotation binds, beside the
// bound one: the decoy never runs.
{
  console.log("an unannotated `handle` beside the bound one:");
  const file = "src/decoy.ts";
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("save_decoy", file, "decoy"),
      annotation("execute", "save_decoy", file, "save"),
      annotation("render", "save_decoy", file, "page"),
    ]),
    [file]: unroutedSource("save_decoy", "decoy") + `
export const calls = { decoy: 0, save: 0 };

// Not annotated: the name the framework once called.
export function handle(ctx, db) { calls.decoy += 1; return "decoy"; }

// [handle] .save_decoy
export function save(ctx, db) { calls.save += 1; return "ok"; }

// [render] .save_decoy
export function page(ctx, page) { page.html("<p>" + ctx.status + "</p>"); }
`,
  });
  const generated = await generate(project);
  const fixture = await projectImport(project, file);
  const answer = sidecarDispatch(registryFrom(generated), report);
  const result = answerRead(replayAnswer(answer, handleRenderFrame(20n, 1, "")));
  rmSync(project, { recursive: true });
  check("the bound handle ran, the decoy did not", fixture.calls.save === 1 &&
    fixture.calls.decoy === 0, JSON.stringify(fixture.calls));
  check("answered by the bound handle's status", result.status === "ok" &&
    result.text.endsWith("<p>ok</p>"), `${result.status} ${result.text}`);
}

// --- A skipped handle: `handle: null`, "ok", nothing written, the page rendered.
{
  console.log("a skipped handle:");
  const file = "src/show_page.ts";
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("show_page", file, "show"),
      annotation("execute", "show_page", file, null),
      annotation("render", "show_page", file, "page"),
    ]),
    [file]: unroutedSource("show_page", "show") + `
// [handle] .show_page
// [render] .show_page
export function page(ctx, page) { page.html("<p>" + ctx.status + "</p>"); }
`,
  });
  const generated = await generate(project);
  const answer = sidecarDispatch(registryFrom(generated), report);
  const result = answerRead(replayAnswer(answer, handleRenderFrame(8n, 1, "")));
  rmSync(project, { recursive: true });
  check("the phases table has its handle, null",
    "handle" in generated.phases.show_page && generated.phases.show_page.handle === null &&
      Object.keys(generated.phases.show_page).join() === "route,prefetch,handle,render",
    Object.keys(generated.phases.show_page).join());
  check("answered ok, nothing written, its page rendered", result.flag === ResultFlag.success &&
    result.status === "ok" && result.writeCount === 0 && result.text.endsWith("<p>ok</p>"),
    `${result.status} ${result.writeCount} ${result.text}`);
}

// --- A worker under another name, and the operations it submits.
{
  console.log("a worker that is not named after its operation:");
  const file = "src/send_note.ts";
  const project = projectMake({
    ...manifestFiles([
      workerAnnotation("send_note", file, "deliver", "note_failed", ["note_sent"],
        { timeout_ms: 45000 }),
      ...submitted("note_sent", file, "sent", ["note"]),
      ...submitted("note_failed", file, "failed"),
    ]),
    [file]: `
import { action } from "tigerweb-node";

// [worker] .send_note
// timeout 45s
// failed .note_failed
export async function deliver(ctx, db) { action.note_sent(ctx.id, { at: 1 }); }

// [prefetch] .note_sent
export function sentReads(ctx, db) {
  return { note: db.query("SELECT id FROM notes WHERE id = ?1 AND at = ?2", ctx.id, ctx.data.at) };
}

// [handle] .note_sent
export function sentSave(ctx, db) {
  db.execute("UPDATE notes SET sent = 1 WHERE id = ?1", ctx.id);
  return "ok";
}

// [prefetch] .note_failed
export function failedReads(ctx, db) { return {}; }

// [handle] .note_failed
export function failedSave(ctx, db) {
  db.execute("UPDATE notes SET failed = ?2 WHERE id = ?1", ctx.id, ctx.data.ended);
  return "ok";
}
`,
  });
  // The project imports the SDK by its name, as a project does.
  mkdirSync(join(project, "node_modules"));
  symlinkSync(sdkRoot, join(project, "node_modules/tigerweb-node"), "dir");
  const generated = await generate(project);
  const fixture = await projectImport(project, file);
  const answer = sidecarDispatch(registryFrom(generated), report);
  const prefetched = replayAnswer(answer, submittedPrefetchFrame(9n, 2, "{\"at\":1}"));
  const declared = decoder.decode(prefetched);
  const handled = answerRead(replayAnswer(answer, handleRenderFrame(10n, 2, "{\"at\":1}",
    "submitted", [rowSetInteger("id", 7)])));
  const failure = answerRead(replayAnswer(answer, handleRenderFrame(11n, 3,
    "{\"worker\":\"send_note\",\"ended\":\"threw\",\"data\":{}}", "submitted")));
  rmSync(project, { recursive: true });
  check("the worker is the function under [worker], and has no phases",
    generated.workerFunctions.send_note.fn === fixture.deliver &&
    Object.keys(generated.phases.send_note).length === 0);
  const worker = generated.workerFunctions.send_note;
  check("its timeout, failure operation and operations, as the manifest has them",
    worker.timeout_ms === 45000 && worker.failed === "note_failed" &&
    JSON.stringify(worker.operations) === "[\"note_sent\"]", JSON.stringify(worker));
  check("an operation it names is a prefetch and a handle, the functions under them",
    generated.phases.note_sent.prefetch === fixture.sentReads &&
    generated.phases.note_sent.handle === fixture.sentSave &&
    Object.keys(generated.phases.note_sent).join() === "prefetch,handle");
  check("its failure operation too",
    Object.keys(generated.phases.note_failed).join() === "prefetch,handle");
  check("the submitted prefetch declares its query, from the id and data",
    prefetched[9] === ResultFlag.success && declared.includes("AND at = ?2"), declared);
  check("the submitted handle writes, and renders nothing",
    handled.flag === ResultFlag.success && handled.writeCount === 1 && handled.text.endsWith("\0"),
    `${handled.flag} ${handled.writeCount} ${handled.text}`);
  check("the failure operation's handle is given the failure data",
    failure.flag === ResultFlag.success && failure.writeCount === 1 &&
    failure.text.includes("threw"), `${failure.flag} ${failure.text}`);
}

// --- An operation a worker names that has a route is a request: it is
// asked for by a browser, and submitted by the worker.
{
  console.log("a worker's target that has a route:");
  const file = "src/refund.ts";
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("refund", file, "refund"),
      annotation("execute", "refund", file, "save"),
      annotation("render", "refund", file, "page"),
      workerAnnotation("check_refund", file, "check", "refund_failed", ["refund"]),
      ...submitted("refund_failed", file, "failed"),
    ]),
    [file]: unroutedSource("refund", "refund") + `
// [handle] .refund
export function save(ctx, db) {
  db.execute("UPDATE r SET done = 1 WHERE id = ?1", ctx.id);
  return "ok";
}
// [render] .refund
export function page(ctx, page) { page.html("<p>refund</p>"); }
// [worker] .check_refund
export async function check(ctx, db) {}
// [prefetch] .refund_failed
export function failedReads(ctx, db) { return {}; }
// [handle] .refund_failed
export function failedSave(ctx, db) { return "ok"; }
`,
  });
  const generated = await generate(project);
  rmSync(project, { recursive: true });
  const answer = sidecarDispatch(registryFrom(generated), report);
  const asked = answerRead(replayAnswer(answer, handleRenderFrame(12n, 1, "")));
  const submittedRun = answerRead(replayAnswer(answer,
    handleRenderFrame(13n, 1, "", "submitted")));
  check("it has the four phases of a request",
    Object.keys(generated.phases.refund).join() === "route,prefetch,handle,render");
  check("asked for by a browser, it renders", asked.flag === ResultFlag.success &&
    asked.text.endsWith("<p>refund</p>"), asked.text);
  check("submitted, it writes and renders nothing", submittedRun.flag === ResultFlag.success &&
    submittedRun.writeCount === 1 && !submittedRun.text.includes("<p>"), submittedRun.text);
}

// --- A cron's prefetch and handle, bound by their annotations.
{
  console.log("a cron:");
  const file = "src/sweep.ts";
  const project = projectMake({
    ...manifestFiles([
      annotation("cron", "sweep", file, null, { every_ms: 60000 }),
      annotation("prefetch", "sweep", file, "gather", { keys: [] }),
      annotation("execute", "sweep", file, "sweepAll"),
    ]),
    [file]: `
// [cron] .sweep
// every 1m

// [prefetch] .sweep
export function gather(ctx, db) { return {}; }

// [handle] .sweep
export function sweepAll(ctx, db) { db.execute("DELETE FROM codes WHERE expires < ?1", ctx.now); return "ok"; }
`,
  });
  const generated = await generate(project);
  const fixture = await projectImport(project, file);
  const answer = sidecarDispatch(registryFrom(generated), report);
  const result = answerRead(replayAnswer(answer, handleRenderFrame(10n, 1, "", "cron")));
  rmSync(project, { recursive: true });
  check("the cron's prefetch and handle are the functions under them",
    generated.phases.sweep.prefetch === fixture.gather &&
    generated.phases.sweep.handle === fixture.sweepAll &&
    Object.keys(generated.phases.sweep).join() === "prefetch,handle");
  check("the crons table has it", generated.crons.sweep === 60000);
  check("its run writes, and renders nothing", result.flag === ResultFlag.success &&
    result.writeCount === 1, `${result.flag} ${result.text}`);
}

// --- An operation of the project with no handlers in this sidecar: a
// native one, or one the sidecar's table is older than. Its CALL fails,
// naming it, and is not answered "ok" with an empty page.
{
  console.log("an operation with no handlers in this sidecar:");
  const file = "src/here.ts";
  const project = projectMake({
    "tigerweb/manifest.json": JSON.stringify({ build_digest: buildDigestText, annotations: [
      ...unrouted("here", file, "here"),
      annotation("execute", "here", file, null),
      annotation("render", "here", file, "page"),
      // A native operation: the server's, not imported here.
      { ...annotation("execute", "native_op", "handlers/native.zig", "handle"), runtime: "native" },
    ] }),
    "tigerweb/operations.json": JSON.stringify({ root: 0, here: 1, native_op: 2, constructor: 3 }),
    [file]: unroutedSource("here", "here") + `
// [handle] .here
// [render] .here
export function page(ctx, page) { page.html("<p>here</p>"); }
`,
  });
  const generated = await generate(project);
  const text = readFileSync(join(project, "tigerweb/handlers.generated.ts"), "utf-8");
  rmSync(project, { recursive: true });
  reports.length = 0;
  const answer = sidecarDispatch(registryFrom(generated), report);
  const native = answerRead(Uint8Array.from(replayAnswer(answer, handleRenderFrame(11n, 2, ""))));
  check("a native operation's CALL fails, naming it", native.flag === ResultFlag.failure &&
    native.text === "action native_op has no handlers in this sidecar", native.text);
  check("a native annotation is not imported, and has no phases",
    !text.includes("native.zig") && !text.includes("__native_op"), text);
  const named = answerRead(Uint8Array.from(replayAnswer(answer, handleRenderFrame(12n, 3, ""))));
  check("`constructor`, an operation with no handlers: not Object's, and refused",
    generated.phases.constructor === undefined && named.flag === ResultFlag.failure &&
      named.text === "action constructor has no handlers in this sidecar", named.text);
  const submittedRun = answerRead(replayAnswer(answer, submittedPrefetchFrame(13n, 2, "{}")));
  check("a submitted_prefetch of it fails: no worker names it",
    submittedRun.flag === ResultFlag.failure &&
    submittedRun.text === "submitted_prefetch: no worker names native_op", submittedRun.text);
  check("the operation it has still answers", answerRead(
    replayAnswer(answer, handleRenderFrame(14n, 1, ""))).text.endsWith("<p>here</p>"));
}

// --- What the codegen refuses in a manifest.
{
  console.log("the codegen refuses:");
  const file = "src/x.ts";
  const outside = ["..", "outside.ts"].join("/");
  const refusals: Array<[string, Array<unknown>, string]> = [
    ["has_body that is not true or false",
      [{ ...annotation("render", "x", file, "page"), has_body: "yes" }],
      "manifest: [render] .x in src/x.ts: has_body is not true or false"],
    ["a function and no name for it (an older scanner's manifest)",
      [{ phase: "execute", operation: "x", file, runtime: "sidecar", has_body: true }],
      "manifest: [handle] .x in src/x.ts has a function and no name for it: the manifest is " +
        "from an older tiger-web. Build again with this one"],
    ["a function whose name is not a name",
      [annotation("execute", "x", file, "save-it")],
      "manifest.json: annotation 0: `save-it` is not a function's name"],
    ["a function whose name would end the import", [annotation("execute", "x", file, "a;b")],
      "manifest.json: annotation 0: `a;b` is not a function's name"],
    ["no function, and a name for one",
      [{ ...annotation("execute", "x", file, null), function: "save" }],
      "manifest: [handle] .x in src/x.ts has no function, and names one, `save`"],
    ["the same phase of an operation twice",
      [annotation("render", "x", file, "page"), annotation("render", "x", "src/y.ts", "page")],
      "manifest: [render] .x in src/y.ts: the annotation is there twice"],
    ["an operation that is not a name",
      [annotation("render", "Save-Item", file, "page")],
      "manifest: [render] .Save-Item in src/x.ts: the action is not a name"],
    ["an operation named __proto__", [annotation("render", "__proto__", file, "page")],
      "manifest.json: an action cannot be named `__proto__` in a TypeScript project"],
    ["a phase that is not one",
      [annotation("paint", "x", file, "page")],
      "manifest: [paint] .x in src/x.ts: `paint` is not a phase"],
    ["a worker with no function",
      [workerAnnotation("x", file, null, "y")],
      "manifest: [worker] .x in src/x.ts has no function, and a worker is one"],
    ["a cron with a function",
      [annotation("cron", "x", file, "sweep", { every_ms: 1000 })],
      "manifest: [cron] .x in src/x.ts has a function, and a cron annotates none"],
    ["an annotation that is null", [annotation("render", "x", file, "page"), null],
      "manifest.json: annotation 1 is not an object"],
    // Built, so that tidy's check of relative imports does not read it
    // as one of this file's.
    ["a file outside the project", [annotation("render", "x", outside, "page")],
      `manifest.json: annotation 0: its file \`${outside}\` is not a path inside the project`],
    ["an absolute file", [annotation("render", "x", "/etc/x.ts", "page")],
      "manifest.json: annotation 0: its file `/etc/x.ts` is not a path inside the project"],
    ["a file with a quote", [annotation("render", "x", "src/a\".ts", "page")],
      "manifest.json: annotation 0: its file `src/a\".ts` is not a path inside the project"],
    ["a file with a #", [annotation("render", "x", "src/a#b.ts", "page")],
      "manifest.json: annotation 0: its file `src/a#b.ts` is not a path inside the project"],
    ["a request with no route and no prefetch",
      [annotation("execute", "x", file, "save"), annotation("render", "x", file, "page")],
      "manifest.json: x: its phases are handle, render, and a request has exactly route, " +
        "prefetch, handle, render"],
    ["a worker with a handle", [workerAnnotation("x", file, "run", "y"),
      annotation("execute", "x", file, "done"), ...submitted("y", file, "y")],
      "manifest.json: x: its phases are handle, and a worker has exactly none"],
    ["a worker with a render", [workerAnnotation("x", file, "run", "y"),
      annotation("render", "x", file, "page"), ...submitted("y", file, "y")],
      "manifest.json: x: its phases are render, and a worker has exactly none"],
    ["a submitted operation with a render", [workerAnnotation("x", file, "run", "y"),
      ...submitted("y", file, "y"), annotation("render", "y", file, "page")],
      "manifest.json: y: its phases are prefetch, handle, render, and a submitted has " +
        "exactly prefetch, handle"],
    ["a submitted operation with no prefetch", [workerAnnotation("x", file, "run", "y"),
      annotation("execute", "y", file, "ySave")],
      "manifest.json: y: its phases are handle, and a submitted has exactly prefetch, handle"],
    ["a submitted operation's skipped handle", [workerAnnotation("x", file, "run", "y"),
      annotation("prefetch", "y", file, "yReads"), annotation("execute", "y", file, null)],
      "manifest.json: y: its handle is skipped, and only a request's handle may be"],
    ["a cron's skipped handle", [annotation("cron", "x", file, null, { every_ms: 1000 }),
      annotation("prefetch", "x", file, "gather"), annotation("execute", "x", file, null)],
      "manifest.json: x: its handle is skipped, and only a request's handle may be"],
    ["a request's skipped render", [...unrouted("x", file, "x"),
      annotation("execute", "x", file, "save"), annotation("render", "x", file, null)],
      "manifest.json: x: its render is skipped, and only a request's handle may be"],
  ];
  for (const [name, annotations, message] of refusals) {
    const project = projectMake(manifestFiles(annotations as Array<Record<string, unknown>>));
    const error = await thrown(() => codegen(project));
    const written = existsSync(join(project, "tigerweb/handlers.generated.ts"));
    rmSync(project, { recursive: true });
    check(name, error.startsWith(message) && !written, `${error} (written: ${written})`);
  }

  // A worker the manifest gives without its timeout or its failure
  // operation: the scanner refuses both, and the codegen names what is
  // missing. (Its words are the codegen's; the worker and the word are
  // what is checked.)
  const workerMissing: Array<[string, Record<string, unknown>, string]> = [
    ["a worker with no timeout", { timeout_ms: undefined }, "timeout"],
    ["a worker with no failure operation", { failed: undefined }, "failed"],
  ];
  for (const [name, missing, word] of workerMissing) {
    const project = projectMake(manifestFiles([
      { ...workerAnnotation("x", file, "run", "y"), ...missing }, ...submitted("y", file, "y"),
    ]));
    const error = await thrown(() => codegen(project));
    const written = existsSync(join(project, "tigerweb/handlers.generated.ts"));
    rmSync(project, { recursive: true });
    check(name, error.startsWith("manifest: [worker] .x in src/x.ts") && error.includes(word) &&
      !written, `${error} (written: ${written})`);
  }

  // The build's digest, which the codegen copies and never computes: a
  // manifest without it is an older scanner's, and one that is not 32
  // lower-case hex digits is no scanner's.
  const digestAnnotations = [annotation("render", "x", file, "page")];
  const notHex = (path: string) =>
    `manifest: ${path}: build_digest is not 32 lower-case hex digits`;
  const digestRefusals: Array<[string, unknown, (path: string) => string]> = [
    ["a manifest with no build_digest (an older scanner's)", undefined, (path) =>
      `manifest: ${path} has no build_digest: the manifest is from an older tiger-web. ` +
        "Build again with this one, and check that `build =` names the manifest this " +
        "build writes."],
    ["a build_digest that is not hex digits", "XYZ", notHex],
    ["a build_digest in upper case", "0000000000000000000000000000000A", notHex],
    ["a build_digest that is a number", 1, notHex],
  ];
  for (const [name, digest, message] of digestRefusals) {
    const project = projectMake({
      ...manifestFiles(digestAnnotations),
      "tigerweb/manifest.json":
        JSON.stringify({ build_digest: digest, annotations: digestAnnotations }),
    });
    const manifestPath = join(project, "tigerweb/manifest.json");
    const error = await thrown(() => codegen(project));
    const written = existsSync(join(project, "tigerweb/handlers.generated.ts"));
    rmSync(project, { recursive: true });
    check(name, error.startsWith(message(manifestPath)) && !written,
      `${error} (written: ${written})`);
  }
}

// --- What fails in the codegen, and whose it is: a path in `build =` in
// `.tigerweb` that leads to no manifest, to a file that is not one, to
// an older build's or to where nothing can be written is the
// developer's, said plainly with the path; anything else is the
// framework's.
{
  console.log("the codegen's failures, whose they are:");
  const file = "src/t.ts";
  const valid = manifestFiles([
    ...unrouted("t", file, "t"),
    annotation("execute", "t", file, null),
    annotation("render", "t", file, "page"),
  ]);
  const source = unroutedSource("t", "t") + "// [handle] .t\n// [render] .t\n" +
    "export function page() { return \"\"; }\n";
  async function failure(
    files: Record<string, string>,
    paths: { manifest?: string; output?: string },
  ): Promise<{ error: unknown; project: string }> {
    const project = projectMake({ ...files, [file]: source });
    let error: unknown = null;
    try {
      runCodegen({
        manifestPath: join(project, paths.manifest ?? "tigerweb/manifest.json"),
        outputPath: join(project, paths.output ?? "tigerweb/handlers.generated.ts"),
        opsRegistryPath: join(project, "tigerweb/operations.json"),
        projectDir: project,
      });
    } catch (e) {
      error = e;
    }
    return { error, project };
  }
  const setupCases: Array<[string, Record<string, string>, { manifest?: string; output?: string },
    string[]]> = [
    ["a manifest path that leads nowhere", valid, { manifest: "tigerweb/manifests.json" },
      ["cannot read the manifest", "tigerweb/manifests.json", "it does not exist",
        "`build =` in `.tigerweb`"]],
    ["a manifest path that is a directory", valid, { manifest: "tigerweb" },
      ["cannot read the manifest", "it is a directory"]],
    ["a file that is not JSON", { ...valid, "tigerweb/manifest.json": "not json" }, {},
      ["is not a manifest the build wrote", "`build =`"]],
    ["JSON that is not a manifest", { ...valid, "tigerweb/manifest.json": "{\"a\": 1}" }, {},
      ["is not a manifest the build wrote"]],
    ["an output whose directory does not exist", valid, { output: "gone/handlers.ts" },
      ["cannot write", "gone/handlers.ts", "its directory does not exist",
        "`build =` in `.tigerweb`"]],
    ["an older build's manifest",
      { ...valid, "tigerweb/manifest.json": JSON.stringify({ annotations: [] }) }, {},
      ["has no build_digest", "older tiger-web", "Build again"]],
  ];
  for (const [name, files, paths, words] of setupCases) {
    const { error, project } = await failure(files, paths);
    rmSync(project, { recursive: true });
    const said = codegenFailureSay(error);
    check(name, error instanceof CodegenSetupError && said.startsWith("error: ") &&
      !said.includes("framework") && words.every((word) => said.includes(word)), said);
  }

  // A manifest the build wrote that the codegen refuses: the build's own
  // files disagree, which is the framework's fault.
  const { error, project } = await failure({
    ...manifestFiles([annotation("paint", "t", file, "page")]),
  }, {});
  rmSync(project, { recursive: true });
  const said = codegenFailureSay(error);
  check("a manifest the codegen refuses is the framework's fault",
    !(error instanceof CodegenSetupError) && said.includes("a fault in the framework") &&
      said.includes("`paint` is not a phase"), said);
}

// --- Strings the manifest gives are the generated module's values, as
// they are: a quote or a backslash in a pattern.
{
  console.log("strings with quotes and backslashes:");
  const file = "src/odd.ts";
  const pattern = "/it's/a\\b\"c";
  const project = projectMake({
    ...manifestFiles([
      annotation("translate", "odd", file, "accept",
        { route_match: { method: "get", pattern, query_params: ["q'\\"] }, live: false }),
      annotation("prefetch", "odd", file, "reads", { keys: [] }),
      annotation("execute", "odd", file, "save"),
      annotation("render", "odd", file, "page"),
    ]),
    [file]: `
export function accept(req) { return null; }
export function reads(ctx, db) { return {}; }
export function save(ctx, db) { return "ok"; }
export function page(ctx, page) { page.html(""); }
`,
  });
  const generated = await generate(project);
  rmSync(project, { recursive: true });
  const route = generated.routeTable[0];
  check("the route's pattern and query parameter, as the manifest has them",
    route.pattern === pattern && route.query_params[0] === "q'\\", JSON.stringify(route));
}

// --- What the sidecar refuses at load.
{
  console.log("the sidecar refuses at load:");
  const table = <T>(entries: Record<string, T>): Readonly<Record<string, T>> =>
    Object.freeze(Object.assign(Object.create(null), entries));
  const route = () => null;
  const prefetch = () => ({});
  const handle = () => "ok";
  const render = () => "";
  const request = { route, prefetch, handle, render };
  // A worker, and the operation it fails with: a prefetch and a handle.
  const worker = { fn: async () => {}, timeout_ms: 1000, failed: "f", operations: [] };
  const failure = { prefetch, handle };
  const base = {
    routeTable: [], prefetchKeyMap: table({}), prefetchParams: table({}),
    OperationValues: table({ root: 0, x: 1, f: 2, c: 3 }), workerFunctions: table({}),
    crons: table({}), buildDigest: 1n,
  };
  /** The registry of `over`, its submitted operations those its workers
   *  name unless `over` says otherwise. */
  const load = (over: Record<string, unknown>) => () => {
    const registry: any = { ...base, phases: table({ x: request }), ...over };
    const workers = operationTable(registry.workerFunctions) ? registry.workerFunctions : {};
    registry.submitted ??= submittedOf(workers);
    registry.statuses ??= statusesOf(registry.phases, workers);
    return sidecarDispatch(registry, report);
  };
  /** Each operation's but a worker's, `ok` alone. */
  const statusesOf = (phases: object, workers: object) => table(Object.fromEntries(
    Object.keys(phases).filter((name) => !Object.hasOwn(workers, name))
      .map((name) => [name, ["ok"]])));
  const operationTable = (value: unknown) =>
    value !== null && typeof value === "object" && Object.getPrototypeOf(value) === null;
  /** A worker `x` and its failure operation `f`, with `entry` over the
   *  worker's entry and `phases` over the phases. */
  const workerOf = (entry: Record<string, unknown>, phases: Record<string, unknown> = {}) => ({
    phases: table({ x: {}, f: failure, ...phases }),
    workerFunctions: table({ x: { ...worker, ...entry } }),
  });
  const refusals: Array<[string, Record<string, unknown>, string]> = [
    ["a key that is not a phase", { phases: table({ x: { ...request, paint: render } }) },
      "x: its phases are route, prefetch, handle, render, paint, and a request has exactly " +
        "route, prefetch, handle, render"],
    ["a phase missing", { phases: table({ x: { route, handle, render } }) },
      "x: its phases are route, handle, render, and a request has exactly route, prefetch, " +
        "handle, render"],
    ["a phase that is not a function", { phases: table({ x: { ...request, handle: 5 } }) },
      "x: its handle is not a function"],
    ["an entry that is not a table of functions", { phases: table({ x: null }) },
      "x: its phases are not a table of functions"],
    ["a worker that is not a function", workerOf({ fn: "deliver" }),
      "x: its worker is not a function"],
    ["a worker with a handle", workerOf({}, { x: { handle } }),
      "x: its phases are handle, and a worker has exactly none"],
    ["a worker's timeout that is not one", workerOf({ timeout_ms: 0 }),
      "x: its worker's timeout is not a positive whole number of milliseconds"],
    ["a worker with no timeout", workerOf({ timeout_ms: undefined }),
      "x: its worker's timeout is not a positive whole number of milliseconds"],
    ["a failure operation with no handlers", workerOf({ failed: "gone" }),
      "x: its failure action, \"gone\", is not an action with handlers"],
    ["no failure operation", workerOf({ failed: undefined }),
      "x: its failure action, undefined, is not an action with handlers"],
    ["a failure operation that is root", workerOf({ failed: "root" }),
      "x: its failure action, \"root\", is not an action with handlers"],
    ["a failure operation that is a worker", workerOf({ failed: "x" }),
      "x: its failure action, .x, is a worker"],
    ["a failure operation that is a cron", {
      ...workerOf({ failed: "c" }, { c: { prefetch, handle } }), crons: table({ c: 1000 }),
    }, "x: its failure action, .c, is a cron"],
    ["operations that are not a list", workerOf({ operations: "f" }),
      "x: its worker's operations are not a list"],
    ["an operation it names with no handlers", workerOf({ operations: ["gone"] }),
      "x: an action its body names, \"gone\", is not an action with handlers"],
    ["an operation it names that is a cron", {
      ...workerOf({ operations: ["c"] }, { c: { prefetch, handle } }), crons: table({ c: 1000 }),
    }, "x: an action its body names, .c, is a cron"],
    ["a worker whose body names a failure operation", workerOf({ operations: ["f"] }),
      "x: its body names .f, a worker's failure action: to fail, throw"],
    ["a submitted operation with a render", workerOf({}, { f: { ...failure, render } }),
      "f: its phases are prefetch, handle, render, and a submitted has exactly prefetch, handle"],
    ["a submitted operation with a route", workerOf({}, { f: { ...failure, route } }),
      "f: its phases are prefetch, handle, route, and a request has exactly route, prefetch, " +
        "handle, render"],
    ["a submitted operation's skipped handle", workerOf({}, { f: { prefetch, handle: null } }),
      "f: its handle is skipped, and only a request's handle may be"],
    ["submitted operations that are not the workers'", { ...workerOf({}), submitted: new Set() },
      "the submitted operations are not the ones the workers name: build the registry with " +
        "`registryFrom`"],
    ["a cron's skipped handle", {
      phases: table({ x: { prefetch, handle: null } }), crons: table({ x: 1000 }),
    }, "x: its handle is skipped, and only a request's handle may be"],
    ["a worker with no phases", { workerFunctions: table({ y: worker }) },
      "y: its worker has no phases"],
    ["a cron with no phases", { crons: table({ y: 1000 }) }, "y: its cron has no phases"],
    ["a cron and a worker", { ...workerOf({}), crons: table({ x: 1000 }) },
      "x: it is a cron and a worker"],
    ["a cron's interval that is not one", {
      phases: table({ x: { prefetch, handle } }), crons: table({ x: 0 }),
    }, "x: its cron's interval is not a positive whole number"],
    ["handlers of an operation the project does not have",
      { phases: table({ x: request, gone: request }) },
      "gone: it has handlers and is not in the operations table"],
    ["handlers of root", { phases: table({ x: request, root: request }) },
      "root: it has handlers, and root is the operation of no request"],
    ["a route of an operation with no handlers",
      { routeTable: [{ method: "get", pattern: "/y", operation: "y", query_params: [] }] },
      "y: a route names it, and it has no handlers"],
    ["prefetch keys of an operation with no prefetch", {
      ...workerOf({}), prefetchKeyMap: table({ x: [] }),
    }, "x: prefetch keys are declared for it, and it has no prefetch"],
    ["a route of a worker", {
      ...workerOf({}),
      routeTable: [{ method: "get", pattern: "/x", operation: "x", query_params: [] }],
    }, "x: a route names it, and a worker is one function, run in a worker process, never for " +
      "a request"],
    ["a route of a submitted operation", {
      ...workerOf({}),
      routeTable: [{ method: "get", pattern: "/f", operation: "f", query_params: [] }],
    }, "f: a route names it, and it has no [route]"],
    ["a phases table with a prototype", { phases: { x: request } },
      "the phases table is not as tiger-web build writes it. Run `tiger-web build`"],
    ["no workerFunctions table", { workerFunctions: undefined },
      "the workerFunctions table is not as tiger-web build writes it. Run `tiger-web build`"],
    ["a handle with no statuses", { statuses: table({}) }, "x: it has a handle and no statuses"],
    ["statuses with no ok", { statuses: table({ x: ["lost"] }) },
      "x: its statuses are not a list of names with \"ok\""],
    ["a status that is not a name", { statuses: table({ x: ["ok", ""] }) },
      "x: its statuses are not a list of names with \"ok\""],
    ["statuses of a worker", { ...workerOf({}), statuses: table({ x: ["ok"], f: ["ok"] }) },
      "x: it has statuses and no handle"],
    ["statuses of no operation", { statuses: table({ x: ["ok"], y: ["ok"] }) },
      "y: it has statuses and no handle"],
    ["a route table that is not an array", { routeTable: table({}) },
      "the routeTable table is not as tiger-web build writes it. Run `tiger-web build`"],
  ];
  for (const [name, over, message] of refusals) {
    const error = await thrown(load(over));
    check(name, error === message, error);
  }
  const workers = table({ w: { ...worker, operations: ["x", "s"] } });
  check("registryCheck alone, on a table that is right", await thrown(() => registryCheck({
    ...base, OperationValues: table({ x: 1, w: 2, c: 3, f: 4, s: 5 }),
    phases: table({
      x: { ...request, handle: null }, w: {}, c: { prefetch, handle }, f: failure, s: failure,
    }),
    workerFunctions: workers, submitted: submittedOf(workers), crons: table({ c: 1000 }),
    statuses: table({ x: ["ok"], c: ["ok"], f: ["ok"], s: ["ok", "late"] }),
  } as any)) === "");
  check("the operations workers submit: each one's failure operation and those it names",
    [...submittedOf(workers)].sort().join() === "f,s,x");
  check("a generated module with no phases table",
    await thrown(() => registryFrom({ modules: {}, routeTable: [] })) ===
      "tigerweb/handlers.generated.ts has no `phases` table: it was generated by an older " +
      "tiger-web. Run `tiger-web build`");
  // A module of tables that are right, but for the build's digest.
  const generatedModule = {
    ...base, phases: table({ x: request }), statuses: table({ x: ["ok"] }),
  };
  const { buildDigest: _, ...undigested } = generatedModule;
  check("a generated module with no buildDigest", await thrown(() => registryFrom(undigested)) ===
    "tigerweb/handlers.generated.ts has no `buildDigest`: it was generated by an older " +
      "tiger-web. Run `tiger-web build`");
  const { statuses: _statuses, ...unstated } = generatedModule;
  check("a generated module with no statuses", await thrown(() => registryFrom(unstated)) ===
    "tigerweb/handlers.generated.ts has no `statuses` table: it was generated by an older " +
      "tiger-web. Run `tiger-web build`");
  const badDigests = [["a number", 5], ["negative", -1n], ["past 128 bits", 1n << 128n]];
  for (const [name, digest] of badDigests) {
    check(`a generated module whose buildDigest is ${name}`,
      await thrown(() => registryFrom({ ...generatedModule, buildDigest: digest })) ===
        "tigerweb/handlers.generated.ts: its `buildDigest` is not a 128-bit number. Run " +
        "`tiger-web build`");
  }
  check("a generated module that is right: its digest is the registry's",
    registryFrom(generatedModule).buildDigest === 1n);

  // `export const save = 5` under a [handle]: the build accepts it, the
  // sidecar refuses it, before any CALL.
  const file = "src/x.ts";
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("x", file, "x"),
      annotation("execute", "x", file, "save"),
      annotation("render", "x", file, "page"),
    ]),
    [file]: unroutedSource("x", "x") +
      "// [handle] .x\nexport const save = 5;\n// [render] .x\nexport function page() { return \"\"; }\n",
  });
  const generated = await import(pathToFileURL(codegen(project)).href);
  rmSync(project, { recursive: true });
  check("a constant under [handle] that is not a function",
    await thrown(() => registryFrom(generated)) === "x: its handle is not a function");
}

// --- A name the file does not export: the generated module does not load.
{
  console.log("a name the file does not export:");
  const file = "src/x.ts";
  const files = (type: "module" | "commonjs") => projectMake({
    ...manifestFiles([
      ...unrouted("x", file, "x"),
      annotation("execute", "x", file, "missing"),
      annotation("render", "x", file, "page"),
    ]),
    [file]: unroutedSource("x", "x") + "// [handle] .x\nexport function save(ctx, db) { " +
      "return \"ok\"; }\n// [render] .x\nexport function page() { return \"\"; }\n",
  }, type);
  const project = files("module");
  const error = await thrown(() => generate(project));
  rmSync(project, { recursive: true });
  check("importing the generated module fails, naming it",
    error.includes("does not provide an export named 'missing'"), error);

  // Where the files are not modules (no `"type": "module"`), the import
  // is a property read, and the name is undefined: the sidecar refuses
  // it at load.
  const common = files("commonjs");
  const generated = await generate(common);
  rmSync(common, { recursive: true });
  check("not modules: the sidecar refuses it at load",
    await thrown(() => registryFrom(generated)) === "x: its handle is not a function");
}

// --- What the bins say when the generated module cannot be loaded:
// three causes, three messages, each naming the file.
{
  console.log("generatedLoad:");
  const file = "src/x.ts";
  const source = unroutedSource("x", "x") + "// [handle] .x\nexport function save(ctx, db) { " +
    "return \"ok\"; }\n// [render] .x\nexport function page() { return \"\"; }\n";
  const manifest = (handle: string) => manifestFiles([
    ...unrouted("x", file, "x"),
    annotation("execute", "x", file, handle),
    annotation("render", "x", file, "page"),
  ]);

  const absent = projectMake({ [file]: source });
  const absentPath = join(absent, "tigerweb/handlers.generated.ts");
  const absentError = await thrown(() => generatedLoad(absentPath));
  rmSync(absent, { recursive: true });
  check("not built: not found", absentError ===
    `error: ${absentPath} not found. Run 'tiger-web build' first`, absentError);

  // Built, then the handler file deleted.
  const deleted = projectMake({ ...manifest("save"), [file]: source });
  const deletedPath = codegen(deleted);
  rmSync(join(deleted, file));
  const deletedError = await thrown(() => generatedLoad(deletedPath));
  rmSync(deleted, { recursive: true });
  check("a handler file deleted since the build: a module not found", deletedError.startsWith(
    `error: ${deletedPath} imports a module that was not found (`) && deletedError.endsWith(
    "). A handler file was moved or deleted since the last build: run 'tiger-web build'"),
  deletedError);

  // Built, then the function renamed.
  const renamed = projectMake({ ...manifest("missing"), [file]: source });
  const renamedPath = codegen(renamed);
  const renamedError = await thrown(() => generatedLoad(renamedPath));
  rmSync(renamed, { recursive: true });
  check("a function no longer exported: named", renamedError.startsWith(
    `error: ${renamedPath} names a function its file no longer exports (`) &&
    renamedError.includes("missing") && renamedError.endsWith("). Run 'tiger-web build'"),
  renamedError);

  // Built, then the handlers refused at load.
  const refused = projectMake({
    ...manifest("save"),
    [file]: source.replace("export function save(ctx, db) { return \"ok\"; }",
      "export const save = 5;"),
  });
  const refusedPath = codegen(refused);
  const refusedError = await thrown(() => generatedLoad(refusedPath));
  rmSync(refused, { recursive: true });
  check("handlers the sidecar refuses: failed to load", refusedError ===
    "error: failed to load handlers: x: its handle is not a function", refusedError);

  const loaded = projectMake({ ...manifest("save"), [file]: source });
  const loadedPath = codegen(loaded);
  const registry = await generatedLoad(loadedPath);
  rmSync(loaded, { recursive: true });
  check("a module that is right: its registry", typeof registry.phases.x.handle === "function");
}

// --- The generated file: one import per bound annotation, the tables.
{
  console.log("the generated file:");
  const project = projectMake({
    ...manifestFiles([
      annotation("translate", "b_op", "src/b.ts", "accept_b"),
      annotation("prefetch", "b_op", "src/b.ts", "load_b"),
      annotation("execute", "b_op", "src/b.ts", "save"),
      annotation("render", "b_op", "src/b.ts", "page"),
      annotation("translate", "a_op", "src/a.ts", "accept",
        { route_match: { method: "get", pattern: "/a" }, live: false }),
      annotation("prefetch", "a_op", "src/a.ts", "load_a"),
      annotation("execute", "a_op", "src/a.ts", null),
      annotation("render", "a_op", "src/a.ts", "page_a"),
    ]),
  });
  const text = readFileSync(codegen(project), "utf-8");
  // Generated again, of another build, while a process reads it: the
  // module it opened is whole and as it was (written in place, it would
  // be emptied under the reader, then filled with the other), the path
  // the other's, and nothing is left beside it.
  const reader = openSync(join(project, "tigerweb/handlers.generated.ts"), "r");
  const manifestPath = join(project, "tigerweb/manifest.json");
  writeFileSync(manifestPath, readFileSync(manifestPath, "utf-8")
    .replace(buildDigestText, "00000000000000000000000000000002"));
  const other = readFileSync(codegen(project), "utf-8");
  const read = readFileSync(reader, "utf-8");
  closeSync(reader);
  const left = existsSync(join(project, "tigerweb/handlers.generated.ts.next"));
  rmSync(project, { recursive: true });
  check("generated again as it is read: the reader's module whole and as it was",
    read === text && other !== text && other.endsWith("0002n;\n") && !left, read.slice(0, 200));
  // The project's src/, from its tigerweb/. Built, so that tidy's check
  // of relative imports does not read it as one of this file's.
  const src = [".."].concat("src").join("/");
  check("imports in the manifest's order, each under its phase's and operation's name",
    text.includes(`import { accept_b as route__b_op } from "${src}/b.ts";\n` +
      `import { load_b as prefetch__b_op } from "${src}/b.ts";\n` +
      `import { save as handle__b_op } from "${src}/b.ts";\n` +
      `import { page as render__b_op } from "${src}/b.ts";\n` +
      `import { accept as route__a_op } from "${src}/a.ts";\n` +
      `import { load_a as prefetch__a_op } from "${src}/a.ts";\n` +
      `import { page_a as render__a_op } from "${src}/a.ts";\n`), text);
  check("operations by name, every key written, a skipped handle null",
    text.includes("export const phases = table<OperationPhases>({\n" +
      '  "a_op": { route: route__a_op, prefetch: prefetch__a_op, handle: null, ' +
      "render: render__a_op },\n" +
      '  "b_op": { route: route__b_op, prefetch: prefetch__b_op, handle: handle__b_op, ' +
      "render: render__b_op },\n});\n"), text);
  check("every table keyed by operation is made with table()",
    ["prefetchKeyMap = table<", "prefetchParams = table<", "OperationValues = table<",
      "workerFunctions = table<", "crons = table<", "statuses = table<"].every((made) => text.includes(made)) &&
      text.includes("Object.freeze(Object.assign(Object.create(null), entries))"), text);
  check("workerFunctions and crons, with no worker and no cron",
    text.includes("export const workerFunctions = table<WorkerFunction>({\n});\n") &&
      text.includes("export const crons = table<number>({});\n"), text);
  check("the route table as JSON",
    text.includes('  {"operation":"a_op","method":"get","pattern":"/a","query_params":[]},\n'),
    text);
  check("no namespace import and no modules table",
    !text.includes("import * as") && !text.includes("modules"), text);
  check("the build's digest, last, as the manifest gives it",
    text.endsWith("\nexport const buildDigest = 0x00000000000000000000000000000001n;\n"), text);
}

// --- The tables the generated module exports have no prototype.
{
  console.log("the generated tables:");
  const file = "src/t.ts";
  const project = projectMake({
    ...manifestFiles([
      ...unrouted("t", file, "t"),
      annotation("execute", "t", file, null),
      annotation("render", "t", file, "page"),
    ]),
    [file]: unroutedSource("t", "t") + "// [handle] .t\n// [render] .t\n" +
      "export function page() { return \"\"; }\n",
  });
  const generated = await generate(project);
  rmSync(project, { recursive: true });
  const tables = ["phases", "prefetchKeyMap", "prefetchParams", "OperationValues",
    "workerFunctions", "crons", "statuses"];
  check("each has no prototype and is frozen", tables.every((name) =>
    Object.getPrototypeOf(generated[name]) === null && Object.isFrozen(generated[name])),
  tables.map((name) => `${name}: ${Object.getPrototypeOf(generated[name])}`).join(", "));
  check("a name that is no operation is undefined in each", tables.every((name) =>
    generated[name].constructor === undefined && generated[name].toString === undefined));
  check("the build's digest, a bigint", generated.buildDigest === 1n,
    String(generated.buildDigest));
}

if (failed > 0) {
  console.error(`binding_test: ${failed} failed`);
  process.exit(1);
}
console.log("binding_test: all passed");
