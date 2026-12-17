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
// What a CALL is answered with is dispatch.ts's, which replay runs too;
// this file is the transport: shared memory, the control socket and the
// workers.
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
import { readRowSet, writeParams } from "./serde.ts";
import { statementRefusal } from "./answer.ts";
import { crcFrame } from "./shm_layout.ts";
import {
  buildReadyFrame, ready_frame_size, registryChecksum,
  worker_result_max, worker_queries_max, frame_max,
} from "./protocol_generated.ts";
import { sidecarDispatch, type SidecarRegistry } from "./dispatch.ts";
import { workerCallOwned, workerSlotAnswered } from "./worker_slot.ts";
import { assert } from "./types.ts";

export { registryCheck, type SidecarRegistry } from "./dispatch.ts";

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

/** Start the sidecar. Connects to SHM, sends READY, starts polling. */
export function createSidecar(
  shmName: string, socketPath: string, registry: SidecarRegistry, handlersFingerprint: bigint,
): void {

const { OperationValues } = registry;

// The checks a sidecar makes at load, before it opens anything, and
// what answers each CALL (dispatch.ts). Why a CALL failed goes to the
// server with its failure, and here to this process's output.
const answerCall = sidecarDispatch(registry, (reason) => console.error(`[shm] ${reason}`));

const _decoder = new TextDecoder();
const _encoder = new TextEncoder();

// Every answer is built in a buffer of this size: the slot's, as the
// server set up the region (checked below, when it is opened).
const FRAME_MAX = frame_max;

// Pre-computed hex lookup — avoids toString(16) + padStart per byte.
const _hexTable: string[] = new Array(256);
for (let i = 0; i < 256; i++) _hexTable[i] = i.toString(16).padStart(2, "0");

/// The id's size in a worker's args: [id:16 LE][body JSON].
const workerIdSize = 16;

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
    // [process: u64 BE][handlers_fingerprint: u128 BE][build_digest: u128 BE].
    // The checksum is computed from the OperationValues this sidecar
    // dispatches with, not copied from a file, so it cannot go stale
    // relative to what actually runs. The fingerprint is of the code
    // this process loaded (fingerprint.ts), taken by its bin at start.
    // The digest is the build the generated table is of, as codegen
    // copied it from the manifest: never computed here.
    const payload = Buffer.alloc(ready_frame_size);
    buildReadyFrame(
      payload, registryChecksum(OperationValues), processId, handlersFingerprint,
      registry.buildDigest,
    );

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
      "READY, the server refused to pair (protocol version, operation registry or " +
      "build mismatch): see the server log, then rebuild the project against that binary.",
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
// JS only runs handler logic (dispatch.ts). C writes RESULT back to SHM.
client.setDispatchHandler(
  (_slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer): Uint8Array =>
    answerCall(funcIndex, requestId, args));

// Workers of this process that have been started and have not ended.
let workersRunning = 0;

// Adaptive polling: setImmediate when active, 1ms setTimeout when idle.
// Active while a worker of this process runs: when it ends, its
// completion comes back as a CALL, and a loop gone idle would take it
// up a millisecond late while the worker's place stays taken.
client.startPolling(() => workersRunning > 0);
console.log("[shm] polling started");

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
let workerFns: SidecarRegistry["workerFunctions"] | null =
  Object.keys(registry.workerFunctions).length > 0 ? registry.workerFunctions : null;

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

        // The worker by its name: the server runs only a worker of its
        // project, and this table is exactly the project's workers
        // (`registryCheck`, dispatch.ts). It has no prototype: a name
        // that is no worker's, as `constructor`, is not found.
        const wf = wFns[name];
        assert(wf !== undefined, `the server ran the worker ${name}, which is not one of ` +
          "this sidecar's: its handlers are not the ones the server was built with");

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
