import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .add_collection_member
// match POST /collections/:id/members
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const product_id = String(parsed.product_id || "");
  if (product_id.length !== 32) return null;
  return { id: req.params.id, data: { product_id } };
}

// [prefetch] .add_collection_member
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    collection: db.query("SELECT id, name, active FROM collections WHERE id = ?1", ctx.id),
    product: db.query("SELECT active FROM products WHERE id = ?1", ctx.data.product_id),
  };
}

// [handle] .add_collection_member
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.collection) return "not_found";
  if (!ctx.prefetched.collection.active) return "not_found";
  if (!ctx.prefetched.product) return "product_not_found";
  if (!ctx.prefetched.product.active) return "product_not_found";
  db.execute(
    "INSERT INTO collection_members (collection_id, product_id, removed) VALUES (?1, ?2, 0) ON CONFLICT(collection_id, product_id) DO UPDATE SET removed = 0",
    ctx.id, ctx.data.product_id,
  ).expectRows(1);
  return "ok";
}

// [render] .add_collection_member
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Added</div>"); return;
    case "not_found": page.html('<div class="error">Collection not found</div>'); return;
    case "product_not_found": page.html('<div class="error">Product not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
