# Decision: live updates

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** A live page needs only `// live`: the
engine opens its stream itself, a stream is sent `kissly` events, and
every stream and refusal ends with the terminating chunk. What Datastar
did below is history (`docs/plans/client-travel.md`).

Owner, 2026-12-11, after two design reviews and a browser experiment.
Built the same day. For users: `docs/guide/live-partial-updates.md`.

A page that is open in a browser is sent again when the data it shows
changes. The browser asks for it with a Datastar GET, and the server
keeps that request open: a stream. The server sends the page again
whenever a table the page read is written by a transaction that
committed. Nothing else causes a send.

## What the developer writes

One line, `// live`, under a route's `// match GET`:

```ts
// [route] .get_order
// match GET /orders/:id
// live
export function route(req: RouteRequest): RouteResult | null { ... }
```

and, in the page the render writes, an element that asks for the same
route with Datastar: `<div id="order" data-init="@get('/orders/<id>')">`
(`examples/ecommerce-ts/handlers/get_order.ts`). No topics, no
subscribe or publish call, no keys. The render writes the whole
document for a navigation and for the stream alike; Datastar morphs the
open page into it by id.

The build refuses `// live` on an operation that is a cron, a worker or
a mutation (its handle may write or dispatch), that has no `// match`,
whose match is not a GET, or that has no `[render]`; also a second
`// live` on a route, text after the word, and `// live` after any
other annotation (`live_check` in `src/annotation_scanner.zig`). The
project file carries `live_operations`, one bool per operation value,
and the framework holds it to the same rules at compile time
(`live_operations_check` in `src/framework/project.zig`). A live
operation whose handler is written in Zig is refused at compile time
(`src/app.zig`): only a sidecar's operation can be live for now.

A plain navigation to a live route is answered once, as any request.
So is a Datastar GET over HTTP/1.0, which has no chunked response, and
a request the sidecar's route sends to an operation that is not live.

An operation a worker's run submitted (a worker's completion until
2026-12-17) and a cron push nothing. A page changes because
writes were committed to a table it read, whoever committed them.

## The rules, as built

**When a stream is due.** The storage counts the commits that wrote a
table (`Commits` in `src/framework/storage.zig`: a u64 counter that
never wraps, asserted) and keeps, for each table, the counter at the
last commit that wrote it. Tables are marked only after COMMIT has
returned; a rolled-back transaction marks nothing. Writes run outside a
transaction are marked before the next transaction begins, or at the
tick. A stream keeps the tables its last render read and the counter
when that render was dispatched. It is due when one of its tables was
written after that counter. The commit path scans no streams.

**Which tables.** SQLite's authorizer reports each table a statement
reads or writes while SQLite prepares it, views, trigger bodies and
foreign key actions included. Each cached statement keeps both sets as
one u64 each. Tables are numbered by name, ignoring case, in the order
the connection first sees them: 63 names get a bit of their own, and
every later table, and any name over 128 bytes, shares the last bit, so
a write to one is taken as a write to all of them. A table SQLite names
by no name counts as every table. The capture stays on for a
statement's whole run, from binding to last step, because SQLite
prepares a statement again inside a step; what it reads then is added
to its sets, which only grow. A slot collects the reads of every
statement run for it (`slot_reads_begin`, `slot_reads_end` in
`server.zig`).

**Writes from outside.** Once a tick the server reads `PRAGMA
data_version`; when it has changed (the `sqlite3` tool, `tiger-web
schema apply`), every table is marked written. When it cannot be read,
every table is marked written too.

**Re-render.** A due stream's request, kept in its connection's receive
buffer, is dispatched again through the whole pipeline as a slot of its
own kind (`.stream`), with the identity the stream opened with and a
fresh operation time. A page whose checksum equals the last one sent is
not sent. A new event is never started while a send of the stream is in
progress.

**Admission** (`Streams.next` in `src/framework/live.zig`). Tried after
operations submitted for workers and crons. One re-render in flight for the whole
server: one sidecar runs handlers in turn, so each more would only
delay requests. While a connection waits for a slot, only a stream due
for more than 5 s goes first; a request waiting for the mutation turn
does not hold re-renders back. Streams are taken round robin. A stream
is not rendered within 500 ms of the end of its last render, so changes
inside that time arrive as one event.

**The budget** (`constants.live_rerender_wait_factor`). After a
re-render that took T, from its dispatch to the sidecar's answer, no
re-render starts for 3T, a stream overdue for 5 s included: re-renders
take at most a quarter of the sidecar's time, however many streams and
however slow their pages. The 500 ms gap alone did not bound it:
measured, 64 streams at 5 ms a render took 64% of the sidecar
(Evidence).
T is measured on the server's monotonic clock, the tracer's, which the
simulation moves by the tick. A re-render with no answer (its sidecar
killed or gone) sets no wait: its time is the pause's to answer.

**Failure.** A re-render that fails (the handler threw, the sidecar was
killed, the time limit passed, the page does not fit) sends nothing.
The stream stays due and is tried again after 1 s, doubling to 30 s.
After 8 failures in a row, not counting time limits, about a minute
and a half, the stream is ended without the terminating chunk
(`constants.live_rerender_failures_max`): the browser asks again, and
that request's first render decides. A
first render that fails (the same causes, or no sidecar ready) ends
its stream, and the request is answered as a refusal is: the stream's
headers, one `retry: N` chunk, the connection held and then ended
without the terminating chunk (`stream_first_render_failed` in
`server_stream_renders.zig`). So is
a request whose stream the server ended before its first page was sent.
N is the retry a refusal would be told at that moment
(`Streams.retry_now`), but it is not counted as a refusal: a failing
sidecar must not lengthen the waits of requests refused for no place.
The failure page would have been appended to a page that is otherwise
fine, and ended the response cleanly, after which Datastar never asks
again: a sidecar restart at the wrong moment left a tab stale until
reloaded. A request rerouted to an operation that is not live, a
navigation, and a request over HTTP/1.0 hold no place, and get the
failure page as any request does. A stream's render whose handle
answers a session change fails, as any GET's does (`get_writes`). The
failure page
is never written into a stream request, and a stream never borrows a
large response buffer.

**A render that hangs** (`constants.live_pause_min_ms`). A stream
render, first or re-render, that passes the request time limit has its
sidecar killed, and pauses its operation: 30 s, doubling for each
further time limit of the operation up to 10 minutes; a page of that
operation ends the pause and the doubling. While paused, its streams
are not rendered (they stay due), and a stream request for it is
refused before any handler runs, told to retry after at least what is
left of the pause (at most 60 s), and not counted as a refusal for no
place. A navigation to it is answered as any request. Without the
pause, the next re-render or the browser asking again hung the sidecar
again, and it was killed every 5 s for as long as the page was open
anywhere. The pauses are kept per operation, so another live page is
not affected.

**The page's size.** A page is sent in the connection's own 64 KiB send
buffer: at most 65,095 bytes for a page of one line
(`http_response.stream_page_max`). Each line break costs 15 bytes more,
so a page of nothing but line breaks fits up to 4,068 bytes
(`stream_page_fits`). A page over the limit fails; one over the limit
the SDK applies to any page is a violation.

**Places.** 64 of the 128 connections may be streams, and one visitor
(one browser's cookie) may hold 4: a browser opens at most six
connections to a host, and two are left for the page's own requests. A
stream request with no place is refused before any handler runs and
before any CALL: the stream's headers, one chunk with `retry: N`, and
the connection held open for 200 ms, then ended without the
terminating chunk, so the browser asks again after N ms. No page is rendered; the browser already has
it. N is 50 ms for each refusal in the last 5 s (counted in 500 ms
buckets, so up to 0.5 s more), at least 5 s and at most 60 s, moved up
to 20% either way at random. Each such answer is a 200, so Datastar
starts its count of failures again: a browser being refused never
gives up.

**The hold** (`constants.live_refusal_hold_ms`, a connection state of
its own, `.refusing`). Ended in the same moment as the chunk, the
connection's end reaches the browser with it, and its fetch reports a
network error before Datastar's reader is given the chunk: the retry
is never read, and Datastar asks again after its own 1 s (Evidence).
So a refused connection is held after its answer is sent, its receive
armed as a stream's (a client that leaves or sends a byte ends it at
once), nothing more sent, and holds no place. Held refusals are a list
in the order they were sent, all held as long, so the tick looks only
at its head (`ServerStreams.periodic`). 200 ms is two hundred times the
measured edge. Each refusal holds one connection for it: the 64 beyond
the streams' are used up past 320 refusals a second, and then accepts
wait, as for any full server.

**A send that does not end** (`constants.live_send_max_ms`). A stream
whose send, an event or a heartbeat, has been in progress for 30 s is
ended. Measured, 8 readers taking 300 bytes a second held their places
about 100 s, until the kernel gave up on them (Evidence).

**Lifetime.** A stream ends after 10 minutes, moved up to 20% either
way at random, without the terminating chunk, so the browser opens it
again. Places rotate, and the cookie is read again.

**Identity.** The signed cookie, read when the stream opens. No session
table. A session change (sign-in or sign-out) committed for a visitor
ends that visitor's streams, a scan of at most 64 at that commit; a
stream whose request was still waiting for its first render is told to
ask again, as a first render that fails is. The change is also kept for
5 s in a list of 128 (`constants.live_session_window_ms`,
`live_session_changes_max`): within that time a stream request from
that visitor whose cookie names another user than the one just set (a
request sent before the new cookie arrived) is refused before any
handler runs and told to retry after 1 s. When the list is full the
newest change takes the oldest's place, with a warning. **Beyond the
5 s, a copied cookie still opens a stream**, as it can make any
request: signing out does not revoke it. A revoke does
(`decision-sessions.md`, "Revocation"): when it commits, every stream
of that user, whatever its visitor, is ended (`live.user_end`, a scan
of at most 64; each entry keeps the user it was opened for), and a
revoked cookie opens none after, since its user is resolved, at the
revoke's cutoff, in the call that opens the stream. A session that
expires while its stream is open keeps it until the stream's lifetime
ends; it is read again then.

**On the wire** (`src/framework/sse.zig`). `Transfer-Encoding:
chunked`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`; each
event is one chunk. No part of a stream is ever the terminating chunk.
A stream that has sent nothing for 30 s is sent an SSE comment (a
proxy closes an idle connection; nginx's default is 60 s).

**The connection** (`src/framework/connection.zig`). A state of its
own, `.streaming`. A receive stays armed into a one-byte buffer of its
own so that a closed tab is seen; any byte received ends the stream,
and so do bytes that came after the request. Ending a stream from either
side shuts the socket down, which makes the kernel give back the
receive and any send in flight; the connection is free only when both
have come back (`.closing`). `SimIO` models this as io_uring behaves.

**Counted** (`src/trace_event.zig`): `streams_open` (a gauge),
`streams_refused`, `streams_first_render_failed`,
`stream_rerenders_sent`, `stream_rerenders_unchanged`,
`stream_rerenders_failed`, `streams_refused_paused`,
`streams_refused_session`, `stream_pauses`, `streams_ended_failing`,
`streams_ended_send_overdue`.

## What the reviews changed

Two reviews of the design, the owner's architecture chat and a review
from TigerBeetle's principles, changed it before it was built:

- A request with no place is refused before any handler runs, and no
  page is rendered for it.
- The retry a refusal tells grows with the number refused, so browsers
  refused together do not come back together.
- Streams end after ten minutes, so places rotate and the cookie is
  read again.
- 4 streams for one visitor, not 6, so a page's own requests always
  have a connection.
- 500 ms between re-renders of a stream, not 100.
- One re-render in flight for the server.
- A stream due for over 5 s goes ahead of a connection waiting for a
  slot; before that, waiting requests go first.
- The stream has a connection state of its own, not a flag on
  `.sending`.

Two reviews of what was built, and a measurement run, added: the pause
after a time limit, the budget of 3T, the end after 8 failures in a
row, the end of a send in progress for 30 s, and the session window. A
re-render whose CALL cannot be sent was to wait for the tick; it
cannot happen (the shared memory is found ready just before, and is
never taken back), so it is asserted instead.

## Considered and not done

- **Topics and publish calls.** Every write would have to name what it
  changes, and every page what it shows. A publish forgotten is a page
  that stays stale with no error. SQLite already knows which tables a
  statement reads and writes, so there is nothing to write and nothing
  to forget.
- **Pushing from a completion's render.** A completion has no browser:
  which page, on which connection, for which user would be a second
  design. A page that reads the table the completion wrote is sent
  again anyway, rendered by its own handler for its own visitor. A
  worker's operation has no render at all since 2026-12-11: the build
  refuses a `[render]` on one, the SDK a module that exports one, and
  the server a completion's answer that carries a page.
- **Per-row invalidation.** It needs the rows or keys each query read
  and each write touched: more state per stream and work at every
  commit. A table is coarser and never misses a change; an unchanged
  page is not sent; measured, the cost of the extra renders to a writer
  is within the noise (Evidence). Deferred (`docs/plans/todo.md`).
- **A session table.** A read on every request and a schema the
  framework owns in every project (`decision-sessions.md`). Streams are
  in this one process's memory, so a session change ends them
  directly.
- **Push invalidation with a scan at commit.** Every commit would scan
  the streams, putting work proportional to the readers inside the
  writer's commit, the fan-out `decision-runtime-topology.md` warns
  about. The commit updates one counter per table written; streams are
  checked when the server asks, once a tick.
- **A framework API to tell a page it is no longer live.** Datastar
  already fires events for a request that fails and for one that gives
  up (`datastar-fetch`). The guide shows them; a second channel would
  add state to the protocol for what the browser already knows.
- **A clean end when no place is free.** Measured: a stream that ends
  with the terminating chunk is finished for Datastar, which never asks
  again, and the page stays stale until reloaded. A refusal ends as an
  error, after a hold long enough for the browser to read the retry
  ("The hold"), so the browser asks again after the retry it was told.

## What it does not cover

- **A copied cookie after sign-out**, more than 5 s after it, can still
  open a stream, as it can make any request: signing out does not
  revoke it (`decision-sessions.md`). A revoke of the user does, and
  ends the streams already open.
- **Expiry while open.** A stream opened by a cookie that expires
  during its lifetime runs to the lifetime's end (at most 12 minutes).
- **A permission row the page did not read.** A stream is sent again
  only when a table its page read is written. If whether a visitor may
  see the page depends on a row the page's queries do not read,
  changing that row neither ends the stream nor sends it again.
- **A reader that trickles** under 30 s an event. Each event waits for
  the last to be sent; a send is ended after 30 s, but a reader that
  takes each event in just under that holds its place, seeing pages
  late.
- **A live operation with a Zig handler** is refused at compile time
  (`docs/plans/todo.md`, "Live updates: a live operation with a Zig
  handler").
- **The page is the whole document each time**, at most what one event
  can hold: 65,095 bytes for a page of one line.
- **A server down for long.** Datastar retries a failed stream ten
  times in a row, waiting 1, 2, 4, 8 and 16 s and then 30 s between
  attempts (Datastar 1.0.0-RC.7's defaults), and then gives up: about
  two and a half minutes when each attempt fails at once. The page
  then needs a reload. Behind a proxy each attempt is a 502 instead,
  which `{retry: 'error'}` (the guide's) retries at a steady interval
  with no count, so the page never gives up.

## Evidence

All measured on 2026-12-11.

**Browser experiment, before building** (Chromium 158 headless,
Datastar 1.0.0-RC.7):

- With a response delimited by its close, a killed server looks like a
  finished stream and Datastar does not reconnect. Chunked, it is an
  error, and Datastar retries after 1, 2 and 4 s.
- A stream that ends cleanly is not reconnected.
- A `retry:` field is obeyed, with `retry: 'always'` and a response
  that ends cleanly. With the default options and an abrupt end, only
  if the end comes after the chunk is read ("The hold", below).
- Patching the element that opened the stream is safe when its
  `data-init` text is unchanged and the mode is not replace. Otherwise
  the stream is opened again on every patch: about 5,000 requests in
  4 s.
- A hidden tab closes its stream within milliseconds and opens it
  again when shown.
- Six connections per host.
- A Set-Cookie on a stream's answer is stored.

**After building**, the example in headless Chromium with the real
sidecar:

- The order page went from not found to pending, to paid (the worker's
  completion, 500 ms later) and to confirmed, with no reload.
- After the server was killed and started again, the page reconnected
  by itself in about 7 s, and a later write from the `sqlite3` tool
  appeared on it.
- Hiding the tab closed the stream; showing it again brought the
  change made meanwhile.

**A first render that fails**, the example in headless Chromium with
the real sidecar, its page carrying the guide's two notes
(`docs/guide/live-partial-updates.md`):

- With the sidecar kept down (the server up), hiding and showing the
  tab asked for the stream again. Each request was answered with the
  headers and a retry chunk; no failure notice was added to the page.
  The page became live by itself about a second after the sidecar was
  back, and a later write reached it.
- Before the hold, the retry told (4.4 to 5.8 s) was not applied:
  Datastar reported a network error and asked again every second.
- The "reconnecting" note appeared 2.0 s after the first `retrying`
  event, and was hidden when the next page arrived. After a sign-out
  ended the stream, the page came back in 1.0 s and the note never
  appeared.
- With the server killed for good, `retries-failed` came 151 s after
  the first failure, on the tenth attempt, and the "stopped updating"
  note appeared.

**The hold.** Why an end at once loses the retry: a page's own reader
of the same response (`fetch`, `getReader`) got `TypeError: network
error` from its first `read()` when the server closed at once, and the
chunk `retry: 1500\n\n` then the error when it closed 200 ms later.
Datastar 1.0.0-RC.7 reads the body with that reader (`cn`), applies a
`retry` line as soon as the line ends, before any blank line (`un`,
`case "retry"`, setting the interval `ie=d=$`), and on an error waits
`d` (`setTimeout(g, N)`, `N = a?.(E) || d`); a 200 resets its count of
failures and its wait to `ie` (`se=0, d=ie`). Our chunk is
`d\r\nretry: N\n\n\r\n`, a whole line. Measured with a test server,
25 attempts each, one Chromium per delay:

| Close after the chunk | Retry applied |
|---|---|
| at once | 0 of 25 |
| 1, 2, 5, 10, 20 ms | 25 of 25 each |
| 50, 100, 200, 500 ms | 25 of 25 each |

A retry of 20,000 ms was waited in full, three times. With the hold,
the example in Chromium: a visitor's fifth stream was refused five
times in a row, each next attempt the told N later plus about 207 ms
(the hold and the request), N from 4,280 to 5,840 ms; when one of the
four streams closed, the page was live at its next attempt. With the
sidecar held down, four answers "first page not given" were waited the
same way, and the page was live once the sidecar was back, with no
failure notice.

**Real sockets** (tests in `src/framework/io.zig`, run on Linux only,
on io_uring): after a shutdown a pending receive returns 0 and a
pending send fails; a close with a receive pending cancels nothing. So
a stream is ended by a shutdown, never a close. That kqueue behaves
the same is from reading its code and documentation, not from a test.

**SQLite prepares a statement again inside a step** whenever a bound
value may change its plan (`LIMIT ?1` does on every run), which is why
the capture stays on for a statement's whole run. The cost on the
pipeline benchmarks is about 2 to 3% (`list_products` 64.1 to 66.0 µs,
Debug).

**Cost with the real sidecar** (ReleaseSafe; scripts and raw results
of the measurement run kept outside the repository; 10 s of writes,
three runs each; a writer, and in the 5 ms runs a reader, each one
request at a time):

| Pages | Writes a second | Read p99 | Events a second a stream | A write seen after (median / p99 / worst) |
|---|---|---|---|---|
| No streams | 12,198 / 12,615 / 12,529 | 0.16 ms | | |
| 64 on the written order, cheap | 12,297 / 12,117 / 12,773 | | 2.0 | 250 / 495 / 502 ms |
| 64, each on its own order, round robin | 11,379 / 12,428 / 12,484 | | 1.9 | 250 / 495 / 502 ms |
| 64, a 55.6 KB page | 12,223 / 12,326 / 11,895 | | 2.0 | 250 / 490 / 502 ms |
| 64, a 5 ms render | 4,323 / 4,231 / 4,132 | 5.2 ms | 2.0 | 257 / 489 / 511 ms |

So a writer is seen about 250 ms later on average and 500 ms at worst,
the 500 ms gap; cheap renders cost a writer nothing measurable; a
55.6 KB page sent twice a second to 64 streams is about 7 MiB a second
(6,961 KiB). A 5 ms render was the exception: 64 × 2 × 5 ms is 64% of
the sidecar, and requests waited behind the re-renders.

**After the budget** (`live_rerender_wait_factor`, the same runs):

| Pages | Writes a second | Read p99 | Events a second a stream | A write seen after (median / p99 / worst) |
|---|---|---|---|---|
| 64, a 5 ms render | 8,945 / 9,092 / 9,077 | 0.22 to 0.26 ms | 0.77 | 658 / 1,498 / 1,918 ms |
| 64 on the written order, cheap | 12,458 / 12,602 / 12,618 | | 2.0 | 260 / 752 to 787 / 1,120 ms |

The 5 ms pages now take a quarter of the sidecar: the reader's p99 is
back near no streams, writes recover to three quarters, and each page
is sent every 1.3 s instead of every 0.5 s. Cheap pages keep their
rate and a writer loses nothing, but a write is seen later at the
tail: one write makes all 64 streams due at once, each re-render
waits three times the one before it, measured from dispatch to answer,
which is the sidecar's round trip more than the render (about 2 ms,
as the tail implies: 64 × 4 × 2.3 ms),
and the last of the 64 is sent up to about 600 ms after the gap would
have allowed. This is the price of the rule for cheap pages.

**Slow readers** (8 of the 64 streams read 300 bytes a second, 55.6 KB
pages, 180 s; three runs): the other 56 were served as before (a write
seen after 250 ms on average, 504 ms at worst; writes 11,994 to
12,076 a second). Each slow reader held its place for 100 to 107 s,
until the kernel's send timeout closed it, receiving about 34 KB and no
whole event. The 30 s rule (`live_send_max_ms`) now ends them first.

**Browsers** (the example's order page, headless; Chromium 160,
Firefox 162, WebKit 27.2): in each, an update arrived 1 to 34 ms after
its write; a refused fifth stream asked again the told retry later plus
199 to 211 ms, six times in a row; after the server was killed for
3.6 s the page was live again 3.4 to 5.5 s after it was back; a
stream's end at its lifetime (20 s in a build for the test) was asked
again 1.0 s later and the next write reached the page. Hidden tabs:
headless Firefox and WebKit report a background tab as visible, so
that was checked in Chromium only.

**Behind a proxy** (Chromium 160; nginx 1.24 with its default, with
`proxy_http_version 1.1`, with that and `proxy_ignore_headers
X-Accel-Buffering`, with that and `proxy_buffering off`; Caddy): with
nginx's default (HTTP/1.0 to the server) the page was answered once,
the stream ended cleanly, and Datastar never asked again. With HTTP/1.1
every variant and Caddy delivered updates within 1 to 6 ms, refusals'
retries were obeyed (told plus 195 to 213 ms) and lifetime ends were
asked again after 1.0 s; buffering did not need turning off. A server
restart behind any of them: the attempt during the outage got the
proxy's 502, and Datastar stopped for good. With `@get(url, {retry:
'error'})` (Datastar 1.0.0-RC.7 retries an error status then, at its
current interval, uncounted; a network error and a clean end are
handled as by default), through Caddy: the 502s were asked again 2 s
apart and the page was live 1.5 s after the server was back; refusals'
retries were obeyed (told plus 202 to 212 ms); lifetime ends were asked
again after 1.0 s. Without a proxy it behaved as the default. The
guide and the example use it.

**What survives an update** (Chromium, a test page with a typed input,
a textarea, a checkbox, a select, a scrolled box, a selection,
`<details>`, `<dialog>` and an inline script; one update with nothing
changed, one with a changed value, one inserting a row above): with
stable ids every state survived each update, but `<details>` and
`<dialog>` lost `open`, unless they carried `data-preserve-attr="open"`.
Without ids, after the inserted row every element below it was a new
node: typed text, focus, checkbox, select and scroll were lost and the
inline script ran again. `data-ignore-morph` without ids did not help.

**Tests:**

- `live_fuzz` (`src/live_fuzz.zig`, in the CFO's roster): the
  bookkeeping against a model in absolute time. Twelve planted bugs,
  each caught within six seeds.
- The connection's close: two planted bugs caught. Its tests, with
  `SimIO` and no server: `src/sim_connection_streams.zig`.
- The stream path: seven planted bugs, each caught by a test, an
  assertion or the fuzzer. Its tests through the server:
  `src/sim_sidecar_streams.zig`.
- `mutation_turn_fuzz` keeps streams open beside its mutations: every
  event is that visitor's page at a state the model had, never older
  than the last, and the last one matches the final state. 200 seeds.
- `src/sim_sidecar_streams.zig`, "a first render that fails is told
  to ask again": each way of failing (the handler threw, the sidecar
  killed or not there, the time limit, a page over the stream's size,
  a session change) is answered with the headers and a retry chunk,
  frees its place, and a later request opens a stream. Answering with
  the failure page again failed it and the sign-out test.
- `src/project_tests.zig`, "an open order page is sent again when its
  order is written": the real sidecar and a real stream read from a
  socket.

**A bug the browser check found**, fixed: a query of one row left its
statement holding the database at an old state until its next use, so
`PRAGMA data_version` never moved and a write from another program
never reached a stream. The statement is now reset when the query ends
(`query_raw` in `storage.zig`).

## Deferred

Each is in `docs/plans/todo.md`: per-row invalidation; revocation of a
copied cookie past the session window; removing the render from worker
completions; live operations with a Zig handler; a server not yet
ready that tells a stream to wait at least 4 s; hidden tabs in Firefox
and WebKit.
