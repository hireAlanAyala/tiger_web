// [route] .add_todo
// match POST /todos
export function route(req: Request) {
  return { title: req.param("title") };
}

// [prefetch] .add_todo
export function prefetch(ctx: PrefetchCtx, db: PrefetchDb) {
  return { same: db.query("SELECT id FROM todos WHERE title = ?1", ctx.data.title) };
}

// [handle] .add_todo
export function handle(ctx: HandleCtx, db: WriteDb) {
  if (ctx.prefetched.same) return "taken";
  db.execute("INSERT INTO todos (title) VALUES (?1)", ctx.data.title);
  return "ok";
}

// [render] .add_todo
export function render(ctx: RenderCtx) {
  switch (ctx.status) {
    case "ok": return "<p>Added.</p>";
    case "taken": return "<p>Already on your list.</p>";
  }
}
