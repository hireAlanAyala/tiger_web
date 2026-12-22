# Operations

An operation is one thing a user can do, like adding a todo.

If you've used other frameworks, it's an API route: a request comes in, and an answer goes back.

You give each operation a name that starts with a dot, like `.add_todo`. It's like naming a variable: call it anything you want.

An operation is made of four small functions, called phases. You mark each one with a comment that names its phase and its operation:

```text
// [handle] .add_todo
   ───┬──── ────┬────
      │         └── the operation
      └── the phase
```

Here's a whole operation at a glance:

```rust
// [route] .add_todo
// match POST /todos
fn a(req) { /* read the request */ }

// [prefetch] .add_todo
fn b(ctx, db) { /* query the database */ }

// [handle] .add_todo
fn c(ctx, db) { /* decide and save to the database */ }

// [render] .add_todo
fn d(ctx) { /* build the answer */ }
```

The shared name, `.add_todo`, chains the four functions together. Call it anything you like. The function names don't matter.

## Phases

Every operation moves through four phases. Each phase may do only certain things, so side effects happen only where they're safe.

**1. Route:** takes in the user's input and names the action the other phases carry out.

```rust
// [route] .add_todo
// match POST /todos
pub fn route(req: &Request) -> Option<AddTodo> {
    Some(AddTodo { title: req.param("title")?.to_string() })
}
```

**2. Prefetch:** runs queries on the database to get the data the action needs.

```rust
// [prefetch] .add_todo
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {
    Prefetched { same: db.query("SELECT id FROM todos WHERE title = ?1", &ctx.data.title) }
}
```

**3. Handle:** makes the decision, the same way every time, from that data alone.

```rust
// [handle] .add_todo
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    if ctx.prefetched.same.is_some() { return Status::Taken; }
    db.execute("INSERT INTO todos (title) VALUES (?1)", &ctx.data.title);
    Status::Ok
}
```

**4. Render:** controls what goes back to the user.

```rust
// [render] .add_todo
pub fn render(ctx: &RenderCtx) -> String {
    match ctx.status {
        Status::Ok => "<p>Added.</p>".into(),
        Status::Taken => "<p>That todo is already on your list.</p>".into(),
    }
}
```

!!! note "Notes"
    An operation's phases can live in any file.
