// tigerweb-node — public API for TypeScript handlers.
//
// Handlers import types and utilities from "tigerweb-node":
//   import type { RouteRequest, HandleContext, WriteDb } from "tigerweb-node";
//   import { esc, price } from "tigerweb-node";

export type {
  Now,
  Random,
  RouteRequest,
  RouteResult,
  PrefetchMessage,
  PrefetchQuery,
  PrefetchDb,
  HandleContext,
  WriteDb,
  Workers,
  WorkerContext,
  ReadDb,
  CompletionContext,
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

// One specifier for this module everywhere in the package: the sidecar
// and the handlers must load the same one.
export { worker } from "./worker.ts";
