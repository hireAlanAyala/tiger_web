# Crons: work on a schedule

A cron is an operation the server runs on its own, every so often,
instead of for a request. It reads with a `prefetch`, writes with a
`handle`, and may dispatch workers; its writes are saved and logged
like any request's. It has no route and no render: nobody asked for it,
and nobody is waiting for a page.

Use it to find work that is due and act on it: emails to send, orders
left unpaid, expired codes to delete.

## Writing one

```ts
// purge_login_codes.ts
import type { PrefetchContext, PrefetchDb, HandleContext, WriteDb } from "tigerweb-node";

// [cron] .purge_login_codes
// every 1m

// [prefetch] .purge_login_codes
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    expired: db.queryAll(
      "SELECT email FROM login_codes WHERE expires_at < ?1 ORDER BY expires_at, email LIMIT 16",
      ctx.now,
    ),
  };
}

// [handle] .purge_login_codes
export function handle(ctx: HandleContext, db: WriteDb): string {
  for (const code of ctx.prefetched.expired) {
    db.execute("DELETE FROM login_codes WHERE email = ?1", code.email).expectRows(1);
  }
  return "ok";
}
```

- `// [cron] .name` and, directly under it, `// every <number><unit>`.
  The unit is `s`, `m` or `h`, with no space: `30s`, `5m`, `1h`. From
  one second to 24 hours. Nothing else goes between them, or under
  `// every` before the next annotation or code: a comment there is
  refused (write it above `// [cron]`).
- The `[prefetch]` and `[handle]` of the operation, in the same file,
  each with its function under it: a cron's `[handle]` is what the cron
  does, so it cannot be skipped as a request's can.
  A cron has no `[route]`, no `[render]`, and is not a `[worker]`.
- At most 16 crons in a project. One cron can serve several kinds of
  work, each with its own query.
- TypeScript only, for now.

The build stops and says what is wrong for each of these.

## What a cron's prefetch may read

The server runs a cron's prefetch itself; the sidecar is called once,
for the handle. So each query's parameters must be values the server
has without a request: `ctx.now` exactly as it is, or a number.

Arithmetic on the time goes in the SQL, not in the parameter:

```ts
// Refused for a cron: the server cannot compute ctx.now - 86400000.
db.queryAll("SELECT id FROM orders WHERE created_at < ?1", ctx.now - 86_400_000)

// Accepted: the same, with the subtraction done by SQLite.
db.queryAll("SELECT id FROM orders WHERE created_at < ?1 - 86400000", ctx.now)
```

The prefetch's `ctx` has the operation, an id of zeros, empty `data`
and `now`. The handle's `ctx` is the same, with `prefetched`. `now` is the run's time
in milliseconds, the same in both.

## What it promises, and what it does not

- **A run gets its chance at least an interval after the last one
  ended.** The interval counts from the end of a run, not its start,
  so a cron slower than its interval does not run back to back. Under
  load a run can be later; never earlier.
- **Every cron runs shortly after every start** of the server. The
  schedule is not saved: a restart starts it again.
- **Missed runs are not made up.** A cron that could not start for a
  while runs once when it can, then waits its interval again.
- **It is not exactly once, and not a timer.** A run can fail and be
  tried again; a run that happened just before a restart happens again
  just after it. Something that must happen at a given time belongs in
  a table with a time column (`send_at`), and the cron queries it.
  Write the handle so that running it again does no harm: mark what it
  did in the same transaction.

## The batch pattern

A run takes a few rows that are due, marks them, and dispatches their
workers, all in one transaction. A handle has room for 21 writes and 4
worker dispatches, and at most 16 workers are out at once for the whole
server; a dispatch past either limit is refused with the whole run.
Take few rows and run often instead of many rows seldom:

```ts
// [cron] .send_due_emails
// every 15s

// [prefetch] .send_due_emails
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    due: db.queryAll(
      "SELECT id FROM emails WHERE status = 'due' AND send_at <= ?1 ORDER BY send_at LIMIT 4",
      ctx.now,
    ),
  };
}

// [handle] .send_due_emails
export function handle(ctx: HandleContext, db: WriteDb): string {
  for (const email of ctx.prefetched.due) {
    db.execute("UPDATE emails SET status = 'sending' WHERE id = ?1", email.id).expectRows(1);
    worker.send_email(email.id, {});
  }
  return "ok";
}
```

Most a cron can hand to workers, at 4 a run, if its workers keep up:

| every | runs a minute | dispatches a minute |
|---|---|---|
| 5s  | 12 | 48 |
| 15s | 4  | 16 |
| 1m  | 1  | 4  |
| 5m  | 0.2 | 0.8 |

Rows the run did not take stay due, and the next run takes them.

## When a run fails, or there is no room

- **It fails** when the handle throws, a query or a write fails, or the
  sidecar does not answer or goes away. Nothing it wrote is saved. The
  server logs a warning, and the next run waits the interval, then
  twice that after a second failure in a row, and so on, up to five
  minutes (or the interval, if that is longer). The first run that
  succeeds brings the wait back to the interval.
- **It is refused for room** when the server has no place for the
  workers it dispatched. Nothing is saved, a warning is logged, and the
  next run comes after the interval. This is not counted as a failure:
  the cron did nothing wrong.

The status a handle returns is only logged: there is no page to show
it on.

## One at a time

The server runs one cron at a time. When several are due, the one that
has waited longest goes first. A cron that writes waits its turn with
requests that write, and goes before the requests that wait. A run
takes one of the server's request slots while it runs.

## It needs a sidecar

Crons run in the sidecar. A server started without one runs none, and
says so once when it starts.
