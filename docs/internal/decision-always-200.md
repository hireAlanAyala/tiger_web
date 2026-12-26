# Design 002: Always 200

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** The rule stands: every answer is 200. A
call's failure is the engine's notice, not a Datastar event.

**2026-12-26: a request over the server's limits is answered too.** A
body over the project's limit, or an address and headers over 8,192
bytes, had its connection closed with no answer, and the person saw the
browser's own error. It gets 200 and the framework's page now, or the
engine's notice: nothing was changed, what was sent is too large, and
the limit. Not 413, 414 or 431, for the reasons below. The answer is
sent at once and what the client still sends is read and dropped, within
bounds, because a socket closed with unread bytes is reset and the page
is lost (`src/framework/connection_refusal.zig`). The connection is never
used for another request.

A **malformed** request is still closed with no answer: when a server
cannot say where a request ends or whose it is (two lengths, a transfer
coding, a line that is no header), whatever it writes may reach another
request of a proxy in front. A browser sends none. TigerBeetle likewise
ends the connection of a peer whose message is invalid.

## Problem

Tiger_web returned HTTP 4xx/5xx status codes for application errors:
401 for auth failure, 404 for not found, 409 for conflicts, 410 for expired
orders, 503 for storage errors. These status codes serve no one:

- **Humans don't see them.** The browser renders the HTML body regardless of
  status code. The user sees "Order Expired" because the HTML says so, not
  because the status line says 410.

- **Datastar throws on them.** Any non-2xx/3xx response triggers Datastar's
  error handler, which prevents the HTML from being painted. A well-rendered
  error page inside a 409 response is invisible to the user — Datastar
  discards it and throws.

- **No machine consumers exist.** There is no JSON API client parsing status
  codes. The only consumers are browsers and Datastar, both of which need the
  HTML body, not the status code.

- **Two signals for one fact.** The status code and the HTML body both encode
  the result. When they disagree (nice error page + 500 status), Datastar
  follows the status code and the user sees nothing. Two signals for one fact
  is a bug waiting to happen.

The SSE path already proved this: follow-up responses are always HTTP 200, with
errors delivered as `<div class="error">` fragments. The non-SSE path was the
inconsistency.

## Decision

Every response is HTTP 200 OK. Always. The HTML body is the only error channel.

`http.status_line()` returns `"HTTP/1.1 200 OK\r\n"` for all `message.Status`
values. A comptime assertion in `http.zig` checks every `Status` variant
produces 200, so adding a new variant cannot silently introduce a non-200 code.

Auth failures render the dashboard page (which includes the token input) for
non-SSE requests, or an SSE error fragment for Datastar. No 401, no
`WWW-Authenticate` header.

### What 200 means

HTTP 200 means "I successfully produced a response for you." The response
itself tells the human what happened — "Order Expired", "Not Found",
"Unauthorized". This is the same semantics as a search engine returning
"No results found" with a 200: the request was processed, here is the answer.

### HOWL

This follows the HOWL (Hypermedia On Whatever you Like) principle: when HTTP
is your UI transport and humans are your consumers, status codes are
transport-level metadata (did the server process the request?), not
application-level metadata (was the business operation successful?). The
application result lives in the HTML.

Datastar's author articulates this as: "If you get a client error or server
error when you control both sides then it's a bug." The 4xx/5xx codes exist
for machines that need to discriminate error types programmatically. Humans
read HTML.

### "It's a teapot": the owner's name for it

The owner calls this philosophy "it's a teapot", inherited from
Datastar's founder and taken up in a discussion of HOWL on 2026-03-09
(recovered from the owner's architecture chat on 2026-12-07, where that
discussion is titled "I'm a Teapot"). When the application controls both
the server and the interface, the client never gets a traditional HTTP
error status: a failure is something the interface shows. The name is
the philosophy, not HTTP 418, which is sent no more than any other
error status. The developer does not choose an HTTP status either: a
handler returns a status of its domain (`ok`, `not_found`, ...), and its
render turns that into a page. That discussion allowed 3xx as well as
2xx; this record narrows it to 200.

The philosophy itself, for the client and for the developer, is
recorded in `decision-teapot.md`; this record is how the server keeps
it with its client.

## Options considered

**Keep 4xx/5xx for non-SSE, 200 for SSE.** Rejected — two error models for
the same application. The SSE path already proved that 200 + HTML error
fragments works. Extending the same model to all responses eliminates a
category of bugs (Datastar discarding error pages).

**Return 4xx/5xx and teach Datastar to handle them.** Rejected — fighting the
framework. Datastar treats non-2xx as errors by design. Even if we forked it,
the next version would break us.

**200 for auth, keep 4xx for business errors.** Rejected — arbitrary boundary.
If "Order Expired" is fine as 200 + HTML, so is "Not Found". Partial adoption
creates a rule that's harder to remember than "always 200".

## Simplifications

Always-200 eliminated several concepts:

- **`http.status_line()`** — deleted. The function accepted a `message.Status`
  and returned the same string for every variant. The status line is now a
  string literal at the two sites that produce HTTP headers (`backfill_headers`
  and `encode_sse_headers` in `render.zig`). No function, no parameter, no
  comptime assertion needed — the invariant is structural.

- **`http.encode_401_response()`** — deleted. Auth failures now go through
  `render.encode_response()` with `status: .unauthorized`, which renders the
  full dashboard page (token input visible) for non-SSE, or an SSE error
  fragment for Datastar. No separate `encode_unauthorized` function —
  unauthorized is just another error status.

- **`encode_error_body()` / `encode_error_body_end()`** — deleted. Non-SSE
  errors used to render a bare `<h1>Service Unavailable</h1>` page — no
  Datastar, no token input, no navigation, dead end. Now they render the full
  dashboard page via `encode_dashboard_page()`, giving the user a recovery
  path. This is the same response as auth failure and page_load_dashboard with
  empty data.

- **`backfill_headers` status parameter** — removed. The function wrote
  `http.status_line(status)` which always returned `"HTTP/1.1 200 OK\r\n"`.
  Now it writes the literal string directly.

- **`message` import in `http.zig`** — removed. `http.zig` no longer
  references `message.Status`. It's a pure parser again.

## Invariant enforcement

The always-200 invariant is structural — there is no function that maps
application status to HTTP status code. The string `"HTTP/1.1 200 OK\r\n"`
appears as a literal in exactly two places: `backfill_headers` (non-SSE) and
`encode_sse_headers` (SSE). There is no mechanism to produce a non-200 response.

Additionally enforced by tests:

1. **Render fuzzer (`render_fuzz.zig`)**: every generated response — full page,
   SSE fragment, follow-up, auth failure, error — asserts the output starts
   with `"HTTP/1.1 200 OK\r\n"`. Non-SSE errors assert `<!DOCTYPE html>` and
   `Content-Length`. SSE errors assert `<div class="error">` and valid framing.

2. **Render unit tests**: `encode_response` (including `status: .unauthorized`)
   and `encode_followup` tests all assert `"HTTP/1.1 200 OK\r\n"`.

3. **Sim integration test**: `"auth failure -- 200 with login page, not 401"`
   sends a request without a token and asserts the response is 200 with the
   full dashboard page (token input visible).

4. **Sim integration test**: `"storage err fault -- renders dashboard page"`
   injects a storage error and asserts the response is 200 with the full
   dashboard page.

## What changed

| File | Change |
|---|---|
| `http.zig` | Deleted `status_line()`, `encode_401_response()`, `message` import. Pure parser. |
| `message.zig` | Added `Status.unauthorized`. Auth is just another error status. |
| `render.zig` | Added `encode_dashboard_page()`, `empty_dashboard` constant. Deleted `encode_error_body()`, `encode_error_body_end()`, `encode_unauthorized()`. Non-SSE errors render dashboard. `backfill_headers` hardcodes 200. |
| `server.zig` | Auth failure calls `render.encode_response()` with `.unauthorized` status. |
| `render_fuzz.zig` | Auth failures go through `encode_response`. Asserts non-SSE errors render dashboard. |
| `sim.zig` | Auth failure test. Error tests use Datastar for error-text assertions. |

## Caching

Status codes matter to caches, proxies, and CDNs — a cached 200 "not found"
page is a cached error. Tiger_web has no caching layer, no CDN, no reverse
proxy. Same-origin, single-process, `Cache-Control: no-cache` on every
response. If a caching layer is added, this decision should be revisited.

## Exceptions: the framework failing, not the app answering

**Removed from the code on 2026-12-10 (da17a4c).** No response is
anything but 200 now. A request the framework cannot carry out gets
200 and the framework's own page (`src/framework/failure_page.zig`): a
whole document for a navigation, one Datastar event that appends a
notice for a Datastar request. It says only what is known: nothing was
changed and trying again can work; nothing was changed and trying
again will not help; or the changes were saved and the page could not
be shown. The page is generic and plain, and a project cannot give its
own yet (owner, 2026-12-10). What follows is the record of the two
exceptions as they were.

**Contrary to the philosophy above (owner, 2026-12-07).** The 503 came
back with the sidecar on 2026-04-01 and the 500 on 2026-12-04, both
written by coding agents and never approved as exceptions: the owner's
position is that the client never sees a traditional status, the
framework's own failures included. They stay in the code until the
framework answers its failures with a page of its own, 200 and framed
for Datastar, that says whether anything was applied
(`docs/plans/limits.md`). What follows describes the code until then.

Two fixed responses were not 200. Neither is an outcome a handler
chose; both mean "the server did not carry your request out", which
is the transport-level fact a status code is for. Both close the
connection and carry a plain-text body, never a handler's page.

- **503** when the sidecar could not answer (down, timed out, sent a
  frame the server refused: one cut short, or writes from an operation
  that is not marked as a write). Nothing was applied. Retrying can
  work.
- **500** when a query the handler's prefetch declared, or a write the
  handler returned, failed (added 2026-12-04). Nothing of the request
  is applied: no write, no log entry, no worker dispatch. On a failed
  query the handler is not called, because "no rows" would look like
  an empty table. On a failed write its page is not sent, because it
  was rendered as if the writes had happened. Retrying gives the same
  failure until the handler or the schema is fixed.
