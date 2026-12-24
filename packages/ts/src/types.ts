// tigerweb-node SDK — types and utilities for TypeScript handlers.
//
// Handlers import from "tigerweb-node" which resolves here.
// Four handler phases: route → prefetch → handle → render.
// Prefetch is declarative SQL. Handle queues writes via db.execute().
//
// Every phase is given `now`, the operation's time: `req.now` in route,
// `ctx.now` in prefetch, handle and render, and in the phases of an
// operation a worker submits. Use it, not `Date.now()`: see `Now`.
// They are given `random` beside it, the operation's randomness: use it,
// not `Math.random()` or `crypto`: see `Random`.

/** The operation's time, in milliseconds since the Unix epoch: what
 *  `Date.now()` returns, so `new Date(ctx.now)` works. The server reads
 *  its clock every tick (10 ms); an operation takes that reading when it
 *  starts, and every phase of it is given the same value: route,
 *  prefetch, handle and render agree, over one round trip or two,
 *  however long the operation waits. Its log entry is stamped with it.
 *  An operation a worker submits is an operation of its own and has its
 *  own `now`, not its dispatch's.
 *
 *  It is the wall clock, as it is: not an ordering. Two operations may
 *  have the same `now`, and if the machine's clock is set back, a later
 *  operation may have an earlier one. Do not use it to order writes or
 *  as a unique key.
 *
 *  A prefetch may pass it as a query parameter, `ctx.now` as it is
 *  (`db.query("... WHERE send_at <= ?1", ctx.now)`), and the server
 *  runs that query itself, in one round trip. Arithmetic on it there
 *  (`ctx.now - 86_400_000`) is correct too; the operation then takes two
 *  round trips. A `[worker]` function is not given it, and may read the
 *  real clock. */
export type Now = number;

/** The operation's randomness: values drawn by name from a seed the
 *  framework gives each operation. The same call gives the same value in
 *  every phase of one operation (route, prefetch, handle, render), and
 *  when the operation's recorded CALL is run again; another name or
 *  another operation gives an independent value. Calls keep no state:
 *  adding one changes no other's value.
 *
 *      const code = String(ctx.random.int("login_code", 1_000_000)).padStart(6, "0");
 *
 *  Not for secrets that must outlive a leak of the server's key or of a
 *  recorded CALL: both give the seed (docs/internal/decision-handler-random.md).
 *  A `[worker]` function is not given it, and may use the platform's. */
export interface Random {
  /** A new id: 32 lowercase hex digits, never all zeros.
   *  `name` is 1 to 64 bytes of UTF-8; anything else throws. */
  id(name: string): string;
  /** A whole number in [0, n), for a whole n from 1 to 2^32.
   *  `name` as for `id`; an n out of range throws. */
  int(name: string, n: number): number;
  /** n bytes, for a whole n from 1 to 256; a shorter call is a prefix.
   *  `name` as for `id`; an n out of range throws. */
  bytes(name: string, n: number): Uint8Array;
}

/** The order of dispatch: which call of which page this operation is,
 *  as the browser's engine stated it when it called. `page` is the id of
 *  the page that called, 32 lowercase hex digits, a new one each time a
 *  page loads; `order` counts that page's calls from 1, in the order it
 *  made them.
 *
 *  `ctx.dispatch` is null for every operation no such call started: a
 *  navigation, a form, a request of any other client, the page's own
 *  stream (order 0, not a call), a cron's run, an
 *  operation a worker submitted, and a live page rendered again. It is
 *  the same in every phase of one operation, and in its recorded CALL. */
export interface DispatchOrder {
  readonly page: string;
  readonly order: number;
}

// --- Who is asking (`visitor`, `user`) ---
//
// Who is asking, given to every phase of a request beside `now`:
//
// - `visitor`: the browser's own id, 32 hex characters. Every browser
//   has one: the framework gives a browser that has none (or whose
//   cookie it did not sign) a new one, and keeps it in a cookie the
//   handler never sees. Signing out does not change it.
// - `user`: the id of the user signed in on that browser, 32 hex
//   characters, or null when nobody is.
//
// A handle signs a user in or out by returning `session` beside its
// status: `return { status: "ok", session: { signIn: userId } }`, or
// `session: "signOut"`. The cookie is written after the handle's
// writes are committed, so a request that fails changes no session.
//
// A session lasts 30 days from its sign-in, and ends sooner when its
// user is revoked: `session: { revoke: userId }` signs that user out
// on every browser (every cookie of it issued up to now names nobody),
// and `session: { signIn: userId, revoke: true }` does that and signs
// this browser in again. Signing out is this browser's only: a copy of
// its cookie taken elsewhere stays signed in until it is revoked or
// its 30 days end. A revoke is a write: from a handle of a read it
// fails the request.
//
// A cron's run and an operation a worker submits have no browser: both
// are null there. They may revoke a user; signing in or out from them
// fails the operation.
//
// A prefetch may pass `ctx.visitor` or `ctx.user` to a query as it is,
// as it may `ctx.now`, and the server runs the query in the same round
// trip; a user of null is SQL NULL.

// --- Handler API types ---

/** Route request — the parsed HTTP request passed to the route function. */
export interface RouteRequest {
  method: string;
  path: string;
  body: string;
  params: Record<string, string>;
  /** The operation's time, in milliseconds since the Unix epoch (`Now`). */
  now: Now;
  /** The browser's id (see "Who is asking" above). */
  visitor: string;
  /** The user signed in, or null (see "Who is asking" above). */
  user: string | null;
  /** The operation's randomness (`Random`). */
  random: Random;
  /** The order of dispatch (`DispatchOrder`), or null. */
  dispatch: DispatchOrder | null;
}

/** Route result — what the route function returns. null = no match.
 *  Operation is inferred from the annotation — don't repeat it here.
 *  id is optional — reads without an entity ID omit it (defaults to zero). */
export interface RouteResult {
  id?: string;
  /** What the later phases are given as `ctx.data`: a plain object.
   *  Left out, `ctx.data` is `{}`, never the request's body. Any other
   *  key, and data that is not an object, fails the request. */
  data?: Record<string, unknown>;
}

/** Prefetch context — identifies the request for prefetch SQL declarations. */
export interface PrefetchContext {
  operation: string;
  id: string;
  data: Record<string, unknown>;
  /** The operation's time, in milliseconds since the Unix epoch (`Now`). */
  now: Now;
  /** The browser's id (see "Who is asking" above). */
  visitor: string;
  /** The user signed in, or null (see "Who is asking" above). */
  user: string | null;
  /** The operation's randomness (`Random`). A value drawn from it and
   *  passed to a query makes the operation take two round trips. */
  random: Random;
  /** The order of dispatch (`DispatchOrder`), or null. */
  dispatch: DispatchOrder | null;
}

/** A query a prefetch has declared. It holds no rows: return it under
 *  the name `handle` and `render` will find its rows by. */
export interface PrefetchQuery {
  readonly index: number;
}

/** What a prefetch is given to declare its queries with. Nothing is read
 *  here: the server runs the queries after `prefetch` returns.
 *
 *      export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
 *        return { order: db.query("SELECT ... WHERE id = ?1", ctx.id) };
 *      }
 *
 *  A prefetch is not `async`, and returns its queries in the order it
 *  makes them. */
export interface PrefetchDb {
  /** Declare a query for one row, or null when there is none. */
  query(sql: string, ...params: unknown[]): PrefetchQuery;
  /** Declare a query for an array of rows. */
  queryAll(sql: string, ...params: unknown[]): PrefetchQuery;
}

/** Handle context — prefetched rows + the operation's data for the handle phase. */
export interface HandleContext<P = any> {
  operation: string;
  id: string;
  /** The operation's time, in milliseconds since the Unix epoch (`Now`). */
  now: Now;
  /** The browser's id (see "Who is asking" above); null for a cron's run
   *  and for an operation a worker submits. */
  visitor: string | null;
  /** The user signed in, or null (see "Who is asking" above). */
  user: string | null;
  /** The operation's randomness (`Random`): a cron's run has its own. */
  random: Random;
  /** The order of dispatch (`DispatchOrder`), or null. */
  dispatch: DispatchOrder | null;
  prefetched: P;
  data: Record<string, any>;
}

// --- Workers ---
//
//   import { operation, worker } from "tigerweb-node";
//
//   // [handle] .create_order
//   export function handle(ctx: HandleContext, db: WriteDb): string {
//     db.execute("INSERT INTO orders ...", ctx.id);
//     worker.charge_payment(ctx.id, { amount: 500, key: ctx.id });
//     return "ok";
//   }
//
//   // [worker] .charge_payment — runs afterwards; may await, may call out
//   // timeout 30s
//   // failed .payment_failed
//   export async function charge_payment(ctx: WorkerContext, db: ReadDb) {
//     const charge = await provider.charge(ctx.data.amount, { signal: ctx.signal });
//     operation.payment_charged(ctx.id, { charge_id: charge.id });
//   }
//
// A worker is one function. What it did is the one operation it names,
// `operation.<name>(id, data)`, which the server then runs: its
// `[prefetch]` and its `[handle]`, as any operation's, and no `render`
// (nobody asked for a page). A worker that names none has done what
// it was for, and nothing runs. One that throws, does not answer
// within its timeout, or whose named operation does not commit has its
// `// failed` operation run instead, given a `WorkerFailure`.

/** The type of `worker` (worker.ts): `worker.<name>(id, data)` asks for
 *  the worker `<name>` to run after the calling handle's writes are
 *  committed. It records the request and returns nothing: the worker
 *  runs later, in a process of its own. `id` is the 32 hex characters
 *  of the entity the work is about. At most 4 calls per handle, and
 *  4080 bytes of data as JSON; past either the call throws. Only a
 *  `[handle]` can call it. */
export type Workers = {
  readonly [name: string]: (id: string, data?: Record<string, unknown>) => void;
};

/** The type of `operation` (operation.ts): `operation.<name>(id, data)`
 *  names the operation the server runs for this worker's run, once the
 *  worker has returned. It records the call and returns nothing. Only a
 *  `[worker]` function calls it, once per run, and only an operation
 *  its own body names (the build reads the names there); `id` is 32 hex
 *  characters, `data` an object of at most 4096 bytes as JSON. Past any
 *  of these the call throws, and the run fails even if the throw is
 *  caught. */
export type Operations = {
  readonly [name: string]: (id: string, data?: Record<string, unknown>) => void;
};

/** What a `[worker]` function is given: the id and the data of the
 *  `worker.<name>(id, data)` call that asked for it, and the signal of
 *  its run. No `now` and no `random`: a worker runs outside any
 *  operation, and may read the real clock and use the platform's
 *  randomness. */
export interface WorkerContext<D = Record<string, any>> {
  id: string;
  data: D;
  /** Aborted when the run has passed its `// timeout`: the server has
   *  ended the run as `"no_answer"` and is running its failure
   *  operation. Pass it to what the worker waits on (`fetch`, a
   *  provider's client) so the work stops too. A worker that goes on
   *  regardless is stopped: its process is killed. */
  signal: AbortSignal;
}

/** How a worker's run ended without its operation committing, as its
 *  failure operation is told: `"threw"`, the worker threw (or broke
 *  a rule of `operation`, or returned a value); `"no_answer"`, it did not
 *  answer within its timeout, or its process ended, or the server
 *  stopped before it ran; `"operation_failed"`, it returned and named an
 *  operation, and that operation did not commit. None of them says that
 *  nothing happened outside: the work may have been done. */
export type WorkerEnded = "threw" | "no_answer" | "operation_failed";

/** The data a worker's failure operation (`// failed .name`) is given,
 *  as `ctx.data`. When the run named an operation that did not commit
 *  (`"operation_failed"`), `named` is what it named, as it named it: the
 *  worker had its answer, and only recording it failed. */
export type WorkerFailure<D = Record<string, any>, N = Record<string, any>> =
  | WorkerFailureCommon<D, "threw" | "no_answer">
  | (WorkerFailureCommon<D, "operation_failed"> & {
      named: {
        /** The operation's name. */
        operation: string;
        /** Its id: 32 hex characters. */
        id: string;
        /** The data the worker gave it. */
        data: N;
      };
    });

interface WorkerFailureCommon<D, E extends WorkerEnded> {
  /** The worker's name. Several workers may share one failure operation. */
  worker: string;
  ended: E;
  /** The data the worker was dispatched with. */
  data: D;
}

/** Read-only database of a `[worker]` function. A query that fails
 *  (SQL that does not compile, a write) rejects, and so does every query
 *  after the run's signal is aborted. Each read is its own: two reads
 *  are not one snapshot. */
export interface ReadDb {
  /** The one row, or null. A second row fails the read: `query` is for
   *  a query that finds at most one (`queryAll` for more), as in a
   *  prefetch. */
  query(sql: string, ...params: unknown[]): Promise<any | null>;
  /** Every row. */
  queryAll(sql: string, ...params: unknown[]): Promise<any[]>;
}

/** Write-only database — handle calls db.execute() to queue SQL writes. */
export interface WriteDb {
  execute(sql: string, ...params: unknown[]): WriteRows;
}

/** What `db.execute` returns: say how many rows the write changes.
 *  Required (the build refuses without it) on an UPDATE, a DELETE and an
 *  `INSERT ... ON CONFLICT`, which can change none or many: `.expectRows(1)`, or `.expectRows("any")` for a write that
 *  may rightly change any number. The server compares SQLite's count of
 *  the rows the statement changed (rows a trigger changes are not
 *  counted), in the transaction; a difference fails the operation and
 *  nothing of it is saved. */
export interface WriteRows {
  expectRows(rows: number | "any"): void;
}

/** Render context — status + prefetched data for producing HTML.
 *
 *  A live operation (`// live` under its route's `// match GET`) is
 *  rendered again, all four phases, whenever a table its queries read
 *  is written: for the same browser (`visitor`, `user`) and with a new
 *  `now`. The page is sent only when it differs from the last one sent,
 *  so a render that prints `now` is sent at every such write. */
export interface RenderContext<P = any> {
  operation: string;
  id: string;
  /** The operation's time, in milliseconds since the Unix epoch (`Now`):
   *  the one `handle` was given. */
  now: Now;
  /** The browser's id (see "Who is asking" above). */
  visitor: string;
  /** The user signed in, or null (see "Who is asking" above). */
  user: string | null;
  /** The operation's randomness (`Random`): the same values `handle`
   *  drew. A live page rendered again is a new operation, with new ones. */
  random: Random;
  /** The order of dispatch (`DispatchOrder`), or null. */
  dispatch: DispatchOrder | null;
  status: string;
  prefetched: P;
  data: Record<string, any>;
}

// --- Utilities ---

/** Assert a condition. Throws on failure. */
export function assert(condition: unknown, msg: string): asserts condition {
  if (!condition) throw new Error("assertion failed: " + msg);
}

/** The encoder for markup: a string HTML-escaped, for text and for an
 *  attribute's value in either quote. Use in render() for user-provided
 *  text. The five characters of the framework's `html.escaped`
 *  (src/framework/html.zig), and `{` and `}`
 *  (client-light-state.md, "Each language's SDK gives two encoders"): a
 *  visitor's `{{x}}` reads as their text with the engine and without it.
 *  A signal's first value takes the encoder for a script, `value`. */
export function esc(s: string): string {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&#39;")
    .replace(/\{/g, "&#123;").replace(/\}/g, "&#125;");
}

/** Exhaustiveness check — call in switch default to get a compile error if a case is missing. */
export function unreachable(x: never): never {
  throw new Error("unreachable: " + x);
}

/** Format cents as a dollar string. */
export function price(cents: number): string {
  return "$" + (cents / 100).toFixed(2);
}

/** Truncate a hex UUID to first 8 chars for display. */
export function shortId(id: string): string {
  return id.slice(0, 8);
}

/** The phases a request runs: the keys of an operation's entry in the
 *  generated phases table (codegen.ts writes them in this order). Here,
 *  in a module that imports nothing, so codegen.ts and dispatch.ts share
 *  one list. */
export const phaseNames = ["route", "prefetch", "handle", "render"] as const;
export type PhaseName = (typeof phaseNames)[number];

/** What an operation is: a request (a browser's), a worker (one
 *  function, run in a worker process), a cron (run on the server's
 *  schedule) or submitted (named by a worker, as a call or as its
 *  `// failed`, and with no `[route]`: the server alone runs it). An
 *  operation a worker names that has a `[route]` is a request. */
export type OperationKind = "request" | "worker" | "cron" | "submitted";

const workerPhases = Object.freeze([] as const);
const prefetchHandlePhases = Object.freeze(["prefetch", "handle"] as const);

/** The keys an operation of each kind has in the generated phases
 *  table, exactly, in the order codegen.ts writes them. A request runs
 *  all four (its `handle` may be skipped: `handle: null`); a worker has
 *  none (its function is in the workers table); a cron and a submitted
 *  operation are a prefetch and a handle. The one list codegen.ts
 *  writes by and dispatch.ts checks. */
export function phasesRequired(kind: OperationKind): readonly PhaseName[] {
  switch (kind) {
    case "request": return phaseNames;
    case "worker": return workerPhases;
    case "cron": return prefetchHandlePhases;
    case "submitted": return prefetchHandlePhases;
  }
}

/** Phases as a message lists them: "route, handle", or "none". */
export function phaseList(phases: readonly string[]): string {
  return phases.length === 0 ? "none" : phases.join(", ");
}
