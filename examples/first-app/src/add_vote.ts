import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .add_vote
// match POST /items/:id/votes
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .add_vote
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    item: db.query("SELECT name FROM items WHERE id = ?1", ctx.id),
    vote: db.query("SELECT item_id FROM votes WHERE item_id = ?1 AND visitor = ?2", ctx.id, ctx.visitor),
  };
}

// [handle] .add_vote
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.item) return "not_found";
  if (ctx.prefetched.vote) return "already_voted";
  db.execute("INSERT INTO votes (item_id, visitor) VALUES (?1, ?2)", ctx.id, ctx.visitor);
  return "ok";
}

// [render] .add_vote
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok":
      page.sig({ message: `You voted for ${ctx.prefetched.item.name}.` });
      return;
    case "already_voted":
      page.sig({ message: `You have already voted for ${ctx.prefetched.item.name}.` });
      return;
    case "not_found":
      page.sig({ message: "That item is not there any more." });
      return;
  }
  throw new Error("unreachable: " + ctx.status);
}
