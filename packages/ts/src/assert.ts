// `assert`: what a handler or a worker relies on, and only a bug breaks.
//
//   import { assert } from "tigerweb-node";
//
//   // At most one row for each product asked for.
//   assert(products.length <= items.length);
//
// It has no message: the line is the message, and why it holds is a
// comment above it (docs/guide/where-a-rule-goes.md). So what is thrown
// must name the line. Its stack starts at the line that called
// `assert`, and the sidecar (dispatch.ts) and the worker host
// (worker_host.ts) put that line in the text the server's log and the
// failure record keep.
//
// A failed assertion fails the phase, or the worker's run, it is made
// in, even when the code around it catches it: the failure is kept
// where a reach for the clock (ambient.ts) and a refused `action` call
// (action.ts) are, and thrown again at the end.
//
// Its class on the wire is `assertion` (protocol 26, failure.ts): the
// error is marked where it is made, so an error a handler made itself,
// of any message or name, is never one. A development server
// (`tiger-web dev`) stops at it.

import { phaseFail } from "./ambient.js";
import { runFail } from "./action.js";
import { assertionError } from "./failure.js";

/** What a failed assertion's error is named. */
export const assertion_name = "AssertionError";

/**
 * Fail unless `condition` is true. A condition is true or false: a
 * value that is neither (a row, a length, a promise) is refused as a
 * failure too, by its type where the type is known and here where it is
 * `any`.
 */
export function assert(condition: boolean): asserts condition {
  if (condition === true) return;
  const given: unknown = condition;
  const error = new Error(given === false ? "assertion failed"
    : `assertion failed: assert takes true or false, and was given ${kindOf(given)}`);
  error.name = assertion_name;
  Error.captureStackTrace?.(error, assert);
  error.stack = stackFromPlace(String(error.stack));
  assertionError(error);
  // Kept by the phase that is running, or else by the worker's run. In
  // neither (at import, in a script) it is only thrown.
  if (!phaseFail(error)) runFail(error);
  throw error;
}

function kindOf(value: unknown): string {
  if (value === null) return "null";
  if (Array.isArray(value)) return "a list";
  if (value instanceof Promise) return "a promise";
  return value === undefined ? "undefined" : `a value of type ${typeof value}`;
}

/** The stack without the frames at its top that name no line: a
 *  builtin's, as in `[...].forEach(assert)`. What is shown of a failure
 *  is its first frame. */
function stackFromPlace(stack: string): string {
  const [head, ...frames] = stack.split("\n");
  const first = frames.findIndex((frame) => /:\d+:\d+\)?$/.test(frame));
  return first <= 0 ? stack : [head, ...frames.slice(first)].join("\n");
}
