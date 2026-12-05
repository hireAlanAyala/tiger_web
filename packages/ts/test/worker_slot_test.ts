// worker_slot.ts: a sidecar process runs the worker CALL of a slot
// that names it, and no other.
//
// The slot here is written the way the server writes one
// (worker_dispatch.zig, `dispatch`): the CALL, its length, its CRC,
// the owner. What the server does with the owner (name one process,
// take the name away when the run is over, name another when the
// first is gone) is tested in the simulation; this is the other half,
// what a process makes of it.
//
// Run: npx tsx packages/ts/test/worker_slot_test.ts

import { workerCallOwned, workerSlotAnswered } from "../src/worker_slot.ts";
import { crcFrame } from "../src/shm_layout.ts";
import { buildCallFrame, worker_slot_owner_offset } from "../src/protocol_generated.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

const frameMax = 4096;
const header = 64;
const decoder = new TextDecoder();

/** One slot, as the server leaves it after dispatching to `owner`. */
function slotWith(owner: bigint, requestId: bigint, name: string, args: Uint8Array): Buffer {
  const buf = Buffer.alloc(header + frameMax * 2);
  const frame = new Uint8Array(frameMax);
  const length = buildCallFrame(frame, requestId, name, args);
  buf.set(frame.subarray(0, length), header);
  buf.writeUInt32LE(length, 8);
  buf.writeUInt32LE(crcFrame(length, frame), 16);
  buf.writeBigUInt64LE(owner, worker_slot_owner_offset);
  buf.writeUInt32LE(1, 0); // server_seq
  return buf;
}

const mine = 0x1111_2222_3333_4444n;
const other = 0x5555_6666_7777_8888n;
const args = new Uint8Array([1, 2, 3, 4]);

// --- The CALL of a slot that names this process is its to run.
{
  const call = workerCallOwned(slotWith(mine, 77n, "charge_payment", args), 0, frameMax, mine);
  check("a slot that names this process gives its CALL", call !== null);
  check("with its request id", call?.requestId === 77n);
  check("its name", decoder.decode(call?.name) === "charge_payment");
  check("and its args", call !== null && Buffer.from(call.args).equals(Buffer.from(args)));
}

// --- One worker, one process: of two that look at a slot, exactly
// one runs it.
{
  const slot = slotWith(mine, 1n, "a", args);
  const runners = [mine, other].filter((id) => workerCallOwned(slot, 0, frameMax, id) !== null);
  check("of two processes, only the named one runs it",
    runners.length === 1 && runners[0] === mine);
}

// --- A slot that names nobody holds nothing to run: a worker that
// finished, or was given up, or a slot never used. This is what a
// process finds when it starts after the fact.
{
  const slot = slotWith(mine, 1n, "a", args);
  slot.writeBigUInt64LE(0n, worker_slot_owner_offset);
  check("a withdrawn CALL is not run", workerCallOwned(slot, 0, frameMax, mine) === null);
  check("an empty slot is not run",
    workerCallOwned(Buffer.alloc(header + frameMax * 2), 0, frameMax, mine) === null);
}

// --- What is not a whole CALL is not run, whoever it names.
{
  const torn = slotWith(mine, 1n, "a", args);
  torn[header + 12] ^= 0xff;
  check("a CALL that does not match its checksum is not run",
    workerCallOwned(torn, 0, frameMax, mine) === null);

  const unsummed = slotWith(mine, 1n, "a", args);
  unsummed.writeUInt32LE(0, 16);
  check("nor one with no checksum", workerCallOwned(unsummed, 0, frameMax, mine) === null);

  const long = slotWith(mine, 1n, "a", args);
  long.writeUInt32LE(frameMax + 1, 8);
  check("nor one longer than a frame", workerCallOwned(long, 0, frameMax, mine) === null);

  // The server's answer to a worker's query lies in the same place,
  // checksum and all. It is not a CALL.
  const answer = slotWith(mine, 1n, "a", args);
  const length = answer.readUInt32LE(8);
  answer[header] = 0x13;
  answer.writeUInt32LE(crcFrame(length, answer.subarray(header, header + length)), 16);
  check("a frame that is not a CALL is not run",
    workerCallOwned(answer, 0, frameMax, mine) === null);
}

// --- A process always has an id.
{
  let threw = false;
  try {
    workerCallOwned(slotWith(mine, 1n, "a", args), 0, frameMax, 0n);
  } catch {
    threw = true;
  }
  check("the id 0 is refused, not matched against empty slots", threw);
}

// --- An answer names the frame it answers, whatever was there before.
{
  // The process before this one was sent two frames in this slot and
  // answered one; then the server sent the CALL anew.
  const behind = slotWith(mine, 1n, "a", args);
  behind.writeUInt32LE(3, 0);
  behind.writeUInt32LE(1, 4);
  const owner = behind.readBigUInt64LE(worker_slot_owner_offset);
  check("the count answered is the server's", workerSlotAnswered(behind, 0) === 3);
  check("and is what the server now reads", behind.readUInt32LE(4) === 3);
  check("the server's own count is not touched", behind.readUInt32LE(0) === 3);
  check("nor the process the slot names",
    behind.readBigUInt64LE(worker_slot_owner_offset) === owner);
}

if (failed > 0) {
  console.error(`\n${failed} worker slot test(s) failed.`);
  process.exit(1);
}
console.log("\nAll worker slot tests passed.");
