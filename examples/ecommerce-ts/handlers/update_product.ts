import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { worker } from "tigerweb-node";
import {
  control_characters, image_url_json_max, inventory_max, name_length_max, price_cents_max,
} from "./limits.js";

// [route] .update_product
// match PUT /products/:id
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const name = parsed.name;
  if (typeof name !== "string" || name.length === 0) return null;
  if (name.length > name_length_max) return null;
  const description = String(parsed.description || "");
  if (control_characters.test(name) || control_characters.test(description)) return null;
  // As create_product.ts: whole numbers, never below zero, and sent.
  const { price_cents, inventory } = parsed;
  if (!Number.isSafeInteger(price_cents) || price_cents < 0) return null;
  if (price_cents > price_cents_max) return null;
  if (!Number.isSafeInteger(inventory) || inventory < 0) return null;
  if (inventory > inventory_max) return null;
  const image_url = String(parsed.image_url || "");
  if (Buffer.byteLength(JSON.stringify(image_url)) > image_url_json_max) return null;
  return {
    id: req.params.id,
    data: {
      name,
      description,
      price_cents,
      inventory,
      version: Number(parsed.version ?? 1),
      image_url,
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
  // An edit does not bring a deleted product back.
  if (!ctx.prefetched.product.active) return "not_found";
  if (ctx.data.version !== ctx.prefetched.product.version) return "version_conflict";
  // An edit sets the values the user saw and changed, so these writes
  // are absolute, guarded by the version: an edit made on an older page
  // was refused just above.
  db.execute(
    "UPDATE products SET name = ?2, description = ?3, price_cents = ?4, inventory = ?5, version = ?6 WHERE id = ?1",
    ctx.id, ctx.data.name, ctx.data.description, ctx.data.price_cents, ctx.data.inventory, (ctx.prefetched.product.version as number) + 1,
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
