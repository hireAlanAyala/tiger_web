import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// [route] .search_products
// match GET /products
// query q
export function route(req: RouteRequest): RouteResult | null {
  // q is extracted by the framework from // query annotation into req.params.
  const q = req.params.q || "";
  if (q.length === 0) return null;
  return { id: "0".repeat(32), data: { query: q } };
}

// [prefetch] .search_products
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  const q = String(ctx.data.query || "");
  return {
    results: db.queryAll("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE active = 1 AND name LIKE '%' || ?1 || '%' ORDER BY id LIMIT 50", q),
  };
}

// [handle] .search_products
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .search_products
export function render(ctx: RenderContext): string {
  const results = ctx.prefetched.results as unknown[] | null;
  if (!results || results.length === 0) return '<div class="search-results">No results</div>';
  return `<div class="search-results">${results.map((p: any) =>
    `<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)}</div>`
  ).join("")}</div>`;
}
