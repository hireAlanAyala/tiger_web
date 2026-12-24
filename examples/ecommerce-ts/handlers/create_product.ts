import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .create_product
// match POST /products
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const name = String(parsed.name || "");
  if (name.length === 0) return null;
  // The client names it: 32 lowercase hex digits (create_order.ts).
  const id = String(parsed.id || "");
  if (!/^[0-9a-f]{32}$/.test(id)) return null;
  // A price and a stock are whole numbers, never below zero: one that is
  // not is not a product, and is refused here. The schema refuses them
  // too (`product_price_not_negative`), as the backstop.
  const price_cents = parsed.price_cents ?? 0;
  const inventory = parsed.inventory ?? 0;
  if (!Number.isSafeInteger(price_cents) || price_cents < 0) return null;
  if (!Number.isSafeInteger(inventory) || inventory < 0) return null;
  return {
    id,
    data: {
      id, name,
      description: String(parsed.description || ""),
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
    ctx.data.id, ctx.data.name, ctx.data.description || "", ctx.data.price_cents || 0, ctx.data.inventory || 0, 1, true,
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
