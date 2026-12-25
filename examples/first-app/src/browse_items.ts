import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";

// Every item, newest first, 20 to a page. A page is asked for by the last
// item of the page before it: when it was made, and its id. With neither,
// the first page: everything made before the greatest number there is.

// [route] .browse_items
// match GET /browse
// query before
// query before_id
export function route(req: RouteRequest): RouteResult | null {
  return {
    data: {
      before: req.params.before || "9007199254740991",
      before_id: req.params.before_id || "",
    },
  };
}

// One more than a page holds: whether it is there says whether there is a
// next page.

// [prefetch] .browse_items
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    items: db.queryAll(
      `SELECT id, name, created_at FROM items
       WHERE (created_at, id) < (?1, ?2)
       ORDER BY created_at DESC, id DESC
       LIMIT 21`,
      ctx.data.before, ctx.data.before_id,
    ),
  };
}

// [handle] .browse_items
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .browse_items
export function render(ctx: RenderContext, page: Page): void {
  const found = ctx.prefetched.items as { id: string; name: string; created_at: number }[];
  const items = found.slice(0, 20);
  const last = items[items.length - 1];
  const next = found.length > 20
    ? `<p><a id="next" href="/browse?before=${last.created_at}&before_id=${last.id}">Older items</a></p>`
    : ``;
  page.html(`<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>All items</title>
</head>
<body>
<h1>All items</h1>
<ul>${items.map((item) => `<li>${item.name}</li>`).join("")}</ul>
${next}
</body>
</html>`);
}
