// What a handler's `prefetch` declares, learned by running it.
//
// A prefetch reads nothing: `db.query` there records a query and
// returns a mark for it, and the prefetch returns those marks by name.
// The server runs the queries; `handle` finds the rows under the same
// names. The sidecar runs a prefetch only when the server could not
// work out the queries or their parameters from the source and the
// request (two round trips).
//
// A prefetch is not `async` and returns no promise. The build refuses
// the ones it can see (annotation_scanner.zig, "What a sidecar
// handler's `prefetch` may be"); this refuses the rest, when they run:
// a promise from a helper, a value that is not one of its queries, a
// query it does not return, a query over the server's limits for a
// statement (answer.ts).

import { statementRefusal, thrownAt } from "./answer.ts";
import { queries_max } from "./protocol_generated.ts";

export interface CapturedQuery {
  sql: string;
  params: unknown[];
  mode: "query" | "queryAll";
}

export interface PrefetchCapture {
  queries: CapturedQuery[];
  /// keys[i] is the name `prefetch` returned queries[i] under.
  keys: string[];
}

/// The names the build read from the source, in the order the queries
/// are made. What runs has to agree with it: the rows come back in
/// that order and are named by this list.
export interface PrefetchKeyInfo {
  key: string;
  mode: "query" | "queryAll";
}

/// Queries one prefetch may declare: the protocol's `queries_max`,
/// which the build (`prefetch_declared_max`) and the server hold too
/// (src/framework/protocol.zig says why 16). The 17th `db.query` throws.
export const capture_queries_max = queries_max;

export class PrefetchCaptureError extends Error {}

/// What a recorded query returns: nothing to read, only an identity by
/// which the query is found again in what `prefetch` returns.
class Declared {
  constructor(readonly index: number) {}
}

type PrefetchFn = (msg: unknown, db: unknown) => unknown;

function thenable(value: unknown): boolean {
  return value !== null && (typeof value === "object" || typeof value === "function") &&
    typeof (value as { then?: unknown }).then === "function";
}

const not_async =
  "A prefetch declares what to read and returns it by name " +
  "(`return { order: db.query(...) }`); it is not async and waits for nothing.";

/// Whether a function was written `async`. A sidecar checks every
/// prefetch it loads, whether or not it will ever run it.
export function prefetchIsAsync(prefetch: unknown): boolean {
  return typeof prefetch === "function" && prefetch.constructor?.name === "AsyncFunction";
}

/// Run `prefetch` on `msg` and return the queries it declared, named.
/// `expected` is the build's list for the operation.
export function capturePrefetch(
  prefetch: PrefetchFn, msg: unknown, expected: PrefetchKeyInfo[],
): PrefetchCapture {
  const queries: CapturedQuery[] = [];
  let open = true;
  const record = (mode: "query" | "queryAll") => {
    const declare = (sql: string, ...params: unknown[]) => {
      if (!open) {
        throw new PrefetchCaptureError(`a query was declared after prefetch had returned. ${not_async}`);
      }
      if (queries.length === capture_queries_max) {
        throw new PrefetchCaptureError(`more than ${capture_queries_max} queries declared`);
      }
      // The server's limits for a statement, checked here, where the
      // query is declared: the error's stack starts at the line that
      // declared it.
      const text = String(sql);
      const refusal = statementRefusal(text, params.length);
      if (refusal !== null) {
        throw thrownAt(new PrefetchCaptureError(`db.${mode}: ${refusal}`), declare);
      }
      queries.push({ sql: text, params, mode });
      return new Declared(queries.length - 1);
    };
    return declare;
  };

  let returned: unknown;
  try {
    returned = prefetch(msg, { query: record("query"), queryAll: record("queryAll") });
  } finally {
    open = false;
  }
  if (thenable(returned)) {
    // Whatever it resolves to, or rejects with, is not waited for:
    // only kept from being reported as a rejection nobody handled.
    try { (returned as Promise<unknown>).then(() => {}, () => {}); } catch { /* not ours */ }
    throw new PrefetchCaptureError(`prefetch returned a promise. ${not_async}`);
  }

  const keys = namesOf(queries, returned);
  if (keys.length !== expected.length) {
    throw new PrefetchCaptureError(
      `prefetch declared ${keys.length} queries; the build read ${expected.length} from ` +
      `its source. A prefetch makes the same queries on every request.`,
    );
  }
  for (let i = 0; i < keys.length; i++) {
    if (keys[i] !== expected[i].key || queries[i].mode !== expected[i].mode) {
      throw new PrefetchCaptureError(
        `query ${i + 1} is "${keys[i]}" (${queries[i].mode}); the build read ` +
        `"${expected[i].key}" (${expected[i].mode}) there. A prefetch returns its queries ` +
        `in the order it makes them.`,
      );
    }
  }
  return { queries, keys };
}

/// The name each query was returned under. Every query is returned
/// once, and nothing else is.
function namesOf(queries: CapturedQuery[], returned: unknown): string[] {
  if (returned === null || typeof returned !== "object" || Array.isArray(returned)) {
    if (queries.length === 0 && returned == null) return [];
    throw new PrefetchCaptureError(
      "prefetch must return its queries in an object: `return { order: db.query(...) }`",
    );
  }
  const keys: (string | null)[] = queries.map(() => null);
  for (const [key, value] of Object.entries(returned)) {
    if (!(value instanceof Declared)) {
      const what = thenable(value) ? `a promise. ${not_async}` : "not one of its queries";
      throw new PrefetchCaptureError(`prefetch returned "${key}", which is ${what}`);
    }
    if (keys[value.index] !== null) {
      throw new PrefetchCaptureError(
        `prefetch returned one query under two names ("${keys[value.index]}", "${key}")`,
      );
    }
    keys[value.index] = key;
  }
  return keys.map((key, index) => {
    if (key === null) {
      throw new PrefetchCaptureError(
        `prefetch made a query it did not return (query ${index + 1}: ${queries[index].sql})`,
      );
    }
    return key;
  });
}
