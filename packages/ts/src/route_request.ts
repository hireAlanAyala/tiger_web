// Running a handler's `route` on a request, and turning its result into
// what `prefetch`, `handle` and `render` see.
//
// The sidecar reaches `route` two ways: a route_prefetch CALL (2-RT),
// where it tries every route in the table, and a handle_render CALL
// that carries the request (1-RT), where the server already matched
// the pattern. Both go through this file, so a request produces the
// same handler input whichever way it arrived.

import { matchRoute } from "./routing.ts";

export interface RouteEntry {
  method: string;
  pattern: string;
  operation: string;
  query_params: string[];
}

/** What a handler's `route` returned. */
export interface RouteOutcome {
  id?: string;
  body?: unknown;
  params?: Record<string, unknown>;
}

export type RouteFunction = (request: {
  method: string;
  path: string;
  body: string;
  params: Record<string, string>;
}) => RouteOutcome | null | undefined;

/** Method names by wire value. Order is http.Method's (method_vectors.json). */
export const methodNames = ["get", "put", "post", "delete"] as const;

/**
 * Run one route on a request. Null when the entry's method or pattern
 * does not match, or when the handler's `route` declines.
 *
 * `path` is the request target, query string included.
 */
export function runRoute(
  entry: RouteEntry,
  routeFn: RouteFunction,
  method: string,
  path: string,
  body: string,
): RouteOutcome | null {
  if (entry.method !== method) return null;
  const params = matchRoute(path, entry.pattern);
  if (!params) return null;
  if (entry.query_params.length > 0) {
    const queryIndex = path.indexOf("?");
    if (queryIndex >= 0) {
      const query = new URLSearchParams(path.slice(queryIndex + 1));
      for (const name of entry.query_params) {
        const value = query.get(name);
        if (value !== null) params[name] = value;
      }
    }
  }
  return routeFn({ method, path, body, params }) || null;
}

const idZero = "0".repeat(32);

/**
 * The id a handler sees: 32 hex digits, no dashes, zero when `route`
 * returned none. The same string the id's 16 wire bytes decode to.
 */
export function routedId(outcome: RouteOutcome): string {
  if (!outcome.id) return idZero;
  const id = outcome.id.replace(/-/g, "");
  return id.length >= 32 ? id : id.padStart(32, "0");
}

/**
 * The body a handler sees, as JSON text: the one `route` returned, or
 * the request's own when it returned none. Text, because on 2-RT the
 * body crosses to the server and back; `routedBody` parses it.
 */
export function routedBodyJson(outcome: RouteOutcome, requestBody: string): string {
  if (outcome.body) return JSON.stringify(outcome.body);
  return requestBody.length > 0 ? JSON.stringify(JSON.parse(requestBody)) : "{}";
}

/**
 * The body a handler sees. Goes through JSON text even when `route`
 * built the object in this process, so values JSON cannot carry
 * (undefined, NaN, Date) look the same on 1-RT as after the 2-RT
 * crossing.
 */
export function routedBody(outcome: RouteOutcome, requestBody: string): unknown {
  return JSON.parse(routedBodyJson(outcome, requestBody));
}
