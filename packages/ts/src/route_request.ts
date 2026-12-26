// Running a handler's `route` on a request, and turning its result into
// what `prefetch`, `handle` and `render` see.
//
// The sidecar reaches `route` two ways: a route_prefetch CALL (2-RT),
// where it tries every route in the table, and a handle_render CALL
// that carries the request (1-RT), where the server already matched
// the pattern. Both go through this file, so a request produces the
// same handler input whichever way it arrived.

import { matchRoute } from "./routing.js";
import { valueRefusal, writeTypedParam } from "./serde.js";
import { params_max } from "./answer.js";
import { cell_value_max } from "./protocol_generated.js";
import { notAsync, settleIgnored, thenable } from "./synchronous.js";
import { phaseRun } from "./ambient.js";
import { assert, type DispatchOrder, type Random } from "./types.js";

export interface RouteEntry {
  method: string;
  pattern: string;
  operation: string;
  query_params: string[];
}

/** What a handler's `route` returned. */
export interface RouteOutcome {
  id?: string;
  data?: unknown;
}

export type RouteFunction = (request: {
  method: string;
  path: string;
  body: string;
  params: Record<string, string>;
  now: number;
  now_us: number;
  visitor: string | null;
  user: string | null;
  random: Random;
  dispatch: DispatchOrder | null;
}) => RouteOutcome | null | undefined;

/** The operation's context a CALL carries (answer.ts,
 *  operationContextRead): its time, who is asking, and its randomness,
 *  bound to the CALL's seed (random.ts). */
export interface RequestContext {
  now: number;
  now_us: number;
  visitor: string | null;
  user: string | null;
  random: Random;
  /** The order of dispatch (types.ts, `DispatchOrder`), or null. */
  dispatch: DispatchOrder | null;
}

/** Method names by wire value. Order is http.Method's (method_vectors.json). */
export const methodNames = ["get", "put", "post", "delete"] as const;

/**
 * The route's `// query` parameters in `path`, the request target as
 * text, as `route` is given them in `req.params`: `URLSearchParams` of
 * what follows the first `?`, the first value of each name; a name not
 * in the query is not in the result. The server reads the same values
 * for a one-trip prefetch (src/framework/query_string.zig), tested
 * against what this function gives (test/query_param_vectors_test.ts).
 */
export function queryValues(path: string, names: readonly string[]): Record<string, string> {
  const values: Record<string, string> = Object.create(null);
  const queryIndex = path.indexOf("?");
  if (names.length === 0 || queryIndex < 0) return values;
  const query = new URLSearchParams(path.slice(queryIndex + 1));
  for (const name of names) {
    const value = query.get(name);
    if (value !== null) values[name] = value;
  }
  return values;
}

/**
 * Run one route on a request. Null when the entry's method or pattern
 * does not match, or when the handler's `route` declines. Throws when
 * `route` returns a promise: a promise is not an answer, and would be
 * read as one that accepts with no id and no data (synchronous.ts).
 *
 * `path` is the request target, query string included. `context` is
 * the operation's (answer.ts, operationContextRead): its time, who is
 * asking and its randomness, given to `route` as `req.now`,
 * `req.now_us`, `req.visitor`, `req.user` and `req.random`.
 */
export function runRoute(
  entry: RouteEntry,
  routeFn: RouteFunction,
  method: string,
  path: string,
  body: string,
  context: RequestContext,
): RouteOutcome | null {
  if (entry.method !== method) return null;
  const params = matchRoute(path, entry.pattern);
  if (!params) return null;
  const values = queryValues(path, entry.query_params);
  for (const name in values) params[name] = values[name];
  // A `route` that throws fails the request as any phase does, its
  // message naming the operation (`[phase] .operation: why`, as
  // sidecar.ts's phaseError): on two round trips it is the only place
  // the server learns which operation failed.
  let outcome: RouteOutcome | null | undefined;
  try {
    outcome = phaseRun("route", routeFn, {
      method, path, body, params, now: context.now, now_us: context.now_us,
      visitor: context.visitor, user: context.user,
      random: context.random, dispatch: context.dispatch,
    });
  } catch (e: any) {
    const error = new Error(`[route] .${entry.operation}: ${e?.message ?? e}`);
    if (e?.stack) error.stack = `${error.message}\n${String(e.stack).split("\n").slice(1).join("\n")}`;
    throw error;
  }
  if (thenable(outcome)) {
    settleIgnored(outcome);
    throw new Error(`[route] .${entry.operation}: route returned a promise; ${notAsync}`);
  }
  if (!outcome) return null;
  outcomeKeysCheck(entry.operation, outcome);
  // An id that is not one names nothing: the client's, most likely (a
  // path or body it wrote). The route does not match, as if `route`
  // had declined, and the request is answered as one no route matches.
  // Never read as another id, and not the sidecar's failure.
  if (idPresent(outcome) && idParse(outcome.id) === null) return null;
  return outcome;
}

/** A route's `data` is a plain object (`{ ... }`), or left out: what
 *  the later phases read as `ctx.data`, written as a JSON object. Not
 *  null, an array, a primitive or an object of a class (a `Date` writes
 *  as a string): refused, naming the operation. */
function dataCheck(operation: string, data: unknown): void {
  if (data === undefined) return;
  if (data !== null && typeof data === "object" && !Array.isArray(data)) {
    const prototype = Object.getPrototypeOf(data);
    if (prototype === Object.prototype || prototype === null) return;
  }
  let shown: string;
  try { shown = String(JSON.stringify(data)); } catch { shown = `a ${typeof data}`; }
  throw new Error(`[route] .${operation}: route returned \`data\` that is not an object ` +
    `(\`{ ... }\`): ${shown}; leave it out for none`);
}

/** The keys of a route's result the framework reads: the id and the
 *  data the later phases are given (`params`, once spread into a
 *  two-trip prefetch, is gone: docs/plans/audit-build-1.md, section 2).
 *  Any other key would be dropped without a word: refused. */
const outcomeKeys = ["id", "data"] as const;

/** Throws, naming the operation and the key, when `route` returned a
 *  key no phase reads. `body`, the key's name before `data`, is told
 *  so. A loop over the few keys a route returns, allocating nothing
 *  unless it throws. */
function outcomeKeysCheck(operation: string, outcome: object): void {
  for (const key in outcome) {
    if (!Object.prototype.hasOwnProperty.call(outcome, key)) continue;
    if (key === "data") {
      dataCheck(operation, (outcome as RouteOutcome).data);
      continue;
    }
    if (key === "id") continue;
    if (key === "body") {
      throw new Error(`[route] .${operation}: route returned \`body\`: a route returns ` +
        `the action's data as \`data\` (\`req.body\` is the request's own)`);
    }
    throw new Error(`[route] .${operation}: route returned \`${key}\`, which nothing ` +
      `reads: a route returns ${outcomeKeys.map((name) => `\`${name}\``).join(", ")}`);
  }
}

const idZero = "0".repeat(32);
const idPattern = /^[0-9a-f]{32}$/;

/** Whether `route` returned an id. One that is falsy (undefined, null,
 *  the empty string) is none, which is the zero id: as it always was,
 *  and the owner's to change (docs/plans/developer-primitives.md,
 *  "Strict ids"). */
function idPresent(outcome: RouteOutcome): boolean {
  return Boolean(outcome.id);
}

/**
 * An id as `route` returns it, as a handler sees it: 32 lowercase hex
 * digits once its dashes are removed. Lowercase only, as the server
 * reads a path's `:id` (`id_parse`, src/framework/parse.zig). Null for
 * anything else, a value that is not a string included: no padding, no
 * digits dropped.
 */
export function idParse(id: unknown): string | null {
  if (typeof id !== "string") return null;
  const digits = id.replace(/-/g, "");
  return idPattern.test(digits) ? digits : null;
}

/**
 * The id a handler sees: 32 lowercase hex digits, no dashes, zero when
 * `route` returned none. The same string the id's 16 wire bytes decode
 * to. Only for an outcome `runRoute` accepted, which refused any other
 * id.
 */
export function routedId(outcome: RouteOutcome): string {
  if (!idPresent(outcome)) return idZero;
  const id = idParse(outcome.id);
  assert(id !== null, "an id runRoute accepted");
  return id;
}

/**
 * The data a handler sees, as JSON text: the `data` `route` returned,
 * and `{}` when it returned none. Never the request's body: `ctx.data`
 * is what `route` made of the request, nothing else. Text, because on
 * 2-RT the data crosses to the server and back; `routedBody` parses it.
 * Only for an outcome `runRoute` accepted, whose data is an object.
 */
export function routedBodyJson(outcome: RouteOutcome): string {
  if (outcome.data === undefined) return "{}";
  const json = JSON.stringify(outcome.data);
  assert(json.startsWith("{"), "data runRoute accepted is an object");
  return json;
}

/**
 * The data a handler sees (`ctx.data`). Goes through JSON text even when `route`
 * built the object in this process, so values JSON cannot carry
 * (undefined, NaN, Date) look the same on 1-RT as after the 2-RT
 * crossing.
 */
export function routedBody(outcome: RouteOutcome): unknown {
  return JSON.parse(routedBodyJson(outcome));
}

// --- The server's own prefetch, checked against `route`'s result ---
//
// To stay at one round trip the server runs an operation's prefetch
// queries before `route` has run, on parameters it took from the
// request itself. Only `route` decides the id and data, so the sidecar
// works out the parameters the queries call for from `route`'s result
// and compares. If they differ, the server's rows are for the wrong
// parameters and must not reach `handle`.

/** Where one query parameter comes from, in terms of the routed message. */
export type PrefetchParamSpec =
  | { source: "id" }
  | { source: "body_field"; field: string }
  | { source: "literal_int"; value: number }
  | { source: "body_json_array"; field: string; subfield: string }
  | { source: "now" }
  | { source: "visitor" }
  | { source: "user" };

/** One query the server runs itself. From the manifest. */
export interface PrefetchQuerySpec { params: PrefetchParamSpec[] }

const encoder = new TextEncoder();

/**
 * Write one of the parameters the server's own queries would be given,
 * for comparing with what the server sent. Encoded by the one encoder
 * (`writeTypedParam`), for a value `paramSize` gave a size.
 */
export function writeParam(dv: DataView, pos: number, value: unknown): number {
  return writeTypedParam(dv, pos, value);
}

/**
 * The bytes `writeParam` writes for `value`, exactly; -1 for text or a
 * blob over `cell_value_max` (65535), which its u16 length cannot say,
 * and for a value SQL cannot be given (`valueRefusal`: undefined, for a
 * field `route` did not return; an object): the server sent NULL for
 * it, and the handler's own `prefetch`, run in its place, is what
 * refuses it, with its line.
 * Text is its UTF-8 bytes as the writer encodes them (`writeText16`, a
 * TextEncoder): a lone surrogate is U+FFFD, 3 bytes, as
 * `Buffer.byteLength` counts it.
 * Exact, not a bound: a bound of 3 bytes per UTF-16 unit refused long
 * ASCII text that fits.
 */
export function paramSize(value: unknown): number {
  if (valueRefusal(value) !== null) return -1;
  switch (typeof value) {
    case "number": case "bigint": case "boolean": return 1 + 8;
    case "string": {
      const bytes = Buffer.byteLength(value, "utf8");
      return bytes > cell_value_max ? -1 : 1 + 2 + bytes;
    }
  }
  if (value instanceof Uint8Array) return value.length > cell_value_max ? -1 : 1 + 2 + value.length;
  return 1;
}

/** The message a handler's own `prefetch` would be given: what `route`
 *  returned, and the operation's time and who is asking. */
export interface RoutedMessage {
  id: string;
  data: unknown;
  now: number;
  visitor: string | null;
  user: string | null;
}

/** The value a handler's own `prefetch` would pass for this parameter. */
function paramValue(spec: PrefetchParamSpec, msg: RoutedMessage): unknown {
  const id = msg.id;
  const data: any = msg.data;
  switch (spec.source) {
    case "id": return id;
    // The number itself, as `ctx.now`: the server wrote the same time
    // as an integer, so the bytes agree.
    case "now": return msg.now;
    // The ids as the CALL gave them (32 lowercase hex), text as the
    // server writes them; no user is null, which the server writes as
    // NULL.
    case "visitor": return msg.visitor;
    case "user": return msg.user;
    case "body_field": return data?.[spec.field];
    case "literal_int": return spec.value;
    case "body_json_array": {
      const items = data?.[spec.field];
      if (!Array.isArray(items)) return undefined;
      return JSON.stringify(items.map((item: any) => item?.[spec.subfield]));
    }
  }
}

/**
 * The parameters an operation's queries call for, given the id and
 * data `route` produced and the operation's time, in the layout the
 * server sends its own:
 *
 *   [query_count:1] then per query [param_count:1][params...]
 *
 * Returns the length written, or -1 if they do not fit `out` (the
 * server's never exceed it, so that is a difference too).
 */
export function expectedParams(
  queries: PrefetchQuerySpec[], msg: RoutedMessage, out: Uint8Array,
): number {
  const dv = new DataView(out.buffer, out.byteOffset, out.byteLength);
  let pos = 0;
  // Each count is one byte, as the server writes it: a count it cannot
  // say is not what the server sent either.
  if (queries.length > 0xFF) return -1;
  if (pos + 1 > out.length) return -1;
  out[pos] = queries.length; pos += 1;
  for (const query of queries) {
    if (query.params.length > params_max) return -1;
    if (pos + 1 > out.length) return -1;
    out[pos] = query.params.length; pos += 1;
    for (const spec of query.params) {
      const value = paramValue(spec, msg);
      const size = paramSize(value);
      // Text or a blob longer than its u16 length can say is not what
      // the server sent: its values are at most `cell_value_max`. Nor
      // is a value SQL cannot be given: the server's NULL is not it.
      if (size < 0) return -1;
      if (pos + size > out.length) return -1;
      const end = writeParam(dv, pos, value);
      assert(end === pos + size, "a parameter's size is the bytes written");
      pos = end;
    }
  }
  return pos;
}

/**
 * True when the parameters the server gave its queries (`serverParams`)
 * are the ones `route`'s result calls for.
 */
export function prefetchParamsMatch(
  queries: PrefetchQuerySpec[], msg: RoutedMessage,
  serverParams: Uint8Array, scratch: Uint8Array,
): boolean {
  const length = expectedParams(queries, msg, scratch);
  if (length !== serverParams.length) return false;
  for (let i = 0; i < length; i++) {
    if (scratch[i] !== serverParams[i]) return false;
  }
  return true;
}
