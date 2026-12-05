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
import { createRequire } from "node:module";
import { ShmClient } from "./shm_client.ts";
import {
  methodNames, routedBody, routedBodyJson, routedId, runRoute,
  type RouteEntry, type RouteOutcome,
  prefetchParamsMatch, type PrefetchQuerySpec,
} from "./route_request.ts";
import { readRowSet, writeParams } from "./serde.ts";
import { crcFrame } from "./shm_layout.ts";
import {
  buildReadyFrame, ready_frame_size, registryChecksum, ResultFlag,
  dispatches_per_handle_max, worker_name_max, worker_args_max, worker_result_max,
  worker_queries_max, sql_max,
} from "./protocol_generated.ts";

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
}

/** Start the sidecar. Connects to SHM, sends READY, starts polling. */
export function createSidecar(shmName: string, socketPath: string, registry: SidecarRegistry): void {

const { modules, routeTable, prefetchKeyMap, prefetchParams, OperationValues } = registry;

const _decoder = new TextDecoder();
const _encoder = new TextEncoder();

const FRAME_MAX = 256 * 1024;

// Pre-computed hex lookup — avoids toString(16) + padStart per byte.
const _hexTable: string[] = new Array(256);
for (let i = 0; i < 256; i++) _hexTable[i] = i.toString(16).padStart(2, "0");

// Bounded writes — matches server's writes_max (21).
// If a handler exceeds this, it's a bug — fail fast, don't overflow the RESULT frame.
const WRITES_MAX = 21;

// Pre-allocated objects for handle_render hot path — reduces GC pressure.
const _writes: Array<[string, ...any[]]> = [];
const _emptyRows: any[] = [];
const _emptyParams: Record<string, string> = {};
const _handleCtx: any = {
  operation: "", id: "", body: {}, params: _emptyParams,
  rows: _emptyRows, prefetched: {},
  write: (decl: [string, ...any[]]) => { _writes.push(decl); },
};
const _writeDb = {
  execute: (...a: any[]) => {
    if (_writes.length >= WRITES_MAX) {
      throw new Error(
        `writes_max exceeded (${WRITES_MAX}) in handler '${_handleCtx.operation}'. ` +
        `Split into a worker or batch your writes.`
      );
    }
    _writes.push(a as any);
  }
};
// What a handler's `worker.<name>(id, body)` calls recorded, already in
// wire form: checked where the handler made the call, so the error
// names the handler's line and not the frame builder.
const _workerDispatches: Array<{ name: Uint8Array, id: Uint8Array, body: Uint8Array }> = [];
const _workerIdPattern = /^[0-9a-fA-F]{32}$/;
const workerIdSize = 16;

/// An id as the wire carries it: 16 bytes, little-endian, the inverse of
/// the decode in `dispatchHandleRender`.
function workerIdBytes(id: string): Uint8Array {
  const bytes = new Uint8Array(workerIdSize);
  for (let i = 0; i < workerIdSize; i++) {
    bytes[i] = parseInt(id.substring((workerIdSize - 1 - i) * 2, (workerIdSize - i) * 2), 16);
  }
  return bytes;
}

// The third argument of `handle`: `worker.charge_payment(id, { amount })`.
// `id` is the entity the work is about: the worker receives it as
// `ctx.id`, and so does the handler that completes it. The limits are
// the server's (protocol_generated.ts): a dispatch past them would be
// refused there, with the whole request.
const worker: Record<string, (id: string, body?: any) => void> = new Proxy({} as any, {
  get(_target: any, prop: string | symbol) {
    if (typeof prop !== "string") return undefined;
    return (id: string, body?: any) => {
      if (typeof id !== "string" || !_workerIdPattern.test(id)) {
        throw new Error(
          `worker.${prop}: the first argument is the id, 32 hex characters; ` +
          `got ${JSON.stringify(id)}`);
      }
      if (_workerDispatches.length >= dispatches_per_handle_max) {
        throw new Error(
          `worker.${prop}: a handler dispatches at most ${dispatches_per_handle_max} workers`);
      }
      const nameBytes = _encoder.encode(prop);
      if (nameBytes.length === 0 || nameBytes.length > worker_name_max) {
        throw new Error(`worker.${prop}: a worker name is 1 to ${worker_name_max} bytes`);
      }
      const bodyBytes = _encoder.encode(JSON.stringify(body ?? {}));
      if (workerIdSize + bodyBytes.length > worker_args_max) {
        throw new Error(
          `worker.${prop}: the body is ${bodyBytes.length} bytes of JSON; ` +
          `the most is ${worker_args_max - workerIdSize}`);
      }
      _workerDispatches.push({ name: nameBytes, id: workerIdBytes(id), body: bodyBytes });
    };
  }
});

// The context of a handler that completes a worker. Its own object: a
// request's context has no `worker_failed`, and a completion's always
// has one, a boolean.
const _completionCtx: any = {
  operation: "", id: "", body: {}, params: _emptyParams,
  rows: _emptyRows, prefetched: {}, worker_failed: false,
  write: (decl: [string, ...any[]]) => { _writes.push(decl); },
};

const _renderCtx: any = {
  operation: "", id: "", status: "", body: {}, params: _emptyParams,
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
const client = ShmClient.open(shmName);

console.log(`[shm] connected to ${shmName}`);

// --- Control channel (Unix socket) ---
// The server requires a READY handshake on the Unix socket before
// dispatching requests. SHM is the data channel; the socket is the
// control channel (liveness detection, version negotiation).
if (socketPath) {
  const sock = net.createConnection(socketPath, () => {
    // READY frame: [tag=0x20][version: u16 BE][registry_checksum: u32 BE].
    // The checksum is computed from the OperationValues this sidecar
    // dispatches with, not copied from a file, so it cannot go stale
    // relative to what actually runs.
    const payload = Buffer.alloc(ready_frame_size);
    buildReadyFrame(payload, registryChecksum(OperationValues));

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

client.setDispatchHandler((_slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer): Uint8Array => {
  try {
    switch (funcIndex) {
      case 4: return dispatchHandleRender(requestId, args);
      case 5: return dispatchRoutePrefetch(requestId, args);
      case 6: return dispatchWorkerCompletion(requestId, args);
      default: return buildResult(requestId, 0x01, new Uint8Array(0));
    }
  } catch (e: any) {
    console.error(`[shm] func ${funcIndex} error:`, e.message, e.stack?.split('\n')[1] || '');
    return buildResult(requestId, 0x01, new Uint8Array(0));
  }
});

// Adaptive polling: setImmediate when active, 1ms setTimeout when idle.
client.startPolling();
console.log("[shm] polling started");

// --- Result builder ---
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

function dispatchRoutePrefetch(requestId: bigint, args: Uint8Array): Uint8Array {
  // Same args as dispatchRoute: [method:1][path_len:2 BE][path][body_len:2 BE][body]
  const dv = new DataView(args.buffer, args.byteOffset, args.byteLength);
  let pos = 0;
  const method = args[pos]; pos += 1;
  const pathLen = dv.getUint16(pos, false); pos += 2;
  const path = _decoder.decode(args.subarray(pos, pos + pathLen)); pos += pathLen;
  const bodyLen = dv.getUint16(pos, false); pos += 2;
  const body = _decoder.decode(args.subarray(pos, pos + bodyLen));

  const methodStr = methodNames[method];
  if (!methodStr) return buildResult(requestId, FLAG_FAILURE, new Uint8Array(0));
  return routePrefetch(requestId, methodStr, path, body, "", FLAG_SUCCESS);
}

// Try every route in the table on a request; for the first whose
// `route` accepts, run its prefetch and answer with the route result
// under `acceptedFlag`. `skipOperation` names an operation whose routes
// the caller already ran (and which declined), or is "".
function routePrefetch(
  requestId: bigint, methodStr: string, path: string, body: string,
  skipOperation: string, acceptedFlag: number,
): Uint8Array {
  // --- Route phase ---
  let routeResult: RouteOutcome | null = null;
  let matchedOp = "";
  for (const entry of routeTable) {
    if (entry.operation === skipOperation) continue;
    const routeFn = modules[entry.operation]?.route;
    if (!routeFn) continue;
    routeResult = runRoute(entry, routeFn, methodStr, path, body);
    if (routeResult) { matchedOp = entry.operation; break; }
  }

  if (!routeResult) return buildResult(requestId, FLAG_ROUTE_DECLINED, new Uint8Array(0));
  return prefetchResult(requestId, matchedOp, routeResult, body, acceptedFlag);
}

// Answer with a route result: the operation whose `route` accepted, the
// id and body it returned, and the queries its `prefetch` declares for
// them. The server runs the queries and sends the rows in a second CALL.
function prefetchResult(
  requestId: bigint, matchedOp: string, routeResult: RouteOutcome, body: string,
  acceptedFlag: number,
): Uint8Array {
  // --- Prefetch phase (multi-capture) ---
  const mod = modules[matchedOp];
  interface CapturedQuery { sql: string; params: unknown[]; mode: "query" | "queryAll"; }
  const capturedQueries: CapturedQuery[] = [];
  const SENTINEL = Symbol("capture");

  const captureDb = {
    query: (sql: string, ...params: unknown[]) => {
      capturedQueries.push({ sql, params, mode: "query" });
      return SENTINEL;
    },
    queryAll: (sql: string, ...params: unknown[]) => {
      capturedQueries.push({ sql, params, mode: "queryAll" });
      return SENTINEL;
    },
  };

  // Extract return keys from handler source (same as dispatchPrefetch).
  const capturedKeys: string[] = [];
  const idHex = routedId(routeResult);
  const bodyJsonText = routedBodyJson(routeResult, body);
  const msg = {
    operation: matchedOp,
    id: idHex,
    body: JSON.parse(bodyJsonText),
    ...(routeResult.params || {}),
  };

  let queryDecl: any = null;
  if (mod?.prefetch) {
    queryDecl = mod.prefetch(msg, captureDb);
  }

  // Extract key names from return value or source.
  if (queryDecl && typeof queryDecl === "object" && !(queryDecl instanceof Promise)) {
    for (const [k, v] of Object.entries(queryDecl)) {
      if (v === SENTINEL) capturedKeys.push(k);
    }
  } else if (queryDecl instanceof Promise && mod?.prefetch) {
    // Async handler — extract keys from source.
    const src = mod.prefetch.toString();
    const m = src.match(/return\s*(?:\{|\(\s*\{)\s*([^}]+)\}/);
    if (m) {
      for (const part of m[1].split(",")) {
        const key = part.split(":")[0].trim();
        if (key) capturedKeys.push(key);
      }
    }
  }

  // Build result: [operation:2 BE][id:16 LE][body_len:2 BE][body_json]
  //   [query_count:1][queries: [mode:1][sql_len:2 BE][sql][param_count:1][params...]]
  //   [key_count:1][keys: [key_len:1][key_bytes]...[mode:1]]
  const opValue = (OperationValues as any)[matchedOp];
  const bodyJson = _encoder.encode(bodyJsonText);

  // Reuse the module-level payload buffer instead of allocating
  // `new Uint8Array(FRAME_MAX)` per request. See `_routePayloadBuf`
  // declaration for rationale (the largest single per-request cost
  // in the TS sidecar before this change).
  const buf = _routePayloadBuf;
  const bufDv = _routePayloadDv;
  let rpos = 0;

  // Operation + id
  bufDv.setUint16(rpos, opValue, false); rpos += 2;
  for (let i = 0; i < 16; i++) {
    buf[rpos + i] = parseInt(idHex.substr((15 - i) * 2, 2), 16);
  }
  rpos += 16;

  // Body JSON
  bufDv.setUint16(rpos, bodyJson.length, false); rpos += 2;
  buf.set(bodyJson, rpos); rpos += bodyJson.length;

  // Query declarations
  buf[rpos] = capturedQueries.length; rpos += 1;
  for (const q of capturedQueries) {
    buf[rpos] = q.mode === "query" ? 0x00 : 0x01; rpos += 1;
    const sqlBytes = _encoder.encode(q.sql);
    bufDv.setUint16(rpos, sqlBytes.length, false); rpos += 2;
    buf.set(sqlBytes, rpos); rpos += sqlBytes.length;
    buf[rpos] = q.params.length; rpos += 1;
    rpos += writeParams(bufDv, rpos, q.params);
  }

  // Key names + modes
  buf[rpos] = capturedKeys.length; rpos += 1;
  for (let i = 0; i < capturedKeys.length; i++) {
    const keyBytes = _encoder.encode(capturedKeys[i]);
    buf[rpos] = keyBytes.length; rpos += 1;
    buf.set(keyBytes, rpos); rpos += keyBytes.length;
    buf[rpos] = (capturedQueries[i]?.mode === "query") ? 0x00 : 0x01; rpos += 1;
  }

  return buildResult(requestId, acceptedFlag, buf.subarray(0, rpos));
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

function dispatchHandleRender(requestId: bigint, args: Uint8Array): Uint8Array {
  const startTime = _handlerTimingEnabled ? performance.now() : 0;
  const t0 = _budgetProfileEnabled ? performance.now() : 0;
  const dv = new DataView(args.buffer, args.byteOffset, args.byteLength);
  let pos = 0;

  // Parse: [operation:2 BE][id:16 LE][route_len:2 BE][method:1][path]
  //   [params_len:2 BE][params][body_len:2 BE][body]
  //   [row_set_count:1][row_sets...]
  const opValue = dv.getUint16(pos, false); pos += 2;
  const opName = reverseOpMap[opValue];
  if (!opName) {
    console.error(`[1rt] unknown opValue=${opValue} args.len=${args.length}`);
    return buildResult(requestId, 0x01, new Uint8Array(0));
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
    if (!routeMethod) return buildResult(requestId, FLAG_FAILURE, new Uint8Array(0));
    let outcome: RouteOutcome | null = null;
    const routeFn = modules[opName]?.route;
    const entries = routesByOperation[opName];
    if (routeFn && entries) {
      for (const entry of entries) {
        outcome = runRoute(entry, routeFn, routeMethod, routePath, bodyStr);
        if (outcome) break;
      }
    }
    // The server named this operation from the pattern alone. Another
    // route may share the pattern (list and search on one URL): try the
    // rest of the table, and tell the server which operation it is.
    if (!outcome) {
      return routePrefetch(requestId, routeMethod, routePath, bodyStr, opName, FLAG_REROUTED);
    }
    id = routedId(outcome);
    body = routedBody(outcome, bodyStr);
    // The rows that follow are for the server's parameters. If `route`
    // calls for others (it took the id from the body, renamed a field)
    // they are the wrong rows: have the server run the queries again,
    // as declared for this id and body. Two round trips, right answer.
    const queries = prefetchParams[opName];
    if (!queries || !prefetchParamsMatch(queries, id, body, serverParams, _paramsScratch)) {
      warnPrefetchRefused(opName);
      return prefetchResult(requestId, opName, outcome, bodyStr, FLAG_REROUTED);
    }
  } else if (bodyLen > 0) {
    try {
      body = JSON.parse(bodyStr);
    } catch (e: any) {
      console.error(`[1rt] JSON parse fail: bodyLen=${bodyLen} str=${JSON.stringify(bodyStr.slice(0, 80))} pos=${pos} argsLen=${args.length}`);
      throw e;
    }
  }

  const rowSetCount = args[pos]; pos += 1;
  // Row set deserialization follows.

  // Deserialize row sets.
  const keyInfos = prefetchKeyMap[opName] || [];
  const prefetched: Record<string, any> = {};
  for (let i = 0; i < rowSetCount; i++) {
    try {
      const rsDv = new DataView(args.buffer, args.byteOffset + pos, args.byteLength - pos);
      const rsResult = readRowSet(rsDv, 0);
      const rows = rsResult.result?.rows || [];
      pos += rsResult.offset;

      if (i < keyInfos.length) {
        const info = keyInfos[i];
        prefetched[info.key] = info.mode === "query"
          ? (rows.length > 0 ? rows[0] : null) : rows;
      }
    } catch (e: any) {
      console.error(`[shm] readRowSet error in handle_render:`, e.message);
      pos = args.byteLength;
    }
  }

  const ctx = _handleCtx;
  ctx.operation = opName; ctx.id = id; ctx.body = body;
  ctx.prefetched = prefetched; ctx.rows = _emptyRows;
  return handleRender(requestId, opName, ctx, true, startTime, t0);
}

const WORKER_OUTCOME_SUCCESS = 0;
const WORKER_OUTCOME_DEAD = 2;

/// A worker finished, failed or was given up on: run the handler that
/// completes it. Not a request: no route, no prefetched rows, nobody to
/// render for. The answer has the layout of a handle_render RESULT.
function dispatchWorkerCompletion(requestId: bigint, args: Uint8Array): Uint8Array {
  const startTime = _handlerTimingEnabled ? performance.now() : 0;
  const t0 = _budgetProfileEnabled ? performance.now() : 0;
  const dv = new DataView(args.buffer, args.byteOffset, args.byteLength);
  let pos = 0;

  // Parse: [operation:2 BE][id:16 LE][outcome:1][body_len:2 BE][body]
  const opValue = dv.getUint16(pos, false); pos += 2;
  const opName = reverseOpMap[opValue];
  if (!opName) {
    console.error(`[worker] completion for unknown opValue=${opValue}`);
    return buildResult(requestId, FLAG_FAILURE, new Uint8Array(0));
  }
  let id = "";
  for (let i = 15; i >= 0; i--) id += _hexTable[args[pos + i]];
  pos += 16;
  const outcome = args[pos]; pos += 1;
  if (outcome > WORKER_OUTCOME_DEAD) {
    console.error(`[worker] completion of ${opName} with unknown outcome=${outcome}`);
    return buildResult(requestId, FLAG_FAILURE, new Uint8Array(0));
  }
  const bodyLen = dv.getUint16(pos, false); pos += 2;
  if (pos + bodyLen !== args.length) {
    console.error(`[worker] completion of ${opName}: body_len=${bodyLen} args.len=${args.length}`);
    return buildResult(requestId, FLAG_FAILURE, new Uint8Array(0));
  }

  // The worker's return value, only when it returned one. A failure
  // carries no body: what went wrong is in the server's log, and a
  // handler must not mistake an error text for a result.
  const succeeded = outcome === WORKER_OUTCOME_SUCCESS;
  const ctx = _completionCtx;
  ctx.operation = opName; ctx.id = id;
  ctx.body = succeeded && bodyLen > 0
    ? JSON.parse(_decoder.decode(args.subarray(pos, pos + bodyLen))) : {};
  ctx.prefetched = {}; ctx.rows = _emptyRows;
  ctx.worker_failed = !succeeded;
  return handleRender(requestId, opName, ctx, false, startTime, t0);
}

/// Run `handle` (and `render`, for a request) and build the RESULT.
function handleRender(
  requestId: bigint, opName: string, ctx: any, render: boolean,
  startTime: number, t0: number,
): Uint8Array {
  const id: string = ctx.id;
  const body = ctx.body;
  const prefetched = ctx.prefetched;
  const mod = modules[opName];
  const t1 = _budgetProfileEnabled ? performance.now() : 0;

  // Handle phase — reuse write array and dispatch list.
  _writes.length = 0;
  _workerDispatches.length = 0;

  let status = "ok";
  let sessionAction = 0;
  if (mod?.handle) {
    const r = mod.handle(ctx, _writeDb, worker);
    if (typeof r === "string") status = r || "ok";
    else if (r && typeof r === "object") {
      status = (r as any).status || "ok";
      const sa = (r as any).sessionAction;
      if (sa === "set_authenticated") sessionAction = 1;
      else if (sa === "clear") sessionAction = 2;
    }
  }
  const t2 = _budgetProfileEnabled ? performance.now() : 0;

  // Render phase — reuse pre-allocated ctx.
  let html = "";
  if (render && mod?.render) {
    const rc = _renderCtx;
    rc.operation = opName; rc.id = id; rc.status = status;
    rc.body = body; rc.prefetched = prefetched;
    html = mod.render(rc) || "";
  }
  const t3 = _budgetProfileEnabled ? performance.now() : 0;

  // Build RESULT directly into pre-allocated buffer.
  // Layout: [tag:1][request_id:8 BE][flag:1][status_len:2 BE][status][session:1][write_count:1][writes...][dispatch_count:1][dispatches...][html]
  _resultBuf[0] = 0x11;
  _resultDv.setBigUint64(1, requestId, false);
  _resultBuf[9] = 0x00; // success flag
  let rpos = 10; // after RESULT header

  const statusBytes = _encoder.encode(status);
  _resultDv.setUint16(rpos, statusBytes.length, false); rpos += 2;
  _resultBuf.set(statusBytes, rpos); rpos += statusBytes.length;
  _resultBuf[rpos] = sessionAction; rpos += 1;
  _resultBuf[rpos] = _writes.length; rpos += 1;
  for (const w of _writes) {
    const sqlB = _encoder.encode(String(w[0]));
    const wParams = w.slice(1);
    _resultDv.setUint16(rpos, sqlB.length, false); rpos += 2;
    _resultBuf.set(sqlB, rpos); rpos += sqlB.length;
    _resultBuf[rpos] = wParams.length; rpos += 1;
    // The one encoder (serde.ts): a fraction stays a fraction, and a
    // value SQL has no type for throws instead of being written NULL.
    rpos += writeParams(_resultDv, rpos, wParams);
  }
  // Dispatch section: [dispatch_count:1][dispatches...]
  // Each dispatch: [name_len:1][name][args_len:2 BE][args],
  // args := [id:16 LE][body JSON]
  _resultBuf[rpos] = _workerDispatches.length; rpos += 1;
  for (const d of _workerDispatches) {
    _resultBuf[rpos] = d.name.length; rpos += 1;
    _resultBuf.set(d.name, rpos); rpos += d.name.length;
    _resultDv.setUint16(rpos, d.id.length + d.body.length, false); rpos += 2;
    _resultBuf.set(d.id, rpos); rpos += d.id.length;
    _resultBuf.set(d.body, rpos); rpos += d.body.length;
  }
  // HTML directly into result buffer — no intermediate encode + copy.
  const htmlLen = _encoder.encodeInto(html, _resultBuf.subarray(rpos)).written ?? 0;
  rpos += htmlLen;

  // Post-dispatch invariants — catch state leaks between requests.
  if (rpos > FRAME_MAX) throw new Error(`RESULT frame overflow: ${rpos} > ${FRAME_MAX}`);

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

    function pollWorkerShm() {
      for (let i = 0; i < workerSlotCount; i++) {
        const hdr = WHDR + i * WSLOT_PAIR;
        const serverSeq = workerBuf.readUInt32LE(hdr); // server_seq
        if (serverSeq <= wLastSeqs[i]) continue;
        wLastSeqs[i] = serverSeq;

        // Read request.
        const reqLen = workerBuf.readUInt32LE(hdr + 8); // request_len
        if (reqLen === 0 || reqLen > FRAME_MAX) continue;
        const reqOffset = hdr + WSLOT_HDR;
        const reqData = workerBuf.subarray(reqOffset, reqOffset + reqLen);

        // Parse CALL: [tag:1][request_id:8 BE][name_len:2 BE][name][args]
        // The request region's layout: one frame format for both.
        if (reqData.length < WORKER_CALL_HEADER) continue;
        if (reqData[0] !== 0x10) continue; // not a CALL tag
        const requestId = reqData.readBigUInt64BE(1);
        const nameLen = reqData.readUInt16BE(9);
        if (WORKER_CALL_HEADER + nameLen > reqData.length) continue;
        const name = _decoder.decode(
          reqData.subarray(WORKER_CALL_HEADER, WORKER_CALL_HEADER + nameLen));
        const argsRaw = reqData.subarray(WORKER_CALL_HEADER + nameLen);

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
          }
        })();
      }
      setImmediate(pollWorkerShm);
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
/// as the C addon's pollDispatch: data → len → CRC → state → seq.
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

  // Step 4: Set slot_state = result_written.
  buf[hdr + 24] = 2; // SlotState.result_written

  // Step 5: Bump sidecar_seq (must be LAST — server reads this to detect response).
  const curSeq = buf.readUInt32LE(hdr + 4);
  buf.writeUInt32LE(curSeq + 1, hdr + 4);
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

  const sqlBytes = _encoder.encode(String(sql));
  if (sqlBytes.length === 0 || sqlBytes.length > sql_max) {
    throw new Error(`db.${mode}: the SQL is ${sqlBytes.length} bytes; it is 1 to ${sql_max}`);
  }
  if (params.length > 255) {
    throw new Error(`db.${mode}: ${params.length} parameters; the most is 255`);
  }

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
  const curSeq = buf.readUInt32LE(hdr + 4);
  buf.writeUInt32LE(curSeq + 1, hdr + 4);
  // No futex_wake: server polls sidecar_seq in tick loop.

  // Poll for QUERY_RESULT in the request area.
  const reqOffset = hdr + 64; // request area starts after slot header.
  const expectedServerSeq = buf.readUInt32LE(hdr) + 1; // server will bump server_seq.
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
