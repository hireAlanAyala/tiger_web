// What the native poll does with the request region, under rule H, the
// hand-off (native/shm_handoff.h; shm_layout.json, handoff_region).
//
// The test plays the server: it makes a region in /dev/shm as the server
// leaves it, writes CALLs, owners and assignment numbers into it, and
// looks at what the poll (native/shm.c, pollRequests) ran and stored:
// a CALL is run by the process its slot names, once; every assignment
// it takes is finished, last, with `done`; one given up, or unreadable,
// is finished with nothing and not run.
//
// Run: npx tsx packages/ts/test/shm_poll_test.ts (Linux: /dev/shm)

import { createRequire } from "node:module";
import { unlinkSync, writeFileSync } from "node:fs";
import { crcFrame } from "../src/shm_layout.ts";
import { buildCallFrame, HandoffRegion } from "../src/protocol_generated.ts";
import { answerChecked } from "../src/shm_client.ts";
import {
  processWordsDiffer, serverApply, transportCases, transportRegion, transportRegionEnd,
} from "./transport_vectors.ts";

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

// The smallest frame a region can have: one block.
const frameMax = HandoffRegion.blockSize;
const slotCount = 4;
const slotSize = HandoffRegion.blockSize + frameMax * 2;
const regionSize = HandoffRegion.regionHeaderSize + slotCount * slotSize;

const mine = 0x1111_2222_3333_4444n;
const other = 0x5555_6666_7777_8888n;

interface Region { name: string; server: Buffer; next: bigint }

let regions = 0;
/** A fresh region, as the server makes it, and the server's view of it. */
function regionMake(): Region {
  regions += 1;
  const name = `tiger-shm-poll-test-${process.pid}-${regions}`;
  const bytes = Buffer.alloc(regionSize);
  bytes.writeUInt16LE(slotCount, 0);
  bytes.writeUInt32LE(frameMax, 4);
  writeFileSync(`/dev/shm/${name}`, bytes);
  const server: Buffer = addon.mmapShm(`/${name}`, regionSize);
  return { name, server, next: HandoffRegion.assignmentFirst };
}

function regionEnd(region: Region): void {
  unlinkSync(`/dev/shm/${region.name}`);
}

function header(slot: number): number {
  return HandoffRegion.regionHeaderSize + slot * slotSize;
}

function word(region: Region, slot: number, offset: number): bigint {
  return region.server.readBigUInt64LE(header(slot) + offset);
}

function responseLen(region: Region, slot: number): number {
  return region.server.readUInt32LE(header(slot) + HandoffRegion.responseLen);
}

/** Publish a CALL in `slot` for `owner`, as the server does: the frame,
 *  its length and CRC, owner, then the assignment. Its number. */
function publish(region: Region, slot: number, owner: bigint, requestId: bigint): bigint {
  const at = header(slot);
  const request = region.server.subarray(at + HandoffRegion.requestAreaOffset, at + slotSize);
  const length = buildCallFrame(request, requestId, "handle_render", new Uint8Array([7]));
  region.server.writeUInt32LE(length, at + HandoffRegion.requestLen);
  region.server.writeUInt32LE(crcFrame(length, request), at + HandoffRegion.requestCrc);
  region.server.writeBigUInt64LE(owner, at + HandoffRegion.owner);
  const assignment = region.next;
  region.next += HandoffRegion.assignmentStep;
  region.server.writeBigUInt64LE(assignment, at + HandoffRegion.assignment);
  return assignment;
}

/** The server takes the slot back: `assignment = 0`. */
function reclaim(region: Region, slot: number): void {
  region.server.writeBigUInt64LE(0n, header(slot) + HandoffRegion.assignment);
}

function open(region: Region, processId: bigint): any {
  return addon.openRequests(`/${region.name}`, processId, HandoffRegion);
}

function resultOf(requestId: bigint): Uint8Array {
  const result = Buffer.alloc(10);
  result[0] = 0x11;
  result.writeBigUInt64BE(requestId, 1);
  return result;
}

/** One poll; the request ids it was called back for. */
function poll(client: any, answer: (requestId: bigint) => Uint8Array = resultOf): bigint[] {
  const ran: bigint[] = [];
  addon.pollRequests(client, (_slot: number, _func: number, requestId: bigint, _args: Buffer) => {
    ran.push(requestId);
    return answer(requestId);
  });
  return ran;
}

// --- A CALL is run by the process its slot names, and finished with done.
{
  const region = regionMake();
  const a0 = publish(region, 0, mine, 10n);
  const a1 = publish(region, 1, other, 11n);
  const a2 = publish(region, 2, mine, 12n);
  const clientMine = open(region, mine);
  const clientOther = open(region, other);
  check("the handle says the region's slots and frame",
    clientMine.slotCount === slotCount && clientMine.frameMax === frameMax);

  const ranMine = poll(clientMine);
  check("this process runs the CALLs that name it", ranMine.join() === "10,12", ranMine.join());
  check("and finishes each, done = g",
    word(region, 0, HandoffRegion.done) === a0 && word(region, 2, HandoffRegion.done) === a2);
  check("its answer's length is stored", responseLen(region, 0) === 10);
  check("another's slot is not finished", word(region, 1, HandoffRegion.done) === 0n);

  const ranOther = poll(clientOther);
  check("another process runs its own, and not these", ranOther.join() === "11", ranOther.join());
  check("and finishes it", word(region, 1, HandoffRegion.done) === a1);
  check("once", poll(clientMine).length === 0 && poll(clientOther).length === 0);

  // A process that starts later finds these assignments standing: none
  // names it.
  check("a process that starts later runs none of them", poll(open(region, 0x9999n)).length === 0);

  // Reclaimed and published again: a new number, run.
  reclaim(region, 0);
  check("a reclaimed slot (assignment 0) runs nothing", poll(clientMine).length === 0);
  publish(region, 0, mine, 13n);
  check("the next assignment is run", poll(clientMine).join() === "13");
  regionEnd(region);
}

// --- A process always has an id.
{
  const region = regionMake();
  let threw = false;
  try {
    open(region, 0n);
  } catch {
    threw = true;
  }
  check("the id 0 is refused", threw);
  regionEnd(region);
}

// --- A layout that is not the addon's is refused.
{
  const region = regionMake();
  let thrown = "";
  try {
    addon.openRequests(`/${region.name}`, mine, { ...HandoffRegion, done: 40 });
  } catch (e) {
    thrown = String((e as Error).message);
  }
  check("a generated layout other than the addon's is refused", thrown.includes("layout"), thrown);
  regionEnd(region);
}

// --- Given up before it ran: not run, finished with nothing.
{
  const region = regionMake();
  const client = open(region, mine);
  const assignment = publish(region, 0, mine, 20n);
  region.server.writeBigUInt64LE(assignment, header(0) + HandoffRegion.cancel);
  check("a CALL given up is not run", poll(client).length === 0);
  check("it is finished with nothing",
    word(region, 0, HandoffRegion.done) === assignment && responseLen(region, 0) === 0);
  regionEnd(region);
}

// --- An unreadable CALL: not run, finished with nothing.
{
  const region = regionMake();
  const client = open(region, mine);
  const assignment = publish(region, 0, mine, 21n);
  region.server.writeUInt32LE(0xdead_beef, header(0) + HandoffRegion.requestCrc);
  check("a CALL whose CRC does not match its copy is not run", poll(client).length === 0);
  check("it is finished with nothing", word(region, 0, HandoffRegion.done) === assignment);
  const past = publish(region, 1, mine, 22n);
  region.server.writeUInt32LE(frameMax + 1, header(1) + HandoffRegion.requestLen);
  check("nor one whose length is past the area",
    poll(client).length === 0 && word(region, 1, HandoffRegion.done) === past);
  regionEnd(region);
}

// --- The once-only guard: a request id run last on the slot is not run again.
{
  const region = regionMake();
  const client = open(region, mine);
  publish(region, 0, mine, 30n);
  check("run once", poll(client).join() === "30");
  reclaim(region, 0);
  const again = publish(region, 0, mine, 30n);
  check("the same request id, published again, is not run", poll(client).length === 0);
  check("and is finished with nothing", word(region, 0, HandoffRegion.done) === again);
  regionEnd(region);
}

// --- A result longer than the slot: nothing of it written, finished with nothing.
{
  const region = regionMake();
  const client = open(region, mine);
  const assignment = publish(region, 0, mine, 40n);
  let thrown = "";
  try {
    poll(client, () => new Uint8Array(frameMax + 1).fill(0x11));
  } catch (e) {
    thrown = String((e as Error).message);
  }
  check("the poll throws",
    thrown.includes(`a result of ${frameMax + 1} bytes for a slot of ${frameMax}`), thrown);
  check("the slot is finished with nothing",
    word(region, 0, HandoffRegion.done) === assignment && responseLen(region, 0) === 0);
  const answerArea = header(0) + HandoffRegion.requestAreaOffset + frameMax;
  check("the slot's answer area is untouched",
    region.server.subarray(answerArea, answerArea + frameMax).every((byte) => byte === 0));

  // A result that fills the slot exactly is written.
  const full = publish(region, 1, mine, 41n);
  poll(client, () => new Uint8Array(frameMax).fill(0x11));
  check("a result of the slot's size is written",
    responseLen(region, 1) === frameMax && word(region, 1, HandoffRegion.done) === full);
  regionEnd(region);
}

// --- A callback that throws: the slot is finished with nothing, the throw goes on.
{
  const region = regionMake();
  const client = open(region, mine);
  const assignment = publish(region, 0, mine, 50n);
  let thrown = "";
  try {
    poll(client, () => {
      throw new Error("handler threw");
    });
  } catch (e) {
    thrown = String((e as Error).message);
  }
  check("the throw reaches the poll's caller", thrown === "handler threw", thrown);
  check("the slot is finished with nothing", word(region, 0, HandoffRegion.done) === assignment);
  regionEnd(region);
}

// --- The args a handler is given are its own: not shared memory.
{
  const region = regionMake();
  const client = open(region, mine);
  publish(region, 0, mine, 60n);
  let kept: Buffer | null = null;
  addon.pollRequests(client, (_s: number, _f: number, requestId: bigint, args: Buffer) => {
    kept = args;
    return resultOf(requestId);
  });
  // The server writes the next CALL's bytes in the area.
  reclaim(region, 0);
  const at = header(0) + HandoffRegion.requestAreaOffset;
  region.server.fill(0xee, at, at + 64);
  check("what a handler kept of its args is unchanged",
    kept !== null && (kept as Buffer).length === 1 && (kept as Buffer)[0] === 7);
  regionEnd(region);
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

// --- The hand-off's vectors (transport_vectors.json): each request case's
// server steps played into a region, and this poll held to the words and
// outcomes of the reference process (src/framework/shm_process.zig). A
// run's answer is given from inside the poll's callback, with what the
// server did while it ran played first; a run whose process never
// finishes leaves the rest of its case to the server.
{
  console.log("the hand-off's vectors:");
  const cases = transportCases("requests");
  cases.forEach((c, n) => {
    const region = transportRegion(`tiger-shm-poll-vectors-${process.pid}-${n}`, addon.mmapShm);
    const clients = new Map<string, any>();
    const client = (id: string) => {
      if (!clients.has(id)) clients.set(id, addon.openRequests(`/${region.name}`, BigInt(id), HandoffRegion));
      return clients.get(id);
    };
    let ok = true;
    const expect = (condition: boolean, what: string) => {
      if (!condition && ok) check(`${c.name}: ${what}`, false);
      if (!condition) ok = false;
    };
    for (let i = 0; i < c.steps.length; i++) {
      const step = c.steps[i];
      if (step.by !== "process") {
        serverApply(region, step);
        continue;
      }
      expect(step.do === "take", `step ${i} is a take`);
      if (step.outcome !== "run") {
        const ran = poll(client(step.process!), () => {
          throw new Error("not to be run");
        });
        expect(ran.length === 0, `step ${i}: ${step.outcome}, not run`);
        expect(processWordsDiffer(region, step) === "", `step ${i}: ${processWordsDiffer(region, step)}`);
        continue;
      }
      const end = c.steps.findIndex((s, j) => j > i && s.by === "process" && s.process === step.process &&
        (s.do === "answer" || s.do === "finish_nothing"));
      if (end < 0) break;
      let ran: bigint[] = [];
      try {
        ran = poll(client(step.process!), (requestId) => {
          expect(processWordsDiffer(region, step) === "", `step ${i}: taken, nothing stored`);
          expect(String(requestId) === step.request_id, `step ${i}: run ${requestId}`);
          for (let j = i + 1; j < end; j++) serverApply(region, c.steps[j]);
          if (c.steps[end].do === "finish_nothing") throw new Error("finished with nothing");
          return new Uint8Array(Buffer.from(c.steps[end].response!, "hex"));
        });
      } catch (e) {
        expect(c.steps[end].do === "finish_nothing", `step ${i}: ${(e as Error).message}`);
        ran = [BigInt(step.request_id!)];
      }
      expect(ran.join() === step.request_id, `step ${i}: run once`);
      expect(processWordsDiffer(region, c.steps[end]) === "", `step ${end}: ${processWordsDiffer(region, c.steps[end])}`);
      i = end;
    }
    if (ok) check(c.name, true);
    transportRegionEnd(region);
  });
  check("every request case of the vectors", cases.length >= 9, String(cases.length));
}

if (failed > 0) {
  console.error(`\n${failed} request poll test(s) failed.`);
  process.exit(1);
}
console.log("\nAll request poll tests passed.");
