//! Project tests: the two actions and the table the tests' project has in
//! place of the scaffold's own (`project_tests.project_scaffold`).
//!
//! The scaffold's page is for a browser: it is live, its form calls an
//! action, and that action answers in signals, which only the page's
//! script can carry. Most of these tests ask by plain HTTP, and compare a
//! page's bytes or a table's rows, so their project reads and writes
//! `items` with markup alone. What `tiger-web new` writes is tested as it
//! is, in a browser, by `project_tests_first_app.zig`.

pub const schema =
    \\CREATE TABLE IF NOT EXISTS items (
    \\  id TEXT PRIMARY KEY,
    \\  name TEXT NOT NULL
    \\);
    \\
;

pub const create_item =
    \\import type {
    \\  RouteRequest, RouteResult, HandleContext, WriteDb, RenderContext, Page,
    \\} from "tigerweb-node";
    \\
    \\const hex32 = /^[0-9a-f]{32}$/;
    \\
    \\// The client names the item: its id is 32 lowercase hex digits it made
    \\// up (a random UUID without dashes), so that sending the same item
    \\// twice cannot create it twice. A request without one is not an item
    \\// and is refused here, before anything runs.
    \\
    \\// [route] .create_item
    \\// match POST /
    \\export function route(req: RouteRequest): RouteResult | null {
    \\  const parsed = JSON.parse(req.body || "{}");
    \\  const name = String(parsed.name || "");
    \\  if (!name) return null;
    \\  const id = String(parsed.id || "");
    \\  if (!hex32.test(id)) return null;
    \\  return { id, data: { name } };
    \\}
    \\
    \\// [prefetch] .create_item
    \\export function prefetch() { return {}; }
    \\
    \\// [handle] .create_item
    \\export function handle(ctx: HandleContext, db: WriteDb): string {
    \\  db.execute("INSERT OR IGNORE INTO items (id, name) VALUES (?1, ?2)", ctx.id, ctx.data.name)
    \\    .expectRows("any");
    \\  return "ok";
    \\}
    \\
    \\// [render] .create_item
    \\export function render(_ctx: RenderContext, page: Page): void {
    \\  page.html("<p>Created.</p>");
    \\}
    \\
;

pub const list_items =
    \\import type {
    \\  RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext,
    \\  RenderContext, Page,
    \\} from "tigerweb-node";
    \\
    \\// [route] .list_items
    \\// match GET /
    \\export function route(_req: RouteRequest): RouteResult | null {
    \\  return {};
    \\}
    \\
    \\// [prefetch] .list_items
    \\export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
    \\  return {
    \\    items: db.queryAll("SELECT id, name FROM items ORDER BY id LIMIT ?1", 50),
    \\  };
    \\}
    \\
    \\// [handle] .list_items
    \\export function handle(_ctx: HandleContext): string {
    \\  return "ok";
    \\}
    \\
    \\// [render] .list_items
    \\export function render(ctx: RenderContext, page: Page): void {
    \\  const items = ctx.prefetched.items as any[] | null;
    \\  if (!items || items.length === 0) {
    \\    page.html("<p>No items yet. POST / to create one.</p>");
    \\    return;
    \\  }
    \\  page.html("<ul>" + items.map((i: any) => `<li>${i.name}</li>`).join("") + "</ul>");
    \\}
    \\
;
