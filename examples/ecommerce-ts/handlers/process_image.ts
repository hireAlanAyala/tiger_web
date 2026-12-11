// Make the thumbnail of a product's image.
// Dispatched by update_product when it is given an image:
// worker.process_image(product_id, { url }).

import type { CompletionContext, WriteDb, RenderContext, WorkerContext, ReadDb } from "tigerweb-node";

// [worker] .process_image
// timeout 2m
export async function process_image(ctx: WorkerContext<{ url: string }>, db: ReadDb) {
  const product = await db.query("SELECT id FROM products WHERE id = ?1", ctx.id);
  if (!product) throw new Error(`product ${ctx.id} does not exist`);

  // Stands in for the image service.
  await new Promise(resolve => setTimeout(resolve, 10));

  return {
    thumbnail_url: `https://cdn.example.com/${ctx.id}/thumb.jpg`,
    full_url: ctx.body.url,
  };
}

// [handle] .process_image
export function handle(
  ctx: CompletionContext<{ thumbnail_url: string; full_url: string }>, db: WriteDb,
): string {
  if (ctx.worker_failed) {
    db.execute("UPDATE products SET image_status = 'failed' WHERE id = ?1 AND image_status != 'failed'", ctx.id);
    return "failed";
  }
  db.execute(
    "UPDATE products SET thumbnail_url = ?2, image_url = ?3, image_status = 'ready' WHERE id = ?1",
    ctx.id, ctx.body.thumbnail_url, ctx.body.full_url);
  return "ok";
}

// [render] .process_image
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "failed": return "";
    case "ok": return "";
  }
  throw new Error("unreachable: " + ctx.status);
}
