// Shared memory sidecar client — reads CALL frames from shared memory,
// writes RESULT frames back. All SHM I/O, CRC, frame parsing, and
// response writing happens in C (pollRequests, rule H). JS only runs handlers.

import { createRequire } from "node:module";
import { RequestRegion } from "./protocol_generated.js";

// Native addon must use require — Node.js doesn't support import for .node files.
// Platform detection follows TigerBeetle's index.ts pattern:
// The tiger-web CLI extracts to native/shm.node (flat path), npm distribution
// uses native/dist/{arch}-{os}/shm.node (platform subdirectory).
//
// Loaded at the first use, not at import: a module that imports this
// one for a constant, or a test of the worker host on a region in
// memory, needs no native code. One loader for the package: the
// request loop's and the worker host's (worker_host.ts).
const require_ = createRequire(import.meta.url);
let shmAddonLoaded: any = null;
export function shmAddon(): any {
  shmAddonLoaded ??= (() => {
    try {
      // The CLI extracts the correct platform binary to this flat path.
      return require_("../native/shm.node");
    } catch {
      // npm distribution: platform-specific subdirectory.
      const archMap: Record<string, string> = { "arm64": "aarch64", "x64": "x86_64" };
      const platformMap: Record<string, string> = { "linux": "linux", "darwin": "macos" };
      const arch = archMap[process.arch];
      const platform = platformMap[process.platform];
      if (!arch || !platform) {
        throw new Error(`Unsupported platform: ${process.arch}-${process.platform}`);
      }
      return require_(`../native/dist/${arch}-${platform}/shm.node`);
    }
  })();
  return shmAddonLoaded;
}

/** How long without work before a poll loop backs off to a 1 ms timer.
 * Shared by the request loop (here) and the worker host (worker_host.ts). */
export const idle_after_ms = 10;

/**
 * An answer, checked before the native poll writes it to a slot of
 * `slotDataSize` bytes. The sidecar builds every answer in a buffer of
 * the slot's size, so a longer one is a bug of this SDK: thrown, and
 * the poll stops with it (the native poll would refuse it too, write
 * nothing of it, and finish the slot with nothing).
 */
export function answerChecked(answer: Uint8Array, slotDataSize: number): Uint8Array {
  if (answer.length > slotDataSize) {
    throw new Error(
      `[shm] an answer of ${answer.length} bytes for a slot of ${slotDataSize}: not written`);
  }
  return answer;
}

/**
 * The request region, as this process holds it under rule H, the
 * hand-off (packages/vectors/shm_layout.json, request_region): the
 * native addon maps it, request areas read-only from a read-only
 * descriptor, and polls it (native/shm_handoff.h). JS only runs the
 * handler; what it is given is a copy, never shared memory.
 */
export class ShmClient {
  private readonly handle: { slotCount: number; frameMax: number; size: number };
  /** The bytes a slot holds for a CALL, and for its answer. */
  readonly slotDataSize: number;
  readonly slotCount: number;
  /** The native poll, loaded when the first client is made. */
  private readonly addon: any = shmAddon();
  // Handler receives pre-parsed fields: (slotIndex, funcIndex, requestId, argsBuffer)
  // funcIndex: 0=route, 1=prefetch, 2=handle, 3=render, 4=handle_render
  // Must return Uint8Array with the RESULT frame payload.
  private onDispatch: ((slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer) => Uint8Array) | null = null;

  private constructor(shmName: string, processId: bigint) {
    if (processId === 0n) throw new Error("ShmClient: a process id is never 0");
    const shmPath = shmName.startsWith("/") ? shmName : "/" + shmName;
    this.handle = this.addon.openRequests(shmPath, processId, RequestRegion);
    this.slotCount = this.handle.slotCount;
    this.slotDataSize = this.handle.frameMax;
    console.log(`[shm] mapped ${shmName}: ${this.handle.size} bytes, ${this.slotCount} slots`);
  }

  /// Open the request region: the server wrote slot_count and frame_max
  /// in its header at init, and the native addon reads and checks them
  /// (slot_count 1 to 32, frame_max a multiple of the block).
  static open(shmName: string, processId: bigint): ShmClient {
    return new ShmClient(shmName, processId);
  }

  setDispatchHandler(handler: (slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer) => Uint8Array) {
    const slotDataSize = this.slotDataSize;
    this.onDispatch = (slotIndex, funcIndex, requestId, args) =>
      answerChecked(handler(slotIndex, funcIndex, requestId, args), slotDataSize);
  }

  // Native poll+dispatch+respond — all in C. JS only runs the handler.
  poll(): number {
    if (!this.onDispatch) return 0;
    return this.addon.pollRequests(this.handle, this.onDispatch);
  }

  startPolling(): void {
    // Adaptive polling: poll aggressively (setImmediate) when active,
    // back off to 1ms setTimeout when idle. Prevents 100% CPU at idle
    // while maintaining low latency under load.
    //
    // Transition: active → idle after `idle_after_ms` of no work, by
    // the clock. Counting loop turns instead (1000 of them) went idle
    // in well under a millisecond, and a sidecar that sees every
    // fourth request (four of them) then waited 1 ms for each: the
    // server holds the mutation turn while it waits, so orders fell
    // from 1,550 to 1,200 a second (docs/internal/concurrency-findings.md).
    // Transition: idle → active on first dispatched frame.
    let lastWork = performance.now();

    const activeTick = () => {
      const dispatched = this.poll();
      if (dispatched > 0) {
        lastWork = performance.now();
        setImmediate(activeTick);
      } else if (performance.now() - lastWork >= idle_after_ms) {
        idleTick();
      } else {
        setImmediate(activeTick);
      }
    };

    const idleTick = () => {
      const dispatched = this.poll();
      if (dispatched > 0) {
        lastWork = performance.now();
        setImmediate(activeTick);
      } else {
        setTimeout(idleTick, 1);
      }
    };

    setImmediate(activeTick);
  }

}
