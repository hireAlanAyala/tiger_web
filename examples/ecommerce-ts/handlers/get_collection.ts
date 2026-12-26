import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";

// [route] .get_collection
// match GET /collections/:id
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .get_collection
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    collection: db.query("SELECT id, name, active FROM collections WHERE id = ?1", ctx.id),
  };
}

// [handle] .get_collection
export function handle(ctx: HandleContext): string {
  if (!ctx.prefetched.collection) return "not_found";
  if (!ctx.prefetched.collection.active) return "not_found";
  return "ok";
}

// [render] .get_collection
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html(`<div>Collection: ${ctx.prefetched.collection.name}</div>`); return;
    case "not_found": page.html('<div class="error">Collection not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
