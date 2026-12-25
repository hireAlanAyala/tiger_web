# Pagination

A list that can grow is shown a page at a time. A query that reads a
whole table works while the table is small, and then fails: a page a
`render` writes is at most 130,560 bytes, and the rows one request reads
are bounded too ([limits](reference-limits.md)). So every `db.queryAll`
on a table that grows ends with `LIMIT`. Nothing in the build asks for
it; it is yours to remember.

Ask for the next page by the last item of this one, not by a page
number:

```
GET /browse                                 the first page
GET /browse?before=<time>&before_id=<id>    the page after that item
```

This is an action of the app in [Your first app](your-first-app.md)
(`examples/first-app/src/browse_items.ts`): every item, newest first, 20
to a page.

## The route

```ts
// [route] .browse_items
// match GET /browse
// query before
// query before_id
export function route(req: RouteRequest): RouteResult | null {
  return {
    data: {
      before: req.params.before || "9007199254740991",
      before_id: req.params.before_id || "",
    },
  };
}
```

`// query before` lets the address carry `?before=`, which is then in
`req.params`. The first page has neither. It asks for everything before
the greatest whole number JavaScript has, so one query serves the first
page and every other.

## The prefetch

```ts
// [prefetch] .browse_items
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    items: db.queryAll(
      `SELECT id, name, created_at FROM items
       WHERE (created_at, id) < (?1, ?2)
       ORDER BY created_at DESC, id DESC
       LIMIT 21`,
      ctx.data.before, ctx.data.before_id,
    ),
  };
}
```

- **The order names each row once.** Two items can be made at the same
  time, so `created_at` alone would skip or repeat some at the edge of a
  page. The id settles it.
- **The comparison is the order.** `(created_at, id) < (?1, ?2)`
  compares the time, then the id, the same two columns the
  `ORDER BY` has.
- **One row more than the page shows.** If the 21st is there, there is
  a next page.

An index on the same columns lets SQLite go straight to the place:

```sql
-- The order of the archive's pages: newest first.
CREATE INDEX items_by_age ON items (created_at, id);
```

Write it at the end of `schema.sql`, and in a file of its own for the
databases there are, `migrations/0003_add_items_by_age.sql`
([a table for the votes](your-first-app.md#add-a-table-and-a-rule) was
the second).

## The render

```ts
  const found = ctx.prefetched.items as { id: string; name: string; created_at: number }[];
  const items = found.slice(0, 20);
  const last = items[items.length - 1];
  const next = found.length > 20
    ? `<p><a id="next" href="/browse?before=${last.created_at}&before_id=${last.id}">Older items</a></p>`
    : ``;
```

The next page is a link. The browser's back button is the way back, and
a page can be bookmarked or sent to someone.

## Why not page numbers

`LIMIT 20 OFFSET 40` is shorter, and wrong in two ways. SQLite reads the
40 rows to skip them, so page 500 is slow. And an item added while
someone reads moves every row down by one: the next page begins with the
item they saw last. A page asked for by its last item has neither
problem.
