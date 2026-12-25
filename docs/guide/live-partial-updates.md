# Live pages: a page that updates itself

A live page is sent again, without a reload, when the data it shows
changes. You write one line in its route, `// live`. The page's own
script opens a request to the same address and the server keeps it
open: a stream. The server sends the page again on it whenever a table
the page read is written.

## Making a page live

The example's order page (`examples/ecommerce-ts/handlers/get_order.ts`)
is live. The route has `// live` under its `// match GET`:

```ts
// [route] .get_order
// match GET /orders/:id
// live
export function route(req: RouteRequest): RouteResult | null {
  if (!/^[0-9a-f]{32}$/.test(req.params.id)) return null;
  return { id: req.params.id };
}

// [prefetch] .get_order
export function prefetch(ctx: PrefetchContext, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref, payment_status, charge_id, email_status FROM orders WHERE id = ?1 AND (visitor = ?2 OR user_id = ?3)", ctx.id, ctx.visitor, ctx.user),
  };
}
```

There is nothing else to write: no element that asks, no subscribe or
publish call, no list of what a write changes. The render writes the
whole document with `page.html(...)`, and the same render serves the
first load and every update.

**The page's script must be there.** The build adds it to a project
that has something for it to do: a `{{ }}`, a handler such as
`onclick`, a `<script type="kissly">` or a `page.run`, in any page. A
project with none of these is given no script, and a page of it marked
`// live` loads once and is never updated. The build does not warn of
that today.

The query finds the order only for the browser that placed it, or the
user signed in there. A stream is rendered for the browser that opened
it, so anyone else's shows "not found" and is sent nothing when the
order changes.

The order page opened before the order exists shows "not found", then
the order once it is placed, then "paid" when the worker's handler
writes the payment, with no reload.

The build refuses `// live` on a route with no `// match GET`, on an
action with no `[render]`, and on a cron or a worker. As on every GET,
it refuses a `handle` that may write, dispatch a worker or change the
session: a live page is rendered again and again, so it must only read.
A live action must be written in TypeScript: the build refuses one with
a Zig handler.

### Part of a page

A call of a live action from a page's code opens a stream too:

```ts
await action.get_inventory(null, { filter: "tea" });
```

The promise resolves when its first page arrives, and its markup is
drawn by its elements' ids. Called again with another filter, it
replaces the stream it opened before. If its handler fails, the page
shows the failure notice, as for any call, and no stream is opened.

Two live actions must not draw one inside the other's element: the
first to draw keeps it, and the other's markup is not applied.

## What makes it update

The page is sent again when a transaction that wrote a table the page
read has been saved. Which tables a page read is known from its
queries; you do not declare it. The order page reads `orders`, so any
write to `orders` renders it again, whoever made it: a request, a
worker's handler, a cron, or the `sqlite3` tool run on the database
file.

- A write to a table the page did not read sends nothing.
- A page that comes out the same as the last one sent is not sent. A
  write to another order in `orders` renders the page again, finds it
  unchanged and sends nothing.
- A failed request or handler saved nothing, so it sends nothing.

What does not reach a page is anything that is not in the database. A
worker's result reaches it only through what the worker's handler
writes. Do not print the time on a live page: a page that prints `now`
differs every time it is rendered, so it is sent on every write to any
table it reads.

## What an update does to the open page

The page is changed into the one that arrived, element by element,
matched by `id`:

- Focus, the selection, scroll positions and text a person has typed
  are kept. A form control's typed value is replaced only when the
  server's own value for it changed between the two pages.
- Signals (`sig`) keep their values. A signal is changed only by the
  page's code and by a render's `page.sig(...)`.
- An open `<details>` is closed by an update, unless it carries
  `data-preserve-attr="open"`.
- The document's title is taken from the new page; the rest of `<head>`
  stays as first loaded.
- `page.run(...)` in a live render runs once for each page that
  differs from the last, and not again when a stream is opened again
  with the same page.

Give every element a user can change, and every element above which
rows may be inserted, a stable `id`.

**A call cannot draw inside what a stream draws.** The order page's
stream draws its whole body, so markup in the answer of an action called
from it is not applied there; the stream's next page shows the change.
Say what happened with a signal instead (`page.sig({ message: ... })`),
as `retry_payment.ts` does. `tiger-web dev` tells you in the browser's
console when it left markup out.

## A live page's render time

The pages a server sends again take at most a quarter of the sidecar's
time: after a page that took T to render, no other is rendered for
three times T, measured from the CALL to its answer. With cheap pages,
64 open pages each still updated twice a second. A slow page updates
less often: at 5 ms a render, each of 64 open pages was updated about
every 1.3 seconds. Keep a live page's queries and render quick.

A live page whose render passes the 5-second time limit stops the
sidecar, which is restarted. Its pages are then not rendered again for
30 seconds (doubling with each further time, up to 10 minutes), and a
browser that asks for its stream is told to wait; a navigation to the
page is answered as usual. The first page rendered in time ends the
pause.

## Limits, and what the browser sees at each

"Asks again" below is done by the page's script, by itself, for as long
as the page is open.

| Limit | What happens past it |
|---|---|
| 64 streams open on a server | The page keeps what it has and asks again after 4 to 72 seconds: longer the more requests are being refused. No handler runs for a refused request |
| 4 streams for one browser, over all its tabs | The same: a fifth tab's page is not updated until another closes, or until the server rotates its streams |
| One send every 500 ms for a page | Changes within that time arrive together, as one update |
| The page's size: 65,041 bytes for a page of one line; each line break costs 8 bytes more | A page too long is refused as its document is, before anything is sent. One that grows too long while open: the update is not sent; the server tries again after 1 second, then 2, 4, up to 30 |
| A first render that fails: the handler threw, the sidecar is restarting, the time limit passed | The page asks again, and becomes live by itself once it can be rendered |
| Ten minutes for a stream | The server ends it and the page opens it again after about a second. The page it gets is the current one, usually unchanged; the user sees nothing |
| 8 updates in a row that failed (about a minute and a half) | The server ends the stream and the page asks again: from then on it is as for a first render that fails |
| 30 seconds to send one update (a reader taking under about 2 KB a second) | The server ends the stream; the page asks again |
| A render that passed the time limit | The page's stream requests are told to wait out the pause (above), and open pages of it are not updated meanwhile |
| A stream request sent with the cookie of a session that changed in the last 5 seconds | Told to ask again after about a second, when the browser has the new cookie |

A stream asked for twice in a row without success makes the page say
so: "This page is not receiving live updates.", in the place where a
failure's notice is shown. The line goes by itself when an update
arrives again. You write nothing for it.

## Signing in and out

Signing in or out ends the open streams of that browser. The page
opens them again after about a second, rendered for the new user.

A live action's `handle` must not sign in or out. On a stream the
server refuses such an answer and the sidecar's connection with it, and
the page is told to ask again, as for any first render that fails.

## When the connection or the server goes away

- When the server stops, the page asks again after about 1, 2, 4
  seconds and so on, up to a minute apart, and never gives up. The line
  above is shown from the second failure until the page is updated
  again.
- A stream that has been silent for 70 seconds is closed by the page
  and opened again: the server writes something at least every 30.
- After a deploy the page is of an older build than the server. At
  its next request it says "This page is out of date. Nothing was
  changed. Reload to continue.", and it opens no stream again until it
  is reloaded.
- A page left by a link closes its streams, and one that comes back
  from the browser's back/forward cache opens them again.

## For the operator

The server's metrics lines include:

- `streams_open`: streams open now.
- `streams_refused`: stream requests refused for want of a place.
- `streams_first_render_failed`: stream requests told to ask again
  because their first page could not be given (its render failed, or
  the stream was ended first).
- `stream_rerenders_sent`, `stream_rerenders_unchanged`,
  `stream_rerenders_failed`: pages rendered again and sent, the same as
  the last and not sent, or failed and to be tried again.
- `stream_pauses`, `streams_refused_paused`: renders of a live page
  that passed the time limit, and stream requests told to wait out the
  pause that followed.
- `streams_ended_failing`, `streams_ended_send_overdue`: streams ended
  after 8 failed updates in a row, or for a send of over 30 seconds.
- `streams_refused_session`: stream requests sent with the cookie of a
  session that had just changed.

A steady count of refusals means more pages are open than the 64
places; many failures mean a live page's handler is failing.

Pages are rendered again for a whole table: a write to one order renders
every open order page, and each unchanged one is not sent.

### Behind a proxy

- A proxy that speaks HTTP/1.0 to the server, which nginx does without
  `proxy_http_version 1.1;` in the location that passes to it, makes no
  stream possible. The page is then answered once at a time and asks
  again after 4 to 72 seconds: a slow poll, not live updates.
- Caddy needs nothing, but not its `response_buffers`: a proxy that
  holds the response back until it ends shows the page nothing new.
  What was measured: "A proxy in front" in `build-dev-deploy.md`.
- The server sends `X-Accel-Buffering: no`, which nginx reads as "do
  not hold this response".

Why it is built this way: `docs/internal/decision-live-updates.md`.
