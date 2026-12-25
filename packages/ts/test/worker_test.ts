// `worker` (src/worker.ts): a dispatch belongs to the handle that made
// the call, and to nothing else.
//
// The sidecar runs each handle in a scope of its own (`runHandle`).
// These tests hold `worker` to what that promises: what one handle
// dispatches never reaches another, and a call that is not inside a
// running handle is refused instead of landing somewhere.
//
// Run: npx tsx packages/ts/test/worker_test.ts

import { worker } from "../src/index.ts";
import { DispatchScope, runHandle } from "../src/worker.ts";
import {
  dispatches_per_handle_max, submitted_dispatches_max, worker_args_max,
} from "../src/protocol_generated.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}
function throws(fn: () => void, text: string): boolean {
  try {
    fn();
  } catch (e: any) {
    return String(e?.message).includes(text);
  }
  return false;
}

const decoder = new TextDecoder();
const id_a = "0123456789abcdef0123456789abcdef";
const id_b = "ffffffffffffffffffffffffffffff01";
const names = (scope: DispatchScope) =>
  scope.dispatches.map((d) => decoder.decode(d.name)).join(",");

// --- A call is recorded in the scope of the handle that made it.
{
  const scope = new DispatchScope("create_order");
  const result = runHandle(scope, (ctx: { id: string }, _db: null) => {
    worker.charge_payment(ctx.id, { amount: 5 });
    worker.send_order_email(ctx.id);
    return "ok";
  }, { id: id_a }, null);
  check("handle's return value is passed on", result === "ok");
  check("both calls recorded, in order", names(scope) === "charge_payment,send_order_email");
  const first = scope.dispatches[0];
  // The id is 16 bytes little-endian: the last hex pair first.
  check("id is little-endian", first.id.length === 16 && first.id[0] === 0xef && first.id[15] === 0x01);
  check("body is JSON", decoder.decode(first.body) === '{"amount":5}');
  check("no body is {}", decoder.decode(scope.dispatches[1].body) === "{}");
  check("the scope is closed when the handle returns", scope.open === false);
}

// --- Outside a handle there is nowhere for a dispatch to go.
check("a call outside any handle throws",
  throws(() => worker.charge_payment(id_a), "only a [handle] can dispatch"));

// --- One handle's dispatches never reach another's scope.
{
  const first = new DispatchScope("first");
  const second = new DispatchScope("second");
  runHandle(first, () => { worker.a(id_a); }, null, null);
  runHandle(second, () => { worker.b(id_b); }, null, null);
  check("sequential handles keep their own", names(first) === "a" && names(second) === "b");

  // A handle that runs inside another (the sidecar never does this;
  // the scope must hold anyway).
  const outer = new DispatchScope("outer");
  const inner = new DispatchScope("inner");
  runHandle(outer, () => {
    worker.before(id_a);
    runHandle(inner, () => { worker.inside(id_b); }, null, null);
    worker.after(id_a);
  }, null, null);
  check("a nested run does not take or leave calls",
    names(outer) === "before,after" && names(inner) === "inside");
}

// --- A scope is used once.
{
  const scope = new DispatchScope("once");
  runHandle(scope, () => { worker.a(id_a); }, null, null);
  check("a scope cannot run a second handle",
    throws(() => runHandle(scope, () => {}, null, null), "one run of one handle"));
}

// --- A handle that throws dispatches nothing that is used, and its
// scope is closed all the same.
{
  const scope = new DispatchScope("throws");
  const threw = throws(() => runHandle(scope, () => {
    worker.a(id_a);
    throw new Error("handler bug");
  }, null, null), "handler bug");
  check("the handle's error is the caller's", threw);
  check("its scope is closed", scope.open === false);
}

// --- Limits, as the server would enforce them.
{
  const scope = new DispatchScope("limits");
  let fifth = false;
  let bad_id = false;
  let big_body = false;
  runHandle(scope, () => {
    bad_id = throws(() => worker.a("not-an-id"), "32 hex characters");
    big_body = throws(
      () => worker.a(id_a, { text: "x".repeat(worker_args_max) }), "bytes of JSON");
    for (let i = 0; i < dispatches_per_handle_max; i++) worker.a(id_a);
    fifth = throws(() => worker.a(id_a), `at most ${dispatches_per_handle_max}`);
  }, null, null);
  check("an id that is not 32 hex characters throws", bad_id);
  check("a body over the limit throws", big_body);
  check("one dispatch too many throws", fifth);
  check("what was refused was not recorded",
    scope.dispatches.length === dispatches_per_handle_max);
}

// --- An operation a worker's run submitted dispatches at most one: it
// takes that run's place on the server (`submitted_dispatches_max`).
{
  const scope = new DispatchScope("payment_charged", true);
  let second = false;
  runHandle(scope, () => {
    for (let i = 0; i < submitted_dispatches_max; i++) worker.a(id_a);
    second = throws(() => worker.b(id_b), "runs for a worker's run");
  }, null, null);
  check("a submitted operation's handle dispatches one", submitted_dispatches_max === 1);
  check("its second dispatch throws", second);
  check("what was refused was not recorded",
    scope.dispatches.length === submitted_dispatches_max);
  check("a request's or a cron's scope is not one",
    new DispatchScope("create_order").submitted === false);
}

// --- A body is a JSON object, as `operation`'s data is (bodyJson,
// worker.ts): the server hands it to the worker as its `ctx.data`. One
// that is not is refused at the call, not later in the worker process.
{
  const scope = new DispatchScope("bodies");
  const refusals: Array<[string, unknown, string]> = [
    ["an array", [1], "the data is an object, the worker's ctx.data; got [1]"],
    ["null", null, "got null"],
    ["a string", "x", "got \"x\""],
    ["a number", 5, "got 5"],
    ["a bigint", 5n, "got a bigint"],
    ["an object JSON cannot write", { amount: 1n }, "the data cannot be written as JSON"],
    ["an object that writes as an array", { toJSON: () => [1] },
      "written as JSON it is [1]"],
    ["a Date, which writes as a string", new Date(0), "written as JSON it is \"1970"],
    // What JSON.stringify leaves out or writes as null, and says nothing.
    ["undefined in it", { amount: undefined }, "worker.a: the data's amount is undefined, " +
      "which JSON cannot carry; write null if empty is meant"],
    ["undefined deep in it", { order: { lines: [{ id: "a" }, { id: undefined }] } },
      "the data's order.lines[1].id is undefined"],
    ["undefined in an array", { ids: ["a", undefined] }, "the data's ids[1] is undefined"],
    ["NaN in it", { amount: NaN }, "the data's amount is NaN"],
    ["an infinity in it", { amount: -Infinity }, "the data's amount is -Infinity"],
    ["a function in it", { done: () => 1 }, "the data's done is a function"],
  ];
  const refused: string[] = [];
  runHandle(scope, () => {
    for (const [what, body, text] of refusals) {
      if (!throws(() => worker.a(id_a, body as any), `worker.a: `) ||
        !throws(() => worker.a(id_a, body as any), text)) refused.push(what);
    }
    worker.a(id_a, { amount: 5 });
    worker.a(id_a, { note: null, at: new Date(0), list: [null, 0, ""] });
  }, null, null);
  check("a body that is not a JSON object throws", refused.length === 0, refused.join(", "));
  check("only the objects were recorded, null as null",
    scope.dispatches.map((each) => decoder.decode(each.body)).join() ===
      '{"amount":5},{"note":null,"at":"1970-01-01T00:00:00.000Z","list":[null,0,""]}');
}

// --- `worker` holds nothing and takes nothing.
check("nothing can be assigned to worker",
  throws(() => { (worker as any).charge_payment = () => {}; }, "nothing can be assigned"));

// --- A call that outlives its handle is refused. The promise below was
// started inside the handle, so it still knows which handle it came
// from; that handle has returned, and a second one is running by then.
{
  const late = new DispatchScope("late");
  let outcome = "not run";
  runHandle(late, () => {
    worker.on_time(id_a);
    Promise.resolve().then(() => {
      try {
        worker.too_late(id_a);
        outcome = "dispatched";
      } catch (e: any) {
        outcome = String(e?.message);
      }
    });
  }, null, null);

  await new Promise((resolve) => setImmediate(resolve));
  check("a call after the handle returned throws",
    outcome.includes("has already returned"), outcome);
  check("and is not recorded", names(late) === "on_time");
}

// --- A call returns nothing: not a promise, not the worker's result,
// not a handle on the dispatch.
{
  const scope = new DispatchScope("returns");
  let returned: unknown = "not run";
  runHandle(scope, () => { returned = (worker as any).a(id_a, { n: 1 }); }, null, null);
  check("a call returns undefined", returned === undefined, String(returned));
}

// --- What a call was given is taken then. The handle may go on to
// change the object it passed; the dispatch does not change with it.
{
  const scope = new DispatchScope("by_value");
  runHandle(scope, () => {
    const body = { amount: 5, items: [{ sku: "a" }] };
    worker.a(id_a, body);
    body.amount = 6;
    body.items[0].sku = "changed";
    body.items.push({ sku: "added" });
    worker.b(id_a, body);
  }, null, null);
  check("a later change does not reach an earlier call",
    decoder.decode(scope.dispatches[0].body) === '{"amount":5,"items":[{"sku":"a"}]}',
    decoder.decode(scope.dispatches[0].body));
  check("and the next call sees the object as it is by then",
    decoder.decode(scope.dispatches[1].body) ===
      '{"amount":6,"items":[{"sku":"changed"},{"sku":"added"}]}');
  // The recorded bytes are the scope's own: no two dispatches share
  // a buffer.
  scope.dispatches[1].body.fill(0);
  scope.dispatches[1].id.fill(0);
  check("each dispatch holds its own bytes",
    decoder.decode(scope.dispatches[0].body) === '{"amount":5,"items":[{"sku":"a"}]}' &&
    scope.dispatches[0].id[0] === 0xef);
}

// --- The same handle on the same input records the same dispatches,
// byte for byte: nothing of a dispatch comes from the clock, a counter
// or an earlier run.
{
  const handle = (ctx: { id: string; total: number }, _db: null) => {
    worker.charge_payment(ctx.id, { amount: ctx.total, lines: [1, 2] });
    worker.send_order_email(ctx.id);
    return "ok";
  };
  const bytes = (scope: DispatchScope) => scope.dispatches.map((d) =>
    [Array.from(d.name), Array.from(d.id), Array.from(d.body)].join("|")).join(";");
  const first = new DispatchScope("create_order");
  const second = new DispatchScope("create_order");
  runHandle(first, handle, { id: id_a, total: 7 }, null);
  runHandle(second, handle, { id: id_a, total: 7 }, null);
  check("two runs record identical dispatches",
    first.dispatches.length === 2 && bytes(first) === bytes(second));
}

// --- Handles whose leftovers interleave. Each of three handles leaves
// a promise behind; the promises run later, in turn, while no handle
// is running. None of their calls lands anywhere, and each handle
// keeps exactly what it dispatched itself.
{
  const scopes = [0, 1, 2].map((i) => new DispatchScope(`interleaved_${i}`));
  const outcomes: string[] = [];
  scopes.forEach((scope, i) => {
    runHandle(scope, () => {
      (worker as any)[`own_${i}`](id_a);
      Promise.resolve().then(() => {
        try {
          (worker as any)[`late_${i}`](id_b);
          outcomes.push("dispatched");
        } catch (e: any) {
          outcomes.push(String(e?.message));
        }
      });
    }, null, null);
  });
  await new Promise((resolve) => setImmediate(resolve));
  check("every late call was refused, naming its own handle",
    outcomes.length === 3 &&
    outcomes.every((text, i) => text.includes(`.interleaved_${i} has already returned`)),
    outcomes.join(" / "));
  check("each handle holds its own dispatch and no other",
    scopes.every((scope, i) => names(scope) === `own_${i}`));
}

console.log("a second copy of the module dispatches into the running handle");
{
  // What a project without `"type": "module"` gets: its handlers'
  // copy of the SDK is not the sidecar's.
  const copy = await import("../src/worker.ts?a-second-copy");
  check("it is another copy", copy.worker !== worker && copy.runHandle !== runHandle);
  const scope = new DispatchScope("two_copies");
  runHandle(scope, () => { (copy.worker as any).from_the_copy(id_a); }, null, null);
  check("the handle holds the copy's dispatch", names(scope) === "from_the_copy", names(scope));
}

if (failed > 0) {
  console.error(`\n${failed} worker test(s) failed.`);
  process.exit(1);
}
console.log("\nAll worker tests passed.");
