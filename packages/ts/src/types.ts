// tigerweb-node SDK — types and utilities for TypeScript handlers.
//
// Handlers import from "tigerweb-node" which resolves here.
// Four handler phases: route → prefetch → handle → render.
// Prefetch is declarative SQL. Handle queues writes via db.execute().
//
// Every phase is given `now`, the operation's time: `req.now` in route,
// `msg.now` in prefetch, `ctx.now` in handle and render, and in the
// handle that completes a worker. Use it, not `Date.now()`: see `Now`.
// They are given `random` beside it, the operation's randomness: use it,
// not `Math.random()` or `crypto`: see `Random`.

/** The operation's time, in milliseconds since the Unix epoch: what
 *  `Date.now()` returns, so `new Date(ctx.now)` works. The server reads
 *  its clock every tick (10 ms); an operation takes that reading when it
 *  starts, and every phase of it is given the same value: route,
 *  prefetch, handle and render agree, over one round trip or two,
 *  however long the operation waits. Its log entry is stamped with it.
 *  A worker's completion is an operation of its own and has its own
 *  `now`, not its dispatch's.
 *
 *  It is the wall clock, as it is: not an ordering. Two operations may
 *  have the same `now`, and if the machine's clock is set back, a later
 *  operation may have an earlier one. Do not use it to order writes or
 *  as a unique key.
 *
 *  A prefetch may pass it as a query parameter, `msg.now` as it is
 *  (`db.query("... WHERE send_at <= ?1", msg.now)`), and the server
 *  runs that query itself, in one round trip. Arithmetic on it there
 *  (`msg.now - 86_400_000`) is correct too; the operation then takes two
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
// A cron's run and a worker's completion have no browser: both are
// null there. They may revoke a user; signing in or out from them
// fails the operation.
//
// A prefetch may pass `msg.visitor` or `msg.user` to a query as it is,
// as it may `msg.now`, and the server runs the query in the same round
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
}

/** Route result — what the route function returns. null = no match.
 *  Operation is inferred from the annotation — don't repeat it here.
 *  id is optional — reads without an entity ID omit it (defaults to zero). */
export interface RouteResult {
  id?: string;
  body?: Record<string, unknown>;
}

/** Prefetch message — identifies the request for prefetch SQL declarations. */
export interface PrefetchMessage {
  operation: string;
  id: string;
  body: Record<string, unknown>;
  /** The operation's time, in milliseconds since the Unix epoch (`Now`). */
  now: Now;
  /** The browser's id (see "Who is asking" above). */
  visitor: string;
  /** The user signed in, or null (see "Who is asking" above). */
  user: string | null;
  /** The operation's randomness (`Random`). A value drawn from it and
   *  passed to a query makes the operation take two round trips. */
  random: Random;
}

/** A query a prefetch has declared. It holds no rows: return it under
 *  the name `handle` and `render` will find its rows by. */
export interface PrefetchQuery {
  readonly index: number;
}

/** What a prefetch is given to declare its queries with. Nothing is read
 *  here: the server runs the queries after `prefetch` returns.
 *
 *      export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
 *        return { order: db.query("SELECT ... WHERE id = ?1", msg.id) };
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

/** Handle context — prefetched data + request body for the handle phase. */
export interface HandleContext<P = any> {
  operation: string;
  id: string;
  /** The operation's time, in milliseconds since the Unix epoch (`Now`). */
  now: Now;
  /** The browser's id (see "Who is asking" above); null for a cron's run. */
  visitor: string | null;
  /** The user signed in, or null (see "Who is asking" above). */
  user: string | null;
  /** The operation's randomness (`Random`): a cron's run has its own. */
  random: Random;
  prefetched: P;
  body: Record<string, any>;
}

// --- Workers ---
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
//   // [worker] .charge_payment — runs afterwards; may await, may call out
//   export async function charge_payment(ctx: WorkerContext, db: ReadDb) {
//     return { charge_id: "..." };
//   }
//
//   // [handle] .charge_payment — runs when the worker has ended
//   export function handle(ctx: CompletionContext, db: WriteDb): string {
//     switch (ctx.outcome) {
//       case "returned":
//         db.execute("UPDATE orders SET charge_id = ?1 WHERE id = ?2", ctx.body.charge_id, ctx.id);
//         return "ok";
//       case "failed":
//       case "no_answer":
//         ...; return "failed";
//     }
//   }
//
// A worker's operation is these two, and no `render`: its completion
// answers no browser (the build refuses a `[render]`, and the sidecar a
// module that exports one). A page that shows what the worker did
// updates because the completion's writes committed.

/** The type of `worker` (worker.ts): `worker.<name>(id, body)` asks for
 *  the worker `<name>` to run after the calling handle's writes are
 *  committed. It records the request and returns nothing: the worker
 *  runs later, and the `[handle]` of the same name is given its
 *  result. `id` is the 32 hex characters of the entity the work is
 *  about. At most 4 calls per handle, and 4080 bytes of body as JSON;
 *  past either the call throws. Only a `[handle]` can call it. */
export type Workers = {
  readonly [name: string]: (id: string, body?: Record<string, unknown>) => void;
};

/** What a `[worker]` function is given: the id and body of the
 *  `worker.<name>(id, body)` call that asked for it. No `now` and no
 *  `random`: a worker runs outside any operation, and may read the real
 *  clock and use the platform's randomness. */
export interface WorkerContext<B = Record<string, any>> {
  id: string;
  body: B;
}

/** Read-only database of a `[worker]` function. A query that fails
 *  (SQL that does not compile, a write) rejects. */
export interface ReadDb {
  /** The first row, or null. */
  query(sql: string, ...params: unknown[]): Promise<any | null>;
  /** Every row. */
  queryAll(sql: string, ...params: unknown[]): Promise<any[]>;
}

/** The context of the `[handle]` that completes a worker. There is no
 *  render after it, and no `RenderContext` for a completion: its status
 *  and writes are all it answers. */
export interface CompletionContext<R = Record<string, any>> {
  operation: string;
  /** The id the worker was dispatched with. */
  id: string;
  /** This completion's time, in milliseconds since the Unix epoch
   *  (`Now`): its own, taken when the worker had ended, not the time of
   *  the operation that dispatched the worker. */
  now: Now;
  /** A completion has no browser: null (see "Who is asking" above). */
  visitor: null;
  user: null;
  /** This completion's randomness (`Random`): its own, not its
   *  dispatch's, as its `now` is. */
  random: Random;
  /** How the worker ended. `"returned"`: it returned, and `body` is
   *  what it returned. `"failed"`: it threw, or returned something the
   *  framework could not take (a result too large, too many queries).
   *  `"no_answer"`: it did not answer within its timeout, or its process
   *  died on every run the server gave it. Neither of the last two says
   *  that nothing happened outside: a worker that ran out of time may
   *  still be running. The build requires this handler to name all
   *  three. */
  outcome: "returned" | "failed" | "no_answer";
  /** What the worker returned. Only when `outcome` is `"returned"`:
   *  read otherwise, it throws, and the completion fails with nothing
   *  written. */
  readonly body: R;
  prefetched: Record<string, never>;
}

/** Write-only database — handle calls db.execute() to queue SQL writes. */
export interface WriteDb {
  execute(sql: string, ...params: unknown[]): void;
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
  status: string;
  prefetched: P;
  body: Record<string, any>;
}

// --- Utilities ---

/** Assert a condition. Throws on failure. */
export function assert(condition: unknown, msg: string): asserts condition {
  if (!condition) throw new Error("assertion failed: " + msg);
}

/** HTML-escape a string, for text and for an attribute's value in
 *  either quote. Use in render() for user-provided text. The same five
 *  characters as the framework's `html.escaped` (src/framework/html.zig). */
export function esc(s: string): string {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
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

/** What an operation is: a request (a browser's), a worker (its
 *  completion is the operation) or a cron (run on the server's
 *  schedule). */
export type OperationKind = "request" | "worker" | "cron";

const workerPhases = Object.freeze(["handle"] as const);
const cronPhases = Object.freeze(["prefetch", "handle"] as const);

/** The keys an operation of each kind has in the generated phases
 *  table, exactly, in the order codegen.ts writes them. A request runs
 *  all four (its `handle` may be skipped: `handle: null`); a worker's
 *  operation is its completion's handle; a cron is a prefetch and a
 *  handle. The one list codegen.ts writes by and dispatch.ts checks. */
export function phasesRequired(kind: OperationKind): readonly PhaseName[] {
  switch (kind) {
    case "request": return phaseNames;
    case "worker": return workerPhases;
    case "cron": return cronPhases;
  }
}

/** Phases as a message lists them: "route, handle", or "none". */
export function phaseList(phases: readonly string[]): string {
  return phases.length === 0 ? "none" : phases.join(", ");
}
