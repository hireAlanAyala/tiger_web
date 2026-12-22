// [route] .add_todo
// match POST /todos
bool route(const Request *req, AddTodo *out) {
    return req_param(req, "title", out->title, sizeof out->title);
}

// [prefetch] .add_todo
void prefetch(const PrefetchCtx *ctx, PrefetchDb *db, Prefetched *out) {
    out->same = db_query(db, "SELECT id FROM todos WHERE title = ?1", ctx->data.title);
}

// [handle] .add_todo
Status handle(const HandleCtx *ctx, WriteDb *db) {
    if (ctx->prefetched.same.found) return STATUS_TAKEN;
    db_execute(db, "INSERT INTO todos (title) VALUES (?1)", ctx->data.title);
    return STATUS_OK;
}

// [render] .add_todo
const char *render(const RenderCtx *ctx) {
    switch (ctx->status) {
    case STATUS_OK: return "<p>Added.</p>";
    case STATUS_TAKEN: return "<p>Already on your list.</p>";
    }
}
