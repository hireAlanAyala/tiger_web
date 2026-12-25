// The worker region, as a worker process holds its slots under rule H,
// the hand-off (packages/vectors/shm_layout.json, handoff_region).
//
// TypeScript reads and writes no word of the region: every step below is
// the native code's (native/shm_handoff.h, through shm.c), the same steps
// the request loop takes, so that TypeScript has one reader, in C. The
// server owns a worker's state; a worker process runs what it is given
// (worker_host.ts):
//
//   take       a CALL is this process's to run when its slot holds a new
//              assignment and names this process (`takeWorker`); the
//              process holds the slot from then until it finishes;
//   cancelled  the server stopped the run (`cancel = g`): it asks, and
//              takes nothing away, so the run's function is told and the
//              process finishes when it returns;
//   query      the run's k-th QUERY hands the turn to the server
//              (`turn = g + k`); the answer comes back with
//              `reply = g + k` (`reply`);
//   finish     the RESULT, or nothing, then `done = g`, the process's
//              last store for the run.
//
// The native code keeps what the process holds, per slot: the
// assignment, from the take to the finish, and whose turn it is in the
// run. A call on a run that has finished (or was never this process's),
// a QUERY handed over while another stands, or a look for an answer to
// a QUERY that does not stand, throws, and reaches nothing of the slot.
//
// What follows from it, without this process knowing anything else: a
// worker that finished is not run again by a process that starts later
// (its number is not new); a worker given to another process is not run
// here as well; and a run the server gave up on (its timeout passed) is
// told so by the one clock that decided it, the server's.

import { HandoffRegion, worker_processes_max } from "./protocol_generated.js";
import { shmAddon } from "./shm_client.js";

/** A CALL this process took: its slot and assignment name it in every
 *  call that follows. `name` and `args` are copies, never shared memory. */
export interface WorkerCall {
  slot: number;
  assignment: bigint;
  requestId: bigint;
  name: Uint8Array;
  args: Uint8Array;
}

/** What one look at a QUERY's answer finds. */
export type WorkerReply =
  | { kind: "waiting" }
  | { kind: "stopped" }
  | { kind: "broken" }
  /** The QUERY_RESULT, a copy: [tag][request_id][query_id][row set]. */
  | { kind: "answer"; frame: Uint8Array };

/** The worker region's slots, as this process holds them. */
export interface WorkerSlots {
  readonly slotCount: number;
  readonly frameMax: number;
  /** The first CALL that is this process's to run, or null. */
  take(): WorkerCall | null;
  cancelled(call: WorkerCall): boolean;
  /** Its k-th QUERY (k from 1) handed over: false when the run was
   *  stopped, and nothing was stored. Throws unless k is 1 with none
   *  handed over yet, or the last one's + 1 with its answer taken. */
  query(call: WorkerCall, k: number, query: Uint8Array): boolean;
  /** One look for the answer to the k-th QUERY, which stands. Throws
   *  when it does not (never handed over, or answered already). */
  reply(call: WorkerCall, k: number, queryId: number): WorkerReply;
  finish(call: WorkerCall, result: Uint8Array): void;
  finishNothing(call: WorkerCall): void;
  /** The slot still holds the call's assignment: the server has not
   *  taken it back since this process finished (`assignment` loaded as
   *  a take loads it, and nothing else of the slot). */
  held(call: WorkerCall): boolean;
}

/** Open the worker region `name` (with or without its leading "/") for
 *  the process `processId`: request areas mapped read-only, from a
 *  descriptor opened read-only. */
export function workerSlotsOpen(name: string, processId: bigint): WorkerSlots {
  if (processId === 0n) throw new Error("workerSlotsOpen: a process id is never 0");
  const addon = shmAddon();
  const path = name.startsWith("/") ? name : "/" + name;
  const handle: { slotCount: number; frameMax: number } =
    addon.openWorkers(path, processId, HandoffRegion, worker_processes_max);
  return {
    slotCount: handle.slotCount,
    frameMax: handle.frameMax,
    take: () => addon.takeWorker(handle),
    cancelled: (call) => addon.workerCancelled(handle, call.slot, call.assignment),
    query: (call, k, query) => addon.workerQuery(handle, call.slot, call.assignment, k, query),
    reply: (call, k, queryId) => {
      const found = addon.workerReply(handle, call.slot, call.assignment, k, call.requestId,
        queryId);
      if (found === undefined) return { kind: "waiting" };
      if (found === null) return { kind: "stopped" };
      if (found === false) return { kind: "broken" };
      return { kind: "answer", frame: found };
    },
    finish: (call, result) => addon.workerFinish(handle, call.slot, call.assignment, result),
    finishNothing: (call) => addon.workerFinishNothing(handle, call.slot, call.assignment),
    held: (call) => addon.workerHeld(handle, call.slot, call.assignment),
  };
}
