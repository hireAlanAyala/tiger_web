import type { RouteRequest, RouteResult, PrefetchMessage, PrefetchDb, HandleContext, WriteDb, RenderContext } from "tigerweb-node";
import { worker } from "tigerweb-node";

// [route] .create_order
// match POST /orders
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const items = parsed.items;
  if (!Array.isArray(items) || items.length === 0) return null;
  const id = String(parsed.id || "0".repeat(32));
  return { id, body: { id, items } };
}

// 2-RT capture requires a synchronous prefetch returning an object literal —
// the sidecar's runtime extraction reads `Object.entries(returnedValue)` to
// know what keys to ship rows back as. Async + dynamic keys (the previous
// shape, `queries[`product_${i}`] = await db.query(...)`) silently captured
// nothing because (a) the awaited query body wasn't observed before the
// Promise resolved and (b) the source-text regex doesn't match a bare
// `return queries;`. Rewriting as a single `IN (?, ?, …)` lookup gives the
// capture path one statically-named key (`products`), one SQL string, and
// one set of params — matching the 2-RT contract exactly.

// [prefetch] .create_order
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  const items = msg.body.items as Array<{ product_id: string; quantity: number }>;
  const ids = items.map(it => it.product_id);
  const placeholders = ids.map((_, i) => `?${i + 1}`).join(", ");
  return {
    products: db.queryAll(
      `SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id IN (${placeholders})`,
      ...ids,
    ),
  };
}

// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  const items = ctx.body.items as Array<{ product_id: string; quantity: number }>;
  const products = (ctx.prefetched as any).products as Array<any>;

  // Build a lookup from id (hex string) to product row. The ecommerce-ts
  // schema stores `id BLOB(16)` but parameters bind as text, so SQLite
  // round-trips ids as 32-char hex strings. Phase 1 of the multi-language
  // sidecar plan adds a UUID type tag that formalises this — until then,
  // we rely on the implicit text round-trip.
  const productById = new Map<string, any>();
  for (const p of products) productById.set(p.id, p);

  // Validate: all items map to an active product with sufficient inventory.
  let total = 0;
  for (const item of items) {
    const product = productById.get(item.product_id);
    if (!product || !product.active) return "not_found";
    if (product.inventory < item.quantity) return "insufficient_inventory";
    total += product.price_cents * item.quantity;
  }

  // Deduct inventory.
  for (const item of items) {
    const product = productById.get(item.product_id)!;
    db.execute(
      "UPDATE products SET inventory = ?2, version = ?3 WHERE id = ?1",
      item.product_id, product.inventory - item.quantity, product.version + 1,
    );
  }

  // Create order.
  db.execute(
    "INSERT INTO orders (id, total_cents, items_len, status, timeout_at, payment_status) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    ctx.body.id, total, items.length, "pending", 0, "charging",
  );

  // Create order items.
  for (const item of items) {
    const product = productById.get(item.product_id)!;
    db.execute(
      "INSERT INTO order_items (order_id, product_id, name, quantity, price_cents, line_total_cents) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      ctx.body.id, item.product_id, product.name, item.quantity, product.price_cents, product.price_cents * item.quantity,
    );
  }

  // The order is written and the charge is asked for together: both
  // are in one log entry, so there is no order without its charge and
  // no charge without its order. The charge itself runs afterwards, in
  // the charge_payment worker (charge_payment.ts).
  worker.charge_payment(ctx.body.id, { amount: total });

  return "ok";
}

// [render] .create_order
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "ok": return "<div>Order created</div>";
    case "not_found": return '<div class="error">Product not found</div>';
    case "insufficient_inventory": return '<div class="error">Insufficient inventory</div>';
  }
  throw new Error("unreachable: " + ctx.status);
}
