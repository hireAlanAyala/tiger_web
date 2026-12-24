# Crons

A cron is an operation that runs on a schedule instead of on a request:

```ts
// [cron] .clear_done_todos
// every 24h

// [prefetch] .clear_done_todos
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return { done: db.queryAll("SELECT id FROM todos WHERE done = 1 ORDER BY id LIMIT 16") };
}

// [handle] .clear_done_todos
export function handle(ctx: HandleContext, db: WriteDb): string {
  for (const todo of ctx.prefetched.done) {
    db.execute("DELETE FROM todos WHERE id = ?1", todo.id).expectRows(1);
  }
  return "ok";
}
```

It has a prefetch and a handle like any other operation, in the same file as its `// [cron]`, so it's pure and testable too. `// every` sets how often it runs, in `s`, `m` or `h`, from once a second to once a day. A handle saves at most 21 rows, so a cron takes its work in batches: the `LIMIT 16` here, and the next run takes the rest.

The schedule starts again when the server does, and a missed run isn't made up: something that must happen at a given time belongs in a table with a time column, which the cron queries.
