// `action`: what a worker's run did.
//
//   import { action } from "tigerweb-node";
//
//   // [worker] .charge_payment
//   // timeout 30s
//   // failed .payment_failed
//   export async function charge_payment(ctx: WorkerContext, db: ReadDb) {
//     const charge = await provider.charge(ctx.data.amount, { signal: ctx.signal });
//     action.payment_charged(ctx.id, { charge_id: charge.id });
//   }
//
// The call runs nothing. It records which action the server is to
// run for this run, with what id and data, and the worker host sends
// that in the run's RESULT once the function has returned
// (worker_host.ts). A run names at most one action; one that names
// none has done what it was for.
//
// `action` itself holds nothing, as `worker` holds nothing
// (worker.ts): which run a call belongs to is the execution it is made
// in. The worker host runs each function inside a scope of its own
// (`runWorker`), and a call finds the scope it is running in. A call
// made anywhere else (in a handle, at import) finds none and throws; a
// call from a callback that outlives its run finds that run's scope
// closed and throws. A worker process runs one run at a time
// (docs/internal/lifecycles.md), so a scope that is still open is the
// one run of this process, and a call that finds no scope while a run
// is open is that run's, made from a callback that lost its scope.
//
// A call that breaks a rule (a second call, an action the worker's
// body does not name, an id or data that is not one, a call that lost
// its run's scope) throws, and marks the run: the run fails with that
// error whatever the function does with the throw. A worker that
// catches it and goes on must not have its run taken as one that named
// nothing.

import { limitError } from "./failure.js";
import { AsyncLocalStorage } from "node:async_hooks";
import { worker_result_max } from "./protocol_generated.js";
import { bodyJson, idBytes, idPattern } from "./worker.js";
import { invariant as assert, type Actions } from "./types.js";

/** One `action.<name>(id, data)` call, in wire form. */
export interface OperationCall {
  /** The action's name, for what is said of the call. */
  name: string;
  /** The action's value (`OperationValues`): what the RESULT carries.
   *  Never 0, which is no action. */
  operation: number;
  /** 16 bytes, little-endian: the encoding of a CALL's id. */
  id: Uint8Array;
  /** JSON, 2 to `worker_result_max` bytes. */
  data: Uint8Array;
}

/** The run of one worker function: what it may name, and what it named. */
export class RunScope {
  readonly worker: string;
  /** The actions the worker's body names (the generated table's
   *  `operations`): the only ones it may call. */
  readonly operations: ReadonlySet<string>;
  /** Every action of the project, by name: the value a call is
   *  sent as. */
  readonly operationValues: Readonly<Record<string, number>>;
  /** False once the worker's function has settled. */
  open = true;
  call: OperationCall | null = null;
  /** Set by the first refused call or failed assertion; the run fails
   *  with it whatever it catches. */
  refused: Error | null = null;

  constructor(
    worker: string, operations: ReadonlySet<string>,
    operationValues: Readonly<Record<string, number>>,
  ) {
    this.worker = worker;
    this.operations = operations;
    this.operationValues = operationValues;
  }
}

// One store for the process, not one per copy of this module, for the
// reason worker.ts gives for its own: a project loaded as CommonJS has a
// second copy of this file beside the one the worker host loaded.
const scopes_key = Symbol.for("tigerweb-node.operation.scopes");
const scopes_holder = globalThis as { [scopes_key]?: AsyncLocalStorage<RunScope> };
const scopes = (scopes_holder[scopes_key] ??= new AsyncLocalStorage<RunScope>());

// The run that is open in this process, if any, beside the store and
// shared the same way. A process runs one run at a time, so a call that
// finds no scope while a run is open is that run's: its execution lost
// the scope on the way (a library that runs a callback from a queue or
// a pool it set up outside the run). Such a call is refused, and the
// run is marked: a worker that swallows the throw in that callback must
// not end as one that named nothing.
const open_key = Symbol.for("tigerweb-node.operation.open");
const open_holder = globalThis as { [open_key]?: { scope: RunScope | null } };
const open = (open_holder[open_key] ??= { scope: null });

/**
 * Run the worker `fn` in `scope`, for the worker host. Resolves when
 * the run is over and named what `scope.call` holds (or nothing).
 * Rejects with what `fn` threw; with the refusal of a call that broke a
 * rule or of a failed assertion, whatever `fn` did after it; or when
 * `fn` returned a value: a worker returns nothing, and a worker written
 * to return its result must fail, not do nothing. The scope is closed when `fn` settles, so
 * a call that comes later (from a callback it left behind) is refused.
 */
export async function runWorker<C, D>(
  scope: RunScope, fn: (ctx: C, db: D) => unknown, ctx: C, db: D,
): Promise<void> {
  assert(scope.open && scope.call === null && scope.refused === null,
    "runWorker: a scope serves one run of one worker");
  assert(open.scope === null, "runWorker: a process runs one worker's run at a time");
  open.scope = scope;
  let returned: unknown = undefined;
  let threw = false;
  let thrown: unknown = null;
  try {
    returned = await scopes.run(scope, fn, ctx, db);
  } catch (e) {
    threw = true;
    thrown = e;
  } finally {
    assert(open.scope === scope, "runWorker: the open run is this one until it settles");
    open.scope = null;
    scope.open = false;
  }
  if (scope.refused !== null) throw scope.refused;
  if (threw) throw thrown;
  if (returned !== undefined) {
    throw new Error(
      `the worker .${scope.worker} returned a value; a worker returns nothing: what it did ` +
      `is the action it names, action.<name>(id, data)`);
  }
  // Set by the function's calls, which the checker cannot see.
  const named = scope.call as OperationCall | null;
  assert(named === null || named.operation !== 0, "a call names an action");
}

/**
 * Keep `error` as the failure of the worker's run it happened in, unless
 * the run has one: `runWorker` throws the first again, whatever the
 * function does with it. For a failed assertion (assert.ts). The run is
 * found as a call's is (`call`, below): by its scope, or, for a callback
 * that lost its scope, as the one run that is open. A callback that
 * outlives its run fails nothing but itself. False when there is no run.
 */
export function runFail(error: Error): boolean {
  const scope = scopes.getStore() ?? open.scope;
  if (scope === null || !scope.open) return false;
  if (scope.refused === null) scope.refused = error;
  return true;
}

const encoder = new TextEncoder();

function call(name: string, id: unknown, data: unknown): void {
  const scope = scopes.getStore();
  if (scope === undefined) {
    const lost = open.scope;
    if (lost === null) {
      throw new Error(
        `action.${name}: only a worker can name an action. This call is not inside a ` +
        `[worker]'s run (a handle, a prefetch, a route, a render and code run at import cannot).`);
    }
    assert(lost.open, "the open run's scope is open until it settles");
    const error = new Error(
      `action.${name}: the worker .${lost.worker} is running, but this call lost its run: ` +
      `it was made from a callback that a library ran outside the run's execution. Name the ` +
      `action from the worker's own code, after an await of that callback's result.`);
    if (lost.refused === null) lost.refused = error;
    throw error;
  }
  if (!scope.open) {
    throw new Error(
      `action.${name}: the worker .${scope.worker} has already ended. A worker names its ` +
      `action before it returns, not from a callback that outlives its run.`);
  }
  const refuse = (reason: string, limit = false): never => {
    const made = new Error(`action.${name}: ${reason}`);
    const error = limit ? limitError(made) : made;
    if (scope.refused === null) scope.refused = error;
    throw error;
  };
  if (scope.call !== null) {
    refuse(`a run names one action, and .${scope.worker} has named .${scope.call.name}`);
  }
  if (!scope.operations.has(name)) {
    refuse(`.${scope.worker}'s body does not name .${name}: a worker may name only the ` +
      `actions written in its own body, action.${name}(id, data)`);
  }
  const value = Object.hasOwn(scope.operationValues, name) ? scope.operationValues[name] : 0;
  if (!Number.isInteger(value) || value <= 0) {
    refuse(`.${name} is not an action of this project's build`);
  }
  if (typeof id !== "string" || !idPattern.test(id)) {
    refuse(`the first argument is the id, 32 hex characters; got ${JSON.stringify(id)}`);
  }
  const checked = bodyJson(data, "the data", "the action's ctx.data");
  if ("refused" in checked) return refuse(checked.refused);
  const dataBytes = encoder.encode(checked.json);
  if (dataBytes.length > worker_result_max) {
    refuse(`the data is ${dataBytes.length} bytes of JSON; the most is ${worker_result_max} ` +
      "(worker_result_max)", true);
  }
  scope.call = { name, operation: value, id: idBytes(id as string), data: dataBytes };
}

/**
 * `action.<name>(id, data)`: name the action the server runs for
 * this worker's run, with this id and data, once the worker returns.
 * Returns nothing.
 */
export const action: Actions = new Proxy(Object.freeze({}) as Actions, {
  get(_target, name) {
    if (typeof name !== "string") return undefined;
    return (id: string, data?: Record<string, unknown>) => call(name, id, data);
  },
  set() {
    throw new Error("action: nothing can be assigned to it");
  },
});
