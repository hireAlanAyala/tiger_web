import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, RenderContext, Page } from "tigerweb-node";

// The page: a form that adds an item, and the items. `// live` keeps it
// current: when anyone adds an item, every browser that has the page open
// is sent the new list.

// [route] .list_items
// match GET /
// live
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .list_items
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    items: db.queryAll("SELECT id, name FROM items ORDER BY created_at DESC, id LIMIT 50"),
  };
}

// [handle] .list_items
export function handle(_ctx: HandleContext): string {
  return "ok";
}

// [render] .list_items
export function render(ctx: RenderContext, page: Page): void {
  const items = ctx.prefetched.items as { id: string; name: string }[];
  const rows = items.map((item) => `<li id="item-${item.id}">${item.name}</li>`);
  page.html(`<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Items</title>
<style>
body { font: 1rem/1.5 system-ui, sans-serif; max-width: 36rem; margin: 2rem auto; padding: 0 1rem; }
input, button { font: inherit; padding: 0.3rem 0.6rem; }
</style>
</head>
<body>
<script type="kissly">
sig name = "";
sig message = "";
async function add() {
  await action.create_item(genId(), { name });
}
</script>
<h1>Items</h1>
<form onsubmit="add()">
  <label for="name">Name</label>
  <input id="name" autocomplete="off" value="{{name}}" oninput="name = this.value">
  <button>Add</button>
</form>
<p id="message" role="status">{{message}}</p>
<ul id="items">${rows.join("")}</ul>
${items.length === 0 ? `<p id="empty">No items yet.</p>` : ``}
</body>
</html>`);
}
