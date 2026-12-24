// Which request CALLs the native poll hands to this process.
//
// The poll (native/shm.c, pollDispatch) is given a region the test
// builds by hand, as the server would have left it, and the test
// counts what it calls back for. The rule is worker_slot.ts's, for the
// request region: run the CALL of a slot that names this process, and
// no other.
//
// Run: npx tsx packages/ts/test/shm_poll_test.ts

import { createRequire } from "node:module";
import { crcFrame, HEADER_OFFSETS, REGION_OFFSETS, sequenceNext } from "../src/shm_layout.ts";
import { buildCallFrame } from "../src/protocol_generated.ts";
import { answerChecked } from "../src/shm_client.ts";

const require_ = createRequire(import.meta.url);
const arch = ({ arm64: "aarch64", x64: "x86_64" } as Record<string, string>)[process.arch];
const platform = ({ linux: "linux", darwin: "macos" } as Record<string, string>)[process.platform];
const addon = require_(`../native/dist/${arch}-${platform}/shm.node`);

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed++;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

const frameMax = 1024;
const slotCount = 4;
const slotPair = HEADER_OFFSETS.SLOT_HEADER_SIZE + frameMax * 2;
const regionSize = REGION_OFFSETS.REGION_HEADER_SIZE + slotCount * slotPair;

const mine = 0x1111_2222_3333_4444n;
const other = 0x5555_6666_7777_8888n;

function slotHeader(slot: number): number {
  return REGION_OFFSETS.REGION_HEADER_SIZE + slot * slotPair;
}

/** Write a CALL into `slot` as the server does, for the process `owner`. */
function callWrite(region: Buffer, slot: number, owner: bigint, requestId: bigint): void {
  const header = slotHeader(slot);
  const request = region.subarray(header + HEADER_OFFSETS.SLOT_HEADER_SIZE);
  const length = buildCallFrame(request, requestId, "handle_render", new Uint8Array([7]));
  region.writeUInt32LE(length, header + HEADER_OFFSETS.REQUEST_LEN);
  region.writeUInt32LE(crcFrame(length, request), header + HEADER_OFFSETS.REQUEST_CRC);
  region[header + HEADER_OFFSETS.SLOT_STATE] = 1;
  region.writeBigUInt64LE(owner, header + HEADER_OFFSETS.OWNER);
  const seq = region.readUInt32LE(header + HEADER_OFFSETS.SERVER_SEQ);
  region.writeUInt32LE(sequenceNext(seq), header + HEADER_OFFSETS.SERVER_SEQ);
}

/** One poll as the process `processId`; the request ids it was called back for. */
function poll(region: Buffer, lastSeqs: Uint32Array, processId: bigint): bigint[] {
  const ran: bigint[] = [];
  const result = new Uint8Array([0x11, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
  addon.pollDispatch(
    region, slotCount, slotPair, REGION_OFFSETS.REGION_HEADER_SIZE, frameMax, lastSeqs,
    (_slot: number, _func: number, requestId: bigint, _args: Buffer) => {
      ran.push(requestId);
      return result;
    },
    processId,
  );
  return ran;
}

// --- A CALL is run by the process its slot names.
{
  const region = Buffer.alloc(regionSize);
  callWrite(region, 0, mine, 10n);
  callWrite(region, 1, other, 11n);
  callWrite(region, 2, mine, 12n);
  // Slot 3: a CALL the server is done with. It names no process.
  callWrite(region, 3, 0n, 13n);

  const ranMine = poll(region, new Uint32Array(slotCount), mine);
  check("this process runs the CALLs that name it", ranMine.join() === "10,12", ranMine.join());

  const ranOther = poll(region, new Uint32Array(slotCount), other);
  check("another process runs its own, and not these", ranOther.join() === "11", ranOther.join());

  // A process that starts later has seen nothing: every slot is new
  // to it, and none names it.
  const ranLater = poll(region, new Uint32Array(slotCount), 0x9999n);
  check("a process that starts later runs none of them", ranLater.length === 0, ranLater.join());
}

// --- A process that is not named does not answer either.
{
  const region = Buffer.alloc(regionSize);
  callWrite(region, 0, other, 20n);
  poll(region, new Uint32Array(slotCount), mine);
  const header = slotHeader(0);
  check("the slot's answer count is not touched",
    region.readUInt32LE(header + HEADER_OFFSETS.SIDECAR_SEQ) === 0);
  check("nor its state", region[header + HEADER_OFFSETS.SLOT_STATE] === 1);
  check("nor the process it names",
    region.readBigUInt64LE(header + HEADER_OFFSETS.OWNER) === other);
}

// --- A process always has an id.
{
  let threw = false;
  try {
    poll(Buffer.alloc(regionSize), new Uint32Array(slotCount), 0n);
  } catch {
    threw = true;
  }
  check("the id 0 is refused, not matched against empty slots", threw);
}

// --- A result longer than the slot is refused, and nothing of it written.
{
  const region = Buffer.alloc(regionSize);
  callWrite(region, 0, mine, 30n);
  const header = slotHeader(0);
  let thrown = "";
  try {
    addon.pollDispatch(
      region, slotCount, slotPair, REGION_OFFSETS.REGION_HEADER_SIZE, frameMax,
      new Uint32Array(slotCount), () => new Uint8Array(frameMax + 1).fill(0x11), mine,
    );
  } catch (e) {
    thrown = String((e as Error).message);
  }
  check("the poll throws", thrown.includes(`a result of ${frameMax + 1} bytes for a slot of ${frameMax}`),
    thrown);
  check("no length is published", region.readUInt32LE(header + HEADER_OFFSETS.RESPONSE_LEN) === 0);
  check("nor a checksum", region.readUInt32LE(header + HEADER_OFFSETS.RESPONSE_CRC) === 0);
  check("nor an answer", region.readUInt32LE(header + HEADER_OFFSETS.SIDECAR_SEQ) === 0);
  check("the slot's response area is untouched",
    region.subarray(header + HEADER_OFFSETS.SLOT_HEADER_SIZE + frameMax, header + slotPair)
      .every((byte) => byte === 0));

  // A result that fills the slot exactly is written.
  const full = Buffer.alloc(regionSize);
  callWrite(full, 0, mine, 31n);
  addon.pollDispatch(
    full, slotCount, slotPair, REGION_OFFSETS.REGION_HEADER_SIZE, frameMax,
    new Uint32Array(slotCount), () => new Uint8Array(frameMax).fill(0x11), mine,
  );
  check("a result of the slot's size is written",
    full.readUInt32LE(header + HEADER_OFFSETS.RESPONSE_LEN) === frameMax &&
      full.readUInt32LE(header + HEADER_OFFSETS.SIDECAR_SEQ) === 1);
}

// --- The sequence numbers wrap past 2^32 - 1 to 1, and the poll follows.
{
  const most = 0xffff_ffff;
  const region = Buffer.alloc(regionSize);
  const header = slotHeader(0);
  // The slot has carried 2^32 - 1 CALLs, this process took the last,
  // and its answers' count is at the most too.
  region.writeUInt32LE(most - 1, header + HEADER_OFFSETS.SERVER_SEQ);
  callWrite(region, 0, mine, 40n);
  region.writeUInt32LE(most, header + HEADER_OFFSETS.SIDECAR_SEQ);
  const lastSeqs = new Uint32Array(slotCount);
  lastSeqs[0] = most;
  check("the CALL it took is not run again", poll(region, lastSeqs, mine).length === 0);

  callWrite(region, 0, mine, 41n);
  check("the next CALL's number wraps to 1, skipping 0",
    region.readUInt32LE(header + HEADER_OFFSETS.SERVER_SEQ) === 1);
  const ran = poll(region, lastSeqs, mine);
  check("and it is run", ran.join() === "41", ran.join());
  check("its answer's count wraps to 1, skipping 0",
    region.readUInt32LE(header + HEADER_OFFSETS.SIDECAR_SEQ) === 1);
  check("once", poll(region, lastSeqs, mine).length === 0);
}

// --- A slot never written has the number 0, and nothing to run.
{
  const region = Buffer.alloc(regionSize);
  const header = slotHeader(0);
  region.writeBigUInt64LE(mine, header + HEADER_OFFSETS.OWNER);
  check("a slot at 0 is not run", poll(region, new Uint32Array(slotCount), mine).length === 0);
}

// --- The sidecar's side: it never hands the poll such a result.
{
  let thrown = "";
  try {
    answerChecked(new Uint8Array(frameMax + 1), frameMax);
  } catch (e) {
    thrown = String((e as Error).message);
  }
  check("an answer longer than the slot is thrown before the poll sees it",
    thrown.includes(`an answer of ${frameMax + 1} bytes for a slot of ${frameMax}`), thrown);
  const fits = new Uint8Array(frameMax);
  check("an answer of the slot's size is passed on", answerChecked(fits, frameMax) === fits);
}

if (failed > 0) {
  console.error(`\n${failed} request poll test(s) failed.`);
  process.exit(1);
}
console.log("\nAll request poll tests passed.");
