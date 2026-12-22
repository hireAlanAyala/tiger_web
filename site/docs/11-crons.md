# Crons

A cron is an operation that runs on a schedule instead of on a request:

```rust
// [cron] .clear_done_todos
// every 1d

// [prefetch] .clear_done_todos
pub fn prefetch(ctx: &PrefetchCtx, db: &PrefetchDb) -> Prefetched {
    Prefetched { done: db.query_all("SELECT id FROM todos WHERE done = 1 LIMIT 100") }
}

// [handle] .clear_done_todos
pub fn handle(ctx: &HandleCtx, db: &mut WriteDb) -> Status {
    for todo in &ctx.prefetched.done {
        db.execute("DELETE FROM todos WHERE id = ?1", todo.id);
    }
    Status::Ok
}
```

It has a prefetch and a handle like any other operation, so it's pure, recorded and testable too. `// every` sets how often it runs, from once a second to once a day.
