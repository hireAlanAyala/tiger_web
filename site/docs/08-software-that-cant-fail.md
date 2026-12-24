# Don't fail

Kissly borrows its rules from code that isn't allowed to fail: NASA's Power of 10 rules for spacecraft, and TigerBeetle, a database built to keep track of money. Kissly's own server is written to them, and it holds your code to the ones below twice: the build checks the code you write, and the runtime checks that code as it runs.

Here's how each rule shows up in your code.

## Assert what must be true

```ts
// `route` made one line per product, and an id is a product's key:
// at most one row each.
assert(products.length <= items.length, "at most one row per product asked for");
```

Write down what must always be true. `assert` comes from the SDK. If it's ever false, the handler throws, nothing of the request is saved, and Kissly keeps the case for you. Asserts are for what only a bug can cause; a user asking for too much gets a status of its own.

## Put a limit on everything

```ts
db.queryAll("SELECT id, title FROM todos ORDER BY id LIMIT 50")
```

Every list query should say how long it can get. Kissly holds every call to your handlers to 256 KB, rows included, so a query whose rows don't fit fails its request instead of slowing the server down. Every phase has a time limit, and every worker names its own.

## No hidden inputs

```ts
db.execute("INSERT INTO todos (id, title, added_at) VALUES (?1, ?2, ?3)",
  ctx.random.id("todo"), ctx.data.title, ctx.now);
```

The time and random numbers come with the request, as `ctx.now` and `ctx.random`. Reading the system clock in a phase won't build, so a request played back sees the same time it saw the first time.

## Handle every outcome

```text
error[render_status_missing]: a [render] does not show a status its [handle] returns
 --> src/orders.ts:6:4
  |
5 |
6 | // [render] .place_order
  |    ^^^^^^^^^^^^^^^^^^^^^ no branch for `sold_out`
```

Add a new status to handle and forget it in render, and the build tells you which one is missing.

The build refuses what it can see in your handlers, and the runtime stops the clock, randomness and the outside when a handler or a helper reaches for them. What neither sees, like state kept at the top of a module, `tiger-web replay --all` finds after a test run.
