import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { assert, worker } from "tigerweb-node";

// The most products one order holds. A handle makes at most 21 writes,
// and an order makes two per product (its inventory, its line) and one
// more (the order): 10 × 2 + 1.
const order_products_max = 10;

const hex32 = /^[0-9a-f]{32}$/;

// The client names the order: its id is 32 lowercase hex digits it
// made up (a random UUID without dashes), so that sending the same
// order twice cannot place it twice. A request without one, or with
// items that are not products and positive whole quantities, is not an
// order and is refused here, before anything runs.
//
// One line per product: an order that lists a product twice is one
// line of the two quantities added. Each product's inventory is then
// checked against all of what the order takes of it, and written once.

// [route] .create_order
// match POST /orders
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const id = String(parsed.id || "");
  if (!hex32.test(id)) return null;
  if (!Array.isArray(parsed.items) || parsed.items.length === 0) return null;
  const quantities = new Map<string, number>();
  for (const item of parsed.items) {
    const product_id = item?.product_id;
    const quantity = item?.quantity;
    if (typeof product_id !== "string" || !hex32.test(product_id)) return null;
    if (!Number.isSafeInteger(quantity) || quantity <= 0) return null;
    const total = (quantities.get(product_id) ?? 0) + quantity;
    if (!Number.isSafeInteger(total)) return null;
    quantities.set(product_id, total);
  }
  const items = [...quantities].map(([product_id, quantity]) => ({ product_id, quantity }));
  return { id, data: { items } };
}

// The products of an order are one query with a list of ids, not one
// query per item: a prefetch declares the same queries on every
// request. The ids are one parameter, a JSON array that SQLite reads
// as a table (`json_each`); each is still looked up by the key's
// index. The parameter is made here from the route's data, so the
// server cannot make it itself and this prefetch is run to learn it
// (two round trips).

// [prefetch] .create_order
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  const items = ctx.data.items as Array<{ product_id: string; quantity: number }>;
  const ids = JSON.stringify(items.map(it => it.product_id));
  return {
    existing: db.query("SELECT id FROM orders WHERE id = ?1", ctx.id),
    products: db.queryAll(
      "SELECT id, name, price_cents, inventory, active FROM products WHERE id IN (SELECT value FROM json_each(?1))",
      ids,
    ),
  };
}

// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  const items = ctx.data.items as Array<{ product_id: string; quantity: number }>;
  const products = (ctx.prefetched as any).products as Array<any>;
  if (items.length > order_products_max) return "too_many_products";
  // Sent twice, or an id another order has. Whoever asks is told no more
  // than that: the order may be someone else's (get_order.ts).
  if (ctx.prefetched.existing) return "order_exists";

  // Build a lookup from id (hex string) to product row. The ecommerce-ts
  // schema stores `id BLOB(16)` but parameters bind as text, so SQLite
  // round-trips ids as 32-char hex strings. Phase 1 of the multi-language
  // sidecar plan adds a UUID type tag that formalises this — until then,
  // we rely on the implicit text round-trip.
  // What this handler relies on in the rows it was given: `route` made
  // one line per product, and a product's id is its key, so the query
  // returns at most one row for each. Only a bug breaks this (in the
  // query, the route, or the schema): it is asserted, and a failure
  // throws, applying nothing. A user's mistake is answered with a
  // status below, never with an assertion.
  assert(products.length <= items.length);
  const productById = new Map<string, any>();
  for (const p of products) productById.set(p.id, p);
  // No product's row twice.
  assert(productById.size === products.length);

  // Validate: all items map to an active product with sufficient inventory.
  let total = 0;
  for (const item of items) {
    const product = productById.get(item.product_id);
    if (!product || !product.active) return "not_found";
    if (product.inventory < item.quantity) return "insufficient_inventory";
    total += product.price_cents * item.quantity;
  }
  // Past 2^53 JavaScript no longer holds every whole number, and the
  // total would not be exactly what is charged.
  if (total > Number.MAX_SAFE_INTEGER) return "total_too_large";

  // Take the stock, relative to what the product holds: the check above
  // answers a user who asks for too much; the schema's
  // `product_inventory_not_negative` refuses an order that would take
  // stock below zero if that check were ever wrong, and nothing of the
  // order is saved.
  for (const item of items) {
    db.execute(
      "UPDATE products SET inventory = inventory - ?2, version = version + 1 WHERE id = ?1",
      item.product_id, item.quantity,
    ).expectRows(1);
  }

  // Create order, as whoever placed it (get_order.ts). Its first
  // charge's idempotency key is the order's id: the key of an attempt,
  // which a retry of an attempt whose outcome is not known sends again
  // (retry_payment.ts).
  db.execute(
    "INSERT INTO orders (id, total_cents, items_len, status, timeout_at, payment_status, charge_key, visitor, user_id) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?1, ?7, ?8)",
    ctx.id, total, items.length, "pending", 0, "charging", ctx.visitor, ctx.user,
  );

  // Create order items.
  for (const item of items) {
    const product = productById.get(item.product_id)!;
    db.execute(
      "INSERT INTO order_items (order_id, product_id, name, quantity, price_cents, line_total_cents) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      ctx.id, item.product_id, product.name, item.quantity, product.price_cents, product.price_cents * item.quantity,
    );
  }

  // The order and the request for its charge are saved together, in
  // one transaction and one log entry, or not at all: a request whose
  // handle asks for a worker is refused, nothing of it saved, when the
  // server cannot write its log. So a crash of the process leaves
  // neither without the other. A failure of the machine can: the
  // database and the log reach the disk separately, and the server
  // says so at its next start
  // (docs/internal/decision-wal-dispatch-crash.md). The charge itself
  // runs afterwards, in the charge_payment worker (charge_payment.ts).
  worker.charge_payment(ctx.id, { amount: total, key: ctx.id });

  return "ok";
}

// [render] .create_order
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Order created</div>"); return;
    case "order_exists": page.html('<div class="error">This order has already been placed</div>'); return;
    case "not_found": page.html('<div class="error">Product not found</div>'); return;
    case "insufficient_inventory": page.html('<div class="error">Insufficient inventory</div>'); return;
    case "total_too_large": page.html('<div class="error">The order\'s total is too large</div>'); return;
    case "too_many_products": page.html(`<div class="error">An order holds at most ${order_products_max} products</div>`); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
