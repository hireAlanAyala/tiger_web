// The process_image worker failed: `// failed .image_failed`. The
// product's image is marked failed, if it is still the one the worker
// was dispatched for; an edit gives it another try.

import type {
  PrefetchMessage, PrefetchDb, HandleContext, WriteDb, WorkerFailure,
} from "tigerweb-node";

// [prefetch] .image_failed
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  return {
    product: db.query("SELECT image_status, image_url FROM products WHERE id = ?1", msg.id),
  };
}

// [handle] .image_failed
export function handle(ctx: HandleContext, db: WriteDb): string {
  const failure = ctx.body as WorkerFailure<{ url: string }>;
  const product = ctx.prefetched.product;
  if (!product) return "not_found";
  if (product.image_status !== "processing") return "ignored";
  if (product.image_url !== failure.data.url) return "ignored";
  db.execute("UPDATE products SET image_status = 'failed' WHERE id = ?1", ctx.id);
  return "ok";
}
