# Limits: a proposal for the owner

Status: **the limits are approved** (owner, 2026-12-07: "i like the
limits"; each limit's reasoning is to be written beside it in the
code). **The answers are revised and not yet approved**: the first
version used 500 and 503, which the owner's "it's a teapot" philosophy
rules out (`docs/internal/decision-always-200.md`). Worked out on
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

## Proposed limits

| What | Proposed | Today |
|---|---|---|
| A text or blob value, read or written | 65,535 bytes, one named limit | 4,096 when read (an assertion: the server stops); none when written |
| SQL of one statement | 4,096 bytes, checked on every path | checked only for worker queries |
| Parameters of one statement | 255, checked before narrowing | SQL naming `?256` stops the server |
| Queries of one prefetch | 16 everywhere (the protocol's 20 lowered) | build and SDK 16, protocol 20, server none |
| Writes of one handle answer | 21, checked by SDK and server | server does not check; an SDK count wraps at 256 |
| A two-trip prefetch's declarations | 128 KiB encoded | 4,113 bytes |
| A handle answer (status, writes, dispatches, page) | one shared 256 KiB budget, no fixed shares | 105,824-byte slot buffer, 16-bit offsets |
| A route body (TypeScript) | `body_max` settable in a TypeScript project; the 4,000-character search works with the defaults | 4,096, not settable |
| A page | 64 KiB per connection kept (a benchmarked decision); a larger page borrows a 128 KiB buffer from a small pool allocated at startup | past 64 KiB the server stops |
| A log entry | sized for the largest legal answer plus its 80-byte header | 256 KiB: 65 bytes short at worst |

Memory: the slot array moves from `main`'s stack to the heap at
startup, with 32-bit offsets inside slot buffers. About 1 MiB more at
the default 4 slots (8.6 MiB at 32), plus the response pool. Nothing is
allocated during a request.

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
stands: the pool replaces raising every connection's buffer.

## Open until measured

- The response pool's size, benchmarked with ordinary, large and mixed
  traffic and slow clients.
- The route result's capacity: the route body plus its encoding.
