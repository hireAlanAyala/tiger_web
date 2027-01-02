# Start here: how do I build a first feature?

This page is enough; its last list names others.

You need Linux, Node.js 22 or later, 2 GB of memory (1 GB with swap), and,
once, `kissly` ([from 0.1.0 on](build-dev-deploy.md#get-kissly)):

```
curl -fsSL https://kissly.dev/install | sh
```

```
kissly new --ts myapp
cd myapp
kissly dev
```

The first time takes a few minutes: it downloads a compiler and builds the
framework. Then seconds. Leave
`dev` running: it builds at each save.

| File | What it is |
|---|---|
| `schema.sql` | The tables, as a new database has them |
| `migrations/0001_initial.sql` | How an existing database gets there, a file for each step |
| `src/<name>.ts` | One action: one thing a person does, or one page |
| `tests/<rule>.test` | A test for each rule |
| `framework/` | Generated. Never edit it |

The feature: people vote for an item, each once.

## The table

Write it at the end of `schema.sql`, and again as
`migrations/0002_add_votes.sql`:

```sql
-- One browser votes for an item once.
CREATE TABLE votes (
  item_id TEXT NOT NULL REFERENCES items (id),
  visitor TEXT NOT NULL,
  PRIMARY KEY (item_id, visitor)
);
```

`dev` applies it and keeps your rows. Never change an applied migration:
write the next number.

## The action

`src/add_vote.ts`. The comment above each function is code.

```ts
import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "kissly";

// [route] .add_vote
// match POST /items/:id/votes
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .add_vote
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    item: db.query("SELECT name FROM items WHERE id = ?1", [ctx.id]),
    votes: db.query("SELECT count(*) AS count FROM votes WHERE item_id = ?1", [ctx.id]),
    mine: db.query("SELECT item_id FROM votes WHERE item_id = ?1 AND visitor = ?2", [ctx.id, ctx.visitor]),
  };
}

// [handle] .add_vote
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.item) return "not_found";
  if (ctx.prefetched.mine) return "already_voted";
  db.execute("INSERT INTO votes (item_id, visitor) VALUES (?1, ?2)", [ctx.id, ctx.visitor], {});
  return "ok";
}

// [render] .add_vote
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok":
      page.html(`<p id="votes">Votes: ${ctx.prefetched.votes.count + 1}</p>`, {});
      page.sig({ message: "Thank you." });
      return;
    case "already_voted":
      page.sig({ message: `You have already voted for ${ctx.prefetched.item.name}.` });
      return;
    case "not_found":
      page.sig({ message: "That item is not there any more." });
      return;
  }
}
```

| In this order | It does | It may not |
|---|---|---|
| `route` | Turns the request into an id and data | Read the database |
| `prefetch` | Names the rows needed. The server reads them | Write, or decide |
| `handle` | Decides, writes, returns a status | Read more rows |
| `render` | Answers, for each status | Read or write |

- `db.query` gives one row or `null`. `db.queryAll` gives a list, whose SQL
  ends with `LIMIT` and a number.
- What a person can cause is a status. Only `"ok"` saves.
- A write says how many rows it changes: `{ rows: 1 }`, or
  `{ rows: "any" }`. An `INSERT` of one row gives `{}`.
- The time is `ctx.now`. The browser's id is `ctx.visitor`.
- None of the four is `async`.

## The page

A page is an action that only reads, and whose `render` writes the whole
document. Copy `src/list_items.ts` to `src/show_item.ts`, match
`GET /items/:id`, take the queries `item` and `votes` from
above, and write this in the body
([the whole file](https://github.com/hireAlanAyala/kissly/tree/main/examples/first-feature/src/show_item.ts)).
Link to it in `item_list` of `src/list_items.ts`.

```html
<script type="kissly">
sig message = "";
async function vote(button) {
  await action.add_vote(button.dataset.id, {});
}
</script>
<h1>${item.name}</h1>
<p id="votes">Votes: ${votes.count}</p>
<button data-id="${ctx.id}" onclick="vote(this)">Vote</button>
<p id="message" role="status">{{message}}</p>
```

**An action's own `render` sends back what it changed**: `page.html` a piece,
put in place by its `id`, and `page.sig` a word. It works the new count out
from its row. Add `// live` to a page only when other
people's changes must appear by themselves; `page.html` cannot draw in such a
page, and `page.sig` can.

## The test

`tests/one_vote.test`:

```test
test: a person votes for an item once

ann POST /items/$milk {"name": "Milk"}
    -> create_item ok
ann POST /items/$milk/votes
    -> add_vote ok
    shows "Votes: 1"
ann POST /items/$milk/votes
    -> add_vote already_voted
    shows "You have already voted for Milk."

bob POST /items/$milk/votes
    -> add_vote ok
    shows "Votes: 2"
```

At the margin: what a person does. Under it: action, status, words shown. `$milk` is an id the test makes.

```
kissly check tests/one_vote.test
kissly check
```

The second plays every test and sends its own requests: run it when the
feature is whole. Then, unless `AGENTS.md` says `sketch`, break the rule
and see the test fail.

## When it goes wrong

- **The build refuses.** It says what to write. More: search `build-errors.md`
  for the name in brackets.
- **A request fails.** Under `dev` the page shows why, and a reference:
  `kissly replay <reference>` runs that request again.

## When it seems Kissly cannot

It can. Remember something, change it when something happens, show it to
whoever needs to know: `seems-impossible.md` 500.

A save is whole, and one action writes at a time. Add no lock, queue, cache
or state library. Nothing is retried, and nobody is signed in, until you
write it.

## Open next, only when

| You are about to | Open, and its words |
|---|---|
| Begin, with no level in `AGENTS.md` | `level-choosing.md` 350 |
| Take money, or sign people in | `level-floor.md` 650 |
| Work at Growing | `level-growing.md` 850 |
| Work at Serious | `level-serious.md` 1,000 |
| Go up a level | `level-going-up.md` 700 |
| Write another action, or cut a feature into several | `actions.md` 1,450 |
| Decide where a rule is kept: status, `assert`, schema | `rules.md` 1,500, `few-errors-to-handle.md` 700 |
| Compare times, or find which came last | `time.md` 500 |
| Show what changed, or hear that a call failed | `after-a-write.md` 2,450 |
| Write a form | `forms.md` 1,250 |
| Show others' changes, page or part | `live-partial-updates.md` 2,300; `update-one-part.md` 950 |
| Refuse the older of two saves | `action-order.md` 300 |
| Sign people in, or say who may do what | `sessions.md` 1,400, `sign-in-with-a-code.md` 1,600 |
| Call an outside service | `workers.md` 1,500; then `outside-services.md` 1,450 |
| Do work that is owed, or try again | `cron.md` 1,150 |
| Test more than this | `testing.md` 1,350; it says when to open `testing-pages.md` 1,200, `testing-workers-and-time.md` 850, `testing-check.md` 1,000, `testing-kept-rows.md` 850, `testing-repl.md` 1,150 |
| Why a request failed, or is slow | `failures.md` 8,560: search, `benchmark.md` 1,300 |
| Change a site in use | `changing-a-live-site.md` 1,050 |
| Put a site online | `on-the-internet.md` 3,300, `scaling.md` 450, `build-dev-deploy.md` 10,400: search |
| Show a long list; take files; add a style sheet | `pagination.md` 500, `files.md` 3,500, `assets.md` 1,450 |
| Copy in a plugin | `plugins.md` 1,000 |
| Write in Zig | `zig.md` 1,900 |
| Look up a flag, a limit, an error | `reference-cli.md`, `reference-limits.md`, `build-errors.md`, `testing-errors.md`: search, never read |

New here? `your-first-app.md` 3,000.
