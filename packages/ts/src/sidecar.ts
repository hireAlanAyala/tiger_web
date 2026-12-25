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
// this file is the transport: shared memory and the control socket. It
// runs requests only: a process of role `requests`. Workers run in
// processes of their own (worker_host.ts, role `worker`), one run each,
// so that the server can stop one run by ending its process.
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
import { ShmClient } from "./shm_client.js";
import { crcFrame } from "./shm_layout.js";
import {
  buildReadyFrame, ready_frame_size, registryChecksum, frame_max, ProcessRole,
} from "./protocol_generated.js";
import { sidecarDispatch, type SidecarRegistry } from "./dispatch.js";

export { registryCheck, type SidecarRegistry } from "./dispatch.js";

/// A process, to the server: a number no other sidecar process has had,
/// sent in READY. The server names it in the work it gives the process
/// (worker_slot.ts), so a process that takes another's place is given
/// nothing that was the other's unless the server says so, and asks its
/// kill by it. A server that starts its sidecars gives each its id
/// (`TIGERWEB_PROCESS`, `processIdFromEnvironment`), and pairs no other
/// (protocol 22); one started by someone else draws its own here.
export function processIdDraw(): bigint {
  for (;;) {
    const id = randomBytes(8).readBigUInt64BE();
    if (id !== 0n) return id;
  }
}

/// The id `TIGERWEB_PROCESS` gives (the server's supervisor started this
/// process with it, in decimal: supervisor.zig, `env_process_put`); null
/// when it is unset, an error when it is set and is no id (not decimal,
/// 0, or past a u64).
export function processIdFromEnvironment(text: string | undefined): bigint | null {
  if (text === undefined) return null;
  if (!/^[1-9][0-9]{0,19}$/.test(text) || BigInt(text) > 0xffff_ffff_ffff_ffffn) {
    throw new Error(`error: TIGERWEB_PROCESS is ${JSON.stringify(text)}; it is the id the ` +
      "server started this process with, a decimal number from 1 to 2^64 - 1");
  }
  return BigInt(text);
}

/// The READY payload a process of `role` sends:
/// [tag=0x20][version: u16 BE][registry_checksum: u32 BE][process: u64 BE]
/// [handlers_fingerprint: u128 BE][build_digest: u128 BE][role: u8].
/// The checksum is computed from the OperationValues this process
/// dispatches with, not copied from a file, so it cannot go stale
/// relative to what actually runs. The fingerprint is of the code this
/// process loaded (fingerprint.ts), taken by its bin at start. The
/// digest is the build the generated table is of, as codegen copied it
/// from the manifest: never computed here. The role says what the
/// server may give the process: requests, or one worker's run at a time.
export function readyPayload(
  registry: SidecarRegistry, processId: bigint, handlersFingerprint: bigint,
  role: (typeof ProcessRole)[keyof typeof ProcessRole],
): Uint8Array {
  const payload = new Uint8Array(ready_frame_size);
  const length = buildReadyFrame(
    payload, registryChecksum(registry.OperationValues), processId, handlersFingerprint,
    registry.buildDigest, role,
  );
  if (length !== ready_frame_size) {
    throw new Error(`READY is ${length} bytes, and the protocol's is ${ready_frame_size}`);
  }
  return payload;
}

/// Open the control channel (a Unix socket) and send READY on it. The
/// server requires the READY handshake before it gives a process work.
/// Shared memory is the data channel; the socket is the control channel
/// (liveness, version negotiation).
///
/// Wire frame: [len: u32 BE][crc32: u32 LE][payload]. The control
/// socket frame uses a BE length prefix, while the CRC is computed over
/// an LE length prefix ++ payload, the shm_layout.crcFrame convention:
/// the BE prefix is wire framing for the Unix socket reader, not part of
/// the CRC pre-image.
///
/// The connection is the process's reason to run: the server gives work
/// only to a process it is connected to. Closed means the server is
/// gone, or refused the READY (the reason is in the server's log, not
/// on this socket). Either way nothing will arrive, and a process that
/// stayed would poll the shared memory for ever. It exits, and whoever
/// started it starts another (the server's supervisor, under `tiger-web dev` too).
export function controlConnect(socketPath: string, payload: Uint8Array): void {
  const sock = net.createConnection(socketPath, () => {
    const frame = Buffer.alloc(8 + payload.length);
    frame.writeUInt32BE(payload.length, 0);
    frame.writeUInt32LE(crcFrame(payload.length, payload), 4);
    frame.set(payload, 8);
    sock.write(frame);
    console.log(`[shm] READY sent to ${socketPath}`);
  });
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

/** Start the sidecar. Connects to SHM, sends READY, starts polling. */
export function createSidecar(
  shmName: string, socketPath: string, registry: SidecarRegistry, handlersFingerprint: bigint,
  processId: bigint,
): void {

// This process, to the server: the id it was started with, or one drawn
// (`processIdFromEnvironment`, `processIdDraw`).
if (processId <= 0n || processId > 0xffff_ffff_ffff_ffffn) {
  throw new Error(`a process id is from 1 to 2^64 - 1, and this one is ${processId}`);
}

// The checks a sidecar makes at load, before it opens anything, and
// what answers each CALL (dispatch.ts). Why a CALL failed goes to the
// server with its failure, and here to this process's output.
const answerCall = sidecarDispatch(registry, (reason) => console.error(`[shm] ${reason}`));

// Every answer is built in a buffer of this size: the slot's, as the
// server set up the region (checked below, when it is opened).
const FRAME_MAX = frame_max;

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
if (socketPath) {
  controlConnect(socketPath, readyPayload(registry, processId, handlersFingerprint,
    ProcessRole.requests));
}

// --- Frame dispatch ---
// C addon pre-parses CALL frames: tag, request_id, function name → funcIndex.
// JS only runs handler logic (dispatch.ts). C writes RESULT back to SHM.
client.setDispatchHandler(
  (_slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer): Uint8Array =>
    answerCall(funcIndex, requestId, args));

// Adaptive polling: setImmediate when active, 1ms setTimeout when idle.
client.startPolling();
console.log("[shm] polling started");

} // end createSidecar
