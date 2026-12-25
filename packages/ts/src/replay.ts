// Replay: the project's handlers, as they are now, given a recorded
// CALL again (docs/internal/decision-failure-record.md, "Replay").
//
// The server's `replay` command reads the record, refuses what cannot
// be replayed, and starts this process with two pipes: the recorded
// CALLs come in on standard input, and the answers go out on the file
// descriptor `TIGER_WEB_REPLAY_FD` names. Standard output and error are
// the developer's terminal: what the handlers print, and the stack of
// what they throw, appear there between the server's lines.
//
// A CALL is answered by `sidecarDispatch` (dispatch.ts), the function
// the live sidecar answers its CALLs with: the same checks at load, the
// same guard on the clock and randomness (ambient.ts), the same phases.
// Nothing here opens shared memory or a database, applies a write or
// runs a worker: the answer is bytes, compared by the server with the
// recorded ones. An operation a worker submitted is replayed as any
// other: its submitted_prefetch CALL, then its handle_render.
//
// Each frame, both ways, is [len: u32 LE][frame]. The first frame this
// process writes is a READY (the live sidecar's, `buildReadyFrame`):
// the protocol version and the registry checksum of the handlers it
// loaded, which the server checks against the record before it sends
// a CALL, and the fingerprint of its code (fingerprint.ts), which the
// server compares with the record's to say whether a different answer
// comes from changed handlers. It states the build's digest of the
// generated table too, as the live sidecar does; replay does not
// compare it (a recorded CALL is given to the handlers as they are now,
// and the registry is what must agree). Its role is a request
// process's: the CALLs it answers are the ones a request process does.

import { readSync, writeSync } from "node:fs";
import {
  buildReadyFrame, frame_max, ProcessRole, ready_frame_size, registryChecksum,
} from "./protocol_generated.js";
import { callFunctions, type AnswerCall } from "./dispatch.js";

/** The environment variable that names the descriptor answers go to. */
export const replay_fd_variable = "TIGER_WEB_REPLAY_FD";

/** The process a READY names. Replay's is never a live sidecar's: no
 *  server gives it work by this number. */
const replay_process_id = 1n;

/** A CALL frame's parts: [tag 0x10][request_id: u64 BE][name_len: u16
 *  BE][name][args]. */
export interface CallRead {
  requestId: bigint;
  /** The function by its index (`callFunctions`); -1 for one no
   *  sidecar answers, which the dispatch refuses as the native poll's
   *  index would be. */
  funcIndex: number;
  name: string;
  args: Uint8Array;
}

const call_tag = 0x10;
const call_header_size = 1 + 8 + 2;

/** Read a CALL frame, as the native poll reads one from a slot. Throws
 *  on bytes that are not one. */
export function callFrameRead(frame: Uint8Array): CallRead {
  if (frame.length < call_header_size || frame[0] !== call_tag) {
    throw new Error(`not a CALL frame (${frame.length} bytes)`);
  }
  const dv = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  const requestId = dv.getBigUint64(1, false);
  const nameLength = dv.getUint16(9, false);
  if (call_header_size + nameLength > frame.length) {
    throw new Error(`a CALL frame of ${frame.length} bytes names a function of ${nameLength}`);
  }
  const name = new TextDecoder().decode(frame.subarray(call_header_size, call_header_size + nameLength));
  return {
    requestId,
    funcIndex: Object.hasOwn(callFunctions, name) ? callFunctions[name] : -1,
    name,
    args: frame.subarray(call_header_size + nameLength),
  };
}

/** The READY payload replay begins with: the version this SDK speaks,
 *  the checksum of the registry the handlers were loaded with, the
 *  fingerprint of the code it loaded, and the digest of the build its
 *  generated table is of (stated, not compared). */
export function replayHello(
  operationValues: Record<string, number>, buildDigest: bigint, handlersFingerprint: bigint,
): Uint8Array {
  const payload = new Uint8Array(ready_frame_size);
  buildReadyFrame(
    payload, registryChecksum(operationValues), replay_process_id, handlersFingerprint,
    buildDigest, ProcessRole.requests);
  return payload;
}

/** Answer one recorded CALL frame. */
export function replayAnswer(answer: AnswerCall, frame: Uint8Array): Uint8Array {
  const call = callFrameRead(frame);
  return answer(call.funcIndex, call.requestId, call.args);
}

/** What replay prints when a CALL fails: the whole stack of what was
 *  thrown, which points at the handler's lines, or the reason when
 *  nothing was thrown (a CALL the SDK refused). The live sidecar prints
 *  one line, for a log. */
export function replayReport(reason: string, error: unknown): void {
  const stack = (error as any)?.stack;
  console.error(typeof stack === "string" && stack.length > 0 ? stack : reason);
}

/** Write the READY, then answer every CALL read from `input` on
 *  `output`, until `input` ends. */
export function replayServe(
  answer: AnswerCall, hello: Uint8Array, input: number, output: number,
): void {
  frameWrite(output, hello);
  const lengthBytes = new Uint8Array(4);
  const frame = new Uint8Array(frame_max);
  for (;;) {
    if (!readFull(input, lengthBytes)) return;
    const length = new DataView(lengthBytes.buffer).getUint32(0, true);
    if (length > frame_max) throw new Error(`a frame of ${length} bytes; the most is ${frame_max}`);
    if (!readFull(input, frame.subarray(0, length))) {
      throw new Error(`the input ended inside a frame of ${length} bytes`);
    }
    frameWrite(output, replayAnswer(answer, frame.subarray(0, length)));
  }
}

function frameWrite(output: number, frame: Uint8Array): void {
  const length = new Uint8Array(4);
  new DataView(length.buffer).setUint32(0, frame.length, true);
  writeFull(output, length);
  writeFull(output, frame);
}

function writeFull(fd: number, bytes: Uint8Array): void {
  let done = 0;
  while (done < bytes.length) done += writeSync(fd, bytes, done, bytes.length - done);
}

/** Fill `into`; false when the input ended before its first byte. */
function readFull(fd: number, into: Uint8Array): boolean {
  let done = 0;
  while (done < into.length) {
    const read = readSync(fd, into, done, into.length - done, null);
    if (read === 0) {
      if (done === 0) return false;
      throw new Error(`the input ended after ${done} of ${into.length} bytes`);
    }
    done += read;
  }
  return true;
}
