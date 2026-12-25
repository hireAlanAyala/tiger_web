# Your first app

In this guide you start a project, read the small app it comes with,
and make it into another one: a list people add to and vote on, with a
rule the database holds. It takes about half an hour. You need Node.js
22 or later, and `tiger-web` on your `PATH`. Kissly runs on Linux: on
Windows or a Mac, read
[these five rules](build-dev-deploy.md#on-windows-or-a-mac) first.

## Start it

```
tiger-web new --ts myapp
cd myapp
npm install
tiger-web dev src/
```

The first run on a machine downloads a compiler and takes a minute or
so. When it says

```
  Tiger Web running on http://localhost:3000
  Watching src/ for changes...
```

open that address. There is a form and an empty list. Press **Add**
with nothing typed: the page says "Give the item a name." Type a name
and press **Add**: the item is in the list. Open the page in a second
window and add another item: both windows show it.

Leave `dev` running. It builds again each time you save a file. If the
build refuses something, it prints where and why, and the app that was
running goes on running.

## The parts

Four files make this app:

| File | What it is |
|---|---|
| `schema.sql` | The tables, as they are now |
| `migrations/0001_initial.sql` | How a database gets to them, a step in each file. There is one so far |
| `src/list_items.ts` | The page: shows the form and the items |
| `src/create_item.ts` | What the form does: adds an item |

Everything a browser can ask of your server is an **action**, and
`list_items` and `create_item` are two of them. An action is four
functions, always run in this order:

| Function | What it does |
|---|---|
| `route` | Turns the request into an id and some data |
| `prefetch` | Names the rows the action needs. The server reads them |
| `handle` | Decides: writes, and returns a status |
| `render` | Writes the answer |

The comment above each function is part of the code: it says which
function of which action this is, and the build reads it.

## An action that reads

This is `src/list_items.ts` up to its page:

```ts
// [route] .list_items
// match GET /
// live
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .list_items
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    items: db.queryAll("SELECT id, name FROM items ORDER BY created_at DESC, id LIMIT 50"),
  };
}

// [handle] .list_items
export function handle(_ctx: HandleContext): string {
  return "ok";
}
```

- `// match GET /` is the address it answers.
- `// live` keeps open pages current. When any action writes to a table
  this one read, the server renders the page again and sends it to
  every browser that has it open. That is how the second window got its
  item ([live pages](live-partial-updates.md)).
- `prefetch` does not run its query. It returns it, under a name, and
  the server runs it. `render` finds the rows under that name, in
  `ctx.prefetched.items` ([prefetch](prefetch.md)).
- `handle` has nothing to decide here, so it says `"ok"`.

## The page

`render` writes the page with `page.html`. The part a person uses is
this:

```html
<script type="kissly">
sig name = "";
sig message = "";
async function add() {
  await action.create_item(genId(), { name });
}
</script>
<h1>Items</h1>
<form onsubmit="add()">
  <label for="name">Name</label>
  <input id="name" autocomplete="off" value="{{name}}" oninput="name = this.value">
  <button>Add</button>
</form>
<p id="message" role="status">{{message}}</p>
```

There is little here that is not plain HTML and JavaScript:

- `sig name = "";` makes a **signal**: a variable the page shows. It
  holds a string, a number or a boolean.
- `{{name}}` shows it, in text or in an attribute. When the signal
  changes, what shows it changes.
- `oninput="name = this.value"` is an ordinary handler. Setting a
  signal is ordinary assignment.
- `action.create_item(id, data)` calls the action on the server. Every
  action has such a function, under its own name.
- `genId()` makes a new id for the item.

The items come from the server, so they are written by `render`, with
`${...}`:

```ts
  const rows = items.map((item) => `<li id="item-${item.id}">${item.name}</li>`);
```

So there are two ways to put a value in a page. `${...}` is the
server's, filled when the page is rendered. `{{...}}` is the browser's,
filled there and kept up to date. You cannot put `${...}` inside
`{{...}}` or a handler; the build refuses it.

**`${...}` does not escape.** A name such as `<b>Milk</b>` reaches the
page as markup, so today do not show strangers' text on a page others
see. Escaping by default is planned
([what a render writes](after-a-write.md)).

Give an element that can change an `id`, as the list's rows have. The
page is updated in place by matching ids.

## An action that writes

`src/create_item.ts` is what the form calls. Its `route` takes the id
from the address and the name from the body:

```ts
// [route] .create_item
// match POST /items/:id
export function route(req: RouteRequest): RouteResult | null {
  const { name } = JSON.parse(req.body);
  return { id: req.params.id, data: { name: String(name ?? "").trim() } };
}
```

Its `handle` decides:

```ts
// [handle] .create_item
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (ctx.data.name === "") return "name_missing";
  if (ctx.data.name.length > 100) return "name_too_long";
  db.execute(
    "INSERT OR IGNORE INTO items (id, name, created_at) VALUES (?1, ?2, ?3)",
    ctx.id, ctx.data.name, ctx.now,
  ).expectRows("any");
  return "ok";
}
```

- What a person can get wrong gets a **status** of its own, with a name
  you choose. A status other than `"ok"` saves nothing.
- `ctx.now` is the time. Handlers do not read the clock themselves.
- `.expectRows("any")` says how many rows the write may change. Here
  the same item sent twice is added once, so none or one.

Its `render` puts each status in words:

```ts
// [render] .create_item
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok":
      page.sig({ name: "", message: `Added ${ctx.data.name}.` });
      return;
    case "name_missing":
      page.sig({ message: "Give the item a name." });
      return;
    case "name_too_long":
      page.sig({ message: "A name is at most 100 characters." });
      return;
  }
  throw new Error("unreachable: " + ctx.status);
}
```

`page.sig` sets signals of the page that called. The page declared
`message` and `name`; this fills in the one and empties the other. It
does not send the list: the page is live, and gets the new item by
itself. That is the usual shape: **a write says what happened, and a
read shows how things are now** ([after a write](after-a-write.md)).

Return `null` from `route` only for a request that makes no sense at
all. The caller is then told no more than "This could not be done". For
anything a person can cause, let it through and answer with a status,
as here.

The build checks that `render` has a `case` for each status `handle`
returns, and for no other: a `case` that is misspelled, or that is left
over from a status you removed, stops the build
([statuses](where-a-rule-goes.md#a-status-and-the-render-that-shows-it)).

## Change something

In `src/list_items.ts`, change `<h1>Items</h1>` to
`<h1>What shall we eat?</h1>` and save. When `dev` says

```
[watch]   sidecar restarted
```

reload the page. (The **sidecar** is the process that runs your
TypeScript. The server started it.) Until that line, which takes about
a second, the page is "Something went wrong".

## Add a table, and a rule

Now the votes. One browser may vote for an item once. That is a rule
about rows, so the database holds it. Add this to the end of
`schema.sql`:

```sql
-- One browser votes for an item once.
CREATE TABLE votes (
  item_id TEXT NOT NULL REFERENCES items (id),
  visitor TEXT NOT NULL,
  PRIMARY KEY (item_id, visitor)
);
```

The primary key is the rule: a second row for the same item and visitor
is refused, whoever writes it. `REFERENCES items (id)` is another: a
vote is for an item there is.

Save it, and `dev` refuses: `schema.sql` has a table that the
migrations do not make. `schema.sql` says what a new database is. Yours
is there already, with your items in it, and a **migration** says how to
bring it along. Write the same lines in a new file,
`migrations/0002_add_votes.sql`, and save it:

```sql
-- One browser votes for an item once.
CREATE TABLE votes (
  item_id TEXT NOT NULL REFERENCES items (id),
  visitor TEXT NOT NULL,
  PRIMARY KEY (item_id, visitor)
);
```

`dev` builds the server again and starts it, and the server says that it
is applying migration 2. Your items are still there. A server you deploy
does the same to its database when it starts
([how a database changes](where-a-rule-goes.md#changing-the-tables)).

A migration that was applied is not changed again. For the next change,
write the next number.

## Add an action

Make `src/add_vote.ts`:

```ts
import type { RouteRequest, RouteResult, PrefetchContext, PrefetchDb, HandleContext, WriteDb, RenderContext, Page } from "tigerweb-node";

// [route] .add_vote
// match POST /items/:id/votes
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .add_vote
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    item: db.query("SELECT name FROM items WHERE id = ?1", ctx.id),
    vote: db.query("SELECT item_id FROM votes WHERE item_id = ?1 AND visitor = ?2", ctx.id, ctx.visitor),
  };
}

// [handle] .add_vote
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.item) return "not_found";
  if (ctx.prefetched.vote) return "already_voted";
  db.execute("INSERT INTO votes (item_id, visitor) VALUES (?1, ?2)", ctx.id, ctx.visitor);
  return "ok";
}

// [render] .add_vote
export function render(ctx: RenderContext, page: Page): void {
  switch (ctx.status) {
    case "ok":
      page.sig({ message: `You voted for ${ctx.prefetched.item.name}.` });
      return;
    case "already_voted":
      page.sig({ message: `You have already voted for ${ctx.prefetched.item.name}.` });
      return;
    case "not_found":
      page.sig({ message: "That item is not there any more." });
      return;
  }
  throw new Error("unreachable: " + ctx.status);
}
```

- `db.query` reads one row, or `null`. `db.queryAll` reads a list.
- `ctx.visitor` is the browser's id. The server gives each browser one,
  in a cookie. Signing people in is yours to add
  ([sessions](sessions.md)).

## Show it, with a button per row

Three changes in `src/list_items.ts`. Read the votes with the items: in
`prefetch`, put this query in place of the one there:

```ts
    items: db.queryAll(
      `SELECT items.id, items.name, COUNT(votes.visitor) AS votes
       FROM items LEFT JOIN votes ON votes.item_id = items.id
       GROUP BY items.id
       ORDER BY votes DESC, items.created_at DESC, items.id
       LIMIT 50`,
    ),
```

Show them, each row with a button: in `render`, put this in place of
the lines that make `items` and `rows`:

```ts
  const items = ctx.prefetched.items as { id: string; name: string; votes: number }[];
  const rows = items.map((item) => `<li id="item-${item.id}" data-id="${item.id}">
  ${item.name}: ${item.votes}
  <button onclick="vote(this)">Vote</button>
</li>`);
```

And in the page's script, after `add`, write what the button does:

```js
async function vote(button) {
  await action.add_vote(button.closest("li").dataset.id);
}
```

The row's id is the server's, so it goes in an attribute, `data-id`,
and the handler reads it from there.

Save. `dev` compiles the server again, as there is a new action and a
new query, which takes a few seconds. When it says that the server and
sidecar restarted, reload the page and vote. The
count goes up, in both windows, and the most votes come first. Vote for
the same item again: "You have already voted for Milk."

The list moved, and `add_vote` says nothing about a list. The page read
`votes`, `add_vote` wrote it, and that is enough.

## Watch the rule hold

Your `handle` asks before it writes, so the database never has to
refuse. See what happens when a handler forgets. In `src/add_vote.ts`,
delete this line, and save:

```ts
  if (ctx.prefetched.vote) return "already_voted";
```

Reload when `dev` says it has restarted, and vote for an item you have
voted for. The page says "This could not be done. Nothing was changed",
and under `dev` it shows why:

```
error      UNIQUE constraint failed: votes.item_id, votes.visitor, in write 1: INSERT INTO votes (item_id, visitor) VALUES (?1, ?2)
```

It also shows two commands. `tiger-web failures` prints the whole
record, and `tiger-web replay` runs your code again on the same request
([when something fails](failures.md)). People who use your app see only
a reference number.

This is how a rule is divided: the schema makes it impossible to break,
and the handler makes it polite. Put the line back.

## Where to go next

- [Where a rule goes](where-a-rule-goes.md): the schema, a handler, or
  the page.
- [After a write](after-a-write.md): everything `page` can do, and how
  to show what changed.
- [Pagination](pagination.md): this list, when it is longer than a page.
- [Sessions](sessions.md): signing in and out.
- [Workers](workers.md): sending an email, charging a card, anything
  that waits.
- [Your own files](assets.md): a stylesheet, an image.
- [Build, develop and deploy](build-dev-deploy.md): putting it on a
  server.
- [What the build says when it refuses](build-errors.md): every error,
  with an example.

`examples/first-app` in the framework's source is this app, finished.
`examples/ecommerce-ts` is a whole shop.
