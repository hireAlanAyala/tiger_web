import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { control_characters, inventory_max, name_length_max, price_cents_max } from "./limits.js";

// [route] .create_product
// match POST /products
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const name = parsed.name;
  if (typeof name !== "string" || name.length === 0) return null;
  if (name.length > name_length_max) return null;
  const description = String(parsed.description || "");
  if (control_characters.test(name) || control_characters.test(description)) return null;
  // The client names it: 32 lowercase hex digits (create_order.ts).
  const id = String(parsed.id || "");
  if (!/^[0-9a-f]{32}$/.test(id)) return null;
  // A price and a stock are whole numbers, never below zero: one that is
  // not, or is not sent, is no product, and is refused here. The schema
  // refuses one below zero too (`product_price_not_negative`), as the
  // backstop.
  const { price_cents, inventory } = parsed;
  if (!Number.isSafeInteger(price_cents) || price_cents < 0) return null;
  if (price_cents > price_cents_max) return null;
  if (!Number.isSafeInteger(inventory) || inventory < 0) return null;
  if (inventory > inventory_max) return null;
  return {
    id,
    data: {
      id, name,
      description,
      price_cents,
      inventory,
    },
  };
}

// [prefetch] .create_product
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    existing: db.query("SELECT id FROM products WHERE id = ?1", ctx.id),
  };
}

// [handle] .create_product
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (ctx.prefetched.existing) return "version_conflict";
  db.execute(
    "INSERT INTO products (id, name, description, price_cents, inventory, version, active) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    ctx.data.id, ctx.data.name, ctx.data.description, ctx.data.price_cents, ctx.data.inventory, 1, true,
  );
  return "ok";
}

// [render] .create_product
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html(""); return;
    case "version_conflict": page.html('<div class="error">Product already exists</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
