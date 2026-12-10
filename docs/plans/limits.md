# Limits: a proposal for the owner

Status: **the limits are approved and in the code** (owner, 2026-12-07:
"i like the limits"; put in on 2026-12-09 by the commits from "the
pipeline slots are allocated at startup" (92f8e1e) to "an unknown key
in .tigerweb stops the build" (10cb030), each limit's reasoning beside
its constant). **The answers are revised
and not yet approved**: the first version used 500 and 503, which the
owner's "it's a teapot" philosophy rules out
(`docs/internal/decision-teapot.md`). Every refusal the limits added
goes through the exit that was there, `cancel_slot` in
`src/framework/server.zig`, which answers 503 or 500 depending on the
path; the approved answers change that one place. Worked out on
2026-12-07 in rounds with the architecture chat, checked against the
code by independent reviewers (none of their findings was refuted).

## Why

A two-trip prefetch's declarations were copied into a buffer sized by
accident for a route result (4,113 bytes in a TypeScript project), cut
silently, then read past their end: a long search stopped the server.
Since 3bccd0f they are refused whole (503). On the way, more accidental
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
| A handle answer (status, writes, dispatches, page) | one shared 256 KiB budget, no fixed shares | 105,824-byte slot buffer, 16-bit offsets | `handle_answer_max` (server.zig): `frame_max` less the 10-byte prefix, 262,134 bytes, 32-bit offsets |
| A route body (TypeScript) | `body_max` settable in a TypeScript project; the 4,000-character search works with the defaults | 4,096, not settable | `body_max = N` in `.tigerweb`, 1,024 to 65,535 (default 4,096); the binding derives `request_body_max` and `body_max` (`src/app.zig`) |
| A page | 64 KiB per connection kept (a benchmarked decision); a larger page borrows a 128 KiB buffer from a small pool allocated at startup | past 64 KiB the server stops | 65,152 bytes (65,136 framed for Datastar) in the connection's buffer; 130,688 (130,672) in a borrowed 128 KiB buffer (`page_max` in `http_response.zig`, `response_pool.zig`) |
| A log entry | sized for the largest legal answer plus its 80-byte header | 256 KiB: 66 bytes short at worst | `entry_max` (wal.zig): 80 + `frame_max` = 262,224 |

Memory: the slots are on the heap, allocated at startup. A slot is
about 398 KB for the TypeScript example (397,664 bytes when the
declarations buffer was added), most of it the answer buffer and the
declarations buffer: about 1.6 MB at the default 4 slots and 12.7 MB
at 32. The response pool adds its count × 128 KiB (1 MiB at 8).
Nothing is allocated during a request.

## Proposed answers

The client never gets a traditional status, the framework's own
failures included. Every failure the server can still answer gets 200
and a page the framework renders itself, needing no sidecar, handler or
query: a whole page for a navigation, a fragment framed for Datastar
for a Datastar request. The page says only what is known about the
outcome:

- Nothing was applied, try again: no sidecar, a timeout, the response
  pool exhausted.
- The operation failed: a handler threw, a result over a limit, a
  declared query or write failed, a value read over the limit.
- Your changes were saved but this page could not be shown: a failure
  after the commit, which the fault-model decision already answers
  with 200 rather than a claim that nothing was applied. A Zig
  handler's page too large for its buffer is this case.

Inside, the distinctions stay, for logs, counters and recovery: a
failure of the application (not retried), of the infrastructure (the
existing recovery), a protocol violation (the sidecar killed and
restarted, as the fault-model decision says), and whether the writes
committed. The sidecar's failure answer says which (a protocol change
and a version bump). The developer gets the detail in the log; the page
never shows it.

- An incoming HTTP request over the limits: the connection is closed,
  as today: the server does not answer what it did not read.
- A worker completion refused for a limit: the dispatch is dead at
  once, not delivered three times.
- Not HTTP 418: the teapot is the philosophy, not a status.

Open for the owner: what the framework's failure page looks like, and
whether a project can give its own; whether 3xx (redirects) stays
allowed, as the March discussion had it.

## Recorded decisions it changes

To be updated by name when approved: `decision-always-200.md` (its
December exceptions, 503 and 500, already marked contrary to the
philosophy), `docs/guide/sidecar-protocol.md` (a handler's throw and an
over-limit dispatch section answered 503), `decision-worker-api.md`
(native and sidecar "give the same answers", untrue today), and
`decision-sidecar-fault-model.md` (a protocol violation kills the
sidecar, which the code does not do). `decision-send-buffer-size.md`
stands: the pool replaces raising every connection's buffer, and since
2026-12-09 the decision records the pool beside it.

## Measured 2026-12-09, proposed, not approved

**The response pool's size.** Proposal: 16 buffers (2 MiB).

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
  92.5 s): the kernel's TCP timeout, set in `io.zig`. The server has no
  send deadline of its own. A client that keeps reading slowly holds
  it with no bound.

So: 8, today's count (`constants.response_large_buffers_max`, marked
provisional), covers about 4 slow clients; 16 covers more at 2 MiB; 32
refused nothing with 16 slow clients. Any count can be used up by that
many stalled clients. Closing that takes a send deadline or a cap per
client: the owner's decision. Caveats: the slow clients were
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
  pool), and one over it still stops the server: the HTML writer's
  assertion, or the panic in `encode_response` (`src/app.zig`). A typed
  read cuts a text longer than its struct field, with a warning
  (`read_column`, `storage.zig`). A native prefetch is not bound by
  `queries_max`: the shop's `create_order` makes up to 20.
- The declarations buffer, 128 KiB a slot, is used only by two-trip
  requests. It could share the answer buffer (the two are never needed
  at once) and save 4 MiB at 32 slots.
- The pool can be held by stalled clients (above).
- An answer over a limit gets 503 today, whose text says a retry can
  work; it cannot. The approved answers resolve it.
- A log written before 2026-12-09 with SQL over 4,096 bytes is no
  longer replayed by the replay tool.
- `body_max` in `.tigerweb` was chosen as the obvious place, not
  decided; an unknown key there now stops the build.
