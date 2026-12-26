# Limits: a proposal for the owner

**2026-12-25: Datastar was deleted from the framework; the project's own
browser engine replaced it.** Its budgets below no longer exist; the
limits in force are `docs/guide/reference-limits.md`.

Status: **the limits are approved and in the code** (owner, 2026-12-07:
"i like the limits"; put in on 2026-12-09 by the commits from "the
pipeline slots are allocated at startup" (92f8e1e) to "an unknown key
in .tigerweb stops the build" (10cb030), each limit's reasoning beside
its constant). **The answers are in the code too, since da17a4c
(2026-12-10):** no 503 or 500 is left. A request the framework cannot
carry out gets 200 and the framework's own page
(`src/framework/failure_page.zig`, sent by `failure_respond` in
`src/framework/server.zig`). Two parts are not built; they are listed
under "Answers" below. Worked out on 2026-12-07 in rounds with the
architecture chat, checked against the code by independent reviewers
(none of their findings was refuted).

## Why

A two-trip prefetch's declarations were copied into a buffer sized by
accident for a route result (4,113 bytes in a TypeScript project), cut
silently, then read past their end: a long search stopped the server.
Since 3bccd0f they are refused whole (503 then; since 2026-12-10 the
failure page, which says trying again will not help). On the way, more accidental
limits turned up, each one cut silently or stopped the server (see
`todo.md`): a value over 4 KB read from the database, a writes section
or page over 64 KB, a page the SDK cuts to fit its answer, SQL naming
`?256`, rows the sidecar cannot read reaching a handler as missing.

The principle the proposal rests on: internal buffers hold everything
the framework declares valid; every limit a developer can meet is
named, checked where their code produced it, and checked again by the
server; nothing is ever cut.

## The limits

"Before" is the code on 2026-12-07; "Since 2026-12-09" is the code now.
The constants are in `src/framework/protocol.zig` unless named
otherwise, and reach the TypeScript SDK through `packages/vectors`.

| What | Approved | Before | Since 2026-12-09 |
|---|---|---|---|
| A text or blob value, read or written | 65,535 bytes, one named limit | 4,096 when read (an assertion: the server stops); none when written | `cell_value_max`, 65,535. A longer value read fails the query; the SDK refuses a longer parameter at the call |
| SQL of one statement | 4,096 bytes, checked on every path | checked only for worker queries | `sql_max`, 4,096, 1 byte at least: the SDK, the server on every path, the replay tool, and the build for one-trip queries |
| Parameters of one statement | 255, checked before narrowing | SQL naming `?256` stops the server | `parameters_max`, 255; more fails the query |
| Queries of one prefetch | 16 everywhere (the protocol's 20 lowered) | build and SDK 16, protocol 20, server none | `queries_max`, 16: scanner, SDK and server |
| Writes of one handle answer | 21, checked by SDK and server | server does not check; an SDK count wraps at 256 | `writes_max`, 21: the SDK at `db.execute`, the server at the RESULT, a Zig handler by refusing the request |
| A two-trip prefetch's declarations | 128 KiB encoded | 4,113 bytes | `declarations_max`, 128 KiB, a buffer of its own in the slot, checked whole |
| A handle answer (status, writes, dispatches, page) | one shared 256 KiB budget, no fixed shares | 105,824-byte slot buffer, 16-bit offsets | `handle_answer_max` (sidecar_answer.zig): `frame_max` less the 10-byte prefix, 262,134 bytes, 32-bit offsets |
| A route body (TypeScript) | `body_max` settable in a TypeScript project; the 4,000-character search works with the defaults | 4,096, not settable | `body_max = N` in `.tigerweb`, 1,024 to 65,535 (default 4,096); the binding derives `request_body_max` and `body_max` (`src/app.zig`) |
| A page | 64 KiB per connection kept (a benchmarked decision); a larger page borrows a 128 KiB buffer from a small pool allocated at startup | past 64 KiB the server stops | 65,024 bytes (65,136 framed for Datastar; the full page's header reserve, 512, holds the engine's policy too) in the connection's buffer; 130,560 (130,672) in a borrowed 128 KiB buffer (`page_max` in `http_response.zig`, `response_pool.zig`). A sidecar's page is held by the SDK and the server to 130,320, the smallest of every form's budget of one line, the engine's live document (`answer_page_max`). A Datastar page's lines are data lines of their own, 15 bytes more per line break: it fits by its size once encoded (`page_fits`); a page of only line breaks fits up to 4,071 (8,167) |
| A log entry | sized for the largest legal answer plus its 80-byte header | 256 KiB: 66 bytes short at worst | `entry_max` (wal.zig): 80 + `frame_max` = 262,224 |

Memory: the slots are on the heap, allocated at startup. A slot is
about 398 KB for the TypeScript example (397,664 bytes when the
declarations buffer was added), most of it the answer buffer and the
declarations buffer: about 1.6 MB at the default 4 slots and 12.7 MB
at 32. The response pool adds its count × 128 KiB (1 MiB at 8).
Nothing is allocated during a request.

Since 2026-12-17 (workers, sidecar protocol 16) the numbers of a
worker's run: the data a worker names its operation with is at most
`worker_result_max`, 4,096 bytes; the failure operation's body, its
`{ worker, ended, data }` around the dispatch's data, is at most
`worker_failure_body_max`, 4,208, so the build refuses a project with
a worker whose `body_max` is under 4,208 (since 2026-12-23, protocol
21: 8,616 with what a run named, `named`, and the framework sizes a
project's message for it with no setting); worker processes are 4 by
default and at most `worker_processes_max`, 16 (`--workers`); a
process whose run is past its deadline is killed after
`worker_stop_grace_ms`, which is `sidecar_response_timeout_ms` (5
seconds). Gone with that change: `worker_runs_max` (3) and
`worker_completion_deliveries_max` (3), since nothing is run or
delivered again, and the default worker timeout (30 seconds), since
every worker says its own.

## Answers

### Built (da17a4c, 2026-12-10)

The client never gets a traditional status, the framework's own
failures included. Every failure the server can still answer gets 200
and a page the framework makes itself, needing no sidecar, handler or
query: a whole small document for a navigation, one Datastar event
that appends a notice to the page the user is on for a Datastar
request. The connection is closed after it. The page says only what is
known about the outcome (`failure_page.Outcome`):

- Nothing was changed, please try again (`nothing_applied`): no
  sidecar ready, every slot stuck, a CALL that could not be sent, no
  answer in time, the sidecar gone before the commit, no room among
  the dispatches waiting, no large response buffer free.
- Nothing was changed, trying again will not help (`failed`): an
  answer over a limit or one that does not parse, a declared query or
  a write that failed, a value read over the limit, a Zig handler's
  dispatch or writes over a limit, a sidecar's failure flag (a).
- Your changes were saved, this page could not be shown
  (`saved_not_shown`): a Zig handler's Datastar page that fits its
  render buffer and not the response, when the commit kept a write or
  dispatched a worker. When it kept nothing, the answer is `failed`.

The developer gets the detail in the log; the page never shows it.

- An incoming HTTP request over the limits is answered `failed` too
  (2026-12-26; before, its connection was closed with no answer): the
  page says that what was sent is too large and names the limit
  (`src/framework/connection_refusal.zig`). A malformed one is still
  closed unanswered.
- Not HTTP 418: the teapot is the philosophy, not a status.

- **(a) A sidecar's failure flag is answered `failed`.** A sidecar
  that sends it is alive and ran the request: a handler threw, the SDK
  refused a limit at the call, or the CALL made no sense to it, and the
  same request fails the same way. Failures a retry can mend (no
  sidecar, one that died, no answer in time) never come as a flag: the
  server sees them itself. No protocol change was needed.
- **(b) A protocol violation closes the sidecar's connection and kills
  its process.** An answer that does not parse, or is over a limit the
  SDK refuses at the call with the same constant and comparison, is
  refused (`failed`), its process's connection closed and the process
  killed (SIGKILL, its process group under the supervisor), as the
  response timeout does; the supervisor starts another. Since 1da139c
  (2026-12-10) the process is killed; before, the close alone was
  counted on to make it exit. Requests still
  waiting on it get `nothing_applied`. No client can cause it: where
  the SDK lets through what the server refuses, the refusal is
  `failed` and the sidecar stays. Those gaps:
  - a dispatch naming no worker: `worker.<name>` takes any name at run
    time; only the build checks the names it can read;
  - writes or dispatches from a read: the SDK does not know which
    operations write;
  - a page within the SDK's `page_max` (130,320: the smallest budget
    of one line among the answer's forms, the engine's live document)
    that does not fit its request's once framed: a Datastar page or an
    engine's answer of many lines (each line a data line of its own),
    or a live page's over a stream's event;
  - a two-trip route body over `body_max`: the SDK checks the same
    comparison against its build's `bodyMax`, and READY does not check
    that it is the server's `App.body_max`.
- **(c) A worker completion whose answer is refused is not delivered
  again.** (Since 2026-12-17 there are no completions and nothing is
  delivered again: a named operation that does not commit is followed
  by the worker's failure operation, and a failure operation that does
  not commit ends its dispatch dead, `docs/guide/workers.md`. What
  follows is how it was built on 2026-12-10.) Its failure flag, an answer that breaks the protocol, or
  one refused in a gap: the same handler would answer the same result
  the same way, so its dispatch is dead at once (`cancel_slot`), as a
  completion whose write fails already was. Dead writes one entry to
  the log so a restart does not run the worker again, calls nothing of
  the project, and logs once (`worker dispatch dead`). A violation also
  closes the process's connection; the completion is not given to the
  process that replaces it. A completion cut off by a cause asking
  again can mend (its process gone, no answer in time, no room) is
  still delivered again, up to `worker_completion_deliveries_max` (3).

### Not built
- **(d) No reference ties a page to a failure record.** It belongs to
  `docs/plans/developer-primitives.md`.
- **(e) Outcomes and failures are not counted per operation.** The
  server logs each failure; nothing counts them. The load generator
  counts failure pages apart from successes, on the client's side.

### Decided by the owner (2026-12-10)

- **The failure page is generic and plain, and a project cannot give
  its own yet.** Making it configurable is a to-do, not allowed now
  (`todo.md`).
- **Redirects (3xx) are deferred**, to be decided when the client side
  of the framework is built. No longer an open question here
  (`docs/plans/developer-primitives.md`, "The owner's calls").

## Recorded decisions it changed

Updated on 2026-12-10: `decision-always-200.md` (its December
exceptions, 503 and 500, are gone from the code),
`decision-teapot.md`, `docs/guide/sidecar-protocol.md` (what the client
gets for each refusal), and `decision-worker-api.md` (native and
sidecar give the same answers from the server; a TypeScript `worker`
call refused by the SDK is (a)). `decision-sidecar-fault-model.md`
says a violation is answered with SIGKILL; since 1da139c (2026-12-10)
it is: a close and a kill, (b).
`decision-send-buffer-size.md` stands: the pool replaces raising every
connection's buffer, and since 2026-12-09 the decision records the pool
beside it.

## Measured 2026-12-09, proposed, not approved

**The response pool's size.** Proposal: 16 buffers (2 MiB). Owner,
2026-12-10: it stays 8 until the server has a deadline on a send; the
count is decided with that, not before. 2026-12-11: that deadline
exists, in the kernel (`docs/internal/send-stall-findings.md`): a
response that makes no progress for 90 s is aborted and its buffer
given back. The count stays 8.

How: ReleaseSafe; a scaffolded TypeScript project with a
`GET /page?size=N` handler, one sidecar, 4 slots; a Go client that
checks every body's length. On loopback, on a veth "LAN", and on a
"WAN" with a 20 ms round trip. A slow client has an 8 KB receive
window and reads 20 KB a second.

- Ordinary traffic is not slower with the pool: the shop 44,655 →
  44,976 req/s (8 alternating runs, inside the noise); TypeScript 2 KB
  pages 51,271 → 54,544 req/s (cause not found; read as "not slower").
- Fast clients never hold a buffer long: no refusals at any count from
  1 to 32, for all-large and for mixed traffic.
- A slow client holds a buffer for as long as it is mid-page. Share of
  large pages refused, at pool counts 1 / 4 / 8 / 16 / 32:

  | Clients | 1 | 4 | 8 | 16 | 32 |
  |---|---|---|---|---|---|
  | LAN, 4 slow | 11% | 1–2.6% | 0 | 0 | 0 |
  | LAN, 16 slow | 38% | 5–7% | 0.9–3.7% | 0.1–1.5% | 0 |
  | WAN, 4 slow | 99% | 43–44% | 0 | 0 | 0 |
  | WAN, 16 slow | 99.9% | 98% | 71% | 43% | 0 |

  Small pages were never refused.
- Memory is count × 128 KiB, resident from startup.
- A client that stops reading holds its buffer about 90 s (measured
  92.5 s; again 2026-12-11, 92.5 to 94 s, also for a client that
  vanishes, `docs/internal/send-stall-findings.md`): the kernel's
  `TCP_USER_TIMEOUT`, set in `io.zig`, aborts a response that makes no
  progress for 90 s, and the failed send gives the buffer back. That is
  the deadline on a send, counted as time without progress; the server
  has none of its own. A client that keeps reading slowly holds it with
  no bound: each byte it takes starts the 90 s again.

So: 8, today's count (`constants.response_large_buffers_max`), covers about 4 slow clients; 16 covers more at 2 MiB; 32
refused nothing with 16 slow clients. Any count can be used up by that
many stalled clients, for up to 90 s each, or for as long as they keep
trickling. Closing the second takes a bound on a send's life or rate, or
a cap per client: the owner's decision. Caveats: the slow clients were
simulated, the clients retried at once, the pages were all 100 KB, and
there was one sidecar.

**The route result's capacity.** Proposal: keep it equal to the
project's `body_max`, one number the developer sets, rather than size
every slot for the 49 KB worst case. A project that takes long escaped
input raises `body_max`.

Measured by reading the encoders. A route body is the JSON of what
`route` returned, so it can be larger than the request that caused it.
A `GET /products?q=…` that fills the 8,192-byte header limit gives a
body of up to 16,338 bytes when every byte is a `"`, 24,501 for
invalid UTF-8, 48,990 for raw control bytes (×6). The capacity today
is `body_max` (default 4,096: `q` up to 4,084 ASCII characters on the
example's search; the 4,000-character search works, shown by a sim
test). Over it the request is refused, by the SDK at the call and by
the server.

## Left open by this work

For the owner, one line each:

- Zig handlers are held to other limits in three places. A page is at
  most the connection's 64 KiB buffer (it does not borrow from the
  pool). A Datastar page that fits its 65,536-byte render buffer but
  not the response once encoded (65,137 bytes and more for a page of
  one line; from 4,072 for a page of only line breaks) no longer stops
  the server (da17a4c): it is answered, "saved" only if the commit kept a write or
  dispatched a worker, "failed" otherwise. A page past its render
  buffer (65,024 bytes for a navigation, 65,536 for Datastar) still
  stops the server, at the HTML writer's assertion (`html.zig`).
  The panic in `encode_response` (`src/app.zig`) is no longer reached:
  the server checks the page against the response first. A typed
  read cuts a text longer than its struct field, with a warning
  (`read_column`, `storage.zig`). A native prefetch is not bound by
  `queries_max`: the shop's `create_order` makes up to 20.
- The declarations buffer, 128 KiB a slot, is used only by two-trip
  requests. It could share the answer buffer (the two are never needed
  at once) and save 4 MiB at 32 slots.
- The pool can be held by stalled clients (above): for 90 s by one
  that stops reading, with no bound by one that trickles.
- ~~An answer over a limit gets 503, whose text says a retry can
  work.~~ Resolved by da17a4c: it gets the failure page saying trying
  again will not help. A limit the SDK refuses comes as the sidecar's
  failure flag, answered the same way since (a).
- A failure page carries no cookie. A session action on the same
  response (a login, a logout, a new visitor's cookie) is lost with the
  page.
- A log written before 2026-12-09 with SQL over 4,096 bytes is no
  longer replayed by the replay tool.
- `body_max` in `.tigerweb` was chosen as the obvious place, not
  decided; an unknown key there now stops the build.
