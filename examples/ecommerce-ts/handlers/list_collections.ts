import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";
import { esc } from "tigerweb-node";

// [route] .list_collections
// match GET /collections
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .list_collections
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    collections: db.queryAll("SELECT id, name, active FROM collections WHERE active = 1 ORDER BY id LIMIT ?1", 50),
  };
}

// [handle] .list_collections
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .list_collections
export function render(ctx: RenderContext, page: Page): void {
  const items = ctx.prefetched.collections as unknown[] | null;
  if (!items || items.length === 0) { page.html("<div>No collections</div>"); return; }
  page.html(items.map((c: any) => `<div class="card">${esc(c.name)}</div>`).join(""));
}
