import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc } from "tigerweb-node";

// [route] .get_product_inventory
// match GET /products/:id/inventory
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .get_product_inventory
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    product: db.query("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1", ctx.id),
  };
}

// [handle] .get_product_inventory
export function handle(ctx: HandleContext): string {
  if (!ctx.prefetched.product) return "not_found";
  if (!ctx.prefetched.product.active) return "not_found";
  return "ok";
}

// [render] .get_product_inventory
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html(`<div class="inventory">${esc(String(ctx.prefetched.product.inventory))}</div>`); return;
    case "not_found": page.html('<div class="error">Product not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
