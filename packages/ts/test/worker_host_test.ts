// worker_host.ts: a worker process runs the CALL of a slot that names
// it, one run at a time, and answers it with a RESULT that says what the
// run did. A run whose slot stops naming it is stopped.
//
// The region here is a buffer the test writes the way the server writes
// the worker region (worker_dispatch.zig): a CALL, its length, its CRC,
// the owner, then server_seq. The test plays the server's side of a
// run's queries too. What the server makes of a RESULT, and when it
// withdraws a slot, is tested in the simulation; this is the process's
// half, up to the point where it is spent and its loop exits. It needs
// no native addon: the host is given the region.
//
// Run: npx tsx packages/ts/test/worker_host_test.ts

import { AsyncResource } from "node:async_hooks";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { WorkerHost } from "../src/worker_host.ts";
import { action } from "../src/action.ts";
import { crcFrame, sequenceNext } from "../src/shm_layout.ts";
import {
  buildCallFrame, ResultFlag, SlotHeader, worker_queries_max, worker_result_max,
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

/** A slot's area: room for the largest RESULT, and no more than a test
 *  needs. */
const frameMax = 2 * worker_result_max;
const slotCount = 2;
const regionHeader = 64;
const slotHeader = 64;
const slotPair = slotHeader + frameMax * 2;
/** Slot header offsets: the counts, the frames' lengths and checksums. */
const serverSeqAt = 0;
const sidecarSeqAt = 4;
const requestLenAt = 8;
const responseLenAt = 12;
const requestCrcAt = 16;
const responseCrcAt = 20;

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

/** A region with its slots empty, and a host of process `mine` over it. */
function regionWithHost(): { buf: Buffer; host: WorkerHost } {
  const buf = Buffer.alloc(regionHeader + slotCount * slotPair);
  const host = new WorkerHost({ buf, slotCount, frameMax }, mine,
    { workerFunctions, OperationValues }, (line) => reported.push(line));
  return { buf, host };
}

const headerOf = (slot: number) => regionHeader + slot * slotPair;

/** The server moves server_seq to its next number last: the frame is
 *  whole before it. The number wraps past 2^32 - 1 to 1. */
function serverSeqRaise(buf: Buffer, slot: number): void {
  const at = headerOf(slot) + serverSeqAt;
  buf.writeUInt32LE(sequenceNext(buf.readUInt32LE(at)), at);
}

/** The server's frame in a slot's request area: its length, its CRC. */
function requestWrite(buf: Buffer, slot: number, frame: Uint8Array): void {
  const header = headerOf(slot);
  buf.set(frame, header + slotHeader);
  buf.writeUInt32LE(frame.length, header + requestLenAt);
  buf.writeUInt32LE(crcFrame(frame.length, frame), header + requestCrcAt);
}

/** Dispatch the worker `name` to `owner` in `slot`, as the server does. */
function dispatch(
  buf: Buffer, slot: number, owner: bigint, requestId: bigint, name: string, data: string,
): void {
  const dataBytes = encoder.encode(data);
  const args = new Uint8Array(16 + dataBytes.length);
  args.set(idLittleEndian, 0);
  args.set(dataBytes, 16);
  const frame = new Uint8Array(frameMax);
  const length = buildCallFrame(frame, requestId, name, args);
  requestWrite(buf, slot, frame.subarray(0, length));
  buf.writeBigUInt64LE(owner, headerOf(slot) + SlotHeader.owner.offset);
  serverSeqRaise(buf, slot);
}

/** The process's answer in a slot: its frame, if its count says one is there. */
function answerOf(buf: Buffer, slot: number): Buffer | null {
  const header = headerOf(slot);
  if (buf.readUInt32LE(header + sidecarSeqAt) !== buf.readUInt32LE(header + serverSeqAt)) {
    return null;
  }
  const length = buf.readUInt32LE(header + responseLenAt);
  const at = header + slotHeader + frameMax;
  const frame = buf.subarray(at, at + length);
  if (crcFrame(length, frame) !== buf.readUInt32LE(header + responseCrcAt)) return null;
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

/** Play the server for a slot: answer each QUERY in it, with a row set
 *  of the query's one integer parameter (or none), or with no row set
 *  for SQL with a `WHERE x`, and add its SQL to `queries`. */
function serverAnswer(buf: Buffer, slot: number, queries: string[]): void {
  const frame = answerOf(buf, slot);
  if (frame === null || frame.length === 0 || frame[0] !== 0x12) return;
  const requestId = frame.readBigUInt64BE(1);
  const queryId = frame.readUInt16BE(9);
  const sqlLength = frame.readUInt16BE(11);
  const sql = decoder.decode(frame.subarray(13, 13 + sqlLength));
  const paramCount = frame[13 + sqlLength + 1];
  const param = paramCount === 1 ? Number(frame.readBigInt64LE(13 + sqlLength + 3)) : 1;
  queries.push(sql);
  const header = Buffer.alloc(1 + 8 + 2);
  header[0] = 0x13;
  header.writeBigUInt64BE(requestId, 1);
  header.writeUInt16BE(queryId, 9);
  const rows = sql.includes("WHERE x") ? Buffer.alloc(0) : rowSet([param, param + 1]);
  requestWrite(buf, slot, Buffer.concat([header, rows]));
  serverSeqRaise(buf, slot);
}

/** Poll, as the host's loop does, and let the run go on, until `done`
 *  says so; playing the server's side of a slot's queries. */
async function pump(host: WorkerHost, done: () => boolean, serve?: { buf: Buffer; slot: number;
  queries: string[]; }): Promise<boolean> {
  for (let i = 0; i < 10_000; i++) {
    if (serve !== undefined) serverAnswer(serve.buf, serve.slot, serve.queries);
    host.poll();
    if (done()) return true;
    await new Promise((resolve) => setImmediate(resolve));
  }
  return false;
}

/** The RESULT payload after [tag][request_id]: from the flag on. */
function resultOf(buf: Buffer, slot: number, requestId: bigint): Buffer | null {
  const frame = answerOf(buf, slot);
  if (frame === null || frame.length < 9 || frame[0] !== 0x11) return null;
  if (frame.readBigUInt64BE(1) !== requestId) return null;
  return frame.subarray(9);
}

// --- A run that names an operation: its RESULT is the operation, the
// id and the data, and the run's ctx is the CALL's id and data.
{
  console.log("a run that names an operation:");
  const { buf, host } = regionWithHost();
  dispatch(buf, 1, mine, 41n, "send_note", "{\"at\":7}");
  const answered = await pump(host, () => !host.running && answerOf(buf, 1) !== null);
  const result = resultOf(buf, 1, 41n);
  check("answered, in its own slot", answered && result !== null && answerOf(buf, 0) === null);
  check("its ctx: the id as hex, the data, a signal not aborted",
    JSON.stringify(seen.ctx) === JSON.stringify({ id: idHex, data: { at: 7 }, aborted: false }),
    JSON.stringify(seen.ctx));
  check("success, and the operation's value, u16 big-endian",
    result !== null && result[0] === ResultFlag.success && result.readUInt16BE(1) === 3);
  check("then the id, 16 bytes little-endian", result !== null &&
    Buffer.from(result.subarray(3, 19)).equals(Buffer.from(idLittleEndian)));
  check("then the data", result !== null && decoder.decode(result.subarray(19)) === "{\"at\":7}",
    result === null ? "" : decoder.decode(result.subarray(19)));
}

// --- What else a run can end as: nothing named, a throw, a value
// returned. A run that ended cleanly leaves its process to run the next;
// each failure is on a process of its own, which runs nothing after it.
{
  console.log("other ends of a run:");
  const { buf, host } = regionWithHost();
  dispatch(buf, 0, mine, 42n, "quiet", "{}");
  await pump(host, () => !host.running && answerOf(buf, 0) !== null);
  const none = resultOf(buf, 0, 42n);
  check("named nothing: success, operation 0, nothing after",
    none !== null && none.length === 3 && none[0] === ResultFlag.success &&
    none.readUInt16BE(1) === 0, String(none?.toString("hex")));
  check("named nothing: the process runs the next run", !host.spent);
  dispatch(buf, 0, mine, 47n, "send_note", "{\"at\":8}");
  await pump(host, () => !host.running && resultOf(buf, 0, 47n) !== null);
  const named = resultOf(buf, 0, 47n);
  check("and it does", named !== null && named[0] === ResultFlag.success &&
    named.readUInt16BE(1) === 3 && !host.spent);

  const failures: Array<[string, bigint, string, string, (text: string) => boolean]> = [
    ["threw: failure, then what it threw", 43n, "boom", "{}",
      (text) => text === "the provider is down"],
    ["returned a value: a failure", 44n, "returns", "{}",
      (text) => text.includes("a worker returns nothing")],
    ["data that is not an object: a failure", 45n, "quiet", "[1]",
      (text) => text === "the CALL of .quiet has data that is not an object"],
    ["a query given undefined: a failure, naming the value and the SQL", 49n, "misspelt",
      "{\"id\":5}", (text) => text === "db.query: ?1 is undefined, as a misspelt name is; write " +
        "null if empty is meant. The SQL: SELECT n FROM t WHERE id = ?1"],
    ["an action named with undefined in its data: a failure", 50n, "names_undefined",
      "{\"at\":5}", (text) => text === "action.note_sent: the data's at is undefined, which JSON " +
        "cannot carry; write null if empty is meant"],
    ["a call that lost the run's scope, swallowed: a failure, not none", 48n, "lost", "{}",
      (text) => text.startsWith("action.note_sent: the worker .lost is running, but this " +
        "call lost its run")],
  ];
  for (const [what, requestId, name, data, textOk] of failures) {
    const { buf, host } = regionWithHost();
    dispatch(buf, 0, mine, requestId, name, data);
    await pump(host, () => !host.running && resultOf(buf, 0, requestId) !== null);
    const result = resultOf(buf, 0, requestId);
    const text = result === null ? "" : decoder.decode(result.subarray(1));
    check(what, result !== null && result[0] === ResultFlag.failure && textOk(text), text);
  }
  {
    const { buf, host } = regionWithHost();
    dispatch(buf, 0, mine, 51n, "misspelt_line", "{}");
    await pump(host, () => !host.running && answerOf(buf, 0) !== null);
    check("a refused query's stack starts at the worker's line",
      String(seen.line).includes("worker_host_test.ts"), String(seen.line));
  }
  check("and it is reported", reported.includes("[worker] .boom failed: the provider is down"),
    String(reported.at(-1)));
}

// --- A run that failed: its process runs nothing more, and is spent
// (its loop exits) once the server has taken the RESULT, which it shows
// by withdrawing the slot.
{
  console.log("a process after a run that failed:");
  const { buf, host } = regionWithHost();
  dispatch(buf, 0, mine, 80n, "boom", "{}");
  await pump(host, () => !host.running && resultOf(buf, 0, 80n) !== null);
  check("not spent while the server has not taken the RESULT", !host.spent);
  dispatch(buf, 1, mine, 81n, "quiet", "{}");
  check("a CALL meanwhile is not run", !host.poll() && !host.running &&
    answerOf(buf, 1) === null);
  buf.writeBigUInt64LE(0n, headerOf(0) + SlotHeader.owner.offset);
  check("spent once the slot is withdrawn", host.spent);

  // The server gave the slot to this process again, for another run,
  // before it saw the process go: the RESULT was taken all the same.
  const again = regionWithHost();
  dispatch(again.buf, 0, mine, 82n, "boom", "{}");
  await pump(again.host, () => !again.host.running && resultOf(again.buf, 0, 82n) !== null);
  dispatch(again.buf, 0, mine, 83n, "quiet", "{}");
  check("spent once the slot holds another exchange", again.host.spent &&
    !again.host.poll() && !again.host.running);
}

// --- A failure's text is cut to what a RESULT carries.
{
  const { buf, host } = regionWithHost();
  workerFunctions.long = {
    fn: async () => { throw new Error("x".repeat(worker_result_max * 2)); },
    timeout_ms: 30_000, failed: "note_failed", operations: [],
  };
  dispatch(buf, 0, mine, 46n, "long", "{}");
  await pump(host, () => !host.running && resultOf(buf, 0, 46n) !== null);
  const cut = resultOf(buf, 0, 46n);
  check("a long failure is cut to worker_result_max bytes",
    cut !== null && cut.length === 1 + worker_result_max, String(cut?.length));
}

// --- A run's queries go over its slot: a QUERY, the server's
// QUERY_RESULT, a row or rows; a query the server could not run rejects.
{
  console.log("a run's queries:");
  const { buf, host } = regionWithHost();
  const queries: string[] = [];
  dispatch(buf, 1, mine, 50n, "reads", "{}");
  const ended = await pump(host, () => !host.running && resultOf(buf, 1, 50n) !== null,
    { buf, slot: 1, queries });
  const result = resultOf(buf, 1, 50n);
  check("the run ended, named nothing", ended && result !== null &&
    result[0] === ResultFlag.success && result.readUInt16BE(1) === 0,
    String(result && decoder.decode(result)));
  check("three QUERYs, in order", queries.join("|") ===
    "SELECT n FROM t WHERE id = ?1|SELECT n FROM t|SELECT n FROM t WHERE x", queries.join("|"));
  check("query: the first row, with its parameter", JSON.stringify(seen.row) === "{\"n\":5}",
    JSON.stringify(seen.row));
  check("queryAll: every row", JSON.stringify(seen.rows) === "[{\"n\":1},{\"n\":2}]",
    JSON.stringify(seen.rows));
  check("a query the server could not run rejects", String(seen.refused).startsWith(
    "db.query failed (the server's log says why)"), String(seen.refused));
}

// --- A column the query did not return: the run fails, as it threw.
{
  const { buf, host } = regionWithHost();
  dispatch(buf, 1, mine, 52n, "misspelt_column", "{}");
  await pump(host, () => !host.running && resultOf(buf, 1, 52n) !== null,
    { buf, slot: 1, queries: [] });
  const result = resultOf(buf, 1, 52n);
  const text = result === null ? "" : decoder.decode(result.subarray(1));
  check("a column the query did not return fails the run, naming the query",
    result !== null && result[0] === ResultFlag.failure &&
      text === 'a row of `SELECT n FROM t` has no column "nn"; it has n', text);
}

// --- A run's queries are answered across the sequence number's wrap:
// the CALL takes 2^32 - 1, the first QUERY_RESULT 1, skipping 0.
{
  console.log("queries across the wrap:");
  const { buf, host } = regionWithHost();
  const queries: string[] = [];
  buf.writeUInt32LE(0xffff_fffe, headerOf(1) + serverSeqAt);
  dispatch(buf, 1, mine, 55n, "reads", "{}");
  const ended = await pump(host, () => !host.running && resultOf(buf, 1, 55n) !== null,
    { buf, slot: 1, queries });
  check("the run ended, its three queries answered", ended && queries.length === 3,
    queries.join("|"));
  check("the slot's number wrapped", buf.readUInt32LE(headerOf(1) + serverSeqAt) === 3,
    String(buf.readUInt32LE(headerOf(1) + serverSeqAt)));
}

// --- A run makes at most worker_queries_max queries; the next is
// refused here, before it is sent.
{
  const { buf, host } = regionWithHost();
  const queries: string[] = [];
  dispatch(buf, 0, mine, 51n, "many", "{}");
  await pump(host, () => !host.running && resultOf(buf, 0, 51n) !== null,
    { buf, slot: 0, queries });
  check(`${worker_queries_max} queries sent, and no more`, queries.length === worker_queries_max,
    String(queries.length));
  check("the one past them is refused", String(seen.past) ===
    `db.queryAll: a worker may make ${worker_queries_max} queries, and this one has`,
    String(seen.past));
}

// --- The stop: the server withdraws the run's slot (it names no process).
// The run's signal is aborted, its queries are refused, and once its
// function settles the slot is given the empty answer of a stopped run.
{
  console.log("a run the server stops:");
  const { buf, host } = regionWithHost();
  dispatch(buf, 0, mine, 60n, "waits", "{}");
  await pump(host, () => host.running);
  buf.writeBigUInt64LE(0n, headerOf(0) + SlotHeader.owner.offset);
  host.poll();
  release();
  const settled = await pump(host, () => !host.running);
  const ended = "the run of .waits has ended: its timeout passed, or it made too many queries";
  check("its signal is aborted, saying why", settled && seen.aborted === true &&
    seen.reason === ended, `${seen.aborted} ${seen.reason}`);
  check("a query after the stop is refused",
    seen.afterStop === `db.query: ${ended}`, String(seen.afterStop));
  const answer = answerOf(buf, 0);
  check("the slot's answer: zero bytes, its checksum, the count",
    answer !== null && answer.length === 0, String(answer?.length));
  check("and it is reported", reported.at(-1)?.startsWith(
    "[worker] .waits ended after the server stopped its run") === true, String(reported.at(-1)));
  check("the process is spent at once: the server decided the run's end", host.spent);
  dispatch(buf, 1, mine, 62n, "quiet", "{}");
  check("and runs nothing more", !host.poll() && !host.running && answerOf(buf, 1) === null);
}

// --- A slot that names another process by the time the run ends is not
// this one's: nothing is written to it.
{
  const { buf, host } = regionWithHost();
  dispatch(buf, 0, mine, 61n, "waits", "{}");
  await pump(host, () => host.running);
  const sidecarSeq = buf.readUInt32LE(headerOf(0) + sidecarSeqAt);
  buf.writeBigUInt64LE(other, headerOf(0) + SlotHeader.owner.offset);
  host.poll();
  release();
  await pump(host, () => !host.running);
  check("a slot given to another process: the run is stopped, and nothing written",
    seen.aborted === true && buf.readUInt32LE(headerOf(0) + sidecarSeqAt) === sidecarSeq &&
    buf.readUInt32LE(headerOf(0) + responseLenAt) === 0 && host.spent);
}

// --- A region whose slots cannot hold the largest RESULT is refused.
{
  let thrown = "";
  try {
    new WorkerHost({ buf: Buffer.alloc(regionHeader + slotHeader + worker_result_max * 2),
      slotCount: 1, frameMax: worker_result_max }, mine, { workerFunctions, OperationValues },
    () => {});
  } catch (e: any) {
    thrown = String(e?.message ?? e);
  }
  check("a slot area smaller than the largest RESULT is refused",
    thrown.includes("a slot's area holds the largest RESULT"), thrown);
}

// --- Only the CALLs that name this process are run.
{
  console.log("which CALLs are this process's:");
  const { buf, host } = regionWithHost();
  dispatch(buf, 0, other, 70n, "quiet", "{}");
  host.poll();
  check("a CALL for another process is not run", !host.running && answerOf(buf, 0) === null);
}

// --- One run at a time: a second CALL that names this process while a
// run is on breaks the rule the server keeps, and the process ends.
{
  const { buf, host } = regionWithHost();
  dispatch(buf, 0, mine, 71n, "waits", "{}");
  await pump(host, () => host.running);
  dispatch(buf, 1, mine, 72n, "quiet", "{}");
  let thrown = "";
  try {
    host.poll();
  } catch (e: any) {
    thrown = String(e?.message ?? e);
  }
  check("a second run while one is on throws", thrown.startsWith(
    "[worker] the server gave this process a second run (slot 1, request 72) while slot 0 " +
    "runs one"), thrown);
  // The server ends both runs: the first one's slot names no process.
  buf.writeBigUInt64LE(0n, headerOf(0) + SlotHeader.owner.offset);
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

if (failed > 0) {
  console.error(`worker_host_test: ${failed} failed`);
  process.exit(1);
}
console.log("worker_host_test: all passed");
process.exit(0);
