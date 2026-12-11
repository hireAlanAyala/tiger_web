# Live updates

A page that is open in a browser is sent again when the data it shows
changes. The last lifecycle of the MVP. Approved by the owner on
2026-12-11, after two design reviews and a browser experiment
(Chromium 158, Datastar 1.0.0-RC.7). Delete this file when the last
step is committed; what was learned goes to
`docs/internal/decision-live-updates.md`.

## What the developer writes

One annotation line, on a read operation with a GET route and a render:

```ts
// [route] .order_status
// match GET /orders/:id
// live
export function route(req) { ... }
```

and in the page, `<div id="order" data-init="@get('/orders/123')">`.
No topics, no subscribe call, no publish call, no per-row keys. A plain
navigation to the route is answered once, as today. A Datastar GET to
it is answered with the page as an event, and the connection stays
open: a stream. The build refuses `// live` anywhere else.

A worker completion's render and a cron's push nothing. A page changes
because writes were committed to a table it read. Something that is not
in the database cannot reach a page. (This replaces the line in
`decision-worker-api.md` that says a completion's render exists to push
over SSE.)

## The rules

**When a stream is due.** The server keeps one commit counter (u64, in
memory, asserted never to wrap) and, per table, the counter's value at
the last commit that wrote it. Both are bumped only after the
transaction has committed, at the two commit points. A stream keeps the
set of tables its last render read and the counter's value when that
render was dispatched. It is due when a table in its set was written
after that value. The commit path scans no streams.

**Which tables.** SQLite's authorizer reports every table a statement
reads or writes when it is prepared, triggers and cascades included.
Each cached statement keeps both sets as 64 bits. Tables are numbered
by name in the order first seen: 63 names and one shared bit for the
rest, which only over-notifies. A statement prepared again (after a
schema change) is captured again. A render's slot collects the sets of
every statement run for it.

**Writes from outside** (the `sqlite3` tool, `schema apply`): `PRAGMA
data_version` is read once a tick; when it changes every table is
marked written.

**Re-render.** The stream's original request, still in its receive
buffer, is dispatched again through the whole pipeline with the
stream's identity and a fresh operation time, as a slot of its own
kind. An answer whose bytes equal the last one sent (a checksum kept on
the stream) is not sent. A new event is never written while a send is
in progress.

**Admission.** After worker completions and crons. One re-render in
flight server-wide: one Node process runs handlers in turn, so each
further one only delays requests. Re-renders wait while a connection
waits for a slot (requests waiting for the mutation turn do not count),
but a stream due for more than 5 s goes first. Streams are taken round
robin. At least 500 ms between re-renders of one stream: 64 streams at
R ms a render cost 64·R/500 of the sidecar's time, 25% at 2 ms.

**Failure.** A re-render that fails (handler threw, sidecar killed,
time limit, page over 64 KiB encoded) sends nothing. The stream stays
due and is tried again after 1 s, doubling to 30 s. The failure page is
never written into a stream, and a stream never borrows a large
response buffer. A live operation that answers a session change is a
violation.

**Places.** 64 of the 128 connections may be streams, 4 for one
visitor (a browser allows 6 connections to a host; 2 are left for the
page's own requests). A stream request with no place is refused before
any handler runs: headers, `retry: N`, and the connection ended without
the terminating chunk, so the browser asks again. No page is rendered;
the browser has it. N is 50 ms for each refusal in the last 5 s, at
least 5 s and at most 60 s, moved up to 20% either way at random.

**Lifetime.** A stream ends after 10 minutes, moved up to 20% either
way at random, without the terminating chunk, so the browser opens it
again. Places rotate, and a stream's identity is read from the cookie
again.

**Identity.** The signed cookie, read when the stream opens. No session
table. A session change committed for a visitor ends that visitor's
streams (a scan of at most 64 at that commit), without the terminating
chunk. A cookie copied before a sign-out can still open a stream, as it
can make any request; revocation is deferred (`todo.md`).

**On the wire.** Chunked transfer encoding: with a close-delimited
response a killed server looks like a finished stream and Datastar does
not reconnect. `X-Accel-Buffering: no`. An SSE comment every 30 s.

**The connection.** A state of its own, `.streaming`. It keeps its
identity and that it is a Datastar request. A receive stays armed into
a small buffer of its own so a closed tab is seen; any byte received
ends the stream. Ending a stream from either side is: shut the socket
down, then wait for every completion the kernel still owns before the
connection is free. `SimIO` must model this as io_uring behaves.

**Not live any more.** The framework adds no API for it. The guide
shows a "reconnecting" state built on Datastar's own `datastar-fetch`
events, says one stream per page, says the element that opens the
stream must keep its `data-init` text and must not be patched in
replace mode (measured: about 5,000 requests in 4 s), and says that
after about four minutes of a server being down Datastar gives up and
the page needs a reload.

**Counted.** Streams open (gauge); re-renders sent, unchanged, failed;
streams refused for no place.

## Steps

Each is one commit, gates green.

- [ ] 1. Storage: table numbering, each statement's read and write
  sets from the authorizer, the commit counter and per-table values at
  the two commit points, `data_version`. Unit tests: joins, views,
  triggers, cascades, a statement prepared again, the 64th table, a
  rolled-back transaction bumps nothing.
- [ ] 2. `// live`: scanner, refusals, generated project file and
  manifest, both shops' generated files.
- [ ] 3. `live.zig`: the streams' bookkeeping as a pure state machine
  (places, due, round robin, gaps, backoff, lifetime, the refusal's
  retry value), with its own fuzzer, registered in `fuzz_tests.zig`,
  `fuzzers.zig` and `cfo.zig`.
- [ ] 4. Connection: `.streaming`, chunked events, the armed receive,
  the close from either side, heartbeat; `SimIO`'s close.
- [ ] 5. Server: opening a stream, refusal for no place, the stream
  slot kind, admission, failures, session changes, counters. Sidecar
  simulation tests (`sim_sidecar_streams.zig`); `mutation_turn_fuzz`'s
  oracle gains: every event sent is a render of committed state for
  that stream's identity, and when quiet each stream's last event
  equals a fresh render.
- [ ] 6. TypeScript SDK and the example: a live page, the end-to-end
  test with the real sidecar and a real stream.
- [ ] 7. Records: `decision-live-updates.md`, the guide
  (`live-partial-updates.md` rewritten), `decision-worker-api.md`,
  `decision-runtime-topology.md`, `sse-as-built.md`, `CLAUDE.md`,
  `todo.md`.

## Deferred

Removing the render from completions and crons; per-row invalidation;
revocation of a copied cookie; a deadline for one event sent to a
reader that trickles.
