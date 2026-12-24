import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc } from "tigerweb-node";

// [route] .list_items
// match GET /
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .list_items
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    items: db.queryAll("SELECT id, name FROM items ORDER BY id LIMIT ?1", 50),
  };
}

// [handle] .list_items
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .list_items
export function render(ctx: RenderContext, page: Page): void {
  const items = ctx.prefetched.items as any[] | null;
  if (!items || items.length === 0) {
    page.html("<p>No items yet. POST / to create one.</p>");
    return;
  }
  page.html("<ul>" + items.map((i: any) => `<li>${esc(i.name)}</li>`).join("") + "</ul>");
}
