# Your first app

In this guide you start a project, read the small app it comes with,
and make it into another one: a list people add to and vote on, with a
rule the database holds. It takes about half an hour. Kissly runs on
Linux: on Windows or a Mac, read
[these five rules](build-dev-deploy.md#on-windows-or-a-mac) first.

## What you need

- **`kissly`**, one program, which this puts in `~/.local/bin` (from
  version 0.1.0 on; [what it does](build-dev-deploy.md#get-kissly)):

  ```
  curl -fsSL https://kissly.dev/install | sh
  kissly --version
  ```

- **Node.js 22 or later.** `node --version` says what you have. The one
  your system's packages give is often older: 18 on Ubuntu 24.04, 20 on
  Debian 13. [How to get a newer one](build-dev-deploy.md#nodejs).
- **2 GB of memory, or 1 GB with swap**, to compile your server. With less
  it says so, and what to do.

## Start it

```
kissly new --ts myapp
cd myapp
kissly dev
```

It installs the project's packages, builds your server and starts it.
The first time on a computer takes a few minutes: it downloads a compiler
and builds the framework. It prints little while it works. After that,
changes take seconds. When it says

```
  listening on http://localhost:38211
  Only this machine reaches it. For a phone, or in a container: --address=0.0.0.0
  watching src/
```

open the address it gives (the port is another at each start;
`kissly dev --port=3000` asks for one). There is a form and an empty list. Press **Add**
with nothing typed: the page says "Give the item a name." Type a name
and press **Add**: the item is in the list.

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
export function route(_req: RouteRequest): RouteResult | null {
  return {};
}

// [prefetch] .list_items
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    items: db.queryAll("SELECT id, name FROM items ORDER BY created_at DESC, id LIMIT 50", []),
  };
}

// [handle] .list_items
export function handle(_ctx: HandleContext): string {
  return "ok";
}
```

- `// match GET /` is the address it answers. Where two match one
  address, fixed text wins: `/items/new` over `/items/:name`.
- `prefetch` does not run its query. It returns it, under a name, and
  the server runs it. `render` finds the rows under that name, in
  `ctx.prefetched.items` ([actions](actions.md#prefetch-the-rows)).
- `handle` has nothing to decide here, so it says `"ok"`. All four are
  always written; a `prefetch` with nothing to read is `return {};`.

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
  changes, what shows it changes. It stands in the file that has the
  `sig`: a function of another file can write markup for several pages, such
  as the options of a list, and not the `{{name}}`.
- `oninput="name = this.value"` is an ordinary handler. Setting a
  signal is ordinary assignment.
- `action.create_item(id, data)` calls the action on the server. Every
  action has such a function, under its own name.
- `genId()` makes a new id for the item.

The items come from the server, so they are written there, with `${...}`.
`render` calls a plain function for it, which stands above it in the file, as
`create_item` sends the same list:

```ts
/** The items as the page shows them. `create_item` sends them back so too. */
export function item_list(items: { id: string; name: string }[]): string {
  const rows = items.map((item) => `<li id="item-${item.id}">${item.name}</li>`);
  return `<ul id="items">${rows.join("") || `<li id="empty">No items yet.</li>`}</ul>`;
}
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
  let sent;
  try { sent = JSON.parse(req.body); } catch { return null; }
  const { name } = sent ?? {};
  // Pasted text can carry a control character, which no page may hold.
  const text = String(name ?? "").replace(/[\x00-\x1f\x7f]/g, " ").trim();
  return { id: req.params.id, data: { name: text } };
}
```

Its `prefetch` reads the list, and whether this item is there already:

```ts
// [prefetch] .create_item
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    existing: db.query("SELECT id FROM items WHERE id = ?1", [ctx.id]),
    items: db.queryAll("SELECT id, name FROM items ORDER BY created_at DESC, id LIMIT 50", []),
  };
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
    [ctx.id, ctx.data.name, ctx.now],
    { rows: "any" },
  );
  return "ok";
}
```

- What a person can get wrong gets a **status** of its own, with a name
  you choose. A status other than `"ok"` saves nothing.
- `ctx.now` is the time. Handlers do not read the clock themselves.
- `{ rows: "any" }` says how many rows the write may change. Here
  the same item sent twice is added once, so none or one.

Its `render` puts each status in words:

```ts
// [render] .create_item
export function render(ctx: RenderContext, page: Page): void {
  const { existing, items } = ctx.prefetched;
  switch (ctx.status) {
    case "ok":
      page.html(item_list(existing ? items : [{ id: ctx.id, name: ctx.data.name }, ...items]), {});
      page.sig({ name: "", message: `Added ${ctx.data.name}.` });
      return;
    case "name_missing":
      page.sig({ message: "Give the item a name." });
      return;
    case "name_too_long":
      page.sig({ message: "A name is at most 100 characters." });
      return;
  }
}
```

**An action sends back what it changed.** `page.html` sends the list, which
takes the place of the one with its `id`. The rows were read before the
write, so the new item is added to them. `page.sig` sets signals of the page
that called: it fills in `message` and empties `name`
([after a write](after-a-write.md)).

Return `null` from `route` only for a request that makes no sense at
all. The caller is then told no more than "This could not be done". For
anything a person can cause, let it through and answer with a status,
as here. A form of several fields says what is wrong beside each
([a message beside each field](forms.md#say-what-is-wrong-beside-each-field)).

The build checks that `render` has a `case` for each status `handle`
returns, and for no other: a `case` that is misspelled, or that is left
over from a status you removed, stops the build
([statuses](actions.md#a-status-and-the-render-that-shows-it)).

## Change something

In `src/list_items.ts`, change `<h1>Items</h1>` to
`<h1>What shall we eat?</h1>` and save. When `dev` says

```
rebuilt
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
([how a database changes](changing-a-live-site.md#change-a-table)).

A migration that was applied is not changed again. For the next change,
write the next number.

## Add an action

Make `src/add_vote.ts`:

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
    vote: db.query("SELECT item_id FROM votes WHERE item_id = ?1 AND visitor = ?2", [ctx.id, ctx.visitor]),
  };
}

// [handle] .add_vote
export function handle(ctx: HandleContext, db: WriteDb): string {
  if (!ctx.prefetched.item) return "not_found";
  if (ctx.prefetched.vote) return "already_voted";
  db.execute("INSERT INTO votes (item_id, visitor) VALUES (?1, ?2)", [ctx.id, ctx.visitor], {});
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
}
```

- `db.query` reads one row, or `null`. `db.queryAll` reads a list.
- `ctx.visitor` is the browser's id. The server gives each browser one,
  in a cookie. Signing people in is yours to add
  ([sessions](sessions.md)).

## Show it, with a button per row

Everybody watches the same vote, so other people's votes must appear by
themselves. That is what a **live** page is for. When any action writes to a
table the page read, the server renders the page again and sends it to every
browser that has it open ([live pages](live-partial-updates.md)).

In `src/list_items.ts`, say so under the address:

```ts
// match GET /
// live
```

Read the votes with the items: in `prefetch`, put this query in place of the
one there:

```ts
    items: db.queryAll(
      `SELECT items.id, items.name, COUNT(votes.visitor) AS votes
       FROM items LEFT JOIN votes ON votes.item_id = items.id
       GROUP BY items.id
       ORDER BY votes DESC, items.created_at DESC, items.id
       LIMIT 50`, [],
    ),
```

Show them, each row with a button. `item_list` becomes:

```ts
/** The items as the page shows them. */
export function item_list(items: { id: string; name: string; votes: number }[]): string {
  const rows = items.map((item) => `<li id="item-${item.id}" data-id="${item.id}">
  ${item.name}: ${item.votes}
  <button onclick="vote(this)">Vote</button>
</li>`);
  return `<ul id="items">${rows.join("") || `<li id="empty">No items yet.</li>`}</ul>`;
}
```

And in the page's script, after `add`, write what the button does. It has to be
in the same file as the button:

```js
async function vote(button) {
  await action.add_vote(button.closest("li").dataset.id, {});
}
```

The row's id is the server's, so it goes in an attribute, `data-id`,
and the handler reads it from there.

The server draws a live page's list, so an action may not. In
`src/create_item.ts`, take out the line with `page.html`, the line above
`switch`, and the import of `item_list`. Its `prefetch` has nothing to read any
more:

```ts
// [prefetch] .create_item
export function prefetch() {
  return {};
}
```

Save. `dev` compiles the server again, as there is a new action and a
new query, which takes a few seconds. When it says `rebuilt`, reload the
page, open it in a second window, and vote. The
count goes up, in both windows, and the most votes come first. Vote for
the same item again: "You have already voted for Milk."

The list moved, and `add_vote` says nothing about a list. The page read
`votes`, `add_vote` wrote it, and that is enough.

## Watch the rule hold

Your `handle` asks before it writes, so the database never has to
refuse. Suppose someone forgets. In `src/add_vote.ts`, delete this
line, and save:

```ts
  if (ctx.prefetched.vote) return "already_voted";
```

You do not get as far as voting. The build refuses it, and `dev` says
so where it runs:

```
error[render_status_unreturned]: a [render] tests for a status its [handle] does not return
  --> src/add_vote.ts:30:10
   |
29 |       return;
30 |     case "already_voted":
   |          ^^^^^^^^^^^^^^^ never the status here
```

`render` still has words for a status that nothing returns now, so one
of the two is a mistake. The app that was running goes on running, with
the rule in it. Put the line back, and save.

The build cannot see every mistake. Here is one it accepts. In
`prefetch`, the query that looks for an earlier vote ends in
`[ctx.id, ctx.visitor]`. Write them the wrong way round:

```
    vote: db.query("SELECT item_id FROM votes WHERE item_id = ?1 AND visitor = ?2", [ctx.visitor, ctx.id]),
```

Save. When `dev` says `rebuilt`, reload the page, and vote for an item you have voted for. `handle` now finds no
earlier vote, and writes a second one. The database refuses it. The
page says "This could not be done" and "Nothing was changed", the count
stays as it was, and under `dev` the page also shows why:

```
error[write_constraint]: .add_vote: a rule of the table refused a write
  --> src/add_vote.ts:21:3
  = saved: nothing
  = cause: UNIQUE constraint failed: votes.item_id, votes.visitor, in write 1: INSERT INTO votes (item_id, visitor) VALUES (?1, ?2)
```

Under that are two commands. `kissly failures` prints the whole
record, and `kissly replay` runs your code again on the same request
([when something fails](failures.md)). People who use your app see only
a reference number.

This is how a rule is divided: the schema makes it impossible to break,
and the handler makes it polite. Put `[ctx.id, ctx.visitor]` back.

## Write the rule as a test

You tried the rule by hand. Write it down, and it is tried each time you
change something.

Make a folder `tests`, beside `src`, and in it `one_vote.test`:

```test
test: a person votes for an item once

ann POST /items/$milk {"name": "Milk"}
    -> create_item ok
ann POST /items/$milk/votes
    -> add_vote ok
    shows "You voted for Milk."
ann POST /items/$milk/votes
    -> add_vote already_voted
    shows "You have already voted for Milk."

bob POST /items/$milk/votes
    -> add_vote ok
expect SELECT count(*) FROM votes WHERE item_id = $milk
    -> 2
```

A line at the margin is what a person does. Under it is what you expect:
the action that answers, its status, and what the page says. `$milk` is an
id the test makes. The last step reads the database.

Run it, in the project's folder:

```
kissly check
```

```output
1 test passed, 5 steps
6400 random requests in 32 runs: nothing went wrong
no unit test ran: `node --import tsx --test --test-reporter=spec "src/**/*.test.ts"` found none
```

Your own `route`, `prefetch`, `handle` and `render` ran, on a database
made from your migrations. The one `dev` uses was not touched. Then
`check` sent requests of its own, to find mistakes you did not think of.
The last of these lines is about the tests of your functions, and this app
has none ([where a test goes](testing.md#where-a-test-goes)). Under them
stands `check passed`.

Now make a mistake that the build accepts, and that you would not notice
alone in your browser. In `prefetch`, the query forgets to ask whose vote:

```
    vote: db.query("SELECT item_id FROM votes WHERE item_id = ?1", [ctx.id]),
```

Run `kissly check`:

```output
failed: a person votes for an item once
  --> tests/one_vote.test:13:17
   |
12 | bob POST /items/$milk/votes
13 |     -> add_vote ok
   |                 ^^ it answered `already_voted`
   |
   = page: { message : You have already voted for Milk. }
   = again: kissly replay --data=framework/check/runs/one_vote 10ea073de9aa
```

It names the line, says what happened instead, and shows the page Bob
got. That is why the test has a Bob: a rule about a person needs a second
person. Put the query back, and run `check` again.

## Where to go next

[Start here](start.md#open-next-only-when) says which page to open, and when.

On GitHub:
[this app, finished](https://github.com/hireAlanAyala/kissly/tree/main/examples/first-app),
and [a whole shop](https://github.com/hireAlanAyala/kissly/tree/main/examples/ecommerce-ts).
