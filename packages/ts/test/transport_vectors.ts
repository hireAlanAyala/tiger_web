// The hand-off's vectors (packages/vectors/transport_vectors.json, written
// by src/framework/shm_process.zig): each case's server steps played into
// a region of the test's own, for a process side to be run against and
// held to the words and outcomes the reference process ended with. The
// request poll (shm_poll_test.ts) and the worker slots (worker_slot_test.ts)
// each run the cases of their region.

import { readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { HandoffRegion } from "../src/protocol_generated.ts";

export interface Words {
  assignment: string; owner: string; cancel: string; reply: string; done: string; turn: string;
  request_len: number; request_crc: number; response_len: number; response_crc: number;
}
export interface Step {
  by: "server" | "process" | "fault";
  do: string;
  process?: string;
  outcome?: string;
  request_id?: string;
  request?: string;
  response?: string;
  query?: string;
  answer?: string;
  k?: number;
  query_id?: number;
  words: Words;
}
export interface Case { name: string; region: "requests" | "workers"; steps: Step[] }

const vectors = JSON.parse(readFileSync(
  new URL("../../vectors/transport_vectors.json", import.meta.url), "utf-8"));

export function transportCases(region: Case["region"]): Case[] {
  return (vectors.cases as Case[]).filter((c) => c.region === region);
}

/** The region's frame size: the server's, so that a length past it is. */
export const transportFrameMax: number = vectors.frame_max;

/** A region of one slot, as the server makes it, and a view of all of it. */
export interface Region { name: string; buf: Buffer }

const slotSize = HandoffRegion.blockSize + transportFrameMax * 2;

export function transportRegion(name: string, map: (path: string, size: number) => Buffer): Region {
  const bytes = Buffer.alloc(HandoffRegion.regionHeaderSize + slotSize);
  bytes.writeUInt16LE(1, 0);
  bytes.writeUInt32LE(transportFrameMax, 4);
  writeFileSync(`/dev/shm/${name}`, bytes);
  return { name, buf: map(`/${name}`, bytes.length) };
}

export function transportRegionEnd(region: Region): void {
  unlinkSync(`/dev/shm/${region.name}`);
}

const at = HandoffRegion.regionHeaderSize;

/** A server's or a fault's step: the server's words, the request area
 *  first where given, `assignment` last. */
export function serverApply(region: Region, step: Step): void {
  const w = step.words;
  if (step.request !== undefined) {
    region.buf.set(Buffer.from(step.request, "hex"), at + HandoffRegion.requestAreaOffset);
  }
  region.buf.writeUInt32LE(w.request_len, at + HandoffRegion.requestLen);
  region.buf.writeUInt32LE(w.request_crc, at + HandoffRegion.requestCrc);
  region.buf.writeBigUInt64LE(BigInt(w.owner), at + HandoffRegion.owner);
  region.buf.writeBigUInt64LE(BigInt(w.cancel), at + HandoffRegion.cancel);
  region.buf.writeBigUInt64LE(BigInt(w.reply), at + HandoffRegion.reply);
  region.buf.writeBigUInt64LE(BigInt(w.assignment), at + HandoffRegion.assignment);
}

/** Where the process's words differ from the step's, or "". */
export function processWordsDiffer(region: Region, step: Step): string {
  const got = {
    done: String(region.buf.readBigUInt64LE(at + HandoffRegion.done)),
    turn: String(region.buf.readBigUInt64LE(at + HandoffRegion.turn)),
    response_len: region.buf.readUInt32LE(at + HandoffRegion.responseLen),
    response_crc: region.buf.readUInt32LE(at + HandoffRegion.responseCrc),
  };
  const want = {
    done: step.words.done, turn: step.words.turn,
    response_len: step.words.response_len, response_crc: step.words.response_crc,
  };
  return JSON.stringify(got) === JSON.stringify(want) ?
    "" : `got ${JSON.stringify(got)}, the vector's ${JSON.stringify(want)}`;
}
