// tigerweb-node SDK — types and utilities for TypeScript handlers.
//
// Handlers import from "tigerweb-node" which resolves here.
// Four handler phases: route → prefetch → handle → render.
// Prefetch is declarative SQL. Handle queues writes via db.execute().

// --- Handler API types ---

/** Route request — the parsed HTTP request passed to the route function. */
export interface RouteRequest {
  method: string;
  path: string;
  body: string;
  params: Record<string, string>;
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
//     if (ctx.worker_failed) { ...; return "failed"; }
//     db.execute("UPDATE orders SET charge_id = ?1 WHERE id = ?2", ctx.body.charge_id, ctx.id);
//     return "ok";
//   }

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
 *  `worker.<name>(id, body)` call that asked for it. */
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

/** The context of the `[handle]` that completes a worker. */
export interface CompletionContext<R = Record<string, any>> {
  operation: string;
  /** The id the worker was dispatched with. */
  id: string;
  /** True when the worker threw, returned more than fits, or did not
   *  answer in time. `body` is then `{}`. The scanner requires this
   *  handler to read it. */
  worker_failed: boolean;
  /** What the worker returned. */
  body: R;
  prefetched: Record<string, never>;
}

/** Write-only database — handle calls db.execute() to queue SQL writes. */
export interface WriteDb {
  execute(sql: string, ...params: unknown[]): void;
}

/** Render context — status + prefetched data for producing HTML. */
export interface RenderContext<P = any> {
  operation: string;
  id: string;
  status: string;
  prefetched: P;
  body: Record<string, any>;
}

// --- Utilities ---

/** Assert a condition. Throws on failure. */
export function assert(condition: unknown, msg: string): asserts condition {
  if (!condition) throw new Error("assertion failed: " + msg);
}

/** HTML-escape a string. Use in render() for user-provided text. */
export function esc(s: string): string {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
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
