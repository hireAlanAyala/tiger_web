// action.ts: a worker's run names at most one action, with an id
// and data, and nothing else names one.
//
// Each run here is what the worker host does with a CALL (worker_host.ts):
// a scope of its own, the function run inside it with `runWorker`, and
// what the scope recorded read when the run is over. A call that breaks
// a rule throws where it is made, and fails the run whatever the
// function does with the throw.
//
// Run: npx tsx packages/ts/test/action_test.ts

import { AsyncResource } from "node:async_hooks";
import { EventEmitter } from "node:events";
import { action, RunScope, runWorker } from "../src/action.ts";
import { worker_result_max } from "../src/protocol_generated.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

/** The project's actions, by name, as the generated table has them. */
const operationValues = Object.freeze({ root: 0, payment_charged: 7, payment_failed: 8 });
const id = "0102030405060708090a0b0c0d0e0f10";
const decoder = new TextDecoder();

/** A scope for one run of `charge`, which may name `names`. */
function scopeOf(names: string[] = ["payment_charged"]): RunScope {
  return new RunScope("charge", new Set(names), operationValues);
}

/** What a run of `fn` in `scope` rejected with, or "" when it resolved. */
async function runRefused(scope: RunScope, fn: () => unknown): Promise<string> {
  try {
    await runWorker(scope, fn, {}, {});
  } catch (e: any) {
    return String(e?.message ?? e);
  }
  return "";
}

/** What `fn` threw, or "" when it returned. */
function thrown(fn: () => unknown): string {
  try {
    fn();
  } catch (e: any) {
    return String(e?.message ?? e);
  }
  return "";
}

// --- One call, recorded: the action's value, the id as 16 bytes
// little-endian, the data as JSON. The call itself returns nothing.
{
  console.log("a run that names an action:");
  const scope = scopeOf();
  let returned: unknown = "not called";
  const refused = await runRefused(scope, async () => {
    await Promise.resolve();
    returned = action.payment_charged(id, { charge_id: "ch_1" });
  });
  const call = scope.call;
  check("the run resolves", refused === "", refused);
  check("the call returns nothing", returned === undefined);
  check("its name and value", call?.name === "payment_charged" && call?.operation === 7,
    JSON.stringify(call));
  check("the id, 16 bytes little-endian", call !== null &&
    Array.from(call.id).join() === "16,15,14,13,12,11,10,9,8,7,6,5,4,3,2,1");
  check("the data, as JSON", call !== null &&
    decoder.decode(call.data) === "{\"charge_id\":\"ch_1\"}");
  check("the scope is closed once the run is over", !scope.open);
}

// --- No data is an empty object; a run that names nothing named nothing.
{
  console.log("no data, and no call:");
  const scope = scopeOf();
  await runRefused(scope, () => { action.payment_charged(id); });
  check("no data: {}", scope.call !== null && decoder.decode(scope.call.data) === "{}");
  const none = scopeOf();
  const refused = await runRefused(none, async () => {});
  check("a run that names nothing resolves, and named nothing",
    refused === "" && none.call === null, refused);
}

// --- A worker returns nothing: one that returns its result fails, as
// does one that throws, after a call or not.
{
  console.log("what the function does after:");
  const returnedValue = await runRefused(scopeOf(), async () => ({ charge_id: "ch_1" }));
  check("returning a value fails the run",
    returnedValue.startsWith("the worker .charge returned a value; a worker returns nothing"),
    returnedValue);
  const scope = scopeOf();
  const threw = await runRefused(scope, async () => {
    action.payment_charged(id, {});
    throw new Error("the provider is down");
  });
  check("a throw after a call fails the run with what it threw",
    threw === "the provider is down", threw);
}

// --- A call that breaks a rule throws where it is made, and the run
// fails with it, even when the function catches it and goes on.
{
  console.log("calls refused:");
  const refusals: Array<[string, string[], () => void, string]> = [
    ["a second call", ["payment_charged"], () => {
      action.payment_charged(id, {});
      action.payment_charged(id, {});
    }, "action.payment_charged: a run names one action, and .charge has named " +
      ".payment_charged"],
    ["an action the body does not name", ["payment_charged"],
      () => action.payment_refunded(id, {}),
      "action.payment_refunded: .charge's body does not name .payment_refunded"],
    ["an action that is not in the build", ["ghost"], () => action.ghost(id, {}),
      "action.ghost: .ghost is not an action of this project's build"],
    ["root, whose value is 0", ["root"], () => action.root(id, {}),
      "action.root: .root is not an action of this project's build"],
    ["an id too short", ["payment_charged"], () => action.payment_charged("abc", {}),
      "action.payment_charged: the first argument is the id, 32 hex characters; got \"abc\""],
    ["an id that is a number", ["payment_charged"],
      () => action.payment_charged(7 as any, {}),
      "action.payment_charged: the first argument is the id, 32 hex characters; got 7"],
    ["data that is an array", ["payment_charged"],
      () => action.payment_charged(id, [1] as any),
      "action.payment_charged: the data is an object, the action's ctx.data; " +
        "got [1]"],
    ["data that is null", ["payment_charged"],
      () => action.payment_charged(id, null as any),
      "action.payment_charged: the data is an object"],
    ["data that is a string", ["payment_charged"],
      () => action.payment_charged(id, "x" as any),
      "action.payment_charged: the data is an object"],
    ["data that writes as an array", ["payment_charged"],
      () => action.payment_charged(id, { toJSON: () => [1] }),
      "action.payment_charged: the data is an object, the action's ctx.data; " +
        "written as JSON it is [1]"],
    ["data that is a bigint", ["payment_charged"],
      () => action.payment_charged(id, 5n as any),
      "action.payment_charged: the data is an object, the action's ctx.data; " +
        "got a bigint"],
    ["data JSON cannot write", ["payment_charged"],
      () => action.payment_charged(id, { amount: 1n }),
      "action.payment_charged: the data cannot be written as JSON"],
    ["data past what a RESULT carries", ["payment_charged"],
      () => action.payment_charged(id, { note: "x".repeat(worker_result_max) }),
      `action.payment_charged: the data is ${worker_result_max + 11} bytes of JSON; ` +
        `the most is ${worker_result_max}`],
  ];
  for (const [what, names, body, expected] of refusals) {
    const scope = scopeOf(names);
    let caught = "";
    const refused = await runRefused(scope, () => {
      try {
        body();
      } catch (e: any) {
        // The worker catches it and goes on, as if nothing had happened.
        caught = String(e?.message ?? e);
      }
    });
    check(`${what}: throws at the call`, caught.startsWith(expected), caught);
    check(`${what}: the run fails with it, though it was caught`, refused === caught, refused);
  }
  // A call refused after one that was not: the first is not sent.
  const scope = scopeOf();
  const refused = await runRefused(scope, () => {
    action.payment_charged(id, {});
    try { action.payment_charged(id, {}); } catch { /* ignored */ }
  });
  check("a caught second call fails the run", refused.includes("a run names one action"),
    refused);
}

// --- Only a worker's run names an action: a call anywhere else, or
// from a callback its run left behind, throws.
{
  console.log("calls outside a run:");
  const outside = thrown(() => action.payment_charged(id, {}));
  check("a call in no run throws",
    outside.startsWith("action.payment_charged: only a worker can name an action"),
    outside);

  // A timer the run left behind fires after it ended.
  const scope = scopeOf();
  let late = "";
  await runRefused(scope, () => {
    setTimeout(() => { late = thrown(() => action.payment_charged(id, {})); }, 0);
  });
  await new Promise((resolve) => setTimeout(resolve, 5));
  check("a timer that outlives its run is refused",
    late.startsWith("action.payment_charged: the worker .charge has already ended"), late);
  check("and the run it outlived named nothing", scope.call === null);
}

// --- A call whose execution lost its run's scope (a library runs the
// callback from a queue it set up outside the run) finds no scope while
// the run is open. One run per process: it is that run's, and is
// refused, and the run fails with it though the callback swallows it.
{
  console.log("a call that lost its run's scope:");
  // A pool's resource, made before any run: what runs in it runs in
  // the execution the pool was made in, which no run's scope reaches.
  const pool = new AsyncResource("pool");
  const scope = scopeOf();
  let caught = "";
  const refused = await runRefused(scope, async () => {
    await Promise.resolve();
    pool.runInAsyncScope(() => {
      try {
        action.payment_charged(id, {});
      } catch (e: any) {
        caught = String(e?.message ?? e);
      }
    });
  });
  check("the call throws, naming the run it lost",
    caught.startsWith("action.payment_charged: the worker .charge is running, but this " +
      "call lost its run"), caught);
  check("the run fails with it, though it was swallowed", refused === caught, refused);
  check("and named nothing", scope.call === null);
  const after = thrown(() => pool.runInAsyncScope(() => action.payment_charged(id, {})));
  check("once the run is over, the same call is in no run",
    after.startsWith("action.payment_charged: only a worker can name an action"), after);
}

// --- Decision 3, as it is meant to fail: a listener bound in run A,
// fired while run B is on, is run A's. It is refused as A's (ended),
// and B is untouched: a run's scope is the execution it is made in,
// not whichever run is on when the callback fires.
{
  console.log("a callback of one run fired in another:");
  const emitter = new EventEmitter();
  let fromA = "";
  const scopeA = scopeOf();
  await runRefused(scopeA, () => {
    emitter.on("charged", AsyncResource.bind(() => {
      fromA = thrown(() => action.payment_charged(id, {}));
    }));
  });
  const scopeB = scopeOf();
  const refusedB = await runRefused(scopeB, async () => {
    emitter.emit("charged");
    await Promise.resolve();
  });
  check("A's listener is refused: A has ended",
    fromA.startsWith("action.payment_charged: the worker .charge has already ended"), fromA);
  check("B is not failed by it", refusedB === "", refusedB);
  check("B named nothing, and A named nothing", scopeB.call === null && scopeA.call === null);
}

// --- `action` holds nothing and takes nothing; a scope serves one run.
{
  console.log("action itself:");
  const assigned = thrown(() => { (action as any).payment_charged = () => {}; });
  check("nothing can be assigned to it", assigned === "action: nothing can be assigned to it",
    assigned);
  const scope = scopeOf();
  await runRefused(scope, () => {});
  const again = await runRefused(scope, () => {});
  check("a scope run a second time is refused",
    again.includes("a scope serves one run of one worker"), again);
}

if (failed > 0) {
  console.error(`action_test: ${failed} failed`);
  process.exit(1);
}
console.log("action_test: all passed");
