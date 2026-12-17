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
import { phasesCheck, registryFrom, sidecarDispatch } from "../src/dispatch.ts";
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

/** The project's manifest and operation numbers, for these annotations. */
function manifestFiles(annotations: Array<Record<string, unknown>>): Record<string, string> {
  const operations: Record<string, number> = {};
  for (const ann of annotations) {
    const operation = ann.operation as string;
    if (!Object.hasOwn(operations, operation)) {
      operations[operation] = Object.keys(operations).length + 1;
    }
  }
  return {
    "tigerweb/manifest.json": JSON.stringify({ annotations }),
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

// --- Two operations in one file: each answers with its own writes and page.
{
  console.log("two operations in one file:");
  const file = "src/pair.ts";
  const project = projectMake({
    ...manifestFiles([
      annotation("execute", "pair_left", file, "leftSave"),
      annotation("render", "pair_left", file, "leftPage"),
      annotation("execute", "pair_right", file, "rightSave"),
      annotation("render", "pair_right", file, "rightPage"),
    ]),
    [file]: `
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
      annotation("execute", "one", "src/one.ts", "handle"),
      annotation("render", "one", "src/one.ts", "render"),
      annotation("execute", "two", "src/two.ts", "handle"),
      annotation("render", "two", "src/two.ts", "render"),
    ]),
    "src/one.ts": `
// [handle] .one
export function handle(ctx, db) { db.execute("INSERT INTO t (id) VALUES (?1)", ctx.id); return "ok"; }
// [render] .one
export function render(ctx) { return "<p>one</p>"; }
`,
    "src/two.ts": `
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

// --- A skipped handle: no handle key, "ok", nothing written, the page rendered.
{
  console.log("a skipped handle:");
  const project = projectMake({
    ...manifestFiles([
      annotation("execute", "show_page", "src/show_page.ts", null),
      annotation("render", "show_page", "src/show_page.ts", "page"),
    ]),
    "src/show_page.ts": `
// [handle] .show_page
// [render] .show_page
export function page(ctx) { return "<p>" + ctx.status + "</p>"; }
`,
  });
  const generated = await generate(project);
  const answer = sidecarDispatch(registryFrom(generated), report);
  const result = answerRead(replayAnswer(answer, handleRenderFrame(8n, 1, "")));
  rmSync(project, { recursive: true });
  check("the phases table has no handle for it",
    Object.keys(generated.phases.show_page).join() === "render",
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

// --- What the codegen refuses in a manifest.
{
  console.log("the codegen refuses:");
  const file = "src/x.ts";
  const refusals: Array<[string, Array<Record<string, unknown>>, string]> = [
    ["has_body that is not true or false",
      [{ ...annotation("render", "x", file, "page"), has_body: "yes" }],
      "manifest: [render] .x in src/x.ts: has_body is not true or false"],
    ["a function and no name for it (an older scanner's manifest)",
      [{ phase: "execute", operation: "x", file, runtime: "sidecar", has_body: true }],
      "manifest: [handle] .x in src/x.ts has a function and no name for it: the manifest is " +
        "from an older tiger-web. Build again with this one"],
    ["a function whose name is not a name",
      [annotation("execute", "x", file, "save-it")],
      "manifest: [handle] .x in src/x.ts has a function and no name for it"],
    ["no function, and a name for one",
      [{ ...annotation("execute", "x", file, null), function: "save" }],
      "manifest: [handle] .x in src/x.ts has no function, and names one, `save`"],
    ["the same phase of an operation twice",
      [annotation("render", "x", file, "page"), annotation("render", "x", "src/y.ts", "page")],
      "manifest: [render] .x in src/y.ts: the annotation is there twice"],
    ["an operation that is not a name",
      [annotation("render", "Save-Item", file, "page")],
      "manifest: [render] .Save-Item in src/x.ts: the operation is not a name"],
    ["a phase that is not one",
      [annotation("paint", "x", file, "page")],
      "manifest: [paint] .x in src/x.ts: `paint` is not a phase"],
    ["a worker with no function",
      [annotation("worker", "x", file, null)],
      "manifest: [worker] .x in src/x.ts has no function, and a worker is one"],
    ["a cron with a function",
      [annotation("cron", "x", file, "sweep", { every_ms: 1000 })],
      "manifest: [cron] .x in src/x.ts has a function, and a cron annotates none"],
  ];
  for (const [name, annotations, message] of refusals) {
    const project = projectMake(manifestFiles(annotations));
    const error = await thrown(() => codegen(project));
    const written = existsSync(join(project, "tigerweb/handlers.generated.ts"));
    rmSync(project, { recursive: true });
    check(name, error.startsWith(message) && !written, `${error} (written: ${written})`);
  }
}

// --- What the sidecar refuses at load.
{
  console.log("the sidecar refuses at load:");
  const base = { routeTable: [], prefetchKeyMap: {}, prefetchParams: {}, OperationValues: { x: 1 } };
  const load = (phases: unknown, workerFunctions?: unknown) => () =>
    sidecarDispatch({ ...base, phases, workerFunctions } as any, report);
  check("a key that is not a phase",
    await thrown(load({ x: { handle: () => "ok", paint: () => "" } })) === "x: `paint` is not a phase");
  check("a phase that is not a function",
    await thrown(load({ x: { handle: 5 } })) === "x: its handle is not a function");
  check("an entry that is not a table of functions",
    await thrown(load({ x: null })) === "x: its phases are not a table of functions");
  check("a worker that is not a function",
    await thrown(load({ x: { handle: () => "ok" } }, { x: { fn: "deliver", returns: "" } })) ===
      "x: its worker is not a function");
  check("phasesCheck alone, on a table that is right", await thrown(() =>
    phasesCheck({ x: { route: () => null, handle: () => "ok" } }, { x: { fn: async () => 1 } })) === "");
  check("a generated module with no phases table",
    await thrown(() => registryFrom({ modules: {}, routeTable: [] })) ===
      "tigerweb/handlers.generated.ts has no `phases` table: it was generated by an older " +
      "tiger-web. Run `tiger-web build`");

  // `export const save = 5` under a [handle]: the build accepts it, the
  // sidecar refuses it, before any CALL.
  const project = projectMake({
    ...manifestFiles([annotation("execute", "x", "src/x.ts", "save")]),
    "src/x.ts": "// [handle] .x\nexport const save = 5;\n",
  });
  const generated = await generate(project);
  rmSync(project, { recursive: true });
  check("a constant under [handle] that is not a function",
    await thrown(() => sidecarDispatch(registryFrom(generated), report)) ===
      "x: its handle is not a function");
}

// --- A name the file does not export: the generated module does not load.
{
  console.log("a name the file does not export:");
  const project = projectMake({
    ...manifestFiles([annotation("execute", "x", "src/x.ts", "missing")]),
    "src/x.ts": "// [handle] .x\nexport function save(ctx, db) { return \"ok\"; }\n",
  });
  const error = await thrown(() => generate(project));
  rmSync(project, { recursive: true });
  check("importing the generated module fails, naming it",
    error.includes("does not provide an export named 'missing'"), error);

  // Where the files are not modules (no `"type": "module"`), the import
  // is a property read, and the name is undefined: the sidecar refuses
  // it at load.
  const common = projectMake({
    ...manifestFiles([annotation("execute", "x", "src/x.ts", "missing")]),
    "src/x.ts": "// [handle] .x\nexport function save(ctx, db) { return \"ok\"; }\n",
  }, "commonjs");
  const generated = await generate(common);
  rmSync(common, { recursive: true });
  check("not modules: the sidecar refuses it at load",
    await thrown(() => sidecarDispatch(registryFrom(generated), report)) ===
      "x: its handle is not a function");
}

// --- The generated file: one import per bound annotation, the phases table.
{
  console.log("the generated file:");
  const project = projectMake({
    ...manifestFiles([
      annotation("execute", "b_op", "src/b.ts", "save"),
      annotation("render", "b_op", "src/b.ts", "page"),
      annotation("translate", "a_op", "src/a.ts", "accept",
        { route_match: { method: "get", pattern: "/a" }, live: false }),
      annotation("execute", "a_op", "src/a.ts", null),
    ]),
  });
  const text = readFileSync(codegen(project), "utf-8");
  rmSync(project, { recursive: true });
  // The project's src/, from its tigerweb/. Built, so that tidy's check
  // of relative imports does not read it as one of this file's.
  const src = [".."].concat("src").join("/");
  check("imports in the manifest's order, each under its phase's and operation's name",
    text.includes(`import { save as handle__b_op } from "${src}/b.ts";\n` +
      `import { page as render__b_op } from "${src}/b.ts";\n` +
      `import { accept as route__a_op } from "${src}/a.ts";\n`), text);
  check("operations by name, a skipped handle left out",
    text.includes('export const phases: Record<string, OperationPhases> = {\n' +
      '  "a_op": { route: route__a_op },\n' +
      '  "b_op": { handle: handle__b_op, render: render__b_op },\n};\n'), text);
  check("no namespace import and no modules table",
    !text.includes("import * as") && !text.includes("modules"), text);
}

if (failed > 0) {
  console.error(`binding_test: ${failed} failed`);
  process.exit(1);
}
console.log("binding_test: all passed");
