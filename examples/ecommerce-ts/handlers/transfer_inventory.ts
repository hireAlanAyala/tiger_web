import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .transfer_inventory
// match POST /products/:id/transfer-inventory/:sub_id
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const quantity = parsed.quantity;
  if (!Number.isSafeInteger(quantity) || quantity <= 0) return null;
  return {
    id: req.params.id,
    data: { target_id: req.params.sub_id, quantity },
  };
}

// [prefetch] .transfer_inventory
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    source: db.query("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1", ctx.id),
    target: db.query("SELECT id, name, description, price_cents, inventory, version, active FROM products WHERE id = ?1", ctx.data.target_id),
  };
}

// [handle] .transfer_inventory
export function handle(ctx: HandleContext, db: WriteDb): string {
  const source = ctx.prefetched.source;
  const target = ctx.prefetched.target;
  if (!source || !target) return "not_found";
  if (!source.active || !target.active) return "not_found";
  const qty = ctx.data.quantity as number;
  // What a user can cause is answered here, from the row prefetched:
  // the source has too little.
  if (source.inventory < qty) return "insufficient_inventory";
  // The writes are relative: each says what changes, not the value
  // computed from the row read. The row is current (one mutation runs
  // at a time), so both give the same result here; written so, the
  // write stays right if this handler's check is ever wrong, and the
  // schema's `product_inventory_not_negative` refuses a source taken
  // below zero, rolling the whole transfer back.
  db.execute(
    "UPDATE products SET inventory = inventory - ?2, version = version + 1 WHERE id = ?1",
    ctx.id, qty,
  ).expectRows(1);
  db.execute(
    "UPDATE products SET inventory = inventory + ?2, version = version + 1 WHERE id = ?1",
    ctx.data.target_id, qty,
  ).expectRows(1);
  return "ok";
}

// [render] .transfer_inventory
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Transferred</div>"); return;
    case "not_found": page.html('<div class="error">Product not found</div>'); return;
    case "insufficient_inventory": page.html('<div class="error">Insufficient inventory</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
