import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc, price } from "tigerweb-node";

// [route] .get_product
// match GET /products/:id
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .get_product
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    product: db.query("SELECT id, name, description, price_cents, inventory, version, active, image_status, thumbnail_url FROM products WHERE id = ?1", ctx.id),
  };
}

// [handle] .get_product
export function handle(ctx: HandleContext): string {
  if (!ctx.prefetched.product) return "not_found";
  if (!ctx.prefetched.product.active) return "not_found";
  return "ok";
}

// [render] .get_product
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": {
      const p = ctx.prefetched.product;
      page.html(`<div class="card"><strong>${esc(p.name)}</strong> &mdash; ${price(p.price_cents)}` +
        ` &mdash; inv: ${esc(String(p.inventory))} &mdash; v${esc(String(p.version))}` +
        (!p.active ? ` <span class="error">[inactive]</span>` : ``) +
        `<div class="meta">${esc(p.id)}</div>` +
        (p.description ? `<div class="meta">${esc(p.description)}</div>` : ``) +
        (p.image_status === "ready" ? `<img src="${esc(p.thumbnail_url)}" alt="">` : ``) +
        (p.image_status && p.image_status !== "ready" ? `<div class="meta">image: ${esc(p.image_status)}</div>` : ``) +
        `</div>`); return;
    }
    case "not_found":
      page.html('<div class="error">Product not found</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
