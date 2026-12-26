// `assert` (src/assert.ts): one argument, true or false; no message; and
// a failure that cannot be caught away, in each of the four phases and
// in a worker's run. What is thrown names the line it was made at. And
// the process is in UTC, whatever TZ says (ambient.ts).
//
// Run: npx tsx packages/ts/test/assert_test.ts

import { AsyncResource } from "node:async_hooks";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import ts from "typescript";
import * as sdk from "../src/index.ts";
import { ambientInstall, phaseRun, type Phase } from "../src/ambient.ts";
import { RunScope, runWorker } from "../src/action.ts";
import { capturePrefetch } from "../src/prefetch_capture.ts";
import { failureClassOf } from "../src/failure.ts";

const assert: typeof sdk.assert = sdk.assert;

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed += 1;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

function thrown(fn: () => unknown): any {
  try {
    fn();
  } catch (e) {
    return e;
  }
  return null;
}

/** The number of the line it is called on. */
function line(): number {
  const frame = String(new Error().stack).split("\n")[2] ?? "";
  return Number(/:(\d+):\d+\)?$/.exec(frame)?.[1]);
}

/** Whether `error` is a failed assertion whose first frame is `at`. */
function failedAt(error: any, at: number): boolean {
  const first = String(error?.stack).split("\n")[1] ?? "";
  return error?.message === "assertion failed" && first.includes(`assert_test.ts:${at}:`);
}

ambientInstall();

// --- The SDK's surface ------------------------------------------------------
check("assert is exported", typeof sdk.assert === "function");
check("it takes one argument", sdk.assert.length === 1);
for (const gone of ["unreachable", "price", "shortId"]) {
  check(`${gone} is not the SDK's`, !(gone in sdk));
}

// --- True passes; false, and anything that is neither, fails ----------------
check("true passes", thrown(() => assert(true)) === null);
{
  let at = 0;
  const error = thrown(() => { at = line(); assert(false); });
  check("false throws, its stack beginning at the line", failedAt(error, at), error?.stack);
  // A JavaScript caller, or a value of type `any`, gets by the type.
  const said = thrown(() => (assert as any)(false, "at most one row"));
  check("a second argument is not read", said?.message === "assertion failed", said?.message);
  for (const [value, kind] of [
    [1, "a value of type number"], [0, "a value of type number"],
    ["yes", "a value of type string"], [[], "a list"], [{}, "a value of type object"],
    [null, "null"], [undefined, "undefined"], [Promise.resolve(true), "a promise"],
  ] as Array<[any, string]>) {
    const refused = thrown(() => assert(value));
    check(`${kind} is refused`, refused?.message ===
      `assertion failed: assert takes true or false, and was given ${kind}`, refused?.message);
  }
  const listed = thrown(() => { at = line(); [true, false].forEach(assert as any); });
  check("called by a builtin, its stack begins at the line that called that",
    failedAt(listed, at), listed?.stack);
}

// --- By its type ------------------------------------------------------------
{
  // A file that is only in memory, beside this one.
  const name = fileURLToPath(import.meta.url).replace("assert_test", "assert_types");
  const source = [
    'import { assert } from "../src/index.js";',
    "declare const rows: string[]; declare const row: { n: number } | null;",
    "declare const promise: Promise<boolean>; declare const loose: any;",
    "assert(rows.length === 1);", // 4: fine
    "assert(loose);", // 5: fine, held at run time
    "assert(row !== null); row.n;", // 6: fine, and it narrows
    "assert(rows.length);", // 7
    "assert(promise);", // 8
    "assert(row);", // 9
    'assert(rows.length === 1, "one row");', // 10
    'import { price } from "../src/index.js";', // 11
  ].join("\n");
  const options: ts.CompilerOptions = {
    strict: true, noEmit: true, skipLibCheck: true, target: ts.ScriptTarget.ES2022,
    module: ts.ModuleKind.NodeNext, moduleResolution: ts.ModuleResolutionKind.NodeNext,
  };
  const host = ts.createCompilerHost(options);
  const { fileExists, readFile, getSourceFile } = host;
  host.fileExists = (path) => path === name || fileExists.call(host, path);
  host.readFile = (path) => path === name ? source : readFile.call(host, path);
  host.getSourceFile = (path, version, ...rest) => path === name
    ? ts.createSourceFile(path, source, version) : getSourceFile.call(host, path, version, ...rest);
  const program = ts.createProgram([name], options, host);
  const file = program.getSourceFile(name)!;
  const lines = program.getSemanticDiagnostics(file)
    .map((d) => file.getLineAndCharacterOfPosition(d.start!).line + 1);
  check("a length, a promise, a row, a message and `price` are type errors, and nothing else",
    lines.join() === "7,8,9,10,11", lines.join());
}

// --- Caught, in every phase: the phase fails all the same -------------------
for (const phase of ["route", "prefetch", "handle", "render"] as Phase[]) {
  let at = 0;
  const caught = thrown(() => phaseRun(phase, () => {
    try { at = line(); assert(false); } catch { /* the handler goes on */ }
    return "ok";
  }));
  check(`${phase}: a caught assertion fails the phase, at its line`, failedAt(caught, at),
    caught?.stack);
  const replaced = thrown(() => phaseRun(phase, () => {
    try { at = line(); assert(false); } catch { throw new Error("the handler's own"); }
  }));
  check(`${phase}: and is thrown in place of the handler's own error`, failedAt(replaced, at),
    replaced?.stack);
  check(`${phase}: the next phase is not failed by it`,
    phaseRun(phase, () => { assert(true); return "ok"; }) === "ok");
}
{
  let at = 0;
  const first = thrown(() => phaseRun("handle", () => {
    try { at = line(); assert(false); } catch { /* goes on */ }
    try { Date.now(); } catch { /* goes on */ }
    assert(false);
  }));
  check("the first failure of a phase is the one thrown", failedAt(first, at), first?.stack);
  const clock = thrown(() => phaseRun("handle", () => {
    try { Date.now(); } catch { /* goes on */ }
    assert(false);
  }));
  check("a reach for the clock before it is thrown instead",
    String(clock?.message).startsWith("uses `Date.now()`"), clock?.message);
  const captured = thrown(() => capturePrefetch(() => {
    try { at = line(); assert(false); } catch { /* goes on */ }
    return {};
  }, {}, []));
  check("a real prefetch: the same", failedAt(captured, at), captured?.stack);
}

// --- A worker's run ---------------------------------------------------------
const values = Object.freeze({ root: 0, note_sent: 3 });
const scopeOf = () => new RunScope("send_note", new Set(["note_sent"]), values);
async function runThrew(scope: RunScope, fn: () => unknown): Promise<any> {
  try {
    await runWorker(scope, fn, {}, {});
  } catch (e) {
    return e;
  }
  return null;
}
{
  let at = 0;
  const id = "0102030405060708090a0b0c0d0e0f10";
  const caught = await runThrew(scopeOf(), async () => {
    await Promise.resolve();
    try { at = line(); assert(false); } catch { /* the worker goes on */ }
    await Promise.resolve();
    sdk.action.note_sent(id, {});
  });
  check("a worker's caught assertion fails its run, though it named an action after",
    failedAt(caught, at), caught?.stack);
  // A library's queue, set up outside the run: its callback has lost
  // the run's scope (action.ts).
  const pool = new AsyncResource("pool");
  const lost = await runThrew(scopeOf(), async () => {
    pool.runInAsyncScope(() => {
      try { at = line(); assert(false); } catch { /* swallowed */ }
    });
  });
  check("and one made in a callback that lost its run", failedAt(lost, at), lost?.stack);
  // One left behind by a run that ended is not the next run's.
  let late: () => void = () => {};
  const clean = await runThrew(scopeOf(), async () => {
    late = AsyncResource.bind(() => { thrown(() => assert(false)); });
  });
  const next = await runThrew(scopeOf(), async () => { late(); });
  check("one from a callback that outlived its run does not fail the next",
    clean === null && next === null, String(clean ?? next));
}

// --- Its class on the wire: `assertion` (protocol 26, failure.ts) ----------
{
  check("a failed assertion is of class assertion",
    failureClassOf(thrown(() => assert(false))) === "assertion");
  const caught = thrown(() => phaseRun("handle", () => {
    try { assert(false); } catch { throw new Error("the handler's own"); }
  }));
  check("caught and replaced in a phase, what the phase throws is of class assertion",
    failureClassOf(caught) === "assertion");
  const named = new Error("assertion failed");
  named.name = "AssertionError";
  check("an error a handler names so is of class threw", failureClassOf(named) === "threw");
}

// --- UTC, whatever the environment says -------------------------------------
{
  const program = [
    "const before = new Date(0);", // made in the environment's zone
    "const { ambientInstall } = await import(process.argv[1]);",
    "ambientInstall();",
    "console.log(JSON.stringify([before.getHours(), new Date(2020, 0, 1).toISOString(),",
    "  new Date(0).toLocaleString('en-US'), new Date('2020-01-01T00:00').getTime(),",
    "  Intl.DateTimeFormat().resolvedOptions().timeZone]));",
  ].join("\n");
  const ambient = new URL("../src/ambient.ts", import.meta.url).href;
  const expected = JSON.stringify(
    [0, "2020-01-01T00:00:00.000Z", "1/1/1970, 12:00:00 AM", 1_577_836_800_000, "UTC"]);
  for (const zone of ["Asia/Tokyo", "America/New_York", "", undefined]) {
    const env: NodeJS.ProcessEnv = { ...process.env, TZ: zone };
    if (zone === undefined) delete env.TZ;
    const run = spawnSync(process.execPath,
      ["--import", "tsx", "--input-type=module", "-e", program, ambient],
      { env, encoding: "utf8", cwd: fileURLToPath(new URL("..", import.meta.url)) });
    check(`TZ ${zone === undefined ? "unset" : JSON.stringify(zone)}: the process is in UTC`,
      run.stdout.trim() === expected, run.stdout + run.stderr);
  }
}

if (failed > 0) {
  console.error(`\n${failed} assert test(s) failed.`);
  process.exit(1);
}
console.log("\nAll assert tests passed.");
