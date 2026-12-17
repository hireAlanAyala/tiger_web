// Shared memory sidecar client — reads CALL frames from shared memory,
// writes RESULT frames back. All SHM I/O, CRC, frame parsing, and
// response writing happens in C (pollDispatch). JS only runs handlers.

import { createRequire } from "node:module";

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

export interface ShmClientOptions {
  shmName: string;
  slotCount: number;
  slotDataSize: number;
  /** This process, as it tells the server in READY. Never 0. */
  processId: bigint;
}

const REGION_HEADER_SIZE = 64;
const SLOT_HEADER_SIZE = 64;

/** How long without work before a poll loop backs off to a 1 ms timer.
 * Shared by the request loop (here) and the worker host (worker_host.ts). */
export const idle_after_ms = 10;

/**
 * An answer, checked before the native poll writes it to a slot of
 * `slotDataSize` bytes. The sidecar builds every answer in a buffer of
 * the slot's size, so a longer one is a bug of this SDK: thrown, and
 * the poll stops with it (the native poll would refuse it too, and
 * write nothing).
 */
export function answerChecked(answer: Uint8Array, slotDataSize: number): Uint8Array {
  if (answer.length > slotDataSize) {
    throw new Error(
      `[shm] an answer of ${answer.length} bytes for a slot of ${slotDataSize}: not written`);
  }
  return answer;
}

export class ShmClient {
  private buf: Buffer;
  private slotCount: number;
  /** The bytes a slot holds for a CALL, and for its answer. */
  readonly slotDataSize: number;
  private slotPairSize: number;
  private lastSeenSeqs: Uint32Array;
  private processId: bigint;
  /** The native poll, loaded when the first client is made. */
  private readonly addon: any = shmAddon();
  // Handler receives pre-parsed fields: (slotIndex, funcIndex, requestId, argsBuffer)
  // funcIndex: 0=route, 1=prefetch, 2=handle, 3=render, 4=handle_render
  // Must return Uint8Array with the RESULT frame payload.
  private onDispatch: ((slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer) => Uint8Array) | null = null;

  constructor(opts: ShmClientOptions) {
    if (opts.processId === 0n) throw new Error("ShmClient: a process id is never 0");
    this.processId = opts.processId;
    this.slotCount = opts.slotCount;
    this.slotDataSize = opts.slotDataSize;
    this.slotPairSize = SLOT_HEADER_SIZE + this.slotDataSize * 2;

    const regionSize = REGION_HEADER_SIZE + this.slotCount * this.slotPairSize;
    const shmPath = opts.shmName.startsWith("/") ? opts.shmName : "/" + opts.shmName;
    this.buf = shmAddon().mmapShm(shmPath, regionSize);
    this.lastSeenSeqs = new Uint32Array(this.slotCount);

    console.log(`[shm] mapped ${opts.shmName}: ${regionSize} bytes, ${this.slotCount} slots`);
  }

  /// Open an SHM region and read slot_count + frame_max from the header.
  /// No hardcoded constants needed — the server writes these at init.
  static open(shmName: string, processId: bigint): ShmClient {
    // First map just the header to read slot_count and frame_max.
    const shmPath = shmName.startsWith("/") ? shmName : "/" + shmName;
    const headerBuf: Buffer = shmAddon().mmapShm(shmPath, REGION_HEADER_SIZE);
    const slotCount = headerBuf.readUInt16LE(0);   // RegionHeader.slot_count @ offset 0.
    const frameMax = headerBuf.readUInt32LE(4);     // RegionHeader.frame_max @ offset 4.
    // Boundary assertion: external data (mmap'd header) must be sane.
    if (slotCount === 0 || slotCount > 32) throw new Error(`invalid slot_count from SHM header: ${slotCount}`);
    if (frameMax === 0 || frameMax > 32 * 1024 * 1024) throw new Error(`invalid frame_max from SHM header: ${frameMax}`);
    return new ShmClient({ shmName, slotCount, slotDataSize: frameMax, processId });
  }

  setDispatchHandler(handler: (slotIndex: number, funcIndex: number, requestId: bigint, args: Buffer) => Uint8Array) {
    const slotDataSize = this.slotDataSize;
    this.onDispatch = (slotIndex, funcIndex, requestId, args) =>
      answerChecked(handler(slotIndex, funcIndex, requestId, args), slotDataSize);
  }

  // Native poll+dispatch+respond — all in C. JS only runs the handler.
  poll(): number {
    if (!this.onDispatch) return 0;
    return this.addon.pollDispatch(
      this.buf,
      this.slotCount,
      this.slotPairSize,
      REGION_HEADER_SIZE,
      this.slotDataSize,
      this.lastSeenSeqs,
      this.onDispatch,
      this.processId,
    );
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
