# Live pages: a page that updates itself

This page describes live pages over Datastar, which the example still
uses until it moves to the framework's own browser client; with that
client, `// live` under the route's `// match GET` is all a live page
needs, and the page opens its stream by itself.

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

The route takes only an id of 32 hex digits, because the render puts the
id into an attribute and a Datastar expression. The query finds the
order only for the browser that placed it, or the user signed in there:
a stream is rendered for the browser that opened it, so anyone else's
stream shows "not found" and is sent nothing when the order changes.

The render writes the whole document with `page.html(...)`, with one
element that asks for the same route with Datastar:

```ts
function orderPage(id: string, content: string): string {
  return `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>Order</title>
<script type="module" src="https://cdn.jsdelivr.net/gh/starfederation/datastar@1.0.0-RC.7/bundles/datastar.js"></script>
</head>
<body>
<div id="order" data-init="@get('/orders/${id}', {retry: 'error'})">
${content}
</div>
</body>
</html>`;
}
```

`{retry: 'error'}` makes Datastar ask again when the stream is answered
with an error status, as a proxy answers while the server restarts
("Behind a proxy", below). Without it, Datastar stops for good at the
first such answer. It changes nothing else: measured in Chromium
through Caddy, a refused stream still waited the retry the server told
it, and a stream's ten-minute end was asked again one second later, as
without it.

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
action with no `[render]`, and on one whose `handle` may write or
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

- Load Datastar 1.0.0-RC.7, as above, and open the stream with
  `{retry: 'error'}`.
- Write the whole document with `page.html(...)` in `render`, for the
  navigation and for the stream alike.
- Give the element that opens the stream a stable `id`, and never
  change its `data-init` text. Nothing on the page may patch that
  element in Datastar's `replace` mode. Either makes Datastar open the
  stream again on every update: measured, about 5,000 requests in 4
  seconds.
- One stream per page. A browser may hold four streams at once,
  across all its tabs.

## What survives an update

Datastar morphs the open page into each page it is sent: elements are
matched by `id`, and a matched element is updated in place. Measured in
Chromium:

- With stable ids, typed text, focus, the caret, a checkbox, a
  `<select>`, a scrolled box's position and a selection of text all
  survived an update, an update that inserted an element above them
  included.
- Without ids, everything below an inserted element was replaced: typed
  text, focus, the checkbox, the select and the scroll position were
  lost, and inline scripts in the replaced part ran again.
- An open `<details>` or `<dialog>` is closed by every update, ids or
  not, unless it carries `data-preserve-attr="open"`.
- `data-ignore-morph` keeps an element as it is only when both the old
  and the new element have the same `id`.

So give every element a user can change, and every element above
which rows may be inserted, a stable `id`.

## A live page's render time

The pages a server sends again take at most a quarter of the sidecar's
time: after a page that took T to render, no other is rendered for
three times T, measured from the CALL to its answer. With cheap pages,
64 open pages each still updated twice a second, but when one write
changed all 64 the last was sent up to about a second after it, not
half a second. A slow page updates less often: at 5 ms a render, each
of 64 open pages was updated about every 1.3 seconds, and requests
kept three quarters of the sidecar. Keep a live page's queries and
render quick.

A live page whose render passes the 5-second time limit stops the
sidecar, which is restarted. Its pages are then not rendered again for
30 seconds (doubling with each further time, up to 10 minutes), and a
browser that asks for one is told to wait; a navigation to the page
is answered as usual. The first page rendered in time ends the pause.

## Limits, and what the browser sees at each

| Limit | What happens past it |
|---|---|
| 64 streams open on a server | The page keeps what it has and asks again after 4 to 72 seconds: longer the more requests are being refused (measured in Chromium: each attempt came the told time later). It never gives up while refused. No handler runs for a refused request |
| 4 streams for one browser | The same: a fifth tab's page is not updated until another closes, or until the server rotates its streams |
| One send every 500 ms for a page | Changes within that time arrive together, as one update |
| The page's size: 65,095 bytes for a page of one line; each line break costs 15 bytes more | When the stream is first opened, the browser is told to ask again, as for a refused request, and keeps asking: the page shows no notice and is not updated while its page is too long. Later, the update is not sent; the server tries again after 1 second, then 2, 4, up to 30 |
| A first render that fails: the handler threw, the sidecar is restarting, the time limit passed | The same as a page too long when first opened: no notice, and the page becomes live by itself once it can be rendered |
| Ten minutes for a stream | The server ends it and Datastar opens it again after about a second. The page it gets is the current one, usually unchanged; the user sees nothing |
| 8 updates in a row that failed (about a minute and a half) | The server ends the stream and Datastar opens it again: from then on it is as for a first render that fails |
| 30 seconds to send one update (a reader taking under about 2 KB a second) | The server ends the stream; Datastar opens it again |
| A render that passed the time limit | The page's stream requests are told to wait out the pause (above), and open pages of it are not updated meanwhile |
| A stream request sent with the cookie of a session that changed in the last 5 seconds | Told to ask again after about a second, when the browser has the new cookie |

A navigation to the same route is not held to the stream's size limit:
it is answered like any page.

## Signing in and out

Signing in or out ends the open streams of that browser. Datastar
opens them again, and the pages come back rendered for the new user.

A live action's `handle` must not sign in or out. On a stream the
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
  page must be reloaded. Behind a proxy the attempts are answered by
  the proxy with an error status instead: with `{retry: 'error'}`
  Datastar asks again at the same interval for as long as it takes,
  and never gives up.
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

- `error` when an attempt is answered with an error status (a proxy's
  502 while the server is down).

To show that the page is reconnecting, wait two seconds before showing
it, since every stream's ten-minute end fires a `retrying` and the
page comes back about a second later, and hide it when a page arrives:

```html
<p id="reconnecting" hidden>Reconnecting…</p>
<script>
  let reconnecting = null;
  document.addEventListener("datastar-fetch", (event) => {
    const type = event.detail.type;
    if ((type === "retrying" || type === "error") && reconnecting === null) {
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

Render both notes hidden in the page `render` writes, and the scripts
in its `<head>`. Both were run on the example's order page in headless
Chromium with Datastar 1.0.0-RC.7: with the server stopped, the
reconnecting note appeared two seconds after the first failure and
went away when the server was back and the page arrived; after a
sign-out ended the stream, the page came back within a second and the
note never appeared; with the server stopped for good, the stale note
appeared after 151 seconds, on the tenth failed attempt. The
reconnecting note stays shown beside it. Behind a proxy, a server
restart gives `error` events, one per attempt, and never
`retries-failed`; the reconnecting note reacts to `error` for that
(the events were measured through Caddy; the note itself was run
directly only). The example's order page carries both notes.

## Not yet

- A live action must be written in TypeScript: the build refuses a
  live action with a Zig handler.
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
- `stream_pauses`, `streams_refused_paused`: renders of a live page
  that passed the time limit, and stream requests told to wait out the
  pause that followed.
- `streams_ended_failing`, `streams_ended_send_overdue`: streams ended
  after 8 failed updates in a row, or for a send of over 30 seconds.
- `streams_refused_session`: stream requests sent with the cookie of a
  session that had just changed.

A steady count of refusals means more pages are open than the 64
places; many failures mean a live page's handler is failing.

### Behind a proxy

Measured with nginx 1.24 and Caddy in front of the server, in Chromium:

- nginx needs `proxy_http_version 1.1;` in the location that passes
  to the server. With its default (HTTP/1.0 to the server) the page is
  answered once and is never live: the stream arrives whole and ends
  cleanly, and Datastar does not ask again.
- Buffering did not need turning off: the server's
  `X-Accel-Buffering: no` is enough, and updates arrived within a few
  milliseconds with nginx told to ignore that header too. Caddy needs
  nothing.
- While the server restarts, the proxy answers the page's attempt with
  a 502. Without `{retry: 'error'}` Datastar stops at that answer, for
  good, and the page needs a reload. With it, the page was live again
  1.5 seconds after the server was back.
- A refused stream's retry and a stream's ten-minute end behave as
  without a proxy.

Why it is built this way: `docs/internal/decision-live-updates.md`.
