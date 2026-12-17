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

import { existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { runCodegen } from "../src/codegen.ts";
import { generatedLoad, registryCheck, registryFrom, sidecarDispatch } from "../src/dispatch.ts";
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
  return { phase, operation, file, runtime: "sidecar", ...bound, ...extra };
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
  requestId: bigint, operationValue: number, body: string, who: "request" | "cron" = "request",
  rowSets: Buffer[] = [],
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
 *  visitor when it is a request's (a cron's run and a completion have
 *  none), and its seed. Returns where the args after it begin. */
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

/** A worker_completion CALL frame, the worker returned `body`: the
 *  context (no visitor), then [operation:2][id:16][outcome:1]
 *  [body_len:2][body]. */
function completionFrame(requestId: bigint, operationValue: number, body: string): Uint8Array {
  const bodyBytes = encoder.encode(body);
  const args = Buffer.alloc(operation_context_size + 2 + 16 + 1 + 2 + bodyBytes.length);
  let pos = contextWrite(args, false);
  pos = args.writeUInt16BE(operationValue, pos);
  pos += 16; // the id: zero
  args[pos] = 0; pos += 1; // returned
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos);
  const frame = new Uint8Array(11 + 17 + args.length);
  return frame.subarray(0, buildCallFrame(frame, requestId, "worker_completion", args));
}

/** What a handle answer says: its flag, status, write count, and the
 *  whole RESULT as text (the page is at its end). Layout after the
 *  flag: [status_len:2 BE][status][session:1][write_count:1]... */
function answerRead(result: Uint8Array): {
  flag: number; status: string; writeCount: number; text: string;
} {
  const data = Buffer.from(result.subarray(10));
  const flag = result[9];
  if (flag !== ResultFlag.success) {
    return { flag, status: "", writeCount: -1, text: decoder.decode(data) };
  }
  const statusLength = data.readUInt16BE(0);
  const status = decoder.decode(data.subarray(2, 2 + statusLength));
  return { flag, status, writeCount: data[2 + statusLength + 1], text: decoder.decode(data) };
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
export function accept(req) { return { body: JSON.parse(req.body) }; }

// [prefetch] .save_item
export function reads(msg, db) { return {}; }

// [handle] .save_item
export function save(ctx, db) {
  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", ctx.id, ctx.body.name);
  return "ok";
}

// [render] .save_item
export function page(ctx) { return "<p>saved " + ctx.body.name + "</p>"; }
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
export function ${prefix}Reads(msg, db) { return {}; }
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
export function leftPage(ctx) { return "<p>left</p>"; }

// [handle] .pair_right
export function rightSave(ctx, db) {
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  return "ok";
}

// [render] .pair_right
export function rightPage(ctx) { return "<p>right</p>"; }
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
export function accept(req) { return { body: { name: "fig" } }; }

// [prefetch] .split_note
export function reads(msg, db) {
  return { note: db.query("SELECT id FROM notes WHERE name = ?1", msg.body.name) };
}
`,
    "src/split_b.ts": `
// [handle] .split_note
export function save(ctx, db) {
  db.execute("INSERT INTO notes (id) VALUES (?1)", ctx.id);
  return "ok";
}

// [render] .split_note
export function page(ctx) { return "<p>split " + ctx.body.name + " " + ctx.prefetched.note.id + "</p>"; }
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
export function render(ctx) { return "<p>one</p>"; }
`,
    "src/two.ts": unroutedSource("two", "two") + `
// [handle] .two
export function handle(ctx, db) { return "ok"; }
// [render] .two
export function render(ctx) { return "<p>two</p>"; }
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
export function page(ctx) { return "<p>" + ctx.status + "</p>"; }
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
export function page(ctx) { return "<p>" + ctx.status + "</p>"; }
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

// --- A worker under another name, and the handle that completes it.
{
  console.log("a worker that is not named after its operation:");
  const file = "src/send_note.ts";
  const project = projectMake({
    ...manifestFiles([
      annotation("worker", "send_note", file, "deliver", { timeout_ms: 30000 }),
      annotation("execute", "send_note", file, "complete"),
    ]),
    [file]: `
// [worker] .send_note
export async function deliver(id) { return { sent: true }; }

// [handle] .send_note
export function complete(ctx, db) {
  db.execute("UPDATE notes SET sent = ?2 WHERE id = ?1", ctx.id, ctx.body.sent ? 1 : 0);
  return "ok";
}
`,
  });
  const generated = await generate(project);
  const fixture = await projectImport(project, file);
  const answer = sidecarDispatch(registryFrom(generated), report);
  const result = answerRead(replayAnswer(answer, completionFrame(9n, 1, "{\"sent\":true}")));
  rmSync(project, { recursive: true });
  check("the worker is the function under [worker]",
    generated.workerFunctions.send_note.fn === fixture.deliver);
  check("its completion is the function under [handle]",
    generated.phases.send_note.handle === fixture.complete &&
    Object.keys(generated.phases.send_note).join() === "handle");
  check("the completion writes", result.flag === ResultFlag.success && result.writeCount === 1,
    `${result.flag} ${result.writeCount} ${result.text}`);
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
export function gather(msg, db) { return {}; }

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
export function page(ctx) { return "<p>here</p>"; }
`,
  });
  const generated = await generate(project);
  const text = readFileSync(join(project, "tigerweb/handlers.generated.ts"), "utf-8");
  rmSync(project, { recursive: true });
  reports.length = 0;
  const answer = sidecarDispatch(registryFrom(generated), report);
  const native = answerRead(Uint8Array.from(replayAnswer(answer, handleRenderFrame(11n, 2, ""))));
  check("a native operation's CALL fails, naming it", native.flag === ResultFlag.failure &&
    native.text === "operation native_op has no handlers in this sidecar", native.text);
  check("a native annotation is not imported, and has no phases",
    !text.includes("native.zig") && !text.includes("__native_op"), text);
  const named = answerRead(Uint8Array.from(replayAnswer(answer, handleRenderFrame(12n, 3, ""))));
  check("`constructor`, an operation with no handlers: not Object's, and refused",
    generated.phases.constructor === undefined && named.flag === ResultFlag.failure &&
      named.text === "operation constructor has no handlers in this sidecar", named.text);
  const completion = answerRead(replayAnswer(answer, completionFrame(13n, 2, "{}")));
  check("a completion of it fails the same", completion.flag === ResultFlag.failure &&
    completion.text === "operation native_op has no handlers in this sidecar", completion.text);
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
      "manifest: [render] .Save-Item in src/x.ts: the operation is not a name"],
    ["an operation named __proto__", [annotation("render", "__proto__", file, "page")],
      "manifest.json: an operation cannot be named `__proto__` in a TypeScript project"],
    ["a phase that is not one",
      [annotation("paint", "x", file, "page")],
      "manifest: [paint] .x in src/x.ts: `paint` is not a phase"],
    ["a worker with no function",
      [annotation("worker", "x", file, null)],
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
    ["a worker with a render", [annotation("worker", "x", file, "run"),
      annotation("execute", "x", file, "done"), annotation("render", "x", file, "page")],
      "manifest.json: x: its phases are handle, render, and a worker has exactly handle"],
    ["a worker's skipped handle",
      [annotation("worker", "x", file, "run"), annotation("execute", "x", file, null)],
      "manifest.json: x: its handle is skipped, and only a request's handle may be"],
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

  // The build's digest, which the codegen copies and never computes: a
  // manifest without it is an older scanner's, and one that is not 32
  // lower-case hex digits is no scanner's.
  const digestAnnotations = [annotation("render", "x", file, "page")];
  const notHex = (path: string) =>
    `manifest: ${path}: build_digest is not 32 lower-case hex digits`;
  const digestRefusals: Array<[string, unknown, (path: string) => string]> = [
    ["a manifest with no build_digest (an older scanner's)", undefined, (path) =>
      `manifest: ${path} has no build_digest: the manifest is from an older tiger-web. ` +
        "Build again with this one"],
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
    check(name, error === message(manifestPath) && !written, `${error} (written: ${written})`);
  }
}

// --- Strings the manifest gives are the generated module's values, as
// they are: a quote or a backslash in a pattern or a worker's returns.
{
  console.log("strings with quotes and backslashes:");
  const file = "src/odd.ts";
  const pattern = "/it's/a\\b\"c";
  const returns = "it's \\ \"done\"";
  const project = projectMake({
    ...manifestFiles([
      annotation("translate", "odd", file, "accept",
        { route_match: { method: "get", pattern, query_params: ["q'\\"] }, live: false }),
      annotation("prefetch", "odd", file, "reads", { keys: [] }),
      annotation("execute", "odd", file, "save"),
      annotation("render", "odd", file, "page"),
      annotation("worker", "odd_work", file, "work", { returns }),
      annotation("execute", "odd_work", file, "done"),
    ]),
    [file]: `
export function accept(req) { return null; }
export function reads(msg, db) { return {}; }
export function save(ctx, db) { return "ok"; }
export function page(ctx) { return ""; }
export async function work(ctx, db) { return {}; }
export function done(ctx, db) { return "ok"; }
`,
  });
  const generated = await generate(project);
  rmSync(project, { recursive: true });
  const route = generated.routeTable[0];
  check("the route's pattern and query parameter, as the manifest has them",
    route.pattern === pattern && route.query_params[0] === "q'\\", JSON.stringify(route));
  check("the worker's returns, as the manifest has it",
    generated.workerFunctions.odd_work.returns === returns,
    JSON.stringify(generated.workerFunctions.odd_work.returns));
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
  const worker = { fn: async () => ({}), returns: "" };
  const base = {
    routeTable: [], prefetchKeyMap: table({}), prefetchParams: table({}),
    OperationValues: table({ root: 0, x: 1 }), workerFunctions: table({}), crons: table({}),
    buildDigest: 1n,
  };
  const load = (over: Record<string, unknown>) => () =>
    sidecarDispatch({ ...base, phases: table({ x: request }), ...over } as any, report);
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
    ["a worker that is not a function", {
      phases: table({ x: { handle } }), workerFunctions: table({ x: { fn: "deliver", returns: "" } }),
    }, "x: its worker is not a function"],
    ["a worker's skipped handle", {
      phases: table({ x: { handle: null } }), workerFunctions: table({ x: worker }),
    }, "x: its handle is skipped, and only a request's handle may be"],
    ["a cron's skipped handle", {
      phases: table({ x: { prefetch, handle: null } }), crons: table({ x: 1000 }),
    }, "x: its handle is skipped, and only a request's handle may be"],
    ["a worker with no phases", { workerFunctions: table({ y: worker }) },
      "y: its worker has no phases"],
    ["a cron with no phases", { crons: table({ y: 1000 }) }, "y: its cron has no phases"],
    ["a cron and a worker", {
      phases: table({ x: { handle } }), workerFunctions: table({ x: worker }),
      crons: table({ x: 1000 }),
    }, "x: it is a cron and a worker"],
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
      phases: table({ x: { handle } }), workerFunctions: table({ x: worker }),
      prefetchKeyMap: table({ x: [] }),
    }, "x: prefetch keys are declared for it, and it has no prefetch"],
    ["a phases table with a prototype", { phases: { x: request } },
      "the phases table is not as tiger-web build writes it. Run `tiger-web build`"],
    ["no workerFunctions table", { workerFunctions: undefined },
      "the workerFunctions table is not as tiger-web build writes it. Run `tiger-web build`"],
    ["a route table that is not an array", { routeTable: table({}) },
      "the routeTable table is not as tiger-web build writes it. Run `tiger-web build`"],
  ];
  for (const [name, over, message] of refusals) {
    const error = await thrown(load(over));
    check(name, error === message, error);
  }
  check("registryCheck alone, on a table that is right", await thrown(() => registryCheck({
    ...base, OperationValues: table({ x: 1, w: 2, c: 3 }),
    phases: table({ x: { ...request, handle: null }, w: { handle }, c: { prefetch, handle } }),
    workerFunctions: table({ w: worker }), crons: table({ c: 1000 }),
  } as any)) === "");
  check("a generated module with no phases table",
    await thrown(() => registryFrom({ modules: {}, routeTable: [] })) ===
      "tigerweb/handlers.generated.ts has no `phases` table: it was generated by an older " +
      "tiger-web. Run `tiger-web build`");
  // A module of tables that are right, but for the build's digest.
  const generatedModule = { ...base, phases: table({ x: request }) };
  const { buildDigest: _, ...undigested } = generatedModule;
  check("a generated module with no buildDigest", await thrown(() => registryFrom(undigested)) ===
    "tigerweb/handlers.generated.ts has no `buildDigest`: it was generated by an older " +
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
  rmSync(project, { recursive: true });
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
      "workerFunctions = table<", "crons = table<"].every((made) => text.includes(made)) &&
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
    "workerFunctions", "crons"];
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
