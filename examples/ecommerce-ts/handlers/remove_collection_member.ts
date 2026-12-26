import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .remove_collection_member
// match DELETE /collections/:id/members/:sub_id
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id, data: { product_id: req.params.sub_id } };
}

// [prefetch] .remove_collection_member
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    collection: db.query("SELECT id, name, active FROM collections WHERE id = ?1", ctx.id),
  };
}

// [handle] .remove_collection_member
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.collection) return "not_found";
  if (!ctx.prefetched.collection.active) return "not_found";
  db.execute(
    "UPDATE collection_members SET removed = 1 WHERE collection_id = ?1 AND product_id = ?2 AND removed = 0",
    ctx.id, ctx.data.product_id,
  ).expectRows("any");
  return "ok";
}

// [render] .remove_collection_member
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Removed</div>"); return;
    case "not_found": page.html('<div class="error">Collection not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
