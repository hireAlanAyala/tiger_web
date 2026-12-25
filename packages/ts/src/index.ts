// tigerweb-node — public API for TypeScript handlers.
//
// Handlers import types and utilities from "tigerweb-node":
//   import type { RouteRequest, HandleContext, WriteDb } from "tigerweb-node";
//   import { esc, price } from "tigerweb-node";
//   import { action, worker } from "tigerweb-node";

export type {
  Now,
  Random,
  DispatchOrder,
  RouteRequest,
  RouteResult,
  PrefetchContext,
  PrefetchQuery,
  PrefetchDb,
  HandleContext,
  WriteDb,
  Workers,
  Actions,
  WorkerContext,
  WorkerEnded,
  WorkerFailure,
  ReadDb,
  RenderContext,
} from "./types.js";

export {
  assert,
  esc,
  unreachable,
  price,
  shortId,
} from "./types.js";

export { matchRoute } from "./routing.js";

// What a render writes its answer on (its second parameter), and the
// encoder of a signal's first value for a script.
export { value, type Page } from "./items.ts";

// One specifier for each of these modules everywhere in the package: the
// sidecar, the worker host and the handlers must load the same one.
export { worker } from "./worker.ts";
export { action } from "./action.ts";
