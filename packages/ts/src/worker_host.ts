// The worker host: a process of role `worker`, which runs one worker's
// run at a time and nothing else.
//
// The server starts worker processes beside the request sidecars
// (`TIGERWEB_ROLE=worker`, bin/tigerweb-sidecar.ts). Each opens the worker region
// (`<shm>-workers`), not the request region, sends READY with its role,
// and polls the slots for a CALL that is its own to run (rule H, through
// the native code: worker_slot.ts). A run
// is the worker's function, given `ctx = { id, data, signal }` and a
// read-only `db`, inside a scope of its own (action.ts). When the
// function settles, its RESULT says what the run did (protocol 16):
//
//   success  [flag 0x00][operation: u16 BE]           operation 0: none
//            [id: 16 LE][data: JSON]                  when operation != 0
//   failure  [flag 0x01][class: u8][text]             class: failure.ts
//
// One run per process is what lets the server stop exactly one run: it
// kills the process (docs/internal/lifecycles.md). Before it does, it
// stops the run (`cancel = g`), and gives it a grace period. That is the
// signal here: the run's `ctx.signal` is aborted, its queries are
// refused, and when its function settles the slot is finished with
// nothing (`done = g`), which tells the server only that this process is
// done with it. There is no timer here and no timeout on the wire: the
// server's clock alone decides.
//
// A server that names this process in a second slot while a run is on
// has broken the rule this rests on; the process ends, and the server
// ends both runs as it ends any run whose process is gone.
//
// A run that failed, of any class (it threw, an assertion, a limit the
// SDK refused at a call, a CALL it could not read: failure.ts), fails
// that run and costs the process nothing: its RESULT says the class, and
// the process takes the next run as it does after one that succeeded
// (the adapters' contract, 2.7). What a failed run leaves behind (a
// timer, a module's state) a run that succeeds can leave as well: its
// queries and its action are refused once it has ended (`run.returned`,
// `RunScope`), and what is left is `replay --all`'s to find.
//
// A run the server stopped is another matter: the server ended it on
// its own word, its function may still be running, and the host cannot
// vouch for what it does next. After such a run the host runs nothing
// more and the process exits once the server has its answer: the slot
// taken back (`assignment` no longer the run's: the server reclaims a
// slot when it reads its `done`). The server sees the control
// connection close, and whoever started the process starts a fresh one
// (supervisor.zig, under `tiger-web dev` too), as it does for a process
// the server killed.

import {
  ResultFlag, worker_queries_max, worker_result_max, ProcessRole,
} from "./protocol_generated.js";
import { readRowSet, writeParams } from "./serde.js";
import { sqlShown, statementRefusal, statementRefused } from "./answer.js";
import { idle_after_ms } from "./shm_client.js";
import { workerSlotsOpen, type WorkerCall, type WorkerSlots } from "./worker_slot.js";
import { runWorker, RunScope } from "./action.js";
import { controlConnect, readyPayload } from "./sidecar.js";
import type { SidecarRegistry } from "./dispatch.js";
import { invariant as assert } from "./types.js";
import {
  failureClassOf, failureDataWrite, limitError, unreadableError, type FailureClassName,
} from "./failure.js";

/** What a run did, as its RESULT says it. */
export type WorkerResult =
  | { kind: "none" }
  | { kind: "named"; operation: number; id: Uint8Array; data: Uint8Array }
  | { kind: "failed"; failureClass: FailureClassName; text: Uint8Array };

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
    case "failed":
      dv.setUint8(pos, ResultFlag.failure); pos += 1;
      // Cut, on a character, to what a RESULT carries: the class byte is
      // not counted.
      return failureDataWrite(buf, pos, result.failureClass, result.text, worker_result_max);
  }
}

/** Why a run's signal is aborted and its reads refused: the server
 * stopped it (`cancel = g`), at its timeout or after too many queries. */
function runEnded(worker: string): string {
  return `the run of .${worker} has ended: its timeout passed, or it made too many queries`;
}

/** Frames: [tag:1][request_id:8 BE], then for a QUERY or QUERY_RESULT
 *  [query_id:2 BE]. */
const result_tag = 0x11;
const query_tag = 0x12;
const query_result_header = 1 + 8 + 2;
/** A worker's CALL args: [id:16 LE][data JSON]. */
const id_size = 16;
/** The largest RESULT: [tag][request_id], the flag, an operation, an id
 *  and data of `worker_result_max`. A slot's area holds it. */
const result_frame_max = 1 + 8 + 1 + 2 + id_size + worker_result_max;

/** The run this process is on. */
interface Run {
  call: WorkerCall;
  worker: string;
  controller: AbortController;
  /** QUERYs handed over: the next one is the run's k-th, k = this + 1,
   *  with the id k - 1. */
  queries: number;
  /** The run's queries, one after another: the next is handed over only
   *  once the one before has its answer (or failed), as rule H's turns
   *  require. A worker that starts two at once (`Promise.all`) has both
   *  answered, in the order it asked them. Never rejects. */
  queue: Promise<void>;
  /** The QUERY that stands, until its answer is taken or the run is
   *  stopped: settles then, and never rejects. Its function's return
   *  waits for it before the finish, since the slot's answer area is the
   *  server's until the reply. */
  standing: Promise<void> | null;
  /** Its function has settled: no query of the run is handed over
   *  after it (one queued and not yet sent is refused). */
  returned: boolean;
}

const decoder = new TextDecoder();
const encoder = new TextEncoder();
const hexTable: string[] = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

export class WorkerHost {
  private readonly slots: WorkerSlots;
  private readonly workers: SidecarRegistry["workerFunctions"];
  private readonly operationValues: SidecarRegistry["OperationValues"];
  private readonly report: (line: string) => void;
  /** A QUERY is built here first: writing past it throws, where writing
   *  past a slot's area would land in the next slot. */
  private readonly queryBuf: Uint8Array;
  private readonly queryDv: DataView;
  private readonly resultBuf: Uint8Array;
  private run: Run | null = null;
  /** Set when a run the server stopped ends: no run starts after it. */
  private ended: WorkerCall | null = null;

  constructor(
    slots: WorkerSlots,
    registry: Pick<SidecarRegistry, "workerFunctions" | "OperationValues">,
    report: (line: string) => void,
  ) {
    assert(slots.slotCount > 0, "a region has slots");
    assert(slots.frameMax >= result_frame_max, "a slot's area holds the largest RESULT");
    this.slots = slots;
    this.workers = registry.workerFunctions;
    this.operationValues = registry.OperationValues;
    this.report = report;
    this.queryBuf = new Uint8Array(slots.frameMax);
    this.queryDv = new DataView(this.queryBuf.buffer);
    this.resultBuf = new Uint8Array(result_frame_max);
  }

  /** True while a run is on: its function has not settled. */
  get running(): boolean {
    return this.run !== null;
  }

  /**
   * True once a run the server stopped has ended and the server has its
   * answer: the process is to exit (the header says why). It
   * finished with its slot (`done = g`), and the server has taken the
   * slot back since: the run's assignment no longer stands there.
   */
  get spent(): boolean {
    const ended = this.ended;
    if (ended === null) return false;
    assert(this.run === null, "no run starts after one the server stopped");
    return !this.slots.held(ended);
  }

  /**
   * Look at every slot once: start the run of a new CALL that is this
   * process's, and abort the run the server stopped. True when
   * something was there to see.
   */
  poll(): boolean {
    // A process whose run the server stopped runs nothing more; it
    // waits for the server to take its answer, then exits (`spent`).
    if (this.ended !== null) return false;
    let seen = false;
    const call = this.slots.take();
    if (call !== null) {
      seen = true;
      if (this.run !== null) {
        throw new Error(`[worker] the server gave this process a second run (slot ` +
          `${call.slot}, request ${call.requestId}) while slot ${this.run.call.slot} runs ` +
          "one: a worker process runs one run at a time");
      }
      this.start(call);
    }
    const run = this.run;
    if (run !== null && !run.controller.signal.aborted && this.slots.cancelled(run.call)) {
      run.controller.abort(new Error(runEnded(run.worker)));
      seen = true;
    }
    return seen;
  }

  private start(call: WorkerCall): void {
    const worker = decoder.decode(call.name);
    // The server runs only a worker of its project, and this table is
    // exactly the project's workers (`registryCheck`, dispatch.ts). It
    // has no prototype: a name that is no worker's is not found.
    const entry = this.workers[worker];
    assert(entry !== undefined, `the server ran the worker ${worker}, which is not one of ` +
      "this process's: its handlers are not the ones the server was built with");
    const run: Run = {
      call, worker, controller: new AbortController(), queries: 0, queue: Promise.resolve(),
      standing: null, returned: false,
    };
    this.run = run;
    const scope = new RunScope(worker, new Set(entry.operations), this.operationValues);
    const db = {
      query: (sql: string, ...params: unknown[]) =>
        this.query(run, db.query, sql, params, "query"),
      queryAll: (sql: string, ...params: unknown[]) =>
        this.query(run, db.queryAll, sql, params, "queryAll"),
    };
    // The native take's copy, never shared memory.
    const args = Buffer.from(call.args.buffer, call.args.byteOffset, call.args.byteLength);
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
      const failureClass = failureClassOf(e);
      const text = String(e?.message || e || "the worker threw") +
        (failureClass === "assertion" ? assertionPlace(e) : "");
      this.report(`[worker] .${run.worker} failed (${failureClass}): ${text}`);
      // For the server's log and the failure record, with its class.
      result = { kind: "failed", failureClass, text: encoder.encode(text) };
    }
    // A query the function did not wait for may stand: the slot's answer
    // area is the server's until its reply (or the stop), and the RESULT
    // goes there after it. Nothing more of the run is handed over.
    run.returned = true;
    if (run.standing !== null) await run.standing;
    this.finish(run, result);
  }

  /** The run's function has settled: finish its slot (`done = g`), with
   *  its RESULT, or with nothing if the server stopped it, and be free. */
  private finish(run: Run, result: WorkerResult): void {
    assert(this.run === run, "a process runs one run at a time");
    assert(this.ended === null, "no run starts after one the server stopped");
    this.run = null;
    if (!this.slots.cancelled(run.call)) {
      // A failure, of any class, is reported already (`execute`), and
      // the process takes its next run (the header says why).
      this.slots.finish(run.call, this.resultEncode(run.call.requestId, result));
      return;
    }
    this.ended = run.call;
    this.report(`[worker] .${run.worker} ended after the server stopped its run: its result ` +
      "is not sent, and this process exits; the next run starts in a fresh one");
    this.slots.finishNothing(run.call);
  }

  /** The RESULT, [tag][request_id][payload], in a buffer of this
   *  process's: the native finish copies it into the slot, then stores
   *  its length and CRC, then `done`. */
  private resultEncode(requestId: bigint, result: WorkerResult): Uint8Array {
    const frame = this.resultBuf;
    frame[0] = result_tag;
    new DataView(frame.buffer, frame.byteOffset, frame.byteLength).setBigUint64(1, requestId, false);
    const length = workerResultEncode(frame, 9, result);
    return frame.subarray(0, length);
  }

  /** A query of `run`'s, over the QUERY sub-protocol of its slot: in
   *  the run's queue, behind every query it asked before (`Run.queue`).
   *  A run has one QUERY standing at a time: its slot's answer area holds
   *  one, and the server answers the k-th only after the (k-1)-th.
   *  `call` is the function the worker called. A statement that cannot
   *  be sent is found here, while the worker's line is on the stack, and
   *  refused in its turn. */
  private query(
    run: Run, call: Function, sql: string, params: unknown[], mode: "query" | "queryAll",
  ): Promise<any> {
    const text = String(sql);
    const refusal = statementRefusal(text, params);
    const refused = refusal === null ? null : statementRefused(`db.${mode}`, refusal, call);
    const answer = run.queue.then(() => this.queryNow(run, text, params, mode, refused));
    run.queue = answer.then(() => {}, () => {});
    return answer;
  }

  /** The query at the head of the run's queue: no QUERY of the run
   *  stands, and the last one's reply, if any, was taken. `refused` is
   *  why it cannot be sent, or null. */
  private queryNow(
    run: Run, sql: string, params: unknown[], mode: "query" | "queryAll", refused: Error | null,
  ): Promise<any> {
    // A run the server stopped sends nothing more: its slot is not a
    // place to write, and nothing would answer.
    if (run.controller.signal.aborted) {
      return Promise.reject(new Error(`db.${mode}: ${runEnded(run.worker)}`));
    }
    // Its function returned: the slot is finished, or about to be, and
    // no longer this process's to write.
    if (this.run !== run || run.returned) {
      return Promise.reject(new Error(`db.${mode}: the worker .${run.worker} has already ended`));
    }
    // The server ends a run that asks for one more; refuse it here
    // first, as an error the worker can read.
    if (run.queries >= worker_queries_max) {
      return Promise.reject(limitError(new Error(
        `db.${mode}: a worker may make ${worker_queries_max} queries (worker_queries_max), ` +
        "and this one has")));
    }
    if (refused !== null) return Promise.reject(refused);
    try {
      // The number is taken only once the QUERY is built: one refused
      // here is not handed over, and the next is still the k the server
      // expects.
      const queryId = run.queries;
      const length = this.queryEncode(run.call.requestId, queryId, sql, params, mode);
      run.queries += 1;
      return this.querySend(run, queryId, length, mode, sql);
    } catch (e) {
      return Promise.reject(e);
    }
  }

  /** [tag:0x12][request_id:8 BE][query_id:2 BE][sql_len:2 BE][sql][mode:1]
   *  [param_count:1][params...], in `queryBuf`. The statement is one
   *  `statementRefusal` let through (`query`). */
  private queryEncode(
    requestId: bigint, queryId: number, sql: string, params: unknown[], mode: "query" | "queryAll",
  ): number {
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
      throw limitError(new Error(`db.${mode}: the query is more than ${buf.length} bytes ` +
        "(frame_max)"));
    }
    return pos;
  }

  /** Hand the turn to the server with the QUERY built in `queryBuf`, the
   *  run's k-th (`k = queryId + 1`), and wait for its QUERY_RESULT.
   *  Resolves with the row or null (query), or every row (queryAll).
   *  Rejects when the server could not run it, and when the run is
   *  stopped before or while it waits: the server answers no query of a
   *  run it stopped. */
  private querySend(
    run: Run, queryId: number, length: number, mode: "query" | "queryAll", sql: string,
  ): Promise<any> {
    const k = queryId + 1;
    if (!this.slots.query(run.call, k, this.queryBuf.subarray(0, length))) {
      return Promise.reject(new Error(`db.${mode}: ${runEnded(run.worker)}`));
    }
    assert(run.standing === null, "a run has one QUERY standing at a time");
    // It stands until its answer is taken or the stop is seen: then the
    // turn is the process's again, at once, before the query's promise
    // settles (the next in the run's queue starts on that).
    let stood: () => void = () => {};
    const standing = new Promise<void>((resolve) => { stood = resolve; });
    run.standing = standing;
    const end = () => {
      assert(run.standing === standing, "the QUERY that stood is this one");
      run.standing = null;
      stood();
    };
    return new Promise<any>((resolve, reject) => {
      const look = () => {
        // Not reached while the run's function waits for this query's
        // turn to end (`execute`); a second guard: once the run is
        // finished, nothing of its slot is looked at again.
        if (this.run !== run) {
          end();
          reject(new Error(`db.${mode}: the worker .${run.worker} has already ended`));
          return;
        }
        const reply = this.slots.reply(run.call, k, queryId);
        switch (reply.kind) {
          case "waiting":
            setImmediate(look);
            return;
          case "stopped":
            // Seen here before the poll saw it: the run's signal says so
            // now, and the queries behind this one are refused.
            if (!run.controller.signal.aborted) {
              run.controller.abort(new Error(runEnded(run.worker)));
            }
            end();
            reject(new Error(`db.${mode}: ${runEnded(run.worker)}`));
            return;
          case "broken":
            end();
            reject(new Error(`db.${mode}: the server's answer is not this query's`));
            return;
          case "answer":
            end();
            try {
              resolve(this.queryResultRead(reply.frame, mode, sql));
            } catch (e) {
              reject(e);
            }
        }
      };
      setImmediate(look);
    });
  }

  /** A QUERY_RESULT, the native code's copy, checked there (length, CRC,
   *  tag, request id, query id):
   *  [tag:0x13][request_id:8 BE][query_id:2 BE][row_set...]. */
  private queryResultRead(frame: Uint8Array, mode: "query" | "queryAll", sql: string): any {
    // No row set at all: the server could not run the query (SQL it
    // refuses, a write, a second row for `query`). An answer with no
    // rows still has its columns.
    if (frame.length === query_result_header) {
      throw new Error(`db.${mode} failed (the server's log says why): ${sql}`);
    }
    const rowSet = frame.subarray(query_result_header);
    let rows: any[];
    try {
      const dv = new DataView(rowSet.buffer, rowSet.byteOffset, rowSet.byteLength);
      rows = readRowSet(dv, 0, `a row of \`${sqlShown(sql)}\``).result?.rows || [];
    } catch (e: any) {
      // The server's own answer: not read, as a CALL not read is.
      throw unreadableError(
        new Error(`db.${mode}: the server's answer could not be read: ${e?.message}`));
    }
    return mode === "queryAll" ? rows : (rows.length > 0 ? rows[0] : null);
  }
}

/** Where a failed assertion (class `assertion`) was made,
 *  " (at charge (/app/src/x.ts:9:3))": an assertion has no message, so its
 *  line is what the log and the failure record say of it. As a request's
 *  failure says it (dispatch.ts, `answerCall`). */
function assertionPlace(thrown: any): string {
  const at = /^\s+(at .+)$/m.exec(String(thrown.stack ?? ""));
  return at === null ? "" : ` (${at[1]})`;
}

/** The context of a run, from its CALL's args: [id:16 LE][data JSON].
 *  Throws on args the server does not send, and the run fails. */
function workerContext(
  worker: string, args: Uint8Array, signal: AbortSignal,
): { id: string; data: Record<string, unknown>; signal: AbortSignal } {
  if (args.length < id_size) {
    throw unreadableError(
      new Error(`the CALL of .${worker} has args of ${args.length} bytes: no id`));
  }
  let id = "";
  for (let b = id_size - 1; b >= 0; b--) id += hexTable[args[b]];
  let data: unknown = {};
  try {
    if (args.length > id_size) data = JSON.parse(decoder.decode(args.subarray(id_size)));
  } catch (e: any) {
    throw unreadableError(
      new Error(`the CALL of .${worker} has data that is not JSON: ${e?.message}`));
  }
  if (data === null || typeof data !== "object" || Array.isArray(data)) {
    throw unreadableError(new Error(`the CALL of .${worker} has data that is not an object`));
  }
  return { id, data: data as Record<string, unknown>, signal };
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
  const slots = workerSlotsOpen(shmName + "-workers", processId);
  console.log(`[worker] ${shmName}-workers: ${slots.slotCount} slots of ${slots.frameMax} bytes`);
  const host = new WorkerHost(slots, registry, (line) => console.error(line));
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
      console.error("[worker] exiting after a run the server stopped");
      process.exit(0);
    }
    if (host.poll() || host.running) lastWork = performance.now();
    if (performance.now() - lastWork >= idle_after_ms) setTimeout(loop, 1);
    else setImmediate(loop);
  };
  setImmediate(loop);
}
