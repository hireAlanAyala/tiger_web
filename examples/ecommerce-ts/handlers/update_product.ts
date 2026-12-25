import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { worker } from "tigerweb-node";

// [route] .update_product
// match PUT /products/:id
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const name = String(parsed.name || "");
  if (name.length === 0) return null;
  // As create_product.ts: whole numbers, never below zero.
  const price_cents = parsed.price_cents ?? 0;
  const inventory = parsed.inventory ?? 0;
  if (!Number.isSafeInteger(price_cents) || price_cents < 0) return null;
  if (!Number.isSafeInteger(inventory) || inventory < 0) return null;
  return {
    id: req.params.id,
    data: {
      name,
      description: String(parsed.description || ""),
      price_cents,
      inventory,
      version: Number(parsed.version ?? 1),
      image_url: String(parsed.image_url || ""),
    },
  };
}

// [prefetch] .update_product
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    product: db.query("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1", ctx.id),
  };
}

// [handle] .update_product
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.product) return "not_found";
  if (ctx.data.version !== ctx.prefetched.product.version) return "version_conflict";
  // An edit sets the values the user saw and changed, so these writes
  // are absolute, guarded by the version: an edit made on an older page
  // was refused just above.
  db.execute(
    "UPDATE products SET name = ?2, description = ?3, price_cents = ?4, inventory = ?5, version = ?6, active = ?7 WHERE id = ?1",
    ctx.id, ctx.data.name, ctx.data.description || "", ctx.data.price_cents || 0, ctx.data.inventory || 0, (ctx.prefetched.product.version as number) + 1, true,
  ).expectRows(1);
  // A new image is made into a thumbnail afterwards (process_image.ts).
  // The product names the image it asks for: the worker's action
  // records the thumbnail only of that one, so an edit that gives
  // another image before the first is done is not undone by it.
  if (ctx.data.image_url) {
    db.execute("UPDATE products SET image_url = ?2, image_status = 'processing' WHERE id = ?1",
      ctx.id, ctx.data.image_url).expectRows(1);
    worker.process_image(ctx.id, { url: ctx.data.image_url });
  }
  return "ok";
}

// [render] .update_product
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html('<div class="product">Updated</div>'); return;
    case "not_found": page.html('<div class="error">Product not found</div>'); return;
    case "version_conflict": page.html('<div class="error">Version conflict</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
