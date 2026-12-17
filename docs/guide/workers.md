# Workers: work that waits

A handler answers a request from what is already in the database. It
cannot wait for anything: no `await`, no call to another service (the
build refuses an `async` route, prefetch, handle or render). A worker
is where that work goes. The handler asks for it, the request is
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
import type { CompletionContext, WriteDb, WorkerContext, ReadDb } from "tigerweb-node";

// [worker] .charge_payment
export async function charge_payment(ctx: WorkerContext<{ amount: number }>, db: ReadDb) {
  const order = await db.query("SELECT total_cents FROM orders WHERE id = ?1", ctx.id);
  const charge = await payments.charge(order.total_cents, { idempotencyKey: ctx.id });
  return { charge_id: charge.id };
}

// [handle] .charge_payment
export function handle(ctx: CompletionContext<{ charge_id: string }>, db: WriteDb): string {
  switch (ctx.outcome) {
    case "returned":
      db.execute("UPDATE orders SET payment_status = 'paid', charge_id = ?2 WHERE id = ?1",
        ctx.id, ctx.body.charge_id);
      return "ok";
    case "failed":
    case "no_answer":
      // Not "failed": the charge may have gone through all the same
      // ("What a failure does not tell you", below).
      db.execute("UPDATE orders SET payment_status = 'unknown' WHERE id = ?1 AND payment_status = 'charging'", ctx.id);
      return "failed";
  }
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
3. **Its handler**, `[handle] .charge_payment`, here in the same file:
   runs when the worker has ended, and writes the outcome. It is an
   ordinary `handle`: no `await`, writes through `db.execute`. A
   worker's handler cannot be skipped: a request's `[handle]` may be
   written with no function under it, but a worker's commits what the
   worker returned, and the build refuses one with no function.

Workers are written in TypeScript; the build refuses a `[worker]` in a
Zig file. The worker's operation has no `[route]`, `[prefetch]` or
`[render]`, and the build refuses one: nothing requests it from
outside, and no browser waits for its handler, since the request that
asked for the worker was answered long before. A page that shows the order sees the
payment because the handler's writes are saved; make that page
[live](live-partial-updates.md) and it is sent again when they are.

## What each part is given

| | |
|---|---|
| `worker.<name>(id, body)` | `id`: the 32 hex characters of the thing the work is about (the order). `body`: an object, sent as JSON. Optional |
| The worker's `ctx` | `ctx.id` and `ctx.body`: what the call passed. No `now` and no `random`: a worker runs outside any operation, and may read the clock and use the platform's randomness |
| The handler's `ctx` | `ctx.id`: the same id, whatever happened to the worker. `ctx.outcome`: how the worker ended, `"returned"`, `"failed"` or `"no_answer"` (next section). `ctx.body`: what the worker returned; only when `ctx.outcome` is `"returned"`. `ctx.now`: the time of this completion, in milliseconds, taken when it runs; not the time of the request that asked for the worker ([`now`](prefetch.md#the-time-now)). `ctx.random`: this completion's own ([`random`](prefetch.md#randomness-random)) |

## A worker can fail, and the handler must say what happens then

`ctx.outcome` is one of three strings:

- `"returned"`: the worker returned, and `ctx.body` is what it
  returned.
- `"failed"`: the worker threw, or returned something the framework
  could not take: more than 4096 bytes, or after asking more than 64
  queries.
- `"no_answer"`: the worker did not answer within its time limit (next
  section), or the process running it stopped on each of its three
  runs (Rules, below).

The build refuses a worker's handler that does not test all three, with
a `case` or a comparison (`ctx.outcome === "failed"`); returning
`"failed"` as a status is not a test of the outcome. A `switch` with a
`case` for each, as above, is the way to write it: an
order whose charge failed must not be left looking as if nothing
happened. The build also refuses `ctx.worker_failed`, the boolean that
`ctx.outcome` replaced.

`ctx.body` exists only for `"returned"`. Reading it after any other
outcome throws: the handler fails and writes nothing ("A handler that
cannot finish ends the work", below), instead of writing an empty value
into your row.

What the worker threw is written to the server's log. It is not passed
to the handler.

### What a failure does not tell you

- **Neither `"failed"` nor `"no_answer"` means nothing happened
  outside.** A worker that threw may have thrown after the payment
  service took the money.
- **After `"no_answer"` the worker may still be running**, and its
  effect may land after its handler has run (next section).
- **A worker can run more than once** (Rules, below), so its effect can
  happen more than once unless the service it calls can tell a repeat
  ("Naming what the worker does").
- **A second completion can follow a machine failure.** If the machine
  fails (power, kernel) after a worker's handler ran, the server's
  record of it can be lost while its writes are kept. The worker then
  runs again at the next start, and its handler is told how that run
  ended, a second time.

So write the handler of a failure to leave the row in a state you can
check later against the service, as `unknown` above, and make every
handler safe to run twice: `AND payment_status = 'charging'` keeps a
second, failed run from overwriting `paid`.

## How long a worker may run

A worker has 30 seconds to answer, unless it says otherwise. To give it
more or less, write a `timeout` line directly under its annotation,
before the function:

```ts
// [worker] .process_image
// timeout 2m
export async function process_image(ctx: WorkerContext<{ url: string }>, db: ReadDb) {
```

A whole number and its unit, `s` for seconds or `m` for minutes, with
no space between them: `// timeout 45s`, `// timeout 5m`. From 1 second
to 10 minutes. The build refuses anything else (`500ms`, `1.5m`, `2h`,
`0s`, `11m`), a second `timeout` for the same worker, and a `timeout`
on a route, prefetch, handle or render: those have one limit, 5
seconds, which you cannot change. Work that takes longer than that
belongs in a worker. Between a worker's annotation and its function
only `// timeout` may stand: the build refuses any other comment there,
and says to write it above the annotation.

The clock starts when the server hands the worker to your process, and
each run starts it again. When the time is up, the server stops
waiting: the worker's handler runs with `ctx.outcome` `"no_answer"`,
and the worker is not run again. Your worker function is not stopped:
JavaScript cannot interrupt a function that is running. It carries on
in its process, and anything it sends afterwards (a query, its result)
is refused.

So `"no_answer"` means "no result arrived in time", not "the work did
not happen". A charge that was slow to
answer may still go through after the handler has marked the order
failed. Write that handler so it does not assume the work is undone:
leave the row in a state you can check later against the service
(by its idempotency key: "Naming what the worker does" below), rather than in one that
says the charge never happened.

A long limit has a cost. The server runs at most 16 workers at a time,
and a worker holds one of those places for as long as it runs. A worker
waiting on a service that has gone down holds its place for its whole
limit, and while every place is held no other worker runs and every
request that asks for one is refused. Set the limit to what the job
needs, not to the most it might ever need.

## Rules

- **A worker can run more than once.** If the server stops after the
  worker called the payment service and before its result was saved,
  the worker runs again at the next start. If the process running your
  code stops while a worker is running (a crash, a kill after a
  handler of yours never returned, or `tiger-web dev` reloading your
  change), the server gives that worker to the new
  process: up to three runs in all, then its handler is told
  `"no_answer"`. A worker
  that was interrupted may already have done what it does: the charge
  may have gone through before the process died. So make the call it
  makes safe to repeat (next section). A worker that had finished is
  never run again because that process restarted.
- **Your code failing is not retried; the machinery failing is.** A
  worker that throws, returns too much or runs past its time has
  given its answer: its handler is told `"failed"` or `"no_answer"`,
  and the worker is not run again. Only a worker that never got to answer,
  because its process ended under it, is given another run. If you
  want a failed charge tried again, say so: its handler can dispatch
  the worker again.
- **The handler can run more than once too**, with the same result.
  Write so that the second time changes nothing (`WHERE id = ?1 AND
  payment_status != 'paid'`).
- **A handler that cannot finish ends the work.** If the worker's
  handler throws, answers over a limit, or the database refuses one of
  its writes, it is not tried again: the same result would fail the
  same way. Only a handler cut off before it answered (its process
  ended, or it ran past its time) is given the result again, three
  times in all. Either way the server then writes a warning to its log
  (`worker dispatch dead`) and stops. The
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

## Naming what the worker does, for the service it calls

A worker can run twice, so the service it calls has to be able to tell
"the same charge again" from "another charge". That is what an
idempotency key is for, and it has to name the one thing being done,
not only the thing it is done to.

The order's id is enough when an order is charged once in its life:

```ts
await payments.charge(amount, { idempotencyKey: ctx.id });
```

It is not enough when the same order can be charged, refunded or
emailed more than once. A second, legitimate refund with the key
`ctx.id` looks to the payment service like the first one repeated, and
is dropped. Give each one its own identity, decide it in the handler
that asks for the work, save it, and pass it in the body:

```ts
// [handle] .refund_order
const refund_id = ctx.body.refund_id;   // made by the client, or a row id
db.execute("INSERT INTO refunds (id, order_id, cents, status) VALUES (?1, ?2, ?3, 'pending')",
  refund_id, ctx.id, cents);
worker.refund_payment(ctx.id, { refund_id, cents });

// [worker] .refund_payment
await payments.refund(ctx.body.cents, { idempotencyKey: ctx.body.refund_id });
```

The rule: the key is the same every time this worker runs for this
dispatch, and different for every other dispatch. What the handler
passed (`ctx.id`, `ctx.body`) is exactly that: it is saved with the
handler's writes and given unchanged to every run. Do not make the key
in the worker (a random value or the time there is new on every run),
and do not build it from anything that changes between runs.

The framework does not hand the worker an identity of its own for the
dispatch, on purpose: only you know what counts as "the same effect".

## When the server cannot write its log

The server records every dispatch in its log (`<db>.wal`), which is how
a worker that had not finished runs again after a restart. If a write
to that file fails (a full disk is the usual reason) the server keeps
serving, and the workers already asked for keep running, but until you
restart it:

- **a request whose handler calls `worker` is refused.** Nothing of it
  is saved, and the user gets the framework's failure page saying
  nothing was changed and that trying again will not help. Such a
  request could not be recorded: had it been accepted, its worker would
  be lost without a trace if the server stopped before it finished.
  Requests that ask for no worker are served as usual. So is a worker's
  handler that asks for none; one that asks for the next worker is
  refused, and the work ends there (`worker dispatch dead` in the
  server's log). A [cron](cron.md) whose handler asks for a worker is
  refused too, and runs again at its next interval;
- the one request whose own record failed to be written (it was
  accepted before the failure was known) keeps its worker: if that
  worker has not finished when the server stops, it is not run again,
  and its row stays as the first handler left it (`'charging'`);
- a worker that was dispatched before the failure and finished after
  it runs once more after the restart.

The server's log output says so when it happens (`write failed ... the
server keeps running without its log`), at every refused request
(`handle refused: no log`), and repeats `running without the log since
op ...` with counts for as long as it lasts. Watch for those lines;
free the disk and restart the server.

The next start, and every start after it, says that worker work is
missing from the log (`the database committed worker work ... that the
log does not hold`, `log gap`). It cannot say which workers: what was
asked for was only ever going to be in the entries that could not be
written.

## What the server checks when it starts

Before it takes a request, the server reads its log against the
database.

- **A worker runs only for work the database holds.** If the server
  died while saving an order and its request for a charge, and the
  order was not saved, no charge is made at the next start. The log
  entry that asked for it is moved to a file beside the log
  (`app.db.wal.aside-...`). It is kept for you to read; the server
  never reads it again.
- **A worker counts as finished only when its handler's writes are
  saved.** If they were not, the worker runs again.
- **The log has to be this database's.** A log that belongs to another
  database, or to another past of this one, stops the server before it
  does anything (see "When it refuses to start" in
  [build, dev, deploy](build-dev-deploy.md)).

What it cannot do, and you should plan for:

- **Find a request for work that was never written down.** When the
  log could not be written, or a machine failure took its end, the
  server knows that something is missing and says so at every start.
  It cannot run those workers. Their rows stay as the first handler
  left them, so give such rows a state and a time you can search for
  (`payment_status = 'charging'` and older than a minute), and let a
  [cron](cron.md) look for them.
- **Keep what the machine lost.** The server does not force each
  request to disk before it answers. A process that dies loses
  nothing. A machine that loses power, or whose kernel crashes, can
  lose the last seconds of what was answered: an order the client was
  told was saved may be gone.
- **Take back what a worker did.** If the worker charged the card and
  the machine failed before the order reached disk, the charge exists
  and the order does not. An idempotency key stops a second charge; it
  does not undo the first. Use a key you can look up at the service
  (the id your client sent), so the two can be compared afterwards.

## Limits

| | |
|---|---|
| Calls to `worker` in one `handle` | 4 |
| `body`, as JSON | 4080 bytes |
| What a worker returns, as JSON | 4096 bytes |
| A worker's SQL | 4096 bytes per query |
| Queries by one worker | 64 |
| Time a worker has | 30 seconds, or its own `// timeout`: 1 second to 10 minutes |
| Workers waiting or running at once | 16. Past that, the request whose handler asks for one more is refused and nothing of it is saved: the user gets the framework's failure page, saying nothing was changed and to try again |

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
