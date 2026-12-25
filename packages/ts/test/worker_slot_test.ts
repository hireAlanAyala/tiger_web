// worker_slot.ts: a worker process holds its slots under rule H, the
// hand-off, through the native code (native/shm_handoff.h via shm.c):
// it takes a CALL assigned to it and no other, hands the turn over with
// each QUERY and takes it back with the server's reply, sees a stop,
// and finishes with `done`, last.
//
// The test plays the server: it makes a region in /dev/shm as the server
// makes the worker region (worker_dispatch.zig) and stores its words as
// the server does. What the server does with them (publish, read on
// done, the turns, the stop) is tested in Zig; this is the process's
// half, the one TypeScript has, and it is the C's.
//
// Run: npx tsx packages/ts/test/worker_slot_test.ts (Linux: /dev/shm)

import { unlinkSync, writeFileSync } from "node:fs";
import { workerSlotsOpen, type WorkerCall, type WorkerSlots } from "../src/worker_slot.ts";
import {
  processWordsDiffer, serverApply, transportCases, transportRegion, transportRegionEnd,
} from "./transport_vectors.ts";
import { crcFrame } from "../src/shm_layout.ts";
import { shmAddon } from "../src/shm_client.ts";
import { buildCallFrame, HandoffRegion, worker_processes_max } from "../src/protocol_generated.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

const frameMax = HandoffRegion.blockSize;
const slotSize = HandoffRegion.blockSize + frameMax * 2;
const decoder = new TextDecoder();
const mine = 0x1111_2222_3333_4444n;
const other = 0x5555_6666_7777_8888n;

interface Region { name: string; buf: Buffer; next: bigint }
const made: string[] = [];

function regionMake(slotCount = 2): Region {
  const name = `tiger-worker-slot-test-${process.pid}-${made.length}`;
  const bytes = Buffer.alloc(HandoffRegion.regionHeaderSize + slotCount * slotSize);
  bytes.writeUInt16LE(slotCount, 0);
  bytes.writeUInt32LE(frameMax, 4);
  writeFileSync(`/dev/shm/${name}`, bytes);
  made.push(name);
  return { name, buf: shmAddon().mmapShm(`/${name}`, bytes.length), next: HandoffRegion.assignmentFirst };
}

const headerOf = (slot: number) => HandoffRegion.regionHeaderSize + slot * slotSize;
const word = (region: Region, slot: number, offset: number) =>
  region.buf.readBigUInt64LE(headerOf(slot) + offset);
const wordSet = (region: Region, slot: number, offset: number, value: bigint) =>
  region.buf.writeBigUInt64LE(value, headerOf(slot) + offset);
const responseLen = (region: Region, slot: number) =>
  region.buf.readUInt32LE(headerOf(slot) + HandoffRegion.responseLen);

function requestWrite(region: Region, slot: number, frame: Uint8Array): void {
  const header = headerOf(slot);
  region.buf.set(frame, header + HandoffRegion.requestAreaOffset);
  region.buf.writeUInt32LE(frame.length, header + HandoffRegion.requestLen);
  region.buf.writeUInt32LE(crcFrame(frame.length, frame), header + HandoffRegion.requestCrc);
}

/** The server's publish: the CALL, its length and CRC, owner, then
 *  assignment = g. Its number. */
function publish(region: Region, slot: number, owner: bigint, requestId: bigint, name: string): bigint {
  const frame = new Uint8Array(256);
  const length = buildCallFrame(frame, requestId, name, new Uint8Array([1, 2, 3, 4]));
  requestWrite(region, slot, frame.subarray(0, length));
  wordSet(region, slot, HandoffRegion.owner, owner);
  const g = region.next;
  region.next += HandoffRegion.assignmentStep;
  wordSet(region, slot, HandoffRegion.assignment, g);
  return g;
}

/** What `f` threw, or "" if it returned. */
function thrownBy(f: () => unknown): string {
  try {
    f();
  } catch (e: any) {
    return String(e?.message);
  }
  return "";
}

function queryResult(requestId: bigint, queryId: number, rows: number[]): Buffer {
  const frame = Buffer.alloc(11 + rows.length);
  frame[0] = 0x13;
  frame.writeBigUInt64BE(requestId, 1);
  frame.writeUInt16BE(queryId, 9);
  Buffer.from(rows).copy(frame, 11);
  return frame;
}

// --- A CALL assigned to this process is taken, once, as a copy.
{
  console.log("the take:");
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  check("the region's slots and area", slots.slotCount === 2 && slots.frameMax === frameMax);
  check("an empty slot gives nothing", slots.take() === null);
  const g = publish(region, 1, mine, 77n, "charge_payment");
  const call = slots.take();
  check("a slot assigned to this process gives its CALL", call !== null && call.slot === 1 &&
    call.assignment === g && call.requestId === 77n);
  check("its name and args, copies", call !== null &&
    decoder.decode(call.name) === "charge_payment" &&
    Buffer.from(call.args).equals(Buffer.from([1, 2, 3, 4])));
  check("taken once", slots.take() === null);
  check("nothing stored by the take", word(region, 1, HandoffRegion.done) === 0n);
  check("the slot held", call !== null && slots.held(call));
  // The copy is the process's: the server's bytes may change under it
  // (they do not, under the rule; a test may).
  region.buf.fill(0xAA, headerOf(1) + HandoffRegion.requestAreaOffset,
    headerOf(1) + HandoffRegion.requestAreaOffset + 32);
  check("the copy stays as taken", call !== null && decoder.decode(call.name) === "charge_payment");
}

// --- One run, one process: of two that look at a slot, the owner alone
// takes it.
{
  const region = regionMake();
  const a = workerSlotsOpen(region.name, mine);
  const b = workerSlotsOpen(region.name, other);
  publish(region, 0, other, 5n, "w");
  check("not this process's: not taken, not finished", a.take() === null &&
    word(region, 0, HandoffRegion.done) === 0n);
  check("the process it names takes it", b.take()?.requestId === 5n);
}

// --- Finished as taken, with nothing: a CALL that was cancelled, or that
// is not whole.
{
  console.log("finished at the take:");
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const g0 = publish(region, 0, mine, 10n, "w");
  wordSet(region, 0, HandoffRegion.cancel, g0);
  check("cancelled before it was taken: not given, finished with nothing",
    slots.take() === null && word(region, 0, HandoffRegion.done) === g0 &&
    responseLen(region, 0) === 0);
  wordSet(region, 0, HandoffRegion.assignment, 0n);
  for (const [what, spoil] of [
    ["a CRC that does not match", (r: Region) =>
      r.buf.writeUInt32LE(0xdeadbeef, headerOf(0) + HandoffRegion.requestCrc)],
    ["a length past the area", (r: Region) =>
      r.buf.writeUInt32LE(frameMax + 1, headerOf(0) + HandoffRegion.requestLen)],
    ["not a CALL", (r: Region) => requestWrite(r, 0, queryResult(11n, 0, []))],
  ] as Array<[string, (r: Region) => void]>) {
    wordSet(region, 0, HandoffRegion.assignment, 0n);
    publish(region, 0, mine, 11n + BigInt(made.length), "w");
    wordSet(region, 0, HandoffRegion.assignment, 0n);
    spoil(region);
    const g = region.next;
    region.next += HandoffRegion.assignmentStep;
    wordSet(region, 0, HandoffRegion.assignment, g);
    check(`${what}: not given, finished with nothing`, slots.take() === null &&
      word(region, 0, HandoffRegion.done) === g && responseLen(region, 0) === 0);
  }
}

// --- A run's turns: the QUERY hands over, the reply hands back.
{
  console.log("a run's queries:");
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const g = publish(region, 0, mine, 20n, "w");
  const call = slots.take() as WorkerCall;
  const query = Buffer.from([0x12, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 1, 0x41, 0, 0]);
  check("no reply looked for before a QUERY stands",
    thrownBy(() => slots.reply(call, 1, 0)).includes("stands unanswered"));
  check("the first QUERY stands", slots.query(call, 1, query));
  check("turn = g + 1", word(region, 0, HandoffRegion.turn) === g + 1n);
  const at = headerOf(0) + HandoffRegion.requestAreaOffset + frameMax;
  check("in the answer area, with its length and CRC", responseLen(region, 0) === query.length &&
    region.buf.subarray(at, at + query.length).equals(query) &&
    region.buf.readUInt32LE(headerOf(0) + HandoffRegion.responseCrc) ===
      crcFrame(query.length, query));
  check("still waiting", slots.reply(call, 1, 0).kind === "waiting");
  // The server's turn: its QUERY_RESULT, then reply = g + 1.
  requestWrite(region, 0, queryResult(20n, 0, [9, 8]));
  wordSet(region, 0, HandoffRegion.reply, g + 1n);
  const reply = slots.reply(call, 1, 0);
  check("the answer: a copy of the QUERY_RESULT", reply.kind === "answer" &&
    Buffer.from(reply.frame).equals(queryResult(20n, 0, [9, 8])));
  check("an answer is taken once",
    thrownBy(() => slots.reply(call, 1, 0)).includes("stands unanswered"));
  // The second: its own exchange, g + 2.
  check("the second QUERY stands at g + 2", slots.query(call, 2, query) &&
    word(region, 0, HandoffRegion.turn) === g + 2n);
  check("a reply of the first is not the second's", slots.reply(call, 2, 1).kind === "waiting");
  // The stop, with an answer standing: cancel is looked at first.
  requestWrite(region, 0, queryResult(20n, 1, []));
  wordSet(region, 0, HandoffRegion.reply, g + 2n);
  check("not cancelled", !slots.cancelled(call));
  wordSet(region, 0, HandoffRegion.cancel, g);
  check("cancelled", slots.cancelled(call));
  check("a stop and an answer both standing: stopped", slots.reply(call, 2, 1).kind === "stopped");
  const turn = word(region, 0, HandoffRegion.turn);
  check("no QUERY after one whose answer was not taken, nothing stored",
    thrownBy(() => slots.query(call, 3, query)).includes("not this run's to hand over") &&
    word(region, 0, HandoffRegion.turn) === turn);
  slots.finishNothing(call);
  check("finished with nothing: done = g, no bytes", word(region, 0, HandoffRegion.done) === g &&
    responseLen(region, 0) === 0);
  check("held until the server takes it back", slots.held(call));
  wordSet(region, 0, HandoffRegion.assignment, 0n);
  check("then not", !slots.held(call));
}

// --- A stop with no QUERY standing: the next is refused, nothing stored.
{
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const g = publish(region, 0, mine, 25n, "w");
  const call = slots.take() as WorkerCall;
  const query = Buffer.from([0x12, 0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 0, 1, 0x41, 0, 0]);
  check("a stop, and no QUERY stands: the first refused, nothing stored", (() => {
    wordSet(region, 0, HandoffRegion.cancel, g);
    return !slots.query(call, 1, query) && word(region, 0, HandoffRegion.turn) === 0n;
  })());
  slots.finishNothing(call);
}

// --- A QUERY_RESULT that is not the query's: broken, and the turn the
// process's again. Each in a run of its own: an answer is taken once.
{
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const query = Buffer.from([0x12, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 1, 0x41, 0, 0]);
  let requestId = 60n;
  for (const [what, frame, spoil] of [
    ["another query's id", queryResult(20n, 7, []), () => {}],
    ["another request's id", queryResult(21n, 0, []), () => {}],
    ["another tag", Buffer.from([0x11, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0]), () => {}],
    ["a CRC that does not match", queryResult(20n, 0, []), () =>
      region.buf.writeUInt32LE(0, headerOf(0) + HandoffRegion.requestCrc)],
  ] as Array<[string, Buffer, () => void]>) {
    wordSet(region, 0, HandoffRegion.assignment, 0n);
    requestId += 1n;
    const g = publish(region, 0, mine, requestId, "w");
    const call = slots.take() as WorkerCall;
    query.writeBigUInt64BE(call.requestId, 1);
    slots.query(call, 1, query);
    frame.writeBigUInt64BE(what === "another request's id" ? call.requestId + 1n : call.requestId,
      1);
    requestWrite(region, 0, frame);
    spoil();
    wordSet(region, 0, HandoffRegion.reply, g + 1n);
    check(`${what}: broken`, slots.reply(call, 1, 0).kind === "broken");
    check(`${what}: the turn the process's again`, slots.query(call, 2, query) &&
      word(region, 0, HandoffRegion.turn) === g + 2n);
    wordSet(region, 0, HandoffRegion.cancel, g);
    slots.finishNothing(call);
  }
}

// --- One QUERY stands at a time, each the next: k out of order is
// refused, and nothing is stored (rule H: the answer area is the
// server's from `turn = g + k` to `reply = g + k`).
{
  console.log("a QUERY out of turn:");
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const g = publish(region, 0, mine, 40n, "w");
  const call = slots.take() as WorkerCall;
  const query = Buffer.from([0x12, 0, 0, 0, 0, 0, 0, 0, 40, 0, 0, 0, 1, 0x41, 0, 0]);
  const other = Buffer.from([0x12, 0, 0, 0, 0, 0, 0, 0, 40, 0, 1, 0, 1, 0x42, 0, 0]);
  const at = headerOf(0) + HandoffRegion.requestAreaOffset + frameMax;
  const unchanged = (turn: bigint, bytes: Buffer) => word(region, 0, HandoffRegion.turn) === turn &&
    region.buf.subarray(at, at + bytes.length).equals(bytes);
  check("the second before the first: refused",
    thrownBy(() => slots.query(call, 2, other)).includes("not this run's to hand over") &&
    word(region, 0, HandoffRegion.turn) === 0n && responseLen(region, 0) === 0);
  check("the first stands", slots.query(call, 1, query));
  check("the first again, while it stands: refused, nothing stored",
    thrownBy(() => slots.query(call, 1, other)).includes("not this run's") &&
    unchanged(g + 1n, query));
  check("the second while the first stands: refused, nothing stored",
    thrownBy(() => slots.query(call, 2, other)).includes("its reply not taken") &&
    unchanged(g + 1n, query));
  // Answered by the server, and the answer not yet taken: still the
  // first's turn.
  requestWrite(region, 0, queryResult(40n, 0, []));
  wordSet(region, 0, HandoffRegion.reply, g + 1n);
  check("the second, the first answered and its answer not taken: refused",
    thrownBy(() => slots.query(call, 2, other)).includes("its reply not taken") &&
    unchanged(g + 1n, query));
  check("a look for the second's answer while the first stands: refused",
    thrownBy(() => slots.reply(call, 2, 1)).includes("stands unanswered"));
  check("the first's answer taken", slots.reply(call, 1, 0).kind === "answer");
  check("one skipped: refused", thrownBy(() => slots.query(call, 3, other)).includes("not this run's") &&
    unchanged(g + 1n, query));
  check("the second, next: stands", slots.query(call, 2, other) && unchanged(g + 2n, other));
  // The answer area is the server's until the reply: no RESULT, and no
  // finish with nothing, while a QUERY stands and the run goes on.
  const result = Buffer.from([0x11, 0, 0, 0, 0, 0, 0, 0, 40, 0, 0, 0]);
  check("a finish while a QUERY stands: refused, nothing stored",
    thrownBy(() => slots.finish(call, result)).includes("stands unanswered") &&
    unchanged(g + 2n, other) && word(region, 0, HandoffRegion.done) === 0n);
  check("a finish with nothing while a QUERY stands: refused, nothing stored",
    thrownBy(() => slots.finishNothing(call)).includes("stands unanswered") &&
    unchanged(g + 2n, other) && word(region, 0, HandoffRegion.done) === 0n);
  // Once stopped, the server reads only `done`: the finish goes.
  wordSet(region, 0, HandoffRegion.cancel, g);
  slots.finishNothing(call);
  check("stopped, a QUERY standing: finished with nothing",
    word(region, 0, HandoffRegion.done) === g && responseLen(region, 0) === 0);
}

// --- After `done`, the run reaches nothing of its slot: each call
// throws, and nothing is stored or loaded but by `held`.
{
  console.log("after the finish:");
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const g = publish(region, 0, mine, 50n, "w");
  const call = slots.take() as WorkerCall;
  const query = Buffer.from([0x12, 0, 0, 0, 0, 0, 0, 0, 50, 0, 0, 0, 1, 0x41, 0, 0]);
  check("a QUERY stands", slots.query(call, 1, query));
  requestWrite(region, 0, queryResult(50n, 0, [7]));
  wordSet(region, 0, HandoffRegion.reply, g + 1n);
  check("its answer taken", slots.reply(call, 1, 0).kind === "answer");
  const result = Buffer.from([0x11, 0, 0, 0, 0, 0, 0, 0, 50, 0, 0, 0]);
  slots.finish(call, result);
  check("done = g", word(region, 0, HandoffRegion.done) === g);
  const after = (): string => [
    word(region, 0, HandoffRegion.turn), word(region, 0, HandoffRegion.done), responseLen(region, 0),
  ].join(",");
  const before = after();
  const refused = (what: string, f: () => unknown) =>
    check(`${what} after done: refused, nothing stored`,
      thrownBy(f).includes("is not held under assignment") && after() === before);
  refused("a reply", () => slots.reply(call, 1, 0));
  refused("the next QUERY", () => slots.query(call, 2, query));
  refused("a look at cancel", () => slots.cancelled(call));
  refused("a second finish", () => slots.finish(call, Buffer.from([0x11, 0xff])));
  refused("a finish with nothing", () => slots.finishNothing(call));
  check("the RESULT stays as finished", region.buf.subarray(
    headerOf(0) + HandoffRegion.requestAreaOffset + frameMax,
    headerOf(0) + HandoffRegion.requestAreaOffset + frameMax + result.length).equals(result));
  check("held, as the server has not taken it back", slots.held(call));
  // Reclaimed, and given to another process: the old call still reaches
  // nothing, though the request area holds a frame.
  wordSet(region, 0, HandoffRegion.assignment, 0n);
  const g2 = publish(region, 0, other, 51n, "w");
  requestWrite(region, 0, queryResult(50n, 0, [7]));
  wordSet(region, 0, HandoffRegion.reply, g + 1n);
  refused("a reply, the slot another's", () => slots.reply(call, 1, 0));
  check("the slot another's: not held", !slots.held(call) &&
    word(region, 0, HandoffRegion.assignment) === g2);
}

// --- The finish: the RESULT, its length and CRC, then done = g.
{
  console.log("the finish:");
  const region = regionMake();
  const slots = workerSlotsOpen(region.name, mine);
  const g = publish(region, 1, mine, 30n, "w");
  const call = slots.take() as WorkerCall;
  const result = Buffer.from([0x11, 0, 0, 0, 0, 0, 0, 0, 30, 0, 0, 0]);
  slots.finish(call, result);
  const at = headerOf(1) + HandoffRegion.requestAreaOffset + frameMax;
  check("done = g, after the RESULT and its CRC", word(region, 1, HandoffRegion.done) === g &&
    responseLen(region, 1) === result.length &&
    region.buf.subarray(at, at + result.length).equals(result) &&
    region.buf.readUInt32LE(headerOf(1) + HandoffRegion.responseCrc) ===
      crcFrame(result.length, result));
  // A RESULT past the area is not written: finished with nothing, and
  // the call throws.
  wordSet(region, 1, HandoffRegion.assignment, 0n);
  const g2 = publish(region, 1, mine, 31n, "w");
  const call2 = slots.take() as WorkerCall;
  let thrown = "";
  try {
    slots.finish(call2, new Uint8Array(frameMax + 1));
  } catch (e: any) {
    thrown = String(e?.message);
  }
  check("a RESULT past the area: finished with nothing, and thrown",
    thrown.includes("finished with nothing") && word(region, 1, HandoffRegion.done) === g2 &&
    responseLen(region, 1) === 0, thrown);
}

// --- What the native code refuses at the open.
{
  console.log("the open:");
  const region = regionMake(worker_processes_max + 1);
  let thrown = "";
  try {
    workerSlotsOpen(region.name, mine);
  } catch (e: any) {
    thrown = String(e?.message);
  }
  check("more slots than a worker region has", thrown.includes("invalid slot_count"), thrown);
  const fine = regionMake();
  thrown = "";
  try {
    shmAddon().openWorkers(`/${fine.name}`, mine, { ...HandoffRegion, turn: 48 },
      worker_processes_max);
  } catch (e: any) {
    thrown = String(e?.message);
  }
  check("a layout that is not the addon's", thrown.includes("rebuild the native addon"), thrown);
  thrown = "";
  try {
    workerSlotsOpen(fine.name, 0n);
  } catch (e: any) {
    thrown = String(e?.message);
  }
  check("the id 0", thrown.includes("a process id is never 0"), thrown);
}

// --- The hand-off's vectors (transport_vectors.json): each worker case's
// server steps played into a region, and these slots held to the words
// and outcomes of the reference process (src/framework/shm_process.zig).
{
  console.log("the hand-off's vectors:");
  const cases = transportCases("workers");
  cases.forEach((c, n) => {
    const region = transportRegion(`tiger-worker-slot-vectors-${process.pid}-${n}`,
      (path, size) => shmAddon().mmapShm(path, size));
    const slots = new Map<string, WorkerSlots>();
    const slotsOf = (id: string) => {
      if (!slots.has(id)) slots.set(id, workerSlotsOpen(region.name, BigInt(id)));
      return slots.get(id)!;
    };
    let call: WorkerCall | null = null;
    let ok = true;
    for (const [i, step] of c.steps.entries()) {
      if (step.by !== "process") {
        serverApply(region, step);
        continue;
      }
      const worker = slotsOf(step.process!);
      let outcome = "";
      switch (step.do) {
        case "take": {
          // Nothing to run, whatever the reason (the words tell them apart).
          const taken = worker.take();
          if (taken !== null) call = taken;
          if (taken === null) outcome = step.outcome === "run" ? "nothing" : step.outcome!;
          else outcome = String(taken.requestId) === step.request_id ? "run" : "another";
          break;
        }
        case "query":
          outcome = worker.query(call!, step.k!, Buffer.from(step.query!, "hex")) ? "stood" : "stopped";
          break;
        case "reply": {
          const reply = worker.reply(call!, step.k!, step.query_id!);
          outcome = reply.kind === "answer" && Buffer.from(reply.frame).toString("hex") !== step.answer ?
            "another answer" : reply.kind;
          break;
        }
        case "answer":
          worker.finish(call!, Buffer.from(step.response!, "hex"));
          break;
        case "finish_nothing":
          worker.finishNothing(call!);
          break;
      }
      const words = processWordsDiffer(region, step);
      if ((step.outcome !== undefined && outcome !== step.outcome) || words !== "") {
        check(`${c.name}: step ${i} (${step.do})`, false, `${outcome}, the vector's ${step.outcome}; ${words}`);
        ok = false;
        break;
      }
    }
    if (ok) check(c.name, true);
    transportRegionEnd(region);
  });
  check("every worker case of the vectors", cases.length >= 6, String(cases.length));
}

for (const name of made) unlinkSync(`/dev/shm/${name}`);

if (failed > 0) {
  console.error(`\n${failed} worker slot test(s) failed.`);
  process.exit(1);
}
console.log("\nAll worker slot tests passed.");
