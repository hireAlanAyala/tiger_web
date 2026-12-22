# [route] .add_todo
# match POST /todos
def route(req):
    return AddTodo(title=req.param("title"))

# [prefetch] .add_todo
def prefetch(ctx, db):
    return Prefetched(same=db.query("SELECT id FROM todos WHERE title = ?1", ctx.data.title))

# [handle] .add_todo
def handle(ctx, db):
    if ctx.prefetched.same:
        return Status.TAKEN
    db.execute("INSERT INTO todos (title) VALUES (?1)", ctx.data.title)
    return Status.OK

# [render] .add_todo
def render(ctx):
    match ctx.status:
        case Status.OK: return "<p>Added.</p>"
        case Status.TAKEN: return "<p>Already on your list.</p>"
