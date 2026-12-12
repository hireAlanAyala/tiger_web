// SHM sidecar runtime — 1-RT and 2-RT dispatch over shared memory.
//
// 1-RT: server routes + executes prefetch SQL natively,
// sends one handle_render CALL. Sidecar runs handle + render.
// 2-RT: server sends route_prefetch CALL, sidecar declares
// SQL, server executes, then sends handle_render CALL.
//
// Uses mmap + setImmediate polling. C addon (pollDispatch) handles
// SHM I/O, CRC, frame header parsing. JS only runs handler logic.
//
// Library function — called by bin/tigerweb-sidecar.ts with injected registry.
//
// DETERMINISM LIMITATION: This sidecar runs on V8 with setImmediate
// polling. V8's event loop timing, GC pauses, and native addon blocking
// are non-deterministic and cannot be seeded. Timing-dependent bugs
// (race conditions, GC during RESULT write, event loop starvation) are
// unreproducible. The Zig server's SimSidecar provides deterministic
// coverage of the protocol state machine. This TS runtime is tested
// via integration tests (end-to-end) and fuzz tests (parser boundary).
// Accepted trade-off for TypeScript language support.

import net from "node:net";
import { randomBytes } from "node:crypto";
import { createRequire } from "node:module";
import { ShmClient, idle_after_ms } from "./shm_client.ts";
import {
  methodNames, routedBodyJson, routedId, runRoute,
  type RequestContext, type RouteEntry, type RouteOutcome,
  prefetchParamsMatch, type PrefetchQuerySpec,
} from "./route_request.ts";
import { capturePrefetch, type PrefetchCapture } from "./prefetch_capture.ts";
import {
  isAsyncFunction, notAsync, settleIgnored, synchronousPhases, thenable,
} from "./synchronous.ts";
import { readRowSet, writeParams } from "./serde.ts";
import {
  handleAnswerEncode, operationContextRead, prefetchedRead, routeAnswerEncode, routeBodyCheck,
  route_body_max, sessionRead, statementRefusal, writeRecord,
  type SessionAnswer, type Write,
} from "./answer.ts";
import { HandlerRandom } from "./random.ts";
import { crcFrame } from "./shm_layout.ts";
import {
  buildReadyFrame, ready_frame_size, registryChecksum, ResultFlag,
  worker_result_max, worker_queries_max, failure_text_max, frame_max, body_max_default,
  operation_context_size,
} from "./protocol_generated.ts";
import { DispatchScope, runHandle } from "./worker.ts";
import { ambientInstall, phaseRun } from "./ambient.ts";
import { workerCallOwned, workerSlotAnswered } from "./worker_slot.ts";

/// This process, to the server: a number no other sidecar process has
/// had, sent in READY. The server names it in the work it gives this
/// process (worker_slot.ts), so a process that takes this one's place
/// is given nothing that was this one's unless the server says so.
const processId: bigint = (() => {
  for (;;) {
    const id = randomBytes(8).readBigUInt64BE();
    if (id !== 0n) return id;
  }
})();

// Native addon must use require (Node.js doesn't support import for .node files).
// Platform detection follows TB's index.ts pattern — same as shm_client.ts.
const require_ = createRequire(import.meta.url);
const shmAddon = (() => {
  try {
    return require_("../native/shm.node");
  } catch {
    const archMap: Record<string, string> = { "arm64": "aarch64", "x64": "x86_64" };
    const platformMap: Record<string, string> = { "linux": "linux", "darwin": "macos" };
    const arch = archMap[process.arch];
    const platform = platformMap[process.platform];
    if (!arch || !platform) throw new Error(`Unsupported platform: ${process.arch}-${process.platform}`);
    return require_(`../native/dist/${arch}-${platform}/shm.node`);
  }
})();

/** Registry of generated handler modules — injected by the bin entry point. */
export interface SidecarRegistry {
  modules: Record<string, any>;
  routeTable: Array<{ method: string; pattern: string; operation: string; query_params: string[] }>;
  prefetchKeyMap: Record<string, Array<{ key: string; mode: "query" | "queryAll" }>>;
  /** Per operation, the queries the server runs itself (one round trip). */
  prefetchParams: Record<string, PrefetchQuerySpec[]>;
  OperationValues: Record<string, number>;
  workerFunctions?: Record<string, { fn: (...args: any[]) => Promise<any>; returns: string }>;
  /** The project's body limit, `body_max` in `.tigerweb` (codegen.ts
   *  writes it when it is set): the most bytes of JSON a `route` may
   *  return. Absent: the framework's default, `body_max_default`. */
  bodyMax?: number;
  /** The crons, by operation: each one's interval in milliseconds
   *  (codegen.ts). The server runs them on its schedule; a cron's CALL
   *  is a handle_render with no route, and nothing is rendered for it. */
  crons?: Record<string, number>;
}

/** Refuse a cron module that is not a prefetch and a handle, or that a
 *  route names: the build's checks, for modules from any other road. */
export function cronModulesCheck(
  crons: Record<string, number>,
  modules: Record<string, any>,
  routeTable: Array<{ operation: string }>,
): void {
  for (const operation of Object.keys(crons)) {
    const mod = modules[operation];
    for (const phase of ["prefetch", "handle"]) {
      if (typeof mod?.[phase] !== "function") {
        throw new Error(
          `${operation}: a cron has a prefetch and a handle, and this one has no ${phase}`);
      }
    }
    for (const phase of ["route", "render"]) {
      if (mod[phase] !== undefined) {
        throw new Error(
          `${operation}: a cron cannot have a ${phase}. A cron has no request and no page`);
      }
    }
    if (routeTable.some(entry => entry.operation === operation)) {
      throw new Error(`${operation}: a route names it, and a cron has no request`);
    }
  }
}

/** Refuse a worker module that has no handle, or that has a route, a
 *  prefetch or a render: the build's checks, for modules from any other
 *  road. A worker's handle completes it, given its result; no request
 *  runs it, and no browser is answered: a page that shows what the
 *  worker did updates because the completion's writes committed. */
export function workerModulesCheck(
  workers: Record<string, unknown>,
  modules: Record<string, any>,
): void {
  for (const operation of Object.keys(workers)) {
    const mod = modules[operation];
    if (typeof mod?.handle !== "function") {
      throw new Error(`${operation}: a worker's handle commits what the worker returned, ` +
        "and this one has no handle");
    }
    for (const phase of ["route", "prefetch", "render"]) {
      if (mod[phase] === undefined) continue;
      const why = phase === "render"
        ? "Its completion has no browser to answer: pages update because its writes committed"
        : "Its handle completes the worker, given its result, and no request runs it";
      throw new Error(`${operation}: a worker cannot have a ${phase}. ${why}`);
    }
  }
}

/** Refuse a route that names a worker: a worker's handle completes the
 *  worker, given its result, and no request runs it. The build refuses
 *  a [route] on a worker; this is its check for a route table from any
 *  other road. The server refuses a route result that names one as a
 *  protocol violation (`parse_route_result`, sidecar_answer.zig). */
export function workerRoutesCheck(
  workers: Record<string, unknown>,
  routeTable: Array<{ operation: string }>,
): void {
  for (const entry of routeTable) {
    if (Object.hasOwn(workers, entry.operation)) {
      throw new Error(`${entry.operation}: a route names it, and a worker's handle runs ` +
        "only when its worker has ended, never for a request");
    }
  }
}

/** Start the sidecar. Connects to SHM, sends READY, starts polling. */
export function createSidecar(shmName: string, socketPath: string, registry: SidecarRegistry): void {

const { modules, routeTable, prefetchKeyMap, prefetchParams, OperationValues } = registry;

// Every phase is called with the machine's clock, randomness, the
// outside and waiting withheld (ambient.ts). The bin installs the
// wrappers before it loads the handler modules; this covers a sidecar
// handed its handlers by any other road. A second install does nothing.
ambientInstall();

// The most bytes of JSON a `route` may return: what the server holds
// of a route body (`App.body_max`), checked where `route` returned it.
const bodyMax = registry.bodyMax ?? body_max_default;
if (!Number.isInteger(bodyMax) || bodyMax < 1 || bodyMax > route_body_max) {
  throw new Error(`bodyMax ${bodyMax}: it is a number of bytes from 1 to ${route_body_max}`);
}

// route, prefetch, handle and render are synchronous (synchronous.ts).
// The build refuses an `async` one; a sidecar handed handlers by any
// other road refuses it here, before it serves a request.
const asyncRefusals: Record<(typeof synchronousPhases)[number], string> = {
  route: "It reads the request and returns the id and body at once.",
  prefetch: "It declares what to read and returns it by name " +
    "(`return { order: db.query(...) }`); the server reads it.",
  handle: "Its writes and status are taken when it returns: what it does after an " +
    "`await` is lost. Work that waits belongs in a worker.",
  render: "The page is what it returns, when it returns.",
};
for (const [operation, mod] of Object.entries(modules)) {
  for (const phase of synchronousPhases) {
    if (isAsyncFunction(mod?.[phase])) {
      throw new Error(`${operation}: ${phase} must not be async. ${asyncRefusals[phase]}`);
    }
  }
}

// A cron is a prefetch and a handle, and a worker's operation a worker
// and a handle: the server runs neither for a request, so there is
// nothing to route and nobody to render for. The build refuses any
// other shape; a sidecar handed modules by another road refuses it
// here, before it serves a request.
const crons: Record<string, number> = registry.crons ?? {};
cronModulesCheck(crons, modules, routeTable);
workerModulesCheck(registry.workerFunctions ?? {}, modules);
workerRoutesCheck(registry.workerFunctions ?? {}, routeTable);

const _decoder = new TextDecoder();
const _encoder = new TextEncoder();

// Every answer is built in a buffer of this size: the slot's, as the
// server set up the region (checked below, when it is opened).
const FRAME_MAX = frame_max;

// Pre-computed hex lookup — avoids toString(16) + padStart per byte.
const _hexTable: string[] = new Array(256);
for (let i = 0; i < 256; i++) _hexTable[i] = i.toString(16).padStart(2, "0");

// Pre-allocated objects for handle_render hot path — reduces GC pressure.
// The writes of the handle that is running. Both ways of writing check
// the limits at the call (answer.ts, writeRecord).
const _writes: Write[] = [];
function ctxWrite(decl: [string, ...unknown[]]): void {
  writeRecord(_writes, "ctx.write", ctxWrite, decl[0], decl.slice(1));
}
function dbExecute(sql: string, ...params: unknown[]): void {
  writeRecord(_writes, "db.execute", dbExecute, sql, params);
}
const _emptyRows: any[] = [];
const _emptyParams: Record<string, string> = {};
// The operation's randomness, every phase's `random`: one object, given
// each CALL's seed before any phase runs (random.ts).
const _random = new HandlerRandom();
const _handleCtx: any = {
  operation: "", id: "", now: 0, visitor: null, user: null, random: _random, body: {},
  params: _emptyParams,
  rows: _emptyRows, prefetched: {},
  write: ctxWrite,
};
const _writeDb = { execute: dbExecute };
/// The id's size in a worker's args: [id:16 LE][body JSON].
const workerIdSize = 16;

// The context of a handler that completes a worker. Its own object: a
// request's context has no `outcome`, and a completion's always has
// one. Its `body` is a getter: only a worker that returned has one, and
// a handler that reads it after any other outcome throws, so the
// completion fails with nothing written, rather than writing an empty
// value. Enumerable, so a spread or `JSON.stringify` of the context
// reads it too.
const _completionCtx: any = {
  operation: "", id: "", now: 0, visitor: null, user: null, random: _random, params: _emptyParams,
  rows: _emptyRows, prefetched: {}, outcome: "returned",
  write: ctxWrite,
};
let _completionBody: unknown = {};
Object.defineProperty(_completionCtx, "body", {
  enumerable: true,
  get(): unknown {
    const outcome = _completionCtx.outcome;
    if (outcome !== "returned") {
      throw new Error(
        `ctx.body of .${_completionCtx.operation} read when ctx.outcome is "${outcome}": ` +
        `a worker has a body only when it returned (ctx.outcome === "returned")`,
      );
    }
    return _completionBody;
  },
});

const _renderCtx: any = {
  operation: "", id: "", now: 0, visitor: null, user: null, random: _random, status: "", body: {},
  params: _emptyParams,
  rows: _emptyRows, prefetched: {},
};

// Reverse map: operation int value → operation name.
const reverseOpMap: Record<number, string> = {};
for (const [name, val] of Object.entries(OperationValues)) {
  reverseOpMap[val as number] = name;
}

// Prefetch key map imported from generated code — extracted at build time
// by adapters/typescript.ts. No runtime fn.toString() parsing.

// --- SHM setup ---
// Read slot_count and frame_max from the SHM region header.
// No hardcoded constants — the server writes these at init.
const client = ShmClient.open(shmName, processId);
if (client.slotDataSize !== FRAME_MAX) {
  throw new Error(
    `[shm] the server's slots hold ${client.slotDataSize} bytes and this SDK builds answers ` +
    `of up to ${FRAME_MAX}: rebuild the project against that server`);
}

console.log(`[shm] connected to ${shmName}`);

// --- Control channel (Unix socket) ---
// The server requires a READY handshake on the Unix socket before
// dispatching requests. SHM is the data channel; the socket is the
// control channel (liveness detection, version negotiation).
if (socketPath) {
  const sock = net.createConnection(socketPath, () => {
    // READY frame: [tag=0x20][version: u16 BE][registry_checksum: u32 BE]
    // [process: u64 BE].
    // The checksum is computed from the OperationValues this sidecar
    // dispatches with, not copied from a file, so it cannot go stale
    // relative to what actually runs.
    const payload = Buffer.alloc(ready_frame_size);
    buildReadyFrame(payload, registryChecksum(OperationValues), processId);

    // Wire frame: [len: u32 BE][crc32: u32 LE][payload]
    // Note: the control socket frame uses a BE length prefix, while the
    // CRC is computed over an LE length prefix ++ payload — the
    // shm_layout.crcFrame convention. The BE prefix is wire framing for
    // the Unix socket reader; it is not part of the CRC pre-image.
    const frame = Buffer.alloc(8 + payload.length);
    frame.writeUInt32BE(payload.length, 0);
    const crc = crcFrame(payload.length, payload);
    frame.writeUInt32LE(crc, 4);
    payload.copy(frame, 8);

    sock.write(frame);
    console.log(`[shm] READY sent to ${socketPath}`);
  });
  // The control connection is this process's reason to run: the server
  // sends requests only to a sidecar it is connected to. Closed means
  // the server is gone, or refused the READY above (the reason is in
  // the server's log, not on this socket). Either way nothing will
  // arrive, and a sidecar that stayed would poll the shared memory for
  // ever. Exit, and let whoever started this process start another
  // (the server's supervisor, or `tiger-web dev`).
  sock.on("close", () => {
    console.error(
      "[shm] control connection closed by the server: exiting. If this followed " +
      "READY, the server refused to pair (protocol version or operation registry " +
      "mismatch): see the server log, then rebuild the project against that binary.",
    );
    process.exit(1);
  });
  sock.on("error", (e: any) => {
    console.error(`[shm] control socket error: ${e.message}`);
    process.exit(1);
  });
}

// --- Frame dispatch ---
// C addon pre-parses CALL frames: tag, request_id, function name → funcIndex.
// JS only runs handler logic. C writes RESULT back to SHM.
// funcIndex: 4=handle_render (1-RT), 5=route_prefetch (2-RT first half),
// 6=worker_completion (a worker's outcome, for the handler that completes it)
//
// Each of them is a CALL of an operation, and its args begin with the
// operation's context (answer.ts, operationContextRead): the `now`,
// `visitor`, `user` and `random` (from its seed) every phase of that
// operation is given. The rest of the args follow it.

client.setDispatchHandler((_slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer): Uint8Array => {
  try {
    if (funcIndex < 4 || funcIndex > 6) {
      return failureResult(requestId, `unknown function index ${funcIndex}`);
    }
    const read = operationContextRead(args);
    _random.seedSet(read.seed);
    const context: RequestContext = {
      now: read.now, visitor: read.visitor, user: read.user, random: _random,
    };
    const rest = args.subarray(operation_context_size);
    switch (funcIndex) {
      case 4: return dispatchHandleRender(requestId, context, rest);
      case 5: return dispatchRoutePrefetch(requestId, context, rest);
      case 6: return dispatchWorkerCompletion(requestId, context, rest);
      default: throw new Error(`unreachable: function index ${funcIndex}`);
    }
  } catch (e: any) {
    // Where it was thrown, for whoever reads the server's log: the
    // first line of the stack that is the project's.
    const at = String(e?.stack || "").split("\n")[1]?.trim() || "";
    return failureResult(requestId, `${e?.message ?? e}${at ? ` (${at})` : ""}`);
  }
});

// Workers of this process that have been started and have not ended.
let workersRunning = 0;

// Adaptive polling: setImmediate when active, 1ms setTimeout when idle.
// Active while a worker of this process runs: when it ends, its
// completion comes back as a CALL, and a loop gone idle would take it
// up a millisecond late while the worker's place stays taken.
client.startPolling(() => workersRunning > 0);
console.log("[shm] polling started");

// --- Result builder ---

// Why a CALL could not be answered. The reason goes to the server with
// the failure, cut to what a RESULT carries of it: the server's log is
// where it is read, and the client is told only that the request
// failed. It is written here too, for someone watching this process.
function failureResult(requestId: bigint, reason: string): Uint8Array {
  console.error(`[shm] ${reason}`);
  const text = _encoder.encode(reason);
  return buildResult(requestId, FLAG_FAILURE, text.subarray(0, failure_text_max));
}

// Pre-allocated response buffer — reused across calls (single-threaded).
// Layout: [tag:1][request_id:8 BE][flag:1][payload...]
const _resultBuf = new Uint8Array(FRAME_MAX);
const _resultDv = new DataView(_resultBuf.buffer);

// Pre-allocated 2-RT route_prefetch payload buffer — reused across calls.
// `dispatchRoutePrefetch` writes the route+queries+keys payload into this
// buffer, then calls `buildResult` which copies it into `_resultBuf` at
// offset 10 and returns a slice. Earlier shape allocated `new Uint8Array(
// FRAME_MAX)` on EVERY 2-RT request — a 256KB heap allocation per call,
// the largest single per-request cost in the TS sidecar. Reusing matches
// the 1-RT path's discipline (`_resultBuf` line above).
const _routePayloadBuf = new Uint8Array(FRAME_MAX - 10);
const _routePayloadDv = new DataView(_routePayloadBuf.buffer);

// RESULT flags, generated from protocol.zig's ResultFlag.
const FLAG_SUCCESS = ResultFlag.success;
const FLAG_FAILURE = ResultFlag.failure;
// No handler's `route` accepted the request: it is not one the app
// accepts. The server answers it as it answers an unknown URL.
const FLAG_ROUTE_DECLINED = ResultFlag.route_declined;
// Answer to a handle_render CALL that carried the request: the named
// operation's `route` declined and another's accepted. The data is
// that operation's route_prefetch result.
const FLAG_REROUTED = ResultFlag.rerouted;

// Routes by operation, for a handle_render CALL that carries the
// request: the server matched the pattern and named the operation, and
// only that operation's routes are run.
const routesByOperation: Record<string, RouteEntry[]> = {};
for (const entry of routeTable) {
  (routesByOperation[entry.operation] ||= []).push(entry);
}

function buildResult(requestId: bigint, flag: number, data: Uint8Array): Uint8Array {
  _resultBuf[0] = 0x11; // RESULT tag
  _resultDv.setBigUint64(1, requestId, false);
  _resultBuf[9] = flag;
  if (data.length > 0) _resultBuf.set(data, 10);
  return _resultBuf.subarray(0, 10 + data.length);
}

// --- Route+Prefetch (2-RT, first half) ---
// Runs route() + prefetch() in one call. Returns route result +
// all SQL declarations. The server executes the SQL and sends
// rows back in the handle_render CALL (second half).

function dispatchRoutePrefetch(
  requestId: bigint, context: RequestContext, args: Uint8Array,
): Uint8Array {
  // A request: it has a visitor (answer.ts, operationContextRead).
  if (context.visitor === null) return failureResult(requestId, "route_prefetch: no visitor");
  // After the context: [method:1][path_len:2 BE][path][body_len:2 BE][body]
  const dv = new DataView(args.buffer, args.byteOffset, args.byteLength);
  let pos = 0;
  const method = args[pos]; pos += 1;
  const pathLen = dv.getUint16(pos, false); pos += 2;
  const path = _decoder.decode(args.subarray(pos, pos + pathLen)); pos += pathLen;
  const bodyLen = dv.getUint16(pos, false); pos += 2;
  const body = _decoder.decode(args.subarray(pos, pos + bodyLen));

  const methodStr = methodNames[method];
  if (!methodStr) return failureResult(requestId, `route_prefetch: unknown method ${method}`);
  return routePrefetch(requestId, context, methodStr, path, body, "", FLAG_SUCCESS);
}

// Try every route in the table on a request; for the first whose
// `route` accepts, run its prefetch and answer with the route result
// under `acceptedFlag`. `skipOperation` names an operation whose routes
// the caller already ran (and which declined), or is "".
function routePrefetch(
  requestId: bigint, context: RequestContext, methodStr: string, path: string, body: string,
  skipOperation: string, acceptedFlag: number,
): Uint8Array {
  // --- Route phase ---
  let routeResult: RouteOutcome | null = null;
  let matchedOp = "";
  for (const entry of routeTable) {
    if (entry.operation === skipOperation) continue;
    const routeFn = modules[entry.operation]?.route;
    if (!routeFn) continue;
    routeResult = runRoute(entry, routeFn, methodStr, path, body, context);
    if (routeResult) { matchedOp = entry.operation; break; }
  }

  if (!routeResult) return buildResult(requestId, FLAG_ROUTE_DECLINED, new Uint8Array(0));
  return prefetchResult(requestId, context, matchedOp, routeResult, body, acceptedFlag);
}

// Answer with a route result: the operation whose `route` accepted, the
// id and body it returned, and the queries its `prefetch` declares for
// them. The server runs the queries and sends the rows in a second CALL.
function prefetchResult(
  requestId: bigint, context: RequestContext, matchedOp: string, routeResult: RouteOutcome,
  body: string, acceptedFlag: number,
): Uint8Array {
  // What `prefetch` declares for this id and body. A prefetch that
  // breaks its contract throws, and the request fails with the reason
  // in this process's log.
  const mod = modules[matchedOp];
  const idHex = routedId(routeResult);
  const bodyJsonText = routedBodyJson(routeResult, body);
  const msg = {
    operation: matchedOp,
    id: idHex,
    body: JSON.parse(bodyJsonText),
    ...(routeResult.params || {}),
    // The operation's, whatever `route` returned: the server runs the
    // queries declared here with them, and gives `handle` the same.
    now: context.now,
    visitor: context.visitor,
    user: context.user,
    random: context.random,
  };
  let captured: PrefetchCapture = { queries: [], keys: [] };
  if (mod?.prefetch) {
    try {
      captured = capturePrefetch(mod.prefetch, msg, prefetchKeyMap[matchedOp] || []);
    } catch (e: any) {
      throw phaseError("prefetch", matchedOp, e);
    }
  }

  // Reuse the module-level payload buffer instead of allocating
  // `new Uint8Array(FRAME_MAX)` per request. See `_routePayloadBuf`
  // declaration for rationale (the largest single per-request cost
  // in the TS sidecar before this change).
  const length = routeAnswerEncode(
    _routePayloadBuf, _routePayloadDv, matchedOp, (OperationValues as any)[matchedOp], idHex,
    _encoder.encode(bodyJsonText), bodyMax, captured.queries, captured.keys,
  );
  return buildResult(requestId, acceptedFlag, _routePayloadBuf.subarray(0, length));
}

// --- Combined Handle+Render (1-RT) ---

// Scratch for the parameters `route`'s result calls for. The server
// sends at most this many bytes of its own (handle_render_params_max).
const _paramsScratch = new Uint8Array(1024);

// Once per operation: the fallback is correct, but it costs a round
// trip on every request, and the developer should know why.
const _prefetchRefused = new Set<string>();
function warnPrefetchRefused(opName: string): void {
  if (_prefetchRefused.has(opName)) return;
  _prefetchRefused.add(opName);
  console.warn(
    `[sidecar] ${opName}: route() returned an id or body the server could not ` +
    `predict from the request, so its prefetch queries are run a second time ` +
    `(two round trips for this operation).`,
  );
}

// Handler timeout warning: if handle+render exceeds this, log a warning.
// Not a hard kill (can't abort synchronous JS), but alerts the developer.
const HANDLER_WARN_MS = 100;

// Gate `performance.now()` calls behind a debug flag — two clock reads
// per request is a syscall-class cost that always fires for a warning
// that almost never triggers. Match the cheap-by-default discipline:
// production stays fast; debug builds keep the warning.
const _handlerTimingEnabled = process.env.TIGER_HANDLER_TIMING === "1";

// Per-stage budget profiling — env-gated. Aggregates per-stage timing
// across requests and dumps a breakdown periodically. Off by default
// because each stage marker is a `performance.now()` syscall.
const _budgetProfileEnabled = process.env.TIGER_BUDGET_PROFILE === "1";
const _budgetSampleEvery = 10000; // dump every N requests
const _budget = {
  count: 0,
  parseCallNs: 0,
  handleNs: 0,
  renderNs: 0,
  buildResultNs: 0,
  totalNs: 0,
};

function _budgetReport() {
  const n = _budget.count;
  if (n === 0) return;
  const us = (ns: number) => (ns / n / 1000).toFixed(2);
  process.stderr.write(
    `[budget] ${n} reqs avg µs:` +
      ` parseCall=${us(_budget.parseCallNs)}` +
      ` handle=${us(_budget.handleNs)}` +
      ` render=${us(_budget.renderNs)}` +
      ` buildResult=${us(_budget.buildResultNs)}` +
      ` total=${us(_budget.totalNs)}\n`,
  );
}

function dispatchHandleRender(
  requestId: bigint, context: RequestContext, args: Uint8Array,
): Uint8Array {
  const startTime = _handlerTimingEnabled ? performance.now() : 0;
  const t0 = _budgetProfileEnabled ? performance.now() : 0;
  const dv = new DataView(args.buffer, args.byteOffset, args.byteLength);
  let pos = 0;

  // Parse, after the context: [operation:2 BE][id:16 LE][route_len:2 BE]
  //   [method:1][path][params_len:2 BE][params][body_len:2 BE][body]
  //   [row_set_count:1][row_sets...]
  const opValue = dv.getUint16(pos, false); pos += 2;
  const opName = reverseOpMap[opValue];
  if (!opName) {
    return failureResult(
      requestId, `handle_render: unknown operation number ${opValue} (${args.length} bytes)`,
    );
  }

  // Decode id (16 bytes LE → hex string, no dashes).
  let id = "";
  for (let i = 15; i >= 0; i--) id += _hexTable[args[pos + i]];
  pos += 16;

  // Route section. Present when the server matched the pattern itself
  // and the handler's `route` has not run: run it here, on the request
  // it would have been given on 2-RT. Absent (route_len 0) when `route`
  // already ran: id and body are final.
  const routeLen = dv.getUint16(pos, false); pos += 2;
  // A cron's run has no request: the server sends no route section.
  const cron = Object.hasOwn(crons, opName);
  if (cron && routeLen > 0) {
    return failureResult(requestId, `${opName} is a cron, and the server sent it a request`);
  }
  // A request has a visitor; a cron's run has no browser.
  if (cron !== (context.visitor === null)) {
    return failureResult(
      requestId, `${opName}: ${cron ? "a cron's run names a visitor" : "a request has no visitor"}`);
  }
  const routeMethod = routeLen > 0 ? methodNames[args[pos]] : undefined;
  const routePath = routeLen > 0
    ? _decoder.decode(args.subarray(pos + 1, pos + routeLen)) : "";
  pos += routeLen;

  // What the server gave its own prefetch queries, having run them
  // before `route` could say what the id and body are. Empty when
  // there is no route section.
  const paramsLen = dv.getUint16(pos, false); pos += 2;
  const serverParams = args.subarray(pos, pos + paramsLen);
  pos += paramsLen;

  const bodyLen = dv.getUint16(pos, false); pos += 2;
  const bodyStr = bodyLen > 0 ? _decoder.decode(args.subarray(pos, pos + bodyLen)) : "";
  pos += bodyLen;

  let body: any = {};
  if (routeLen > 0) {
    if (!routeMethod) return failureResult(requestId, `${opName}: unknown method in route`);
    let outcome: RouteOutcome | null = null;
    const routeFn = modules[opName]?.route;
    const entries = routesByOperation[opName];
    if (routeFn && entries) {
      for (const entry of entries) {
        outcome = runRoute(entry, routeFn, routeMethod, routePath, bodyStr, context);
        if (outcome) break;
      }
    }
    // The server named this operation from the pattern alone. Another
    // route may share the pattern (list and search on one URL): try the
    // rest of the table, and tell the server which operation it is.
    if (!outcome) {
      return routePrefetch(
        requestId, context, routeMethod, routePath, bodyStr, opName, FLAG_REROUTED);
    }
    id = routedId(outcome);
    // The same limit as on two trips (`routeAnswerEncode`), though this
    // body never reaches the server.
    const bodyJsonText = routedBodyJson(outcome, bodyStr);
    routeBodyCheck(opName, Buffer.byteLength(bodyJsonText, "utf8"), bodyMax);
    body = JSON.parse(bodyJsonText);
    // The rows that follow are for the server's parameters. If `route`
    // calls for others (it took the id from the body, renamed a field)
    // they are the wrong rows: have the server run the queries again,
    // as declared for this id and body. Two round trips, right answer.
    const queries = prefetchParams[opName];
    if (!queries ||
      !prefetchParamsMatch(queries, { id, body, ...context }, serverParams, _paramsScratch)) {
      warnPrefetchRefused(opName);
      return prefetchResult(requestId, context, opName, outcome, bodyStr, FLAG_REROUTED);
    }
  } else if (bodyLen > 0) {
    try {
      body = JSON.parse(bodyStr);
    } catch (e: any) {
      console.error(`[1rt] JSON parse fail: bodyLen=${bodyLen} str=${JSON.stringify(bodyStr.slice(0, 80))} pos=${pos} argsLen=${args.length}`);
      throw e;
    }
  }

  // The rows, one row set for each of the prefetch's queries. Rows that
  // cannot be read fail the request: the handler must not run without
  // them (answer.ts, prefetchedRead).
  const prefetched = prefetchedRead(args, pos, opName, prefetchKeyMap[opName] || []);

  const ctx = _handleCtx;
  ctx.operation = opName; ctx.id = id; ctx.now = context.now; ctx.body = body;
  ctx.visitor = context.visitor; ctx.user = context.user;
  ctx.prefetched = prefetched; ctx.rows = _emptyRows;
  // A cron's run is a handle_render with no route: there is no page.
  return handleRender(requestId, opName, ctx, !cron, startTime, t0);
}

/// `ctx.outcome` by the outcome byte of a worker_completion CALL:
/// `WorkerOutcome` in src/framework/protocol.zig, the same names.
const workerOutcomes = ["returned", "failed", "no_answer"] as const;

/// A worker finished, failed or was given up on: run the handler that
/// completes it. Not a request: no route, no prefetched rows, no render
/// (`workerModulesCheck`). The answer has the layout of a handle_render
/// RESULT, with no page: the server refuses one.
function dispatchWorkerCompletion(
  requestId: bigint, context: RequestContext, args: Uint8Array,
): Uint8Array {
  const startTime = _handlerTimingEnabled ? performance.now() : 0;
  const t0 = _budgetProfileEnabled ? performance.now() : 0;
  const dv = new DataView(args.buffer, args.byteOffset, args.byteLength);
  let pos = 0;

  // Parse, after the context: [operation:2 BE][id:16 LE][outcome:1][body_len:2 BE][body]
  const opValue = dv.getUint16(pos, false); pos += 2;
  const opName = reverseOpMap[opValue];
  if (!opName) {
    return failureResult(requestId, `worker completion: unknown operation number ${opValue}`);
  }
  let id = "";
  for (let i = 15; i >= 0; i--) id += _hexTable[args[pos + i]];
  pos += 16;
  const outcomeByte = args[pos]; pos += 1;
  const outcome = workerOutcomes[outcomeByte];
  if (outcome === undefined) {
    return failureResult(requestId, `worker completion of ${opName}: unknown outcome ${outcomeByte}`);
  }
  const bodyLen = dv.getUint16(pos, false); pos += 2;
  if (pos + bodyLen !== args.length) {
    return failureResult(
      requestId,
      `worker completion of ${opName}: body of ${bodyLen} bytes in ${args.length} bytes of args`,
    );
  }

  // The worker's return value, only when it returned one. Any other
  // outcome carries no body: what went wrong is in the server's log,
  // and a handler must not mistake an error text for a result.
  const returned = outcome === "returned";
  if (!returned && bodyLen !== 0) {
    return failureResult(
      requestId, `worker completion of ${opName}: a body of ${bodyLen} bytes with "${outcome}"`,
    );
  }
  // The completion's own time: a new operation, not its dispatch's.
  const ctx = _completionCtx;
  // A completion has no browser (src/framework/sidecar_dispatch.zig).
  if (context.visitor !== null) {
    return failureResult(requestId, `worker completion of ${opName} names a visitor`);
  }
  ctx.operation = opName; ctx.id = id; ctx.now = context.now;
  ctx.outcome = outcome;
  _completionBody = returned && bodyLen > 0
    ? JSON.parse(_decoder.decode(args.subarray(pos, pos + bodyLen))) : {};
  ctx.prefetched = {}; ctx.rows = _emptyRows;
  return handleRender(requestId, opName, ctx, false, startTime, t0);
}

/// What a handler's function threw, named as the annotation names the
/// function, with the stack of the original.
function phaseError(phase: string, operation: string, e: any): Error {
  const error = new Error(`[${phase}] .${operation}: ${e?.message ?? e}`);
  if (e?.stack) error.stack = `${error.message}\n${String(e.stack).split("\n").slice(1).join("\n")}`;
  return error;
}

/// Run `handle` (and `render`, for a request) and build the RESULT. A
/// completion's and a cron's carry no page: the server refuses one.
function handleRender(
  requestId: bigint, opName: string, ctx: any, render: boolean,
  startTime: number, t0: number,
): Uint8Array {
  const id: string = ctx.id;
  // A request's, for its render. Not a completion's: its `body` throws
  // when the worker did not return, and a completion has no render.
  const body = render ? ctx.body : undefined;
  const prefetched = ctx.prefetched;
  const mod = modules[opName];
  const t1 = _budgetProfileEnabled ? performance.now() : 0;

  // Handle phase — reuse write array. What the handle dispatches
  // (`worker.<name>(...)`, from the SDK) lands in a scope that is this
  // run's alone: see worker.ts.
  _writes.length = 0;
  const scope = new DispatchScope(opName);

  let status = "ok";
  let session: SessionAnswer = { kind: "none" };
  if (mod?.handle) {
    let r: unknown;
    try {
      // With the clock, randomness, the outside and waiting withheld
      // (ambient.ts), as every phase is.
      r = phaseRun("handle", runHandle, scope, mod.handle, ctx, _writeDb);
    } catch (e: any) {
      throw phaseError("handle", opName, e);
    }
    // Not "ok": the request fails as if handle had thrown, and nothing
    // it wrote is sent.
    if (thenable(r)) {
      settleIgnored(r);
      throw phaseError("handle", opName, `handle returned a promise; ${notAsync}`);
    }
    if (typeof r === "string") status = r || "ok";
    else if (r && typeof r === "object") {
      status = (r as any).status || "ok";
      // Only a request has a browser to sign in or out: `render` is
      // true for a request alone.
      session = sessionRead(opName, r as Record<string, unknown>, render);
    }
  }
  const t2 = _budgetProfileEnabled ? performance.now() : 0;

  // Render phase — reuse pre-allocated ctx.
  let html = "";
  if (render && mod?.render) {
    const rc = _renderCtx;
    rc.operation = opName; rc.id = id; rc.now = ctx.now; rc.status = status;
    rc.visitor = ctx.visitor; rc.user = ctx.user;
    rc.body = body; rc.prefetched = prefetched;
    let page: unknown;
    try {
      page = phaseRun("render", mod.render, rc);
    } catch (e: any) {
      throw phaseError("render", opName, e);
    }
    if (thenable(page)) {
      settleIgnored(page);
      throw phaseError("render", opName, `render returned a promise; ${notAsync}`);
    }
    // A page is text. Anything else would be made into some: an object
    // as "[object Object]", undefined as an empty page. Refused as a
    // promise is: the request fails, nothing it wrote is sent.
    if (typeof page !== "string") {
      throw phaseError("render", opName,
        `render returned ${page === null ? "null" : typeof page}; a render returns the page, a string`);
    }
    html = page;
  }
  const t3 = _budgetProfileEnabled ? performance.now() : 0;

  // Build RESULT directly into pre-allocated buffer.
  // Layout: [tag:1][request_id:8 BE][flag:1][status_len:2 BE][status][session:1]
  //   [user:16, sign in only][write_count:1][writes...][dispatch_count:1][dispatches...][html]
  // Dispatch: [name_len:1][name][args_len:2 BE][args], args := [id:16 LE][body JSON]
  // A page that does not fit what the writes and dispatches leave
  // throws: the request fails, and none of its writes is applied.
  _resultBuf[0] = 0x11;
  _resultDv.setBigUint64(1, requestId, false);
  _resultBuf[9] = 0x00; // success flag
  const rpos = handleAnswerEncode(
    _resultBuf, _resultDv, 10, opName, status, session, _writes, scope.dispatches,
    html,
  );

  // Handler timing warning — alerts developer to slow handlers that
  // could cause server-side timeouts and abandoned slots. Only when
  // TIGER_HANDLER_TIMING=1; production sidecar skips both clock reads.
  if (_handlerTimingEnabled) {
    const elapsed = performance.now() - startTime;
    if (elapsed > HANDLER_WARN_MS) {
      console.warn(`[shm] slow handler: ${opName} took ${elapsed.toFixed(1)}ms (warn threshold: ${HANDLER_WARN_MS}ms)`);
    }
  }

  if (_budgetProfileEnabled) {
    const t4 = performance.now();
    // Convert ms (performance.now) to ns for accumulation precision.
    _budget.parseCallNs += (t1 - t0) * 1e6;
    _budget.handleNs += (t2 - t1) * 1e6;
    _budget.renderNs += (t3 - t2) * 1e6;
    _budget.buildResultNs += (t4 - t3) * 1e6;
    _budget.totalNs += (t4 - t0) * 1e6;
    _budget.count++;
    if (_budget.count % _budgetSampleEvery === 0) _budgetReport();
  }

  return _resultBuf.subarray(0, rpos);
}

// =====================================================================
// Worker SHM client — async CALL handling over second SHM region.
//
// Polls the worker SHM region (`{shmName}-workers`) for CALL frames.
// Each CALL starts an async worker function. When the Promise resolves,
// the RESULT is written back to the SHM slot.
//
// JS-level polling (not C addon) — worker names are dynamic.
// =====================================================================

// shmAddon and crcFrame imported at module level above.
let workerFns: Record<string, { fn: (...args: any[]) => Promise<any>; returns: string }> | null = null;
if (registry.workerFunctions && Object.keys(registry.workerFunctions).length > 0) {
  workerFns = registry.workerFunctions;
}

if (workerFns && Object.keys(workerFns).length > 0) {
  const workerShmName = shmName + "-workers";
  // Read slot_count and frame_max from the worker SHM region header.
  const WORKER_REGION_HEADER_SIZE = 64;

  let workerBuf: Buffer;
  let workerSlotCount = 0;
  let workerFrameMax = 0;
  try {
    const shmPath = "/" + workerShmName;
    const headerBuf: Buffer = shmAddon.mmapShm(shmPath, WORKER_REGION_HEADER_SIZE);
    workerSlotCount = headerBuf.readUInt16LE(0);   // RegionHeader.slot_count @ offset 0
    workerFrameMax = headerBuf.readUInt32LE(4);    // RegionHeader.frame_max @ offset 4
    // Boundary assertion: external data (mmap'd header) must be sane.
    if (workerSlotCount === 0 || workerSlotCount > 32) throw new Error(`invalid worker slot_count: ${workerSlotCount}`);
    if (workerFrameMax === 0 || workerFrameMax > 32 * 1024 * 1024) throw new Error(`invalid worker frame_max: ${workerFrameMax}`);
    const regionSize = 64 + workerSlotCount * (64 + workerFrameMax * 2);
    workerBuf = shmAddon.mmapShm(shmPath, regionSize);
    console.log(`[shm] worker transport: ${workerShmName} (${workerSlotCount} slots, frame_max=${workerFrameMax})`);
  } catch (e: any) {
    console.error(`[shm] worker SHM not available: ${e.message}`);
    workerFns = null;
    workerBuf = Buffer.alloc(0);
  }

  if (workerFns) {
    const WHDR = 64; // region header.
    const WSLOT_HDR = 64; // slot header.
    const WSLOT_PAIR = WSLOT_HDR + workerFrameMax * 2;
    const wLastSeqs = new Uint32Array(workerSlotCount);
    const wResultBuf = new Uint8Array(FRAME_MAX);
    const wResultDv = new DataView(wResultBuf.buffer);
    const wFns = workerFns; // capture for closure

    // Adaptive, as the request loop is (shm_client.ts): it re-armed
    // itself with setImmediate on every turn, so an idle sidecar took
    // a whole core. It stays active while a worker of this process
    // runs: the slot that worker frees is soon given the next CALL,
    // and a loop gone idle would answer it a millisecond late.
    let workerLastWork = performance.now();

    function pollWorkerShm() {
      for (let i = 0; i < workerSlotCount; i++) {
        const hdr = WHDR + i * WSLOT_PAIR;
        const serverSeq = workerBuf.readUInt32LE(hdr); // server_seq
        if (serverSeq <= wLastSeqs[i]) continue;
        wLastSeqs[i] = serverSeq;
        workerLastWork = performance.now();

        // Is the CALL here this process's to run? (worker_slot.ts)
        const call = workerCallOwned(workerBuf, hdr, workerFrameMax, processId);
        if (call === null) continue;
        const requestId = call.requestId;
        const name = _decoder.decode(call.name);
        // A copy: the worker runs on after this turn, and the slot's
        // bytes are the server's to write over.
        const argsRaw = Buffer.from(call.args);

        // Look up worker function.
        const wf = wFns[name];
        if (!wf) {
          console.error(`[shm] unknown worker: ${name}`);
          writeWorkerResult(workerBuf, i, WHDR, WSLOT_PAIR, workerFrameMax, requestId, 0x01, new Uint8Array(0));
          continue;
        }

        // Build ctx and db for the worker function.
        // args := [id:16 LE][body JSON], as the handler dispatched them.
        if (argsRaw.length < workerIdSize) {
          console.error(`[shm] worker ${name}: args of ${argsRaw.length} bytes carry no id`);
          writeWorkerResult(workerBuf, i, WHDR, WSLOT_PAIR, workerFrameMax, requestId, 0x01, new Uint8Array(0));
          continue;
        }
        let workerId = "";
        for (let b = workerIdSize - 1; b >= 0; b--) workerId += _hexTable[argsRaw[b]];
        let workerBody: any = {};
        try {
          if (argsRaw.length > workerIdSize) {
            workerBody = JSON.parse(_decoder.decode(argsRaw.subarray(workerIdSize)));
          }
        } catch (e: any) {
          console.error(`[shm] worker ${name}: body is not JSON: ${e.message}`);
          writeWorkerResult(workerBuf, i, WHDR, WSLOT_PAIR, workerFrameMax, requestId, 0x01, new Uint8Array(0));
          continue;
        }
        const workerCtx = { id: workerId, body: workerBody };

        // db provides query/queryAll over the QUERY sub-protocol.
        // Each call writes a QUERY frame to the slot's response area
        // and polls for the server's QUERY_RESULT in the request area.
        const slot = i;
        const rid = requestId;
        let queryCounter = 0;
        // A worker has a fixed number of queries. The server ends a
        // worker that asks for one more; refuse it here first, as an
        // error the worker can read.
        const runQuery = (sql: string, params: any[], mode: "query" | "queryAll") => {
          if (queryCounter >= worker_queries_max) {
            return Promise.reject(new Error(
              `db.${mode}: a worker may make ${worker_queries_max} queries, and this one has`));
          }
          return workerQuery(workerBuf, slot, WHDR, WSLOT_PAIR, workerFrameMax, rid,
            queryCounter++, sql, params, mode);
        };
        const workerDb = {
          query: (sql: string, ...params: any[]) => runQuery(sql, params, "query"),
          queryAll: (sql: string, ...params: any[]) => runQuery(sql, params, "queryAll"),
        };

        // Run async worker function with (ctx, db).
        workersRunning++;
        (async () => {
          try {
            const result = await wf.fn(workerCtx, workerDb);
            const resultJson = _encoder.encode(JSON.stringify(result ?? {}));
            // The server takes a longer one as a failure. Say so
            // here, where the worker's name is known, and do not
            // write it: the slot has room for a frame, not for
            // whatever a worker returns.
            if (resultJson.length > worker_result_max) {
              throw new Error(
                `returned ${resultJson.length} bytes of JSON; the most is ${worker_result_max}`);
            }
            writeWorkerResult(workerBuf, slot, WHDR, WSLOT_PAIR, workerFrameMax, rid, 0x00, resultJson);
          } catch (e: any) {
            console.error(`[shm] worker ${name} error:`, e?.message);
            // For the server's log. Cut to what a RESULT may carry.
            const errMsg = _encoder.encode(String(e?.message || "worker error"))
              .subarray(0, worker_result_max);
            writeWorkerResult(workerBuf, slot, WHDR, WSLOT_PAIR, workerFrameMax, rid, 0x01, errMsg);
          } finally {
            workersRunning--;
            workerLastWork = performance.now();
          }
        })();
      }
      if (workersRunning === 0 && performance.now() - workerLastWork >= idle_after_ms) {
        setTimeout(pollWorkerShm, 1);
      } else {
        setImmediate(pollWorkerShm);
      }
    }

    setImmediate(pollWorkerShm);
    console.log(`[shm] worker polling started (${Object.keys(wFns).length} workers)`);
  }
}

/// Worker frames: [tag:1][request_id:8 BE] then, for a CALL,
/// [name_len:2 BE]; for a QUERY or QUERY_RESULT, [query_id:2 BE].
const WORKER_CALL_HEADER = 1 + 8 + 2;
const WORKER_QUERY_RESULT_HEADER = 1 + 8 + 2;

/// True while the slot is still on the exchange `requestId` began: the
/// server's last frame in it (the CALL, or a QUERY_RESULT) carries
/// that id. A worker the server gave up on keeps running here, and by
/// the time it returns or queries, its slot may be another worker's.
/// It must not write there. (The server would ignore the frame by its
/// id, but the write would land on the other worker's answer.)
function workerSlotHolds(buf: Buffer, slotHdr: number, requestId: bigint): boolean {
  const reqOffset = slotHdr + 64;
  const reqLen = buf.readUInt32LE(slotHdr + 8);
  if (reqLen < 1 + 8) return false;
  return buf.readBigUInt64BE(reqOffset + 1) === requestId;
}

/// Write RESULT to worker SHM slot. Must follow the same write ordering
/// as the C addon's pollDispatch: data → len → CRC → seq.
/// INVARIANT: CRC is computed OVER the final data. If this function is
/// interrupted (process killed), either CRC mismatches (partial write
/// detected) or sidecar_seq isn't bumped (server never reads it). Safe.
function writeWorkerResult(buf: Buffer, slot: number, regionHdr: number, slotPairSize: number,
  frameMax: number, requestId: bigint, flag: number, data: Uint8Array) {
  const hdr = regionHdr + slot * slotPairSize;
  const respOffset = hdr + 64 + frameMax; // slot header + request area.
  if (!workerSlotHolds(buf, hdr, requestId)) {
    console.error(`[shm] worker result for request ${requestId} dropped: ` +
      `the server gave up on it (deadline) and its slot has moved on`);
    return;
  }

  // Step 1: Write RESULT payload to response area.
  let pos = 0;
  buf[respOffset + pos] = 0x11; pos += 1;
  buf.writeBigUInt64BE(requestId, respOffset + pos); pos += 8;
  buf[respOffset + pos] = flag; pos += 1;
  if (data.length > 0) {
    buf.set(data, respOffset + pos);
    pos += data.length;
  }

  // Step 2: Set response_len.
  buf.writeUInt32LE(pos, hdr + 12);

  // Step 3: Compute and write CRC via the shared helper.
  const crcVal = crcFrame(pos, buf.subarray(respOffset, respOffset + pos));
  buf.writeUInt32LE(crcVal, hdr + 20); // response_crc

  // Step 4: sidecar_seq (must be LAST — server reads this to detect response).
  workerSlotAnswered(buf, hdr);
  // No futex_wake: server polls sidecar_seq in tick loop.
}

// A QUERY is built here first: writing past this buffer throws, and
// writing past a slot would land in the next worker's.
const _queryBuf = new Uint8Array(FRAME_MAX);
const _queryDv = new DataView(_queryBuf.buffer);

/// Send a QUERY frame over the worker SHM and poll for QUERY_RESULT.
/// Resolves with the first row or null (query), or every row
/// (queryAll). Rejects when the query failed: SQL the database
/// refuses, a statement that writes, a parameter SQL has no type for.
/// "No rows" and "could not run" are different answers.
async function workerQuery(
  buf: Buffer, slot: number, regionHdr: number, slotPairSize: number,
  frameMax: number, requestId: bigint, queryId: number,
  sql: string, params: any[], mode: "query" | "queryAll"
): Promise<any> {
  const hdr = regionHdr + slot * slotPairSize;
  const respOffset = hdr + 64 + frameMax; // response area.

  const sqlText = String(sql);
  const refusal = statementRefusal(sqlText, params);
  if (refusal !== null) throw new Error(`db.${mode}: ${refusal}`);
  const sqlBytes = _encoder.encode(sqlText);

  // Build QUERY frame: [tag:0x12][request_id:8 BE][query_id:2 BE][sql_len:2 BE][sql][mode:1][param_count:1][params...]
  let pos = 0;
  _queryBuf[pos] = 0x12; pos += 1;
  _queryDv.setBigUint64(pos, requestId, false); pos += 8;
  _queryDv.setUint16(pos, queryId, false); pos += 2;
  _queryDv.setUint16(pos, sqlBytes.length, false); pos += 2;
  _queryBuf.set(sqlBytes, pos); pos += sqlBytes.length;
  _queryBuf[pos] = mode === "queryAll" ? 0x01 : 0x00; pos += 1;
  _queryBuf[pos] = params.length; pos += 1;
  pos += writeParams(_queryDv, pos, params);
  if (pos > frameMax) throw new Error(`db.${mode}: the query is ${pos} bytes; the most is ${frameMax}`);

  if (!workerSlotHolds(buf, hdr, requestId)) {
    throw new Error(`db.${mode}: the server gave up on this worker (deadline)`);
  }
  buf.set(_queryBuf.subarray(0, pos), respOffset);

  // Set response_len + CRC + bump sidecar_seq.
  const queryLen = pos;
  buf.writeUInt32LE(queryLen, hdr + 12); // response_len.
  const crcVal = crcFrame(queryLen, buf.subarray(respOffset, respOffset + queryLen));
  buf.writeUInt32LE(crcVal, hdr + 20); // response_crc.
  // The server answers by raising server_seq, and may have done so
  // by the time the line after this one runs: read what it is first.
  const expectedServerSeq = workerSlotAnswered(buf, hdr) + 1;
  // No futex_wake: server polls sidecar_seq in tick loop.

  // Poll for QUERY_RESULT in the request area.
  const reqOffset = hdr + 64; // request area starts after slot header.
  return new Promise<any>((resolve, reject) => {
    const poll = () => {
      const serverSeq = buf.readUInt32LE(hdr); // server_seq.
      if (serverSeq < expectedServerSeq) {
        setImmediate(poll);
        return;
      }
      // Read QUERY_RESULT: [tag:0x13][request_id:8 BE][query_id:2 BE][row_set...]
      // Anything else in the slot is not for this query: the server
      // gave up on this worker and the slot is another's.
      const reqLen = buf.readUInt32LE(hdr + 8); // request_len.
      if (reqLen < WORKER_QUERY_RESULT_HEADER || reqLen > frameMax ||
        buf[reqOffset] !== 0x13 ||
        buf.readBigUInt64BE(reqOffset + 1) !== requestId ||
        buf.readUInt16BE(reqOffset + 9) !== queryId) {
        reject(new Error(`db.${mode}: the server gave up on this worker (deadline)`));
        return;
      }
      // No row set at all: the server could not run the query. An
      // answer with no rows still has its columns.
      if (reqLen === WORKER_QUERY_RESULT_HEADER) {
        reject(new Error(`db.${mode} failed (the server's log says why): ${sql}`));
        return;
      }
      const rowSetData = buf.subarray(
        reqOffset + WORKER_QUERY_RESULT_HEADER, reqOffset + reqLen);
      // Parse row set using the same readRowSet as prefetch.
      try {
        const dv = new DataView(rowSetData.buffer, rowSetData.byteOffset, rowSetData.byteLength);
        const rsResult = readRowSet(dv, 0);
        const rows = rsResult.result?.rows || [];
        resolve(mode === "queryAll" ? rows : (rows.length > 0 ? rows[0] : null));
      } catch (e: any) {
        reject(new Error(`db.${mode}: the server's answer could not be read: ${e?.message}`));
      }
    };
    setImmediate(poll);
  });
}

} // end createSidecar
