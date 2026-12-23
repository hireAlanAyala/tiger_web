// A handler's `route`, `prefetch`, `handle` and `render` are synchronous.
//
// The sidecar calls each and takes what it returns at that moment: the
// route's id and data, the prefetch's queries, the handle's status and
// writes, the page. A promise is none of these, and what an `async`
// function does after its first `await` runs when the request has been
// answered: its writes are lost, a worker it dispatches then throws.
// Work that waits belongs in a worker (docs/guide/workers.md).
//
// The build refuses an `async` declaration of any of the four
// (annotation_body_checks.zig, "What a sidecar handler's `route`, `handle`
// and `render` may be", and the same for `prefetch`); the sidecar
// refuses one when it loads the handlers (`isAsyncFunction`), and a
// promise one returns when it runs (`thenable`, `settleIgnored`).
// A worker itself is `async`, and is not checked here.

/// The phases of a handler that are called synchronously.
export const synchronousPhases = ["route", "prefetch", "handle", "render"] as const;

/// Whether a function was written `async`. A sidecar checks every
/// phase it loads, whether or not it will ever run it.
export function isAsyncFunction(fn: unknown): boolean {
  return typeof fn === "function" && fn.constructor?.name === "AsyncFunction";
}

/// Whether a value is a promise, or anything that can be awaited.
export function thenable(value: unknown): boolean {
  return value !== null && (typeof value === "object" || typeof value === "function") &&
    typeof (value as { then?: unknown }).then === "function";
}

/// A promise a phase returned is refused, not waited for. Whatever it
/// resolves to, or rejects with, is only kept from being reported as a
/// rejection nobody handled, which would end the process.
export function settleIgnored(value: unknown): void {
  try { (value as Promise<unknown>).then(() => {}, () => {}); } catch { /* not ours */ }
}

/// What a phase that returned a promise is told, after its name.
export const notAsync = "it is not async and waits for nothing. Work that waits belongs " +
  "in a worker.";
