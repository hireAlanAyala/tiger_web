// Which worker CALLs are this process's to run.
//
// The server owns a worker's state; a sidecar process runs what it is
// given. A slot of the worker region names the process its CALL is for
// (the id that process gave in READY), and names none once the
// worker's run is over. So this is the whole rule:
//
//   run the CALL of a slot that names this process, and no other.
//
// What follows from it, without this process knowing anything else: a
// worker that finished is not run again by a process that starts
// later; a worker given to another process is not run here as well;
// and a worker whose process ended is run again only when the server
// says so, by naming a process in its slot anew.

import { crcFrame } from "./shm_layout.ts";
import { worker_slot_owner_offset } from "./protocol_generated.ts";

/** Slot header: the fields the worker poll reads, by offset. */
const REQUEST_LEN = 8;
const REQUEST_CRC = 16;
const SLOT_HEADER_SIZE = 64;

/** CALL: [tag:1][request_id:8 BE][name_len:2 BE][name][args]. */
const CALL_TAG = 0x10;
const CALL_HEADER = 1 + 8 + 2;

export interface WorkerCall {
  requestId: bigint;
  name: Uint8Array;
  args: Uint8Array;
}

/**
 * The CALL in the slot whose header begins at `slotHeader`, if it is
 * for the process `processId` and whole. Null otherwise: the slot
 * names another process or none, or what it holds is not a CALL the
 * server finished writing (a length that cannot be, a checksum that
 * does not match, a frame of another kind).
 */
export function workerCallOwned(
  buf: Buffer, slotHeader: number, frameMax: number, processId: bigint,
): WorkerCall | null {
  if (processId === 0n) throw new Error("workerCallOwned: a process id is never 0");
  const owner = buf.readBigUInt64LE(slotHeader + worker_slot_owner_offset);
  if (owner !== processId) return null;

  const length = buf.readUInt32LE(slotHeader + REQUEST_LEN);
  if (length < CALL_HEADER || length > frameMax) return null;
  const start = slotHeader + SLOT_HEADER_SIZE;
  const frame = buf.subarray(start, start + length);
  if (buf.readUInt32LE(slotHeader + REQUEST_CRC) !== crcFrame(length, frame)) return null;

  if (frame[0] !== CALL_TAG) return null;
  const nameLength = frame.readUInt16BE(9);
  if (CALL_HEADER + nameLength > length) return null;
  return {
    requestId: frame.readBigUInt64BE(1),
    name: frame.subarray(CALL_HEADER, CALL_HEADER + nameLength),
    args: frame.subarray(CALL_HEADER + nameLength),
  };
}

/** Slot header: the two counts, by offset. */
const SERVER_SEQ = 0;
const SIDECAR_SEQ = 4;

/**
 * Tell the server the slot's response area holds an answer to its last
 * frame: sidecar_seq becomes the server_seq of that frame, which is
 * returned. Written last, after the answer and its checksum.
 *
 * Not "one more than it was": a process that ended between a frame and
 * its answer leaves the two counts apart, and the process after it
 * would never catch up; the server would wait for an answer that was
 * already there.
 */
export function workerSlotAnswered(buf: Buffer, slotHeader: number): number {
  const serverSeq = buf.readUInt32LE(slotHeader + SERVER_SEQ);
  buf.writeUInt32LE(serverSeq, slotHeader + SIDECAR_SEQ);
  return serverSeq;
}
