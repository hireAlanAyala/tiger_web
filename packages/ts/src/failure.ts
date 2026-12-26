// A failure's class (protocol 26): why a phase, or a worker's run,
// failed, in every language. A RESULT with the failure flag carries
// `[class: u8][text]` (src/framework/protocol.zig, `FailureClass`):
//
//   threw            the handler's code failed in any way but the SDK's
//                    assert: a throw of any type
//   assertion        the SDK's `assert` (assert.ts) was not given true
//   limit            the SDK refused something at a call, a limit of the
//                    wire's; the text names it
//   call_unreadable  the SDK could not read the CALL, and ran no handler
//
// An error is `threw` unless the SDK made it and marked it here, where it
// threw it: what a handler throws itself, of any type, is a throw. The
// mark is the error object's (a WeakMap), not its message or its type:
// a handler cannot make an error of another class by naming it so.
// None of the classes costs the process: it answers its next CALL as if
// this one had not been (src/framework/server.zig; the adapters'
// contract, 2.7).

import { FailureClass, failure_text_max } from "./protocol_generated.js";

export type FailureClassName = keyof typeof FailureClass;

const marks = new WeakMap<object, Exclude<FailureClassName, "threw">>();

/** `error`, marked as what a failed `assert` threw (assert.ts, the one
 *  caller). */
export function assertionError<E extends Error>(error: E): E {
  marks.set(error, "assertion");
  return error;
}

/** `error`, marked as the SDK's refusal of a limit at a call. */
export function limitError<E extends Error>(error: E): E {
  marks.set(error, "limit");
  return error;
}

/** `error`, marked as a CALL this SDK could not read. */
export function unreadableError<E extends Error>(error: E): E {
  marks.set(error, "call_unreadable");
  return error;
}

/** The class of what a phase or a run threw: its mark, or `threw`. */
export function failureClassOf(thrown: unknown): FailureClassName {
  if (thrown === null || (typeof thrown !== "object" && typeof thrown !== "function")) {
    return "threw";
  }
  return marks.get(thrown) ?? "threw";
}

/** `to`, given the class of `from` (an error made again around another:
 *  a phase's name before its message). */
export function failureClassCarry<E extends Error>(to: E, from: unknown): E {
  const mark = failureClassOf(from);
  if (mark !== "threw") marks.set(to, mark);
  return to;
}

/** `text` in at most `max` bytes, cut on a character: no UTF-8 sequence
 *  is left half. */
export function textCut(text: Uint8Array, max: number): Uint8Array {
  if (text.length <= max) return text;
  let end = max;
  // A continuation byte (10xxxxxx) at the cut belongs to the character
  // before it: cut before that character's first byte.
  while (end > 0 && (text[end] & 0xc0) === 0x80) end -= 1;
  return text.subarray(0, end);
}

/** A failure's data, `[class][text]`, at `start` in `buf`; the text cut
 *  on a character to `textMax` bytes (`failure_text_max` for a CALL of
 *  the request region, `worker_result_max` for a worker's run): the
 *  class byte is not counted. Returns where it ends. */
export function failureDataWrite(
  buf: Uint8Array, start: number, failureClass: FailureClassName, text: Uint8Array,
  textMax: number = failure_text_max,
): number {
  const cut = textCut(text, textMax);
  buf[start] = FailureClass[failureClass];
  buf.set(cut, start + 1);
  return start + 1 + cut.length;
}
