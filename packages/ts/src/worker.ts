// `worker`: how a handle asks for work that waits.
//
//   import { worker } from "tigerweb-node";
//
//   // [handle] .create_order
//   export function handle(ctx: HandleContext, db: WriteDb): string {
//     db.execute("INSERT INTO orders ...", ctx.id);
//     worker.charge_payment(ctx.id, { amount: 500 });
//     return "ok";
//   }
//
// The call runs nothing. It records an instruction, and the sidecar
// sends the instructions of a handle to the server with that handle's
// writes: both are committed, or neither. The server runs the worker
// afterwards (docs/guide/workers.md).
//
// `worker` itself holds nothing. Which handle a call belongs to is the
// execution it is made in: the sidecar runs each handle inside a scope
// of its own (`runHandle`), and a call finds the scope it is running
// in. There is no list a second handle could add to, and a call made
// anywhere else (in a worker, a render, a route, at import, or in a
// callback that outlives its handle) has no open scope and throws.
// `operation` (operation.ts), a worker's own call, is built the same
// way.

import { AsyncLocalStorage } from "node:async_hooks";
import {
  dispatches_per_handle_max, worker_name_max, worker_args_max,
} from "./protocol_generated.ts";
import type { Workers } from "./types.ts";

/** One `worker.<name>(id, body)` call, in wire form. */
export interface Dispatch {
  name: Uint8Array;
  /** 16 bytes, little-endian: the encoding of a CALL's id. */
  id: Uint8Array;
  /** A JSON object (`bodyJson`). */
  body: Uint8Array;
}

/** The dispatches of one run of one handle. */
export class DispatchScope {
  readonly operation: string;
  readonly dispatches: Dispatch[] = [];
  /** False once the handle has returned or thrown. */
  open = true;

  constructor(operation: string) {
    this.operation = operation;
  }
}

// One store for the process, not one per copy of this module. A
// project that is not `"type": "module"` has its handlers loaded as
// CommonJS, and with them a second copy of this file beside the one
// the sidecar loaded; with a store each, a handle run by one copy
// would dispatch into the other's, where no handle is running.
const scopes_key = Symbol.for("tigerweb-node.worker.scopes");
const scopes_holder = globalThis as { [scopes_key]?: AsyncLocalStorage<DispatchScope> };
const scopes = (scopes_holder[scopes_key] ??= new AsyncLocalStorage<DispatchScope>());

/**
 * Run `handle` in `scope`. For the sidecar. The scope is closed when
 * the handle returns or throws: handle is synchronous, so what it
 * dispatched is complete at that moment, and a call that comes later
 * (from a promise the handle started) is refused.
 */
export function runHandle<C, D, R>(
  scope: DispatchScope, handle: (ctx: C, db: D) => R, ctx: C, db: D,
): R {
  if (!scope.open || scope.dispatches.length !== 0) {
    throw new Error("runHandle: a scope serves one run of one handle");
  }
  try {
    return scopes.run(scope, handle, ctx, db);
  } finally {
    scope.open = false;
  }
}

const encoder = new TextEncoder();
/** An id as a handler writes one: 32 hex characters. */
export const idPattern = /^[0-9a-fA-F]{32}$/;
const idSize = 16;

/** An id as the wire carries it: 16 bytes, little-endian. For a string
 *  `idPattern` accepts. Shared with `operation` (operation.ts). */
export function idBytes(id: string): Uint8Array {
  const bytes = new Uint8Array(idSize);
  for (let i = 0; i < idSize; i++) {
    bytes[i] = parseInt(id.substring((idSize - 1 - i) * 2, (idSize - i) * 2), 16);
  }
  return bytes;
}

/**
 * The JSON of a body a call carries: what `worker.<name>(id, body)`
 * dispatches, and what `operation.<name>(id, data)` names. The server
 * gives it to a function as its `ctx.data`, so it is a JSON object,
 * and none is `{}`. `noun` names it as the call's caller wrote it,
 * and `given` says what it is for. Returns the JSON, or why `body` is
 * not one: an object that writes as something else (a `toJSON` that
 * returns an array) is refused as well, since the rule is on what is
 * sent.
 */
export function bodyJson(
  body: unknown, noun: string, given: string,
): { json: string } | { refused: string } {
  if (body !== undefined && (body === null || typeof body !== "object" || Array.isArray(body))) {
    return { refused: `${noun} is an object, ${given}; got ${shown(body)}` };
  }
  let json: string | undefined;
  try {
    json = JSON.stringify(body ?? {});
  } catch (e: any) {
    return { refused: `${noun} cannot be written as JSON: ${e?.message ?? e}` };
  }
  if (json === undefined || !json.startsWith("{")) {
    return { refused: `${noun} is an object, ${given}; written as JSON it is ${String(json)}` };
  }
  return { json };
}

/** A value, for what a refusal says: its JSON where it has one. */
function shown(value: unknown): string {
  try {
    return String(JSON.stringify(value));
  } catch {
    return `a ${typeof value}`;
  }
}

function dispatch(name: string, id: unknown, body: unknown): void {
  const scope = scopes.getStore();
  if (scope === undefined) {
    throw new Error(
      `worker.${name}: only a [handle] can dispatch a worker. This call is not ` +
      `inside one (a worker, a render, a route and a prefetch cannot dispatch).`);
  }
  if (!scope.open) {
    throw new Error(
      `worker.${name}: the [handle] of .${scope.operation} has already returned. ` +
      `A handle dispatches before it returns, not from a callback or a promise.`);
  }
  if (typeof id !== "string" || !idPattern.test(id)) {
    throw new Error(
      `worker.${name}: the first argument is the id, 32 hex characters; ` +
      `got ${JSON.stringify(id)}`);
  }
  // The limits are the server's (protocol_generated.ts): a dispatch
  // past them would be refused there, with the whole request.
  if (scope.dispatches.length >= dispatches_per_handle_max) {
    throw new Error(
      `worker.${name}: a handle dispatches at most ${dispatches_per_handle_max} workers`);
  }
  const nameBytes = encoder.encode(name);
  if (nameBytes.length === 0 || nameBytes.length > worker_name_max) {
    throw new Error(`worker.${name}: a worker name is 1 to ${worker_name_max} bytes`);
  }
  const checked = bodyJson(body, "the body", "the data the worker is given");
  if ("refused" in checked) throw new Error(`worker.${name}: ${checked.refused}`);
  const bodyBytes = encoder.encode(checked.json);
  if (idSize + bodyBytes.length > worker_args_max) {
    throw new Error(
      `worker.${name}: the body is ${bodyBytes.length} bytes of JSON; ` +
      `the most is ${worker_args_max - idSize}`);
  }
  scope.dispatches.push({ name: nameBytes, id: idBytes(id), body: bodyBytes });
}

/**
 * `worker.<name>(id, body)`: ask for the worker `<name>` to run after
 * this handle's writes are committed. Returns nothing.
 */
export const worker: Workers = new Proxy(Object.freeze({}) as Workers, {
  get(_target, name) {
    if (typeof name !== "string") return undefined;
    return (id: string, body?: Record<string, unknown>) => dispatch(name, id, body);
  },
  set() {
    throw new Error("worker: nothing can be assigned to it");
  },
});
