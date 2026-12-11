# Live pages: a page that updates itself

A live page is sent again, without a reload, when the data it shows
changes. You write one line in its route, and the page asks for itself
with Datastar. The server keeps that request open and sends the page
again whenever a table the page read is written.

## Making a page live

The example's order page (`examples/ecommerce-ts/handlers/get_order.ts`)
is live. The route has `// live` under its `// match GET`:

```ts
// [route] .get_order
// match GET /orders/:id
// live
export function route(req: RouteRequest): RouteResult | null {
  return { id: req.params.id };
}

// [prefetch] .get_order
export function prefetch(msg: PrefetchMessage, db: PrefetchDb) {
  return {
    order: db.query("SELECT id, total_cents, items_len, status, timeout_at, payment_ref, payment_status, charge_id, email_status FROM orders WHERE id = ?1", msg.id),
  };
}
```

The render returns the whole document, with one element that asks for
the same route with Datastar:

```ts
function page(id: string, content: string): string {
  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Order</title>
<script type="module" src="https://cdn.jsdelivr.net/gh/starfederation/datastar@1.0.0-RC.7/bundles/datastar.js"></script>
</head>
<body>
<div id="order" data-init="@get('/orders/${id}')">
${content}
</div>
</body>
</html>`;
}
```

A browser that navigates to `/orders/<id>` gets the document, as for
any route. When the page loads, `data-init` makes a Datastar GET to the
same address. That request is the stream: the server answers it with
the page and keeps it open. Datastar replaces the open page with each
page it is sent, element by element, matched by id.

There is nothing else to write: no subscribe call, no publish call, no
list of what a write changes. The order page opened before the order
exists shows "not found", then the order once it is placed, then
"paid" when the worker's handler writes the payment, then "confirmed",
with no reload.

The build refuses `// live` on a route with no `// match GET`, on an
operation with no `[render]`, and on one whose `handle` may write or
dispatch a worker: a live page is rendered again and again, so it must
only read.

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

## What the page must do

- Load Datastar 1.0.0-RC.7, as above.
- Return the whole document from `render`, for the navigation and for
  the stream alike.
- Give the element that opens the stream a stable `id`, and never
  change its `data-init` text. Nothing on the page may patch that
  element in Datastar's `replace` mode. Either makes Datastar open the
  stream again on every update: measured, about 5,000 requests in 4
  seconds.
- One stream per page. A browser may hold four streams at once,
  across all its tabs.

## Limits, and what the browser sees at each

| Limit | What happens past it |
|---|---|
| 64 streams open on a server | The page keeps what it has and is told to ask again after 4 to 72 seconds: longer the more requests are being refused. Chromium, measured, asks again every second instead (the retry is lost when the connection ends). No handler runs for a refused request |
| 4 streams for one browser | The same: a fifth tab's page is not updated until another closes, or until the server rotates its streams |
| One send every 500 ms for a page | Changes within that time arrive together, as one update |
| The page's size: 65,095 bytes for a page of one line; each line break costs 15 bytes more | When the stream is first opened, the browser is told to ask again, as for a refused request, and keeps asking: the page shows no notice and is not updated while its page is too long. Later, the update is not sent; the server tries again after 1 second, then 2, 4, up to 30 |
| A first render that fails: the handler threw, the sidecar is restarting, the time limit passed | The same as a page too long when first opened: no notice, and the page becomes live by itself once it can be rendered |
| Ten minutes for a stream | The server ends it and Datastar opens it again after about a second. The page it gets is the current one, usually unchanged; the user sees nothing |

A navigation to the same route is not held to the stream's size limit:
it is answered like any page.

## Signing in and out

Signing in or out ends the open streams of that browser. Datastar
opens them again, and the pages come back rendered for the new user.

A live operation's `handle` must not sign in or out. On a stream the
server refuses such an answer and the sidecar's connection with it, and
the page is told to ask again, as for any first render that fails.

## Hidden tabs and server restarts

- A tab that is hidden closes its stream within milliseconds; when it
  is shown again it opens the stream, and gets the current page with
  whatever changed meanwhile.
- When the server stops, Datastar tries again after 1, 2, 4, 8 and 16
  seconds, then every 30 seconds, and the page comes back by itself
  once the server is up. After ten failed attempts in a row (about two
  and a half minutes when each fails at once) it gives up, and the
  page must be reloaded.
- When only the sidecar is down or restarting, the server is still up
  and tells the page to ask again; the page comes back by itself once
  the sidecar is, and Datastar does not give up meanwhile.

## Showing that a page has stopped updating

Datastar tells the page about its requests with a `datastar-fetch`
event on `document`. Its `detail.type` is:

- `started` when the stream is first asked for;
- `retrying` after each attempt that failed, the end of a stream at
  its ten-minute lifetime included;
- `retries-failed` once it has given up;
- `finished` when the request is over for good;
- `datastar-patch-elements` for each page the stream brings.

To tell the user that the page needs a reload:

```html
<p id="stale" hidden>This page has stopped updating. Reload it to see changes.</p>
<script>
  document.addEventListener("datastar-fetch", (event) => {
    if (event.detail.type === "retries-failed") {
      document.getElementById("stale").hidden = false;
    }
  });
</script>
```

To show that the page is reconnecting, wait two seconds before showing
it, since every stream's ten-minute end fires a `retrying` and the
page comes back about a second later, and hide it when a page arrives:

```html
<p id="reconnecting" hidden>Reconnecting…</p>
<script>
  let reconnecting = null;
  document.addEventListener("datastar-fetch", (event) => {
    const type = event.detail.type;
    if (type === "retrying" && reconnecting === null) {
      reconnecting = setTimeout(() => {
        document.getElementById("reconnecting").hidden = false;
      }, 2000);
    }
    if (type === "datastar-patch-elements") {
      clearTimeout(reconnecting);
      reconnecting = null;
      document.getElementById("reconnecting").hidden = true;
    }
  });
</script>
```

Render both notes hidden in the page `render` returns, and the scripts
in its `<head>`. Both were run on the example's order page in headless
Chromium with Datastar 1.0.0-RC.7: with the server stopped, the
reconnecting note appeared two seconds after the first failure and
went away when the server was back and the page arrived; after a
sign-out ended the stream, the page came back within a second and the
note never appeared; with the server stopped for good, the stale note
appeared after 151 seconds, on the tenth failed attempt. The
reconnecting note stays shown beside it.

## Not yet

- A live operation must be written in TypeScript: the build refuses a
  live operation with a Zig handler.
- Pages are sent again for a whole table. A write to one order renders
  every open order page, and each unchanged one is not sent.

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

A steady count of refusals means more pages are open than the 64
places; many failures mean a live page's handler is failing.

Why it is built this way: `docs/internal/decision-live-updates.md`.
