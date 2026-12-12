import type { RouteRequest, RouteResult, PrefetchMessage, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// [route] .list_products
// match GET /products
// query q
export function route(req: RouteRequest): RouteResult | null {
  // Reject if ?q= is present — search_products handles filtered queries.
  // q is extracted by the framework from // query annotation into req.params.
  if (req.params.q) return null;
  return {};
}

// [prefetch] .list_products
export function prefetch(_msg: PrefetchMessage, db: PrefetchDb) {
  return {
    products: db.queryAll("SELECT id, name, description, price_cents, inventory, version, active FROM products ORDER BY id LIMIT ?1", 50),
  };
}

// [handle] .list_products
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .list_products
export function render(ctx: RenderContext): string {
  const products = ctx.prefetched.products as unknown[] | null;
  if (!products || products.length === 0) return '<div class="meta">No products</div>';
  return products
    .filter((p: any) => p.active)
    .map((p: any) =>
      `<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)}` +
      ` &mdash; inv: ${esc(String(p.inventory))} &mdash; v${esc(String(p.version))}</div>`)
    .join("");
}
