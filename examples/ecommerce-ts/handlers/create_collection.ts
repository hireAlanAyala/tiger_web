import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";
import { control_characters, name_length_max } from "./limits.js";

// [route] .create_collection
// match POST /collections
export function route(req: RouteRequest): RouteResult | null {
  const parsed = JSON.parse(req.body || "{}");
  if (parsed === null) return null;
  const name = parsed.name;
  if (typeof name !== "string" || name.length === 0) return null;
  if (name.length > name_length_max || control_characters.test(name)) return null;
  // The client names it: 32 lowercase hex digits (create_order.ts).
  const id = String(parsed.id || "");
  if (!/^[0-9a-f]{32}$/.test(id)) return null;
  return { id, data: { id, name } };
}

// [prefetch] .create_collection
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    existing: db.query("SELECT id FROM collections WHERE id = ?1", ctx.id),
  };
}

// [handle] .create_collection
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (ctx.prefetched.existing) return "version_conflict";
  db.execute(
    "INSERT INTO collections (id, name, active) VALUES (?1, ?2, ?3)",
    ctx.data.id, ctx.data.name, true,
  );
  return "ok";
}

// [render] .create_collection
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok": page.html("<div>Created</div>"); return;
    case "version_conflict": page.html('<div class="error">Collection already exists</div>'); return;
  }
  throw new Error("unreachable: " + ctx.status);
}
