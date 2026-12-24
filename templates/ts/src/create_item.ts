import type { RouteRequest, RouteResult, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

const hex32 = /^[0-9a-f]{32}$/;

// The client names the item: its id is 32 lowercase hex digits it made
// up (a random UUID without dashes), so that sending the same item
// twice cannot create it twice. A request without one is not an item
// and is refused here, before anything runs.

// [route] .create_item
// match POST /
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  const name = String(parsed.name || "");
  if (!name) return null;
  const id = String(parsed.id || "");
  if (!hex32.test(id)) return null;
  return { id, data: { name } };
}

// [prefetch] .create_item
export function prefetch() { return {}; }

// [handle] .create_item
export function handle(ctx: HandleContext, db: WriteDb): string {
  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", ctx.id, ctx.data.name)
    .expectRows("any");
  return "ok";
}

// [render] .create_item
export function render(_ctx: RenderContext, page: Page): void {
  page.html("<p>Created.</p>");
}
