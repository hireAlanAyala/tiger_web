// Replay (src/replay.ts, src/bin/tigerweb-replay.ts): a recorded CALL
// given to the handlers again, through the function the live sidecar
// answers with (src/dispatch.ts).
//
// In this process: a CALL frame is read as the native poll reads one;
// the same CALL gives the same bytes, from one dispatch or another; a
// handler that reads state kept at the top of its module gives another
// answer the second time, which is what replay's comparison catches; a
// handler that throws is answered with the failure, and its whole
// stack, pointing at its line, is what replay prints.
//
// Then the bin itself, started as the server starts it: in a project
// directory of its own, its CALLs on standard input and its answers on
// the descriptor TIGER_WEB_REPLAY_FD names, a READY first.
//
// Run: npx tsx packages/ts/test/replay_test.ts

import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { sidecarDispatch, submittedOf, type SidecarRegistry } from "../src/dispatch.ts";
import { callFrameRead, replayAnswer, replayHello, replay_fd_variable } from "../src/replay.ts";
import { handlersFingerprint } from "../src/fingerprint.ts";
import {
  buildCallFrame, operation_context_size, ProcessRole, protocol_version, registryChecksum,
  FailureClass, ResultFlag,
} from "../src/protocol_generated.ts";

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
const thisFile = "replay_test.ts";

/** A table as the generated module writes one: no prototype, frozen. */
function table<T>(entries: Record<string, T>): Readonly<Record<string, T>> {
  return Object.freeze(Object.assign(Object.create(null), entries));
}

/** A request's route and prefetch, which these CALLs (the route
 *  already run) do not reach: a request has all four phases. */
const unrouted = { route: () => null, prefetch: () => ({}) };

// State kept at the top of a module: what replay exists to catch.
let seen = 0;
const phases = table<any>({
  echo: {
    ...unrouted,
    handle: (ctx: any, db: any) => {
      db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", ctx.id, ctx.data.name);
      return "ok";
    },
    render: (ctx: any, page: any) => page.html(`<p>${ctx.data.name} at ${ctx.now}</p>`),
  },
  counter: {
    ...unrouted,
    handle: () => { seen += 1; return "ok"; },
    render: (_ctx: any, page: any) => page.html(`<p>seen=${seen}</p>`),
  },
  thrower: {
    ...unrouted,
    handle: () => { throw new Error("boom"); },
    render: (_ctx: any, page: any) => page.html(""),
  },
  // A worker, and the operation the server submits when it fails.
  send_note: {},
  note_failed: {
    prefetch: (ctx: any, db: any) => ({
      note: db.query("SELECT state FROM notes WHERE id = ?1 AND worker = ?2",
        ctx.id, ctx.data.worker),
    }),
    handle: (ctx: any, db: any) => {
      db.execute("UPDATE notes SET state = ?1 WHERE id = ?2", ctx.data.ended, ctx.id);
      return "ok";
    },
  },
});
const OperationValues = { echo: 1, counter: 2, thrower: 3, send_note: 4, note_failed: 5 };
const workerFunctions = table({
  send_note: { fn: async () => {}, timeout_ms: 30_000, failed: "note_failed", operations: [] },
});
const registry: SidecarRegistry = {
  phases, routeTable: [], prefetchKeyMap: table({ note_failed: [{ key: "note", mode: "query" }] }),
  prefetchParams: table({}), OperationValues: table(OperationValues), workerFunctions,
  submitted: submittedOf(workerFunctions), crons: table({}), buildDigest: 0x5eedn,
  statuses: table({ echo: ["ok"], counter: ["ok"], thrower: ["ok"], note_failed: ["ok"] }),
};

/** A handle_render CALL frame of `operation`, the route already run:
 *  the context, then [operation:2][id:16][route_len:2][params_len:2]
 *  [body_len:2][body][row_set_count:1]. */
function callFrame(requestId: bigint, operation: string, body: string): Uint8Array {
  const bodyBytes = encoder.encode(body);
  const args = Buffer.alloc(operation_context_size + 2 + 16 + 2 + 2 + 2 + bodyBytes.length + 1);
  args.writeBigUInt64BE(1_765_000_000_123n, 0);
  args[8] = 0xab; // a visitor: a request has one
  args.fill(0x5e, 40, 72); // the seed
  let pos = operation_context_size;
  pos = args.writeUInt16BE((OperationValues as any)[operation], pos);
  args[pos] = 0x07; pos += 16; // the id
  pos += 2 + 2; // no route, no parameters
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos);
  const frame = new Uint8Array(11 + 13 + args.length);
  return frame.subarray(0, buildCallFrame(frame, requestId, "handle_render", args));
}

const reports: Array<{ reason: string; error: unknown }> = [];
const report = (reason: string, error: unknown) => { reports.push({ reason, error }); };

// --- A CALL frame is read as the native poll reads it.
{
  const frame = callFrame(42n, "echo", "{\"name\":\"pear\"}");
  const call = callFrameRead(frame);
  check("a CALL's request id", call.requestId === 42n, String(call.requestId));
  check("a CALL's function, by the native poll's index", call.funcIndex === 4 &&
    call.name === "handle_render", `${call.funcIndex} ${call.name}`);
  check("a CALL's args follow its name", call.args.length === frame.length - 11 - 13);
  let refused = "";
  try { callFrameRead(Uint8Array.of(0x11, 0, 0)); } catch (e: any) { refused = e.message; }
  check("bytes that are not a CALL are refused", refused.startsWith("not a CALL frame"), refused);
}

// --- The same CALL gives the same bytes, from any dispatch of the same handlers.
{
  const live = sidecarDispatch(registry, report);
  const replay = sidecarDispatch(registry, report);
  const frame = callFrame(7n, "echo", "{\"name\":\"pear\"}");
  const first = Uint8Array.from(replayAnswer(live, frame));
  const again = Uint8Array.from(replayAnswer(live, frame));
  const other = Uint8Array.from(replayAnswer(replay, frame));
  check("an answer is a RESULT for its request", first[0] === 0x11 &&
    Buffer.from(first).readBigUInt64BE(1) === 7n && first[9] === ResultFlag.success);
  check("the same CALL, answered again: the same bytes", Buffer.compare(first, again) === 0);
  check("the same CALL, by another dispatch: the same bytes", Buffer.compare(first, other) === 0);
  check("the page is the handlers' for the recorded time",
    decoder.decode(first).includes("<p>pear at 1765000000123</p>"));
}

// --- State kept at the top of a module gives another answer: replay's catch.
{
  const answer = sidecarDispatch(registry, report);
  const frame = callFrame(8n, "counter", "");
  const first = Uint8Array.from(replayAnswer(answer, frame));
  const second = Uint8Array.from(replayAnswer(answer, frame));
  check("a module's counter: the same CALL, another answer", Buffer.compare(first, second) !== 0);
  check("a module's counter: the page says so", decoder.decode(second).includes("seen=2"));
}

// --- A handler that throws: the failure, and the stack replay prints.
{
  reports.length = 0;
  const answer = sidecarDispatch(registry, report);
  const result = replayAnswer(answer, callFrame(9n, "thrower", ""));
  const text = decoder.decode(result.subarray(11));
  check("a throw is answered with the failure flag, class threw",
    result[9] === ResultFlag.failure && result[10] === FailureClass.threw);
  check("its text names the phase and the operation", text.startsWith("[handle] .thrower: boom"), text);
  check("the report is given what was thrown", reports.length === 1 &&
    String((reports[0].error as any)?.stack).includes(thisFile), JSON.stringify(reports));
  const unknown = replayAnswer(answer, (() => {
    const frame = new Uint8Array(64);
    return frame.subarray(0, buildCallFrame(frame, 10n, "render", new Uint8Array(0)));
  })());
  check("a function no sidecar answers is refused, as the live sidecar refuses it",
    unknown[9] === ResultFlag.failure && unknown[10] === FailureClass.call_unreadable &&
    decoder.decode(unknown.subarray(11)) === "unknown function index -1");
}

// --- An operation a worker submitted is replayed as the server ran it:
// its submitted_prefetch, then its handle_render with no visitor.
{
  reports.length = 0;
  const answer = sidecarDispatch(registry, report);
  const body = "{\"worker\":\"send_note\",\"ended\":\"no_answer\",\"data\":{}}";
  const bodyBytes = encoder.encode(body);
  const args = Buffer.alloc(operation_context_size + 2 + 16 + 2 + bodyBytes.length);
  args.writeBigUInt64BE(1_765_000_000_123n, 0);
  args.fill(0x5e, 40, 72); // the seed; no visitor, no user
  let pos = operation_context_size;
  pos = args.writeUInt16BE(OperationValues.note_failed, pos);
  args[pos] = 0x07; pos += 16; // the id
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos);
  const frame = new Uint8Array(11 + 18 + args.length);
  const call = frame.subarray(0, buildCallFrame(frame, 11n, "submitted_prefetch", args));
  check("submitted_prefetch is read by its index", callFrameRead(call).funcIndex === 6);
  const first = Uint8Array.from(replayAnswer(answer, call));
  const again = Uint8Array.from(replayAnswer(answer, call));
  const text = decoder.decode(first);
  check("a submitted_prefetch is answered with its declarations, read from the id and data",
    first[9] === ResultFlag.success && first[10] === 1 &&
    text.includes("SELECT state FROM notes") && text.includes("send_note"),
    JSON.stringify(reports));
  check("the same submitted_prefetch, answered again: the same bytes",
    Buffer.compare(first, again) === 0);

  // Its second trip: no route section, no visitor, the body again, and
  // one row set (no rows) for its one query.
  const handleArgs = Buffer.alloc(operation_context_size + 2 + 16 + 2 + 2 + 2 +
    bodyBytes.length + 1 + 2 + 2 + 4 + 1 + 4);
  args.copy(handleArgs, 0, 0, operation_context_size);
  pos = operation_context_size;
  pos = handleArgs.writeUInt16BE(OperationValues.note_failed, pos);
  handleArgs[pos] = 0x07; pos += 16;
  pos += 2 + 2; // no route, no parameters
  pos = handleArgs.writeUInt16BE(bodyBytes.length, pos);
  handleArgs.set(bodyBytes, pos); pos += bodyBytes.length;
  handleArgs[pos] = 1; pos += 1; // one row set:
  pos = handleArgs.writeUInt16BE(1, pos); // one column,
  pos = handleArgs.writeUInt16BE(5, pos);
  pos += handleArgs.write("state", pos);
  handleArgs.writeUInt32BE(0, pos); // no rows
  const handleFrame = new Uint8Array(11 + 13 + handleArgs.length);
  const handled = replayAnswer(answer, handleFrame.subarray(0,
    buildCallFrame(handleFrame, 12n, "handle_render", handleArgs)));
  check("then its handle runs, given the failure data, and nothing renders",
    handled[9] === ResultFlag.success && decoder.decode(handled).includes("no_answer") &&
    decoder.decode(handled).endsWith("\u0000"), decoder.decode(handled.subarray(10)));
}

// --- The READY replay begins with.
{
  const hello = replayHello(OperationValues, 0xd16en, 0xabcn);
  const dv = new DataView(hello.buffer);
  check("READY: its tag, version, registry, fingerprint, build digest and role",
    hello.length === 48 && hello[0] === 0x20 &&
    dv.getUint16(1, false) === protocol_version &&
    dv.getUint32(3, false) === registryChecksum(OperationValues) &&
    dv.getBigUint64(15, false) === 0n && dv.getBigUint64(23, false) === 0xabcn &&
    dv.getBigUint64(31, false) === 0n && dv.getBigUint64(39, false) === 0xd16en &&
    hello[47] === ProcessRole.requests);
}

// --- The bin, as the server starts it: pipes in and out, in a project of its own.
{
  const project = mkdtempSync(join(tmpdir(), "tigerweb-replay-test-"));
  mkdirSync(join(project, "tigerweb"));
  const shared = `const table = (e: any) => Object.freeze(Object.assign(Object.create(null), e));
export const routeTable = []; export const prefetchKeyMap = table({}); export const prefetchParams = table({}); export const crons = table({}); export const workerFunctions = table({});
export const OperationValues = table(${JSON.stringify(OperationValues)});
export const statuses = table({ echo: ["ok"], counter: ["ok"], thrower: ["ok"] });
export const buildDigest = 0x5eedn;`;
  writeFileSync(join(project, "tigerweb/handlers.generated.ts"), `${shared}
let seen = 0;
function helper(): number { return Date.now(); }
const unrouted = { route: () => null, prefetch: () => ({}) };
export const phases = table({
  echo: {
    ...unrouted,
    handle: (ctx: any) => { console.log("handle saw", ctx.data.name); return "ok"; },
    render: (ctx: any, page: any) => page.html(\`<p>\${ctx.data.name}</p>\`),
  },
  counter: { ...unrouted, handle: () => { seen += 1; return "ok"; }, render: (_ctx: any, page: any) => page.html(\`<p>seen=\${seen}</p>\`) },
  thrower: { ...unrouted, handle: () => helper(), render: (_ctx: any, page: any) => page.html("") },
});
`);
  const calls = [callFrame(1n, "echo", "{\"name\":\"plum\"}"), callFrame(2n, "thrower", "")];
  const input = Buffer.concat(calls.flatMap((frame) => {
    const length = Buffer.alloc(4);
    length.writeUInt32LE(frame.length);
    return [length, Buffer.from(frame)];
  }));
  const bin = fileURLToPath(new URL("../src/bin/tigerweb-replay.ts", import.meta.url));
  const run = spawnSync(process.execPath, ["--import", import.meta.resolve("tsx"), bin], {
    cwd: project,
    input,
    stdio: ["pipe", "pipe", "pipe", "pipe"],
    env: { ...process.env, [replay_fd_variable]: "3" },
  });
  const fingerprint = handlersFingerprint(project);
  rmSync(project, { recursive: true });
  const stdout = String(run.stdout);
  const stderr = String(run.stderr);
  const answers = run.output[3] as Buffer | null;
  check("the bin exits when its input ends", run.status === 0, `${run.status}\n${stderr}`);
  check("what a handler prints reaches standard output", stdout.includes("handle saw plum"), stdout);
  const frames: Buffer[] = [];
  for (let pos = 0; answers !== null && pos + 4 <= answers.length;) {
    const length = answers.readUInt32LE(pos);
    frames.push(answers.subarray(pos + 4, pos + 4 + length));
    pos += 4 + length;
  }
  check("a READY, then an answer per CALL", frames.length === 3, `${frames.length} frames`);
  if (frames.length === 3) {
    check("the READY names the handlers' registry",
      frames[0].readUInt32BE(3) === registryChecksum(OperationValues));
    check("the READY states the fingerprint of the code it loaded",
      (frames[0].readBigUInt64BE(15) << 64n | frames[0].readBigUInt64BE(23)) === fingerprint);
    check("the READY states the build its generated table is of",
      frames[0].length === 48 &&
      (frames[0].readBigUInt64BE(31) << 64n | frames[0].readBigUInt64BE(39)) === 0x5eedn);
    check("the first answer is the echo's page", frames[1][9] === ResultFlag.success &&
      frames[1].includes("<p>plum</p>"));
    check("a helper that reads the clock is refused in replay too",
      frames[2][9] === ResultFlag.failure &&
      decoder.decode(frames[2].subarray(10)).includes("uses `Date.now()`"),
      decoder.decode(frames[2].subarray(10)));
  }
  check("the refusal's whole stack is printed, at the helper's line",
    stderr.includes("at helper (") && stderr.includes("handlers.generated.ts:7:"), stderr);
  const unstarted = spawnSync(process.execPath, ["--import", import.meta.resolve("tsx"), bin], {
    stdio: "pipe", env: { ...process.env, [replay_fd_variable]: "" },
  });
  check("the bin started by hand says who starts it", unstarted.status === 2 &&
    String(unstarted.stderr).includes("tiger-web replay"), String(unstarted.stderr));
}

if (failed > 0) {
  console.error(`\n${failed} replay test(s) failed.`);
  process.exit(1);
}
console.log("\nAll replay tests passed.");
