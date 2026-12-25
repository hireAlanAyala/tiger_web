// What a handler's route, prefetch, handle and render are not given:
// the machine's clock, randomness that is not the operation's, the
// outside, and ways to wait.
//
// Each of the four is run again on the same operation (a live page
// rendered again, a record replayed) and must give the same answer.
// TigerBeetle's state machine is handed no clock and no randomness, so
// it cannot reach them. A handler here runs in a shared runtime whose
// globals are in reach of every function, so the sidecar withholds them
// instead, for exactly as long as a phase is being called
// (docs/internal/decision-handler-determinism.md).
//
// `ambientInstall` replaces each source with a wrapper, once, before any
// handler module is loaded: a reference a module takes at load
// (`const now = Date.now`) is the wrapper too. A wrapper is a `Proxy`
// over the original, so its properties, prototype and `instanceof` are
// the original's. It passes the call through when no phase is running
// and throws when one is: in the handler's own body or in any helper it
// calls, at the line that reached it. `phaseRun` runs one phase.
//
// A handler that catches the error and goes on still fails: the first
// failure of a phase is thrown again when the phase ends, whatever it
// returned or threw. A failed `assert` (assert.ts) is kept the same way
// (`phaseFail`). A worker is exempt; it is never run in a phase.
//
// The machine's time zone is not given either: `ambientInstall` sets the
// process to UTC, for a phase and a worker alike.
//
// What this does not catch (the decision lists them): state kept at the
// top of a module, synchronous system calls (a file read), the
// environment (`process.env`, and with it the machine's locale), clocks
// reached another way (`Intl.DateTimeFormat().format()`, `performance.mark()`,
// `process.uptime()`), `process.nextTick` (Node's own streams call it
// when a handler writes to the console), and a handler that sets out to
// get around it (`node:vm`, `process.binding`).

import { createRequire, syncBuiltinESMExports } from "node:module";

/** The phases that are run with the ambient sources withheld. */
export type Phase = "route" | "prefetch" | "handle" | "render";

/** What reaching a source does, as the build's check names it
 *  (annotation_body_checks.zig, `Nondeterministic.Kind`). */
type Kind = "time" | "random" | "outside" | "wait";

/** A phase reached a source it is not given. */
export class AmbientError extends Error {}

interface AmbientState {
  /** The phase being called, or null between calls. */
  phase: Phase | null;
  /** The first failure of the phase being called that it cannot catch: a
   *  refusal of a source here, or a failed assertion (`phaseFail`). */
  failure: Error | null;
  installed: boolean;
}

// One state for the process, not one per copy of this module: a project
// that is not `"type": "module"` may load a second copy as CommonJS
// (worker.ts says when). The wrappers are installed once, by whichever
// copy comes first, and every copy's `phaseRun` sets the flag they read.
const state_key = Symbol.for("tigerweb-node.ambient");
const state_holder = globalThis as { [state_key]?: AmbientState };
const state = (state_holder[state_key] ??= { phase: null, failure: null, installed: false });

/** The parameter a phase is given, by which it names the operation's
 *  time and randomness. */
const phaseParameter: Record<Phase, string> = {
  route: "req", prefetch: "ctx", handle: "ctx", render: "ctx",
};

/** Why `form` is refused and what to use instead: the build's words
 *  (`nondeterministic_message`, annotation_body_checks.zig). */
function refusalMessage(form: string, kind: Kind, phase: Phase): string {
  const parameter = phaseParameter[phase];
  switch (kind) {
    case "time":
      return `uses ${form}, which reads the machine's clock: use \`${parameter}.now\`, ` +
        "the action's time";
    case "random":
      return `uses ${form}, which is not the action's randomness: use \`${parameter}.random\``;
    case "outside":
      return `uses ${form}, which reaches outside the server: do it in a [worker]`;
    case "wait":
      return `uses ${form}, which waits: work that waits belongs in a [worker]`;
  }
}

/** Throw the refusal of `form`, its stack starting at the line that
 *  called the wrapper (`trap` and what is above it are left out). The
 *  phase's first refusal is kept, for `phaseRun` to throw again. */
function refuse(form: string, kind: Kind, trap: Function): never {
  const phase = state.phase;
  if (phase === null) throw new Error("ambient: a refusal outside a phase");
  const error = new AmbientError(refusalMessage(form, kind, phase));
  Error.captureStackTrace?.(error, trap);
  phaseFail(error);
  throw error;
}

/** Keep `error` as the running phase's failure, unless it has one:
 *  `phaseRun` throws the first again, whatever the handler does with it.
 *  False when no phase is running. */
export function phaseFail(error: Error): boolean {
  if (state.phase === null) return false;
  if (state.failure === null) state.failure = error;
  return true;
}

/** A wrapper over a function that is refused in a phase. */
function callGuard<F extends Function>(original: F, form: string, kind: Kind): F {
  if (typeof original !== "function") throw new Error(`ambient: ${form} is not a function`);
  const handler: ProxyHandler<F> = {
    apply(target, self, args) {
      if (state.phase !== null) refuse(form, kind, handler.apply!);
      return Reflect.apply(target as unknown as Function, self, args);
    },
  };
  return new Proxy(original, handler);
}

/** Replace `object[key]` with its guard. */
function guard(object: any, key: string, form: string, kind: Kind): void {
  const wrapped = callGuard(object[key], form, kind);
  object[key] = wrapped;
  if (object[key] !== wrapped) throw new Error(`ambient: ${form} was not replaced`);
}

/** `Date`: `new Date()` with no argument and `Date()` read the clock;
 *  `new Date(x)`, `Date.parse` and `Date.UTC` do not. */
function dateGuard(): void {
  const original = globalThis.Date;
  guard(original, "now", "`Date.now()`", "time");
  const handler: ProxyHandler<DateConstructor> = {
    apply(target, self, args) {
      if (state.phase !== null) refuse("`Date()`", "time", handler.apply!);
      return Reflect.apply(target, self, args);
    },
    construct(target, args, newTarget) {
      if (state.phase !== null && args.length === 0) {
        refuse("`new Date()`", "time", handler.construct!);
      }
      return Reflect.construct(target, args, newTarget);
    },
  };
  const wrapped = new Proxy(original, handler);
  // A date's `constructor` is the wrapper too: `new (new Date(0)).constructor()`.
  original.prototype.constructor = wrapped;
  globalThis.Date = wrapped;
}

/** `node:crypto`'s random functions, for `require` and for an ESM
 *  named import alike (`syncBuiltinESMExports` copies the module
 *  object's properties to its ESM exports). Its `getRandomValues` is a
 *  getter that cannot be replaced; it calls the Web Crypto method,
 *  which is guarded. */
function nodeCryptoGuard(): void {
  const crypto = createRequire(import.meta.url)("node:crypto");
  guard(crypto, "randomBytes", "`crypto.randomBytes()`", "random");
  guard(crypto, "randomInt", "`crypto.randomInt()`", "random");
  guard(crypto, "randomUUID", "`crypto.randomUUID()`", "random");
  guard(crypto, "randomFillSync", "`crypto.randomFillSync()`", "random");
  syncBuiltinESMExports();
}

/**
 * Replace every source with its wrapper. Once per process: the sidecar
 * calls it before it loads the handler modules
 * (bin/tigerweb-sidecar.ts), and again in `createSidecar`, for handlers
 * reached by another road (where a reference taken at load, before it,
 * is not covered). A second call does nothing.
 *
 * It sets the process to UTC too, over the machine's zone and a `TZ` in
 * the environment: a page that prints a time prints the same one on
 * every machine. Here and not in the server's environment for it,
 * because a project's `start` line may set its own.
 */
export function ambientInstall(): void {
  if (state.installed) return;
  if (state.phase !== null) throw new Error("ambient: installed during a phase");

  dateGuard();
  guard(Math, "random", "`Math.random()`", "random");
  // `performance.now` is the prototype's; so is the Web Crypto's
  // (`node:crypto`'s `webcrypto` is the same object).
  guard(Object.getPrototypeOf(globalThis.performance), "now", "`performance.now()`", "time");
  const hrtime = process.hrtime;
  guard(hrtime, "bigint", "`process.hrtime.bigint()`", "time");
  process.hrtime = callGuard(hrtime, "`process.hrtime()`", "time");
  const webCrypto = Object.getPrototypeOf(globalThis.crypto);
  guard(webCrypto, "randomUUID", "`crypto.randomUUID()`", "random");
  guard(webCrypto, "getRandomValues", "`crypto.getRandomValues()`", "random");
  nodeCryptoGuard();
  guard(globalThis, "fetch", "`fetch()`", "outside");
  guard(globalThis, "setTimeout", "`setTimeout()`", "wait");
  guard(globalThis, "setInterval", "`setInterval()`", "wait");
  guard(globalThis, "setImmediate", "`setImmediate()`", "wait");
  guard(globalThis, "queueMicrotask", "`queueMicrotask()`", "wait");

  // Node applies an assignment to `TZ` at once, to dates already made too.
  process.env.TZ = "UTC";
  const zone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  if (zone !== "UTC") throw new Error(`ambient: the time zone is ${zone}, not UTC`);

  state.installed = true;
}

/** Whether the wrappers are installed. */
export function ambientInstalled(): boolean {
  return state.installed;
}

/**
 * Call one phase of a handler, `fn(...args)`, with the sources
 * withheld, and return what it returned. Phases do not nest: the
 * sidecar calls them one after another. If the phase reached a source or
 * failed an assertion, the first such failure is thrown, even when the
 * handler caught it and returned.
 * Only the handler's call: the sidecar's own work (its timing, the
 * answer) runs outside.
 */
export function phaseRun<A extends unknown[], R>(
  phase: Phase, fn: (...args: A) => R, ...args: A
): R {
  if (state.phase !== null) {
    throw new Error(`ambient: ${phase} called while ${state.phase} runs; phases do not nest`);
  }
  if (state.failure !== null) throw new Error("ambient: a failure outlived its phase");
  state.phase = phase;
  try {
    const result = fn(...args);
    if (state.failure !== null) throw state.failure;
    return result;
  } catch (e) {
    throw state.failure ?? e;
  } finally {
    state.phase = null;
    state.failure = null;
  }
}
