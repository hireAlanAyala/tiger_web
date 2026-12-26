// The limits a handler can meet, as the sidecar holds them; and the
// time each phase is given, the one its CALL carries.
//
// The sidecar (createSidecar, src/sidecar.ts) is run in this process on
// a region the test makes, as the server would, and given CALLs; the
// test reads what it answers. A handler past a limit fails its request
// with a reason that names the limit and the number, and from its own
// line where it can: a write at `db.execute`, a query
// where a prefetch declares it. Nothing is cut and nothing wraps: a
// page that does not fit fails the request, rows that cannot be read
// fail it before the handler runs.
//
// Linux only: the region is a file in /dev/shm.
//
// Run: npx tsx packages/ts/test/sidecar_limits_test.ts

import net from "node:net";
import { existsSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { submittedOf } from "../src/dispatch.ts";
import { status_unknown_max } from "../src/answer.ts";
import { assert } from "../src/assert.ts";
import { createSidecar, type SidecarRegistry } from "../src/sidecar.ts";
import { crcFrame, REGION_OFFSETS } from "../src/shm_layout.ts";
import {
  buildCallFrame, cell_value_max, declarations_max, FailureClass, frame_max,
  operation_context_size, page_max, ItemKind, items_max, ProcessRole, queries_max, HandoffRegion,
  ResultFlag, sql_max, writes_max,
} from "../src/protocol_generated.ts";

if (process.platform !== "linux") {
  console.log("sidecar limits: skipped (the region is a file in /dev/shm, Linux only)");
  process.exit(0);
}

let failed = 0;
function check(name: string, ok: boolean, detail = ""): void {
  if (ok) {
    console.log(`  ${name}: OK`);
  } else {
    failed++;
    console.error(`  ${name}: FAILED ${detail}`);
  }
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const id = "0123456789abcdef0123456789abcdef";
const thisFile = "sidecar_limits_test.ts";

// --- The handlers. What a handle saw, for the tests that ask whether it ran.
let handleRan = false;
let handleSaw: unknown = null;
// What each phase of `time_*` was given as `now`, by phase.
const timeSeen: Record<string, unknown> = {};
const timeQuery = "SELECT ?1 AS now";
// What each phase was given as `visitor` and `user`, by phase.
const whoSeen: Record<string, unknown> = {};
// What each phase drew from its `random`: `id("order")`, by phase.
const randomSeen: Record<string, unknown> = {};
// What `session_answer`'s handle returns.
let sessionReturned: unknown = "ok";
// What `rows_answer`'s handle gives `.expectRows`, one call per entry
// on its one write: none, one, or two (said twice).
let rowsSaid: unknown[] = [];
// What the cron's handle was given, and the session it answers.
let cronSaw: any = null;
let cronSession: unknown = null;
// `ctx.action` as `prefetch_undefined`'s prefetch was given it.
let prefetchAction: unknown = null;
// The page `render_kept`'s render kept.
let keptPage: any = null;
const insert = "INSERT INTO items (id, name) VALUES (?1, ?2)";
const page = (bytes: number) => "x".repeat(bytes);
const writesThen = (count: number, pageBytes: number) => ({
  handle: (_ctx: any, db: any) => {
    for (let i = 0; i < count; i++) db.execute(insert, id, `item ${i}`);
    return "ok";
  },
  render: (_ctx: any, p: any) => p.html(page(pageBytes)),
});

// A prefetch query with one text parameter, and the bytes its
// declarations have besides the parameters' text, for two queries named
// "a" and "b": [query_count] then each [mode][sql_len:2][sql]
// [param_count][tag][text_len:2], then [key_count] and each
// [key_len]["a"][mode].
const declarationSql = "SELECT name FROM items WHERE name = ?1";
const declarationsFixed = 1 + 2 * (1 + 2 + declarationSql.length + 1 + 1 + 2) + 1 + 2 * 3;

// An answer's bytes besides its page, with status "ok" and no writes or
// dispatches: the status (2 + 2), the session change, keep, write
// count, dispatch count and item count (1 each).
const answerNoWrites = 4 + 5;

// The bytes of a page's one html item beside the page: its kind and
// its length (protocol 19).
const pageItemHeader = 1 + 4;

// A helper a handler calls, which reads the machine's clock: the build
// reads the handler's body, not this; the sidecar refuses it at the call.
function stampedAt(): number {
  return Date.now();
}

/** A table as the generated module writes one: no prototype, frozen. */
function table<T>(entries: Record<string, T>): Readonly<Record<string, T>> {
  return Object.freeze(Object.assign(Object.create(null), entries));
}

/** A request has all four phases. The ones a case does not reach: a
 *  route that declines, a prefetch that declares nothing, a skipped
 *  handle, an empty page. */
const requestPhases = { route: () => null, prefetch: () => ({}), handle: null,
  render: (_ctx: any, p: any) => p.html("") };

/** The worker these tests' submitted operations are named by: a worker
 *  is one function, and has no phases. */
const workerName = "notify";
/** The operations it submits: its failure operation first. Each is a
 *  prefetch and a handle, run with no browser. */
const submittedOperations = ["time_submitted", "session_submitted"];
/** A cron is a prefetch and a handle. */
const cronOperations = ["cron_sweep"];

const handlers: Record<string, any> = {
  db_writes_over: writesThen(writes_max + 1, 0),
  // A handle that throws, and one whose assertion fails (caught, which
  // does not keep it from failing): with a limit (db_writes_over) and a
  // CALL not read, a failure of each class.
  throws_handle: {
    handle: () => { throw new TypeError("x is undefined"); },
    render: (_ctx: any, p: any) => p.html("t"),
  },
  asserts_handle: {
    handle: (ctx: any) => {
      try { assert(ctx.id === "no id"); } catch { /* the handle goes on */ }
      return "ok";
    },
    render: (_ctx: any, p: any) => p.html("a"),
  },
  db_writes_at_limit: writesThen(writes_max, 10),
  sql_empty: { handle: (_ctx: any, db: any) => { db.execute(""); return "ok"; } },
  sql_over: { handle: (_ctx: any, db: any) => { db.execute("x".repeat(sql_max + 1)); return "ok"; } },
  // Under the limit in characters, over it in bytes: two bytes each.
  sql_over_in_bytes: {
    handle: (_ctx: any, db: any) => { db.execute("é".repeat(sql_max / 2 + 1)); return "ok"; },
  },
  // A misspelt name, given to SQL: undefined.
  value_undefined: {
    handle: (ctx: any, db: any) => { db.execute(insert, id, ctx.data.nmae); return "ok"; },
  },
  // Names a row and `ctx.prefetched` do not have.
  row_misspelt: {
    handle: (ctx: any) => ctx.prefetched.order.nn ? "ok" : "ok",
  },
  row_misspelt_render: {
    handle: () => "ok",
    render: (ctx: any, p: any) => {
      for (const line of ctx.prefetched.lines) p.html(`<li>${line.nn}</li>`);
    },
  },
  prefetched_misspelt: {
    handle: (ctx: any) => { if (!ctx.prefetched.ordr) return "ok"; return "ok"; },
  },
  value_nan: {
    handle: (_ctx: any, db: any) => { db.execute(insert, id, Number("x")); return "ok"; },
  },
  value_null: {
    handle: (_ctx: any, db: any) => { db.execute(insert, id, null); return "ok"; },
  },
  prefetch_undefined: {
    route: () => ({ id, data: { name: "a" } }),
    prefetch: (ctx: any, db: any) => {
      prefetchAction = ctx.action;
      return { a: db.query(declarationSql, ctx.data.nmae) };
    },
    handle: () => { handleRan = true; return "ok"; },
  },
  params_over: {
    handle: (_ctx: any, db: any) => { db.execute(insert, ...new Array(256).fill(1)); return "ok"; },
  },
  value_over: {
    handle: (_ctx: any, db: any) => {
      db.execute(insert, id, "v".repeat(cell_value_max + 1));
      return "ok";
    },
  },
  value_at_limit: {
    handle: (_ctx: any, db: any) => { db.execute(insert, id, "v".repeat(cell_value_max)); return "ok"; },
  },
  params_at_limit: {
    handle: (_ctx: any, db: any) => { db.execute(insert, ...new Array(255).fill(1)); return "ok"; },
  },
  page_fits: writesThen(0, page_max),
  page_over: writesThen(0, page_max + 1),
  page_over_with_write: writesThen(1, 300 * 1024),
  // Three writes of the largest value leave less than a page's limit.
  page_after_writes: {
    handle: (_ctx: any, db: any) => {
      for (let i = 0; i < 3; i++) db.execute(insert, `${id}${i}`, "v".repeat(cell_value_max));
      return "ok";
    },
    render: (_ctx: any, p: any) => p.html(page(100_000)),
  },
  rows: {
    handle: (ctx: any) => { handleRan = true; handleSaw = ctx.prefetched; return "ok"; },
    render: (_ctx: any, p: any) => p.html("rows"),
  },
  route_body: {
    route: (req: any) => ({ id, data: { s: "x".repeat(Number(req.params.n)) } }),
    handle: () => "ok",
    render: (_ctx: any, p: any) => p.html("ok"),
  },
  prefetch_sql_over: {
    route: () => ({ id, data: {} }),
    prefetch: (_ctx: any, db: any) => ({ a: db.query("x".repeat(sql_max + 1)) }),
  },
  prefetch_params_over: {
    route: () => ({ id, data: {} }),
    prefetch: (_ctx: any, db: any) => ({ a: db.query("SELECT 1", ...new Array(256).fill(1)) }),
  },
  // Two queries whose text parameters are n bytes in all.
  prefetch_declarations: {
    route: (req: any) => ({ id, data: { n: Number(req.params.n) } }),
    prefetch: (ctx: any, db: any) => {
      const n = ctx.data.n as number;
      const first = Math.floor(n / 2);
      return {
        a: db.query(declarationSql, "w".repeat(first)),
        b: db.query(declarationSql, "w".repeat(n - first)),
      };
    },
  },
  // Parameters past the end of the buffer the answer is built in.
  prefetch_declarations_far_over: {
    route: () => ({ id, data: {} }),
    prefetch: (_ctx: any, db: any) => ({
      a: db.query(declarationSql, ...new Array(5).fill("w".repeat(60_000))),
    }),
  },
  prefetch_queries_over: {
    route: () => ({ id, data: {} }),
    prefetch: (_ctx: any, db: any) => {
      const declared: Record<string, unknown> = {};
      for (let i = 0; i <= queries_max; i++) declared[`q${i}`] = db.query("SELECT 1");
      return declared;
    },
  },
  // Phases that return a promise without being written `async`: the
  // build and the load see only the keyword. The handle writes after
  // its first wait, when the request has been answered.
  handle_promise: {
    handle: (_ctx: any, db: any) => Promise.resolve().then(() => {
      db.execute(insert, id, "late");
      return "ok";
    }),
    render: (_ctx: any, p: any) => p.html("page"),
  },
  render_promise: { handle: () => "ok", render: () => Promise.resolve("page") },
  // Phases that reach what they are not given (ambient.ts).
  ambient_handle: { handle: () => (stampedAt() > 0 ? "ok" : "ok"), render: (_ctx: any, p: any) => p.html("page") },
  ambient_caught: {
    handle: (_ctx: any, db: any) => {
      db.execute(insert, id, "caught");
      try { Math.random(); } catch { /* goes on */ }
      return "ok";
    },
    render: (_ctx: any, p: any) => p.html("page"),
  },
  ambient_render: { handle: () => "ok", render: (_ctx: any, p: any) => p.html(String(new Date())) },
  ambient_route: { route: () => ({ id: crypto.randomUUID(), data: {} }), handle: () => "ok" },
  ambient_prefetch: {
    route: () => ({ id, data: {} }),
    prefetch: () => { performance.now(); return {}; },
    handle: () => "ok",
    render: (_ctx: any, p: any) => p.html("page"),
  },
  route_promise: {
    route: () => Promise.resolve({ id, data: {} }),
    handle: () => "ok",
    render: (_ctx: any, p: any) => p.html("page"),
  },
  // Every phase writes down the time it was given; the prefetch passes
  // it to a query as it is.
  time_phases: {
    route: (req: any) => {
      timeSeen.route = req.now;
      whoSeen.route = [req.visitor, req.user];
      randomSeen.route = req.random.id("order");
      return { id, data: {} };
    },
    prefetch: (ctx: any, db: any) => {
      timeSeen.prefetch = ctx.now;
      whoSeen.prefetch = [ctx.visitor, ctx.user];
      randomSeen.prefetch = ctx.random.id("order");
      return { clock: db.query(timeQuery, ctx.now) };
    },
    handle: (ctx: any) => {
      timeSeen.handle = ctx.now;
      whoSeen.handle = [ctx.visitor, ctx.user];
      randomSeen.handle = ctx.random.id("order");
      return "ok";
    },
    render: (ctx: any, p: any) => {
      timeSeen.render = ctx.now;
      whoSeen.render = [ctx.visitor, ctx.user];
      randomSeen.render = ctx.random.id("order");
      p.html("t");
    },
  },
  // A worker: one function, run in a worker process, never here.
  [workerName]: {},
  time_submitted: {
    prefetch: () => ({}),
    handle: (ctx: any) => {
      timeSeen.submitted = ctx.now;
      whoSeen.submitted = [ctx.visitor, ctx.user];
      randomSeen.submitted = ctx.random.id("order");
      return "ok";
    },
  },
  // A handle that answers whatever session the test sets.
  session_answer: {
    handle: () => sessionReturned,
    render: (_ctx: any, p: any) => p.html("s"),
  },
  // A handle of one write, held to the rows the test sets.
  rows_answer: {
    handle: (_ctx: any, db: any) => {
      const write = db.execute(insert, id, "v");
      for (const rows of rowsSaid) write.expectRows(rows);
      return "ok";
    },
    render: (_ctx: any, p: any) => p.html("r"),
  },
  // An operation a worker submits that tries to change a session.
  session_submitted: {
    prefetch: () => ({}),
    handle: () => ({ status: "ok", session: "signOut" }),
  },
  // A cron: a prefetch and a handle, run by the server with no request.
  cron_sweep: {
    prefetch: (ctx: any, db: any) => ({ due: db.query(timeQuery, ctx.now) }),
    handle: (ctx: any) => {
      randomSeen.cron = ctx.random.id("order");
      cronSaw = { ...ctx, prefetched: { ...ctx.prefetched } };
      return cronSession === null ? "ok" : { status: "ok", session: cronSession };
    },
  },
  // A route whose id is the path's, whatever the client wrote there.
  route_id: {
    route: (req: any) => ({ id: req.params.id, data: {} }),
    handle: () => "ok",
    render: (_ctx: any, p: any) => p.html("routed"),
  },
  // Renders that return something: a render writes on page and returns
  // nothing.
  render_object: { handle: () => "ok", render: () => ({ page: "x" }) },
  render_null: { handle: () => "ok", render: () => null },
  render_number: { handle: () => "ok", render: () => 7 },
  render_string: { handle: () => "ok", render: () => "<p>x</p>" },
  render_list: { handle: () => "ok", render: () => ["<p>x</p>"] },
  // One that writes and returns: refused all the same.
  render_both: {
    handle: () => "ok",
    render: (_ctx: any, p: any) => { p.html("<p>x</p>"); return "<p>x</p>"; },
  },
  // One that writes nothing.
  render_nothing: { handle: () => "ok", render: () => undefined },
  // Empty markup is a piece.
  render_empty: { handle: () => "ok", render: (_ctx: any, p: any) => p.html("") },
  // One that passes the limit on pieces and catches it: still refused.
  render_caught: {
    handle: () => "ok",
    render: (_ctx: any, p: any) => {
      try {
        for (let i = 0; i <= items_max; i++) p.html("<p>x</p>");
      } catch { /* goes on */ }
    },
  },
  // One that keeps its page: a call after it returned throws, and the
  // answer is what it wrote while it ran.
  render_kept: {
    handle: () => "ok",
    render: (_ctx: any, p: any) => { keptPage = p; p.html("<p>kept</p>"); },
  },
  // The pieces in the order written, whatever their kind.
  render_order: {
    handle: () => "ok",
    render: (_ctx: any, p: any) => {
      p.sig({ a: 1 });
      p.html("<p id=b>b</p>");
      p.run("c()");
      p.html("<p id=d>d</p>");
    },
  },
};

const phases = table<any>(Object.fromEntries(Object.entries(handlers).map(([name, entry]) => [
  name,
  name === workerName || submittedOperations.includes(name) || cronOperations.includes(name)
    ? entry : { ...requestPhases, ...entry },
])));

const OperationValues: Record<string, number> = {};
Object.keys(handlers).forEach((name, index) => { OperationValues[name] = index + 1; });

const workers = table({
  [workerName]: {
    fn: async () => {}, timeout_ms: 30_000, failed: submittedOperations[0],
    operations: submittedOperations.slice(1),
  },
});

const registry: SidecarRegistry = {
  phases,
  routeTable: [
    { method: "post", pattern: "/body/:n", operation: "route_body", query_params: [] },
    { method: "post", pattern: "/sql", operation: "prefetch_sql_over", query_params: [] },
    { method: "post", pattern: "/undefined", operation: "prefetch_undefined", query_params: [] },
    { method: "post", pattern: "/params", operation: "prefetch_params_over", query_params: [] },
    {
      method: "post", pattern: "/declarations/:n", operation: "prefetch_declarations",
      query_params: [],
    },
    {
      method: "post", pattern: "/far", operation: "prefetch_declarations_far_over",
      query_params: [],
    },
    { method: "post", pattern: "/queries", operation: "prefetch_queries_over", query_params: [] },
    { method: "post", pattern: "/promise", operation: "route_promise", query_params: [] },
    { method: "post", pattern: "/ambient-route", operation: "ambient_route", query_params: [] },
    {
      method: "post", pattern: "/ambient-prefetch", operation: "ambient_prefetch",
      query_params: [],
    },
    { method: "post", pattern: "/time", operation: "time_phases", query_params: [] },
    { method: "post", pattern: "/ids/:id", operation: "route_id", query_params: [] },
  ],
  prefetchKeyMap: table({
    rows: [{ key: "a", mode: "query" }, { key: "b", mode: "queryAll" }],
    row_misspelt: [{ key: "order", mode: "query" }],
    row_misspelt_render: [{ key: "lines", mode: "queryAll" }],
    prefetched_misspelt: [{ key: "order", mode: "query" }],
    prefetch_sql_over: [{ key: "a", mode: "query" }],
    prefetch_params_over: [{ key: "a", mode: "query" }],
    prefetch_undefined: [{ key: "a", mode: "query" }],
    prefetch_declarations: [{ key: "a", mode: "query" }, { key: "b", mode: "query" }],
    prefetch_declarations_far_over: [{ key: "a", mode: "query" }],
    prefetch_queries_over: Array.from({ length: queries_max + 1 }, (_, i) =>
      ({ key: `q${i}`, mode: "query" as const })),
    time_phases: [{ key: "clock", mode: "query" }],
    cron_sweep: [{ key: "due", mode: "queryAll" }],
  }),
  // `route_body` and `route_id` take one trip when the server sends
  // their route: they have no queries for the server to run first. `time_phases`' one
  // query has one parameter, the operation's time.
  prefetchParams: table({
    prefetch_undefined: [{ params: [{ source: "body_field", field: "nmae" }] }],
    route_body: [], route_id: [], time_phases: [{ params: [{ source: "now" }] }],
  }),
  OperationValues: table(OperationValues),
  // A project's own body limit (`body_max` in .tigerweb), not the default.
  bodyMax: 5_000,
  crons: table({ cron_sweep: 60_000 }),
  workerFunctions: workers,
  submitted: submittedOf(workers),
  statuses: table(Object.fromEntries(Object.keys(handlers).filter((name) => name !== workerName)
    .map((name) => [name, name === "session_answer" ? ["held", "ok"] : ["ok"]]))),
  // The build the table is of, as the generated module gives it.
  buildDigest: 0xd16e57n << 64n | 0xb0b1dn,
};

// --- The region, as the server makes it: one slot of frame_max each way,
// under rule H (shm_layout.json, handoff_region).
const slotPair = HandoffRegion.blockSize + frame_max * 2;
const regionSize = HandoffRegion.regionHeaderSize + slotPair;
const shmName = `tiger-sdk-limits-test-${process.pid}`;
const shmFile = `/dev/shm/${shmName}`;
{
  const header = Buffer.alloc(regionSize);
  header.writeUInt16LE(1, REGION_OFFSETS.SLOT_COUNT);
  header.writeUInt32LE(frame_max, REGION_OFFSETS.FRAME_MAX);
  writeFileSync(shmFile, header);
}
const arch = ({ arm64: "aarch64", x64: "x86_64" } as Record<string, string>)[process.arch];
const addon = createRequire(import.meta.url)(`../native/dist/${arch}-linux/shm.node`);
const region: Buffer = addon.mmapShm(`/${shmName}`, regionSize);
const slot = HandoffRegion.regionHeaderSize;
let assignmentNext = HandoffRegion.assignmentFirst;

// The control socket: the sidecar names its process in READY, and runs
// only the CALLs that name it.
const socketPath = join(tmpdir(), `tiger-sdk-limits-test-${process.pid}.sock`);
if (existsSync(socketPath)) unlinkSync(socketPath);
const processId = await new Promise<bigint>((resolve) => {
  const server = net.createServer((connection) => {
    let received = Buffer.alloc(0);
    connection.on("data", (data) => {
      received = Buffer.concat([received, data]);
      // [len:4 BE][crc:4][tag:1][version:2][checksum:4][process:8 BE]
      // [handlers_fingerprint:16 BE][build_digest:16 BE][role:1]
      if (received.length >= 8 + 48) {
        check("READY is 48 bytes", received.readUInt32BE(0) === 48 && received.length === 8 + 48);
        check("READY names the process a requests process",
          received[8 + 47] === ProcessRole.requests);
        check("READY names the process by the id it was started with",
          received.readBigUInt64BE(8 + 7) === 0x5eed_0001n);
        check("READY carries the handlers' fingerprint it was given",
          received.readBigUInt64BE(8 + 15) === 0xfeedn && received.readBigUInt64BE(8 + 23) === 0xf00dn);
        check("READY carries the build's digest of its generated table",
          received.readBigUInt64BE(8 + 31) === 0xd16e57n &&
            received.readBigUInt64BE(8 + 39) === 0xb0b1dn);
        resolve(received.readBigUInt64BE(8 + 7));
      }
    });
  });
  server.listen(socketPath, () =>
    createSidecar(shmName, socketPath, registry, 0xfeedn << 64n | 0xf00dn, 0x5eed_0001n));
});

let requestId = 100n;

/** The time `call` gives every CALL: milliseconds since the epoch. */
const callNowMs = 1_765_000_000_123;

/** Who is asking, as a CALL names them: ids of 16 bytes little-endian. */
interface Who { visitor: bigint; user: bigint }
/** A request's: a visitor, and a user signed in. */
const requestWho: Who = { visitor: 0xf1n << 120n | 0xabn, user: 7n };
const requestVisitorHex = "f10000000000000000000000000000ab";
const requestUserHex = "00000000000000000000000000000007";
/** A submitted operation's run's and a cron's run's: nobody. */
const noBrowser: Who = { visitor: 0n, user: 0n };

/** The seed `call` gives every CALL: the vectors' (random_vectors.json),
 *  so that what a phase draws can be read there. */
const randomVectors = JSON.parse(readFileSync(
  new URL("../../vectors/random_vectors.json", import.meta.url), "utf-8"));
const callSeed: Uint8Array = Buffer.from(randomVectors.seed, "hex");
const orderId: string = randomVectors.id.find((v: any) => v.name === "order").id;

/** The context a CALL's args begin with:
 *  [now_ms: u64 BE][visitor: 16 LE][user: 16 LE][seed: 32]. */
function timed(
  nowMs: bigint, args: Uint8Array, who: Who = requestWho, seed: Uint8Array = callSeed,
): Uint8Array {
  const out = Buffer.alloc(operation_context_size + args.length);
  out.writeBigUInt64BE(nowMs, 0);
  for (let i = 0; i < 16; i++) {
    out[8 + i] = Number((who.visitor >> BigInt(8 * i)) & 0xffn);
    out[24 + i] = Number((who.user >> BigInt(8 * i)) & 0xffn);
  }
  out.set(seed, 40);
  out.set(args, operation_context_size);
  return out;
}

/** Give the sidecar a CALL, at `callNowMs`, and wait for its answer: a
 *  request's unless `who` says otherwise. */
async function call(
  name: string, args: Uint8Array, who: Who = requestWho,
): Promise<{ flag: number; data: Uint8Array }> {
  return callRaw(name, timed(BigInt(callNowMs), args, who));
}

/** Give the sidecar a CALL whose args are exactly these, time and all. */
async function callRaw(name: string, args: Uint8Array): Promise<{ flag: number; data: Uint8Array }> {
  requestId += 1n;
  // Publish, as the server does: the frame, its length and CRC, owner,
  // then the assignment.
  const request = region.subarray(slot + HandoffRegion.requestAreaOffset);
  const length = buildCallFrame(request, requestId, name, args);
  region.writeUInt32LE(length, slot + HandoffRegion.requestLen);
  region.writeUInt32LE(crcFrame(length, request), slot + HandoffRegion.requestCrc);
  region.writeBigUInt64LE(processId, slot + HandoffRegion.owner);
  const assignment = assignmentNext;
  assignmentNext += HandoffRegion.assignmentStep;
  region.writeBigUInt64LE(assignment, slot + HandoffRegion.assignment);
  const finished = () => region.readBigUInt64LE(slot + HandoffRegion.done) === assignment;
  for (let i = 0; i < 2000; i++) {
    if (finished()) break;
    await new Promise((resolve) => setTimeout(resolve, 1));
  }
  if (!finished()) throw new Error(`no answer to ${name}`);
  const responseLength = region.readUInt32LE(slot + HandoffRegion.responseLen);
  const response = Buffer.from(region.subarray(
    slot + HandoffRegion.requestAreaOffset + frame_max,
    slot + HandoffRegion.requestAreaOffset + frame_max + responseLength));
  // The slot is the server's again.
  region.writeBigUInt64LE(0n, slot + HandoffRegion.assignment);
  if (responseLength === 0) throw new Error(`${name} was finished with nothing`);
  if (response.readBigUInt64BE(1) !== requestId) throw new Error(`answer to another request`);
  return { flag: response[9], data: Uint8Array.from(response.subarray(10)) };
}

/** handle_render args: the route already ran (no route section). */
function handleRenderArgs(operation: string, rowSetCount: number, rowSets: Uint8Array[]): Uint8Array {
  const rows = Buffer.concat(rowSets);
  const args = Buffer.alloc(2 + 16 + 2 + 2 + 2 + 1 + rows.length);
  let pos = 0;
  args.writeUInt16BE(OperationValues[operation], pos); pos += 2;
  pos += 16; // id: zero
  pos += 2 + 2 + 2; // route, params, body: none
  args[pos] = rowSetCount; pos += 1;
  rows.copy(args, pos);
  return args;
}

/** A row set of one row: one column `n`, an integer. */
function rowSetInteger(name: string, value: number): Buffer {
  const set = Buffer.alloc(2 + 2 + name.length + 4 + 1 + 8);
  let pos = set.writeUInt16BE(1, 0);
  pos = set.writeUInt16BE(name.length, pos);
  pos += set.write(name, pos);
  pos = set.writeUInt32BE(1, pos);
  set[pos] = 0x01; pos += 1;
  set.writeBigInt64LE(BigInt(value), pos);
  return set;
}

/** A row set of one row whose value has a tag that is no type. (A
 *  value longer than a value may be can no longer be said: the limit
 *  is what its two-byte length can say.) */
function rowSetUnreadable(): Buffer {
  const set = Buffer.alloc(2 + 2 + 1 + 4 + 1 + 8, 0x61);
  let pos = set.writeUInt16BE(1, 0);
  pos = set.writeUInt16BE(1, pos);
  pos += set.write("t", pos);
  pos = set.writeUInt32BE(1, pos);
  set[pos] = 0x09;
  return set;
}

/** route_prefetch args: [method:1][path_len:2 BE][path][body_len:2 BE][body]. */
function routePrefetchArgs(path: string): Uint8Array {
  const pathBytes = encoder.encode(path);
  const args = Buffer.alloc(1 + 2 + pathBytes.length + 2);
  args[0] = 2; // post
  args.writeUInt16BE(pathBytes.length, 1);
  args.set(pathBytes, 3);
  return args;
}

/** handle_render args for one trip: the server sends the request for
 *  `route` to run, with the parameters of no queries, and no body. */
function handleRenderRoutedArgs(operation: string, path: string): Uint8Array {
  return handleRenderRoutedWith(operation, path, Uint8Array.of(0), []);
}

/** handle_render args for one trip, with the parameters the server gave
 *  its queries ([query_count] then each [param_count][params]) and the
 *  row sets it read with them. */
function handleRenderRoutedWith(
  operation: string, path: string, params: Uint8Array, rowSets: Uint8Array[],
): Uint8Array {
  const pathBytes = encoder.encode(path);
  const rows = Buffer.concat(rowSets);
  const args = Buffer.alloc(
    2 + 16 + 2 + 1 + pathBytes.length + 2 + params.length + 2 + 1 + rows.length);
  let pos = 0;
  args.writeUInt16BE(OperationValues[operation], pos); pos += 2;
  pos += 16; // id: zero
  args.writeUInt16BE(1 + pathBytes.length, pos); pos += 2;
  args[pos] = 2; pos += 1; // post
  args.set(pathBytes, pos); pos += pathBytes.length;
  args.writeUInt16BE(params.length, pos); pos += 2;
  args.set(params, pos); pos += params.length;
  pos += 2; // body: none
  args[pos] = rowSets.length; pos += 1;
  rows.copy(args, pos);
  return args;
}

/** submitted_prefetch args: [operation:2][id:16][body_len:2][body]. */
function submittedPrefetchArgs(operation: string, body: string): Uint8Array {
  const bodyBytes = encoder.encode(body);
  const args = Buffer.alloc(2 + 16 + 2 + bodyBytes.length);
  let pos = args.writeUInt16BE(OperationValues[operation], 0);
  pos += 16; // id: zero
  pos = args.writeUInt16BE(bodyBytes.length, pos);
  args.set(bodyBytes, pos);
  return args;
}

/** A submitted operation's handle_render: no route section, its prefetch's
 *  row sets (none), and no browser. */
async function submittedRun(
  operation: string, who: Who = noBrowser, nowMs = BigInt(callNowMs), seed = callSeed,
): Promise<{ flag: number; data: Uint8Array }> {
  return callRaw("handle_render", timed(nowMs, handleRenderArgs(operation, 0, []), who, seed));
}

/** A query parameter of type integer, as the row format writes it:
 *  [tag 0x01][i64 LE]. */
function integerParam(value: number): Buffer {
  const param = Buffer.alloc(1 + 8);
  param[0] = 0x01;
  param.writeBigInt64LE(BigInt(value), 1);
  return param;
}

async function handle(operation: string) {
  return call("handle_render", handleRenderArgs(operation, 0, []));
}

/** A failure's text, after its class (protocol 26). */
function failure(answer: { flag: number; data: Uint8Array }): string {
  return answer.flag === ResultFlag.failure
    ? decoder.decode(answer.data.subarray(1)) : `(flag ${answer.flag})`;
}

/** A failure's class, by its name (failure.ts), or what the answer is. */
function failureClass(answer: { flag: number; data: Uint8Array }): string {
  if (answer.flag !== ResultFlag.failure) return `(flag ${answer.flag})`;
  const name = Object.entries(FailureClass).find(([, value]) => value === answer.data[0]);
  return name === undefined ? `(class ${answer.data[0]})` : name[0];
}

/** The write count of a successful handle answer with status "ok". */
function writeCount(answer: { flag: number; data: Uint8Array }): number {
  return answer.flag === ResultFlag.success ? answer.data[2 + 2 + 2] : -1;
}

// --- Writes: at most writes_max, counted at the call.
{
  const overDb = failure(await handle("db_writes_over"));
  check("db.execute: the 22nd write fails the request",
    overDb.includes(`db.execute: a handle makes at most ${writes_max} writes (writes_max); ` +
      "this would be write 22"), overDb);
  check("db.execute: from the handler's own line", overDb.includes(thisFile), overDb);
  const atLimit = await handle("db_writes_at_limit");
  check("21 writes are answered, and counted 21", writeCount(atLimit) === writes_max,
    `flag ${atLimit.flag}, count ${writeCount(atLimit)}`);
}

// --- A failure's class (protocol 26): a throw, an assertion, a limit
// refused at the call and a CALL not read, each followed by a CALL this
// same process answers as if no failure had come before it (the
// adapters' contract, 2.7: a failed CALL costs its process nothing).
{
  const cases: Array<[string, () => Promise<{ flag: number; data: Uint8Array }>, string,
    (text: string) => boolean]> = [
    ["a throw", () => handle("throws_handle"), "threw",
      (text) => text.startsWith("[handle] .throws_handle: x is undefined")],
    ["an assertion", () => handle("asserts_handle"), "assertion",
      (text) => text.startsWith("[handle] .asserts_handle: assertion failed (") &&
        text.includes(thisFile)],
    ["a limit", () => handle("db_writes_over"), "limit",
      (text) => text.includes("(writes_max)")],
    ["a CALL not read", () => call("handle_render", new Uint8Array(3)), "call_unreadable",
      (text) => text.length > 0],
  ];
  for (const [what, failing, expected, textOk] of cases) {
    const answer = await failing();
    check(`${what}: its class is ${expected}`, failureClass(answer) === expected,
      `${failureClass(answer)} ${failure(answer)}`);
    check(`${what}: its text after the class`, textOk(failure(answer)), failure(answer));
    const next = await handle("db_writes_at_limit");
    check(`${what}: the same process answers the next CALL`,
      writeCount(next) === writes_max, `flag ${next.flag}`);
  }
}

// --- SQL: 1 to sql_max bytes, at the call.
{
  const empty = failure(await handle("sql_empty"));
  check("empty SQL fails the request",
    empty.includes(`db.execute: the SQL is 0 bytes; it is 1 to ${sql_max}`), empty);
  const over = failure(await handle("sql_over"));
  check("SQL over the limit fails the request",
    over.includes(`db.execute: the SQL is ${sql_max + 1} bytes; it is 1 to ${sql_max}`), over);
  check("from the handler's own line", over.includes(thisFile), over);
  const overBytes = failure(await handle("sql_over_in_bytes"));
  check("SQL is measured in bytes, not characters",
    overBytes.includes(`the SQL is ${sql_max + 2} bytes`), overBytes);
}

// --- Parameters: at most 255, before their count is a byte.
{
  const over = failure(await handle("params_over"));
  check("256 parameters fail the request",
    over.includes("db.execute: 256 parameters; the most is 255"), over);
  const atLimit = await handle("params_at_limit");
  // After the status (2 + "ok"), the session, keep and write count,
  // and the write's rows (kind and count, 5).
  const sqlLength = new DataView(atLimit.data.buffer).getUint16(2 + 2 + 3 + 5, false);
  const countAt = 2 + 2 + 3 + 5 + 2 + sqlLength;
  check("255 parameters are answered, and counted 255",
    atLimit.flag === ResultFlag.success && atLimit.data[countAt] === 255,
    `flag ${atLimit.flag}, count ${atLimit.data[countAt]}`);
}

// --- A value: at most cell_value_max bytes, the one limit read or written.
{
  const over = failure(await handle("value_over"));
  check("a text parameter one byte over the limit fails the request at the call",
    over.includes(`db.execute: parameter 2 is text of ${cell_value_max + 1} bytes; ` +
      `the most is ${cell_value_max}`), over);
  check("from the handler's own line", over.includes(thisFile), over);
  const atLimit = await handle("value_at_limit");
  check("a text parameter at the limit is answered", atLimit.flag === ResultFlag.success,
    `flag ${atLimit.flag}`);
}

// --- The page: whole, or the request fails.
{
  const fits = await handle("page_fits");
  check("a page of what a response carries (page_max) is sent whole",
    fits.flag === ResultFlag.success &&
      fits.data.length === answerNoWrites + pageItemHeader + page_max,
    `flag ${fits.flag}, ${fits.data.length} bytes`);
  const over = failure(await handle("page_over"));
  check("a page one byte over fails the request, with its size and the limit",
    over.includes(`[render] .page_over: page.html(markup): the page's markup would be ` +
      `${page_max + 1} bytes; the most a response carries is ${page_max}`), over);
  const withWrite = failure(await handle("page_over_with_write"));
  check("with writes, the request fails all the same (no write is sent)",
    withWrite.includes(`[render] .page_over_with_write: page.html(markup): the page's markup ` +
      `would be ${300 * 1024} bytes; the most a response carries is ${page_max}`), withWrite);
  const afterWrites = failure(await handle("page_after_writes"));
  check("a page under the limit that the writes leave no room for fails the request",
    afterWrites.includes(`[render] .page_after_writes: its items are 100005 bytes, and the ` +
      `answer has room for `), afterWrites);
}

// --- Rows: every row set read, or the handler does not run.
{
  handleRan = false;
  const fine = await call("handle_render",
    handleRenderArgs("rows", 2, [rowSetInteger("n", 7), rowSetInteger("n", 8)]));
  check("rows that can be read reach the handler",
    fine.flag === ResultFlag.success && JSON.stringify(handleSaw) === '{"a":{"n":7},"b":[{"n":8}]}',
    JSON.stringify(handleSaw));

  handleRan = false;
  const unreadable = failure(await call("handle_render",
    handleRenderArgs("rows", 2, [rowSetInteger("n", 7), rowSetUnreadable()])));
  check("a row set that cannot be read fails the request",
    unreadable.includes('.rows: the rows of "b" (row set 2 of 2) could not be read'), unreadable);
  check("and the handler does not run", handleRan === false);

  handleRan = false;
  const missing = failure(await call("handle_render",
    handleRenderArgs("rows", 1, [rowSetInteger("n", 7)])));
  check("row sets missing fail the request",
    missing.includes(".rows: the server sent 1 row sets for the 2 queries of its prefetch"), missing);
  check("and the handler does not run", handleRan === false);
}

// --- A name a row or `ctx.prefetched` does not have (rows_test.ts):
// from the handle and from the render, at the developer's line.
{
  for (const [operation, phase, words] of [
    ["row_misspelt", "handle", 'the row of "order" has no column "nn"; it has n'],
    ["row_misspelt_render", "render", 'a row of "lines" has no column "nn"; it has n'],
    ["prefetched_misspelt", "handle", 'ctx.prefetched has no query "ordr"; it has order'],
  ]) {
    const said = failure(await call("handle_render",
      handleRenderArgs(operation, 1, [rowSetInteger("n", 7)])));
    check(`${operation} fails the action, naming what is there`,
      said.startsWith(`[${phase}] .${operation}: ${words}`) && said.includes(thisFile), said);
  }
}

// --- The route body: at most the project's limit (`bodyMax`, the
// server's `body_max`), on two trips and on one alike, never cut.
{
  const max = registry.bodyMax!;
  const refused = `[route] .route_body: route returned data of ${max + 1} bytes of JSON; ` +
    `the most is ${max} (raise it with body_max in .tigerweb, at most 65535)`;
  // {"s":"<n>"} is the n characters and 8 more.
  const fits = await call("route_prefetch", routePrefetchArgs(`/body/${max - 8}`));
  const fitsLength = fits.flag === ResultFlag.success
    ? new DataView(fits.data.buffer).getUint16(2 + 16, false) : -1;
  check(`two trips: a body of ${max} bytes is sent, with its length`, fitsLength === max,
    `${fitsLength}`);
  const over = failure(await call("route_prefetch", routePrefetchArgs(`/body/${max - 7}`)));
  check(`two trips: a body of ${max + 1} bytes fails the request`, over.includes(refused), over);
  const oneFits = await call("handle_render", handleRenderRoutedArgs("route_body", `/body/${max - 8}`));
  check(`one trip: a body of ${max} bytes is handled`, oneFits.flag === ResultFlag.success,
    failure(oneFits));
  const oneOver = failure(
    await call("handle_render", handleRenderRoutedArgs("route_body", `/body/${max - 7}`)));
  check(`one trip: a body of ${max + 1} bytes fails the request`, oneOver.includes(refused), oneOver);
}

// --- A prefetch's queries: checked where they are declared.
{
  const sql = failure(await call("route_prefetch", routePrefetchArgs("/sql")));
  check("prefetch SQL over the limit fails the request",
    sql.includes(`[prefetch] .prefetch_sql_over: db.query: the SQL is ${sql_max + 1} bytes; ` +
      `it is 1 to ${sql_max}`), sql);
  check("from the prefetch's own line", sql.includes(thisFile), sql);
  const params = failure(await call("route_prefetch", routePrefetchArgs("/params")));
  check("256 prefetch parameters fail the request",
    params.includes("db.query: 256 parameters; the most is 255"), params);
}

// --- A value that would be stored as NULL and nobody told: undefined,
// what a misspelt name reads as, and NaN. Refused where it is given.
{
  const handled = failure(await call("handle_render", handleRenderArgs("value_undefined", 0, [])));
  check("undefined given to a write fails the action, naming the value and the SQL",
    handled.startsWith("[handle] .value_undefined: db.execute: ?2 is undefined, as a misspelt " +
      `name is; write null if empty is meant. The SQL: ${insert}`), handled);
  check("from the handle's own line", handled.includes(thisFile), handled);
  const nan = failure(await call("handle_render", handleRenderArgs("value_nan", 0, [])));
  check("so does NaN", nan.includes("db.execute: ?2 is NaN, which SQLite would store as NULL"),
    nan);
  const nulled = await call("handle_render", handleRenderArgs("value_null", 0, []));
  check("null is NULL", nulled.flag === ResultFlag.success, failure(nulled));

  // A prefetch, on two trips and on one, where the server had sent NULL
  // for the field it did not find: the same refusal, and no handle run.
  const said = `[prefetch] .prefetch_undefined: db.query: ?1 is undefined, as a misspelt name ` +
    `is; write null if empty is meant. The SQL: ${declarationSql}`;
  handleRan = false;
  const two = failure(await call("route_prefetch", routePrefetchArgs("/undefined")));
  check("undefined given to a prefetch's query fails the action, on two trips",
    two.startsWith(said) && two.includes(thisFile), two);
  check("a prefetch run on its own trip is given ctx.action",
    prefetchAction === "prefetch_undefined", String(prefetchAction));
  const one = failure(await call("handle_render", handleRenderRoutedWith("prefetch_undefined",
    "/undefined", Uint8Array.of(1, 1, 0x05), [rowSetInteger("name", 1)])));
  check("and on one", one.startsWith(said) && one.includes(thisFile), one);
  check("and no handle ran", !handleRan);
}

// --- A prefetch's declarations: at most declarations_max bytes encoded,
// at most queries_max queries.
{
  const texts = declarations_max - declarationsFixed;
  const fits = await call("route_prefetch", routePrefetchArgs(`/declarations/${texts}`));
  // The route result: operation, id, body_len, then the body.
  const bodyLength = fits.flag === ResultFlag.success
    ? new DataView(fits.data.buffer, fits.data.byteOffset).getUint16(2 + 16, false) : -1;
  const declared = fits.data.length - (2 + 16 + 2 + bodyLength);
  check("declarations of declarations_max bytes are sent whole",
    fits.flag === ResultFlag.success && declared === declarations_max,
    `flag ${fits.flag} ${failure(fits)}, ${declared} bytes`);
  const over = failure(await call("route_prefetch", routePrefetchArgs(`/declarations/${texts + 1}`)));
  check("declarations one byte over fail the request, with their size and the limit",
    over.includes(`[prefetch] .prefetch_declarations: its declarations (queries and names) are ` +
      `${declarations_max + 1} bytes; the most is ${declarations_max}`), over);
  const far = failure(await call("route_prefetch", routePrefetchArgs("/far")));
  check("declarations past the buffer fail the request, with the limit",
    far.includes("[prefetch] .prefetch_declarations_far_over: its declarations (queries and " +
      `names) are more than `) && far.includes(`bytes; the most is ${declarations_max}`), far);
  const queries = failure(await call("route_prefetch", routePrefetchArgs("/queries")));
  check(`the ${queries_max + 1}th query fails the request`,
    queries.includes(`more than ${queries_max} queries declared`), queries);
}

// --- The operation's time: every phase is given the one its CALL
// carries, a number of milliseconds, the same on one trip or two.
{
  const t1 = callNowMs + 1_000;
  const clear = () => { for (const key of Object.keys(timeSeen)) delete timeSeen[key]; };

  // Two trips: route and prefetch in the first CALL, handle and render
  // in the second, each CALL carrying the operation's one time.
  clear();
  const routed = await callRaw("route_prefetch", timed(BigInt(t1), routePrefetchArgs("/time")));
  check("two trips: route is given the CALL's time", timeSeen.route === t1, `${timeSeen.route}`);
  check("two trips: prefetch is given it as ctx.now", timeSeen.prefetch === t1,
    `${timeSeen.prefetch}`);
  const declared = Buffer.from(routed.data);
  check("two trips: the prefetch's query has it as its parameter, an integer",
    routed.flag === ResultFlag.success && declared.indexOf(integerParam(t1)) > 0,
    `flag ${routed.flag} ${failure(routed)}`);
  const handled = await callRaw("handle_render",
    timed(BigInt(t1), handleRenderArgs("time_phases", 1, [rowSetInteger("now", t1)])));
  check("two trips: handle is given it as ctx.now", timeSeen.handle === t1, `${timeSeen.handle}`);
  check("two trips: render is given it as ctx.now", timeSeen.render === t1, `${timeSeen.render}`);
  check("two trips: handled", handled.flag === ResultFlag.success, failure(handled));
  check("it is a number, not a bigint or a Date", typeof timeSeen.handle === "number");

  // One trip: the server ran the query with the time it put in the CALL.
  const t2 = callNowMs + 2_000;
  clear();
  const params = Buffer.concat([Uint8Array.of(1, 1), integerParam(t2)]);
  const one = await callRaw("handle_render", timed(BigInt(t2),
    handleRenderRoutedWith("time_phases", "/time", params, [rowSetInteger("now", t2)])));
  check("one trip: handled", one.flag === ResultFlag.success, failure(one));
  check("one trip: route, handle and render are all given the CALL's time",
    timeSeen.route === t2 && timeSeen.handle === t2 && timeSeen.render === t2,
    JSON.stringify(timeSeen));
  // A query the server ran at another time is for another moment: its
  // rows are refused, and the sidecar declares the query again.
  clear();
  const stale = Buffer.concat([Uint8Array.of(1, 1), integerParam(t2 - 1)]);
  const refused = await callRaw("handle_render", timed(BigInt(t2),
    handleRenderRoutedWith("time_phases", "/time", stale, [rowSetInteger("now", t2 - 1)])));
  check("one trip: rows the server read at another time are refused (two trips)",
    refused.flag === ResultFlag.rerouted && timeSeen.handle === undefined,
    `flag ${refused.flag}`);

  // An operation a worker submits: its own CALL's time.
  const t3 = callNowMs + 3_000;
  clear();
  const completed = await submittedRun("time_submitted", noBrowser, BigInt(t3));
  check("a submitted operation's handle is given its CALL's time", timeSeen.submitted === t3,
    `flag ${completed.flag} ${failure(completed)} ${timeSeen.submitted}`);

  // A CALL with no time, or one that is not a time, runs no phase.
  clear();
  const zero = failure(await callRaw("handle_render",
    timed(0n, handleRenderArgs("time_phases", 1, [rowSetInteger("now", 0)]))));
  check("a time of zero fails the CALL", zero.includes("not a time"), zero);
  const past = failure(await callRaw("handle_render", timed(BigInt(Number.MAX_SAFE_INTEGER) + 1n,
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", 0)]))));
  check("a time past 2^53 ms fails the CALL", past.includes("not a time"), past);
  const short = failure(await callRaw("handle_render", new Uint8Array(39)));
  check("args too short for a context fail the CALL", short.includes("has no context"), short);
  check("and no phase ran", Object.keys(timeSeen).length === 0, JSON.stringify(timeSeen));
}

// --- The operation's randomness: every phase draws from the seed its
// CALL carries, the same values on one trip or two, and the values the
// framework's vectors give for that seed.
{
  const clear = () => { for (const key of Object.keys(randomSeen)) delete randomSeen[key]; };
  const otherSeed = Buffer.from(callSeed);
  otherSeed[31] ^= 0xff;

  // Two trips: route and prefetch in one CALL, handle and render in the next.
  clear();
  const routed = await call("route_prefetch", routePrefetchArgs("/time"));
  check("random, two trips: route_prefetch answered", routed.flag === ResultFlag.success,
    failure(routed));
  const handled = await call("handle_render",
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", callNowMs)]));
  check("random, two trips: handle_render answered", handled.flag === ResultFlag.success,
    failure(handled));
  for (const phase of ["route", "prefetch", "handle", "render"]) {
    check(`random: ${phase} draws the vectors' id("order") for the CALL's seed`,
      randomSeen[phase] === orderId, `${randomSeen[phase]} not ${orderId}`);
  }

  // One trip, another seed: route, handle and render agree, on another value.
  clear();
  const params = Buffer.concat([Uint8Array.of(1, 1), integerParam(callNowMs)]);
  const one = await callRaw("handle_render", timed(BigInt(callNowMs),
    handleRenderRoutedWith("time_phases", "/time", params, [rowSetInteger("now", callNowMs)]),
    requestWho, otherSeed));
  check("random, one trip: handled", one.flag === ResultFlag.success, failure(one));
  check("random, one trip: route, handle and render draw one value",
    randomSeen.route === randomSeen.handle && randomSeen.handle === randomSeen.render,
    JSON.stringify(randomSeen));
  check("random: another seed, another value",
    typeof randomSeen.handle === "string" && randomSeen.handle !== orderId,
    JSON.stringify(randomSeen));

  // A submitted operation's run and a cron's run draw from their own
  // CALL's seed.
  const otherId = randomSeen.handle;
  clear();
  const completed = await submittedRun("time_submitted");
  check("random: a submitted operation draws from its CALL's seed",
    randomSeen.submitted === orderId,
    `flag ${completed.flag} ${failure(completed)} ${randomSeen.submitted}`);
  const cron = await callRaw("handle_render", timed(BigInt(callNowMs),
    handleRenderArgs("cron_sweep", 1, [rowSetInteger("now", callNowMs)]), noBrowser, otherSeed));
  check("random: a cron's run draws from its CALL's seed",
    cron.flag === ResultFlag.success && randomSeen.cron === otherId,
    `flag ${cron.flag} ${failure(cron)} ${randomSeen.cron}`);

  // A seed of zeros is no operation's: the CALL fails, and no phase runs.
  clear();
  const unseeded = failure(await callRaw("handle_render", timed(BigInt(callNowMs),
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", callNowMs)]), requestWho,
    new Uint8Array(32))));
  check("random: a seed of zeros fails the CALL", unseeded.includes("seed is all zeros"),
    unseeded);
  check("random: and no phase ran", Object.keys(randomSeen).length === 0,
    JSON.stringify(randomSeen));
}

// --- route, prefetch, handle and render are synchronous. A promise one
// returns is refused: the request fails, as if the function had thrown,
// and nothing it wrote is sent.
{
  const notAsync = "it is not async and waits for nothing";
  const handled = failure(await handle("handle_promise"));
  check("a handle that returns a promise fails the request",
    handled.includes(`[handle] .handle_promise: handle returned a promise; ${notAsync}`),
    handled);
  const rendered = failure(await handle("render_promise"));
  check("a render that returns a promise fails the request",
    rendered.includes(`[render] .render_promise: render returned a promise; ${notAsync}`),
    rendered);
  const routedTwo = failure(await call("route_prefetch", routePrefetchArgs("/promise")));
  check("two trips: a route that returns a promise fails the request",
    routedTwo.includes(`[route] .route_promise: route returned a promise; ${notAsync}`),
    routedTwo);
  const routedOne = failure(
    await call("handle_render", handleRenderRoutedArgs("route_promise", "/promise")));
  check("one trip: a route that returns a promise fails the request",
    routedOne.includes(`[route] .route_promise: route returned a promise; ${notAsync}`),
    routedOne);
  // The late write lands after the answer, in nothing that is sent:
  // the next request's handle starts with no writes.
  await new Promise((resolve) => setTimeout(resolve, 5));
  const after = await handle("db_writes_at_limit");
  check("a late write is not sent with the next request", writeCount(after) === writes_max,
    `count ${writeCount(after)}`);
}

// --- route, prefetch, handle and render are given no clock, randomness,
// outside or waiting of their own (ambient.ts): a handler, or a helper
// it calls, that reaches one fails its request as if it had thrown,
// with what to use instead, and from the line that reached it.
{
  const clock = "which reads the machine's clock: use";
  const handled = failure(await handle("ambient_handle"));
  check("a helper of a handle that reads the clock fails the request",
    handled.startsWith(`[handle] .ambient_handle: uses \`Date.now()\`, ${clock} \`ctx.now\``),
    handled);
  check("from the helper's line", handled.includes("stampedAt") && handled.includes(thisFile),
    handled);
  const caught = failure(await handle("ambient_caught"));
  check("a refusal the handle caught still fails the request, its write not sent",
    caught.startsWith("[handle] .ambient_caught: uses `Math.random()`"), caught);
  const rendered = failure(await handle("ambient_render"));
  check("a render that reads the clock fails the request",
    rendered.startsWith(`[render] .ambient_render: uses \`new Date()\`, ${clock} \`ctx.now\``),
    rendered);
  const routed = failure(await call("route_prefetch", routePrefetchArgs("/ambient-route")));
  check("a route that draws its own randomness fails the request",
    routed.startsWith("[route] .ambient_route: uses `crypto.randomUUID()`, which is not the " +
      "action's randomness: use `req.random`"), routed);
  const prefetched = failure(await call("route_prefetch", routePrefetchArgs("/ambient-prefetch")));
  check("a prefetch that reads the clock fails the request",
    prefetched.startsWith(
      `[prefetch] .ambient_prefetch: uses \`performance.now()\`, ${clock} \`ctx.now\``),
    prefetched);
  const after = await handle("db_writes_at_limit");
  check("the next request runs as before", writeCount(after) === writes_max,
    `count ${writeCount(after)}`);
}

// --- An id `route` returns that is not one: the route does not match,
// on either trip, and the request is answered as one no route matches.
// Not a failure: the client wrote it.
{
  const valid = "aabbccdd-1122-3344-aabb-ccdd11223344";
  const twoValid = await call("route_prefetch", routePrefetchArgs(`/ids/${valid}`));
  check("two trips: a route's id is read", twoValid.flag === ResultFlag.success,
    failure(twoValid));
  const oneValid = await call("handle_render", handleRenderRoutedArgs("route_id", `/ids/${valid}`));
  check("one trip: a route's id is read", oneValid.flag === ResultFlag.success, failure(oneValid));
  for (const bad of ["ff", "a".repeat(31), "a".repeat(33), "AABBCCDD11223344AABBCCDD11223344"]) {
    const two = await call("route_prefetch", routePrefetchArgs(`/ids/${bad}`));
    check(`two trips: id ${bad} is a route that does not match`,
      two.flag === ResultFlag.route_declined, failure(two));
    const one = await call("handle_render", handleRenderRoutedArgs("route_id", `/ids/${bad}`));
    check(`one trip: id ${bad} is a route that does not match`,
      one.flag === ResultFlag.route_declined, failure(one));
  }
}

// --- A render writes its answer on page and returns nothing. A value
// it returns fails the request, as a promise does: nothing is made into
// text, and what it wrote is not sent.
{
  const writes = "a render writes its answer on its second parameter, page, and returns nothing";
  for (const [name, said] of [
    ["render_object", "object"], ["render_null", "null"], ["render_number", "number"],
    ["render_string", "a string"], ["render_list", "a list"], ["render_both", "a string"],
  ]) {
    const refused = failure(await handle(name));
    check(`a render that returns ${said} fails the request`, refused.includes(
      `[render] .${name}: render returned ${said}; ${writes}`), refused);
  }
  const listed = failure(await handle("render_list"));
  check("a list is said in the page's words", listed.includes(
    "html(...), signals(...) and js(...) in a list are page.html(...), page.sig(...) and " +
    "page.run(...)"), listed);
  const nothing = failure(await handle("render_nothing"));
  check("a render that writes nothing fails the request", nothing.includes(
    "[render] .render_nothing: the render wrote nothing on page"), nothing);
  const empty = await handle("render_empty");
  check("empty markup is a piece", empty.flag === ResultFlag.success, failure(empty));
  const caught = failure(await handle("render_caught"));
  check("a limit the render caught still fails the request", caught.includes(
    `[render] .render_caught: page.html(markup): piece ${items_max + 1} of the page; a render ` +
    `writes at most ${items_max} pieces`), caught);
  const kept = await handle("render_kept");
  check("a render that keeps its page is answered", kept.flag === ResultFlag.success,
    failure(kept));
  let late = "";
  try {
    keptPage.html("<p>late</p>");
  } catch (e: any) {
    late = String(e?.message);
  }
  check("a call on the page after the render returned throws",
    late.includes("page.html(markup): called after the render returned"), late);
  const order = await handle("render_order");
  check("written in order: answered", order.flag === ResultFlag.success, failure(order));
  // The items are the end of the answer: [count][kind][len:4 BE][bytes]...
  const pieces: [number, string][] = [
    [ItemKind.signals, '{"a":1}'], [ItemKind.html, "<p id=b>b</p>"],
    [ItemKind.js, '{"code":"c()","values":{}}'], [ItemKind.html, "<p id=d>d</p>"],
  ];
  const tail: number[] = [pieces.length];
  for (const [kind, text] of pieces) {
    const bytes = new TextEncoder().encode(text);
    tail.push(kind, 0, 0, 0, bytes.length, ...bytes);
  }
  const end = Array.from(order.data.subarray(order.data.length - tail.length));
  check("written in order: the pieces, kinds and bytes, in the order written",
    end.join() === tail.join(), end);
}

// --- Who is asking: every phase of a request is given the CALL's
// visitor and user, as 32 hex characters; an operation a worker submits
// is given null.
{
  for (const key of Object.keys(whoSeen)) delete whoSeen[key];
  const routed = await call("route_prefetch", routePrefetchArgs("/time"));
  check("route_prefetch: answered", routed.flag === ResultFlag.success, failure(routed));
  const handled = await call("handle_render",
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", callNowMs)]));
  check("handle_render: answered", handled.flag === ResultFlag.success, failure(handled));
  const both = JSON.stringify([requestVisitorHex, requestUserHex]);
  for (const phase of ["route", "prefetch", "handle", "render"]) {
    check(`${phase} is given req/ctx.visitor and .user`,
      JSON.stringify(whoSeen[phase]) === both, JSON.stringify(whoSeen[phase]));
  }
  // Nobody signed in: the user is null.
  const signedOut = await call("handle_render",
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", callNowMs)]),
    { visitor: requestWho.visitor, user: 0n });
  check("nobody signed in: answered", signedOut.flag === ResultFlag.success, failure(signedOut));
  check("nobody signed in: user is null",
    JSON.stringify(whoSeen.handle) === JSON.stringify([requestVisitorHex, null]),
    JSON.stringify(whoSeen.handle));
  const completed = await submittedRun("time_submitted");
  check("a submitted operation: answered", completed.flag === ResultFlag.success,
    failure(completed));
  check("a submitted operation is given no visitor and no user",
    JSON.stringify(whoSeen.submitted) === "[null,null]", JSON.stringify(whoSeen.submitted));
  // What the server never sends: a user with no visitor, a request with
  // no visitor, a submitted operation's prefetch or run with one.
  const orphan = failure(await call("handle_render",
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", callNowMs)]),
    { visitor: 0n, user: 7n }));
  check("a user with no visitor fails the CALL", orphan.includes("with no visitor"), orphan);
  const anonymous = failure(await call("handle_render",
    handleRenderArgs("time_phases", 1, [rowSetInteger("now", callNowMs)]), noBrowser));
  check("a request with no visitor fails", anonymous.includes("has no visitor"), anonymous);
  const visited = failure(await submittedRun("time_submitted", requestWho));
  check("a submitted operation's run that names a visitor fails",
    visited.includes("time_submitted: a worker submits it and it has no [route], and a " +
      "request names a visitor"),
    visited);
  const prefetchVisited = failure(await call("submitted_prefetch",
    submittedPrefetchArgs("time_submitted", "{}"), requestWho));
  check("a submitted_prefetch that names a visitor fails",
    prefetchVisited === "submitted_prefetch: it names a visitor or a user", prefetchVisited);
}

// --- submitted_prefetch: the operation a worker named, its id and its
// data; the declarations of its prefetch answered. Anything the server
// never sends fails the CALL.
{
  const declared = await call("submitted_prefetch",
    submittedPrefetchArgs("time_submitted", "{\"a\":1}"), noBrowser);
  check("submitted_prefetch: answered, no queries and no keys",
    declared.flag === ResultFlag.success && declared.data.length === 2 &&
    declared.data[0] === 0 && declared.data[1] === 0, failure(declared));
  const request = failure(await call("submitted_prefetch",
    submittedPrefetchArgs("route_id", "{}"), noBrowser));
  check("submitted_prefetch of an operation no worker names fails",
    request.includes("submitted_prefetch: no worker names route_id"), request);
  const worker = failure(await call("submitted_prefetch",
    submittedPrefetchArgs(workerName, "{}"), noBrowser));
  check("submitted_prefetch of the worker itself fails",
    worker.includes(`submitted_prefetch: no worker names ${workerName}`), worker);
  const notObject = failure(await call("submitted_prefetch",
    submittedPrefetchArgs("time_submitted", "[1]"), noBrowser));
  check("submitted_prefetch of a body that is not an object fails",
    notObject === "submitted_prefetch of time_submitted: the body is not an object", notObject);
  const workerRun = failure(await submittedRun(workerName));
  check("a worker's handle_render fails: nothing is handled for it",
    workerRun.includes(`${workerName} is a worker`), workerRun);
}

// --- A handle's session change: the byte after the status, and the
// user id after it when it names one (sign in, revoke, revoke and sign
// in). Anything else fails the request.
{
  const sessionAt = 2 + 2; // after [status_len:2]["ok"]
  const answerFor = async (returned: unknown) => {
    sessionReturned = returned;
    return await call("handle_render", handleRenderArgs("session_answer", 0, []));
  };
  const none = await answerFor("ok");
  check("no session change: byte 0", none.flag === ResultFlag.success &&
    none.data[sessionAt] === 0, failure(none));
  const out = await answerFor({ status: "ok", session: "signOut" });
  check("sign out: byte 2, no id", out.flag === ResultFlag.success &&
    out.data[sessionAt] === 2 && out.data[sessionAt + 1] === 0, failure(out));
  const user = "0102030405060708090a0b0c0d0e0f10";
  const signIn = await answerFor({ status: "ok", session: { signIn: user } });
  const idBytes = Array.from(signIn.data.subarray(sessionAt + 1, sessionAt + 17));
  check("sign in: byte 1, then the id, 16 bytes little-endian",
    signIn.flag === ResultFlag.success && signIn.data[sessionAt] === 1 &&
    JSON.stringify(idBytes) === JSON.stringify([16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1]),
    `${failure(signIn)} ${idBytes}`);
  check("and the keep byte and the write count after it",
    signIn.data[sessionAt + 17] === 0 && signIn.data[sessionAt + 18] === 0);
  const littleEndian = JSON.stringify([16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1]);
  const revoke = await answerFor({ status: "ok", session: { revoke: user } });
  check("revoke: byte 3, then the id, 16 bytes little-endian",
    revoke.flag === ResultFlag.success && revoke.data[sessionAt] === 3 &&
    JSON.stringify(Array.from(revoke.data.subarray(sessionAt + 1, sessionAt + 17))) === littleEndian &&
    revoke.data[sessionAt + 18] === 0, failure(revoke));
  const revokeSignIn = await answerFor({ status: "ok", session: { revoke: true, signIn: user } });
  check("revoke and sign in: byte 4, then the id",
    revokeSignIn.flag === ResultFlag.success && revokeSignIn.data[sessionAt] === 4 &&
    JSON.stringify(Array.from(revokeSignIn.data.subarray(sessionAt + 1, sessionAt + 17))) ===
      littleEndian && revokeSignIn.data[sessionAt + 18] === 0, failure(revokeSignIn));
  const refusals: Array<[string, unknown, string]> = [
    ["an id of zero", { signIn: "0".repeat(32) }, "not all zero"],
    ["an id too short", { signIn: "abc" }, "32 hex characters"],
    ["an id that is not hex", { signIn: "g".repeat(32) }, "32 hex characters"],
    ["a number for an id", { signIn: 7 }, "32 hex characters"],
    ["another word", "signIn", "or \"signOut\""],
    ["a key too many", { signIn: user, as: "admin" }, "32 hex characters"],
    ["a revoke of zero", { revoke: "0".repeat(32) }, "not all zero"],
    ["a revoke not hex", { revoke: "x" }, "32 hex characters"],
    ["revoke: false beside a sign-in", { signIn: user, revoke: false }, "{ revoke: id }"],
    ["revoke: an id beside a sign-in", { signIn: user, revoke: user }, "{ revoke: id }"],
    ["revoke: true alone", { revoke: true }, "{ revoke: id }"],
    ["an array", [user], "{ revoke: id }"],
    ["undefined", undefined, "session is undefined; leave it out for no change"],
  ];
  for (const [what, session, text] of refusals) {
    const refused = failure(await answerFor({ status: "ok", session }));
    check(`session refused: ${what}`, refused.includes(text), refused);
  }
  // Keep (protocol 17): the byte after the session, 1 when a refusal
  // keeps its writes; `keep` that is not true, or beside "ok", fails.
  const kept = await answerFor({ status: "held", keep: true });
  const keptAt = 2 + "held".length + 1;
  check("keep: true beside a refusal: the byte after the session is 1",
    kept.flag === ResultFlag.success && kept.data[keptAt] === 1, failure(kept));
  const notKept = await answerFor({ status: "held" });
  check("a refusal that says nothing: the byte is 0",
    notKept.flag === ResultFlag.success && notKept.data[keptAt] === 0, failure(notKept));
  const keepRefusals: Array<[string, unknown, string]> = [
    ["beside ok", { status: "ok", keep: true }, "beside \"ok\""],
    ["keep: false", { status: "held", keep: false }, "keep is false; it is true or left out"],
    ["keep: 1", { status: "held", keep: 1 }, "keep is 1; it is true or left out"],
  ];
  for (const [what, returned, text] of keepRefusals) {
    const refused = failure(await answerFor(returned));
    check(`keep refused: ${what}`, refused.includes(text), refused);
  }
  // No status: the handle's answer is missing, and `ok` is not read
  // into its absence.
  const noStatus: Array<[string, unknown, string]> = [
    ["nothing", undefined, "handle returned nothing"],
    ["null", null, "handle returned null"],
    ["an empty string", "", "handle returned an empty status"],
    ["a number", 7, "handle returned number"],
    ["true", true, "handle returned boolean"],
    ["an object with none", { keep: true }, "handle returned an object with no status"],
    ["an object with an empty one", { status: "" }, "handle returned an empty status"],
    ["an object whose status is a number", { status: 7 }, "an object with no status"],
    ["an array", ["ok"], "an object with no status"],
  ];
  for (const [what, returned, text] of noStatus) {
    const refused = failure(await answerFor(returned));
    check(`a handle that returns ${what} fails`, refused.startsWith("[handle] .session_answer: ") &&
      refused.includes(text) && refused.includes("it returns its status"), refused);
  }
  // A status the build did not read: sent alone, no session, writes,
  // dispatches or items after it, for the server to refuse and record.
  const alone = (data: Uint8Array, status: string) => data.length === 2 + status.length + 5 &&
    new TextDecoder().decode(data.subarray(2, 2 + status.length)) === status &&
    data.subarray(2 + status.length).every((byte) => byte === 0);
  const unknown = await answerFor({ status: "lost", session: { signIn: user }, keep: true });
  check("a status the build did not read is sent alone, and nothing rendered",
    unknown.flag === ResultFlag.success && alone(unknown.data, "lost"), failure(unknown));
  const unknownLong = await answerFor("x".repeat(70_000));
  check("one longer than an answer holds is cut, not a failure of its own",
    unknownLong.flag === ResultFlag.success &&
      alone(unknownLong.data, "x".repeat(status_unknown_max)), failure(unknownLong));
  const old = failure(await answerFor({ status: "ok", sessionAction: "set_authenticated" }));
  check("the old sessionAction is refused by name", old.includes("`sessionAction` is gone"), old);
  sessionReturned = "ok";
  const submittedSession = failure(await submittedRun("session_submitted"));
  check("a submitted operation that signs out fails",
    submittedSession.includes("has no browser"), submittedSession);
}

// --- The rows a write expects (protocol 18): after the write count,
// each write's kind (unstated 0, exactly 1, any 2) and count, u32 BE.
{
  const rowsAt = 2 + 2 + 1 + 1 + 1; // after ["ok"][session][keep][write_count]
  const answerFor = async (said: unknown[]) => {
    rowsSaid = said;
    return await call("handle_render", handleRenderArgs("rows_answer", 0, []));
  };
  const expectation = (data: Uint8Array) => [
    data[rowsAt],
    new DataView(data.buffer, data.byteOffset + rowsAt + 1, 4).getUint32(0, false),
  ];
  const cases: Array<[string, unknown[], number[]]> = [
    ["unstated", [], [0, 0]],
    ["exactly 1", [1], [1, 1]],
    ["exactly 0", [0], [1, 0]],
    ["the most a u32 holds", [0xFFFF_FFFF], [1, 0xFFFF_FFFF]],
    ["any", ["any"], [2, 0]],
  ];
  for (const [what, said, bytes] of cases) {
    const answer = await answerFor(said);
    check(`rows ${what}: kind and count after the write count`,
      answer.flag === ResultFlag.success && answer.data[rowsAt - 1] === 1 &&
      JSON.stringify(expectation(answer.data)) === JSON.stringify(bytes),
      `${failure(answer)} ${expectation(answer.data)}`);
  }
  const rowsRefusals: Array<[string, unknown[], string]> = [
    ["said twice", [1, 1], "db.execute(...).expectRows: said twice"],
    ["a negative count", [-1], "expectRows(-1): it is a whole number"],
    ["a fraction", [1.5], "expectRows(1.5): it is a whole number"],
    ["past a u32", [0x1_0000_0000], "expectRows(4294967296): it is a whole number"],
    ["another word", ["all"], "expectRows(\"all\"): it is a whole number"],
    ["a number as text", ["1"], "expectRows(\"1\"): it is a whole number"],
  ];
  for (const [what, said, text] of rowsRefusals) {
    const refused = failure(await answerFor(said));
    check(`rows refused: ${what}`, refused.includes(text), refused);
  }
  rowsSaid = [];
}

// --- A cron: a handle_render with no route. Its handle is given the
// time, an id of zeros, empty data and the rows the server read; no
// page is rendered.
{
  cronSaw = null;
  const answer = await call("handle_render",
    handleRenderArgs("cron_sweep", 1, [rowSetInteger("now", callNowMs)]), noBrowser);
  check("a cron's run is answered", answer.flag === ResultFlag.success, failure(answer));
  check("with no writes and no page", answer.data.length === answerNoWrites,
    `${answer.data.length} bytes`);
  check("its handle is given the operation", cronSaw?.action === "cron_sweep",
    JSON.stringify(cronSaw));
  check("an id of zeros", cronSaw?.id === "0".repeat(32), cronSaw?.id);
  check("empty data", JSON.stringify(cronSaw?.data) === "{}", JSON.stringify(cronSaw?.data));
  check("the CALL's time as ctx.now", cronSaw?.now === callNowMs, `${cronSaw?.now}`);
  check("no visitor and no user", cronSaw?.visitor === null && cronSaw?.user === null,
    `${cronSaw?.visitor} ${cronSaw?.user}`);
  check("the rows of its prefetch", cronSaw?.prefetched?.due?.length === 1,
    JSON.stringify(cronSaw?.prefetched));
  cronSaw = null;
  const routed = failure(
    await call("handle_render", handleRenderRoutedArgs("cron_sweep", "/x"), noBrowser));
  check("a cron's CALL with a request in it fails",
    routed.includes("cron_sweep is a cron, and the server sent it a request"), routed);
  check("and its handle did not run", cronSaw === null);
  cronSession = "signOut";
  const signsOut = failure(await call("handle_render",
    handleRenderArgs("cron_sweep", 1, [rowSetInteger("now", callNowMs)]), noBrowser));
  check("a cron that signs out fails", signsOut.includes("has no browser"), signsOut);
  cronSession = { signIn: "0102030405060708090a0b0c0d0e0f10", revoke: true };
  const revokesSignsIn = failure(await call("handle_render",
    handleRenderArgs("cron_sweep", 1, [rowSetInteger("now", callNowMs)]), noBrowser));
  check("a cron that revokes and signs in fails", revokesSignsIn.includes("has no browser"),
    revokesSignsIn);
  cronSession = { revoke: "0102030405060708090a0b0c0d0e0f10" };
  const revokes = await call("handle_render",
    handleRenderArgs("cron_sweep", 1, [rowSetInteger("now", callNowMs)]), noBrowser);
  check("a cron may revoke a user: byte 3 and the id", revokes.flag === ResultFlag.success &&
    revokes.data[2 + 2] === 3 && revokes.data.length === answerNoWrites + 16, failure(revokes));
  cronSession = null;
}

// A registry of the operations below alone, for the refusals at load.
function loadRegistry(over: Partial<SidecarRegistry>): SidecarRegistry {
  const registry = {
    phases: table({}), routeTable: [], prefetchKeyMap: table({}), prefetchParams: table({}),
    OperationValues: table({ load_cron: 1, load_worker: 2, load_async: 3 }),
    workerFunctions: table({}), submitted: new Set<string>(), crons: table({}), buildDigest: 1n,
    ...over,
  };
  const handled = Object.keys(registry.phases)
    .filter((name) => !Object.hasOwn(registry.workerFunctions, name));
  return { ...registry, statuses: table(Object.fromEntries(handled.map((name) => [name, ["ok"]]))) };
}

/** What creating a sidecar over `registry` threw, or "". */
function loadRefused(registry: SidecarRegistry): string {
  try {
    createSidecar(`${shmName}-never`, "", registry, 1n, 0x5eed_0002n);
  } catch (e: any) {
    return String(e?.message ?? e);
  }
  return "";
}

// A cron whose phases are not exactly a prefetch and a handle, or that
// a route names, is refused when the sidecar loads it.
{
  const prefetch = () => ({});
  const handle = () => "ok";
  const exactly = "and a cron has exactly prefetch, handle";
  const shapes: Array<[string, any, string]> = [
    ["no handle", { prefetch }, `load_cron: its phases are prefetch, ${exactly}`],
    ["no prefetch", { handle }, `load_cron: its phases are handle, ${exactly}`],
    ["a render", { prefetch, handle, render: () => "" },
      `load_cron: its phases are prefetch, handle, render, ${exactly}`],
    ["a route", { prefetch, handle, route: () => null },
      `load_cron: its phases are prefetch, handle, route, ${exactly}`],
    ["a skipped handle", { prefetch, handle: null },
      "load_cron: its handle is skipped, and only a request's handle may be"],
  ];
  for (const [name, mod, expected] of shapes) {
    const refused = loadRefused(loadRegistry({
      phases: table({ load_cron: mod }), crons: table({ load_cron: 60_000 }),
    }));
    check(`a cron with ${name} is refused at load`, refused === expected, refused);
  }
  const named = loadRefused(loadRegistry({
    phases: table({ load_cron: { prefetch, handle } }), crons: table({ load_cron: 60_000 }),
    routeTable: [{ method: "get", pattern: "/c", operation: "load_cron", query_params: [] }],
  }));
  check("a cron a route names is refused at load",
    named === "load_cron: a route names it, and a cron has no request", named);
}

// A worker and what it names, for the refusals at load: `load_worker`
// fails with `load_failed`.
const loadWorkers = table({
  load_worker: { fn: async () => {}, timeout_ms: 1000, failed: "load_failed", operations: [] },
});
const loadFailed = { prefetch: () => ({}), handle: () => "ok" };
const loadWorkerRegistry = (over: Partial<SidecarRegistry>) => loadRegistry({
  OperationValues: table({ load_worker: 2, load_failed: 4 }),
  workerFunctions: loadWorkers, submitted: submittedOf(loadWorkers), ...over,
});

// A route that names a worker, or an operation a worker submits that
// has no [route], is refused when the sidecar loads it: no request runs
// either.
{
  const named = loadRefused(loadWorkerRegistry({
    phases: table({ load_worker: {}, load_failed: loadFailed }),
    routeTable: [{ method: "get", pattern: "/w", operation: "load_worker", query_params: [] }],
  }));
  check("a worker a route names is refused at load",
    named === "load_worker: a route names it, and a worker is one function, run in a " +
      "worker process, never for a request", named);
  const submitted = loadRefused(loadWorkerRegistry({
    phases: table({ load_worker: {}, load_failed: loadFailed }),
    routeTable: [{ method: "get", pattern: "/f", operation: "load_failed", query_params: [] }],
  }));
  check("an operation a worker submits that a route names is refused at load",
    submitted === "load_failed: a route names it, and it has no [route]", submitted);
}

// A worker with phases is refused when the sidecar loads it: a worker
// is one function, run in a worker process. An operation it submits is
// exactly a prefetch and a handle.
{
  const handle = () => "ok";
  const exactly = "and a worker has exactly none";
  const shapes: Array<[string, any, string]> = [
    ["a handle", { handle }, `load_worker: its phases are handle, ${exactly}`],
    ["a render", { render: () => "" }, `load_worker: its phases are render, ${exactly}`],
    ["a prefetch", { prefetch: () => ({}) }, `load_worker: its phases are prefetch, ${exactly}`],
  ];
  for (const [name, mod, expected] of shapes) {
    const refused = loadRefused(loadWorkerRegistry({
      phases: table({ load_worker: mod, load_failed: loadFailed }),
    }));
    check(`a worker with ${name} is refused at load`, refused === expected, refused);
  }
  const shaped = "and a submitted has exactly prefetch, handle";
  const submittedShapes: Array<[string, any, string]> = [
    ["no prefetch", { handle }, `load_failed: its phases are handle, ${shaped}`],
    ["a render", { ...loadFailed, render: () => "" },
      `load_failed: its phases are prefetch, handle, render, ${shaped}`],
    ["a skipped handle", { prefetch: () => ({}), handle: null },
      "load_failed: its handle is skipped, and only a request's handle may be"],
  ];
  for (const [name, mod, expected] of submittedShapes) {
    const refused = loadRefused(loadWorkerRegistry({
      phases: table({ load_worker: {}, load_failed: mod }),
    }));
    check(`a submitted operation with ${name} is refused at load`, refused === expected, refused);
  }
}

// A function written `async` is refused when the sidecar loads it,
// before it serves a request.
for (const phase of ["route", "prefetch", "handle", "render"]) {
  const refused = loadRefused(loadRegistry({
    phases: table({ load_async: { ...requestPhases, [phase]: async () => ({}) } }),
  }));
  check(`an async ${phase} is refused at load`,
    refused.startsWith(`load_async: ${phase} must not be async.`), refused);
}

unlinkSync(shmFile);
unlinkSync(socketPath);
if (failed > 0) {
  console.error(`\n${failed} sidecar limit test(s) failed.`);
  process.exit(1);
}
console.log("\nAll sidecar limit tests passed.");
process.exit(0);
