# After a write: showing what changed

A `render` never reads the database. It makes its page from the rows
`prefetch` read and from what `handle` decided. This page shows why
that is enough, with the cases where you might expect to need a read
after the write.

The rule in one line: **a write answers what happened; the state after
it is shown by a read.**

That is not a restriction to work around. It is the same split a bank
ledger uses (TigerBeetle answers a transfer with a result code, and a
balance is a separate lookup), and it is what keeps every `render` a
plain function of its inputs: the same inputs give the same page, so a
recorded request can be replayed and a live page can be rendered again
exactly.

## 1. Say what happened: the handler already knows

One action at a time runs between reading its rows and committing
its writes, so nothing else changes those rows in between. What
`handle` decided is what the database will hold.

```ts
// [prefetch] .transfer_inventory
export function prefetch(ctx, db) {
  return { source: db.query("SELECT id, inventory FROM products WHERE id = ?1", ctx.id) };
}

// [handle] .transfer_inventory
export function handle(ctx, db) {
  if (ctx.prefetched.source.inventory < ctx.data.quantity) return "insufficient_inventory";
  db.execute("UPDATE products SET inventory = inventory - ?2 WHERE id = ?1", ctx.id, ctx.data.quantity).expectRows(1);
  return "ok";
}

// [render] .transfer_inventory
export function render(ctx, page) {
  switch (ctx.status) {
    case "ok": {
      const left = ctx.prefetched.source.inventory - ctx.data.quantity;
      page.html(`<div id="notice">Transferred. ${left} left.</div>`);
      return;
    }
    case "insufficient_inventory":
      page.html(`<div id="notice">Not enough stock.</div>`);
      return;
  }
}
```

No read is needed to know `left`: it is the row that was read, less
what was written.

## 2. Show the new state: a read action does it

The page that shows an order is a read action of its own. Make it a
[live page](live-partial-updates.md) and it shows every change to the
order without any code in the actions that write:

```ts
// [route] .get_order
// match GET /orders/:id
// live
export function route(req) { return { id: req.params.id }; }

// [prefetch] .get_order
export function prefetch(ctx, db) {
  return { order: db.query("SELECT id, status, total_cents FROM orders WHERE id = ?1", ctx.id) };
}

// [render] .get_order      the whole order page, from the row as it is now
```

```ts
// [handle] .complete_order
export function handle(ctx, db) {
  db.execute("UPDATE orders SET status = 'confirmed' WHERE id = ?1", ctx.id).expectRows(1);
  return "ok";
}

// [render] .complete_order
export function render(ctx, page) {
  page.html(`<div id="notice">Payment received.</div>`);
}
```

What happens when the person presses "Pay":

1. `complete_order` commits and answers "Payment received."
2. The server sees that the order page read a table that was just
   written, runs `get_order` again, and sends the open page its new
   state.

The order page reads fresh rows through its own `prefetch`. The write
did not have to know what the page shows, and the page is right even
when the change came from somewhere else: a worker, a cron, another
person.

The same is true without a live page: after the write is answered, the
browser asks for `GET /orders/:id`, and that read shows the state after
the commit. Commit, tell the client, then read.

## 3. A value the page must show: you supply it

The database assigns nothing a page needs. A value the person will be
shown is made by the handler, so `render` has it without reading.

An id, made by the page when it calls the action, with `genId()`:

```html
<script type="kissly">sig note = "";
async function order() {
  await action.create_order(genId(), { note });
}</script>
```

```ts
// [handle] .create_order
export function handle(ctx, db) {
  db.execute("INSERT INTO orders (id, total_cents) VALUES (?1, ?2)", ctx.id, total);
  return "ok";
}
// render: ctx.id is the order's id
```

`genId()` gives a new id in the shape a route takes one (32 lowercase
hexadecimal digits). Use it rather than `crypto.randomUUID()`, which a
browser gives only to a secure origin: a page opened by the machine's
IP address over plain http would break.

A running order number, from a counter row the action reads and
writes itself:

```ts
// [prefetch] .create_order
export function prefetch(ctx, db) {
  return { counter: db.query("SELECT value FROM counters WHERE name = 'order_number'") };
}

// [handle] .create_order
export function handle(ctx, db) {
  const number = ctx.prefetched.counter.value + 1;
  db.execute("UPDATE counters SET value = ?1 WHERE name = 'order_number'", number).expectRows(1);
  db.execute("INSERT INTO orders (id, number, total_cents) VALUES (?1, ?2, ?3)", ctx.id, number, total);
  return "ok";
}

// [render] .create_order
export function render(ctx, page) {
  const number = ctx.prefetched.counter.value + 1;
  page.html(`<div id="notice">Your order number is #${number}</div>`);
}
```

Two orders cannot get the same number: one mutation runs at a time.
Do not use an auto-increment column or a column default for a value a
page shows: nothing in your code would know it.

## 4. "Did it already exist?": read it first

Do not write blind and ask afterwards. Read the fact in `prefetch` and
decide in `handle`; the UNIQUE index on `name` stays as the backstop
([where a rule goes](where-a-rule-goes.md)), and keeps the read to the
one row `db.query` allows.

```ts
// [prefetch] .create_collection
export function prefetch(ctx, db) {
  return { existing: db.query("SELECT id FROM collections WHERE name = ?1", ctx.data.name) };
}

// [handle] .create_collection
export function handle(ctx, db) {
  if (ctx.prefetched.existing) return "name_taken";
  db.execute("INSERT INTO collections (id, name) VALUES (?1, ?2)", ctx.id, ctx.data.name);
  return "ok";
}
```

## What a render writes: `page`, in order

A `render` writes its answer on its second parameter, `page`, and
returns nothing. Each call adds one piece, and the browser applies the
pieces in the order you wrote them:

```ts
// [render] .complete_order
export function render(ctx, page) {
  page.html(`<div id="order-status">Completed</div>`);
  page.sig({ draft: "", count: 0 });
  page.run("document.getElementById(id).scrollIntoView()", { id: "order-status" });
}
```

- `page.html(markup)` is markup, put in place by its elements' ids.
  **The alpha escapes nothing.** A value you put in markup with `${x}`
  reaches the page exactly as written, so a `<` in a visitor's text is
  the start of a tag to the browser. Escaping by default is planned;
  when it comes, your `${x}` stays as it is.
- `page.sig(values)` sets signals by name, each to a boolean, a finite
  number or a string.
- `page.run(code, values)` is code the browser runs when its turn
  comes. Keep `code` fixed text in your source; anything from the
  server goes in `values`, and the code reads it by name. A value in
  it that is `undefined` or `NaN` throws: JSON would drop it.

The order is kept: a `page.run` written after a `page.sig` sees the
page those values draw, and markup written after a `page.run` is not
there yet when its code runs. A piece that fails in the browser (its
code throws, say) stops the answer there: the pieces after it are not
applied, and it is reported. A `page.run` whose code returns a promise
is not waited for.

### Placing new markup, and removing

To add to what is already on the page without sending it again, mark
the spot in your markup (an id, a class) and name it with a selector,
as `document.querySelector` takes:

```ts
// [render] .post_message
export function render(ctx, page) {
  page.html(`<li id="message-${ctx.id}">${ctx.data.text}</li>`, { append: "#messages" });
  page.remove("#messages-empty");
  page.sig({ draft: "" });
}
```

- `{ append: selector }` puts the markup at the end inside the element,
  `prepend` at its start, `before` and `after` beside it.
- `page.remove(selector)` removes the element.

The selector must name exactly one element when its turn comes: none,
or several, stops the answer there, saying how many it found. So does
markup whose element has an id already on the page (an append of a row
that is there already). A selector the build can read in your source
and no browser takes is a build error; any other is the browser's to
read when the piece is applied. A selector is at most 256 bytes.

What a live page's stream draws stays its own: a placement into or
beside it, or a removal of it or of what holds it, from anything else
is not applied and is reported, and the rest of the answer goes on.
A navigation's answer is the page whole, with nothing yet to place
into: a render that places or removes for one fails, nothing saved
(cause `items_unplaceable`). Write the whole list when `ctx.dispatch`
is null.

The parameter is named `page`: the build reads what a render writes by
that name, and refuses another. A helper that writes on the page is
given it under the same name (`function notice(page, text) { ... }`).

A page holds at most 16 pieces, and its markup at most what one
response carries. A whole document (markup beginning with `<!doctype`
or `<html>`) is the only markup of its page. Values nest at most 16
deep. Each piece is checked at the call that writes it, and a mistake
fails the request in your render's name with nothing applied. So does
a render that writes nothing, one that returns a value (the build
refuses the ones it can see), and a call on `page` after the render
has returned.

**Only the page's script delivers sig, run, placements and
removals.** A `page.sig`, a `page.run`, a placement or a removal
reaches the browser only when the page's script (the
engine) sent the request: a call of `action.<name>(...)`, or the first
load of a page that has the script, where sig and run are applied
once the page is read, after all of its markup (a placement or a
removal never is, above). A request that came without it
(a form or a link while the page's script is off, another program such
as curl) cannot carry one, so a render that writes
one for it fails before the commit: nothing is saved, the page says it
needs its script, and the failure record names the cause
`items_undeliverable`. If an action should also work without the
page's script, write its markup alone when `ctx.dispatch` is null,
which it is for every request no call of the page's script made.

## In short

| You want | Do |
|---|---|
| to say what the write did | compute it in `render` from the rows read and the action's data (`ctx.data`) |
| to show the record after the write | a read action, live or asked for after the answer |
| to show a number or id made at the write | make it in the handler, not in the database |
| to know whether a row was there | prefetch it and return a status |
