import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .delete_product
// match DELETE /products/:id
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .delete_product
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    product: db.query("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1", ctx.id),
  };
}

// [handle] .delete_product
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.product) return "not_found";
  if (!ctx.prefetched.product.active) return "not_found";
  db.execute(
    "UPDATE products SET active = ?2 WHERE id = ?1",
    ctx.id, false,
  ).expectRows(1);
  return "ok";
}

// [render] .delete_product
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html('<div class="product">Deleted</div>'); return;
    case "not_found": page.html('<div class="error">Product not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
