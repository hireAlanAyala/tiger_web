// worker_host.ts: a worker process runs the CALL of a slot assigned to
// it, one run at a time, and finishes it with a RESULT that says what the
// run did. A run the server stops is told so, and finishes with nothing.
//
// The region here is one the test makes in /dev/shm as the server makes
// the worker region (worker_dispatch.zig), and the test plays the
// server under rule H, the hand-off: a CALL, its length, its CRC, the
// owner, then `assignment = g`; the answer read when `done = g`, then the
// slot reclaimed (`assignment = 0`); each QUERY answered on the server's
// turn (`turn = g + k`) with its QUERY_RESULT and `reply = g + k`; a stop
// as `cancel = g`. The host reaches the region only through the native
// code (worker_slot.ts, native/shm_handoff.h): this is the process's
// half, up to the point where it is spent and its loop exits. What the
// server makes of a RESULT is tested in the simulation.
//
// Run: npx tsx packages/ts/test/worker_host_test.ts (Linux: /dev/shm)

import { AsyncResource } from "node:async_hooks";
import { spawnSync } from "node:child_process";
import { unlinkSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { WorkerHost } from "../src/worker_host.ts";
import { workerSlotsOpen, type WorkerSlots } from "../src/worker_slot.ts";
import { action } from "../src/action.ts";
import { assert } from "../src/assert.ts";
import { crcFrame } from "../src/shm_layout.ts";
import { shmAddon } from "../src/shm_client.ts";
import {
  buildCallFrame, FailureClass, HandoffRegion, ResultFlag, worker_queries_max, worker_result_max,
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

/** A slot's area: one block, room for the largest RESULT. */
const frameMax = HandoffRegion.blockSize;
const slotCount = 2;
const slotSize = HandoffRegion.blockSize + frameMax * 2;
const regionSize = HandoffRegion.regionHeaderSize + slotCount * slotSize;

const mine = 0x1111_2222_3333_4444n;
const other = 0x5555_6666_7777_8888n;
const decoder = new TextDecoder();
const encoder = new TextEncoder();

/** The id a CALL's args begin with, as a worker's ctx.id gives it. */
const idHex = "0102030405060708090a0b0c0d0e0f10";
const idLittleEndian = Uint8Array.from([16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1]);

/** What the tests' workers saw, and a way to hold one open. */
const seen: Record<string, unknown> = {};
let release: () => void = () => {};
const held = () => new Promise<void>((resolve) => { release = resolve; });

/** A library's queue, set up before any run: what it runs has lost the
 *  run's scope (action.ts). */
const pool = new AsyncResource("pool");

const workerFunctions: Record<string, any> = Object.assign(Object.create(null), {
  send_note: {
    fn: async (ctx: any) => {
      seen.ctx = { id: ctx.id, data: ctx.data, aborted: ctx.signal.aborted };
      await Promise.resolve();
      action.note_sent(ctx.id, { at: ctx.data.at });
    },
    timeout_ms: 30_000, failed: "note_failed", operations: ["note_sent"],
  },
  quiet: { fn: async () => {}, timeout_ms: 30_000, failed: "note_failed", operations: [] },
  lost: {
    fn: async (ctx: any) => {
      await Promise.resolve();
      pool.runInAsyncScope(() => {
        try { action.note_sent(ctx.id, {}); } catch { /* the callback swallows it */ }
      });
    },
    timeout_ms: 30_000, failed: "note_failed", operations: ["note_sent"],
  },
  boom: {
    fn: async () => { throw new Error("the provider is down"); },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  asserts: {
    fn: async (ctx: any) => {
      try { assert(ctx.data.amount > 0); } catch { /* the worker goes on */ }
      action.note_sent(ctx.id, {});
    },
    timeout_ms: 30_000, failed: "note_failed", operations: ["note_sent"],
  },
  too_much: {
    fn: async (ctx: any) => { action.note_sent(ctx.id, { text: "x".repeat(worker_result_max) }); },
    timeout_ms: 30_000, failed: "note_failed", operations: ["note_sent"],
  },
  returns: {
    fn: async () => ({ sent: true }), timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  reads: {
    fn: async (_ctx: any, db: any) => {
      seen.row = await db.query("SELECT n FROM t WHERE id = ?1", 5);
      seen.rows = await db.queryAll("SELECT n FROM t");
      try {
        await db.query("SELECT n FROM t WHERE x");
      } catch (e: any) {
        seen.refused = e.message;
      }
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  misspelt: {
    fn: async (ctx: any, db: any) => {
      await db.query("SELECT n FROM t WHERE id = ?1", ctx.data.idd);
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  misspelt_column: {
    fn: async (_ctx: any, db: any) => {
      for (const row of await db.queryAll("SELECT n FROM t")) seen.column = row.nn;
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  misspelt_line: {
    fn: async (ctx: any, db: any) => {
      try {
        await db.queryAll("SELECT n FROM t WHERE id = ?1", ctx.data.idd);
      } catch (e: any) {
        seen.line = String(e.stack).split("\n")[1];
      }
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  names_undefined: {
    fn: async (ctx: any) => { action.note_sent(ctx.id, { at: ctx.data.att }); },
    timeout_ms: 30_000, failed: "note_failed", operations: ["note_sent"],
  },
  many: {
    fn: async (_ctx: any, db: any) => {
      for (let i = 0; i < worker_queries_max; i++) await db.queryAll("SELECT 1");
      try {
        await db.queryAll("SELECT 1");
      } catch (e: any) {
        seen.past = e.message;
      }
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
  waits: {
    fn: async (ctx: any, db: any) => {
      await held();
      seen.aborted = ctx.signal.aborted;
      seen.reason = String(ctx.signal.reason?.message);
      try {
        await db.query("SELECT 1");
      } catch (e: any) {
        seen.afterStop = e.message;
      }
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  },
});
const OperationValues = Object.freeze(Object.assign(Object.create(null), {
  root: 0, note_sent: 3, note_failed: 4,
}));

const reported: string[] = [];

/** The server's view of a region: its bytes, and its own record of each
 *  slot's standing assignment and of the queries it answered. */
interface Region {
  name: string;
  buf: Buffer;
  next: bigint;
  assignments: bigint[];
  answered: number[];
}

let regions = 0;
const made: string[] = [];

/** A fresh region, as the server makes it, and a host of process `mine`
 *  over it. */
function regionWithHost(): { region: Region; host: WorkerHost } {
  regions += 1;
  const name = `tiger-worker-host-test-${process.pid}-${regions}`;
  const bytes = Buffer.alloc(regionSize);
  bytes.writeUInt16LE(slotCount, 0);
  bytes.writeUInt32LE(frameMax, 4);
  writeFileSync(`/dev/shm/${name}`, bytes);
  made.push(name);
  const buf: Buffer = shmAddon().mmapShm(`/${name}`, regionSize);
  const region: Region = {
    name, buf, next: HandoffRegion.assignmentFirst, assignments: [0n, 0n], answered: [0, 0],
  };
  const host = new WorkerHost(workerSlotsOpen(name, mine), { workerFunctions, OperationValues },
    (line) => reported.push(line));
  return { region, host };
}

const headerOf = (slot: number) => HandoffRegion.regionHeaderSize + slot * slotSize;
const word = (region: Region, slot: number, offset: number) =>
  region.buf.readBigUInt64LE(headerOf(slot) + offset);
const wordSet = (region: Region, slot: number, offset: number, value: bigint) =>
  region.buf.writeBigUInt64LE(value, headerOf(slot) + offset);

/** The server's frame in a slot's request area: its length, its CRC. */
function requestWrite(region: Region, slot: number, frame: Uint8Array): void {
  const header = headerOf(slot);
  region.buf.set(frame, header + HandoffRegion.requestAreaOffset);
  region.buf.writeUInt32LE(frame.length, header + HandoffRegion.requestLen);
  region.buf.writeUInt32LE(crcFrame(frame.length, frame), header + HandoffRegion.requestCrc);
}

/** Publish the worker `name` to `owner` in `slot`, as the server does:
 *  the slot reclaimed first if its last run finished; the frame, its
 *  length and CRC, `owner`, then `assignment = g`. */
function dispatch(
  region: Region, slot: number, owner: bigint, requestId: bigint, name: string, data: string,
): bigint {
  if (region.assignments[slot] !== 0n) reclaim(region, slot);
  const dataBytes = encoder.encode(data);
  const args = new Uint8Array(16 + dataBytes.length);
  args.set(idLittleEndian, 0);
  args.set(dataBytes, 16);
  const frame = new Uint8Array(frameMax);
  const length = buildCallFrame(frame, requestId, name, args);
  requestWrite(region, slot, frame.subarray(0, length));
  wordSet(region, slot, HandoffRegion.owner, owner);
  const assignment = region.next;
  region.next += HandoffRegion.assignmentStep;
  region.assignments[slot] = assignment;
  region.answered[slot] = 0;
  wordSet(region, slot, HandoffRegion.assignment, assignment);
  return assignment;
}

/** The slot is the server's again: `assignment = 0`, once its process
 *  has finished. */
function reclaim(region: Region, slot: number): void {
  const g = region.assignments[slot];
  if (g === 0n) return;
  if (word(region, slot, HandoffRegion.done) !== g) {
    throw new Error(`the test reclaims slot ${slot} before its process finished`);
  }
  region.assignments[slot] = 0n;
  wordSet(region, slot, HandoffRegion.assignment, 0n);
}

/** The server stops the run in `slot`: `cancel = g`, one store. */
function stop(region: Region, slot: number): void {
  wordSet(region, slot, HandoffRegion.cancel, region.assignments[slot]);
}

/** The process finished the slot's run (`done = g`): its answer, as the
 *  server reads it then (empty: finished with nothing), or null. */
function answerOf(region: Region, slot: number): Buffer | null {
  const g = region.assignments[slot];
  if (g === 0n || word(region, slot, HandoffRegion.done) !== g) return null;
  const header = headerOf(slot);
  const length = region.buf.readUInt32LE(header + HandoffRegion.responseLen);
  const at = header + HandoffRegion.requestAreaOffset + frameMax;
  const frame = region.buf.subarray(at, at + length);
  if (crcFrame(length, frame) !== region.buf.readUInt32LE(header + HandoffRegion.responseCrc)) {
    return null;
  }
  return frame;
}

/** A row set of one column `n`, an integer, one row per value. */
function rowSet(values: number[]): Buffer {
  const set = Buffer.alloc(2 + 2 + 1 + 4 + values.length * 9);
  let pos = set.writeUInt16BE(1, 0);
  pos = set.writeUInt16BE(1, pos);
  pos += set.write("n", pos);
  pos = set.writeUInt32BE(values.length, pos);
  for (const value of values) {
    set[pos] = 0x01; pos += 1;
    pos = set.writeBigInt64LE(BigInt(value), pos);
  }
  return set;
}

/** Play the server for a slot, on its turn (`turn = g + k`, the next k):
 *  answer the QUERY with a row set of the query's one integer parameter
 *  (or none), or with no row set for SQL with a `WHERE x`; add its SQL
 *  to `queries`; then `reply = g + k`. */
function serverAnswer(region: Region, slot: number, queries: string[]): void {
  const g = region.assignments[slot];
  if (g === 0n) return;
  const k = BigInt(region.answered[slot] + 1);
  if (word(region, slot, HandoffRegion.turn) !== g + k) return;
  const header = headerOf(slot);
  const length = region.buf.readUInt32LE(header + HandoffRegion.responseLen);
  const at = header + HandoffRegion.requestAreaOffset + frameMax;
  const frame = Buffer.from(region.buf.subarray(at, at + length));
  if (frame[0] !== 0x12) throw new Error("a turn handed over with no QUERY");
  const requestId = frame.readBigUInt64BE(1);
  const queryId = frame.readUInt16BE(9);
  const sqlLength = frame.readUInt16BE(11);
  const sql = decoder.decode(frame.subarray(13, 13 + sqlLength));
  const paramCount = frame[13 + sqlLength + 1];
  const param = paramCount === 1 ? Number(frame.readBigInt64LE(13 + sqlLength + 3)) : 1;
  queries.push(sql);
  const resultHeader = Buffer.alloc(1 + 8 + 2);
  resultHeader[0] = 0x13;
  resultHeader.writeBigUInt64BE(requestId, 1);
  resultHeader.writeUInt16BE(queryId, 9);
  const rows = sql.includes("WHERE x") ? Buffer.alloc(0) : rowSet([param, param + 1]);
  requestWrite(region, slot, Buffer.concat([resultHeader, rows]));
  region.answered[slot] += 1;
  wordSet(region, slot, HandoffRegion.reply, g + k);
}

/** Poll, as the host's loop does, and let the run go on, until `done`
 *  says so; playing the server's side of a slot's queries. */
async function pump(host: WorkerHost, done: () => boolean, serve?: { region: Region;
  slot: number; queries: string[]; }): Promise<boolean> {
  for (let i = 0; i < 10_000; i++) {
    if (serve !== undefined) serverAnswer(serve.region, serve.slot, serve.queries);
    host.poll();
    if (done()) return true;
    await new Promise((resolve) => setImmediate(resolve));
  }
  return false;
}

/** The RESULT payload after [tag][request_id]: from the flag on. */
function resultOf(region: Region, slot: number, requestId: bigint): Buffer | null {
  const frame = answerOf(region, slot);
  if (frame === null || frame.length < 9 || frame[0] !== 0x11) return null;
  if (frame.readBigUInt64BE(1) !== requestId) return null;
  return frame.subarray(9);
}

// --- A run that names an operation: its RESULT is the operation, the
// id and the data, and the run's ctx is the CALL's id and data.
{
  console.log("a run that names an operation:");
  const { region, host } = regionWithHost();
  dispatch(region, 1, mine, 41n, "send_note", "{\"at\":7}");
  const answered = await pump(host, () => !host.running && answerOf(region, 1) !== null);
  const result = resultOf(region, 1, 41n);
  check("answered, in its own slot", answered && result !== null && answerOf(region, 0) === null);
  check("its ctx: the id as hex, the data, a signal not aborted",
    JSON.stringify(seen.ctx) === JSON.stringify({ id: idHex, data: { at: 7 }, aborted: false }),
    JSON.stringify(seen.ctx));
  check("success, and the operation's value, u16 big-endian",
    result !== null && result[0] === ResultFlag.success && result.readUInt16BE(1) === 3);
  check("then the id, 16 bytes little-endian", result !== null &&
    Buffer.from(result.subarray(3, 19)).equals(Buffer.from(idLittleEndian)));
  check("then the data", result !== null && decoder.decode(result.subarray(19)) === "{\"at\":7}",
    result === null ? "" : decoder.decode(result.subarray(19)));
  check("done = g, and nothing more: no turn, the slot's assignment still the server's",
    word(region, 1, HandoffRegion.turn) === 0n &&
    word(region, 1, HandoffRegion.assignment) === region.assignments[1]);
}

// --- What else a run can end as: nothing named, a throw, a value
// returned. A run that ended, failed or not, leaves its process to run
// the next (`a process after a run that failed`, below); here each is
// on a process of its own. A failure's RESULT is [flag][class][text].
{
  console.log("other ends of a run:");
  const { region, host } = regionWithHost();
  dispatch(region, 0, mine, 42n, "quiet", "{}");
  await pump(host, () => !host.running && answerOf(region, 0) !== null);
  const none = resultOf(region, 0, 42n);
  check("named nothing: success, operation 0, nothing after",
    none !== null && none.length === 3 && none[0] === ResultFlag.success &&
    none.readUInt16BE(1) === 0, String(none?.toString("hex")));
  check("named nothing: the process runs the next run", !host.spent);
  dispatch(region, 0, mine, 47n, "send_note", "{\"at\":8}");
  await pump(host, () => !host.running && resultOf(region, 0, 47n) !== null);
  const named = resultOf(region, 0, 47n);
  check("and it does", named !== null && named[0] === ResultFlag.success &&
    named.readUInt16BE(1) === 3 && !host.spent);

  type Class = keyof typeof FailureClass;
  const failures: Array<[string, bigint, string, string, Class, (text: string) => boolean]> = [
    ["threw: failure, class threw, then what it threw", 43n, "boom", "{}", "threw",
      (text) => text === "the provider is down"],
    ["returned a value: a failure", 44n, "returns", "{}", "threw",
      (text) => text.includes("a worker returns nothing")],
    ["data that is not an object: a CALL not read", 45n, "quiet", "[1]", "call_unreadable",
      (text) => text === "the CALL of .quiet has data that is not an object"],
    ["a query given undefined: a failure, naming the value and the SQL", 49n, "misspelt",
      "{\"id\":5}", "threw", (text) => text === "db.query: ?1 is undefined, as a misspelt name " +
        "is; write null if empty is meant. The SQL: SELECT n FROM t WHERE id = ?1"],
    ["an action named with undefined in its data: a failure", 50n, "names_undefined",
      "{\"at\":5}", "threw", (text) => text === "action.note_sent: the data's at is undefined, " +
        "which JSON cannot carry; write null if empty is meant"],
    ["a call that lost the run's scope, swallowed: a failure, not none", 48n, "lost", "{}",
      "threw", (text) => text.startsWith("action.note_sent: the worker .lost is running, but " +
        "this call lost its run")],
    ["a failed assertion it caught: class assertion, naming the line, and no action", 52n,
      "asserts", "{\"amount\":0}", "assertion",
      (text) => /^assertion failed \(at .*worker_host_test\.ts:\d+:\d+\)?\)$/.test(text)],
    ["an action's data past its limit: class limit, the limit named", 53n, "too_much", "{}",
      "limit", (text) => text.includes("(worker_result_max)")],
  ];
  for (const [what, requestId, name, data, failureClass, textOk] of failures) {
    const { region, host } = regionWithHost();
    dispatch(region, 0, mine, requestId, name, data);
    await pump(host, () => !host.running && resultOf(region, 0, requestId) !== null);
    const result = resultOf(region, 0, requestId);
    const text = result === null ? "" : decoder.decode(result.subarray(2));
    check(what, result !== null && result[0] === ResultFlag.failure &&
      result[1] === FailureClass[failureClass] && textOk(text),
      `${result?.[1]} ${text}`);
  }
  {
    const { region, host } = regionWithHost();
    dispatch(region, 0, mine, 51n, "misspelt_line", "{}");
    await pump(host, () => !host.running && answerOf(region, 0) !== null);
    check("a refused query's stack starts at the worker's line",
      String(seen.line).includes("worker_host_test.ts"), String(seen.line));
  }
  check("and it is reported, with its class",
    reported.includes("[worker] .boom failed (threw): the provider is down"),
    String(reported.at(-1)));
}

// --- A run that failed, of any class, costs its process nothing: the
// same process takes the next run, in the same slot or another, and is
// never spent (the adapters' contract, 2.7). Only a run the server
// stopped spends it (below).
{
  console.log("a process after a run that failed:");
  const { region, host } = regionWithHost();
  const ends: Array<[string, string, string, Class]> = [
    ["a throw", "boom", "{}", "threw"],
    ["an assertion", "asserts", "{\"amount\":0}", "assertion"],
    ["a limit", "too_much", "{}", "limit"],
    ["a CALL it could not read", "quiet", "[1]", "call_unreadable"],
  ];
  let requestId = 80n;
  for (const [what, name, data, failureClass] of ends) {
    dispatch(region, 0, mine, requestId, name, data);
    await pump(host, () => !host.running && resultOf(region, 0, requestId) !== null);
    const failure = resultOf(region, 0, requestId);
    check(`${what}: failed, class ${failureClass}`, failure !== null &&
      failure[0] === ResultFlag.failure && failure[1] === FailureClass[failureClass]);
    check(`${what}: not spent`, !host.spent);
    reclaim(region, 0);
    check(`${what}: not spent once the slot is reclaimed`, !host.spent);
    // The next run, in the other slot: the same process answers it.
    dispatch(region, 1, mine, requestId + 1n, "send_note", "{\"at\":9}");
    await pump(host, () => !host.running && resultOf(region, 1, requestId + 1n) !== null);
    const next = resultOf(region, 1, requestId + 1n);
    check(`${what}: the same process answers the next run`, next !== null &&
      next[0] === ResultFlag.success && next.readUInt16BE(1) === 3 && !host.spent,
      String(next?.toString("hex")));
    reclaim(region, 1);
    requestId += 2n;
  }
}

// --- A failure's text is cut to what a RESULT carries.
{
  const { region, host } = regionWithHost();
  workerFunctions.long = {
    fn: async () => { throw new Error("x".repeat(worker_result_max * 2)); },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  };
  dispatch(region, 0, mine, 46n, "long", "{}");
  await pump(host, () => !host.running && resultOf(region, 0, 46n) !== null);
  const cut = resultOf(region, 0, 46n);
  check("a long failure is cut to worker_result_max bytes, after its class",
    cut !== null && cut.length === 2 + worker_result_max, String(cut?.length));
}

// --- A run's queries go over its slot, in turns: a QUERY under
// turn = g + k, the server's QUERY_RESULT under reply = g + k, a row or
// rows; a query the server could not run rejects.
{
  console.log("a run's queries:");
  const { region, host } = regionWithHost();
  const queries: string[] = [];
  const g = dispatch(region, 1, mine, 50n, "reads", "{}");
  const ended = await pump(host, () => !host.running && resultOf(region, 1, 50n) !== null,
    { region, slot: 1, queries });
  const result = resultOf(region, 1, 50n);
  check("the run ended, named nothing", ended && result !== null &&
    result[0] === ResultFlag.success && result.readUInt16BE(1) === 0,
    String(result && decoder.decode(result)));
  check("three QUERYs, in order", queries.join("|") ===
    "SELECT n FROM t WHERE id = ?1|SELECT n FROM t|SELECT n FROM t WHERE x", queries.join("|"));
  check("each on its own turn: the last g + 3", word(region, 1, HandoffRegion.turn) === g + 3n &&
    word(region, 1, HandoffRegion.reply) === g + 3n);
  check("query: the first row, with its parameter", JSON.stringify(seen.row) === "{\"n\":5}",
    JSON.stringify(seen.row));
  check("queryAll: every row", JSON.stringify(seen.rows) === "[{\"n\":1},{\"n\":2}]",
    JSON.stringify(seen.rows));
  check("a query the server could not run rejects", String(seen.refused).startsWith(
    "db.query failed (the server's log says why)"), String(seen.refused));
}

// --- A column the query did not return: the run fails, as it threw.
{
  const { region, host } = regionWithHost();
  dispatch(region, 1, mine, 52n, "misspelt_column", "{}");
  await pump(host, () => !host.running && resultOf(region, 1, 52n) !== null,
    { region, slot: 1, queries: [] });
  const result = resultOf(region, 1, 52n);
  const text = result === null ? "" : decoder.decode(result.subarray(2));
  check("a column the query did not return fails the run, naming the query",
    result !== null && result[0] === ResultFlag.failure && result[1] === FailureClass.threw &&
      text === 'a row of `SELECT n FROM t` has no column "nn"; it has n', text);
}

// --- Queries asked at once (`Promise.all`) are handed over one at a
// time, each once the one before has its answer: a run has one QUERY
// standing, in the order it asked them. One refused before it is sent
// takes no turn.
{
  console.log("queries asked at once:");
  const { region, host } = regionWithHost();
  const queries: string[] = [];
  workerFunctions.at_once = {
    fn: async (_ctx: any, db: any) => {
      const refused = db.query("", 1).then(
        () => "answered", (e: any) => e.message);
      seen.atOnce = await Promise.all([
        db.query("SELECT n FROM t WHERE id = ?1", 7),
        db.queryAll("SELECT n FROM t WHERE id = ?1", 8),
        refused,
        db.query("SELECT n FROM t WHERE id = ?1", 9),
      ]);
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  };
  // The server, checked at each of its turns: the k-th QUERY's id is
  // k - 1, and no QUERY is handed over before the last one's answer was
  // taken (the native code refuses it: the run would throw).
  const g = dispatch(region, 0, mine, 52n, "at_once", "{}");
  const ended = await pump(host, () => !host.running && resultOf(region, 0, 52n) !== null,
    { region, slot: 0, queries });
  const result = resultOf(region, 0, 52n);
  check("the run ended, named nothing", ended && result !== null &&
    result[0] === ResultFlag.success, String(result && decoder.decode(result)));
  check("three QUERYs handed over, in the order asked", queries.length === 3 &&
    queries.every((sql) => sql === "SELECT n FROM t WHERE id = ?1"), queries.join("|"));
  check("each on its own turn, the last g + 3", word(region, 0, HandoffRegion.turn) === g + 3n &&
    word(region, 0, HandoffRegion.reply) === g + 3n);
  const answers = seen.atOnce as unknown[];
  check("each answered with its own rows", JSON.stringify(answers?.[0]) === "{\"n\":7}" &&
    JSON.stringify(answers?.[1]) === "[{\"n\":8},{\"n\":9}]" &&
    JSON.stringify(answers?.[3]) === "{\"n\":9}", JSON.stringify(answers));
  check("the one refused before it was sent took no turn", typeof answers?.[2] === "string" &&
    String(answers?.[2]).startsWith("db.query:"), String(answers?.[2]));
}

// --- Queries the run did not wait for: the one handed over before its
// function returned is answered before the finish (the answer area is
// the server's until its reply), one queued behind it is refused, and
// nothing of the slot is looked at after `done`.
{
  const { region, host } = regionWithHost();
  const queries: string[] = [];
  workerFunctions.forgets = {
    fn: async (_ctx: any, db: any) => {
      seen.forgotten = [
        db.queryAll("SELECT 1").then(() => "answered", (e: any) => e.message),
        db.queryAll("SELECT 2").then(() => "answered", (e: any) => e.message),
      ];
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  };
  let after = 0;
  const g = dispatch(region, 1, mine, 53n, "forgets", "{}");
  // Count every look at the slot made after `done`.
  const slots = (host as any).slots;
  const reply = slots.reply;
  slots.reply = (call: any, k: number, queryId: number) => {
    if (word(region, 1, HandoffRegion.done) === call.assignment) after += 1;
    return reply(call, k, queryId);
  };
  await pump(host, () => word(region, 1, HandoffRegion.turn) === g + 1n);
  for (let i = 0; i < 50; i++) {
    host.poll();
    await new Promise((resolve) => setImmediate(resolve));
  }
  check("its function returned, its QUERY standing: not finished", host.running &&
    word(region, 1, HandoffRegion.done) === 0n);
  const ended = await pump(host, () => !host.running && answerOf(region, 1) !== null,
    { region, slot: 1, queries });
  const finished = resultOf(region, 1, 53n);
  reclaim(region, 1);
  for (let i = 0; i < 200; i++) await new Promise((resolve) => setImmediate(resolve));
  slots.reply = reply;
  check("finished once answered, after the one QUERY", ended &&
    word(region, 1, HandoffRegion.done) === g && queries.join("|") === "SELECT 1" &&
    finished !== null && finished[0] === ResultFlag.success, queries.join("|"));
  check("no look at the slot after done", after === 0, String(after));
  const [first, second] = await Promise.all(seen.forgotten as Promise<string>[]);
  check("the one handed over is answered", first === "answered", first);
  check("the one queued behind it is refused", second ===
    "db.queryAll: the worker .forgets has already ended", second);
}

// --- A run makes at most worker_queries_max queries; the next is
// refused here, before it is sent.
{
  const { region, host } = regionWithHost();
  const queries: string[] = [];
  dispatch(region, 0, mine, 51n, "many", "{}");
  await pump(host, () => !host.running && resultOf(region, 0, 51n) !== null,
    { region, slot: 0, queries });
  check(`${worker_queries_max} queries sent, and no more`, queries.length === worker_queries_max,
    String(queries.length));
  check("the one past them is refused", String(seen.past) ===
    `db.queryAll: a worker may make ${worker_queries_max} queries (worker_queries_max), and ` +
    "this one has",
    String(seen.past));
}

// --- The stop: the server stores cancel = g. The run's signal is
// aborted, its queries are refused, and once its function settles the
// slot is finished with nothing.
{
  console.log("a run the server stops:");
  const { region, host } = regionWithHost();
  dispatch(region, 0, mine, 60n, "waits", "{}");
  await pump(host, () => host.running);
  stop(region, 0);
  host.poll();
  release();
  const settled = await pump(host, () => !host.running);
  const ended = "the run of .waits has ended: its timeout passed, or it made too many queries";
  check("its signal is aborted, saying why", settled && seen.aborted === true &&
    seen.reason === ended, `${seen.aborted} ${seen.reason}`);
  check("a query after the stop is refused, and hands nothing over",
    seen.afterStop === `db.query: ${ended}` && word(region, 0, HandoffRegion.turn) === 0n,
    String(seen.afterStop));
  const answer = answerOf(region, 0);
  check("finished with nothing: zero bytes, their checksum, done = g",
    answer !== null && answer.length === 0, String(answer?.length));
  check("and it is reported", reported.at(-1)?.startsWith(
    "[worker] .waits ended after the server stopped its run") === true, String(reported.at(-1)));
  check("not spent until the server takes the slot back", !host.spent);
  reclaim(region, 0);
  check("then spent", host.spent);
  dispatch(region, 1, mine, 62n, "quiet", "{}");
  check("and runs nothing more", !host.poll() && !host.running && answerOf(region, 1) === null);
}

// --- A run stopped while its QUERY waits: the wait ends on cancel, the
// query rejects, and the run finishes with nothing.
{
  const { region, host } = regionWithHost();
  workerFunctions.asks_once = {
    fn: async (_ctx: any, db: any) => {
      try {
        await db.query("SELECT n FROM t WHERE id = ?1", 1);
      } catch (e: any) {
        seen.waited = e.message;
      }
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  };
  const g = dispatch(region, 0, mine, 63n, "asks_once", "{}");
  await pump(host, () => word(region, 0, HandoffRegion.turn) === g + 1n);
  stop(region, 0);
  await pump(host, () => !host.running && answerOf(region, 0) !== null);
  check("its QUERY's wait ends stopped", String(seen.waited).endsWith(
    "the run of .asks_once has ended: its timeout passed, or it made too many queries"),
    String(seen.waited));
  check("and the run finishes with nothing", answerOf(region, 0)?.length === 0);
}

// --- The native code refuses a QUERY_RESULT that is not the query's.
{
  const { region, host } = regionWithHost();
  workerFunctions.asks_broken = {
    fn: async (_ctx: any, db: any) => {
      try {
        await db.query("SELECT n FROM t");
      } catch (e: any) {
        seen.broken = e.message;
      }
    },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  };
  const g = dispatch(region, 0, mine, 64n, "asks_broken", "{}");
  await pump(host, () => word(region, 0, HandoffRegion.turn) === g + 1n);
  // Another query's id.
  const frame = Buffer.alloc(1 + 8 + 2);
  frame[0] = 0x13;
  frame.writeBigUInt64BE(64n, 1);
  frame.writeUInt16BE(7, 9);
  requestWrite(region, 0, frame);
  wordSet(region, 0, HandoffRegion.reply, g + 1n);
  await pump(host, () => !host.running && answerOf(region, 0) !== null);
  check("a QUERY_RESULT of another query rejects the query",
    seen.broken === "db.query: the server's answer is not this query's", String(seen.broken));
}

// --- A slot whose area cannot hold the largest RESULT is refused.
{
  let thrown = "";
  try {
    const slots = { slotCount: 1, frameMax: worker_result_max } as unknown as WorkerSlots;
    new WorkerHost(slots, { workerFunctions, OperationValues }, () => {});
  } catch (e: any) {
    thrown = String(e?.message ?? e);
  }
  check("a slot area smaller than the largest RESULT is refused",
    thrown.includes("a slot's area holds the largest RESULT"), thrown);
}

// --- Only the CALLs assigned to this process are run.
{
  console.log("which CALLs are this process's:");
  const { region, host } = regionWithHost();
  dispatch(region, 0, other, 70n, "quiet", "{}");
  host.poll();
  check("a CALL for another process is not run, nor finished",
    !host.running && word(region, 0, HandoffRegion.done) === 0n);
  // One cancelled before this process took it: finished with nothing as
  // it is taken, not run.
  const g = dispatch(region, 1, mine, 73n, "quiet", "{}");
  stop(region, 1);
  host.poll();
  check("a CALL cancelled before it is taken is finished with nothing, not run",
    !host.running && word(region, 1, HandoffRegion.done) === g && answerOf(region, 1)?.length === 0);
}

// --- One run at a time: a second CALL for this process while a run is
// on breaks the rule the server keeps, and the process ends.
{
  const { region, host } = regionWithHost();
  dispatch(region, 0, mine, 71n, "waits", "{}");
  await pump(host, () => host.running);
  dispatch(region, 1, mine, 72n, "quiet", "{}");
  let thrown = "";
  try {
    host.poll();
  } catch (e: any) {
    thrown = String(e?.message ?? e);
  }
  check("a second run while one is on throws", thrown.startsWith(
    "[worker] the server gave this process a second run (slot 1, request 72) while slot 0 " +
    "runs one"), thrown);
  // The server ends both runs: the first one is stopped.
  stop(region, 0);
  host.poll();
  release();
  await pump(host, () => !host.running);
}

// --- What a process is, the server says in TIGERWEB_ROLE. The bin
// refuses to start without it, naming it, rather than run as a request
// process; ROLE, a name a developer's wrapper may use, is not read.
{
  console.log("the role, in the environment:");
  const bin = fileURLToPath(new URL("../src/bin/tigerweb-sidecar.ts", import.meta.url));
  const start = (role: Record<string, string>) => {
    const env: Record<string, string | undefined> = { ...process.env, ...role };
    if (!("TIGERWEB_ROLE" in role)) delete env.TIGERWEB_ROLE;
    if (!("TIGERWEB_PROCESS" in role)) delete env.TIGERWEB_PROCESS;
    return spawnSync(process.execPath, ["--import", "tsx", bin, "tiger-test", ""],
      { env, encoding: "utf8", timeout: 30_000 });
  };
  const unset = start({ ROLE: "worker" });
  check("unset: an error that names it, and the process exits", unset.status === 1 &&
    unset.stderr.includes("error: TIGERWEB_ROLE is not set"), `${unset.status} ${unset.stderr}`);
  const wrong = start({ TIGERWEB_ROLE: "workers" });
  check("a value that is no role: an error", wrong.status === 1 &&
    wrong.stderr.includes("error: TIGERWEB_ROLE is \"workers\"; it is \"requests\" or \"worker\""),
    `${wrong.status} ${wrong.stderr}`);
  // The id the server started it with: a worker process is started
  // only so, and an id that is none is refused.
  const unsetId = start({ TIGERWEB_ROLE: "worker" });
  check("a worker process with no TIGERWEB_PROCESS: an error that names it", unsetId.status === 1 &&
    unsetId.stderr.includes("error: TIGERWEB_PROCESS is not set"),
    `${unsetId.status} ${unsetId.stderr}`);
  for (const text of ["0", "01", "x1", "18446744073709551616", ""]) {
    const noId = start({ TIGERWEB_ROLE: "requests", TIGERWEB_PROCESS: text });
    check(`TIGERWEB_PROCESS ${JSON.stringify(text)}: an error`, noId.status === 1 &&
      noId.stderr.includes(`error: TIGERWEB_PROCESS is ${JSON.stringify(text)}`),
      `${noId.status} ${noId.stderr}`);
  }
}

for (const name of made) unlinkSync(`/dev/shm/${name}`);

if (failed > 0) {
  console.error(`worker_host_test: ${failed} failed`);
  process.exit(1);
}
console.log("worker_host_test: all passed");
process.exit(0);
