// [route] .add_todo
// match POST /todos
pub fn route(req: &Request) -> Option<AddTodo> {
    Some(AddTodo { title: req.param("title")?.to_string() })
}

// [prefetch] .add_todo
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {
    Prefetched { same: db.query("SELECT id FROM todos WHERE title = ?1", &ctx.data.title) }
}

// [handle] .add_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    if ctx.prefetched.same.is_some() { return Status::Taken; }
    db.execute("INSERT INTO todos (title) VALUES (?1)", &ctx.data.title);
    Status::Ok
}

// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> String {
    match ctx.status {
        Status::Ok => "<p>Added.</p>".into(),
        Status::Taken => "<p>Already on your list.</p>".into(),
    }
}
