import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .delete_collection
// match DELETE /collections/:id
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .delete_collection
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    collection: db.query("SELECT id, name, active FROM collections WHERE id = ?1", ctx.id),
  };
}

// [handle] .delete_collection
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.collection) return "not_found";
  if (!ctx.prefetched.collection.active) return "not_found";
  db.execute("UPDATE collections SET active = ?2 WHERE id = ?1", ctx.id, false).expectRows(1);
  return "ok";
}

// [render] .delete_collection
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Deleted</div>"); return;
    case "not_found": page.html('<div class="error">Collection not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
