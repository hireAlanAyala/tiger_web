# Workers: work that waits

A handler answers a request from what is already in the database. It
cannot wait for anything: no `await`, no call to another service. A
worker is where that work goes. The handler asks for it, the request is
answered, and the worker runs afterwards.

Charging a card, sending an email and resizing an image are the usual
cases.

## The three parts

```ts
// create_order.ts
import type { HandleContext, WriteDb } from "tigerweb-node";
import { worker } from "tigerweb-node";

// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  db.execute("INSERT INTO orders (id, total_cents, payment_status) VALUES (?1, ?2, 'charging')",
    ctx.id, total);
  worker.charge_payment(ctx.id, { amount: total });
  return "ok";
}
```

```ts
// charge_payment.ts
import type {
  CompletionContext, WriteDb, RenderContext, WorkerContext, ReadDb,
} from "tigerweb-node";

// [worker] .charge_payment
export async function charge_payment(ctx: WorkerContext<{ amount: number }>, db: ReadDb) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  const charge = await payments.charge(order.total_cents, { idempotencyKey: ctx.id });
  return { charge_id: charge.id };
}

// [handle] .charge_payment
export function handle(ctx: CompletionContext<{ charge_id: string }>, db: WriteDb): string {
  if (ctx.worker_failed) {
    db.execute("UPDATE orders SET payment_status = 'failed' WHERE id = ?1", ctx.id);
    return "failed";
  }
  db.execute("UPDATE orders SET payment_status = 'paid', charge_id = ?2 WHERE id = ?1",
    ctx.id, ctx.body.charge_id);
  return "ok";
}

// [render] .charge_payment
export function render(ctx: RenderContext): string {
  switch (ctx.status) {
    case "failed": return "";
    case "ok": return "";
  }
  return "";
}
```

1. **The call.** `worker` is imported from the SDK.
   `worker.charge_payment(id, body)` asks for the worker of that name.
   It returns nothing and does nothing yet: it is recorded together
   with the handler's writes. Either the order and the request for its
   charge are both saved, or neither is. If the handler throws, or one
   of its writes is refused, the request fails and the worker is never
   run.
2. **The worker**, `[worker] .charge_payment`: an `async` function. It
   may `await`, call other services, and read the database (`db.query`,
   `db.queryAll`). It cannot write. What it returns goes to the third
   part.
3. **Its handler**, `[handle] .charge_payment` in the same file: runs
   when the worker has ended, and writes the outcome. It is an
   ordinary `handle`: no `await`, writes through `db.execute`.

The worker's own file needs no `[route]` and no `[prefetch]`: nothing
requests it from outside.

## What each part is given

| | |
|---|---|
| `worker.<name>(id, body)` | `id`: the 32 hex characters of the thing the work is about (the order). `body`: an object, sent as JSON. Optional |
| The worker's `ctx` | `ctx.id` and `ctx.body`: what the call passed |
| The handler's `ctx` | `ctx.id`: the same id, whatever happened to the worker. `ctx.worker_failed`: a boolean. `ctx.body`: what the worker returned, or `{}` when it failed |

## A worker can fail, and the handler must say what happens then

`ctx.worker_failed` is true when the worker threw, when it returned
more than fits, and when it did not answer within 30 seconds. The build
refuses a worker's handler that never reads `ctx.worker_failed`: an
order whose charge failed must not be left looking as if nothing
happened.

What the worker threw is written to the server's log. It is not passed
to the handler.

## Rules

- **A worker can run more than once.** If the server stops after the
  worker called the payment service and before its result was saved,
  the worker runs again at the next start. If the process running your
  code stops while a worker is running (a crash, or `tiger-web dev`
  reloading your change), the server gives that worker to the new
  process: up to three runs in all, then it counts as failed. Make the
  call it makes safe to repeat: pass the id as the idempotency key, as
  above. A worker that had finished is never run again because that
  process restarted.
- **The handler can run more than once too**, with the same result.
  Write so that the second time changes nothing (`WHERE id = ?1 AND
  payment_status != 'paid'`).
- **A handler that cannot finish ends the work.** If the worker's
  handler throws it is tried again, three times in all. If the
  database refuses one of its writes it is not tried again: the same
  write would be refused the same way. Either way the server then
  writes a warning to its log (`worker dispatch dead`) and stops. The
  row stays as the first handler left it (`'charging'`), which is why
  that first write is worth making.
- **The build knows the names.** `worker.charge_paymnet(...)` with no
  `[worker] .charge_paymnet` is a build error.
- **The call is written in the `handle` that makes it.** Not in a
  helper function, not in `route`, `prefetch`, `render` or a worker,
  and `worker` cannot be renamed, passed to a function or stored. Each
  of those is a build error. That is what lets the build, and you, see
  every worker a handler can start by reading the handler. It also
  means `worker` is a taken name in handler files: call your own
  variables something else.
- **What you pass is taken when you call.** Changing the object
  afterwards does not change what the worker receives.
- **A worker's handler can dispatch the next worker**, the same way.

## When the server cannot write its log

The server records every dispatch in its log (`<db>.wal`), which is how
a worker that had not finished runs again after a restart. If a write
to that file fails (a full disk is the usual reason) the server keeps
serving and your workers keep running, but until you restart it:

- a worker that has not finished when the server stops is not run
  again, and its row stays as the first handler left it (`'charging'`);
- a worker that was dispatched before the failure and finished after
  it runs once more after the restart.

The server's log output says so when it happens (`write failed ... the
server keeps running without its log`) and repeats `running without
the log since op ...` with counts for as long as it lasts. Watch for
those two lines; free the disk and restart the server.

## Limits

| | |
|---|---|
| Calls to `worker` in one `handle` | 4 |
| `body`, as JSON | 4080 bytes |
| What a worker returns, as JSON | 4096 bytes |
| A worker's SQL | 4096 bytes per query |
| Queries by one worker | 64 |
| Time a worker has | 30 seconds |
| Workers waiting or running at once | 16. Past that, the request whose handler asks for one more is refused (503) and nothing of it is saved |

Past the first two the call throws, in the handler that made it.

## Watching it work

The example shop does all of this (`examples/ecommerce-ts`): creating
an order dispatches `charge_payment`, completing one dispatches
`send_order_email`, and giving a product an image dispatches
`process_image`.

```
POST /orders                      {"id": "...", "items": [...]}
GET  /orders/<id>                 ... payment: charging
GET  /orders/<id>                 ... payment: paid (ch_...)
```
