// [route] .add_todo
// match POST /todos
func Route(req *kissly.Request) *AddTodo {
	return &AddTodo{Title: req.Param("title")}
}

// [prefetch] .add_todo
func Prefetch(ctx *kissly.PrefetchCtx, db *kissly.PrefetchDb) Prefetched {
	return Prefetched{Same: db.Query("SELECT id FROM todos WHERE title = ?1", ctx.Data.Title)}
}

// [handle] .add_todo
func Handle(ctx *kissly.HandleCtx, db *kissly.WriteDb) Status {
	if ctx.Prefetched.Same != nil {
		return Taken
	}
	db.Execute("INSERT INTO todos (title) VALUES (?1)", ctx.Data.Title)
	return Ok
}

// [render] .add_todo
func Render(ctx *kissly.RenderCtx) string {
	switch ctx.Status {
	case Ok:
		return "<p>Added.</p>"
	default:
		return "<p>Already on your list.</p>"
	}
}
