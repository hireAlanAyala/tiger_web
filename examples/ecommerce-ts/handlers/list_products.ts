import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// The products, or with `?q=` those whose name holds it: one operation,
// as one method and path is one operation.

// [route] .list_products
// match GET /products
// query q
export function route(req: RouteRequest): RouteResult | null {
  // q is extracted by the framework from // query annotation into req.params.
  return { data: { query: req.params.q || "" } };
}

// One query for both: with no query, the first products by id; with
// one, the first active products whose name holds it.

// [prefetch] .list_products
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    products: db.queryAll(
      `SELECT id, name, description, price_cents, inventory, version, active
       FROM products
       WHERE ?1 = '' OR (active = 1 AND name LIKE '%' || ?1 || '%')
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
export function render(ctx: RenderContext): string {
  const products = ctx.prefetched.products as unknown[] | null;
  if (ctx.data.query) {
    if (!products || products.length === 0) return '<div class="search-results">No results</div>';
    return `<div class="search-results">${products.map((p: any) =>
      `<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)}</div>`
    ).join("")}</div>`;
  }
  if (!products || products.length === 0) return '<div class="meta">No products</div>';
  return products
    .filter((p: any) => p.active)
    .map((p: any) =>
      `<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)}` +
      ` &mdash; inv: ${esc(String(p.inventory))} &mdash; v${esc(String(p.version))}</div>`)
    .join("");
}
