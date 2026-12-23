// A product's thumbnail is made: named by the process_image worker,
// operation.image_processed(product_id, { thumbnail_url, full_url }).

import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// [prefetch] .image_processed
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    product: db.query("SELECT image_status, image_url FROM products WHERE id = ?1", ctx.id),
  };
}

// Only the image the product still asks for is marked ready: an edit
// may have given it another since this one was dispatched
// (update_product.ts), whose own worker then records that one.

// [handle] .image_processed
export function handle(ctx: HandleContext, db: WriteDb): string {
  const product = ctx.prefetched.product;
  if (!product) return "not_found";
  if (product.image_status !== "processing") return "ignored";
  if (product.image_url !== ctx.data.full_url) return "ignored";
  db.execute("UPDATE products SET thumbnail_url = ?2, image_status = 'ready' WHERE id = ?1",
    ctx.id, ctx.data.thumbnail_url).expectRows(1);
  return "ok";
}
