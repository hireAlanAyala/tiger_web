// Make the thumbnail of a product's image.
// Dispatched by update_product when it is given an image:
// worker.process_image(product_id, { url }).

import type { WorkerContext, ReadDb } from "tigerweb-node";
import { operation } from "tigerweb-node";

// Stands in for the image service. It stops when the signal is aborted,
// as a client given the signal does.
const images = {
  async thumbnail(product_id: string, _url: string, options: { signal: AbortSignal }) {
    await new Promise((resolve) => setTimeout(resolve, 10));
    options.signal.throwIfAborted();
    return `https://cdn.example.com/${product_id}/thumb.jpg`;
  },
};

// [worker] .process_image
// timeout 2m
// failed .image_failed
export async function process_image(ctx: WorkerContext<{ url: string }>, db: ReadDb) {
  const product = await db.query("SELECT id FROM products WHERE id = ?1", ctx.id);
  if (!product) throw new Error(`product ${ctx.id} does not exist`);
  const thumbnail_url = await images.thumbnail(ctx.id, ctx.data.url, { signal: ctx.signal });
  operation.image_processed(ctx.id, { thumbnail_url, full_url: ctx.data.url });
}
