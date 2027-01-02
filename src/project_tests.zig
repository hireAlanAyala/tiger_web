//! Project tests: a new user's path, end to end.
//!
//! Scaffold a project with the CLI, build it, run it with the real
//! TypeScript sidecar, and assert that the project's own operations are
//! the ones the server executes and records.
//!
//! This is the layer `integration_tests.zig` deliberately does not
//! cover: that file asserts the prebuilt binary boots and serves the
//! reference app. Here the app is one no binary in the repository has
//! seen: the CLI unpacks the framework source it carries and compiles a
//! server for it, which is also the proof that the source it carries is
//! all a server needs. Every other test in the repo runs the ecommerce
//! operation set, which is how a server that only knew that set went
//! unnoticed (`docs/internal/decision-project-compile.md`).
//!
//! The test drives processes and reads files. The framework types it
//! shares are the WAL entry header, so that the on-disk layout has a
//! single definition, and the failure page's outcome, read from a page
//! as any tool reads it (`failure_page.outcome_of`).
//!
//! Needs `node` and `npm` on PATH. The CLI is given the repository's
//! own compiler (`KISSLY_ZIG`), so nothing is downloaded, and a cache
//! directory under `.zig-cache/` that later runs reuse, emptied when it
//! is over a size (`toolchain_cache_size_max`).

const std = @import("std");
const paths = @import("dte/testing/paths.zig");
const bridge_log = @import("dte/testing/bridge_log.zig");
const PortHeld = @import("dte/testing/port_held.zig").PortHeld;
const builtin = @import("builtin");
const assert = std.debug.assert;
const stdx = @import("stdx");

const working = @import("working.zig");
const Shell = @import("shell.zig");
const EntryHeader = @import("dte/wal.zig").EntryHeader;
const project_tests_items = @import("project_tests_items.zig");
const project_tests_secrets = @import("project_tests_secrets.zig");
const project_tests_start = @import("project_tests_start.zig");
const project_tests_benchmark_rates = @import("project_tests_benchmark_rates.zig");
const project_tests_benchmark_slower = @import("project_tests_benchmark_slower.zig");
const project_tests_benchmark_trial = @import("project_tests_benchmark_trial.zig");
const project_tests_trial = @import("project_tests_trial.zig");
const project_tests_types = @import("project_tests_types.zig");
const failure_page = @import("dte/failure_page.zig");
const failure_record = @import("dte/failure_record.zig");

pub const cli_exe: []const u8 = @import("test_options").cli_exe;
pub const zig_exe: []const u8 = @import("test_options").zig_exe;

/// Before it listens, `dev` compiles the project's server: SQLite the
/// first time on a machine, seconds after that. Then the sidecar starts
/// under `npx tsx`, which on a cold cache takes seconds more. Poll for
/// each up to this long (two minutes).
const ready_poll_interval_ms = 100;
const ready_poll_count_max = 1200;
/// What a server's stdout may hold before its port is read: the port, and
/// what the handlers print as they load.
const port_file_max = 64 * 1024;

/// `dev` listens only when it has compiled the server, and the largest
/// project's (`project_tests_size.zig`) takes 30 s of a core in Debug on
/// an idle workstation. On a machine that ran four of these gates at
/// once it took more than the two minutes above, twice (2026-12-27).
/// Five minutes: ten times the measured one, and still inside the time
/// limit of a test (`--time-limit-s=600`), which stops what never ends.
const compile_poll_count_max = 3000;
/// How long a newly started sidecar is left alone before it is asked
/// anything: time for it to read every slot of the shared memory once
/// and act on what it finds there. It polls many times a millisecond.
pub const sidecar_settle_ms = 500;

const wal_size_max = 1024 * 1024;
const dev_log_size_max = 1024 * 1024;

/// A handler the scaffold does not ship: its `handle` returns a status
/// that only this project defines, and its `render` echoes the status
/// it was given. The `case` labels are there for the scanner, which
/// requires a render to name every status its `handle` can return. A
/// status that is not `ok` is a refusal, which keeps its write only
/// when it says so (`keep: true`; the build refuses it otherwise).
const archive_item_source =
    \\import type {
    \\  RouteRequest, RouteResult, HandleContext, WriteDb, RenderContext, Page,
    \\} from "kissly";
    \\
    \\// [route] .archive_item
    \\// match POST /archive
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  return { id, data: { id } };
    \\}
    \\
    \\// [prefetch] .archive_item
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .archive_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("DELETE FROM items WHERE id = ?1", [ctx.data.id], { rows: 1 });
    \\  return { status: "archived", keep: true };
    \\}
    \\
    \\// [render] .archive_item
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  switch (ctx.status) {
    \\    case "archived":
    \\      page.html(`<p>status=${ctx.status}</p>`, {}); return;
    \\  }
    \\  page.html("", {});
    \\}
    \\
;

/// A handler whose prefetch parameter the server cannot work out from
/// the request (it is built in the handler), so the operation takes
/// two round trips: the sidecar answers the first with the operation
/// and the query to run. Nothing else here sends that answer from the
/// real sidecar.
///
/// Asked for `hang`, its `handle` never returns: a sidecar stuck in a
/// synchronous loop, which sees nothing until it is killed.
const find_item_source =
    \\import type { RouteRequest, RouteResult, RenderContext, HandleContext, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\
    \\// [route] .find_item
    \\// match GET /find
    \\// query q
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const q = req.params.q || "";
    \\  if (q.length === 0) return null;
    \\  return { data: { query: q } };
    \\}
    \\
    \\// [prefetch] .find_item
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  const like = `%${String(ctx.data.query || "")}%`;
    \\  return {
    \\    found: db.queryAll(
    \\      "SELECT id, name FROM items WHERE name LIKE ?1 ORDER BY id LIMIT 10",
    \\      [like],
    \\    ),
    \\    total: db.query("SELECT COUNT(*) AS n FROM items WHERE name LIKE ?1", [like]),
    \\  };
    \\}
    \\
    \\// [handle] .find_item
    \\export function handle(ctx: HandleContext): string {
    \\  if (ctx.data.query === "hang") for (;;) {}
    \\  return "ok";
    \\}
    \\
    \\// [render] .find_item
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const found = (ctx.prefetched.found as { name: string }[] | null) || [];
    \\  const total = ctx.prefetched.total as { n: number } | null;
    \\  const names = found.map((item) => item.name).join(",");
    \\  page.html(`<p>found=${names} total=${total ? total.n : "not read"}</p>`, {});
    \\}
    \\
;

/// Two queries the server reads from the source and runs itself (one
/// round trip), each held in a name before it is returned. Their SQL is
/// written in single quotes, with an escaped quote, and in a template
/// over lines: the build reads each as the SDK sends it.
const count_items_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\
    \\// [route] .count_items
    \\// match GET /count
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .count_items
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  const first = db.query('SELECT name FROM items WHERE name <> \'\' \
    \\ORDER BY name LIMIT ?1', [1]);
    \\  const names = db.queryAll(`SELECT name
    \\    FROM items -- every one
    \\    ORDER BY name LIMIT 50`, []);
    \\  return { first, names };
    \\}
    \\
    \\// [handle] .count_items
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .count_items
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const first = ctx.prefetched.first as { name: string } | null;
    \\  const names = ctx.prefetched.names as { name: string }[];
    \\  page.html(`<p>all first=${first ? first.name : "none"} count=${names.length}</p>`, {});
    \\}
    \\
;

/// Three queries whose parameter is built in the handler, so the
/// sidecar declares them (two round trips): two for one row and one
/// for many, which read differently if they are given each other's
/// rows.
const count_named_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\
    \\// [route] .count_named
    \\// match GET /count/named
    \\// query by
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const by = req.params.by || "";
    \\  if (by.length === 0) return null;
    \\  return { data: { by } };
    \\}
    \\
    \\// [prefetch] .count_named
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  const like = `%${String(ctx.data.by)}%`;
    \\  return {
    \\    lowest: db.query("SELECT name FROM items WHERE name LIKE ?1 ORDER BY name LIMIT 1", [like]),
    \\    names: db.queryAll(
    \\      "SELECT name FROM items WHERE name LIKE ?1 ORDER BY name LIMIT 50",
    \\      [like],
    \\    ),
    \\    total: db.query("SELECT COUNT(*) AS n FROM items WHERE name LIKE ?1", [like]),
    \\  };
    \\}
    \\
    \\// [handle] .count_named
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .count_named
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const lowest = ctx.prefetched.lowest as { name: string } | null;
    \\  const names = ctx.prefetched.names as { name: string }[];
    \\  const total = ctx.prefetched.total as { n: number };
    \\  const list = names.map((item) => item.name).join(",");
    \\  page.html(`<p>named lowest=${lowest ? lowest.name : "none"} names=${list} n=${total.n}</p>`, {});
    \\}
    \\
;

/// The operation's time, in every phase. `ctx.now` as it is is a
/// parameter the server writes itself (one round trip): `clock` hands
/// it back, and `due` compares it with the items whose name is a time
/// in milliseconds. The handle writes what it was given into an item
/// named `clock-<prefetch>-<handle>`.
const clock_item_source =
    \\import type { RouteRequest, RouteResult, HandleContext, WriteDb, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb, RenderContext } from "kissly";
    \\
    \\// [route] .clock_item
    \\// match POST /clock
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  return { id, data: { id } };
    \\}
    \\
    \\// [prefetch] .clock_item
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  const clock = db.query("SELECT ?1 AS now", [ctx.now]);
    \\  const due = db.queryAll(
    \\    "SELECT name FROM items WHERE CAST(name AS INTEGER) BETWEEN 1 AND ?1 ORDER BY name LIMIT 9",
    \\    [ctx.now],
    \\  );
    \\  return { clock, due };
    \\}
    \\
    \\// [handle] .clock_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  const clock = ctx.prefetched.clock as { now: number };
    \\  const name = `clock-${clock.now}-${ctx.now}`;
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", [ctx.id, name], {});
    \\  return "ok";
    \\}
    \\
    \\// [render] .clock_item
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const clock = ctx.prefetched.clock as { now: number };
    \\  const due = (ctx.prefetched.due as { name: string }[]).map((item) => item.name);
    \\  const order = ctx.call ? `${ctx.call.page}/${ctx.call.order}` : "none";
    \\  const times = `prefetch=${clock.now} render=${ctx.now} us=${ctx.now_us}`;
    \\  page.html(`<p>${times} due=${due.join(",")} dispatch=${order}</p>`, {});
    \\}
    \\
;

/// Arithmetic on `ctx.now` in a prefetch: the scanner does not read it,
/// so the sidecar declares the query with the value it computed (two
/// round trips). Its `route` runs in the sidecar and passes `req.now`
/// on in the body.
const clock_back_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\
    \\// [route] .clock_back
    \\// match GET /clock-back
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const order = req.call ? req.call.order : 0;
    \\  return { data: { at: req.now, at_us: req.now_us, order } };
    \\}
    \\
    \\// [prefetch] .clock_back
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { back: db.query("SELECT ?1 AS before", [ctx.now - 86_400_000]) };
    \\}
    \\
    \\// [handle] .clock_back
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .clock_back
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const back = ctx.prefetched.back as { before: number };
    \\  const order = ctx.call ? `${ctx.call.page}/${ctx.call.order}` : "none";
    \\  const times = `route=${ctx.data.at} before=${back.before} render=${ctx.now}`;
    \\  const exact = `route_us=${ctx.data.at_us} render_us=${ctx.now_us}`;
    \\  page.html(`<p>${times} ${exact} routed=${ctx.data.order} dispatch=${order}</p>`, {});
    \\}
    \\
;

/// A handler that hands work to a worker: `worker` is the SDK's, and
/// the call names the item the work is about. In the mode `throw` it
/// fails after the call: the dispatch must go with it. In the mode
/// `clock` a helper reads the machine's clock, through a reference taken
/// when the module loaded: the build reads the handle's body and not
/// the helper, and the sidecar refuses it when it is called.
const stamp_request_source =
    \\import type { RouteRequest, RouteResult, HandleContext, WriteDb, Page } from "kissly";
    \\import { worker } from "kissly";
    \\
    \\const clock = Date.now;
    \\function stamped(): number {
    \\  return clock();
    \\}
    \\
    \\// [route] .request_stamp
    \\// match POST /stamp
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  return { id, data: { id, mode: String(parsed.mode || "") } };
    \\}
    \\
    \\// [prefetch] .request_stamp
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .request_stamp
    \\export function handle(ctx: HandleContext, _db: WriteDb): string {
    \\  worker.stamp_item(ctx.data.id, { suffix: "-stamped", mode: ctx.data.mode });
    \\  if (ctx.data.mode === "throw") throw new Error("handle failed after its dispatch");
    \\  if (ctx.data.mode === "clock") stamped();
    \\  return "ok";
    \\}
    \\
    \\// [render] .request_stamp
    \\export function render(_ctx: unknown, page: Page): void {
    \\  page.html("<p>Requested.</p>", {});
    \\}
    \\
;

/// The worker and the two operations beside it. The worker reads the
/// item it was given the id of and names `.item_stamped` with a new
/// name; that operation writes what it was given into the item, so that
/// the test can read back exactly what an operation a worker names
/// receives. When the worker fails, `.stamp_failed` runs instead, given
/// how it ended and the data it was dispatched with, and writes both.
///
/// Every run of the worker leaves a line in `worker-runs.log`, as a
/// worker that calls another service leaves its call there: what the
/// test counts to know how often a worker really ran. In the mode
/// `slow` the worker waits ten seconds after its query, its signal
/// unheeded: a run that the test ends before that.
///
/// In the mode `types` the worker runs a query that cannot work, which
/// has to throw, passes a boolean and a fraction as parameters, and
/// asks for one query more than a worker has; the operation it names
/// writes a fraction and a boolean.
///
/// In the mode `query` that query's throw is the run's, and the failure
/// action keeps the reason it is given.
const stamp_item_source =
    \\import type {
    \\  HandleContext, WriteDb, WorkerContext, ReadDb, WorkerFailure,
    \\} from "kissly";
    \\import { action } from "kissly";
    \\import { appendFileSync } from "node:fs";
    \\
    \\// [worker] .stamp_item
    \\// timeout 30s
    \\// failed .stamp_failed
    \\export async function stamp_item(ctx: WorkerContext, db: ReadDb) {
    \\  appendFileSync("worker-runs.log", `${ctx.data.mode || "stamp"}\n`);
    \\  if (ctx.data.mode === "fail") throw new Error("stamp refused");
    \\  if (ctx.data.mode === "query") {
    \\    await db.query("SELECT abs(-9223372036854775808) AS n WHERE ?1 <> 'x'", [ctx.id]);
    \\  }
    \\  if (ctx.data.mode === "types") {
    \\    let threw = "no-error";
    \\    try {
    \\      // An integer overflow: the build finds nothing wrong with it.
    \\      await db.query("SELECT abs(-9223372036854775808) AS n WHERE ?1 != ''", [ctx.id]);
    \\    } catch {
    \\      threw = "query-threw";
    \\    }
    \\    const row = await db.query("SELECT ?1 AS flag, ?2 AS ratio", [true, 1.5]);
    \\    // A worker has 64 queries. Those were two; the 65th is refused.
    \\    for (let i = 2; i < 64; i++) await db.query("SELECT 1 AS one", []);
    \\    let last = "no-limit";
    \\    try {
    \\      await db.query("SELECT 1 AS one", []);
    \\    } catch {
    \\      last = "limit";
    \\    }
    \\    action.item_stamped(ctx.id, { name: `${threw}:${row.flag}:${row.ratio}:${last}`,
    \\      types: true });
    \\    return;
    \\  }
    \\  const item = await db.query("SELECT name FROM items WHERE id = ?1", [ctx.id]);
    \\  if (ctx.data.mode === "slow") await new Promise((resolve) => setTimeout(resolve, 10000));
    \\  if (ctx.data.mode === "unsaid") return;
    \\  action.item_stamped(ctx.id, { name: item.name + ctx.data.suffix });
    \\}
    \\
    \\// [prefetch] .item_stamped
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .item_stamped
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  if (ctx.data.types) {
    \\    db.execute(
    \\      "UPDATE items SET name = 'types:' || ?1 || ':' || ?2 || ':' || ?3 WHERE id = ?4",
    \\      [2.5, true, ctx.data.name, ctx.id], { rows: 1 },
    \\    );
    \\    return "ok";
    \\  }
    \\  const seen = `done:${JSON.stringify(ctx.data)}`;
    \\  db.execute("UPDATE items SET name = ?1 WHERE id = ?2", [seen, ctx.id], { rows: 1 });
    \\  return "ok";
    \\}
    \\
    \\// [prefetch] .stamp_failed
    \\export function prefetch_failed() { return {}; }
    \\
    \\// [handle] .stamp_failed
    \\export function handle_failed(ctx: HandleContext, db: WriteDb): string {
    \\  const failure = ctx.data as WorkerFailure<{ mode?: string }>;
    \\  const name = failure.data.mode === "query" ? `reason:${failure.reason}`
    \\    : `failed:${failure.ended}:${failure.data.mode || "stamp"}`;
    \\  db.execute("UPDATE items SET name = ?1 WHERE id = ?2", [name, ctx.id], { rows: 1 });
    \\  return "ok";
    \\}
    \\
;

/// A request handler that dispatches a worker with a timeout of its
/// own (below), or, in the mode `stuck`, one that never ends. Its route
/// returns null with no id, nothing in the mode `nothing`, and otherwise
/// the id as it was sent, whatever that is.
const late_request_source =
    \\import type { RouteRequest, RouteResult, HandleContext, WriteDb, Page } from "kissly";
    \\import { worker } from "kissly";
    \\
    \\// [route] .request_late
    \\// match POST /late
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  if (parsed.mode === "nothing") return undefined as unknown as null;
    \\  return { id, data: { id, mode: String(parsed.mode || "") } };
    \\}
    \\
    \\// [prefetch] .request_late
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .request_late
    \\export function handle(ctx: HandleContext, _db: WriteDb): string {
    \\  if (ctx.data.mode === "stuck") {
    \\    worker.stamp_stuck(ctx.data.id, {});
    \\  } else {
    \\    worker.stamp_late(ctx.data.id, {});
    \\  }
    \\  return "ok";
    \\}
    \\
    \\// [render] .request_late
    \\export function render(_ctx: unknown, page: Page): void {
    \\  page.html("<p>Requested.</p>", {});
    \\}
    \\
;

/// A worker with a timeout of its own, 2 seconds, whose function takes
/// longer (a minute) and stops when its signal says the time is up.
/// The operation that runs when it fails writes into the item how it
/// ended, `no_answer`: at its timeout, 2 seconds after the dispatch,
/// not at 60.
///
/// Beside it, a worker that heeds no signal and never ends: its process
/// is killed when the grace after its timeout is up, and started again.
const stamp_late_source =
    \\import type { HandleContext, WriteDb, WorkerContext, WorkerFailure } from "kissly";
    \\import { action } from "kissly";
    \\
    \\// [worker] .stamp_late
    \\// timeout 2s
    \\// failed .late_failed
    \\export async function stamp_late(ctx: WorkerContext) {
    \\  await new Promise((resolve, reject) => {
    \\    const timer = setTimeout(resolve, 60_000);
    \\    ctx.signal.addEventListener("abort", () => {
    \\      clearTimeout(timer);
    \\      reject(ctx.signal.reason);
    \\    });
    \\  });
    \\  action.item_stamped(ctx.id, { name: "in-time" });
    \\}
    \\
    \\// [worker] .stamp_stuck
    \\// timeout 1s
    \\// failed .late_failed
    \\export async function stamp_stuck(ctx: WorkerContext) {
    \\  await new Promise(() => {});
    \\  action.item_stamped(ctx.id, { name: "never" });
    \\}
    \\
    \\// [prefetch] .late_failed
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .late_failed
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  const failure = ctx.data as WorkerFailure;
    \\  const name = `late:${failure.ended}`;
    \\  db.execute("UPDATE items SET name = ?1 WHERE id = ?2", [name, ctx.id], { rows: 1 });
    \\  return "ok";
    \\}
    \\
;

/// The same worker with a timeout the build refuses: over the most.
const stamp_late_refused_source = stamp_late_refused: {
    const accepted = "// timeout 2s\n";
    const at = std.mem.indexOf(u8, stamp_late_source, accepted).?;
    break :stamp_late_refused stamp_late_source[0..at] ++ "// timeout 11m\n" ++
        stamp_late_source[at + accepted.len ..];
};

/// A handler that writes and then renders a page of the size it is
/// asked for. Of 100 KB, over a connection's own send buffer (64 KiB),
/// the page is sent from a large one the server lends; of 300 KB, over
/// what any response carries (130,320), the sidecar refuses the page
/// instead of cutting it: the request fails, and its write is not
/// applied.
const big_page_source =
    \\import type {
    \\  RouteRequest, RouteResult, HandleContext, RenderContext, WriteDb, Page,
    \\} from "kissly";
    \\
    \\// [route] .big_page
    \\// match POST /big
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  return { id, data: { id, size: Number(parsed.size) } };
    \\}
    \\
    \\// [prefetch] .big_page
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .big_page
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", [ctx.data.id,
    \\    "big-page-" + ctx.data.size], {});
    \\  return "ok";
    \\}
    \\
    \\// [render] .big_page
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  page.html("<p>" + "x".repeat(ctx.data.size) + "</p>", {});
    \\}
    \\
;

/// A handler that stores a name of `size` bytes, built in the handler:
/// a value far over the 4,096 bytes a value once was, and under the
/// limit of one, `cell_value_max` (65,535).
const store_long_source =
    \\import type { RouteRequest, RouteResult, HandleContext, WriteDb, Page } from "kissly";
    \\
    \\// [route] .store_long
    \\// match POST /long
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const id = String(parsed.id || "");
    \\  if (!id) return null;
    \\  return { id, data: { id, size: Number(parsed.size || 0) } };
    \\}
    \\
    \\// [prefetch] .store_long
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .store_long
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  const name = "t".repeat(ctx.data.size);
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", [ctx.data.id, name], {});
    \\  return "ok";
    \\}
    \\
    \\// [render] .store_long
    \\export function render(_ctx: unknown, page: Page): void {
    \\  page.html("<p>Stored.</p>", {});
    \\}
    \\
;

/// A handler that takes a request's JSON body as its own and renders
/// the length of its `text`: a page is at most 64 KiB.
const echo_body_source =
    \\import type { RouteRequest, RouteResult, HandleContext, RenderContext, Page } from "kissly";
    \\
    \\// [route] .echo_body
    \\// match POST /echo
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  return { data: { text: String(parsed.text || "") } };
    \\}
    \\
    \\// [prefetch] .echo_body
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .echo_body
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .echo_body
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  page.html(`<p>echoed=${ctx.data.text.length}</p>`, {});
    \\}
    \\
;

/// A handler that reads that name back (its query the server reads
/// from the source and runs itself: the rows go in the one CALL) and
/// renders its length, not the name: a page is at most 64 KiB.
const read_long_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\
    \\// [route] .read_long
    \\// match GET /long/:id
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { id: req.params.id };
    \\}
    \\
    \\// [prefetch] .read_long
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { item: db.query("SELECT name FROM items WHERE id = ?1", [ctx.id]) };
    \\}
    \\
    \\// [handle] .read_long
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .read_long
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const item = ctx.prefetched.item as { name: string } | null;
    \\  const whole = item !== null && /^t*$/.test(item.name);
    \\  page.html(`<p>length=${item ? item.name.length : "none"} whole=${whole}</p>`, {});
    \\}
    \\
;

/// A handler added while `dev` runs: a new operation and route, which
/// are compiled into the server.
const ping_source =
    \\import type { RouteRequest, RouteResult, RenderContext, Page } from "kissly";
    \\
    \\// [route] .ping
    \\// match GET /ping
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { data: {} };
    \\}
    \\
    \\// [prefetch] .ping
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .ping
    \\export function handle(): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .ping
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  page.html("<p>pong</p>", {});
    \\}
    \\
;

/// A cron, every second. Each run reads its time back through its
/// prefetch (one parameter `ctx.now`, one computed from it, so that the
/// sidecar runs the prefetch), writes an item named by that time and the
/// handle's, and
/// dispatches the fixture's worker for the item: the operation it names
/// writes the item again, with the worker's result. The item's id is the time
/// in hex, so that the list (ordered by id) is in the order of the runs.
const tick_items_source =
    \\import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "kissly";
    \\import { worker } from "kissly";
    \\
    \\// [cron] .tick_items
    \\// every 1s
    \\
    \\// [prefetch] .tick_items
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return { clock: db.query("SELECT ?1 AS now, ?2 AS before", [ctx.now, ctx.now - 1000]) };
    \\}
    \\
    \\// [handle] .tick_items
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  const id = ctx.now.toString(16).padStart(32, "0");
    \\  const name = `tick-${ctx.prefetched.clock.before + 1000}-${ctx.now}`;
    \\  db.execute("INSERT INTO items (id, name) VALUES (?1, ?2)", [id, name], {});
    \\  worker.stamp_item(id, { suffix: "-cron" });
    \\  return "ok";
    \\}
    \\
;

/// The cron with an interval the build refuses: its unit.
const tick_items_unit_refused_source = tick_items_unit_refused: {
    const accepted = "// every 1s\n";
    const at = std.mem.indexOf(u8, tick_items_source, accepted).?;
    break :tick_items_unit_refused tick_items_source[0..at] ++ "// every 2d\n" ++
        tick_items_source[at + accepted.len ..];
};

/// The cron's handle refusing after its write and its dispatch: a
/// refusal changes nothing, so the build refuses it at its status.
const tick_items_refusal_refused_source = tick_items_refusal_refused: {
    const accepted = "  return \"ok\";\n";
    const at = std.mem.indexOf(u8, tick_items_source, accepted).?;
    break :tick_items_refusal_refused tick_items_source[0..at] ++ "  return \"late\";\n" ++
        tick_items_source[at + accepted.len ..];
};

/// The cron's write an UPDATE that does not say its rows: it can change
/// none, so the build refuses it at the call.
const tick_items_rows_refused_source = tick_items_rows_refused: {
    const accepted = "db.execute(\"INSERT INTO items (id, name) VALUES (?1, ?2)\", " ++
        "[id, name], {});";
    const at = std.mem.indexOf(u8, tick_items_source, accepted).?;
    break :tick_items_rows_refused tick_items_source[0..at] ++
        "db.execute(\"UPDATE items SET name = ?2 WHERE id = ?1\", [id, name]);" ++
        tick_items_source[at + accepted.len ..];
};

/// The cron's write with its SQL joined from two strings: not written
/// out at the call, so the build refuses it at the SQL.
const tick_items_sql_refused_source = tick_items_sql_refused: {
    const accepted = "db.execute(\"INSERT INTO items (id, name) VALUES (?1, ?2)\", " ++
        "[id, name], {});";
    const at = std.mem.indexOf(u8, tick_items_source, accepted).?;
    break :tick_items_sql_refused tick_items_source[0..at] ++
        "db.execute(\"INSERT INTO items (id, name) \" + \"VALUES (?1, ?2)\", " ++
        "[id, name], {});" ++
        tick_items_source[at + accepted.len ..];
};

/// The cron with the visitor's user in a query's parameter: a cron's run
/// has none.
const tick_items_request_refused_source = tick_items_request_refused: {
    const accepted = "ctx.now, ctx.now - 1000]) };";
    const at = std.mem.indexOf(u8, tick_items_source, accepted).?;
    break :tick_items_request_refused tick_items_source[0..at] ++ "ctx.now, ctx.user]) };" ++
        tick_items_source[at + accepted.len ..];
};

/// The cron's prefetch under the names it had before `ctx` (`msg`, and
/// its type `PrefetchMessage`): refused, its help naming the new ones.
const tick_items_old_names_refused_source = tick_items_old_names_refused: {
    const accepted = "prefetch(ctx: PrefetchContext, db: PrefetchDb) {\n" ++
        "  return { clock: db.query(\"SELECT ?1 AS now, ?2 AS before\", " ++
        "[ctx.now, ctx.now - 1000]) };";
    const at = std.mem.indexOf(u8, tick_items_source, accepted).?;
    break :tick_items_old_names_refused tick_items_source[0..at] ++
        "prefetch(msg: PrefetchMessage, db: PrefetchDb) {\n" ++
        "  return { clock: db.query(\"SELECT ?1 AS now\", [msg.now]) };" ++
        tick_items_source[at + accepted.len ..];
};

const item_id = "0123456789abcdef0123456789abcdef";
const item_name = "project-test-item";

// The handlers' fingerprint in records and replay, a CALL as text, the
// failure page in development, a write the schema refuses, the function
// an annotation binds, a table of another build refused, a query
// parameter read for one trip, a recipe of the docs, and a whole number
// JavaScript would round: each in a
// file of its own, as this one is near the size past which a file is
// split. Each shares this file's helpers, so each is in this binary,
// not one of its own.
comptime {
    // The files with the longest tests first: the processes that share the
    // tests take them in this order (`test_shared` in build.zig), and one
    // of six minutes that is taken last is waited for alone.
    _ = @import("project_tests_migrations.zig");
    _ = @import("project_tests_shape.zig");
    _ = @import("project_tests_size.zig");
    _ = @import("project_tests_zig_size.zig");
    _ = @import("project_tests_check.zig");
    _ = @import("project_tests_check_pages.zig");
    _ = @import("project_tests_check_has.zig");
    _ = @import("project_tests_check_kept.zig");
    _ = @import("project_tests_check_units.zig");
    _ = @import("project_tests_check_workers.zig");
    _ = @import("project_tests_check_beside_dev.zig");
    _ = @import("project_tests_check_random.zig");
    _ = @import("project_tests_repl.zig");
    _ = @import("project_tests_assets.zig");
    _ = @import("project_tests_fingerprint.zig");
    _ = @import("project_tests_call_text.zig");
    _ = @import("project_tests_failure_page.zig");
    _ = @import("project_tests_mistakes.zig");
    _ = @import("project_tests_constraints.zig");
    _ = @import("project_tests_binding.zig");
    _ = @import("project_tests_build_digest.zig");
    _ = @import("project_tests_query_param.zig");
    _ = @import("project_tests_sql_effects.zig");
    _ = @import("project_tests_client.zig");
    _ = @import("project_tests_client_outcome.zig");
    _ = @import("project_tests_dev_refusal.zig");
    _ = @import("project_tests_dev_end.zig");
    _ = @import("project_tests_dev_repaint.zig");
    _ = @import("project_tests_stop.zig");
    _ = @import("project_tests_terminal.zig");
    _ = @import("project_tests_accounts.zig");
    _ = @import("project_tests_handle_answers.zig");
    _ = @import("project_tests_first_app.zig");
    _ = @import("project_tests_zig.zig");
    _ = @import("project_tests_zig_mistakes.zig");
    _ = @import("project_tests_zig_workers.zig");
    _ = @import("project_tests_rust.zig");
    _ = @import("project_tests_plugins.zig");
    _ = @import("project_tests_files.zig");
    _ = @import("project_tests_one_part.zig");
    _ = @import("project_tests_recipe_chaining_actions.zig");
    _ = @import("project_tests_recipe_one_source_of_truth.zig");
    _ = @import("project_tests_recipe_ask_dont_trust.zig");
    _ = @import("project_tests_recipe_keep_old_promises.zig");
    _ = @import("project_tests_load_failure.zig");
    _ = @import("project_tests_assert.zig");
    _ = @import("project_tests_shop.zig");
    _ = @import("project_tests_whole_numbers.zig");
    _ = @import("project_tests_reasons.zig");
    _ = @import("project_tests_places.zig");
    _ = @import("project_tests_sign_out.zig");
    _ = @import("project_tests_two_tabs.zig");
    _ = @import("project_tests_said_once.zig");
    _ = @import("project_tests_trace.zig");
    _ = @import("project_tests_handoff.zig");
    _ = @import("project_tests_write_places.zig");
    _ = @import("project_tests_guide.zig");
    _ = @import("project_tests_one_processor.zig");
}

test "scaffolded project: its own operations are executed and recorded" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    // A worker's timeout over the most stops the build, saying so.
    {
        var dir = try std.fs.openDirAbsolute(project, .{});
        defer dir.close();

        try dir.writeFile(.{ .sub_path = "src/stamp_late.ts", .data = stamp_late_refused_source });
        defer dir.writeFile(.{ .sub_path = "src/stamp_late.ts", .data = stamp_late_source }) catch
            @panic("the fixture's worker could not be written back");

        try shell.env.put("KISSLY_ZIG", zig_exe);
        try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
        try shell.pushd(project);
        defer shell.popd();

        const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
        try std.testing.expect(build.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), build.term.Exited);
        if (!build_said(build.stderr, "worker_timeout_too_long", "src/stamp_late.ts:5:12")) {
            std.debug.print("stderr: {s}\n", .{build.stderr});
            return error.TestUnexpectedResult;
        }
    }

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // The project's read operation.
    const list_empty = try dev.request(.GET, "/", null);
    try list_empty.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, list_empty.body, "No items yet") != null);

    // The project's write operation.
    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, created.body, "Created.") != null);

    const list_one = try dev.request(.GET, "/", null);
    try list_one.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, list_one.body, item_name) != null);

    // An operation that takes two round trips: the sidecar says which
    // operation the request is and what to read for it.
    const generated = try std.fs.cwd().readFileAlloc(
        shell.arena.allocator(),
        try shell.fmt("{s}/framework/project.generated.zig", .{project}),
        1024 * 1024,
    );
    try std.testing.expect(std.mem.indexOf(u8, generated, "null, // .find_item") != null);
    const found = try dev.request(.GET, "/find?q=test-it", null);
    try found.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, found.body, "found=" ++ item_name) != null);
    // Its prefetch declares two queries. Both are read, each under
    // its name.
    try std.testing.expect(std.mem.indexOf(u8, found.body, " total=1<") != null);

    // A handler dispatches a worker. The worker is given the item's id
    // and the data, reads the item, and names an operation; that one is
    // given the same id and the data the worker named it with, and
    // writes it.
    const stamp = "{\"id\":\"" ++ item_id ++ "\"}";
    const stamped = try dev.request(.POST, "/stamp", stamp);
    try stamped.expect_ok();
    try dev.wait_until_body(
        .GET,
        "/",
        "done:{\"name\":\"" ++ item_name ++ "-stamped\"}",
    );

    // What a worker and a handler pass to SQL arrives as it was given
    // (a fraction, a boolean), and a worker's query that fails throws:
    // it is not read as "no rows".
    const stamp_types = "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"types\"}";
    const typed = try dev.request(.POST, "/stamp", stamp_types);
    try typed.expect_ok();
    try dev.wait_until_body(.GET, "/", "types:2.5:1:query-threw:1:1.5:limit");

    // A worker that throws: its failure operation runs, told that it
    // threw and given the data it was dispatched with. The log says why,
    // in the worker's own words.
    const stamp_fail = "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"fail\"}";
    const refused = try dev.request(.POST, "/stamp", stamp_fail);
    try refused.expect_ok();
    try dev.wait_until_body(.GET, "/", "failed:threw:fail");
    try dev.wait_until_log_count("]: worker .stamp_item (dispatch op=", 1);
    try dev.wait_until_log_count("it stopped with an error, at " ++
        "src/stamp_item.ts:12:39; saved: nothing; cause: " ++
        "stamp refused; help: correct your code there. The run is not made again. Its " ++
        "failure action .stamp_failed is submitted", 1);

    // A worker that returns and names no action has failed the same way.
    const stamp_unsaid = "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"unsaid\"}";
    try (try dev.request(.POST, "/stamp", stamp_unsaid)).expect_ok();
    try dev.wait_until_body(.GET, "/", "failed:threw:unsaid");
    try dev.wait_until_log_count("cause: returned without naming an action; help: ", 1);

    // A worker past its own timeout (2 s; its function takes 60): its
    // failure operation is told no answer came when the 2 seconds are
    // up, not 60. Told apart by half a minute, since a busy machine is
    // seconds late (5.4 s with four gates at once, 2026-12-27).
    //
    // The 2 s count from when the run is given to a worker process, not
    // from the POST: a run waits for a ready process first. The process
    // that ran the failing run keeps running (a failed run costs its
    // process nothing, protocol 26), but on a slow machine the first two
    // may not both be ready yet. So the clock starts once every process
    // has said READY: the request process and the two worker processes.
    try dev.wait_until_log_count("[shm] READY sent", 1 + 2);
    const late_start_ms = std.time.milliTimestamp();
    const late = try dev.request(.POST, "/late", "{\"id\":\"" ++ item_id ++ "\"}");
    try late.expect_ok();
    try dev.wait_until_body(.GET, "/", "late:no_answer");
    const late_ms = std.time.milliTimestamp() - late_start_ms;
    if (late_ms < 2_000 or late_ms > 30_000) {
        std.debug.print("the late worker's failure action ran after {d} ms\n", .{late_ms});
        return error.TestUnexpectedResult;
    }
    try dev.wait_until_log_count("]: worker .stamp_late (dispatch op=", 1);
    try dev.wait_until_log_count("cause: it did not end within its " ++
        "`// timeout`, 2000 ms; help: give what it calls a time limit of its own, or the worker " ++
        "longer, with `// timeout`. Its failure action .late_failed is submitted", 1);

    // A handle that throws after it dispatched: the request fails and
    // its dispatch is discarded. The worker is not run (the log, read
    // below, holds neither the request nor an operation it named).
    const stamp_throw = "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"throw\"}";
    const thrown = try dev.request(.POST, "/stamp", stamp_throw);
    // A throw reaches the server as the sidecar's failure flag: the
    // client is told that nothing was changed and that trying again
    // will not help. Why is in the server's log, with the function and
    // the operation that threw.
    try thrown.expect_failure(.failed);
    // Under `dev` the page shows it too (`project_tests_failure_page.zig`);
    // a production page never does (`sim_sidecar_failures.zig`).
    try std.testing.expect(std.mem.indexOf(u8, thrown.body, "handle failed") != null);
    // The page gives the reference the line and the record carry.
    const thrown_reference = failure_page.reference_of(thrown.body) orelse
        return error.TestUnexpectedResult;
    try dev.wait_until_log_count(try shell.fmt(
        "ref={x:0>32}: error[sidecar_failed]: request .request_stamp (application, " ++
            "handle_pending): it stopped with an error, at src/request_stamp.ts:24:",
        .{thrown_reference},
    ), 1);
    try dev.wait_until_log_count("saved: nothing; cause: [handle] .request_stamp: handle " ++
        "failed after its dispatch; help: ", 1);

    // A handle whose helper reads the machine's clock: refused at the
    // call, in the sidecar, and the request fails as if the handle had
    // thrown, its dispatch discarded (the log, read below, holds nothing
    // for it).
    const stamp_clock = "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"clock\"}";
    const clocked = try dev.request(.POST, "/stamp", stamp_clock);
    try clocked.expect_failure(.failed);
    const clocked_reference = failure_page.reference_of(clocked.body) orelse
        return error.TestUnexpectedResult;
    try dev.wait_until_log_count(try shell.fmt(
        "ref={x:0>32}: error[sidecar_failed]: request .request_stamp (application, " ++
            "handle_pending): it stopped with an error, at src/",
        .{clocked_reference},
    ), 1);
    try dev.wait_until_log_count("cause: [handle] .request_stamp: uses `Date.now()`, which " ++
        "reads the machine's clock: use `ctx.now`, the action's time; help: ", 1);

    // A page of 100 KB, over a connection's own send buffer: sent from
    // a buffer the server lends, and received whole.
    const large_id = "fedcba9876543210fedcba9876543211";
    const large = try dev.request(
        .POST,
        "/big",
        "{\"id\":\"" ++ large_id ++ "\",\"size\":100000}",
    );
    try large.expect_ok();
    try std.testing.expectEqual(@as(usize, "<p></p>".len + 100_000), large.body.len);
    try std.testing.expect(std.mem.startsWith(u8, large.body, "<p>xxx"));
    try std.testing.expect(std.mem.endsWith(u8, large.body, "xxx</p>"));
    try std.testing.expectEqual(@as(usize, 100_000), std.mem.count(u8, large.body, "x"));

    // A page over what a response carries: the sidecar refuses it,
    // naming its size and the limit, and the request fails with its
    // write unapplied (the log, read below, holds no entry for it).
    const big_id = "fedcba9876543210fedcba9876543210";
    const big = try dev.request(
        .POST,
        "/big",
        "{\"id\":\"" ++ big_id ++ "\",\"size\":307200}",
    );
    // The SDK's refusal comes back as the same failure flag, answered
    // the same way.
    try big.expect_failure(.failed);
    try dev.wait_until_log_count(
        "[render] .big_page: page.html(markup, place): the page's markup would be 307207 bytes; " ++
            "the most a response carries is 130320",
        1,
    );
    const list_after_big = try dev.request(.GET, "/", null);
    try list_after_big.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, list_after_big.body, "big-page-100000") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_after_big.body, "big-page-307200") == null);

    // A status only this project defines reaches its render, and the
    // write its refusal keeps is applied and logged (below).
    const archived = try dev.request(.POST, "/archive", "{\"id\":\"" ++ item_id ++ "\"}");
    try archived.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, archived.body, "status=archived") != null);

    dev.stop();

    // Both writes are in the log under the numbers the project's
    // registry gave them, each with its one SQL statement.
    const create_item = try registry_value(shell, project, "create_item");
    const archive_item = try registry_value(shell, project, "archive_item");
    assert(create_item != archive_item);
    const created_count = try wal_entries_count(shell, project, create_item, 1);
    const archived_count = try wal_entries_count(shell, project, archive_item, 1);
    try std.testing.expectEqual(@as(u32, 1), created_count);
    try std.testing.expectEqual(@as(u32, 1), archived_count);

    // Four requests dispatched and were answered; each has its entry,
    // and its worker's run the entry of the operation it ended in: two
    // named `.item_stamped`, one threw and one named none, and
    // `.stamp_failed` ran for both. The fifth and the sixth threw (the
    // sixth refused the clock): nothing.
    // (A request's entry holds its dispatch and no write; each submitted
    // operation's holds its handle's one write.)
    const request_stamp = try registry_value(shell, project, "request_stamp");
    const item_stamped = try registry_value(shell, project, "item_stamped");
    const stamp_failed = try registry_value(shell, project, "stamp_failed");
    const requests = try wal_entries_count(shell, project, request_stamp, 0);
    const named = try wal_entries_count(shell, project, item_stamped, 1);
    const failed = try wal_entries_count(shell, project, stamp_failed, 1);
    try std.testing.expectEqual(@as(u32, 4), requests);
    try std.testing.expectEqual(@as(u32, 2), named);
    try std.testing.expectEqual(@as(u32, 2), failed);

    // Of the two pages, the one sent: its request's write.
    const big_page = try registry_value(shell, project, "big_page");
    try std.testing.expectEqual(@as(u32, 1), try wal_entries_count(shell, project, big_page, 1));

    try expect_failure_recorded(shell, project, thrown_reference, request_stamp);
    try expect_call_recorded(shell, project, create_item);
}

/// The failure record beside the project's database holds the thrown
/// request's record, under the reference its page gave: the handler's
/// failure, with the CALL and answer `kissly dev` keeps.
fn expect_failure_recorded(
    shell: *Shell,
    project: []const u8,
    reference: u128,
    operation: u16,
) !void {
    const path = try shell.fmt("{s}/site.db.failures", .{project});
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const file_header = failure_record.file_header_read(source) orelse
        return error.TestUnexpectedResult;
    // `dev` asks for the larger ring, with every call recorded.
    try std.testing.expectEqual(failure_record.slots_development, file_header.slot_count);

    var header: failure_record.SlotHeader = undefined;
    const index = failure_record.find(source, file_header.slot_count, reference, &header) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(reference, header.reference);
    try std.testing.expectEqual(operation, header.operation);
    try std.testing.expectEqual(@intFromEnum(failure_record.Cause.sidecar_failed), header.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.Kind.application), header.kind);
    try std.testing.expectEqual(@intFromEnum(failure_record.Outcome.failed), header.outcome);
    // The SDK's text, with where the handler threw after it.
    try std.testing.expect(std.mem.startsWith(
        u8,
        header.text(),
        "[handle] .request_stamp: handle failed after its dispatch",
    ));
    try std.testing.expect(header.call_len > 0);
    try std.testing.expect(header.answer_len > 0);
    const frames = try shell.arena.allocator().create([failure_record.frames_size]u8);
    try std.testing.expect(failure_record.slot_frames_read(
        source,
        file_header.slot_count,
        index,
        &header,
        frames,
    ));

    // `kissly failures` reads it back: the listing names the record,
    // and its reference's first 12 digits show it in full, its CALL
    // decoded. The project has only been run with `dev` (its build was
    // refused), so the CLI passes the command to the server `dev` built.
    try shell.pushd(project);
    defer shell.popd();

    const release = shell.cwd.access("framework/bin/server", .{});
    try std.testing.expectError(error.FileNotFound, release);
    try shell.cwd.access("framework/dev/bin/server", .{});

    const reference_hex = try shell.fmt("{x:0>32}", .{reference});
    const listing = try shell.exec_stdout("{cli} failures", .{ .cli = cli_exe });
    try std.testing.expect(std.mem.indexOf(u8, listing, reference_hex) != null);
    try std.testing.expect(std.mem.indexOf(u8, listing, ".request_stamp") != null);
    // A reader that has gone (`failures | head`) is no mistake of the
    // command's: nothing is said, and it exits 0.
    const piped = try shell.exec_raw("sh -c {script} {cli}", .{
        .script = "{ sleep 1; \"$0\" failures; echo \"exit $?\" >&2; } | true",
        .cli = cli_exe,
    });
    try std.testing.expectEqualStrings("exit 0\n", piped.stderr);
    const shown = try shell.exec_stdout(
        "{cli} failures {prefix}",
        .{ .cli = cli_exe, .prefix = reference_hex[0..12] },
    );
    try std.testing.expect(std.mem.indexOf(u8, shown, reference_hex) != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "[handle] .request_stamp") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "handle_render") != null);
    // The text holds the answer's bytes, those the file does.
    try shell.exec(
        "{cli} failures --export-text=stamp.json {prefix}",
        .{ .cli = cli_exe, .prefix = reference_hex[0..12] },
    );
    const text = try shell.cwd.readFileAlloc(shell.arena.allocator(), "stamp.json", 1 << 22);
    const answer = frames[header.call_len..][0..header.answer_len];
    const answer_hex = try shell.fmt("{}", .{std.fmt.fmtSliceHexLower(answer)});
    try std.testing.expect(std.mem.indexOf(u8, text, answer_hex) != null);
}

/// `dev` records every call (`--failures=calls`): a successful request
/// of `operation` has a call record, its CALL and answer kept, and its
/// writes' log entry named. `kissly failures` lists it only with
/// `--calls`, and shows it by its reference.
fn expect_call_recorded(shell: *Shell, project: []const u8, operation: u16) !void {
    const path = try shell.fmt("{s}/site.db.failures", .{project});
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = failure_record.file_header_read(source).?.slot_count;
    var header: failure_record.SlotHeader = undefined;
    const index = for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        if (header.answered() and header.operation == operation) break index;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 0), header.cause);
    try std.testing.expectEqual(@intFromEnum(failure_record.Stage.handle_pending), header.stage);
    try std.testing.expect(header.call_number >= 1);
    // Its one write went into a log entry.
    try std.testing.expect(header.applied_op > 0);
    try std.testing.expect(header.call_len > 0);
    try std.testing.expect(header.answer_len > 0);
    const frames = try shell.arena.allocator().create([failure_record.frames_size]u8);
    try std.testing.expect(failure_record.slot_frames_read(
        source,
        slot_count,
        @intCast(index),
        &header,
        frames,
    ));

    try shell.pushd(project);
    defer shell.popd();

    const reference_hex = try shell.fmt("{x:0>32}", .{header.reference});
    const failures_only = try shell.exec_stdout("{cli} failures", .{ .cli = cli_exe });
    try std.testing.expect(std.mem.indexOf(u8, failures_only, reference_hex) == null);
    try std.testing.expect(std.mem.indexOf(u8, failures_only, "  answered") == null);
    const listing = try shell.exec_stdout(
        "{cli} failures --calls",
        .{ .cli = cli_exe },
    );
    const line_start = std.mem.indexOf(u8, listing, reference_hex) orelse
        return error.TestUnexpectedResult;
    const line_end = std.mem.indexOfScalarPos(u8, listing, line_start, '\n').?;
    const line = listing[line_start..line_end];
    try std.testing.expect(std.mem.indexOf(u8, line, "  call ") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, ".create_item") != null);
    // Then how long its CALL took: under a tick, or some ticks.
    try std.testing.expect(std.mem.indexOf(u8, line, "  request  answered  ") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, " ms") or std.mem.endsWith(u8, line, ")"));
    const shown = try shell.exec_stdout(
        "{cli} failures {prefix}",
        .{ .cli = cli_exe, .prefix = reference_hex[0..12] },
    );
    try std.testing.expect(std.mem.indexOf(u8, shown, "outcome           answered") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "call function     handle_render") != null);
}

/// A handler that keeps state at the top of its module, which no input
/// names: the second request sees the first's count. Replayed alone, in
/// a fresh process, its second request answers what the first did: what
/// replay's comparison exists to catch. Its handle prints, as a
/// developer's log line does.
pub const count_seen_source =
    \\import type { RouteRequest, RouteResult, HandleContext, RenderContext, Page } from "kissly";
    \\
    \\let seen = 0;
    \\
    \\// [route] .count_seen
    \\// match GET /seen
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return { data: {} };
    \\}
    \\
    \\// [prefetch] .count_seen
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .count_seen
    \\export function handle(_ctx: HandleContext): string {
    \\  seen += 1;
    \\  console.log(`count_seen handle: seen=${seen}`);
    \\  return "ok";
    \\}
    \\
    \\// [render] .count_seen
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html(`<p>seen=${seen}</p>`, {});
    \\}
    \\
;

/// A handler that loops forever only when replayed. Its prefetch's
/// parameter is built in the handler, so it takes two trips, each a
/// CALL. Live, one sidecar process runs both: the first trip sets the
/// flag at the top of the module and the second answers. Replayed by
/// `--all`, the second CALL runs in a fresh process, where the flag was
/// never set.
const wait_primed_source =
    \\import type { RouteRequest, RouteResult, RenderContext, HandleContext, Page } from "kissly";
    \\import type { PrefetchContext, PrefetchDb } from "kissly";
    \\
    \\let primed = false;
    \\
    \\// [route] .wait_primed
    \\// match GET /primed
    \\// query q
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  return { data: { query: req.params.q || "" } };
    \\}
    \\
    \\// [prefetch] .wait_primed
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  primed = true;
    \\  const like = `%${String(ctx.data.query || "")}%`;
    \\  return { total: db.query("SELECT COUNT(*) AS n FROM items WHERE name LIKE ?1", [like]) };
    \\}
    \\
    \\// [handle] .wait_primed
    \\export function handle(_ctx: HandleContext): string {
    \\  while (!primed) {}
    \\  return "ok";
    \\}
    \\
    \\// [render] .wait_primed
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html("<p>primed</p>", {});
    \\}
    \\
;

test "scaffolded project: a recorded call is replayed, compared, and applies nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/count_seen.ts", .data = count_seen_source });

    try project_tests_secrets.prepare(shell, project);

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();
    try project_tests_secrets.check_cookie(&dev);

    // One trip, a write; two trips; a dispatch whose worker runs; a
    // handle that throws; a worker that throws; the counter, twice.
    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();
    const found = try dev.request(.GET, "/find?q=test-it", null);
    try found.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, found.body, "found=" ++ item_name) != null);
    const stamped = try dev.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    try worker_runs_wait(shell, dir, "stamp", 1);
    const thrown = try dev.request(
        .POST,
        "/stamp",
        "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"throw\"}",
    );
    try thrown.expect_failure(.failed);
    const thrown_reference = failure_page.reference_of(thrown.body) orelse
        return error.TestUnexpectedResult;
    const failed = try dev.request(
        .POST,
        "/stamp",
        "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"fail\"}",
    );
    try failed.expect_ok();
    try dev.wait_until_body(.GET, "/", "failed:threw:fail");
    const seen_first = try dev.request(.GET, "/seen", null);
    try std.testing.expect(std.mem.indexOf(u8, seen_first.body, "<p>seen=1</p>") != null);
    const seen_second = try dev.request(.GET, "/seen", null);
    try std.testing.expect(std.mem.indexOf(u8, seen_second.body, "<p>seen=2</p>") != null);

    dev.stop();

    const create_item = try registry_value(shell, project, "create_item");
    const find_item = try registry_value(shell, project, "find_item");
    const request_stamp = try registry_value(shell, project, "request_stamp");
    const count_seen = try registry_value(shell, project, "count_seen");
    const create_reference = (try record_newest(shell, project, create_item, .request, true))
        .reference;
    const find_reference = (try record_newest(shell, project, find_item, .request, true))
        .reference;
    const stamp_reference = (try record_newest(shell, project, request_stamp, .request, true))
        .reference;
    const seen_reference = (try record_newest(shell, project, count_seen, .request, true))
        .reference;
    const worker_run_reference = (try record_newest(shell, project, null, .worker_run, false))
        .reference;
    const stamp_runs = try worker_runs_count(shell, dir, "stamp");
    const files_before = try project_files_digest(shell, project);

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // A success: the same answer, exit 0.
    {
        const hex = try shell.fmt("{x:0>32}", .{create_reference});
        const replay = try shell.exec_raw("{cli} replay {prefix}", .{
            .cli = cli_exe,
            .prefix = hex[0..12],
        });
        try replay_expect(replay, 0, &.{
            try shell.fmt("replay {s} CALL 1\n", .{hex}),
            "action            .create_item(",
            "call function     handle_render",
            "same: the answer is the recorded one, byte for byte (",
        }, &.{});
    }
    // A dispatch: the same answer, and its worker is not run.
    {
        const replay = try shell.exec_raw("{cli} replay {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{stamp_reference}),
        });
        try replay_expect(replay, 0, &.{"same: the answer is the recorded one"}, &.{});
    }
    // Two trips: both CALLs, in their order; `--call` takes one.
    {
        const hex = try shell.fmt("{x:0>32}", .{find_reference});
        const replay = try shell.exec_raw("{cli} replay {reference}", .{
            .cli = cli_exe,
            .reference = hex,
        });
        try replay_expect(replay, 0, &.{
            try shell.fmt("replay {s} CALL 1\n", .{hex}),
            "call function     route_prefetch",
            try shell.fmt("replay {s} CALL 2\n", .{hex}),
            "call function     handle_render",
        }, &.{});
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, replay.stdout, "same: "));
        const second = try shell.exec_raw("{cli} replay --call=2 {reference}", .{
            .cli = cli_exe,
            .reference = hex,
        });
        try replay_expect(second, 0, &.{try shell.fmt("replay {s} CALL 2\n", .{hex})}, &.{
            "CALL 1",
        });
    }
    // A throw: the failure as recorded, and its error with its stack,
    // pointing into the handler's source.
    {
        const replay = try shell.exec_raw("{cli} replay {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{thrown_reference}),
        });
        try replay_expect(replay, 0, &.{
            "failed at handle_pending: sidecar_failed (application)",
            "failure text      [handle] .request_stamp: handle failed after its dispatch",
            "same: it fails as it did when recorded, with the same text.",
            "\n    at handle (src/request_stamp.ts:",
            // The `throw` of the fixture's handle.
            "src/request_stamp.ts:24:",
        }, &.{});
    }
    // State kept at the top of a module: the second request's answer is
    // not what a fresh process gives, and the difference is decoded. The
    // handler's print is shown.
    {
        const replay = try shell.exec_raw("{cli} replay {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{seen_reference}),
        });
        try replay_expect(replay, 1, &.{
            "count_seen handle: seen=1",
            "different: the answer is not the recorded one.\n",
            "  page differs from line 1, column 9\n",
            "    recorded      <p>seen=2</p>\n",
            "    now           <p>seen=1</p>\n",
            "state kept at the top of a module",
        }, &.{"same: "});
    }

    // Refusals, each with exit 2 and its reason.
    {
        const unknown = try shell.exec_raw("{cli} replay 00000000deadbeef", .{
            .cli = cli_exe,
        });
        try std.testing.expectEqual(@as(u8, 2), unknown.term.Exited);
        try std.testing.expect(std.mem.indexOf(
            u8,
            unknown.stderr,
            "no record has this reference",
        ) != null);

        const hex = try shell.fmt("{x:0>32}", .{create_reference});
        const call_absent = try shell.exec_raw("{cli} replay --call=3 {reference}", .{
            .cli = cli_exe,
            .reference = hex,
        });
        try replay_expect(call_absent, 2, &.{"no record of CALL 3"}, &.{});

        const worker_run = try shell.exec_raw("{cli} replay {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{worker_run_reference}),
        });
        try replay_expect(worker_run, 2, &.{"a worker's run is never replayed"}, &.{});
    }

    // Exported, the record replays from its own file, and gives the
    // same verdict. Damaged, it is refused.
    {
        const hex = try shell.fmt("{x:0>32}", .{seen_reference});
        try shell.exec("{cli} failures --export=seen.record {reference}", .{
            .cli = cli_exe,
            .reference = hex,
        });
        const replay = try shell.exec_raw("{cli} replay seen.record", .{ .cli = cli_exe });
        try replay_expect(replay, 1, &.{
            try shell.fmt("replay {s} CALL 1\n", .{hex}),
            "    recorded      <p>seen=2</p>\n",
        }, &.{});

        const exported = try dir.readFileAlloc(shell.arena.allocator(), "seen.record", 1 << 20);
        try std.testing.expectEqual(failure_record.file_size(1), exported.len);
        // A byte of the CALL, in the first slot's frames.
        exported[failure_record.header_size + failure_record.header_size + 20] ^= 0xff;
        try dir.writeFile(.{ .sub_path = "damaged.record", .data = exported });
        const damaged = try shell.exec_raw("{cli} replay damaged.record", .{ .cli = cli_exe });
        try replay_expect(damaged, 2, &.{"its frames do not match their checksum"}, &.{
            "--- the handlers' output ---",
        });
    }

    // Nothing was applied: the database, its log and the worker's runs
    // are as the server left them.
    try std.testing.expectEqual(stamp_runs, try worker_runs_count(shell, dir, "stamp"));
    try std.testing.expectEqual(files_before, try project_files_digest(shell, project));

    // The project gains an operation: its registry is another, and the
    // record, of the old one, is refused. `replay` built it, with a server
    // that knows the operation, and the server that ships is the one it
    // was, which `start` then does not run.
    {
        try shell.exec("{cli} build", .{ .cli = cli_exe });
        const shipped = try dir.statFile("framework/bin/server");
        try dir.writeFile(.{ .sub_path = "src/ping.ts", .data = ping_source });
        const replay = try shell.exec_raw("{cli} replay {reference}", .{
            .cli = cli_exe,
            .reference = try shell.fmt("{x:0>32}", .{create_reference}),
        });
        try replay_expect(replay, 2, &.{"recorded with another registry of actions"}, &.{});
        const shipped_after = try dir.statFile("framework/bin/server");
        try std.testing.expectEqual(shipped.inode, shipped_after.inode);
        try std.testing.expectEqual(shipped.mtime, shipped_after.mtime);
        const start = try shell.exec_raw("{cli} start", .{ .cli = cli_exe });
        try std.testing.expectEqual(@as(u32, 1), start.term.Exited);
        try std.testing.expect(std.mem.indexOf(u8, start.stderr, "was changed and checked, " ++
            "or replayed: ") != null);
    }
    // `dev`, its server and the replays were given the server's key, and
    // the project's code was not.
    try project_tests_secrets.check(shell, project, &.{ .requests, .worker, .replay, .build });
}

test "scaffolded project: replay --all gives every recorded call again, each alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/count_seen.ts", .data = count_seen_source });
    try dir.writeFile(.{ .sub_path = "src/wait_primed.ts", .data = wait_primed_source });

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    // The requests before the server had a sidecar sent no CALL: their
    // records are skipped.
    try dev.wait_until_serving();

    // A session: one trip, a write; two trips; a dispatch; a handle that
    // throws; a worker that throws, whose run is skipped and whose
    // failure operation is replayed; the counter, once.
    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();
    const found = try dev.request(.GET, "/find?q=test-it", null);
    try found.expect_ok();
    const stamped = try dev.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    try worker_runs_wait(shell, dir, "stamp", 1);
    const thrown = try dev.request(
        .POST,
        "/stamp",
        "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"throw\"}",
    );
    try thrown.expect_failure(.failed);
    const failed = try dev.request(
        .POST,
        "/stamp",
        "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"fail\"}",
    );
    try failed.expect_ok();
    try dev.wait_until_body(.GET, "/", "failed:threw:fail");
    const seen_first = try dev.request(.GET, "/seen", null);
    try std.testing.expect(std.mem.indexOf(u8, seen_first.body, "<p>seen=1</p>") != null);

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // Every call so far gives its recorded answer, the counter's too:
    // its one call saw the state of a module just loaded, as a fresh
    // process does. Run beside the server. The handlers' output is held
    // back.
    {
        const replay = try shell.exec_raw("{cli} replay --all", .{ .cli = cli_exe });
        try replay_expect(replay, 0, &.{
            " same, 0 different; skipped ",
            "  skipped 1: a worker's run (never replayed)\n",
        }, &.{ "different: ", "count_seen handle: seen=" });
        try std.testing.expect(std.mem.indexOf(u8, replay.stderr, "seen=") == null);
        try std.testing.expect(try all_replayed_count(replay.stdout) >= 9);
    }

    // The counter's second call saw what the first left. Live, in one
    // sidecar process, it answered seen=2; alone, seen=1.
    const seen_second = try dev.request(.GET, "/seen", null);
    try std.testing.expect(std.mem.indexOf(u8, seen_second.body, "<p>seen=2</p>") != null);
    // Live, the first trip set the flag its second trip waits for.
    const primed = try dev.request(.GET, "/primed?q=test", null);
    try std.testing.expect(std.mem.indexOf(u8, primed.body, "<p>primed</p>") != null);
    dev.stop();

    const count_seen = try registry_value(shell, project, "count_seen");
    const seen_reference = (try record_newest(shell, project, count_seen, .request, true))
        .reference;
    const seen_hex = try shell.fmt("{x:0>32}", .{seen_reference});
    const wait_primed = try registry_value(shell, project, "wait_primed");
    const primed_reference = (try record_newest(shell, project, wait_primed, .request, true))
        .reference;
    // The counter differs. The second trip of the flag's request loops:
    // its process is killed at the bound and it is said as a difference,
    // the run goes on, and nothing of it is left running. Without the
    // bound the run never ends: the test's own limit fails it.
    {
        const replay = try all_exec_bounded(shell, project);
        try replay_expect(replay, 1, &.{
            try shell.fmt("different: {s} CALL 1 .count_seen({d}), recorded ", .{
                seen_hex,
                count_seen,
            }),
            "  page differs from line 1, column 9\n",
            "    recorded      <p>seen=2</p>\n",
            "    now           <p>seen=1</p>\n",
            try shell.fmt("different: {x:0>32} CALL 2 .wait_primed({d}), recorded ", .{
                primed_reference,
                wait_primed,
            }),
            "  no answer in 10 s: its process was killed (live, a CALL is given 5 s)\n",
            " same, 2 different (2 with the handlers recorded, 0 with handlers changed " ++
                "since); skipped ",
            "  skipped 1: a worker's run (never replayed)\n",
            "Each CALL ran in a process of its own.",
            "kissly replay <reference>",
        }, &.{ "count_seen handle: seen=", try shell.fmt("{x:0>32} CALL 1", .{
            primed_reference,
        }) });
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, replay.stdout, "different: "));
        // Every other call was replayed: those of the first run, the
        // counter's second, and the flag's first trip.
        try std.testing.expect(try all_replayed_count(replay.stdout) >= 12);
        try std.testing.expectEqual(@as(u32, 0), try replay_processes_count(project));
    }

    // An exported record is replayed the same way.
    {
        try shell.exec("{cli} failures --export=seen.record {reference}", .{
            .cli = cli_exe,
            .reference = seen_hex,
        });
        const replay = try shell.exec_raw("{cli} replay --all seen.record", .{ .cli = cli_exe });
        try replay_expect(replay, 1, &.{
            try shell.fmt("different: {s} CALL 1 .count_seen(", .{seen_hex}),
            "replayed 1: 0 same, 1 different (1 with the handlers recorded, 0 with " ++
                "handlers changed since); skipped 0\n",
        }, &.{});
    }

    // --all takes no reference.
    {
        const replay = try shell.exec_raw("{cli} replay --all {reference}", .{
            .cli = cli_exe,
            .reference = seen_hex,
        });
        try replay_expect(replay, 2, &.{"--all replays every record"}, &.{});
    }
}

/// `kissly replay --all`, from the project's directory,
/// as `shell.exec_raw` runs it, but failed past a time limit, where
/// `exec_raw` would wait forever for a run that never ends. The limit
/// is the bound of the one CALL that loops (10 s) and the rest of the
/// run (a few seconds alone), with room for a machine running every
/// gate at once.
fn all_exec_bounded(shell: *Shell, project: []const u8) !std.process.Child.RunResult {
    const timeout_ns = 120 * std.time.ns_per_s;
    var child = try shell.spawn(.{
        .stdout_behavior = .Pipe,
        .stderr_behavior = .Pipe,
    }, "{cli} replay --all", .{ .cli = cli_exe });
    var poller = std.io.poll(shell.gpa, enum { stdout, stderr }, .{
        .stdout = child.stdout.?,
        .stderr = child.stderr.?,
    });
    defer poller.deinit();

    var timer = try std.time.Timer.start();
    while (true) {
        const elapsed_ns = timer.read();
        if (elapsed_ns >= timeout_ns) {
            _ = child.kill() catch {};
            std.debug.print("\nreplay --all did not end in {d} s ({s}); its output:\n" ++
                "{s}\n", .{
                timeout_ns / std.time.ns_per_s,
                project,
                poller.fifo(.stdout).readableSlice(0),
            });
            return error.ExecTimeout;
        }
        if (!try poller.pollTimeout(timeout_ns - elapsed_ns)) break;
    }
    const arena = shell.arena.allocator();
    return .{
        .term = try child.wait(),
        .stdout = try arena.dupe(u8, poller.fifo(.stdout).readableSlice(0)),
        .stderr = try arena.dupe(u8, poller.fifo(.stderr).readableSlice(0)),
    };
}

/// How many processes run in the project's directory: none once replay
/// and the server have ended, unless one was left behind. Each is
/// printed.
pub fn replay_processes_count(project: []const u8) !u32 {
    var project_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const project_real = try std.fs.cwd().realpath(project, &project_buffer);
    var proc = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
    defer proc.close();

    var count: u32 = 0;
    var entries = proc.iterate();
    while (try entries.next()) |entry| {
        const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
        var path_buffer: [64]u8 = undefined;
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/cwd", .{pid});
        // Ended since it was listed, or another user's.
        const cwd = std.fs.readLinkAbsolute(cwd_path, &cwd_buffer) catch continue;
        if (!std.mem.eql(u8, cwd, project_real)) continue;
        var line_buffer: [512]u8 = undefined;
        const line_path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/cmdline", .{pid});
        const line = std.fs.cwd().readFile(line_path, &line_buffer) catch "";
        std.debug.print("left running in {s}: {d} {s}\n", .{ project_real, pid, line });
        count += 1;
    }
    return count;
}

/// The number before `replayed`'s colon in `--all`'s summary.
fn all_replayed_count(stdout: []const u8) !u32 {
    const label = "replayed ";
    const start = (std.mem.lastIndexOf(u8, stdout, label) orelse
        return error.TestUnexpectedResult) + label.len;
    const end = std.mem.indexOfScalarPos(u8, stdout, start, ':') orelse
        return error.TestUnexpectedResult;
    return std.fmt.parseInt(u32, stdout[start..end], 10);
}

/// The newest record of `operation` (any, when null) of `slot_kind` in
/// the project's failure record, answered or not.
pub fn record_newest(
    shell: *Shell,
    project: []const u8,
    operation: ?u16,
    slot_kind: failure_record.SlotKind,
    answered: bool,
) !failure_record.SlotHeader {
    const path = try shell.fmt("{s}/site.db.failures", .{project});
    const file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    const source: failure_record.Target = .{ .file = file.handle };
    const slot_count = failure_record.file_header_read(source).?.slot_count;
    var newest: ?failure_record.SlotHeader = null;
    var header: failure_record.SlotHeader = undefined;
    for (0..slot_count) |index| {
        const read = failure_record.slot_header_read(source, slot_count, @intCast(index), &header);
        if (read != .valid) continue;
        if (header.slot_kind != @intFromEnum(slot_kind)) continue;
        if (header.answered() != answered) continue;
        if (operation) |value| if (header.operation != value) continue;
        if (newest) |kept| if (kept.sequence > header.sequence) continue;
        newest = header;
    }
    return newest orelse error.TestUnexpectedResult;
}

/// A digest of what a replay must not change: the database, SQLite's
/// own log beside it, the server's log, and the worker's runs.
fn project_files_digest(shell: *Shell, project: []const u8) !u64 {
    var hash = std.hash.Wyhash.init(0);
    const names = [_][]const u8{
        "site.db",
        "site.db-wal",
        "site.db.wal",
        "worker-runs.log",
    };
    for (names) |name| {
        const path = try shell.fmt("{s}/{s}", .{ project, name });
        const arena = shell.arena.allocator();
        const bytes = std.fs.cwd().readFileAlloc(arena, path, 64 << 20) catch |err|
            switch (err) {
                error.FileNotFound => "",
                else => return err,
            };
        hash.update(name);
        hash.update(std.mem.asBytes(&bytes.len));
        hash.update(bytes);
    }
    return hash.final();
}

/// A replay exited with `code`, its output holding every one of `holds`
/// and none of `lacks` (the handlers' output and stack are on its
/// standard error and output both: either is searched).
pub fn replay_expect(
    replay: std.process.Child.RunResult,
    code: u8,
    holds: []const []const u8,
    lacks: []const []const u8,
) !void {
    const exited = replay.term == .Exited and replay.term.Exited == code;
    const holds_all = for (holds) |text| {
        if (std.mem.indexOf(u8, replay.stdout, text) == null and
            std.mem.indexOf(u8, replay.stderr, text) == null) break false;
    } else true;
    const lacks_all = for (lacks) |text| {
        if (std.mem.indexOf(u8, replay.stdout, text) != null) break false;
    } else true;
    if (exited and holds_all and lacks_all) return;
    std.debug.print("\nreplay: {}, expected exit {d}\n" ++
        "--- stdout ---\n{s}\n--- stderr ---\n{s}\n", .{
        replay.term,
        code,
        replay.stdout,
        replay.stderr,
    });
    return error.TestUnexpectedResult;
}

test "scaffolded project: a prefetch's queries are read by name, one trip or two, at once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const names = [_][]const u8{ "pear", "plum", "peach", "apple", "apricot", "fig" };
    for (names, 0..) |name, index| {
        const created = try dev.request(.POST, "/", try shell.fmt(
            "{{\"id\":\"{x:0>32}\",\"name\":\"{s}\"}}",
            .{ index + 1, name },
        ));
        try created.expect_ok();
    }

    // One trip: the server reads both queries from the source, in
    // single quotes and in a template, and runs them before the sidecar
    // is called, as the SDK would have sent them.
    const generated = try std.fs.cwd().readFileAlloc(
        shell.arena.allocator(),
        try shell.fmt("{s}/framework/project.generated.zig", .{project}),
        1024 * 1024,
    );
    try std.testing.expect(std.mem.indexOf(u8, generated, "null, // .count_items") == null);
    // Decoded: the escaped quotes and the line continuation, and the
    // template's line breaks, written as Zig writes them.
    try std.testing.expect(std.mem.indexOf(
        u8,
        generated,
        "\"SELECT name FROM items WHERE name <> '' ORDER BY name LIMIT ?1\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        generated,
        "\"SELECT name\\n    FROM items -- every one\\n    ORDER BY name LIMIT 50\"",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "null, // .count_named") != null);
    const all = try dev.request(.GET, "/count", null);
    try all.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, all.body, "all first=apple count=6<") != null);

    // By name: the sidecar runs the operation's `route` and declares
    // its three queries, and the server runs them (two trips). One row,
    // many rows, one row: each under its own name.
    const named = try dev.request(.GET, "/count/named?by=ap", null);
    try named.expect_ok();
    try std.testing.expect(
        std.mem.indexOf(u8, named.body, "named lowest=apple names=apple,apricot n=2<") != null,
    );
    const none = try dev.request(.GET, "/count/named?by=zzz", null);
    try std.testing.expect(std.mem.indexOf(u8, none.body, "named lowest=none names= n=0<") != null);

    // At once, on every pipeline slot: each request is answered from
    // its own queries, whichever trips the others are in.
    var failures = std.atomic.Value(u32).init(0);
    var threads: [names.len]std.Thread = undefined;
    for (&threads, names) |*thread, name| {
        thread.* = try std.Thread.spawn(.{}, prefetch_requests_run, .{ dev.port, name, &failures });
    }
    for (&threads) |*thread| thread.join();
    if (failures.load(.monotonic) != 0) dev.log_print();
    try std.testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
}

test "scaffolded project: every phase is given the operation's time, and a prefetch reads it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // Items named by a time: one long past, one far ahead.
    const times = [_][]const u8{ "1000", "9999999999999" };
    for (times, 0..) |name, index| {
        const created = try dev.request(.POST, "/", try shell.fmt(
            "{{\"id\":\"{x:0>32}\",\"name\":\"{s}\"}}",
            .{ index + 1, name },
        ));
        try created.expect_ok();
    }

    const generated = try std.fs.cwd().readFileAlloc(
        shell.arena.allocator(),
        try shell.fmt("{s}/framework/project.generated.zig", .{project}),
        1024 * 1024,
    );
    try std.testing.expect(std.mem.indexOf(u8, generated, "null, // .clock_item") == null);
    try std.testing.expect(std.mem.indexOf(u8, generated, "null, // .clock_back") != null);

    // One trip. The server wrote `ctx.now` into both queries; the
    // handle and the render were given the same time.
    const id = "c10c" ++ "0" ** 28;
    const before_ms = std.time.milliTimestamp();
    const clock = try dev.request(.POST, "/clock", "{\"id\":\"" ++ id ++ "\"}");
    const after_ms = std.time.milliTimestamp();
    try clock.expect_ok();
    const prefetch_ms = try number_after(clock.body, "prefetch=");
    try std.testing.expectEqual(prefetch_ms, try number_after(clock.body, "render="));
    try expect_time_near(prefetch_ms, before_ms, after_ms);
    try std.testing.expect(std.mem.indexOf(u8, clock.body, "due=1000 dispatch=none<") != null);
    // The exact time: the same one, of which `now` is the milliseconds.
    const clock_us = try number_after(clock.body, "us=");
    try std.testing.expectEqual(prefetch_ms, @divFloor(clock_us, std.time.us_per_ms));

    const written = try dev.request(.GET, "/find?q=clock-", null);
    try written.expect_ok();
    const name = try shell.fmt("found=clock-{d}-{d} ", .{ prefetch_ms, prefetch_ms });
    try std.testing.expect(std.mem.indexOf(u8, written.body, name) != null);
    // The log entry, in seconds.
    const clock_item = try registry_value(shell, project, "clock_item");
    try std.testing.expectEqual(
        @divFloor(prefetch_ms, std.time.ms_per_s),
        try wal_entry_timestamp_last(shell, project, clock_item),
    );

    // Two trips, arithmetic on the time: the query's parameter is the
    // value the prefetch computed, from the time `route` was given too.
    const before_back_ms = std.time.milliTimestamp();
    const back = try dev.request(.GET, "/clock-back", null);
    const after_back_ms = std.time.milliTimestamp();
    try back.expect_ok();
    const route_ms = try number_after(back.body, "route=");
    try std.testing.expectEqual(route_ms, try number_after(back.body, "render="));
    try std.testing.expectEqual(route_ms - 86_400_000, try number_after(back.body, "before="));
    try expect_time_near(route_ms, before_back_ms, after_back_ms);
    const route_us = try number_after(back.body, "route_us=");
    try std.testing.expectEqual(route_us, try number_after(back.body, "render_us="));
    try std.testing.expectEqual(route_ms, @divFloor(route_us, std.time.us_per_ms));
    try std.testing.expect(std.mem.indexOf(u8, back.body, "routed=0 dispatch=none<") != null);

    // A call from a page: its order of dispatch reaches every phase, on
    // one trip and on two.
    const page_hex = "0123456789abcdef0123456789abcdef";
    const stated = [_]std.http.Header{.{ .name = "Engine-Request", .value = page_hex ++ " 42" }};
    const clock_called = try dev.request_headers(
        .POST,
        "/clock",
        "{\"id\":\"" ++ "c10d" ++ "0" ** 28 ++ "\"}",
        &stated,
    );
    try clock_called.expect_ok();
    // A later write, a later time, whatever the milliseconds say.
    try std.testing.expect(try number_after(clock_called.body, "us=") > clock_us);
    const clock_expected = "dispatch=" ++ page_hex ++ "/42<";
    try std.testing.expect(std.mem.indexOf(u8, clock_called.body, clock_expected) != null);
    const back_called = try dev.request_headers(.GET, "/clock-back", null, &stated);
    try back_called.expect_ok();
    try std.testing.expect(std.mem.indexOf(
        u8,
        back_called.body,
        "routed=42 dispatch=" ++ page_hex ++ "/42<",
    ) != null);
}

/// The decimal number after `label` in a page.
fn number_after(body: []const u8, label: []const u8) !i64 {
    const start = (std.mem.indexOf(u8, body, label) orelse return error.LabelMissing) + label.len;
    var end = start;
    while (end < body.len and std.ascii.isDigit(body[end])) end += 1;
    return std.fmt.parseInt(i64, body[start..end], 10);
}

test "scaffolded project: a cron runs at its interval and dispatches a worker" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    // A cron the build refuses stops it, saying why.
    const tick_path = "src/tick_items.ts";
    try build_refused(shell, project, tick_path, tick_items_unit_refused_source, .{
        .kind = "cron_every_unit",
        .place = tick_path ++ ":5:10",
    });
    try build_refused(shell, project, tick_path, tick_items_request_refused_source, .{
        .kind = "cron_prefetch_needs_request",
        .place = tick_path ++ ":7:4",
    });
    try build_refused(shell, project, tick_path, tick_items_old_names_refused_source, .{
        .kind = "prefetch_parameters",
        .place = tick_path ++ ":8:26",
    });
    try build_refused(shell, project, tick_path, tick_items_refusal_refused_source, .{
        .kind = "write_before_refusal",
        .place = tick_path ++ ":18:10",
    });
    try build_refused(shell, project, tick_path, tick_items_rows_refused_source, .{
        .kind = "write_rows_unstated",
        .place = tick_path ++ ":16:3",
    });
    try build_refused(shell, project, tick_path, tick_items_sql_refused_source, .{
        .kind = "sql_not_literal",
        .place = tick_path ++ ":16:14",
    });
    {
        var dir = try std.fs.openDirAbsolute(project, .{});
        defer dir.close();

        try dir.writeFile(.{ .sub_path = tick_path, .data = tick_items_source });
    }

    const before_ms = std.time.milliTimestamp();
    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();
    const serving_ms = std.time.milliTimestamp();

    // Two runs, each with the operation its worker named.
    const completed = "-cron\"}";
    const page = for (0..ready_poll_count_max) |_| {
        const list = dev.request(.GET, "/", null) catch null;
        if (list) |response| {
            if (std.mem.count(u8, response.body, completed) >= 2) break response.body;
        }
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else {
        dev.wait_ended_say("a cron to run twice", ready_poll_count_max);
        return error.CronNeverRanTwice;
    };

    // Each run's prefetch read the time its handle was given. The first
    // ran as soon as the sidecar was ready, and each began at least an
    // interval (1 s) after the one before it: after it ended.
    var times: [8]i64 = undefined;
    const count = try cron_times_read(page, &times);
    try std.testing.expect(count >= 2);
    try expect_time_near(times[0], before_ms, serving_ms + std.time.ms_per_s);
    for (times[0 .. count - 1], times[1..count]) |earlier, later| {
        try std.testing.expect(later >= earlier + std.time.ms_per_s);
    }

    dev.stop();

    // Each run is in the log with its write and its dispatch, and each
    // operation its worker named with its handle's write.
    const tick_items = try registry_value(shell, project, "tick_items");
    const item_stamped = try registry_value(shell, project, "item_stamped");
    try std.testing.expect(try wal_entries_count(shell, project, tick_items, 1) >= 2);
    try std.testing.expect(try wal_entries_count(shell, project, item_stamped, 1) >= 2);

    // And on a database put back as a trial neither runs, but by name.
    try project_tests_trial.check(shell, project);
    // And `kissly benchmark` runs neither, on the copy it makes.
    try project_tests_benchmark_trial.check(shell, project);
}

/// Write `refused` at `path` in the project, build, and expect the build
/// to fail saying `said`. The file is removed afterwards.
pub fn build_refused(
    shell: *Shell,
    project: []const u8,
    path: []const u8,
    refused: []const u8,
    said: struct { kind: []const u8, place: []const u8 },
) !void {
    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = path, .data = refused });
    defer dir.deleteFile(path) catch @panic("the refused fixture could not be removed");

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
    try std.testing.expect(build.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), build.term.Exited);
    if (!build_said(build.stderr, said.kind, said.place)) {
        std.debug.print("stderr: {s}\n", .{build.stderr});
        return error.TestUnexpectedResult;
    }
}

/// The build's output has an error or warning of `kind` whose first
/// place (`--> path:line:column`) is `place`, exactly: the diagnostic
/// as the build writes it, by its kind and where it points.
pub fn build_said(stderr: []const u8, kind: []const u8, place: []const u8) bool {
    assert(kind.len > 0);
    assert(place.len > 0);
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    var header = false;
    while (lines.next()) |line| {
        if (header) {
            const arrow = std.mem.indexOf(u8, line, "--> ") orelse return false;
            if (std.mem.eql(u8, line[arrow + "--> ".len ..], place)) return true;
        }
        header = false;
        for ([_][]const u8{ "error[", "warning[" }) |severity| {
            if (!std.mem.startsWith(u8, line, severity)) continue;
            const rest = line[severity.len..];
            header = std.mem.startsWith(u8, rest, kind) and
                std.mem.startsWith(u8, rest[kind.len..], "]: ");
        }
    }
    return false;
}

test "build_said: the kind and the place are matched exactly" {
    const stderr =
        \\error[worker_timeout_zero]: a worker's timeout is zero
        \\ --> src/a.ts:5:120
        \\  |
        \\
    ;
    try std.testing.expect(build_said(stderr, "worker_timeout_zero", "src/a.ts:5:120"));
    // A place that the said one begins with is another place.
    try std.testing.expect(!build_said(stderr, "worker_timeout_zero", "src/a.ts:5:12"));
    try std.testing.expect(!build_said(stderr, "worker_timeout_zero", "src/a.ts:5:1200"));
    // A kind that the said one begins with is another kind.
    try std.testing.expect(!build_said(stderr, "worker_timeout", "src/a.ts:5:120"));
}

/// The times of the cron's runs in the list page, in its order: each
/// item's name holds "tick-<prefetch's time>-<handle's time>", and the
/// two must be one. Returns how many were read.
fn cron_times_read(page: []const u8, times: []i64) !usize {
    var count: usize = 0;
    var rest = page;
    while (std.mem.indexOf(u8, rest, "tick-")) |at| {
        rest = rest[at + "tick-".len ..];
        const prefetch_ms = try number_after(rest, "");
        const separator = std.mem.indexOfScalar(u8, rest, '-') orelse return error.LabelMissing;
        const handle_ms = try number_after(rest[separator..], "-");
        try std.testing.expectEqual(prefetch_ms, handle_ms);
        if (count == times.len) return error.CronRunsTooMany;
        times[count] = handle_ms;
        count += 1;
    }
    return count;
}

/// A server's time for a request sent between the test's two readings
/// of its own clock. The server reads its clock once a tick (10 ms),
/// before the request it dispatches is read: allow one second.
fn expect_time_near(time_ms: i64, before_ms: i64, after_ms: i64) !void {
    assert(before_ms <= after_ms);
    const slack_ms = std.time.ms_per_s;
    try std.testing.expect(time_ms >= before_ms - slack_ms);
    try std.testing.expect(time_ms <= after_ms);
}

test "scaffolded project: a value of 60,000 bytes is written and read back whole" {
    // Once a value read was at most 4,096 bytes: the server stopped on
    // a longer one, and the SDK refused it. The limit is one, 65,535,
    // for a value written and read.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const long_id = "0123456789abcdef0123456789abc0de";
    const stored = try dev.request(.POST, "/long", "{\"id\":\"" ++ long_id ++ "\",\"size\":60000}");
    if (stored.status != .ok or stored.failure() != null) dev.log_print();
    try stored.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, stored.body, "Stored.") != null);

    const read = try dev.request(.GET, "/long/" ++ long_id, null);
    if (read.status != .ok or read.failure() != null) dev.log_print();
    try read.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, read.body, "length=60000 whole=true<") != null);

    // An id `route` returns that is not 32 lowercase hex digits names
    // nothing, though `store_long`'s own route takes any: the route
    // does not match. It is not padded with zeros and stored.
    for ([_][]const u8{ "ff", "0123456789ABCDEF0123456789ABC0DE" }) |id_refused| {
        const refused = try dev.request(.POST, "/long", try shell.fmt(
            "{{\"id\":\"{s}\",\"size\":1}}",
            .{id_refused},
        ));
        // The action is named in development.
        const said = "invalid request\nstore_long: ";
        try std.testing.expect(std.mem.startsWith(u8, refused.body, said));
    }
    const padded = try dev.request(.GET, "/long/" ++ "0" ** 30 ++ "ff", null);
    try std.testing.expect(std.mem.indexOf(u8, padded.body, "length=none whole=false<") != null);
    // Nor is a path's: the server refuses it before the sidecar is
    // asked, and names the action and the id in development.
    const path_refused = try dev.request(.GET, "/long/ff", null);
    const malformed_id = comptime failure_page.declined_words(.address_id_malformed);
    try std.testing.expectEqualStrings(
        "invalid request\nread_long: " ++ malformed_id ++ "ff\n",
        path_refused.body,
    );

    // The template's create_item refuses an item without an id.
    const nameless = try dev.request(.POST, "/", "{\"name\":\"no id\"}");
    const said = "invalid request\ncreate_item: ";
    try std.testing.expect(std.mem.startsWith(u8, nameless.body, said));
}

test "scaffolded project: body_max in .framework sets the body limits" {
    // A body of 15,000 bytes is over the scaffold's limit (8,192): the
    // server answers that it is too large. With `body_max = 20000` in
    // .framework it is read, and the handler gets all of it. A value that
    // is not a number of bytes in the range stops the build. The default
    // (4,096) builds a project with a worker: the framework makes room
    // for what its failure operation is given, with no setting.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.writeFile(.{ .sub_path = "src/echo_body.ts", .data = echo_body_source });
    const dot_framework = try dir.readFileAlloc(shell.arena.allocator(), ".framework", 4096);
    // The file as `kissly new` wrote it, with no body_max.
    assert(std.mem.endsWith(u8, dot_framework, scaffold_body_max));
    const dot_framework_new = dot_framework[0 .. dot_framework.len - scaffold_body_max.len];

    const text_len = 15_000 - "{\"text\":\"\"}".len;
    const body = try shell.fmt("{{\"text\":\"{s}\"}}", .{"e" ** text_len});
    assert(body.len == 15_000);
    const echoed = try shell.fmt("<p>echoed={d}</p>", .{text_len});

    // Refused by the build, naming the key, the value and the range.
    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    for ([_][]const u8{ "banana", "70000", "1023" }) |value| {
        try dir.writeFile(.{
            .sub_path = ".framework",
            .data = try shell.fmt("{s}body_max = {s}\n", .{ dot_framework_new, value }),
        });
        try shell.pushd(project);
        defer shell.popd();

        const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
        try std.testing.expect(build.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), build.term.Exited);
        const said = try shell.fmt("error[setting_invalid]: `body_max = {s}` is ", .{value});
        try std.testing.expect(std.mem.indexOf(u8, build.stderr, said) != null);
        try std.testing.expect(std.mem.indexOf(u8, build.stderr, "from 1024 to 65535") != null);
    }

    // A misspelt key is not ignored: it stops the build, naming the
    // file, the line, the key as written and the one it resembles.
    {
        try dir.writeFile(.{
            .sub_path = ".framework",
            .data = try shell.fmt("{s}body_mx = 20000\n", .{dot_framework_new}),
        });
        try shell.pushd(project);
        defer shell.popd();

        const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
        try std.testing.expect(build.term == .Exited);
        try std.testing.expectEqual(@as(u8, 1), build.term.Exited);
        const line = std.mem.count(u8, dot_framework_new, "\n") + 1;
        const said = try shell.fmt(
            "error[setting_unknown]: there is no setting `body_mx`\n" ++
                "  --> .framework:{d}\n" ++
                "  = help: write `body_max`\n",
            .{line},
        );
        if (std.mem.indexOf(u8, build.stderr, said) == null) {
            std.debug.print("stderr: {s}\n", .{build.stderr});
            return error.TestUnexpectedResult;
        }
    }

    // The default is less than a worker's failure operation may be
    // given, and builds: the framework sizes the message for it.
    {
        try dir.writeFile(.{ .sub_path = ".framework", .data = dot_framework_new });
        try shell.pushd(project);
        defer shell.popd();

        const build = try shell.exec_raw("{cli} build", .{ .cli = cli_exe });
        try std.testing.expect(build.term == .Exited);
        if (build.term.Exited != 0) {
            std.debug.print("stderr: {s}\n", .{build.stderr});
            return error.TestUnexpectedResult;
        }
    }

    // The scaffold's 8,192: the page says it is too large and names the
    // limit, and the log says which setting it is.
    try dir.writeFile(.{ .sub_path = ".framework", .data = dot_framework });
    {
        var dev = try ProjectServer.start(shell, project);
        defer dev.stop();

        try dev.wait_until_serving();
        const over = try dev.request(.POST, "/echo", body);
        if (over.failure() != .failed) dev.log_print();
        try std.testing.expectEqual(std.http.Status.ok, over.status);
        try std.testing.expectEqual(.failed, over.failure().?);
        for ([_][]const u8{ "What was sent is too large", "At most 8,192 bytes" }) |text| {
            try std.testing.expect(std.mem.indexOf(u8, over.body, text) != null);
        }
        try dev.wait_until_log_count("request too large: a body of 15000 bytes, the limit " ++
            "is 8192: body_max in .framework sets it", 1);

        const short = try dev.request(.POST, "/echo", "{\"text\":\"abc\"}");
        try short.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, short.body, "<p>echoed=3</p>") != null);
    }

    // `body_max = 20000`: read, and the handler sees the whole body.
    try dir.writeFile(.{
        .sub_path = ".framework",
        .data = try shell.fmt("{s}body_max = 20000\n", .{dot_framework_new}),
    });
    {
        var dev = try ProjectServer.start(shell, project);
        defer dev.stop();

        try dev.wait_until_serving();
        const long = try dev.request(.POST, "/echo", body);
        if (long.status != .ok or long.failure() != null) dev.log_print();
        try long.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, long.body, echoed) != null);
    }
}

/// One client of several: asks for the items named `name` both ways,
/// and for all of them, and counts every answer that is not its own.
fn prefetch_requests_run(port: u16, name: []const u8, failures: *std.atomic.Value(u32)) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const allocator = arena.allocator();
    const named = std.fmt.allocPrint(
        allocator,
        "named lowest={s} names={s} n=1<",
        .{ name, name },
    ) catch unreachable;
    const found = std.fmt.allocPrint(allocator, "found={s} total=1<", .{name}) catch unreachable;
    const requests = [_]struct { path: []const u8, expected: []const u8 }{
        .{
            .path = std.fmt.allocPrint(
                allocator,
                "/count/named?by={s}",
                .{name},
            ) catch unreachable,
            .expected = named,
        },
        .{
            .path = std.fmt.allocPrint(allocator, "/find?q={s}", .{name}) catch unreachable,
            .expected = found,
        },
        .{ .path = "/count", .expected = "all first=apple count=6<" },
    };
    for (0..30) |round| {
        const request = requests[round % requests.len];
        const body = prefetch_request(allocator, port, request.path) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        if (std.mem.indexOf(u8, body, request.expected) == null) {
            std.debug.print(
                "{s}: expected {s}, got {s}\n",
                .{ request.path, request.expected, body },
            );
            _ = failures.fetchAdd(1, .monotonic);
        }
    }
}

fn prefetch_request(allocator: std.mem.Allocator, port: u16, path: []const u8) ![]const u8 {
    var client = std.http.Client{ .allocator = allocator };
    defer client.deinit();

    var body = std.ArrayList(u8).init(allocator);
    const result = try client.fetch(.{
        .location = .{ .url = try std.fmt.allocPrint(
            allocator,
            "http://127.0.0.1:{d}{s}",
            .{ port, path },
        ) },
        .method = .GET,
        .response_storage = .{ .dynamic = &body },
    });
    if (result.status != .ok) return error.NotOk;
    if (failure_page.outcome_of(body.items) != null) return error.FailurePage;
    return body.items;
}

test "example shop: workers charge an order, send its email and make a product's thumbnail" {
    // The example's handlers (examples/ecommerce-ts) as a user's
    // project: the three workers it has, each from the request that
    // dispatches it to the row the operation it names writes, through
    // the real server, the real sidecar and its worker processes. And a
    // declined charge, tried again by the order's owner: a new request,
    // and a new dispatch.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const product_id = "000000000000000000000000000000a1";
    const order_id = "000000000000000000000000000000b2";
    const product = "{\"id\":\"" ++ product_id ++
        "\",\"name\":\"Widget\",\"price_cents\":250,\"inventory\":5}";
    const created = try dev.request_with_cookie(.POST, "/products", product, null);
    try created.response.expect_ok();
    // The browser of this test: an order is shown only to whoever
    // placed it (get_order.ts).
    const cookie = created.set_cookie orelse return error.TestUnexpectedResult;

    // create_order dispatches charge_payment. The worker reads the
    // order, "charges" it, and names payment_charged, which marks the
    // order paid with the charge's id (made from the attempt's key, the
    // order's id).
    const order = "{\"id\":\"" ++ order_id ++
        "\",\"items\":[{\"product_id\":\"" ++ product_id ++ "\",\"quantity\":2}]}";
    const ordered = try dev.request_with_cookie(.POST, "/orders", order, cookie);
    try ordered.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, ordered.response.body, "Order created") != null);
    const order_path = "/orders/" ++ order_id;
    try dev.wait_until_body_as(
        .GET,
        order_path,
        cookie,
        "payment: paid (ch_" ++ order_id ++ ")",
    );

    // Another browser can neither complete nor cancel the order: to
    // it the order does not exist, as an id no order has
    // (complete_order.ts, cancel_order.ts). Had either applied, the
    // owner's complete below would find the order no longer pending.
    const strangers = [_]struct { path: []const u8, payload: ?[]const u8 }{
        .{ .path = order_path ++ "/complete", .payload = "{\"result\":\"failed\"}" },
        .{ .path = order_path ++ "/cancel", .payload = null },
    };
    for (strangers) |stranger| {
        const refused = try dev.request_with_cookie(.POST, stranger.path, stranger.payload, null);
        try refused.response.expect_ok();
        try std.testing.expect(std.mem.indexOf(
            u8,
            refused.response.body,
            "Order not found",
        ) != null);
        // A browser of its own, not the owner's.
        const stranger_cookie = refused.set_cookie orelse return error.TestUnexpectedResult;
        try std.testing.expect(!std.mem.eql(
            u8,
            cookie_visitor(stranger_cookie),
            cookie_visitor(cookie),
        ));
    }

    // complete_order dispatches send_order_email when it is given an
    // address. The owner's browser: only it may act on the order.
    const completed = try dev.request_with_cookie(
        .POST,
        order_path ++ "/complete",
        "{\"result\":\"confirmed\",\"email\":\"buyer@example.com\"}",
        cookie,
    );
    try completed.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(
        u8,
        completed.response.body,
        "Order not found",
    ) == null);
    try dev.wait_until_body_as(.GET, order_path, cookie, "email: sent");

    // update_product dispatches process_image when it is given an
    // image. The order took two of the product and with them its
    // first version.
    const product_path = "/products/" ++ product_id;
    const updated = try dev.request(
        .PUT,
        product_path,
        "{\"name\":\"Widget\",\"price_cents\":250,\"inventory\":3,\"version\":2," ++
            "\"image_url\":\"https://example.com/widget.png\"}",
    );
    try updated.expect_ok();
    try dev.wait_until_body(
        .GET,
        product_path,
        "https://cdn.example.com/" ++ product_id ++ "/thumb.jpg",
    );

    // An order over the stand-in card's limit (100,000 cents): the
    // worker names payment_declined, and the page offers to try again.
    const pricey_id = "000000000000000000000000000000a2";
    const declined_id = "000000000000000000000000000000b3";
    const pricey = "{\"id\":\"" ++ pricey_id ++
        "\",\"name\":\"Gadget\",\"price_cents\":60000,\"inventory\":5}";
    const pricey_created = try dev.request_with_cookie(.POST, "/products", pricey, cookie);
    try pricey_created.response.expect_ok();
    const declined_order = "{\"id\":\"" ++ declined_id ++
        "\",\"items\":[{\"product_id\":\"" ++ pricey_id ++ "\",\"quantity\":2}]}";
    const declined = try dev.request_with_cookie(.POST, "/orders", declined_order, cookie);
    try declined.response.expect_ok();
    const declined_path = "/orders/" ++ declined_id;
    try dev.wait_until_body_as(.GET, declined_path, cookie, "payment: declined");
    try dev.wait_until_body_as(.GET, declined_path, cookie, "Try the payment again");

    // The owner tries again: its handle sets the payment charging and
    // dispatches the worker anew, under a new key. Declined again: the
    // card's limit did not change. (The page read after the retry's
    // answer shows `charging` until the second decline commits.)
    const retried = try dev.request_with_cookie(
        .POST,
        declined_path ++ "/retry_payment",
        null,
        cookie,
    );
    try retried.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(
        u8,
        retried.response.body,
        "Trying the payment again",
    ) != null);
    try dev.wait_until_body_as(.GET, declined_path, cookie, "payment: declined");

    dev.stop();

    // The operation each worker named is in the log once, with its one
    // write; the declined order's twice, once for each attempt; the
    // retry once, with its two (the new key, and `charging`).
    inline for (.{ "payment_charged", "order_email_sent", "image_processed" }) |named| {
        const operation = try registry_value(shell, project, named);
        try std.testing.expectEqual(
            @as(u32, 1),
            try wal_entries_count(shell, project, operation, 1),
        );
    }
    const payment_declined = try registry_value(shell, project, "payment_declined");
    const retry_payment = try registry_value(shell, project, "retry_payment");
    try std.testing.expectEqual(
        @as(u32, 2),
        try wal_entries_count(shell, project, payment_declined, 1),
    );
    try std.testing.expectEqual(
        @as(u32, 1),
        try wal_entries_count(shell, project, retry_payment, 2),
    );
}

test "example shop: an order is checked before it is placed" {
    // What examples/ecommerce-ts/src/create_order.ts refuses, and
    // what it does with a product listed twice; and what get_order.ts
    // refuses as an order's id. Through the real server and sidecar.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();
    // The shop's handlers, under a new project's settings.
    try project_tests_types.check(shell, project);

    const product_id = "000000000000000000000000000000a1";
    const created = try dev.request_with_cookie(
        .POST,
        "/products",
        "{\"id\":\"" ++ product_id ++ "\",\"name\":\"Widget\",\"price_cents\":250,\"inventory\":5}",
        null,
    );
    try created.response.expect_ok();
    const cookie = created.set_cookie orelse return error.TestUnexpectedResult;
    const inventory_path = "/products/" ++ product_id ++ "/inventory";
    const line = "{\"product_id\":\"" ++ product_id ++ "\",\"quantity\":";

    // A product listed twice is one line of both quantities: three and
    // three is more than the five there are, and nothing is taken.
    const over = try dev.request_with_cookie(
        .POST,
        "/orders",
        "{\"id\":\"000000000000000000000000000000b1\",\"items\":[" ++
            line ++ "3}," ++ line ++ "3}]}",
        cookie,
    );
    try over.response.expect_ok();
    const insufficient = "Insufficient inventory";
    try std.testing.expect(std.mem.indexOf(u8, over.response.body, insufficient) != null);
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">5</div>");

    // Two and one: three taken, one line of three.
    const order_id = "000000000000000000000000000000b2";
    const placed = try dev.request_with_cookie(
        .POST,
        "/orders",
        "{\"id\":\"" ++ order_id ++ "\",\"items\":[" ++ line ++ "2}," ++ line ++ "1}]}",
        cookie,
    );
    try placed.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, placed.response.body, "Order created") != null);
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">2</div>");
    try dev.wait_until_body_as(.GET, "/orders/" ++ order_id, cookie, "$7.50");

    // Not orders a page sends (no id, or one that is not 32 lowercase hex
    // digits; an item that is no product): refused by `route`, as a URL
    // nothing answers is. A quantity a person typed is answered in words
    // (project_tests_shop.zig).
    const refused = [_][]const u8{
        "{\"items\":[" ++ line ++ "1}]}",
        "{\"id\":\"\",\"items\":[" ++ line ++ "1}]}",
        "{\"id\":\"000000000000000000000000000000B3\",\"items\":[" ++ line ++ "1}]}",
        "{\"id\":\"b3\",\"items\":[" ++ line ++ "1}]}",
        "{\"id\":\"000000000000000000000000000000b3\"}",
        "{\"id\":\"000000000000000000000000000000b3\",\"items\":[{\"quantity\":1}]}",
    };
    const declined = comptime failure_page.declined_words(.returned_null);
    for (refused) |body| {
        const answer = try dev.request_with_cookie(.POST, "/orders", body, cookie);
        // `dev` says which action's route it was.
        try std.testing.expectEqualStrings(
            "invalid request\ncreate_order: " ++ declined ++ "\n",
            answer.response.body,
        );
    }
    // Not JSON: `route` turns it away as it does the wrong shape.
    const malformed = try dev.request_with_cookie(.POST, "/orders", "{\"id\":", cookie);
    try std.testing.expectEqualStrings(
        "invalid request\ncreate_order: " ++ declined ++ "\n",
        malformed.response.body,
    );
    try dev.wait_until_body(.GET, inventory_path, "<div class=\"inventory\">2</div>");

    // Eleven products: more than one handle may write. Said, not failed.
    var many = std.ArrayList(u8).init(shell.arena.allocator());
    try many.appendSlice("{\"id\":\"000000000000000000000000000000b4\",\"items\":[");
    for (0..11) |index| {
        if (index > 0) try many.append(',');
        try many.writer().print(
            "{{\"product_id\":\"{x:0>32}\",\"quantity\":1}}",
            .{0xc0 + index},
        );
    }
    try many.appendSlice("]}");
    const too_many = try dev.request_with_cookie(.POST, "/orders", many.items, cookie);
    try too_many.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(
        u8,
        too_many.response.body,
        "An order holds at most 10 products",
    ) != null);

    // An order's page is at 32 lowercase hex digits; nothing else
    // reaches its render, which puts the id into an attribute.
    const paths_refused = [_][]const u8{
        "/orders/x')%3Balert(1)%3B('",
        "/orders/000000000000000000000000000000B2",
        "/orders/" ++ order_id ++ "0",
    };
    for (paths_refused) |path| {
        const answer = try dev.request_with_cookie(.GET, path, null, cookie);
        // `dev` says that the id is what is wrong with it.
        const malformed_id = comptime failure_page.declined_words(.address_id_malformed);
        try std.testing.expectEqualStrings(
            try shell.fmt("invalid request\nget_order: {s}{s}\n", .{
                malformed_id, path["/orders/".len..],
            }),
            answer.response.body,
        );
    }
}

test "example shop: a visitor signs in with a code, is signed in on later requests, and out" {
    // The example's login (examples/ecommerce-ts): the cookie the
    // server sets for a new visitor, the handle that signs it in, the
    // `user` a later request's prefetch and render are given, and the
    // sign-out, through the real server and the real sidecar.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    // A new visitor: nobody signed in, and a cookie naming it.
    const first = try dev.request_with_cookie(.GET, "/login", null, null);
    try first.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, first.response.body, "<h1>Login</h1>") != null);
    const visitor_cookie = first.set_cookie orelse return error.TestUnexpectedResult;
    const visitor = cookie_visitor(visitor_cookie);
    try std.testing.expectEqualStrings("0" ** 32, cookie_user(visitor_cookie));

    // A code is asked for and given; the cookie is sent back each time.
    // Signed in: the same visitor, and the user made for the email, whose
    // id is its own (`verify_login_code.ts`).
    const email = "buyer@example.com";
    const user_cookie = try login(&dev, shell, project, email, visitor_cookie);
    const user = cookie_user(user_cookie);
    try std.testing.expect(!std.mem.eql(u8, user, visitor));
    try std.testing.expect(!std.mem.eql(u8, user, "0" ** 32));

    // A later request is the user's: its prefetch reads the account by
    // `ctx.user`, and its render sees it too.
    const signed_in = try dev.request_with_cookie(.GET, "/login", null, user_cookie);
    try signed_in.response.expect_ok();
    const expected = try shell.fmt(
        "<div data-user=\"{s}\">Signed in as {s}</div>",
        .{ user, email },
    );
    try std.testing.expect(std.mem.indexOf(u8, signed_in.response.body, expected) != null);
    try std.testing.expectEqual(@as(?[]const u8, null), signed_in.set_cookie);

    // Signed out: the same visitor, nobody signed in.
    const out = try dev.request_with_cookie(.POST, "/logout", null, user_cookie);
    try out.response.expect_ok();
    const out_cookie = out.set_cookie orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(visitor, cookie_visitor(out_cookie));
    try std.testing.expectEqualStrings("0" ** 32, cookie_user(out_cookie));
    const after = try dev.request_with_cookie(.GET, "/login", null, out_cookie);
    try std.testing.expect(std.mem.indexOf(u8, after.response.body, "<h1>Login</h1>") != null);

    // The code's request, replayed while `dev` runs: it draws the code
    // from `ctx.random`, and the record's seed draws the same one again.
    // The example's handlers replay as a scaffolded project's do.
    const request_login_code = try registry_value(shell, project, "request_login_code");
    const code_reference = (try record_newest(
        shell,
        project,
        request_login_code,
        .request,
        true,
    )).reference;
    try shell.pushd(project);
    defer shell.popd();

    const replay = try shell.exec_raw("{cli} replay {reference}", .{
        .cli = cli_exe,
        .reference = try shell.fmt("{x:0>32}", .{code_reference}),
    });
    try replay_expect(replay, 0, &.{
        "action            .request_login_code(",
        "same: the answer is the recorded one, byte for byte (",
    }, &.{});
}

// Two tests of one command: together they passed ten minutes on GitHub's
// machines (2026-12-31).
test "example shop: a benchmark plays the program's requests back for the three rates" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try project_tests_benchmark_rates.check_own(shell, project);
}

test "example shop: a benchmark of visitors who share a product says a rate at one connection" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try project_tests_benchmark_rates.check_shared(shell, project);
}

test "example shop: a benchmark against the last commit judges each action and the reads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try project_tests_benchmark_slower.check(shell, project);
}

test "example shop: signed in on two browsers, one signs out the other and stays" {
    // `logout_everywhere.ts` answers `{ signIn: user, revoke: true }`:
    // every cookie of the user issued before is ended; this browser's
    // new one is not.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const email = "two@example.com";
    var user_cookies: [2][]const u8 = undefined;
    for (&user_cookies) |*user_cookie| {
        const first = try dev.request_with_cookie(.GET, "/login", null, null);
        try first.response.expect_ok();
        const visitor_cookie = first.set_cookie orelse return error.TestUnexpectedResult;
        user_cookie.* = try login(&dev, shell, project, email, visitor_cookie);
    }
    // One user, two browsers.
    const user = cookie_user(user_cookies[0]);
    try std.testing.expectEqualStrings(user, cookie_user(user_cookies[1]));
    try std.testing.expect(!std.mem.eql(
        u8,
        cookie_visitor(user_cookies[0]),
        cookie_visitor(user_cookies[1]),
    ));
    const signed_in = try shell.fmt("<div data-user=\"{s}\">Signed in as {s}</div>", .{
        user, email,
    });
    for (user_cookies) |user_cookie| {
        const page = try dev.request_with_cookie(.GET, "/login", null, user_cookie);
        try std.testing.expect(std.mem.indexOf(u8, page.response.body, signed_in) != null);
    }

    // The second browser signs out everywhere else, and stays signed in
    // with a new cookie.
    const everywhere = try dev.request_with_cookie(
        .POST,
        "/logout/everywhere",
        null,
        user_cookies[1],
    );
    try everywhere.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, everywhere.response.body, "every other") != null);
    const kept = everywhere.set_cookie orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(cookie_visitor(user_cookies[1]), cookie_visitor(kept));
    try std.testing.expectEqualStrings(user, cookie_user(kept));
    const page_kept = try dev.request_with_cookie(.GET, "/login", null, kept);
    try std.testing.expect(std.mem.indexOf(u8, page_kept.response.body, signed_in) != null);
    try std.testing.expectEqual(@as(?[]const u8, null), page_kept.set_cookie);

    // The first browser, and the second's old cookie, name nobody now:
    // the same visitor, its cookie rewritten so.
    for (user_cookies) |ended_cookie| {
        const page = try dev.request_with_cookie(.GET, "/login", null, ended_cookie);
        try page.response.expect_ok();
        try std.testing.expect(std.mem.indexOf(u8, page.response.body, "<h1>Login</h1>") != null);
        const rewritten = page.set_cookie orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(cookie_visitor(ended_cookie), cookie_visitor(rewritten));
        try std.testing.expectEqualStrings("0" ** 32, cookie_user(rewritten));
    }
}

test "example shop: an open order page is sent again when its order is written" {
    // The example's live page (examples/ecommerce-ts/src/get_order.ts)
    // through the real server and the real sidecar, opened over a socket
    // as the page's script opens it: a write by the operation a worker
    // names and by a request is sent on the open stream; a write to a
    // table the page did not read sends nothing; a visitor's places are
    // bounded, and a place is given back when its client goes.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold_example(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    const product_id = "000000000000000000000000000000a1";
    const order_id = "000000000000000000000000000000b2";
    const created = try dev.request(
        .POST,
        "/products",
        "{\"id\":\"" ++ product_id ++ "\",\"name\":\"Widget\",\"price_cents\":250,\"inventory\":5}",
    );
    try created.expect_ok();

    // The engine's build, as a page names the engine's file: a stream
    // of another build is told the page is out of date.
    const build = try engine_build_of(&dev);

    // The page's script asks for the page itself when the document is
    // stamped live: its own address, order 0, `Engine-Stream`. One page
    // (a tab) per stream: the server keys a stream by its visitor, its
    // page and its operation.
    const order_path = "/orders/" ++ order_id;
    const stream_path = order_path;
    const page = try LiveStream.open(&dev, stream_path, null, build, 1);
    defer page.close();
    // A new visitor: the stream's headers name it.
    const cookie = page.set_cookie orelse return error.TestUnexpectedResult;
    const first = try page.page_next();
    try std.testing.expect(std.mem.indexOf(u8, first, "Order not found") != null);
    // The whole document, its signals script the build's.
    try std.testing.expect(std.mem.indexOf(u8, first, "data: html <!DOCTYPE html>\n") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        first,
        "data: + <script type=application/json data-k-s=",
    ) != null);

    // A worker's operation: the order is placed (one write to the
    // table the page read) and charged afterwards (payment_charged,
    // which charge_payment names, another). Events come until the page
    // shows the charge; the two writes may come as one event.
    // Placed by the stream's own browser: an order is shown only to
    // whoever placed it (get_order.ts).
    const ordered = try dev.request_with_cookie(
        .POST,
        "/orders",
        "{\"id\":\"" ++ order_id ++ "\",\"items\":[{\"product_id\":\"" ++ product_id ++
            "\",\"quantity\":2}]}",
        cookie,
    );
    try ordered.response.expect_ok();
    const paid = "payment: paid (ch_" ++ order_id ++ ")";
    for (0..3) |_| {
        const event = try page.page_next();
        if (std.mem.indexOf(u8, event, paid) != null) break;
        try std.testing.expect(std.mem.indexOf(u8, event, "payment: charging") != null);
    } else return error.StreamNeverShowedThePayment;

    // Another browser does not see it, on a navigation or on a stream,
    // and its stream is not sent the order's writes.
    const stranger = try dev.request(.GET, order_path, null);
    try stranger.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, stranger.body, "Order not found") != null);
    try std.testing.expect(std.mem.indexOf(u8, stranger.body, paid) == null);
    const stranger_page = try LiveStream.open(&dev, stream_path, null, build, 1);
    defer stranger_page.close();

    const stranger_first = try stranger_page.page_next();
    try std.testing.expect(std.mem.indexOf(u8, stranger_first, "Order not found") != null);

    // A request's write, by the owner's browser: only it may complete
    // the order (complete_order.ts).
    const completed = try dev.request_with_cookie(
        .POST,
        order_path ++ "/complete",
        "{\"result\":\"confirmed\"}",
        cookie,
    );
    try completed.response.expect_ok();
    const confirmed = try page.page_next();
    try std.testing.expect(std.mem.indexOf(u8, confirmed, "confirmed") != null);
    try std.testing.expect(std.mem.indexOf(u8, confirmed, paid) != null);
    try stranger_page.expect_quiet(stream_quiet_ms);

    // A write to a table the page did not read: nothing, not even an
    // equal page (unchanged pages are not sent, but no render is due).
    const other = try dev.request(
        .POST,
        "/products",
        "{\"id\":\"000000000000000000000000000000a3\",\"name\":\"Gadget\",\"price_cents\":100," ++
            "\"inventory\":1}",
    );
    try other.expect_ok();
    try page.expect_quiet(stream_quiet_ms);

    // The visitor's other places: three more streams (three more tabs),
    // and the next is refused with no page, told when to ask again, and
    // ended with the terminating chunk: the engine asks again after a
    // clean end too.
    var streams: [stream_places_per_visitor - 1]*LiveStream = undefined;
    for (&streams, 0..) |*stream, index| {
        stream.* = try LiveStream.open(&dev, stream_path, cookie, build, 2 + index);
        try std.testing.expect(stream.*.set_cookie == null);
        const opened = try stream.*.page_next();
        try std.testing.expect(std.mem.indexOf(u8, opened, "confirmed") != null);
    }
    defer {
        for (streams[0 .. streams.len - 1]) |stream| stream.close();
    }

    const refused_page = 2 + streams.len;
    const refused = try LiveStream.open(&dev, stream_path, cookie, build, refused_page);
    defer refused.close();

    const retry_ms = try refused.retry_next();
    try std.testing.expect(retry_ms >= stream_retry_first_min_ms);
    try std.testing.expect(retry_ms <= stream_retry_first_max_ms);
    try std.testing.expectEqual(@as(?[]const u8, null), try refused.event_next(stream_wait_ms));
    try std.testing.expect(refused.terminated);

    // A client that goes gives its place back: the next request is a
    // stream, once the server has seen the close.
    streams[streams.len - 1].close();
    const deadline_ms = std.time.milliTimestamp() + stream_wait_ms;
    const reopened = for (0..stream_wait_ms) |_| {
        const stream = try LiveStream.open(&dev, stream_path, cookie, build, refused_page);
        const event = (try stream.event_next(stream_wait_ms)) orelse {
            stream.close();
            return error.StreamEndedWithNoEvent;
        };
        if (std.mem.startsWith(u8, event, patch_event_head)) break stream;
        // Refused: the close was not seen yet.
        try std.testing.expect(std.mem.startsWith(u8, event, "retry: "));
        stream.close();
        if (std.time.milliTimestamp() > deadline_ms) return error.StreamPlaceNeverFreed;
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else unreachable;
    defer reopened.close();

    // A write to the table the page read that leaves the page as it
    // was (another order, and its charge): rendered again, equal to the
    // last page sent, and not sent.
    const second = try dev.request(
        .POST,
        "/orders",
        "{\"id\":\"000000000000000000000000000000b3\",\"items\":[{\"product_id\":\"" ++
            product_id ++ "\",\"quantity\":1}]}",
    );
    try second.expect_ok();
    try page.expect_quiet(stream_quiet_ms);
    // Watched meanwhile: only what has arrived is read.
    try reopened.expect_quiet(0);
}

/// A stream of the server's (`docs/internal/decision-live-updates.md`), opened over
/// a socket as the browser's engine opens a live document's own
/// (`docs/plans/client-travel.md`, section 5): a GET over HTTP/1.1 of
/// the page's address with `Engine-Request: <page> 0`, `Engine-Stream: 1`
/// and the engine's build. Read as it arrives: the headers, then the
/// chunks of the body, decoded, then the body's SSE events. Every wait
/// has a deadline.
const LiveStream = struct {
    socket: std.net.Stream,
    /// The `__Host-visit_id` the stream's headers set, if they set one.
    set_cookie: ?[]const u8,
    /// The bytes received, headers first; `chunks_pos` is the first not
    /// decoded yet.
    received: [received_max]u8,
    received_len: usize,
    chunks_pos: usize,
    /// The body, decoded from its chunks; `events_pos` is where the
    /// next event begins.
    body: [received_max]u8,
    body_len: usize,
    events_pos: usize,
    /// The terminating chunk was received: the server ended the stream
    /// (an engine's stream is ended with it, a refusal for room too).
    terminated: bool,
    /// The server closed the connection.
    closed: bool,

    const received_max = 256 * 1024;

    /// `page`: the number of the page (the tab) that asks, written as
    /// its 32 hex digits; never zero.
    fn open(
        dev: *const ProjectServer,
        path: []const u8,
        cookie: ?[]const u8,
        build: []const u8,
        page: usize,
    ) !*LiveStream {
        assert(page != 0);
        assert(build.len == 32);
        const stream = try dev.shell.arena.allocator().create(LiveStream);
        stream.* = .{
            .socket = try std.net.tcpConnectToAddress(
                std.net.Address.initIp4(.{ 127, 0, 0, 1 }, dev.port),
            ),
            .set_cookie = null,
            .received = undefined,
            .received_len = 0,
            .chunks_pos = 0,
            .body = undefined,
            .body_len = 0,
            .events_pos = 0,
            .terminated = false,
            .closed = false,
        };
        errdefer stream.socket.close();

        const cookie_line = if (cookie) |value|
            try dev.shell.fmt("Cookie: __Host-visit_id={s}\r\n", .{value})
        else
            "";
        try stream.socket.writeAll(try dev.shell.fmt(
            "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n" ++
                "Engine-Request: {x:0>32} 0\r\nEngine-Stream: 1\r\nEngine-Build: {s}\r\n" ++
                "{s}\r\n",
            .{ path, page, build, cookie_line },
        ));
        try stream.headers_read(dev.shell);
        return stream;
    }

    fn close(stream: *LiveStream) void {
        stream.socket.close();
    }

    /// The headers of a stream, and of its refusal: no length, chunked,
    /// never buffered by a proxy.
    fn headers_read(stream: *LiveStream, shell: *Shell) !void {
        const deadline_ms = std.time.milliTimestamp() + stream_wait_ms;
        const end = for (0..received_max) |_| {
            if (std.mem.indexOf(u8, stream.received[0..stream.received_len], "\r\n\r\n")) |end| {
                break end;
            }
            if (!try stream.fill(deadline_ms)) return error.StreamClosedInItsHeaders;
        } else unreachable;
        var lines = std.mem.splitSequence(u8, stream.received[0..end], "\r\n");
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK", lines.next().?);
        var chunked = false;
        var event_stream = false;
        var unbuffered = false;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.HeaderInvalid;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) return error.StreamHasLength;
            if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                chunked = std.mem.eql(u8, value, "chunked");
            }
            if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                event_stream = std.mem.eql(u8, value, "text/event-stream");
            }
            if (std.ascii.eqlIgnoreCase(name, "x-accel-buffering")) {
                unbuffered = std.mem.eql(u8, value, "no");
            }
            if (std.ascii.eqlIgnoreCase(name, "set-cookie")) {
                const prefix = "__Host-visit_id=";
                assert(std.mem.startsWith(u8, value, prefix));
                const value_end = std.mem.indexOfScalar(u8, value, ';') orelse value.len;
                stream.set_cookie = try shell.arena.allocator().dupe(
                    u8,
                    value[prefix.len..value_end],
                );
            }
        }
        try std.testing.expect(chunked);
        try std.testing.expect(event_stream);
        try std.testing.expect(unbuffered);
        stream.chunks_pos = end + "\r\n\r\n".len;
    }

    /// The next event that is a page (`kissly`), within
    /// `stream_wait_ms`.
    fn page_next(stream: *LiveStream) ![]const u8 {
        const event = try stream.event_next(stream_wait_ms) orelse return error.StreamEnded;
        if (!std.mem.startsWith(u8, event, patch_event_head)) {
            std.debug.print("\nnot a page: \"{s}\"\n", .{event});
            return error.StreamEventNotAPage;
        }
        return event;
    }

    /// The retry a refused stream is told, its one event.
    fn retry_next(stream: *LiveStream) !u32 {
        const event = try stream.event_next(stream_wait_ms) orelse return error.StreamEnded;
        const prefix = "retry: ";
        if (!std.mem.startsWith(u8, event, prefix)) {
            std.debug.print("\nnot a retry: \"{s}\"\n", .{event});
            return error.StreamEventNotARetry;
        }
        return std.fmt.parseInt(u32, event[prefix.len..], 10);
    }

    /// The next event, without the blank line that ends it, or null when
    /// the server ended the stream first. A heartbeat (an SSE comment)
    /// is not an event. Within `wait_ms`.
    fn event_next(stream: *LiveStream, wait_ms: u32) !?[]const u8 {
        const deadline_ms = std.time.milliTimestamp() + wait_ms;
        for (0..received_max) |_| {
            try stream.chunks_decode();
            const rest = stream.body[stream.events_pos..stream.body_len];
            if (std.mem.indexOf(u8, rest, "\n\n")) |end| {
                stream.events_pos += end + 2;
                if (rest[0] == ':') continue;
                return rest[0..end];
            }
            if (stream.closed or stream.terminated) {
                // An event cut in half is not one.
                try std.testing.expectEqual(@as(usize, 0), rest.len);
                return null;
            }
            if (!try stream.fill(deadline_ms)) stream.closed = true;
        }
        unreachable;
    }

    /// Nothing arrives for `wait_ms`: no event, no heartbeat, no close.
    fn expect_quiet(stream: *LiveStream, wait_ms: u32) !void {
        try stream.chunks_decode();
        try std.testing.expectEqual(stream.body_len, stream.events_pos);
        if (stream.fill(std.time.milliTimestamp() + wait_ms)) |connected| {
            try stream.chunks_decode();
            std.debug.print("\nsent when nothing was due (still open: {}): \"{s}\"\n", .{
                connected,
                stream.body[stream.events_pos..stream.body_len],
            });
            return error.StreamNotQuiet;
        } else |err| switch (err) {
            error.StreamTimeout => {},
            else => return err,
        }
    }

    /// Read what has arrived, waiting until `deadline_ms`; false when
    /// the server closed the connection.
    fn fill(stream: *LiveStream, deadline_ms: i64) !bool {
        // At the deadline, what has arrived is still read.
        const wait_ms = @max(0, deadline_ms - std.time.milliTimestamp());
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&fds, @intCast(wait_ms));
        if (ready == 0) return error.StreamTimeout;
        if (stream.received_len == received_max) return error.StreamOverflow;
        const count = std.posix.read(
            stream.socket.handle,
            stream.received[stream.received_len..],
        ) catch |err| switch (err) {
            // The server ended the connection with data unread on its
            // side (the request's): a close all the same.
            error.ConnectionResetByPeer => return false,
            else => return err,
        };
        stream.received_len += count;
        return count > 0;
    }

    /// Decode the whole chunks received into the body: a size line in
    /// hex, the bytes, CR LF. A chunk of size zero ends the body.
    fn chunks_decode(stream: *LiveStream) !void {
        for (0..received_max) |_| {
            const rest = stream.received[stream.chunks_pos..stream.received_len];
            const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse return;
            const size = try std.fmt.parseInt(usize, rest[0..line_end], 16);
            const data_start = line_end + 2;
            if (rest.len < data_start + size + 2) return;
            try std.testing.expectEqualStrings("\r\n", rest[data_start + size ..][0..2]);
            try std.testing.expect(!stream.terminated);
            if (size == 0) {
                stream.terminated = true;
            } else {
                if (stream.body_len + size > received_max) return error.StreamOverflow;
                stdx.copy_disjoint(
                    .exact,
                    u8,
                    stream.body[stream.body_len..][0..size],
                    rest[data_start..][0..size],
                );
                stream.body_len += size;
            }
            stream.chunks_pos += data_start + size + 2;
        }
        unreachable;
    }
};

/// How long an event the test expects is waited for: a re-render is due
/// at once, and sent within the 500 ms one stream waits between two
/// (`live_render_gap_ms` in `src/dte/constants.zig`).
const stream_wait_ms = 10_000;
/// How long a stream is watched for nothing: four times that gap.
const stream_quiet_ms = 2_000;
/// The places one visitor may hold (`live_streams_per_visitor_max`).
const stream_places_per_visitor = 4;
/// The retry the first refusal in 5 s is told: 5 s
/// (`live_retry_min_ms`), moved up to 20% either way
/// (`live_spread_percent`).
const stream_retry_first_min_ms = 4_000;
const stream_retry_first_max_ms = 6_000;
/// The first line of a page's event (`src/dte/client_wire.zig`).
const patch_event_head = "event: answer\n";

/// The engine's build of the project `dev` serves, read where a page
/// names the engine's file (`<script src=/engine-<build>.js>`).
fn engine_build_of(dev: *const ProjectServer) ![]const u8 {
    const page = try dev.request(.GET, "/", null);
    try page.expect_ok();
    const prefix = "<script src=/engine-";
    const start = (std.mem.indexOf(u8, page.body, prefix) orelse
        return error.PageNamesNoEngine) + prefix.len;
    if (page.body.len < start + 32) return error.PageNamesNoEngine;
    const build = page.body[start..][0..32];
    for (build) |digit| {
        if (!std.ascii.isHex(digit) or std.ascii.isUpper(digit)) return error.PageNamesNoEngine;
    }
    return try dev.shell.arena.allocator().dupe(u8, build);
}

/// A `__Host-visit_id` cookie's value: `<visitor>.<user>.<issued>.<signature>`,
/// each id 32 hex digits, the stamp 16 (`auth.zig`).
const cookie_value_len = 32 + 1 + 32 + 1 + 16 + 1 + 64;

pub fn cookie_visitor(value: []const u8) []const u8 {
    assert(value.len == cookie_value_len);
    return value[0..32];
}

pub fn cookie_user(value: []const u8) []const u8 {
    assert(value.len == cookie_value_len);
    return value[33..65];
}

/// The browser whose cookie is `visitor_cookie` signs in as `email`
/// with a code (`request_login_code.ts`, `verify_login_code.ts`): the
/// cookie that names it signed in.
pub fn login(
    dev: *const ProjectServer,
    shell: *Shell,
    project: []const u8,
    email: []const u8,
    visitor_cookie: []const u8,
) ![]const u8 {
    const requested = try dev.request_with_cookie(
        .POST,
        "/login/request",
        try shell.fmt("{{\"email\":\"{s}\"}}", .{email}),
        visitor_cookie,
    );
    try requested.response.expect_ok();
    try std.testing.expectEqual(@as(?[]const u8, null), requested.set_cookie);
    const code = try login_code_read(shell, project, email);
    const verified = try dev.request_with_cookie(
        .POST,
        "/login/verify",
        try shell.fmt("{{\"email\":\"{s}\",\"code\":\"{s}\"}}", .{ email, &code }),
        visitor_cookie,
    );
    try verified.response.expect_ok();
    try std.testing.expect(std.mem.indexOf(u8, verified.response.body, "Verified") != null);
    const user_cookie = verified.set_cookie orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(cookie_visitor(visitor_cookie), cookie_visitor(user_cookie));
    return user_cookie;
}

/// The last login code the log records for `email`: the write of
/// `request_login_code.ts` holds the email and then the code, each a
/// text parameter (`[tag][len u16 BE][bytes]`).
pub fn login_code_read(shell: *Shell, project: []const u8, email: []const u8) ![6]u8 {
    const path = try shell.fmt("{s}/site.db.wal", .{project});
    const bytes = try std.fs.cwd().readFileAlloc(shell.arena.allocator(), path, wal_size_max);
    const email_at = std.mem.lastIndexOf(u8, bytes, email) orelse return error.LoginCodeMissing;
    const code_at = email_at + email.len;
    if (code_at + 3 + 6 > bytes.len) return error.LoginCodeMissing;
    if (std.mem.readInt(u16, bytes[code_at + 1 ..][0..2], .big) != 6) {
        return error.LoginCodeMissing;
    }
    const code = bytes[code_at + 3 ..][0..6].*;
    for (code) |digit| if (!std.ascii.isDigit(digit)) return error.LoginCodeMissing;
    return code;
}

test "scaffolded project: dev reloads an edited handler and rebuilds for a new operation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    // Of this machine only, and it says so.
    try said_at(&dev, "Only this machine reaches it. For a phone, or in a container: " ++
        "--address=0.0.0.0");
    try std.testing.expect(!try address_reached("127.0.0.2", dev.port));

    const list_before = try dev.request(.GET, "/", null);
    try std.testing.expect(std.mem.indexOf(u8, list_before.body, "No items yet") != null);

    // A handler's body lives in the sidecar: the sidecar is restarted
    // and the same server goes on serving. A request served between
    // the two sidecar processes is also what once crashed the server.
    const list_source = try dir.readFileAlloc(
        shell.arena.allocator(),
        "src/list_items.ts",
        64 * 1024,
    );
    const list_edited = try std.mem.replaceOwned(
        u8,
        shell.arena.allocator(),
        list_source,
        "No items yet",
        "Nothing here yet",
    );
    assert(!std.mem.eql(u8, list_source, list_edited));
    try dir.writeFile(.{ .sub_path = "src/list_items.ts", .data = list_edited });
    // Ask nothing until the new sidecar process has been reading the
    // shared memory for a while. That is what a person does (edit,
    // then reload the page), and it is the order that crashed the
    // server: the new process found the last request still in its
    // slot and answered it a second time.
    try dev.wait_until_log_count("[shm] polling started", 2);
    std.time.sleep(sidecar_settle_ms * std.time.ns_per_ms);
    try dev.wait_until_body(.GET, "/", "Nothing here yet");

    // A new operation is compiled into the server: the server is
    // rebuilt and both are restarted, on the same port.
    try dir.writeFile(.{ .sub_path = "src/ping.ts", .data = ping_source });
    try dev.wait_until_body(.GET, "/ping", "pong");
    try dev.wait_until_body(.GET, "/", "Nothing here yet");

    // The server that is running is the rebuilt one, and nothing in
    // the log says a server died on the way. `dev` says it rebuilt once
    // the new server is ready, which is before its sidecar has paired
    // and served the page above, but a `dev` held up by a loaded machine
    // may say it after: waited for, not read once.
    try dev.wait_until_log_count("rebuilt\n", 2);
    const log_text = try dev.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "[server]  exited") == null);

    // For a phone: every address, as 127.0.0.2 is another of the machine.
    dev.stop();
    try shell.env.put("DEV_FLAGS", "--address=0.0.0.0");
    dev = try ProjectServer.start(shell, project);
    try dev.wait_until_serving();
    try said_at(&dev, "Every machine of your network reaches it, at this machine's address");
    try std.testing.expect(try address_reached("127.0.0.2", dev.port));
}

/// `dev` says where the site is, and in the next line who reaches it.
fn said_at(dev: *ProjectServer, reached: []const u8) !void {
    const line = try dev.shell.fmt("listening on http://localhost:{d}\n  {s}\n", .{
        dev.port, reached,
    });
    try dev.wait_until_log_count(line, 1);
}

/// Whether something listens on `ip` at `port`.
fn address_reached(ip: []const u8, port: u16) !bool {
    const address = try std.net.Address.parseIp(ip, port);
    const stream = std.net.tcpConnectToAddress(address) catch |err| switch (err) {
        error.ConnectionRefused => return false,
        else => return err,
    };
    stream.close();
    return true;
}

test "scaffolded project: a sidecar restart fails a running worker and reruns none" {
    // A worker's run may reach outside the database (a charge, an
    // email), so the server never runs one again by itself: whether it
    // got that far is not known. When `dev` replaces the processes that
    // run handlers (here, after a handler was edited):
    //   - a worker that finished is not run again: its effect outside
    //     the database would happen twice;
    //   - a worker that was running ends `no_answer`, its process gone,
    //     and its failure operation runs. It is not run again either:
    //     running it again is a person's decision, a new dispatch.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();

    // One worker runs and finishes.
    const stamped = try dev.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    try dev.wait_until_body(.GET, "/", "-stamped\"}");
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "stamp"));

    // A second runs and fails: it finished too.
    const other_id = "00000000000000000000000000000b0b";
    const other = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ other_id ++ "\",\"name\":\"other\"}",
    );
    try other.expect_ok();
    const failing = "{\"id\":\"" ++ other_id ++ "\",\"mode\":\"fail\"}";
    const failing_response = try dev.request(.POST, "/stamp", failing);
    try failing_response.expect_ok();
    try dev.wait_until_body(.GET, "/", "failed:threw:fail");
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "fail"));

    // A third is started and is still running (it waits ten seconds)
    // when the processes are replaced.
    const slow = "{\"id\":\"" ++ item_id ++ "\",\"mode\":\"slow\"}";
    const slow_response = try dev.request(.POST, "/stamp", slow);
    try slow_response.expect_ok();
    try worker_runs_wait(shell, dir, "slow", 1);

    // The slow one's process ends under it: no answer, and its failure
    // operation says so.
    const slow_failed = "failed:no_answer:slow";
    try handler_edit(shell, dir, "src/list_items.ts", "No items yet", "Nothing here yet");
    try dev.wait_until_log_count("[shm] polling started", 2);
    try dev.wait_until_log_count("rebuilt\n", 1);
    try dev.wait_until_body(.GET, "/", slow_failed);

    // Each ran once, the one cut off too, and none runs again after it.
    std.time.sleep(sidecar_settle_ms * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "stamp"));
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "slow"));
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "fail"));

    // And a restart with nothing running ends nothing and runs nothing.
    try handler_edit(shell, dir, "src/list_items.ts", "Nothing here yet", "Empty");
    try dev.wait_until_log_count("[shm] polling started", 3);
    try dev.wait_until_log_count("rebuilt\n", 2);
    try dev.wait_until_body(.GET, "/", slow_failed);
    std.time.sleep(sidecar_settle_ms * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "stamp"));
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "slow"));
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "fail"));
    // The log says why, once. (Were the server restarted too, it would
    // find the run unfinished in its log at start, and say that.)
    const log_text = try dev.log_read();
    const process_ended = "error[worker_process_ended]: worker .stamp_item (dispatch op=";
    const ended = std.mem.count(u8, log_text, process_ended);
    const unfinished = std.mem.count(u8, log_text, "unfinished in the log at start");
    try std.testing.expectEqual(@as(usize, 1), ended + unfinished);
}

test "scaffolded project: dev's server restarts a worker process it killed at a timeout" {
    // A worker that heeds no signal and never ends. At its timeout (1 s)
    // the server ends its run `no_answer` and its failure operation runs;
    // 5 s on, its process has not stopped, and the server kills its
    // group and starts it again: a later worker still runs. Twice over:
    // the second run waits for the first one's process to be gone, as
    // `dev` runs one of a worker at once, and takes the other process,
    // or the first one's place, started again.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const stuck_ids = [_][]const u8{
        "000000000000000000000000000005c1",
        "000000000000000000000000000005c2",
    };
    for (stuck_ids) |id| {
        const stuck_created = try dev.request(
            .POST,
            "/",
            try shell.fmt("{{\"id\":\"{s}\",\"name\":\"stuck\"}}", .{id}),
        );
        try stuck_created.expect_ok();
        const stuck = try dev.request(
            .POST,
            "/late",
            try shell.fmt("{{\"id\":\"{s}\",\"mode\":\"stuck\"}}", .{id}),
        );
        try stuck.expect_ok();
    }

    // Each run's failure operation, at its timeout.
    for (0..ready_poll_count_max) |_| {
        const list = try dev.request(.GET, "/", null);
        if (std.mem.count(u8, list.body, "late:no_answer") >= stuck_ids.len) break;
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else {
        dev.wait_ended_say("each stuck run's failure operation", ready_poll_count_max);
        return error.FailureOperationNeverRan;
    }
    try dev.wait_until_log_count("]: worker .stamp_stuck (dispatch op=", stuck_ids.len);

    // Each process, killed after the grace, its group by the server's
    // supervisor, which starts it again.
    try dev.wait_until_log_count("of its run's deadline: it is killed", stuck_ids.len);
    try dev.wait_until_log_count("killed (SIGKILL), as the server asked", stuck_ids.len);

    // A later worker runs.
    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();
    const stamped = try dev.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    try dev.wait_until_body(
        .GET,
        "/",
        "done:{\"name\":\"" ++ item_name ++ "-stamped\"}",
    );
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "stamp"));
}

test "scaffolded project: dev's reload has its server replace every sidecar process" {
    // `dev` runs the server as production does: the server starts the
    // sidecar and the worker processes, and only it kills them. A
    // handler's edit has it replace them all (`sidecars-restart`, on its
    // admin socket): each group is killed and started again with the
    // new code, and the server goes on. A worker that heeds no signal,
    // run in a process started so, is still ended at its timeout and its
    // process killed after the grace, and started again.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    const server = (try dev.dev_server_pid()).?;
    const requests_first = try role_processes_wait(shell, server, "requests", 1, &.{});
    const workers_first = try role_processes_wait(shell, server, "worker", 2, &.{});

    try handler_edit(shell, dir, "src/list_items.ts", "No items yet", "Nothing here yet");
    try dev.wait_until_log_count("rebuilt\n", 1);
    try dev.wait_until_body(.GET, "/", "Nothing here yet");

    // Each process is a new one, and each group before is gone whole.
    // The server is the same one.
    const workers_second = try role_processes_wait(shell, server, "worker", 2, workers_first);
    _ = try role_processes_wait(shell, server, "requests", 1, requests_first);
    for ([_][]const std.posix.pid_t{ requests_first, workers_first }) |groups| {
        for (groups) |group| try group_gone_wait(group);
    }
    try std.testing.expectEqual(@as(?std.posix.pid_t, server), try dev.dev_server_pid());

    // Runs that heed no signal, in the processes started again.
    const stuck_ids = [_][]const u8{
        "000000000000000000000000000005d1",
        "000000000000000000000000000005d2",
    };
    for (stuck_ids) |id| {
        const created = try dev.request(
            .POST,
            "/",
            try shell.fmt("{{\"id\":\"{s}\",\"name\":\"stuck\"}}", .{id}),
        );
        try created.expect_ok();
        const stuck = try dev.request(
            .POST,
            "/late",
            try shell.fmt("{{\"id\":\"{s}\",\"mode\":\"stuck\"}}", .{id}),
        );
        try stuck.expect_ok();
    }
    try dev.wait_until_log_count("]: worker .stamp_stuck (dispatch op=", stuck_ids.len);
    try dev.wait_until_log_count("of its run's deadline: it is killed", stuck_ids.len);
    try dev.wait_until_log_count("killed (SIGKILL), as the server asked", stuck_ids.len);
    _ = try role_processes_wait(shell, server, "worker", 2, workers_second);
    for (workers_second) |group| try group_gone_wait(group);

    // A later worker runs, in a process started again.
    const created = try dev.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();
    const stamped = try dev.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    try dev.wait_until_body(
        .GET,
        "/",
        "done:{\"name\":\"" ++ item_name ++ "-stamped\"}",
    );
    try std.testing.expectEqual(@as(u32, 1), try worker_runs_count(shell, dir, "stamp"));

    const log_text = try dev.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "[server]  exited") == null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "server rebuilt") == null);
}

/// Until `parent` has exactly `count` children of `role`, none of them in
/// `before`. Returns their pids, each its group's (the server starts each
/// in a group of its own).
fn role_processes_wait(
    shell: *Shell,
    parent: std.posix.pid_t,
    role: []const u8,
    count: u32,
    before: []const std.posix.pid_t,
) ![]const std.posix.pid_t {
    assert(count > 0);
    for (0..ready_poll_count_max) |_| {
        const pids = try ProjectServer.processes_of_role(shell, parent, role);
        const fresh = for (pids) |pid| {
            if (std.mem.indexOfScalar(std.posix.pid_t, before, pid) != null) break false;
        } else true;
        if (pids.len == count and fresh) return pids;
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    }
    return error.RoleProcessesNeverRan;
}

/// Until no process is left in the group `group`.
fn group_gone_wait(group: std.posix.pid_t) !void {
    assert(group > 0);
    for (0..ready_poll_count_max) |_| {
        std.posix.kill(-group, 0) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    }
    return error.GroupOutlivedItsKill;
}

/// Replace `before` by `after` in a handler file of the project.
pub fn handler_edit(
    shell: *Shell,
    dir: std.fs.Dir,
    path: []const u8,
    before: []const u8,
    after: []const u8,
) !void {
    const arena = shell.arena.allocator();
    const source = try dir.readFileAlloc(arena, path, 64 * 1024);
    const edited = try std.mem.replaceOwned(u8, arena, source, before, after);
    assert(!std.mem.eql(u8, source, edited));
    try dir.writeFile(.{ .sub_path = path, .data = edited });
}

/// How many times the fixture's worker ran in `mode`: its lines in
/// `worker-runs.log`.
fn worker_runs_count(shell: *Shell, dir: std.fs.Dir, mode: []const u8) !u32 {
    const arena = shell.arena.allocator();
    const text = dir.readFileAlloc(arena, "worker-runs.log", 64 * 1024) catch |err|
        switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, mode)) count += 1;
    }
    return count;
}

fn worker_runs_wait(shell: *Shell, dir: std.fs.Dir, mode: []const u8, count: u32) !void {
    for (0..ready_poll_count_max) |_| {
        if (try worker_runs_count(shell, dir, mode) >= count) return;
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    }
    return error.WorkerNeverRan;
}

test "scaffolded project: the CLI passes the server's commands on to the built server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    try shell.pushd(project);
    defer shell.popd();

    // `reset` is a command of the project's server, which the CLI
    // does not hold. Before a build there is no server to pass it to,
    // and the CLI says so instead of calling it an unknown command.
    const reset_line = "{cli} reset";
    const database = "site.db";
    try shell.cwd.writeFile(.{ .sub_path = database, .data = "{}\n" });
    const unbuilt = try shell.exec_raw(reset_line, .{ .cli = cli_exe });
    try std.testing.expect(unbuilt.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), unbuilt.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, unbuilt.stderr, "kissly build") != null);
    // The server `dev` runs would do too, for this one and for
    // `failures`: with neither, the CLI names both ways to have one.
    try std.testing.expect(std.mem.indexOf(u8, unbuilt.stderr, "kissly dev") != null);
    const unread = try shell.exec_raw("{cli} failures forwarded", .{ .cli = cli_exe });
    try std.testing.expect(unread.term == .Exited);
    try std.testing.expectEqual(@as(u8, 1), unread.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, unread.stderr, "kissly build") != null);
    try std.testing.expect(std.mem.indexOf(u8, unread.stderr, "kissly dev") != null);

    try shell.exec("{cli} build", .{ .cli = cli_exe });

    // After it, the same command line is the server's: its output and
    // its exit code. The file is no database: it is kept, and nothing is
    // left beside it. (`project_tests_files.zig` has it delete one.)
    const built = try shell.exec_raw(reset_line, .{ .cli = cli_exe });
    try std.testing.expectEqual(@as(u8, 1), built.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, built.stderr, "is not a database") != null);
    try shell.cwd.access(database, .{});
    try std.testing.expectError(error.FileNotFound, shell.cwd.access(database ++ ".wal", .{}));

    // The command it was until 2026-12-28, whatever came after it.
    const gone = try shell.exec_raw("{cli} schema --data=. reset", .{ .cli = cli_exe });
    try std.testing.expectEqual(@as(u8, 1), gone.term.Exited);
    try std.testing.expect(std.mem.indexOf(u8, gone.stderr, "write `kissly reset`") != null);

    // `dev` on a site's data says whose it is, before anything is changed:
    // here before it is refused, for a project with no src/.
    const site = try shell.fmt("{s}-site", .{project});
    defer std.fs.cwd().deleteTree(site) catch {};

    try shell.exec("{cli} create --data={site}", .{ .cli = cli_exe, .site = site });
    const settings = try shell.cwd.readFileAlloc(shell.arena.allocator(), ".framework", 1 << 16);
    try shell.cwd.writeFile(.{
        .sub_path = ".framework",
        .data = try shell.fmt("{s}\ndata = {s}\n", .{ settings, site }),
    });
    try shell.cwd.rename("src", "src-away");
    const warned = try shell.exec_raw("{cli} dev", .{ .cli = cli_exe });
    try std.testing.expectEqual(@as(u8, 1), warned.term.Exited);
    const site_warning = "warning: {s}/site.db is a site's data, and `dev` changes it";
    try std.testing.expectStringStartsWith(
        warned.stderr,
        try shell.fmt(site_warning, .{site}),
    );
    try shell.cwd.rename("src-away", "src");

    // A command that is neither's is still refused.
    const unknown = try shell.exec_raw("{cli} serve", .{ .cli = cli_exe });
    try std.testing.expect(unknown.term == .Exited);
    try std.testing.expect(unknown.term.Exited != 0);
}

test "scaffolded project: the built server runs and restarts its sidecar and its worker processes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try project_tests_secrets.prepare(shell, project);
    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build", .{ .cli = cli_exe });
    }

    // Short, and not in the project: a socket path has 107 bytes.

    // Two servers, one after the other, on one port: held, so that no
    // other process takes it between them.
    var held = try PortHeld.take();
    defer held.release();

    const port = held.port;
    var server = try ProjectServer.start_built(shell, project, port);
    defer server.stop();
    // What a server leaves when it is killed, as this one is: its two
    // regions of shared memory. The next server on the port replaces
    // them (below); the last one's are removed here.
    defer paths.shared_memory_remove(port);

    try server.wait_until_body(.GET, "/", "No items yet");
    try project_tests_secrets.check_cookie(&server);

    // The project has a worker: beside its sidecar, the server runs its
    // worker processes, six unless told otherwise.
    const workers_first = try worker_pids_wait(&server, null);

    // The sidecar dies. The server starts another, which attaches to
    // the same shared memory and serves.
    const sidecar_first = (try server.sidecar_pid()).?;
    try std.posix.kill(-sidecar_first, std.posix.SIG.KILL);
    const sidecar_second = for (0..ready_poll_count_max) |_| {
        if (try server.sidecar_pid()) |pid| {
            if (pid != sidecar_first) break pid;
        }
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else return error.SidecarNeverRestarted;
    try server.wait_until_body(.GET, "/", "No items yet");

    // A worker process dies. The server starts another in its place;
    // the others go on.
    try std.posix.kill(-workers_first[0], std.posix.SIG.KILL);
    const workers_second = try worker_pids_wait(&server, workers_first[0]);
    for (workers_first[1..]) |pid| {
        const kept = std.mem.indexOfScalar(std.posix.pid_t, workers_second, pid);
        try std.testing.expect(kept != null);
    }

    // A worker still runs, and the operation it names commits.
    const created = try server.request(
        .POST,
        "/",
        "{\"id\":\"" ++ item_id ++ "\",\"name\":\"" ++ item_name ++ "\"}",
    );
    try created.expect_ok();
    const stamped = try server.request(.POST, "/stamp", "{\"id\":\"" ++ item_id ++ "\"}");
    try stamped.expect_ok();
    try server.wait_until_body(
        .GET,
        "/",
        "done:{\"name\":\"" ++ item_name ++ "-stamped\"}",
    );

    // The server dies. Its sidecar and its worker processes notice and
    // exit: nothing is left running. Only the server is killed here.
    server.kill_server();
    const sidecars = [_]std.posix.pid_t{sidecar_second};
    for ([_][]const std.posix.pid_t{ &sidecars, workers_second }) |pids| {
        for (pids) |pid| {
            for (0..ready_poll_count_max) |_| {
                std.posix.kill(pid, 0) catch |err| switch (err) {
                    error.ProcessNotFound => break,
                    else => return err,
                };
                std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
            } else return error.SidecarOutlivedServer;
        }
    }

    // A second server on the same port takes over the first one's
    // shared memory instead of adding its own to it, and serves the
    // database the first one left: the item, stamped.
    try std.testing.expectEqual(@as(u32, 2), try paths.shared_memory_count(port));
    server = try ProjectServer.start_built(shell, project, port);
    try server.wait_until_body(
        .GET,
        "/",
        "done:{\"name\":\"" ++ item_name ++ "-stamped\"}",
    );
    // Its own port's pair only: another checkout's tests on this
    // machine have servers of their own (`paths.shared_memory`).
    try std.testing.expectEqual(@as(u32, 2), try paths.shared_memory_count(port));

    const log_text = try server.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);

    // The second server dies as the first did, and what it started
    // goes with it too: this test once ended with them running.
    const sidecar_last = (try server.sidecar_pid()).?;
    const workers_last = try worker_pids_wait(&server, null);
    server.kill_server();
    const sidecars_last = [_]std.posix.pid_t{sidecar_last};
    for ([_][]const std.posix.pid_t{ &sidecars_last, workers_last }) |pids| {
        for (pids) |pid| {
            for (0..ready_poll_count_max) |_| {
                std.posix.kill(pid, 0) catch |err| switch (err) {
                    error.ProcessNotFound => break,
                    else => return err,
                };
                std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
            } else return error.SidecarOutlivedServer;
        }
    }

    // The server was given its key, and nothing it started was, the
    // processes it started again included.
    try project_tests_secrets.check(shell, project, &.{ .requests, .worker, .build });
}

test "scaffolded project: a server held up pairs every process that connected meanwhile" {
    // The server accepts its sidecar processes' connections once a tick.
    // One held up (a loaded machine) while its processes start finds
    // them all queued at its socket, and a process whose connect finds
    // no room there fails at once (EAGAIN) and exits before it pairs:
    // started again under another pid, its first start lost. Here the
    // server is stopped once it has started all seven, while they load,
    // and resumed once each has connected or failed to: every one of them
    // pairs.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build", .{ .cli = cli_exe });
    }

    var server = try ProjectServer.start_built(shell, project, 0);
    defer server.stop();
    defer paths.shared_memory_remove(server.port);

    // Its port is written before it starts its processes: stopped then, it
    // may have started none, and the rest are never there to connect.
    const processes = 1 + built_worker_processes;
    for (0..ready_poll_count_max) |_| {
        const requests = try server.children_of_role("requests");
        const workers = try server.children_of_role("worker");
        if (requests.len + workers.len == processes) break;
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else return error.ProcessesNeverStarted;

    // Stopped now: they are started, and load before they connect.
    const server_pid = server.child.?.id;
    try std.posix.kill(server_pid, std.posix.SIG.STOP);
    var stopped = true;
    defer if (stopped) std.posix.kill(server_pid, std.posix.SIG.CONT) catch {};

    // Each says it connected (stdout, the file the port went to) or that
    // it could not (stderr, the log).
    const output_path = try shell.fmt("{s}/port.txt", .{project});
    for (0..ready_poll_count_max) |_| {
        const arena = shell.arena.allocator();
        const output = std.fs.cwd().readFileAlloc(arena, output_path, 1 << 20) catch "";
        const log_text = try server.log_read();
        const connected = std.mem.count(u8, output, "[shm] READY sent");
        const refused = std.mem.count(u8, log_text, "[shm] control socket error");
        if (connected + refused >= processes) break;
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else return error.ProcessesNeverConnected;
    try std.posix.kill(server_pid, std.posix.SIG.CONT);
    stopped = false;

    try server.wait_until_body(.GET, "/", "No items yet");
    _ = try worker_pids_wait(&server, null);
    const log_text = try server.log_read();
    try std.testing.expectEqual(0, std.mem.count(u8, log_text, "[shm] control socket error"));
    try std.testing.expectEqual(0, std.mem.count(u8, log_text, "exited before it paired"));
}

test "scaffolded project: the built server kills a sidecar stuck in a handler and starts another" {
    // A handler in a synchronous loop: its sidecar never returns to its
    // event loop, so it never sees its connection close. The server
    // gives up on it after its response limit (5 s) and kills its
    // process group; the supervisor starts another.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build", .{ .cli = cli_exe });
    }

    var server = try ProjectServer.start_built(shell, project, 0);
    defer server.stop();

    const port = server.port;
    defer paths.shared_memory_remove(port);

    try server.wait_until_body(.GET, "/", "No items yet");
    const sidecar_first = (try server.sidecar_pid()).?;
    // Should the server not kill it, nothing would: a failed run does,
    // so that it leaves nothing spinning.
    errdefer std.posix.kill(-sidecar_first, std.posix.SIG.KILL) catch {};

    const started_ms = std.time.milliTimestamp();
    const hung = try server.request(.GET, "/find?q=hang", null);
    try hung.expect_failure(.nothing_applied);
    try std.testing.expect(std.time.milliTimestamp() - started_ms >= 4_000);

    // Its whole process group is gone, and another sidecar serves.
    for (0..ready_poll_count_max) |_| {
        std.posix.kill(-sidecar_first, 0) catch |err| switch (err) {
            error.ProcessNotFound => break,
            else => return err,
        };
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else return error.StuckSidecarNeverKilled;
    for (0..ready_poll_count_max) |_| {
        if (try server.sidecar_pid()) |pid| {
            if (pid != sidecar_first) break;
        }
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    } else return error.SidecarNeverRestarted;
    try server.wait_until_body(.GET, "/", "No items yet");

    const log_text = try server.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "killed (SIGKILL)") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
}

test "scaffolded project: a `node` that is a process around node's own stops the server" {
    // Contract clause P9: the server pairs only the process it started.
    // Node.js's own `node`, which every other test here runs under
    // `start` and `dev`, is that process. A `node` on the PATH that
    // starts it in a process below its own is not: the server stops at
    // its READY, exits 1 and says what to do.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    try shell.env.put("KISSLY_ZIG", zig_exe);
    try shell.env.put("KISSLY_CACHE", try toolchain_cache(shell));
    {
        try shell.pushd(project);
        defer shell.popd();

        try shell.exec("{cli} build", .{ .cli = cli_exe });
    }
    try project_tests_start.check(shell, project);

    const arena = shell.arena.allocator();
    const node = std.mem.trim(u8, try shell.exec_stdout("node -p process.execPath", .{}), "\n");
    const around = try shell.fmt("{s}/around", .{project});
    try std.fs.cwd().makePath(around);
    {
        const file = try std.fs.cwd().createFile(try shell.fmt("{s}/node", .{around}), .{
            .mode = 0o755,
        });
        defer file.close();

        try file.writeAll(try shell.fmt("#!/bin/sh\n\"{s}\" \"$@\"; exit $?\n", .{node}));
    }
    {
        const log_path = try shell.fmt("{s}/refused.log", .{project});
        var child = std.process.Child.init(&.{
            "sh",
            "-c",
            "PATH=\"$1:$PATH\" exec \"$0\" start --port=0 --development --data=built " ++
                ">port.txt 2>refused.log",
            cli_exe,
            around,
        }, arena);
        child.cwd = project;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        try child.spawn();
        const exit_code = for (0..ready_poll_count_max) |_| {
            const result = std.posix.waitpid(child.id, std.c.W.NOHANG);
            if (result.pid == child.id) {
                try std.testing.expect(std.c.W.IFEXITED(result.status));
                break std.c.W.EXITSTATUS(result.status);
            }
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        } else {
            std.posix.kill(child.id, std.posix.SIG.KILL) catch {};
            _ = std.posix.waitpid(child.id, 0);
            return error.ServerNeverStopped;
        };
        // What a server that exits leaves: its shared memory (its
        // socket is in the data's folder, and goes with it).
        // The port is the first line; what the processes it started
        // wrote to stdout follows it.
        const stdout_text = try std.fs.cwd().readFileAlloc(
            arena,
            try shell.fmt("{s}/port.txt", .{project}),
            1 << 20,
        );
        const port_line = stdx.cut(stdout_text, "\n").?[0];
        const port = try std.fmt.parseInt(u16, port_line, 10);
        paths.shared_memory_remove(port);

        const log_text = try std.fs.cwd().readFileAlloc(arena, log_path, 1 << 20);
        errdefer std.debug.print("{s}\n", .{log_text});
        try std.testing.expectEqual(@as(u8, 1), exit_code);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "a process it started holds " ++
            "the connection") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "Put Node.js's own `node` " ++
            "first in the PATH") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "the server stops") != null);
        try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
    }
}

test "scaffolded project: dev kills a sidecar stuck in a handler and starts another" {
    // As the built server does (above): `dev` runs the server with its
    // supervisor, which kills the sidecar's group and starts another.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const shell = try Shell.create(std.testing.allocator);
    defer shell.destroy();

    const project = try project_scaffold(shell);
    defer std.fs.cwd().deleteTree(project) catch {};

    var dev = try ProjectServer.start(shell, project);
    defer dev.stop();

    try dev.wait_until_serving();
    const sidecars = try dev.sidecar_processes();
    try std.testing.expect(sidecars.len > 0);
    errdefer for (sidecars) |pid| std.posix.kill(pid, std.posix.SIG.KILL) catch {};

    const hung = try dev.request(.GET, "/find?q=hang", null);
    try hung.expect_failure(.nothing_applied);

    // Every process of that sidecar is gone, and another serves.
    for (sidecars) |pid| {
        for (0..ready_poll_count_max) |_| {
            std.posix.kill(pid, 0) catch |err| switch (err) {
                error.ProcessNotFound => break,
                else => return err,
            };
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        } else return error.StuckSidecarNeverKilled;
    }
    try dev.wait_until_log_count("[shm] polling started", 2);
    try dev.wait_until_body(.GET, "/", "No items yet");

    const log_text = try dev.log_read();
    try std.testing.expect(std.mem.indexOf(u8, log_text, "killed (SIGKILL)") != null);
    try std.testing.expect(std.mem.indexOf(u8, log_text, "panic") == null);
}

/// How many worker processes a supervised server starts when it is
/// given no `--workers` (`constants.worker_processes_default`).
const built_worker_processes = 6;

/// Until the built server runs all its worker processes, each paired
/// with it, none of them `gone` (one killed, whose place another takes).
/// Returns their pids. Paired, not only started: a process that exits
/// before it pairs (a connect the socket's queue had no room for, a
/// start that failed) is started again by the supervisor under another
/// pid, so the pids of processes not yet paired are not yet the ones
/// that stay.
fn worker_pids_wait(
    server: *const ProjectServer,
    gone: ?std.posix.pid_t,
) ![]const std.posix.pid_t {
    for (0..ready_poll_count_max) |_| {
        const pids = try server.children_of_role("worker");
        const replaced = if (gone) |pid|
            std.mem.indexOfScalar(std.posix.pid_t, pids, pid) == null
        else
            true;
        if (pids.len == built_worker_processes and replaced) {
            if (try server.processes_paired(pids)) return pids;
        }
        std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
    }
    server.wait_ended_say("the worker processes to pair", ready_poll_count_max);
    return error.WorkerProcessesNeverRan;
}

/// A file of one process under /proc. Null when the process ended, before
/// it was read or while it was: the kernel says so with ENOENT when it is
/// opened, and with ESRCH from then on, which the standard library takes
/// for a fault and prints a stack trace of. Null too for a process of
/// another user (EACCES), which is none of a test's.
fn proc_read(arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    assert(std.mem.startsWith(u8, path, "/proc/"));
    const linux = std.os.linux;
    const opened = linux.open(try arena.dupeZ(u8, path), .{ .CLOEXEC = true }, 0);
    switch (linux.E.init(opened)) {
        .SUCCESS => {},
        .NOENT, .SRCH, .ACCES, .PERM => return null,
        else => return error.ProcNotOpened,
    }
    const fd: std.posix.fd_t = @intCast(opened);
    defer std.posix.close(fd);

    var text = std.ArrayList(u8).init(arena);
    var buffer: [16 * 1024]u8 = undefined;
    // An environment and a command line hold at most a few megabytes.
    for (0..1024) |_| {
        const size = linux.read(fd, &buffer, buffer.len);
        switch (linux.E.init(size)) {
            .SUCCESS => {},
            .INTR => continue,
            .SRCH, .ACCES, .PERM => return null,
            else => return error.ProcNotRead,
        }
        if (size == 0) return text.items;
        try text.appendSlice(buffer[0..size]);
    }
    return error.ProcFileTooLong;
}

/// The id process `pid` was started with (`FRAMEWORK_PROCESS`, which it
/// says in READY). Null for one that ended (or ends while it is read).
fn process_id_read(shell: *Shell, pid: std.posix.pid_t) !?u64 {
    const path = try shell.fmt("/proc/{d}/environ", .{pid});
    const environ = try proc_read(shell.arena.allocator(), path) orelse return null;
    const prefix = "FRAMEWORK_PROCESS=";
    var variables = std.mem.splitScalar(u8, environ, 0);
    while (variables.next()) |variable| {
        if (!std.mem.startsWith(u8, variable, prefix)) continue;
        const id = try std.fmt.parseInt(u64, variable[prefix.len..], 10);
        assert(id != 0);
        return id;
    }
    // The server starts every process of its own with its id.
    return error.ProcessIdMissing;
}

/// Whether process `pid` was started with `FRAMEWORK_ROLE=<role>` in its
/// environment. False for one that ended (or ends while it is read).
fn process_role_is(shell: *Shell, pid: std.posix.pid_t, role: []const u8) !bool {
    assert(role.len > 0);
    const path = try shell.fmt("/proc/{d}/environ", .{pid});
    const environ = try proc_read(shell.arena.allocator(), path) orelse return false;
    const wanted = try shell.fmt("FRAMEWORK_ROLE={s}", .{role});
    var variables = std.mem.splitScalar(u8, environ, 0);
    while (variables.next()) |variable| {
        if (std.mem.eql(u8, variable, wanted)) return true;
    }
    return false;
}

/// A scaffolded project with the tests' own handlers in it
/// (`project_new`, `project_tests_items.zig`). Returns the absolute path.
pub fn project_scaffold(shell: *Shell) ![]const u8 {
    const project = try project_new(shell);
    errdefer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    for ([_][]const u8{ "schema.sql", "migrations/0001_initial.sql" }) |path| {
        try dir.writeFile(.{ .sub_path = path, .data = project_tests_items.schema });
    }
    try dir.writeFile(.{
        .sub_path = "src/create_item.ts",
        .data = project_tests_items.create_item,
    });
    try dir.writeFile(.{ .sub_path = "src/list_items.ts", .data = project_tests_items.list_items });
    try dir.writeFile(.{ .sub_path = "src/archive_item.ts", .data = archive_item_source });
    try dir.writeFile(.{ .sub_path = "src/find_item.ts", .data = find_item_source });
    try dir.writeFile(.{ .sub_path = "src/count_items.ts", .data = count_items_source });
    try dir.writeFile(.{ .sub_path = "src/count_named.ts", .data = count_named_source });
    try dir.writeFile(.{ .sub_path = "src/request_stamp.ts", .data = stamp_request_source });
    try dir.writeFile(.{ .sub_path = "src/stamp_item.ts", .data = stamp_item_source });
    try dir.writeFile(.{ .sub_path = "src/request_late.ts", .data = late_request_source });
    try dir.writeFile(.{ .sub_path = "src/stamp_late.ts", .data = stamp_late_source });
    try dir.writeFile(.{ .sub_path = "src/big_page.ts", .data = big_page_source });
    try dir.writeFile(.{ .sub_path = "src/store_long.ts", .data = store_long_source });
    try dir.writeFile(.{ .sub_path = "src/read_long.ts", .data = read_long_source });
    try dir.writeFile(.{ .sub_path = "src/clock_item.ts", .data = clock_item_source });
    try dir.writeFile(.{ .sub_path = "src/clock_back.ts", .data = clock_back_source });
    try body_max_append(shell, dir);
    return project;
}

/// Scaffold a project in a fresh directory, as `kissly new` writes
/// it, and install its dependencies. Returns the absolute path.
pub fn project_new(shell: *Shell) ![]const u8 {
    var random_bytes: [4]u8 = undefined;
    std.crypto.random.bytes(&random_bytes);
    const random_suffix: [8]u8 = std.fmt.bytesToHex(random_bytes, .lower);

    try std.fs.cwd().makePath("./.zig-cache/tmp");
    const tmp = try std.fs.cwd().realpathAlloc(shell.arena.allocator(), "./.zig-cache/tmp");
    const project = try shell.fmt("{s}/project-{s}", .{ tmp, &random_suffix });

    try shell.exec("{cli} new --ts {project}", .{ .cli = cli_exe, .project = project });

    try shell.pushd(project);
    defer shell.popd();

    // `npm ci`, not `npm install`: the template's lockfile installs
    // the versions the gates last passed with, every package down to
    // esbuild, or the install fails when the template's package.json
    // and its lockfile disagree. `install` resolved the ranges again
    // and once fetched a tsx published two minutes earlier, not yet
    // served (404). `--prefer-offline`: a package in npm's cache is
    // taken without asking the registry; the lockfile's integrity
    // hashes check it either way.
    try shell.exec("npm ci --prefer-offline --no-audit --no-fund", .{});
    return project;
}

/// What the tests' scaffold adds to `.framework`: a body limit above the
/// default (4,096), which the body limit's test reads. (Until protocol
/// 21 a project with a worker needed it: its failure operation is given
/// more than the default holds, and the framework now makes room.)
const scaffold_body_max = "body_max = 8192\n";

fn body_max_append(shell: *Shell, dir: std.fs.Dir) !void {
    const dot_framework = try dir.readFileAlloc(shell.arena.allocator(), ".framework", 4096);
    assert(std.mem.indexOf(u8, dot_framework, "\nbody_max") == null);
    assert(std.mem.endsWith(u8, dot_framework, "\n"));
    try dir.writeFile(.{
        .sub_path = ".framework",
        .data = try shell.fmt("{s}{s}", .{ dot_framework, scaffold_body_max }),
    });
}

/// A scaffolded project whose handlers and schema are the example
/// shop's (examples/ecommerce-ts), in place of the scaffold's own. The
/// SDK it runs on is the one the CLI under test installs.
pub fn project_scaffold_example(shell: *Shell) ![]const u8 {
    const example = "examples/ecommerce-ts";
    const project = try project_scaffold(shell);
    errdefer std.fs.cwd().deleteTree(project) catch {};

    var dir = try std.fs.openDirAbsolute(project, .{});
    defer dir.close();

    try dir.deleteTree("src");
    try dir.makeDir("src");
    var handlers = try std.fs.cwd().openDir(example ++ "/src", .{ .iterate = true });
    defer handlers.close();

    var copied: u32 = 0;
    var entries = handlers.iterate();
    while (try entries.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".ts")) continue;
        const target = try shell.fmt("src/{s}", .{entry.name});
        try handlers.copyFile(entry.name, dir, target, .{});
        copied += 1;
    }
    assert(copied > 0);
    try std.fs.cwd().copyFile(example ++ "/schema.sql", dir, "schema.sql", .{});
    try dir.deleteTree("migrations");
    try dir.makeDir("migrations");
    var migrations = try std.fs.cwd().openDir(example ++ "/migrations", .{ .iterate = true });
    defer migrations.close();

    var files = migrations.iterate();
    while (try files.next()) |file| {
        const target = try shell.fmt("migrations/{s}", .{file.name});
        try migrations.copyFile(file.name, dir, target, .{});
    }
    return project;
}

/// Where the CLI under test keeps the framework source and what the
/// compiler has built. Not removed afterwards: the next run then
/// compiles only what changed.
const toolchain_cache_path = "./.zig-cache/tmp/framework-cache";

/// What bounds `toolchain_cache`. Every change to the framework source
/// gives the CLI under test a new `source-<id>` and, since the compiler
/// keys its output on the files' paths, a new copy of everything built
/// from it; nothing removes the old ones. It reached 24 GB in six days
/// (2026-12-11). One version's cache is 1.7 GiB (2026-12-27: the servers
/// of every project these tests write, in each mode), so this holds two:
/// a run on a source not seen before keeps what the gates built from it
/// just before (the example's server, and SQLite), where the version
/// before it filled the old bound of 2 GiB. Over it, at the start of a
/// run, the cache is emptied whole (one rule bounds the stale sources, the
/// build output and the global cache alike) and that run builds cold.
const toolchain_cache_size_max = 4 * 1024 * 1024 * 1024;

/// Held, shared, for the life of the test process, once
/// `toolchain_cache` was first asked for: another run emptying the
/// cache under this one's builds is refused (`toolchain_cache_bound`).
/// Closed by the process's exit.
var toolchain_cache_lock: ?std.fs.File = null;

pub fn toolchain_cache(shell: *Shell) ![]const u8 {
    try std.fs.cwd().makePath(toolchain_cache_path);
    if (toolchain_cache_lock == null) toolchain_cache_lock = try toolchain_cache_bound();
    return std.fs.cwd().realpathAlloc(shell.arena.allocator(), toolchain_cache_path);
}

/// Empty the cache if it is over `toolchain_cache_size_max` and no other
/// run uses it, then hold the lock shared. Another run (two gates at
/// once, or an agent's test-project beside them) holds it shared too, so
/// the exclusive lock is not had and nothing is removed; a run that
/// takes the shared lock while another empties the cache waits for it.
fn toolchain_cache_bound() !std.fs.File {
    const lock = try std.fs.cwd().createFile(toolchain_cache_path ++ ".lock", .{
        .truncate = false,
    });
    errdefer lock.close();

    if (!try lock.tryLock(.exclusive)) {
        try lock.lock(.shared);
        return lock;
    }
    var cache = try std.fs.cwd().openDir(toolchain_cache_path, .{ .iterate = true });
    defer cache.close();

    const size = try directory_size(cache);
    if (size > toolchain_cache_size_max) {
        std.debug.print("{s}: {d} MiB, over {d} MiB: emptied\n", .{
            toolchain_cache_path,
            @divFloor(size, 1024 * 1024),
            @divFloor(toolchain_cache_size_max, 1024 * 1024),
        });
        // The cache holds a handful of entries (`source-<id>` per
        // version, `zig-cache`, `zig-global-cache`); each pass removes
        // the first one left.
        var removed: u32 = 0;
        while (true) : (removed += 1) {
            assert(removed < 1024);
            var entries = cache.iterate();
            const entry = try entries.next() orelse break;
            try cache.deleteTree(entry.name);
        }
        assert(try directory_size(cache) == 0);
    }
    try lock.downgradeLock();
    return lock;
}

/// The bytes of the files under `dir`, at any depth.
fn directory_size(dir: std.fs.Dir) !u64 {
    var walker = try dir.walk(std.testing.allocator);
    defer walker.deinit();

    var size: u64 = 0;
    while (try walker.next()) |entry| {
        if (entry.kind != .file) continue;
        const stat = try entry.dir.statFile(entry.basename);
        size += stat.size;
    }
    return size;
}

pub const Response = struct {
    status: std.http.Status,
    body: []const u8,

    /// The outcome when this is the framework's failure page, null for
    /// a handler's page. Every answer is 200: the page says which.
    fn failure(response: Response) ?failure_page.Outcome {
        return failure_page.outcome_of(response.body);
    }

    /// A handler's page: not the framework's failure page, nor its answer
    /// to a request no route takes, which is a 200 as every answer is.
    pub fn expect_ok(response: Response) !void {
        errdefer std.debug.print("\n--- no handler's page ---\n{s}\n", .{response.body});
        try std.testing.expect(!std.mem.startsWith(u8, response.body, "invalid request\n"));
        try std.testing.expectEqual(std.http.Status.ok, response.status);
        try std.testing.expectEqual(@as(?failure_page.Outcome, null), response.failure());
    }

    /// The framework's failure page for `outcome`, as a navigation gets
    /// it.
    pub fn expect_failure(response: Response, outcome: failure_page.Outcome) !void {
        errdefer std.debug.print("\n--- the page, and not `{s}` ---\n{s}\n", .{
            @tagName(outcome), response.body,
        });
        try std.testing.expectEqual(std.http.Status.ok, response.status);
        try std.testing.expectEqual(@as(?failure_page.Outcome, outcome), response.failure());
        try std.testing.expect(std.mem.startsWith(u8, response.body, "<!DOCTYPE html>"));
    }
};

/// The project being served, by a process started in its directory:
/// `kissly dev`, or the built server as a deployment starts it.
/// What the process logs is in `dev.log`.
pub const ProjectServer = struct {
    shell: *Shell,
    project: []const u8,
    child: ?std.process.Child,
    port: u16,
    /// Where this server's words begin in `dev.log`: a built server adds
    /// to the file, after those of the ones before it.
    log_from: u64 = 0,

    pub fn start(shell: *Shell, project: []const u8) !ProjectServer {
        return start_in(shell, project, ".");
    }

    /// `kissly dev` typed in `folder`, one of the project's. More of
    /// its flags are in the environment, as `DEV_FLAGS`.
    pub fn start_in(shell: *Shell, project: []const u8, folder: []const u8) !ProjectServer {
        // A second start in the same project: not the first one's port,
        // read from its log before the new process has emptied it.
        std.fs.cwd().deleteFile(try shell.fmt("{s}/dev.log", .{project})) catch {};
        // `exec` so the child's pid is the CLI's, and SIGTERM reaches
        // its own shutdown path (which stops the server, which kills the
        // groups of the processes it started). Output goes to a file,
        // not a pipe: nothing here drains a pipe while the server runs.
        var child = std.process.Child.init(&.{
            "sh",
            "-c",
            // Its processes say when they pair and poll, which is waited
            // for (`debugSay`, shm_client.ts).
            "KISSLY_ZIG=\"$1\" KISSLY_CACHE=\"$2\" FRAMEWORK_LOG=debug " ++
                "exec \"$0\" dev --port=0 $DEV_FLAGS >\"$3\" 2>&1",
            cli_exe,
            zig_exe,
            try toolchain_cache(shell),
            try shell.fmt("{s}/dev.log", .{project}),
        }, shell.arena.allocator());
        child.cwd = try shell.fmt("{s}/{s}", .{ project, folder });
        child.env_map = &shell.env;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        try child.spawn();

        var dev = ProjectServer{ .shell = shell, .project = project, .child = child, .port = 0 };
        errdefer dev.stop();

        dev.port = try dev.read_port();
        assert(dev.port != 0);
        return dev;
    }

    /// The built server, started the way a deployment starts it: through
    /// the CLI's `start`, which becomes the project's server and runs and
    /// restarts the processes of its handlers. `port` 0 lets the
    /// server pick; another is one the caller holds (`PortHeld`).
    pub fn start_built(
        shell: *Shell,
        project: []const u8,
        port: u16,
    ) !ProjectServer {
        return start_built_with(shell, project, port, "--development", "built");
    }

    /// The same as a site that people reach is started: `SECRET_KEY` is in
    /// the environment, and nothing is shown that is for a developer. `data`
    /// is a folder outside the project that `kissly create` made.
    pub fn start_built_site(
        shell: *Shell,
        project: []const u8,
        data: []const u8,
    ) !ProjectServer {
        try shell.env.put("SECRET_KEY", "0123456789abcdef0123456789abcdef");
        defer shell.env.remove("SECRET_KEY");

        return start_built_with(shell, project, 0, "--address=127.0.0.1", data);
    }

    fn start_built_with(
        shell: *Shell,
        project: []const u8,
        port: u16,
        option: []const u8,
        data: []const u8,
    ) !ProjectServer {
        const arena = shell.arena.allocator();
        // A second start in the same project: not the first one's port.
        std.fs.cwd().deleteFile(try shell.fmt("{s}/port.txt", .{project})) catch {};
        const log_from: u64 = if (std.fs.cwd().statFile(
            try shell.fmt("{s}/dev.log", .{project}),
        )) |stat| stat.size else |_| 0;
        // The port goes to a file of its own: it is the first line of
        // stdout, and the log is written to stderr at the same time.
        // Which processes paired is said in the log of `debug` alone
        // (`processes_paired`).
        var child = std.process.Child.init(&.{
            "sh",
            "-c",
            "exec \"$0\" start --log=debug --port=\"$1\" \"$2\" --data=\"$3\" " ++
                ">port.txt 2>>dev.log",
            cli_exe,
            try shell.fmt("{d}", .{port}),
            option,
            data,
        }, arena);
        child.cwd = project;
        child.env_map = &shell.env;
        child.stdin_behavior = .Ignore;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        try child.spawn();

        var server = ProjectServer{
            .shell = shell,
            .project = project,
            .child = child,
            .port = 0,
            .log_from = log_from,
        };
        errdefer server.stop();

        const port_path = try shell.fmt("{s}/port.txt", .{project});
        for (0..ready_poll_count_max) |_| {
            // The first line alone is the port's: a handler file that prints
            // as it loads writes here too (`emit_port` in `main.zig`), so
            // the file is not held to the length of a port.
            const text = std.fs.cwd().readFileAlloc(arena, port_path, port_file_max) catch "";
            if (std.mem.indexOfScalar(u8, text, '\n')) |line_end| {
                server.port = try std.fmt.parseInt(u16, text[0..line_end], 10);
                break;
            }
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        } else {
            server.wait_ended_say("the built server to listen", ready_poll_count_max);
            if (std.fs.cwd().readFileAlloc(arena, port_path, port_file_max)) |text| {
                std.debug.print("its stdout, whose first line is the port: \"{}\"\n", .{
                    std.zig.fmtEscapes(text),
                });
            } else |err| {
                std.debug.print("its stdout could not be read: {s}\n", .{@errorName(err)});
            }
            return error.BuiltServerNeverListened;
        }
        assert(server.port != 0);
        if (port != 0) assert(server.port == port);
        return server;
    }

    /// The process the server runs as its sidecar that answers
    /// requests: its one child started with `FRAMEWORK_ROLE=requests`. Null
    /// between two sidecars.
    fn sidecar_pid(server: *const ProjectServer) !?std.posix.pid_t {
        const pids = try server.children_of_role("requests");
        if (pids.len == 0) return null;
        assert(pids.len == 1);
        return pids[0];
    }

    /// Whether every process of `pids` (`processes_of_role`) has paired
    /// with the server: its READY taken, which the server logs with the
    /// process's id (`sidecar_on_ready_frame`: "process=0x<id>, build=",
    /// on that line only). Each is the server's child, the command
    /// itself (`supervisor.zig`, `OS.spawn`). False when one has ended.
    fn processes_paired(
        server: *const ProjectServer,
        pids: []const std.posix.pid_t,
    ) !bool {
        assert(pids.len > 0);
        const log_text = try server.log_read();
        for (pids) |pid| {
            const id = try process_id_read(server.shell, pid) orelse return false;
            const ready = try server.shell.fmt("process=0x{x}, build=", .{id});
            if (std.mem.indexOf(u8, log_text, ready) == null) return false;
        }
        return true;
    }

    /// The groups of the server's commands started with
    /// `FRAMEWORK_ROLE=<role>`: its sidecar (`requests`) or its worker
    /// processes (`worker`), each the leader of its group (`processes_of_role`).
    pub fn children_of_role(
        server: *const ProjectServer,
        role: []const u8,
    ) ![]const std.posix.pid_t {
        return processes_of_role(server.shell, server.child.?.id, role);
    }

    /// The server `dev` runs: the CLI's child that runs `start`. Null
    /// while there is none (a rebuild between two).
    pub fn dev_server_pid(dev: *const ProjectServer) !?std.posix.pid_t {
        const arena = dev.shell.arena.allocator();
        const pid = dev.child.?.id;
        const path = try dev.shell.fmt("/proc/{d}/task/{d}/children", .{ pid, pid });
        const text = try proc_read(arena, path) orelse return null;
        var pids = std.mem.tokenizeScalar(u8, text, ' ');
        while (pids.next()) |child_text| {
            const child = try std.fmt.parseInt(std.posix.pid_t, child_text, 10);
            const cmdline_path = try dev.shell.fmt("/proc/{d}/cmdline", .{child});
            const cmdline = try proc_read(arena, cmdline_path) orelse continue;
            if (std.mem.indexOf(u8, cmdline, "framework/dev/") == null) continue;
            if (std.mem.indexOf(u8, cmdline, "\x00start\x00") == null) continue;
            return child;
        }
        return null;
    }

    /// The processes `parent` started with `FRAMEWORK_ROLE=<role>`: the
    /// server's children that are its commands, each the leader of its
    /// group (`supervisor.zig`, `OS.spawn`). Its other children, each
    /// command's watcher, are forks of the server with the server's
    /// environment, and have no role. A command that has not executed
    /// yet (its environment is still the server's), or that ends while
    /// it is read, is not among them.
    fn processes_of_role(
        shell: *Shell,
        parent: std.posix.pid_t,
        role: []const u8,
    ) ![]const std.posix.pid_t {
        const arena = shell.arena.allocator();
        var groups = std.ArrayList(std.posix.pid_t).init(arena);
        for (try children_read(shell, parent)) |command| {
            if (!try process_role_is(shell, command, role)) continue;
            try groups.append(command);
        }
        return groups.items;
    }

    /// The children of `parent`: none when it has ended (processes may
    /// end while they are read).
    fn children_read(shell: *Shell, parent: std.posix.pid_t) ![]const std.posix.pid_t {
        const arena = shell.arena.allocator();
        const path = try shell.fmt("/proc/{d}/task/{d}/children", .{ parent, parent });
        const text = try proc_read(arena, path) orelse return &.{};
        var children = std.ArrayList(std.posix.pid_t).init(arena);
        var pids = std.mem.tokenizeScalar(u8, text, ' ');
        while (pids.next()) |child_text| {
            try children.append(try std.fmt.parseInt(std.posix.pid_t, child_text, 10));
        }
        return children.items;
    }

    /// The processes of the sidecar that answers requests, now running:
    /// those whose command line names `framework-sidecar`, that run in the
    /// project's directory (`node`),
    /// and that the server started with `FRAMEWORK_ROLE=requests` (not its
    /// worker processes, started the same way with `FRAMEWORK_ROLE=worker`).
    fn sidecar_processes(dev: *const ProjectServer) ![]const std.posix.pid_t {
        const arena = dev.shell.arena.allocator();
        var pids = std.ArrayList(std.posix.pid_t).init(arena);
        var proc = try std.fs.openDirAbsolute("/proc", .{ .iterate = true });
        defer proc.close();

        var entries = proc.iterate();
        while (try entries.next()) |entry| {
            const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch continue;
            const cmdline_path = try dev.shell.fmt("/proc/{d}/cmdline", .{pid});
            // A process may end while it is read.
            const cmdline = try proc_read(arena, cmdline_path) orelse continue;
            if (std.mem.indexOf(u8, cmdline, "framework-sidecar") == null) continue;
            var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const cwd_path = try dev.shell.fmt("/proc/{d}/cwd", .{pid});
            const cwd = std.fs.readLinkAbsolute(cwd_path, &cwd_buffer) catch continue;
            if (!std.mem.eql(u8, cwd, dev.project)) continue;
            // The server starts it with FRAMEWORK_ROLE in its environment.
            if (!try process_role_is(dev.shell, pid, "requests")) continue;
            try pids.append(pid);
        }
        return pids.items;
    }

    /// The server is stopped, and everything it started with it: each
    /// process it started leads a group of its own (the sidecar's `sh`,
    /// `npx`, `node`; each worker's), and every group is killed and
    /// waited for, so that no test leaves a process behind whatever the
    /// server's own processes would have done. Idempotent: the test
    /// stops the server before reading the WAL and the `defer` stops it
    /// again.
    pub fn stop(dev: *ProjectServer) void {
        const child = dev.child orelse return;
        var groups_buf: [64]std.posix.pid_t = undefined;
        const groups = started_read(child.id, &groups_buf);
        dev.kill_server();
        for (groups) |group| std.posix.kill(-group, std.posix.SIG.KILL) catch {};
        for (groups) |group| {
            for (0..ready_poll_count_max) |_| {
                std.posix.kill(-group, 0) catch break;
                std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
            } else std.debug.print(
                "project tests: process group {d} outlived its kill\n",
                .{group},
            );
        }
    }

    /// The server alone is killed and waited for, as a server that dies
    /// is: what it started is left to notice. For a test of that; any
    /// other stops with `stop`.
    pub fn kill_server(dev: *ProjectServer) void {
        if (dev.child) |*child| {
            std.posix.kill(child.id, std.posix.SIG.TERM) catch {};
            _ = child.wait() catch {};
            dev.child = null;
            // What a killed server leaves beside its shared memory, its
            // socket, is in its data's folder: the next start on it takes
            // its place.

            // No test here plants an answer that is not its process's: a
            // line of the bridge that says one fails the test, when it
            // has ended (`dte/testing/bridge_log.zig`).
            const log_path = dev.shell.fmt("{s}/dev.log", .{dev.project}) catch return;
            bridge_log.check_file(std.testing.allocator, log_path, dev.log_from);
        }
    }

    /// The processes the server started, each the leader of its group:
    /// its children, from the kernel. None when it cannot be read (the
    /// server is gone already).
    fn started_read(
        pid: std.posix.pid_t,
        groups: []std.posix.pid_t,
    ) []const std.posix.pid_t {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch
            unreachable;
        var text_buf: [1024]u8 = undefined;
        const text = std.fs.cwd().readFile(path, &text_buf) catch return groups[0..0];
        var count: usize = 0;
        var pids = std.mem.tokenizeAny(u8, text, " \n");
        while (pids.next()) |pid_text| {
            if (count == groups.len) break;
            groups[count] = std.fmt.parseInt(std.posix.pid_t, pid_text, 10) catch continue;
            count += 1;
        }
        return groups[0..count];
    }

    pub fn log_read(dev: *const ProjectServer) ![]const u8 {
        const path = try dev.shell.fmt("{s}/dev.log", .{dev.project});
        return std.fs.cwd().readFileAlloc(dev.shell.arena.allocator(), path, dev_log_size_max);
    }

    /// The log's first lines and its last: a large project's build writes
    /// a line for each action, and they hid the reason of a failure.
    fn log_print(dev: *const ProjectServer) void {
        const head_lines = 20;
        const tail_lines = 60;
        const text = dev.log_read() catch return;
        const lines = std.mem.count(u8, text, "\n");
        if (lines <= head_lines + tail_lines) {
            std.debug.print("\n--- dev.log ---\n{s}\n--- end dev.log ---\n", .{text});
            return;
        }
        var head_end: usize = 0;
        for (0..head_lines) |_| {
            head_end = std.mem.indexOfScalarPos(u8, text, head_end, '\n').? + 1;
        }
        var tail_start: usize = text.len;
        for (0..tail_lines) |_| {
            tail_start = std.mem.lastIndexOfScalar(u8, text[0..tail_start], '\n').?;
        }
        assert(head_end <= tail_start);
        std.debug.print("\n--- dev.log ---\n{s}... {d} lines left out ...{s}\n" ++
            "--- end dev.log ---\n", .{
            text[0..head_end],
            lines - head_lines - tail_lines,
            text[tail_start..],
        });
    }

    /// A wait of `polls` ran out: the log, and then in one line what was
    /// waited for, how busy the machine was, and how to run this test
    /// again. A server that was still being compiled on a
    /// busy machine was read twice as a fault of the branch (2026-12-27).
    fn wait_ended_say(dev: *const ProjectServer, waited_for: []const u8, polls: u32) void {
        dev.log_print();
        std.debug.print("waited {d} s for {s}. ", .{
            polls * ready_poll_interval_ms / std.time.ms_per_s,
            waited_for,
        });
        dev.machine_say() catch std.debug.print("The machine's load is not known", .{});
        std.debug.print("; {s}\n", .{stdx.panic_bounded.doing()});
    }

    /// What the machine was doing, without a verdict: a run of the gates
    /// is kept to a share of the cores, and the load is the whole
    /// machine's, so neither says how busy this run's share was.
    fn machine_say(dev: *const ProjectServer) !void {
        var buffer: [128]u8 = undefined;
        const text = try std.fs.cwd().readFile("/proc/loadavg", &buffer);
        const cores = try dev.shell.exec_stdout("nproc --all", .{});
        const cores_ours = try dev.shell.exec_stdout("nproc", .{});
        std.debug.print("The machine's load is {s} on {s} cores, of which this run may use {s}; " ++
            "with more work than cores, run it again alone", .{
            std.mem.sliceTo(text, ' '),
            cores,
            cores_ours,
        });
    }

    /// Whether the process started has ended, from the kernel: it is there
    /// until it is waited for (`kill_server`), as a zombie.
    fn ended(dev: *const ProjectServer) bool {
        var path_buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{dev.child.?.id}) catch
            unreachable;
        var buffer: [512]u8 = undefined;
        const text = std.fs.cwd().readFile(path, &buffer) catch return false;
        // "pid (name) state ...", and a name may hold a parenthesis.
        const name_end = std.mem.lastIndexOfScalar(u8, text, ')') orelse return false;
        return std.mem.startsWith(u8, text[name_end..], ") Z");
    }

    /// Wait until the log holds `text` at least `count` times.
    pub fn wait_until_log_count(dev: *const ProjectServer, text: []const u8, count: u32) !void {
        assert(text.len > 0);
        assert(count > 0);
        for (0..ready_poll_count_max) |_| {
            const log_text = dev.log_read() catch "";
            if (std.mem.count(u8, log_text, text) >= count) return;
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        std.debug.print("\nthe log never held \"{s}\" {d} times\n", .{ text, count });
        dev.wait_ended_say("the log to hold a text (above the log)", ready_poll_count_max);
        return error.DevLogNeverHeld;
    }

    /// The CLI prints `http://localhost:<port>` once the server
    /// listens.
    fn read_port(dev: *const ProjectServer) !u16 {
        const marker = "http://localhost:";
        for (0..compile_poll_count_max) |_| {
            const text = dev.log_read() catch "";
            if (std.mem.indexOf(u8, text, marker)) |index| {
                const digits_start = index + marker.len;
                var digits_end = digits_start;
                while (digits_end < text.len and std.ascii.isDigit(text[digits_end])) {
                    digits_end += 1;
                }
                // The line may be half written: wait for what follows
                // the port.
                if (digits_end < text.len and digits_end > digits_start) {
                    return std.fmt.parseInt(u16, text[digits_start..digits_end], 10);
                }
            }
            if (dev.ended()) {
                dev.log_print();
                std.debug.print("`dev` ended before its server listened, the log above says " ++
                    "why; {s}\n", .{stdx.panic_bounded.doing()});
                return error.ProjectServerEnded;
            }
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        // `dev` says that it compiles, again and again, until it has.
        const log_text = std.mem.trimRight(u8, dev.log_read() catch "", "\n");
        const line_at = if (std.mem.lastIndexOfScalar(u8, log_text, '\n')) |at| at + 1 else 0;
        if (std.mem.startsWith(u8, log_text[line_at..], working.goes_on)) {
            dev.wait_ended_say(
                "`dev` to compile the project's server, which it still does",
                compile_poll_count_max,
            );
            return error.ProjectStillCompiling;
        }
        dev.wait_ended_say("`dev` to say that its server listens", compile_poll_count_max);
        return error.ProjectServerNeverListened;
    }

    /// The server answers the failure page (nothing applied) until a
    /// sidecar has paired with it.
    pub fn wait_until_serving(dev: *const ProjectServer) !void {
        var status_last: ?std.http.Status = null;
        for (0..ready_poll_count_max) |_| {
            if (dev.request(.GET, "/", null)) |response| {
                status_last = response.status;
                if (response.status == .ok and response.failure() == null) return;
            } else |_| {}
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        std.debug.print("\nlast status from GET /: {?}\n", .{status_last});
        dev.wait_ended_say("GET / to be answered with a page", ready_poll_count_max);
        return error.ProjectNeverServed;
    }

    /// A reload takes the sidecar away for a moment (the failure page,
    /// nothing applied) and a rebuild
    /// takes the server away (connection refused): poll until the
    /// request is answered 200 with `expected` in its body.
    pub fn wait_until_body(
        dev: *const ProjectServer,
        method: std.http.Method,
        path: []const u8,
        expected: []const u8,
    ) !void {
        return dev.wait_until_body_as(method, path, null, expected);
    }

    /// `wait_until_body` for the browser whose `__Host-visit_id` is `cookie`
    /// (a new visitor each time when null).
    pub fn wait_until_body_as(
        dev: *const ProjectServer,
        method: std.http.Method,
        path: []const u8,
        cookie: ?[]const u8,
        expected: []const u8,
    ) !void {
        assert(expected.len > 0);
        var status_last: ?std.http.Status = null;
        for (0..ready_poll_count_max) |_| {
            if (dev.request_with_cookie(method, path, null, cookie)) |answer| {
                const response = answer.response;
                status_last = response.status;
                if (response.status == .ok and response.failure() == null and
                    std.mem.indexOf(u8, response.body, expected) != null) return;
            } else |_| {}
            std.time.sleep(ready_poll_interval_ms * std.time.ns_per_ms);
        }
        std.debug.print("\nlast status from {s}: {?}, never held \"{s}\"\n", .{
            path,
            status_last,
            expected,
        });
        dev.wait_ended_say("an answer to hold a text (above the log)", ready_poll_count_max);
        return error.ProjectNeverServedExpected;
    }

    /// A request that sends `cookie` as its `__Host-visit_id`, and the
    /// `__Host-visit_id` its response sets, if any.
    pub fn request_with_cookie(
        dev: *const ProjectServer,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
        cookie: ?[]const u8,
    ) !struct { response: Response, set_cookie: ?[]const u8 } {
        assert(dev.port != 0);
        assert(path[0] == '/');
        const arena = dev.shell.arena.allocator();

        var client = std.http.Client{ .allocator = arena };
        defer client.deinit();

        const url = try dev.shell.fmt("http://127.0.0.1:{d}{s}", .{ dev.port, path });
        const cookie_header: []const std.http.Header = if (cookie) |value| &.{.{
            .name = "Cookie",
            .value = try dev.shell.fmt("__Host-visit_id={s}", .{value}),
        }} else &.{};
        var header_buffer: [16 * 1024]u8 = undefined;
        var http_request = try client.open(method, try std.Uri.parse(url), .{
            .server_header_buffer = &header_buffer,
            .extra_headers = cookie_header,
            .keep_alive = false,
        });
        defer http_request.deinit();

        if (payload) |bytes| http_request.transfer_encoding = .{ .content_length = bytes.len };
        try http_request.send();
        if (payload) |bytes| try http_request.writeAll(bytes);
        try http_request.finish();
        try http_request.wait();

        var set_cookie: ?[]const u8 = null;
        var headers = http_request.response.iterateHeaders();
        while (headers.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "set-cookie")) continue;
            const prefix = "__Host-visit_id=";
            assert(set_cookie == null);
            assert(std.mem.startsWith(u8, header.value, prefix));
            const end = std.mem.indexOfScalar(u8, header.value, ';') orelse header.value.len;
            set_cookie = try arena.dupe(u8, header.value[prefix.len..end]);
        }
        const body = try http_request.reader().readAllAlloc(arena, 1024 * 1024);
        return .{
            .response = .{ .status = http_request.response.status, .body = body },
            .set_cookie = set_cookie,
        };
    }

    /// A GET of `path` sent as its bytes are: the body of a 200, read to
    /// its Content-Length (the server keeps the connection open).
    /// `request` gives the path to `std.Uri`, which would encode it.
    pub fn request_raw(dev: *const ProjectServer, path: []const u8) ![]const u8 {
        assert(dev.port != 0);
        assert(path[0] == '/');
        const socket = try std.net.tcpConnectToAddress(
            std.net.Address.initIp4(.{ 127, 0, 0, 1 }, dev.port),
        );
        defer socket.close();

        try socket.writeAll(
            try dev.shell.fmt("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{path}),
        );
        const buffer = try dev.shell.arena.allocator().alloc(u8, 1024 * 1024);
        var received: usize = 0;
        const headers_end = while (true) {
            if (std.mem.indexOf(u8, buffer[0..received], "\r\n\r\n")) |end| break end + 4;
            const count = try socket.read(buffer[received..]);
            if (count == 0) return error.ConnectionClosed;
            received += count;
        };
        const headers = buffer[0..headers_end];
        if (!std.mem.startsWith(u8, headers, "HTTP/1.1 200 ")) {
            std.debug.print("GET {s}: {s}\n", .{ path, buffer[0..received] });
            return error.TestUnexpectedResult;
        }
        const length_name = "\r\nContent-Length: ";
        const length_start = (std.mem.indexOf(u8, headers, length_name) orelse
            return error.TestUnexpectedResult) + length_name.len;
        const length_end = std.mem.indexOfScalarPos(u8, headers, length_start, '\r').?;
        const length = try std.fmt.parseInt(usize, headers[length_start..length_end], 10);
        if (headers_end + length > buffer.len) return error.TestUnexpectedResult;
        while (received < headers_end + length) {
            const count = try socket.read(buffer[received .. headers_end + length]);
            if (count == 0) return error.ConnectionClosed;
            received += count;
        }
        return buffer[headers_end..][0..length];
    }

    pub fn request(
        dev: *const ProjectServer,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
    ) !Response {
        return dev.request_headers(method, path, payload, &.{});
    }

    /// As `request`, with `headers` sent beside the client's own.
    pub fn request_headers(
        dev: *const ProjectServer,
        method: std.http.Method,
        path: []const u8,
        payload: ?[]const u8,
        headers: []const std.http.Header,
    ) !Response {
        assert(dev.port != 0);
        assert(path.len > 0);
        assert(path[0] == '/');
        const arena = dev.shell.arena.allocator();

        var client = std.http.Client{ .allocator = arena };
        defer client.deinit();

        const url = try dev.shell.fmt("http://127.0.0.1:{d}{s}", .{ dev.port, path });
        var body = std.ArrayList(u8).init(arena);
        const result = try client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = payload,
            .extra_headers = headers,
            .response_storage = .{ .dynamic = &body },
        });
        return .{ .status = result.status, .body = body.items };
    }
};

/// The number the project's registry assigned to an operation.
pub fn registry_value(shell: *Shell, project: []const u8, operation: []const u8) !u16 {
    const arena = shell.arena.allocator();
    const path = try shell.fmt("{s}/operations.json", .{project});
    const text = try std.fs.cwd().readFileAlloc(arena, path, 64 * 1024);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const value = parsed.object.get(operation) orelse return error.OperationNotInRegistry;
    return std.math.cast(u16, value.integer) orelse error.OperationValueOutOfRange;
}

/// How many WAL entries record `operation` with exactly `write_count`
/// SQL writes.
fn wal_entries_count(
    shell: *Shell,
    project: []const u8,
    operation: u16,
    write_count: u8,
) !u32 {
    assert(operation != 0); // 0 is the root entry.
    const path = try shell.fmt("{s}/site.db.wal", .{project});
    const bytes = try std.fs.cwd().readFileAlloc(shell.arena.allocator(), path, wal_size_max);

    var count: u32 = 0;
    var offset: usize = 0;
    while (offset + @sizeOf(EntryHeader) <= bytes.len) {
        const header = std.mem.bytesToValue(
            EntryHeader,
            bytes[offset..][0..@sizeOf(EntryHeader)],
        );
        if (header.entry_len < @sizeOf(EntryHeader)) return error.WalEntryCorrupt;
        if (offset + header.entry_len > bytes.len) return error.WalEntryTruncated;
        if (header.operation == operation and header.write_count == write_count) count += 1;
        offset += header.entry_len;
    }
    if (offset != bytes.len) return error.WalTrailingBytes;
    return count;
}

/// The timestamp of the last WAL entry of `operation`.
fn wal_entry_timestamp_last(shell: *Shell, project: []const u8, operation: u16) !i64 {
    assert(operation != 0); // 0 is the root entry.
    const path = try shell.fmt("{s}/site.db.wal", .{project});
    const bytes = try std.fs.cwd().readFileAlloc(shell.arena.allocator(), path, wal_size_max);

    var timestamp: ?i64 = null;
    var offset: usize = 0;
    while (offset + @sizeOf(EntryHeader) <= bytes.len) {
        const header = std.mem.bytesToValue(
            EntryHeader,
            bytes[offset..][0..@sizeOf(EntryHeader)],
        );
        if (header.entry_len < @sizeOf(EntryHeader)) return error.WalEntryCorrupt;
        if (offset + header.entry_len > bytes.len) return error.WalEntryTruncated;
        if (header.operation == operation) timestamp = header.timestamp;
        offset += header.entry_len;
    }
    if (offset != bytes.len) return error.WalTrailingBytes;
    return timestamp orelse error.WalEntryMissing;
}
