// The worker host: a process of role `worker`, which runs one worker's
// run at a time and nothing else.
//
// The server starts worker processes beside the request sidecars
// (`TIGERWEB_ROLE=worker`, bin/tigerweb-sidecar.ts). Each opens the worker region
// (`<shm>-workers`), not the request region, sends READY with its role,
// and polls the slots for a CALL that names it (worker_slot.ts). A run
// is the worker's function, given `ctx = { id, data, signal }` and a
// read-only `db`, inside a scope of its own (action.ts). When the
// function settles, its RESULT says what the run did (protocol 16):
//
//   success  [flag 0x00][operation: u16 BE]           operation 0: none
//            [id: 16 LE][data: JSON]                  when operation != 0
//   failure  [flag 0x01][text]
//
// One run per process is what lets the server stop exactly one run: it
// kills the process (docs/internal/lifecycles.md). Before it does, it
// withdraws the run's slot (the slot names no process), and gives the
// run a grace period. That is the signal here: the run's `ctx.signal`
// is aborted, its queries are refused, and when its function settles
// the slot is given the empty answer of a stopped run, which tells the
// server only that this process is free. There is no timer here and no
// timeout on the wire: the server's clock alone decides.
//
// A server that names this process in a second slot while a run is on
// has broken the rule this rests on; the process ends, and the server
// ends both runs as it ends any run whose process is gone.
//
// A process runs a second run only after a first that ended cleanly:
// its function resolved, and its RESULT was taken. A run that threw (or
// was refused) or that the server stopped may leave timers, listeners
// and rejections behind, and the next run would meet them. So after
// such a run the host runs nothing more and the process exits once the
// server has its answer: a RESULT that failed once the slot no longer
// holds it (the server withdraws a slot when it reads a RESULT), a
// stopped run at once (the server decided its end when it stopped it).
// The server sees the control connection close, and whoever started the
// process starts a fresh one (supervisor.zig, under `tiger-web dev` too), as it
// does for a process the server killed.

import {
  ResultFlag, worker_queries_max, worker_result_max, ProcessRole,
} from "./protocol_generated.js";
import { readRowSet, writeParams } from "./serde.js";
import { sqlShown, statementRefusal, thrownAt } from "./answer.js";
import { crcFrame, sequenceNext } from "./shm_layout.js";
import { shmAddon, idle_after_ms } from "./shm_client.js";
import {
  workerCallOwned, workerSlotAnswered, workerSlotHolds, workerSlotOwner, workerSlotStopped,
  type WorkerCall,
} from "./worker_slot.js";
import { runWorker, RunScope } from "./action.js";
import { controlConnect, readyPayload } from "./sidecar.js";
import type { SidecarRegistry } from "./dispatch.js";
import { assert } from "./types.js";

/** What a run did, as its RESULT says it. */
export type WorkerResult =
  | { kind: "none" }
  | { kind: "named"; operation: number; id: Uint8Array; data: Uint8Array }
  | { kind: "threw"; text: Uint8Array };

/**
 * Write a worker's RESULT payload, from its flag on, at `start` in
 * `buf`, and return where it ends. The layout is the server's
 * `protocol.parse_worker_result`; packages/vectors/worker_result_vectors.json
 * holds both sides to it.
 */
export function workerResultEncode(buf: Uint8Array, start: number, result: WorkerResult): number {
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  let pos = start;
  switch (result.kind) {
    case "none":
      dv.setUint8(pos, ResultFlag.success); pos += 1;
      dv.setUint16(pos, 0, false); pos += 2;
      return pos;
    case "named":
      assert(result.operation > 0 && result.operation <= 0xffff, "a named operation is not root");
      assert(result.id.length === 16, "an id is 16 bytes");
      assert(result.data.length >= 2 && result.data.length <= worker_result_max,
        "the data is checked at the call (action.ts)");
      dv.setUint8(pos, ResultFlag.success); pos += 1;
      dv.setUint16(pos, result.operation, false); pos += 2;
      buf.set(result.id, pos); pos += 16;
      buf.set(result.data, pos); pos += result.data.length;
      return pos;
    case "threw":
      assert(result.text.length <= worker_result_max, "the text is cut to what a RESULT carries");
      dv.setUint8(pos, ResultFlag.failure); pos += 1;
      buf.set(result.text, pos); pos += result.text.length;
      return pos;
  }
}

/** The worker region, as the server makes it: a header of 64 bytes,
 *  then per slot a header of 64 and two areas of `frameMax`. */
export interface WorkerRegion {
  buf: Buffer;
  slotCount: number;
  frameMax: number;
}

/** Why a run's signal is aborted and its reads refused: the server
 * withdrew its slot, at its timeout or after too many queries. */
function runEnded(worker: string): string {
  return `the run of .${worker} has ended: its timeout passed, or it made too many queries`;
}

const region_header_size = 64;
const slot_header_size = 64;
/** Slot header offsets this file writes (worker_slot.ts reads the rest). */
const server_seq_offset = 0;
const request_len_offset = 8;
const response_len_offset = 12;
const response_crc_offset = 20;
/** Frames: [tag:1][request_id:8 BE], then for a QUERY or QUERY_RESULT
 *  [query_id:2 BE]. */
const result_tag = 0x11;
const query_tag = 0x12;
const query_result_tag = 0x13;
const query_result_header = 1 + 8 + 2;
/** A worker's CALL args: [id:16 LE][data JSON]. */
const id_size = 16;
/** The largest RESULT: [tag][request_id], the flag, an operation, an id
 *  and data of `worker_result_max`. A slot's area holds it. */
const result_frame_max = 1 + 8 + 1 + 2 + id_size + worker_result_max;

/** The run that ended this process's use: one that did not end cleanly. */
interface Ended {
  slot: number;
  requestId: bigint;
}

/** The run this process is on. */
interface Run {
  slot: number;
  requestId: bigint;
  worker: string;
  controller: AbortController;
  /** Queries sent, the next one's id. */
  queries: number;
}

const decoder = new TextDecoder();
const encoder = new TextEncoder();
const hexTable: string[] = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

export class WorkerHost {
  private readonly region: WorkerRegion;
  private readonly slotPairSize: number;
  private readonly seqsSeen: Uint32Array;
  private readonly processId: bigint;
  private readonly workers: SidecarRegistry["workerFunctions"];
  private readonly operationValues: SidecarRegistry["OperationValues"];
  private readonly report: (line: string) => void;
  /** A QUERY is built here first: writing past it throws, where writing
   *  past a slot's area would land in the next slot. */
  private readonly queryBuf: Uint8Array;
  private readonly queryDv: DataView;
  private run: Run | null = null;
  /** Set when a run ends without ending cleanly: no run starts after it. */
  private ended: Ended | null = null;

  constructor(
    region: WorkerRegion, processId: bigint,
    registry: Pick<SidecarRegistry, "workerFunctions" | "OperationValues">,
    report: (line: string) => void,
  ) {
    assert(processId !== 0n, "a process id is never 0");
    assert(region.slotCount > 0, "a region has slots");
    assert(region.frameMax >= result_frame_max, "a slot's area holds the largest RESULT");
    assert(region.buf.length >= region_header_size +
      region.slotCount * (slot_header_size + region.frameMax * 2), "the region holds its slots");
    this.region = region;
    this.slotPairSize = slot_header_size + region.frameMax * 2;
    this.seqsSeen = new Uint32Array(region.slotCount);
    this.processId = processId;
    this.workers = registry.workerFunctions;
    this.operationValues = registry.OperationValues;
    this.report = report;
    this.queryBuf = new Uint8Array(region.frameMax);
    this.queryDv = new DataView(this.queryBuf.buffer);
  }

  /** True while a run is on: its function has not settled. */
  get running(): boolean {
    return this.run !== null;
  }

  /**
   * True once a run that did not end cleanly has ended and the server
   * has its answer: the process is to exit (the header says why). Its
   * slot no longer names this process, or names it for another
   * exchange (a CALL the server gave after it took the answer, which
   * ends with this process as any run of a lost process does).
   */
  get spent(): boolean {
    const ended = this.ended;
    if (ended === null) return false;
    assert(this.run === null, "no run starts after one that did not end cleanly");
    const header = this.slotHeader(ended.slot);
    return !this.slotNamesThis(ended.slot) ||
      !workerSlotHolds(this.region.buf, header, ended.requestId);
  }

  /**
   * Look at every slot once: start the run of a new CALL that names this
   * process, and abort the run whose slot no longer names it. True when
   * something was there to see.
   */
  poll(): boolean {
    // A process whose run did not end cleanly runs nothing more; it
    // waits for the server to take its answer, then exits (`spent`).
    if (this.ended !== null) return false;
    const { buf, slotCount, frameMax } = this.region;
    let seen = false;
    for (let slot = 0; slot < slotCount; slot++) {
      const header = this.slotHeader(slot);
      const serverSeq = buf.readUInt32LE(header + server_seq_offset);
      if (serverSeq === this.seqsSeen[slot]) continue;
      this.seqsSeen[slot] = serverSeq;
      seen = true;
      // Not this process's, or not a CALL (the answer to this run's query).
      const call = workerCallOwned(buf, header, frameMax, this.processId);
      if (call === null) continue;
      if (this.run !== null) {
        throw new Error(`[worker] the server gave this process a second run (slot ${slot}, ` +
          `request ${call.requestId}) while slot ${this.run.slot} runs one: a worker process ` +
          "runs one run at a time");
      }
      this.start(slot, call);
    }
    const run = this.run;
    if (run !== null && !run.controller.signal.aborted && !this.slotNamesThis(run.slot)) {
      run.controller.abort(new Error(runEnded(run.worker)));
      seen = true;
    }
    return seen;
  }

  private slotHeader(slot: number): number {
    return region_header_size + slot * this.slotPairSize;
  }

  private slotNamesThis(slot: number): boolean {
    return workerSlotOwner(this.region.buf, this.slotHeader(slot)) === this.processId;
  }

  private start(slot: number, call: WorkerCall): void {
    const worker = decoder.decode(call.name);
    // The server runs only a worker of its project, and this table is
    // exactly the project's workers (`registryCheck`, dispatch.ts). It
    // has no prototype: a name that is no worker's is not found.
    const entry = this.workers[worker];
    assert(entry !== undefined, `the server ran the worker ${worker}, which is not one of ` +
      "this process's: its handlers are not the ones the server was built with");
    const run: Run = {
      slot, requestId: call.requestId, worker, controller: new AbortController(), queries: 0,
    };
    this.run = run;
    const scope = new RunScope(worker, new Set(entry.operations), this.operationValues);
    const db = {
      query: (sql: string, ...params: unknown[]) =>
        this.query(run, db.query, sql, params, "query"),
      queryAll: (sql: string, ...params: unknown[]) =>
        this.query(run, db.queryAll, sql, params, "queryAll"),
    };
    // A copy: the run goes on after this turn, and the slot's bytes are
    // the server's to write over.
    const args = Buffer.from(call.args);
    void this.execute(run, scope, entry.fn, args, db);
  }

  private async execute(
    run: Run, scope: RunScope, fn: (ctx: any, db: any) => unknown, args: Buffer, db: unknown,
  ): Promise<void> {
    let result: WorkerResult;
    try {
      await runWorker(scope, fn, workerContext(run.worker, args, run.controller.signal), db);
      const call = scope.call;
      result = call === null
        ? { kind: "none" }
        : { kind: "named", operation: call.operation, id: call.id, data: call.data };
    } catch (e: any) {
      const text = String(e?.message || e || "the worker threw");
      this.report(`[worker] .${run.worker} failed: ${text}`);
      // For the server's log and the failure record. Cut to what a
      // RESULT may carry.
      result = { kind: "threw", text: encoder.encode(text).subarray(0, worker_result_max) };
    }
    this.finish(run, result);
  }

  /** The run's function has settled: answer its slot, and be free. */
  private finish(run: Run, result: WorkerResult): void {
    assert(this.run === run, "a process runs one run at a time");
    assert(this.ended === null, "no run starts after one that did not end cleanly");
    const { buf } = this.region;
    const header = this.slotHeader(run.slot);
    const owner = workerSlotOwner(buf, header);
    this.run = null;
    if (owner === this.processId) {
      // Nothing but this run's frames is given to its slot while it runs
      // (a second CALL is refused by `poll`).
      assert(workerSlotHolds(buf, header, run.requestId), "the slot is on this run's exchange");
      this.resultWrite(header, run.requestId, result);
      // What it threw is reported already (`execute`).
      if (result.kind === "threw") this.ended = { slot: run.slot, requestId: run.requestId };
      return;
    }
    this.ended = { slot: run.slot, requestId: run.requestId };
    this.report(`[worker] .${run.worker} ended after the server stopped its run: its result ` +
      "is not sent, and this process exits; the next run starts in a fresh one");
    // A stopped run's slot is given to no other run until this answer
    // frees it. A slot that names another process is not this one's.
    if (owner === 0n) workerSlotStopped(buf, header);
  }

  /** Write the RESULT: data, length, checksum, then the count, last. A
   *  process killed in between leaves a checksum that does not match or
   *  a count the server has not seen: never half an answer. */
  private resultWrite(header: number, requestId: bigint, result: WorkerResult): void {
    const { buf, frameMax } = this.region;
    const responseAt = header + slot_header_size + frameMax;
    const response = buf.subarray(responseAt, responseAt + frameMax);
    response[0] = result_tag;
    response.writeBigUInt64BE(requestId, 1);
    const length = workerResultEncode(response, 9, result);
    buf.writeUInt32LE(length, header + response_len_offset);
    buf.writeUInt32LE(crcFrame(length, response), header + response_crc_offset);
    workerSlotAnswered(buf, header);
  }

  /** A query of `run`'s, over the QUERY sub-protocol of its slot.
   *  `call` is the function the worker called: a statement refused here
   *  has its stack start at the worker's line. */
  private query(
    run: Run, call: Function, sql: string, params: unknown[], mode: "query" | "queryAll",
  ): Promise<any> {
    // A run the server stopped sends nothing more: its slot is not a
    // place to write, and nothing would answer.
    if (run.controller.signal.aborted) {
      return Promise.reject(new Error(`db.${mode}: ${runEnded(run.worker)}`));
    }
    if (this.run !== run) {
      return Promise.reject(new Error(`db.${mode}: the worker .${run.worker} has already ended`));
    }
    // The server ends a run that asks for one more; refuse it here
    // first, as an error the worker can read.
    if (run.queries >= worker_queries_max) {
      return Promise.reject(new Error(
        `db.${mode}: a worker may make ${worker_queries_max} queries, and this one has`));
    }
    const queryId = run.queries;
    run.queries += 1;
    try {
      const length = this.queryEncode(run.requestId, queryId, String(sql), params, mode);
      return this.querySend(run, queryId, length, mode, String(sql));
    } catch (e) {
      return Promise.reject(e instanceof Error ? thrownAt(e, call) : e);
    }
  }

  /** [tag:0x12][request_id:8 BE][query_id:2 BE][sql_len:2 BE][sql][mode:1]
   *  [param_count:1][params...], in `queryBuf`. */
  private queryEncode(
    requestId: bigint, queryId: number, sql: string, params: unknown[], mode: "query" | "queryAll",
  ): number {
    const refusal = statementRefusal(sql, params);
    if (refusal !== null) throw new Error(`db.${mode}: ${refusal}`);
    const sqlBytes = encoder.encode(sql);
    const buf = this.queryBuf;
    const dv = this.queryDv;
    let pos = 0;
    try {
      buf[pos] = query_tag; pos += 1;
      dv.setBigUint64(pos, requestId, false); pos += 8;
      dv.setUint16(pos, queryId, false); pos += 2;
      dv.setUint16(pos, sqlBytes.length, false); pos += 2;
      buf.set(sqlBytes, pos); pos += sqlBytes.length;
      buf[pos] = mode === "queryAll" ? 0x01 : 0x00; pos += 1;
      buf[pos] = params.length; pos += 1;
      pos += writeParams(dv, pos, params as any[]);
    } catch (e) {
      if (!(e instanceof RangeError)) throw e;
      pos = buf.length + 1;
    }
    if (pos > buf.length) {
      throw new Error(`db.${mode}: the query is more than ${buf.length} bytes`);
    }
    return pos;
  }

  /** Put the QUERY built in `queryBuf` in the run's slot, and wait for
   *  its QUERY_RESULT. Resolves with the row or null (query), or every
   *  row (queryAll). Rejects when the server could not run it, and when
   *  the run is stopped while it waits: the server answers no query of
   *  a run it stopped. */
  private querySend(
    run: Run, queryId: number, length: number, mode: "query" | "queryAll", sql: string,
  ): Promise<any> {
    const { buf, frameMax } = this.region;
    const header = this.slotHeader(run.slot);
    if (!this.slotNamesThis(run.slot) || !workerSlotHolds(buf, header, run.requestId)) {
      return Promise.reject(new Error(`db.${mode}: ${runEnded(run.worker)}`));
    }
    const responseAt = header + slot_header_size + frameMax;
    buf.set(this.queryBuf.subarray(0, length), responseAt);
    buf.writeUInt32LE(length, header + response_len_offset);
    buf.writeUInt32LE(crcFrame(length, buf.subarray(responseAt, responseAt + length)),
      header + response_crc_offset);
    // The server answers by moving server_seq to its next number, and
    // may have done so by the time the line after this one runs: read
    // what it is first. Its next number wraps and skips 0, so the wait
    // is for that number, never for a greater one.
    const answeredSeq = sequenceNext(workerSlotAnswered(buf, header));
    return new Promise<any>((resolve, reject) => {
      const look = () => {
        if (run.controller.signal.aborted) {
          reject(new Error(`db.${mode}: ${runEnded(run.worker)}`));
          return;
        }
        if (buf.readUInt32LE(header + server_seq_offset) !== answeredSeq) {
          setImmediate(look);
          return;
        }
        try {
          resolve(this.queryResultRead(run, header, queryId, mode, sql));
        } catch (e) {
          reject(e);
        }
      };
      setImmediate(look);
    });
  }

  /** The QUERY_RESULT in the run's slot:
   *  [tag:0x13][request_id:8 BE][query_id:2 BE][row_set...]. */
  private queryResultRead(
    run: Run, header: number, queryId: number, mode: "query" | "queryAll", sql: string,
  ): any {
    const { buf, frameMax } = this.region;
    const requestAt = header + slot_header_size;
    const length = buf.readUInt32LE(header + request_len_offset);
    if (length < query_result_header || length > frameMax || buf[requestAt] !== query_result_tag ||
      buf.readBigUInt64BE(requestAt + 1) !== run.requestId ||
      buf.readUInt16BE(requestAt + 9) !== queryId) {
      throw new Error(`db.${mode}: the server's answer is not this query's`);
    }
    // No row set at all: the server could not run the query (SQL it
    // refuses, a write, a second row for `query`). An answer with no
    // rows still has its columns.
    if (length === query_result_header) {
      throw new Error(`db.${mode} failed (the server's log says why): ${sql}`);
    }
    const rowSet = buf.subarray(requestAt + query_result_header, requestAt + length);
    let rows: any[];
    try {
      const dv = new DataView(rowSet.buffer, rowSet.byteOffset, rowSet.byteLength);
      rows = readRowSet(dv, 0, `a row of \`${sqlShown(sql)}\``).result?.rows || [];
    } catch (e: any) {
      throw new Error(`db.${mode}: the server's answer could not be read: ${e?.message}`);
    }
    return mode === "queryAll" ? rows : (rows.length > 0 ? rows[0] : null);
  }
}

/** The context of a run, from its CALL's args: [id:16 LE][data JSON].
 *  Throws on args the server does not send, and the run fails. */
function workerContext(
  worker: string, args: Uint8Array, signal: AbortSignal,
): { id: string; data: Record<string, unknown>; signal: AbortSignal } {
  if (args.length < id_size) {
    throw new Error(`the CALL of .${worker} has args of ${args.length} bytes: no id`);
  }
  let id = "";
  for (let b = id_size - 1; b >= 0; b--) id += hexTable[args[b]];
  const data = args.length > id_size ? JSON.parse(decoder.decode(args.subarray(id_size))) : {};
  if (data === null || typeof data !== "object" || Array.isArray(data)) {
    throw new Error(`the CALL of .${worker} has data that is not an object`);
  }
  return { id, data, signal };
}

/** Open the worker region the server made for `shmName`. */
function workerRegionOpen(shmName: string): WorkerRegion {
  const path = "/" + shmName + "-workers";
  const headerBuf: Buffer = shmAddon().mmapShm(path, region_header_size);
  const slotCount = headerBuf.readUInt16LE(0); // RegionHeader.slot_count
  const frameMax = headerBuf.readUInt32LE(4); // RegionHeader.frame_max
  // External data: the server's, read once, held to what it can be.
  if (slotCount === 0 || slotCount > 32) throw new Error(`invalid worker slot_count: ${slotCount}`);
  if (frameMax < result_frame_max || frameMax > 32 * 1024 * 1024) {
    throw new Error(`invalid worker frame_max: ${frameMax}`);
  }
  const size = region_header_size + slotCount * (slot_header_size + frameMax * 2);
  return { buf: shmAddon().mmapShm(path, size), slotCount, frameMax };
}

/** Start a worker process: open the worker region, send READY with the
 *  role `worker` and the id the server started it with (`processId`,
 *  from `TIGERWEB_PROCESS`: a server pairs a worker process only if it
 *  started it), and poll. */
export function createWorkerHost(
  shmName: string, socketPath: string, registry: SidecarRegistry, handlersFingerprint: bigint,
  processId: bigint,
): void {
  if (Object.keys(registry.workerFunctions).length === 0) {
    throw new Error("this project has no [worker]: the server starts no worker process for it");
  }
  const region = workerRegionOpen(shmName);
  console.log(`[worker] ${shmName}-workers: ${region.slotCount} slots of ${region.frameMax} bytes`);
  const host = new WorkerHost(region, processId, registry, (line) => console.error(line));
  if (socketPath) {
    controlConnect(socketPath, readyPayload(registry, processId, handlersFingerprint,
      ProcessRole.worker));
  }
  // Adaptive, as the request loop is (shm_client.ts), and never idle
  // while a run is on: its stop is seen at the next look.
  let lastWork = performance.now();
  const loop = () => {
    if (host.spent) {
      // The exit the header describes: not a failure of the process.
      console.error("[worker] exiting after a run that did not end cleanly");
      process.exit(0);
    }
    if (host.poll() || host.running) lastWork = performance.now();
    if (performance.now() - lastWork >= idle_after_ms) setTimeout(loop, 1);
    else setImmediate(loop);
  };
  setImmediate(loop);
}
