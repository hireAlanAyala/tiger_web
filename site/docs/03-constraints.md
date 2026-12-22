# Constraints

Here's `.add_todo` again. Each phase can do only one thing.

**Route** only reads the request.

```rust
// [route] .add_todo
// match POST /todos
pub fn route(req: &Request) -> Option<AddTodo> {  // ← the request
    Some(AddTodo { title: req.param("title")?.to_string() })
}
```

**Prefetch** is the only phase that reads the database.

```rust
// [prefetch] .add_todo
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {  // ← reads
    Prefetched { same: db.query("SELECT id FROM todos WHERE title = ?1", &ctx.data.title) }
}
```

**Handle** is the only phase that saves to the database. Everything it saves goes in together, or not at all.

```rust
// [handle] .add_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {  // ← saves
    if ctx.prefetched.same.is_some() { return Status::Taken; }
    db.execute("INSERT INTO todos (title) VALUES (?1)", &ctx.data.title);
    Status::Ok
}
```

**Render** only builds the answer.

```rust
// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> String {  // ← the answer
    match ctx.status {
        Status::Ok => "<p>Added.</p>".into(),
        Status::Taken => "<p>That todo is already on your list.</p>".into(),
    }
}
```

Kissly checks these limits when it builds, so code that breaks one never runs.

The result: every phase of an operation is a pure function. Given the same input, it gives the same output and touches nothing else, so you can test each one on its own.

Kissly runs the side effects between the phases, and safely passes the data from one phase to the next. Programmers have chased this for decades, and until now it has been a discipline you had to keep by hand.

## What this allows

- **Exact playback:** Kissly keeps every phase's inputs and outputs, so any request can be played back exactly and inspected.
- **Testing without a database:** give the handle phase some rows and check what it decides.
- **Bug hunting at scale:** Kissly can run your code against simulated user inputs millions of times, because none of it touches the real world.
- **Checks before you run:** Kissly knows every query an operation will make, so it can check them when it builds.
- **And more.**
