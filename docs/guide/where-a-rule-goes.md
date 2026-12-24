# Where a rule goes

Your application has rules: stock is never below zero, an order is paid
by one charge, a cancelled order stays cancelled, only whoever placed an
order can see it. Each kind of rule has one place where it is stated
once and held for every request. This page says which, with an example
from the example shop (`examples/ecommerce-ts`) for each.

| The rule is about | It goes | When it is broken |
|---|---|---|
| One row, or something that must be unique | The schema: `CHECK`, `UNIQUE` | The database refuses the write; nothing of the request is saved |
| What a handler expects of the rows it was given | An `assert` in the handler | The handler throws; nothing is saved |
| A value that depends on the current one | A relative write: `SET inventory = inventory - ?2` | |
| Two calls from one page that may cross | The design of the operation: a relative write, the version the page saw, or one call at a time | |
| Time: what may follow what | The handler that decides the change, or rows that keep the history | |
| Who may see what | Your `prefetch` and `render`, with `ctx.visitor` and `ctx.user` | |

In every case, a handler still answers what a user can cause with a
status of its own ("Insufficient inventory"). The schema and the
assertions are for what only a bug can cause.

## A rule about one row, or about uniqueness: the schema

State it in `schema.sql`, and name it, so that the message names it:

```sql
CREATE TABLE products (
    ...
    inventory INTEGER NOT NULL DEFAULT 0
        CONSTRAINT product_inventory_not_negative CHECK (inventory >= 0),
    ...
);

-- One charge pays one order.
CREATE UNIQUE INDEX order_charge_once ON orders (charge_id) WHERE charge_id != '';
```

The database then checks it on every write, whoever makes it: every
handler, the operation a worker names, a cron, you in the `sqlite3` tool. A
`CHECK` can say anything about the row being written: a range, a list of
allowed values (`status IN ('pending', 'confirmed', 'failed',
'cancelled')`), or how two of its columns agree (`line_total_cents =
quantity * price_cents`). `UNIQUE` and `PRIMARY KEY` say what may exist
once.

The shop still checks its stock itself and answers "Insufficient
inventory": a user asking for too much is not a bug. The constraint
catches the handler that forgot to check.

### What you see when one is broken

A handler's write that breaks a constraint is refused by the database.
Everything the operation would have done is undone: all its writes (the
ones before the refused one too), the workers it asked for, and a sign
in or sign out. The user gets the failure page:

```
This could not be done

Nothing was changed. Trying again will not help.

Reference: 6d1c0e2a9b7f4c58a3e1d0f2b4c6e8a0
```

Under `tiger-web dev` the page also shows the record, with what the
database said, which write it was and its SQL:

```
operation  .create_order
stage      execute_writes
cause      write_failed (application)
applied    nothing
call took  under 10 ms
error      CHECK constraint failed: product_inventory_not_negative, in write 1: UPDATE products SET inventory = inventory - ?2, version = version + 1 WHERE id = ?1
```

`tiger-web failures tiger_web.db <reference>` shows the same text, as
`failure text`. The values the write was given are not in it: they are
your users' data, and are in the record only with `--failures-inputs`
(`dev` keeps them). `tiger-web replay` runs your handler again and says
it answers as it did: the refusal came after your handler, in the
database. See [When something fails](failures.md).

The server goes on serving. When the operation a worker named has a
write refused, the worker's failure operation runs, with `ended:
"operation_failed"`; when the failure operation's write is refused,
the dispatch ends there, recorded ([workers](workers.md)). A
cron's run that is refused counts as a failed run and waits longer
before the next ([crons](cron.md)).

### Foreign keys are not checked

SQLite checks a `REFERENCES` clause only on a connection that turns
checking on, and the server's connection does not. A foreign key in
your schema documents a link; it refuses nothing. To refuse an order
line for a product that does not exist, read the product in `prefetch`
and answer "not found" in `handle`, as the shop does.

### Adding a constraint to a database that has data

SQLite cannot add a `CHECK` to a table that exists. The table is made
again with its constraints, and its rows copied into it. The shop's
`migrations/2026-12-13-constraints.sql` does that, in one transaction;
stop the server, then:

```
tiger-web schema --db=tiger_web.db apply migrations/2026-12-13-constraints.sql
```

A row the new constraints refuse (a product already below zero) stops
it with the constraint's name, and nothing is changed: correct the row
and apply it again. A database you can lose is simpler to make again:
stop `dev`, move `tiger_web.db` and its log `tiger_web.db.wal` out of
the way, and start `dev`.

## A rule about the rows a handler was given: `assert`

A handler decides from the rows its `prefetch` read. What it relies on
in them, and only a bug could break, is an assertion:

```ts
import { assert, worker } from "tigerweb-node";

// [handle] .create_order
export function handle(ctx: HandleContext, db: WriteDb): string {
  const items = ctx.data.items as Array<{ product_id: string; quantity: number }>;
  const products = ctx.prefetched.products as Array<any>;
  // `route` made one line per product, and an id is a product's key:
  // at most one row each.
  assert(products.length <= items.length, "at most one row per product asked for");
  ...
}
```

A failed assertion throws. The request fails as any handler that throws
does: nothing saved, the failure page, and a record whose text is
`[handle] .create_order: assertion failed: at most one row per product
asked for`. Replay throws it again, with the stack.

What it can see: the rows as `prefetch` read them, before this
handler's writes. They are current: the server runs one request that
writes at a time, from reading its rows to saving its writes, so no
other write lands in between.

What it cannot see: what its own writes do (`db.execute` runs after the
handler returns, and tells it nothing), rows its `prefetch` did not
read, and anything after the save. A rule about the row a write leaves
behind is a `CHECK`.

What it says instead: how many rows each write changes. Only an
`INSERT` of one row with no conflict clause makes exactly one row or
fails (`VALUES (...)` or `DEFAULT VALUES`; `OR ABORT`, `OR FAIL` and
`OR ROLLBACK` fail too). Every other write can change none, or more
than one: an `UPDATE`, a `DELETE`, an upsert (`ON CONFLICT`, 1 when it
updates, 0 for `DO NOTHING`), `INSERT OR IGNORE` (0 when ignored),
`INSERT ... SELECT`, an `INSERT` of several rows, and a write that
begins with `WITH`. Each of those ends with `.expectRows(1)` (any whole
number), or `.expectRows("any")` for one that may rightly change any
number; the build refuses one that does not (`write_rows_unstated`,
naming its form). The server compares SQLite's count of the rows the
statement changed, in the transaction: a difference fails the
operation, nothing of it saved, and the failure's record names the
write, the count it said and the count it found.

SQLite does not count the rows a trigger changes, the rows a foreign
key's action (`ON DELETE CASCADE`) changes, or the rows `REPLACE`
deletes. `REPLACE`, `INSERT OR REPLACE` and `UPDATE OR REPLACE` are
refused for that (`write_replace`): write an upsert, which changes the
one row it names, and say its row,
`INSERT INTO stock (id, n) VALUES (?1, ?2) ON CONFLICT (id) DO UPDATE SET n = excluded.n`
with `.expectRows(1)`. A conflict clause in the schema
(`UNIQUE ON CONFLICT IGNORE` or `REPLACE`) changes what a plain
`INSERT` does the same way, and the build does not read the schema:
leave it out, and write the clause in the statement.

The SQL of a write, as of a query, is written out at the call: one
string in any quotes, or one template with no `${...}`, its values in
parameters (`?1`). A constant, strings joined with `+` or a template
with `${...}` is refused (`sql_not_literal`). The build reads it as
JavaScript does, escapes and line breaks included, and checks it: a
`prefetch` reads (`SELECT`, or `WITH ... SELECT`), a `handle` writes,
and neither names a table of the framework's.

Use a status, not an assertion, for anything a user can cause: an
assertion gives them the failure page, which says trying again will not
help.

Decide before you write. A status other than `"ok"` is a refusal, and a
refusal saves nothing: the build refuses a handle that can return one
after a `db.execute`, a `ctx.write` or a `worker.` call
(`write_before_refusal`). When the writes are meant to stay (a failed
sign-in that counts the attempt), say so on that return:
`return { status: "invalid_password", keep: true };`.

## A write that depends on the current value: write it relative

Write the change, not the result you computed:

```ts
// The shop's transfer_inventory.ts
db.execute(
  "UPDATE products SET inventory = inventory - ?2, version = version + 1 WHERE id = ?1",
  ctx.id, qty,
).expectRows(1);
```

rather than `SET inventory = ?2` with `source.inventory - qty`. Today
both give the same result, because the row the handler read is current
(above). Written relative, the write is right on its own, and the
`CHECK` judges the value the database actually holds after it.

A value the user sets is the exception. The shop's `update_product`
writes the price and stock the user typed, as they typed them: that is
the point of an edit. It refuses an edit made on an older page by its
version (`version_conflict`).

## Two calls from one page that may cross

A page sends a call when it is made, and does not wait for the one
before it: two writes from quick clicks may reach the server in either
order. The framework does not reorder them. An operation is designed so
that the order does not matter, or so that the late one is refused.

The case that goes wrong is a call that sends a result: "set the
quantity to 3" from a page that showed 2, then "set it to 4". If the
first arrives last, the cart says 3. No ordering by the framework makes
a result computed on an old page right. Three designs make it
impossible.

**Send the change, not the result.** "One more" and "one fewer" give
the same total in either order, and the write is the relative one
above, as in the shop's `transfer_inventory`:

```sql
UPDATE products SET inventory = inventory - ?2, version = version + 1 WHERE id = ?1
```

**Send what the page saw.** Where the user sets a value (a typed
number, an edited price), the call carries the version of the row the
page showed, and the handler refuses a call made on an older one. The
shop's `update_product` does this and answers `version_conflict`. The
late call is refused out loud, not applied over the newer one.

**Send one at a time.** A signal says a call is in flight, and the
control waits for it. This is the page's own code:

```html
<script type="kissly">
sig state = "idle";
async function save() {
  state = "saving";
  await operation.add_note(genId(), { text });
  state = "idle";
}
</script>
<button disabled="{{state === 'saving'}}">Save</button>
```

It holds for one tab. Another tab, or another device, is another page:
only the first two designs hold across them.

Where the order of one page's calls is itself the rule (a draft saved
as it is typed: an older save must not replace a newer one), each call
states its place: `ctx.dispatch` is `{ page, order }`, the page that
made the call and the call's number among that page's, or `null` for a
request no page's call started. Keep the last `order` you applied
beside the row and refuse a lower one for the same `page`. It is what
the page claims, for one tab: use it to drop a stale save, never to
decide what someone may do.

## A rule over time

A rule about what may follow what ("an order is cancelled only while
pending", "a paid order is never marked unknown") is held one of two
ways.

**Where the change is decided.** The handler that makes the change
checks the row it read. `cancel_order` answers `order_not_pending` for
an order that is not pending. When the change is made by a write that
may come late, say it in the write itself: `charge_payment` marks a
failed charge only on an order still being charged, so a late failure
never overwrites `paid`:

```sql
UPDATE orders SET payment_status = 'unknown' WHERE id = ?1 AND payment_status = 'charging'
```

**By keeping the history as rows.** Then the rule is about rows that
exist now, and the schema can hold it. An order's lines keep the price
each product had when it was ordered, so "an order is charged what its
products cost then" is a rule about the lines, not about the past:

```sql
CREATE TABLE order_items (
    ...
    price_cents INTEGER NOT NULL,
    line_total_cents INTEGER NOT NULL,
    CONSTRAINT item_line_total CHECK (line_total_cents = quantity * price_cents)
);
```

## Who may see what

That is your application's check, in `prefetch` and `render`. The
framework tells you who is asking: `ctx.visitor` (this browser) and
`ctx.user` (who is signed in on it, or `null`). The shop shows an order
only to whoever placed it, by asking only for theirs:

```ts
// [prefetch] .get_order
order: db.query(
  "SELECT ... FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)",
  ctx.id, ctx.visitor, ctx.user,
),
```

Anyone else gets "Order not found", as for an order that does not
exist. A live page is rendered again for the visitor that opened it, so
the same rule holds there. See [sessions](sessions.md).

## What the framework does not do

- **No rule language.** Rules are SQL constraints and your own code.
- **No checks after a save, and no checks that read whole tables on
  every save.** A rule across many rows ("an order's total is the sum
  of its lines") is held by how it is written: the handler that writes
  both, from the same values, and constraints on each row.
- **No triggers.** A trigger makes a write do more than its SQL says:
  someone reading the handler, its record or its replay does not see
  it. Explicit checks are preferred. The example uses none, and this
  guide recommends none.
- **No checking of foreign keys** (above).

What was considered, and why it was not built:
`docs/internal/decision-application-rules.md`.
