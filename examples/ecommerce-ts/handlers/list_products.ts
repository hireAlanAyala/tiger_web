import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { price } from "./money.js";

// The products, or with `?q=` those whose name holds it: one action,
// as one method and path is one action.

// [route] .list_products
// match GET /products
// query q
export function route(req: RouteRequest): RouteResult | null {
  // q is extracted by the framework from // query annotation into req.params.
  return { data: { query: req.params.q || "" } };
}

// One query for both: the first products by id, or with a query the
// first whose name holds it. Never a deleted one. Descriptions are not
// shown here, so they are not read: fifty long ones would be more than
// a handler is given.

// [prefetch] .list_products
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    products: db.queryAll(
      `SELECT id, name, price_cents, inventory, version
       FROM products
       WHERE active = 1 AND (?1 = '' OR name LIKE '%' || ?1 || '%')
       ORDER BY id
       LIMIT 50`,
      ctx.data.query,
    ),
  };
}

// [handle] .list_products
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .list_products
export function render(ctx: RenderContext, page: Page): void {
  const products = ctx.prefetched.products as unknown[] | null;
  if (ctx.data.query) {
    if (!products || products.length === 0) { page.html('<div class="search-results">No results</div>'); return; }
    page.html(`<div class="search-results">${products.map((p: any) =>
      `<div class="card"><strong>${p.name}</strong> &mdash; ${price(p.price_cents)}</div>`
    ).join("")}</div>`); return;
  }
  if (!products || products.length === 0) { page.html('<div class="meta">No products</div>'); return; }
  page.html(products.map((p: any) =>
    `<div class="card"><strong>${p.name}</strong> &mdash; ${price(p.price_cents)}` +
    ` &mdash; inv: ${p.inventory} &mdash; v${p.version}</div>`
  ).join(""));
}
