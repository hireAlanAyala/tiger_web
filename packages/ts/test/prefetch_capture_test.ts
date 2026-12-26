// A prefetch declares its queries and returns them by name; it is not
// async. What the sidecar learns by running one (prefetch_capture.ts)
// is every query, under the name it was returned by, and anything else
// a prefetch does is refused with the reason.
//
// Run: npx tsx packages/ts/test/prefetch_capture_test.ts

import {
  capturePrefetch, capture_queries_max, PrefetchCaptureError,
  type PrefetchCapture, type PrefetchKeyInfo,
} from "../src/prefetch_capture.ts";
import { isAsyncFunction } from "../src/synchronous.ts";

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed++;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

function shape(capture: PrefetchCapture): string {
  return capture.queries.map((query, index) =>
    `${capture.keys[index]}=${query.mode}(${query.sql}|${query.params.join(",")})`).join(" ");
}

/** The reason a prefetch is refused, or "" when it is not. */
function refusal(prefetch: (ctx: any, db: any) => unknown, expected: PrefetchKeyInfo[]): string {
  try {
    capturePrefetch(prefetch, ctx, expected);
  } catch (e) {
    if (e instanceof PrefetchCaptureError) return e.message;
    throw e;
  }
  return "";
}

const ctx = { id: "a".repeat(32), data: { target_id: "b".repeat(32), ids: ["x", "y", "z"] } };
const one: PrefetchKeyInfo[] = [{ key: "a", mode: "query" }];
const two: PrefetchKeyInfo[] = [{ key: "source", mode: "query" }, { key: "target", mode: "query" }];

// --- Every query, under its name, with its parameters.
{
  const got = shape(capturePrefetch((c: any, db: any) => ({
    source: db.query("SELECT s", c.id),
    target: db.query("SELECT t", c.data.target_id),
    all: db.queryAll("SELECT a", ...c.data.ids),
  }), ctx, [...two, { key: "all", mode: "queryAll" }]));
  const want = `source=query(SELECT s|${ctx.id}) target=query(SELECT t|${ctx.data.target_id}) ` +
    "all=queryAll(SELECT a|x,y,z)";
  check("every declared query is learned, named, with its parameters", got === want, got);
}

// --- A query assigned to a name first is the same declaration.
{
  const got = shape(capturePrefetch((c: any, db: any) => {
    const source = db.query("SELECT s", c.id);
    const target = db.query("SELECT t", c.data.target_id);
    return { source, target };
  }, ctx, two));
  check("a query held in a name and returned is the same", got ===
    `source=query(SELECT s|${ctx.id}) target=query(SELECT t|${ctx.data.target_id})`, got);
}

// --- No queries.
{
  check("a prefetch with nothing to read declares nothing",
    shape(capturePrefetch(() => ({}), ctx, [])) === "");
}

// --- The names follow the queries, and must be in the build's order:
// rows come back in the order the queries were made.
{
  const reason = refusal((c: any, db: any) => {
    const target = db.query("SELECT t", c.data.target_id);
    const source = db.query("SELECT s", c.id);
    return { source, target };
  }, two);
  check("queries made in another order than they are named are refused",
    reason.includes('query 1 is "target"') && reason.includes('"source"'), reason);
  check("a query of the other kind than the build read is refused",
    refusal((_m: any, db: any) => ({ a: db.queryAll("S") }), one).includes("queryAll"));
  check("fewer queries than the build read are refused",
    refusal((_m: any, db: any) => ({ source: db.query("S") }), two).includes("declared 1"));
}

// --- Not async, by any road.
{
  check("an async prefetch is known as one", isAsyncFunction(async () => ({})) === true);
  check("a plain one is not", isAsyncFunction(() => ({})) === false);
  check("nor is no prefetch", isAsyncFunction(undefined) === false);

  const direct = refusal(async (_m: any, db: any) => ({ a: db.query("S") }), one);
  check("an async prefetch is refused when run", direct.includes("returned a promise"), direct);
  const helper = async (db: any) => ({ a: db.query("S") });
  const indirect = refusal((_m: any, db: any) => helper(db), one);
  check("so is a plain one that returns a helper's promise",
    indirect.includes("returned a promise"), indirect);
  const thenable = refusal(() => ({ then: (ok: (v: unknown) => void) => ok({}) }), []);
  check("and anything else with a `then`", thenable.includes("returned a promise"), thenable);
  const inside = refusal((_m: any, db: any) => ({ a: Promise.resolve(db.query("S")) }), one);
  check("a promise among the returned values is refused",
    inside.includes('"a"') && inside.includes("a promise"), inside);

  // The rest of an async prefetch still runs, later. What it declares
  // then belongs to no request.
  let late: unknown = null;
  const reason = refusal(async (_m: any, db: any) => {
    const a = db.query("S");
    await null;
    try { db.query("SELECT late"); } catch (e) { late = e; }
    return { a };
  }, one);
  check("an async prefetch that awaits is refused", reason.includes("returned a promise"));
  await new Promise((resolve) => setTimeout(resolve, 0));
  check("and what it declares afterwards is refused",
    late instanceof PrefetchCaptureError, String(late));
}

// --- What is returned is the queries, each once, and nothing else.
{
  const stray = refusal((_m: any, db: any) => ({ a: db.query("S"), limit: 50 }), one);
  check("a value that is not a query is refused", stray.includes('"limit"'), stray);
  const dropped = refusal((_m: any, db: any) => { db.query("SELECT d"); return {}; }, one);
  check("a query that is not returned is refused", dropped.includes("SELECT d"), dropped);
  const twice = refusal((_m: any, db: any) => {
    const a = db.query("S");
    return { a, b: a };
  }, one);
  check("a query returned under two names is refused", twice.includes("two names"), twice);
  check("a return that is not an object is refused",
    refusal((_m: any, db: any) => [db.query("S")], one).includes("in an object"));
  check("so is no return when a query was made",
    refusal((_m: any, db: any) => { db.query("S"); }, one).includes("in an object"));
}

// --- What prefetch throws is its caller's to report.
{
  let thrown: unknown = null;
  try {
    capturePrefetch(() => { throw new Error("boom"); }, ctx, []);
  } catch (e) {
    thrown = e;
  }
  check("a throw comes out as it is", (thrown as Error)?.message === "boom");
}

// --- More queries than a prefetch may declare.
{
  const many = (count: number) => (_m: any, db: any) => {
    const rows: Record<string, unknown> = {};
    for (let i = 0; i < count; i++) rows[`r${i}`] = db.query("S");
    return rows;
  };
  const expected = Array.from({ length: capture_queries_max }, (_, i) =>
    ({ key: `r${i}`, mode: "query" as const }));
  check("as many as the limit are learned",
    capturePrefetch(many(capture_queries_max), ctx, expected).queries.length ===
      capture_queries_max);
  check("one more is refused",
    refusal(many(capture_queries_max + 1), expected).includes("more than"));
}

// --- A query over the server's limits for a statement is refused where
// it is declared: the error's stack starts at the prefetch's own line.
{
  const declaring = (sql: string, params: unknown[]) => (_m: any, db: any) =>
    ({ a: db.query(sql, ...params) });
  check("empty SQL is refused",
    refusal(declaring("", []), one) ===
      "db.query: the SQL is 0 bytes; it is 1 to 4096 (sql_max)");
  check("SQL over the limit is refused",
    refusal(declaring("S".repeat(4097), []), one) ===
      "db.query: the SQL is 4097 bytes; it is 1 to 4096 (sql_max)");
  check("SQL at the limit is learned",
    capturePrefetch(declaring("S".repeat(4096), []), ctx, one).queries.length === 1);
  check("256 parameters are refused",
    refusal(declaring("S", new Array(256).fill(1)), one) ===
      "db.query: 256 parameters; the most is 255 (parameters_max)");
  check("255 parameters are learned",
    capturePrefetch(declaring("S", new Array(255).fill(1)), ctx, one)
      .queries[0].params.length === 255);
  let stack = "";
  try {
    capturePrefetch((_m: any, db: any) => ({ a: db.queryAll("") }), ctx,
      [{ key: "a", mode: "queryAll" }]);
  } catch (e) {
    stack = String((e as Error).stack);
  }
  check("the refusal's stack starts at the prefetch",
    (stack.split("\n")[1] ?? "").includes("prefetch_capture_test.ts"), stack);
}

if (failed > 0) {
  console.error(`\n${failed} prefetch capture test(s) failed.`);
  process.exit(1);
}
console.log("\nAll prefetch capture tests passed.");
