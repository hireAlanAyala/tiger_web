# Limits: a proposal for the owner

Status: **not approved.** Worked out on 2026-12-07 in six rounds with
the architecture chat, then checked against the code by independent
reviewers (none of their findings was refuted) and revised once more.
No number here is an owner decision: the chat found none in its
history, and the repository records these as open.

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

- **500** for every deterministic failure of the handler: a result over
  a limit, found by the SDK or the server, and an ordinary throw. The
  sidecar's failure answer says whose failure it is (a protocol change
  and a version bump); today every failure answer is 503.
- **503** only when the failure is transient (no sidecar, a timeout, the
  response pool exhausted) and nothing was applied.
- An incoming HTTP request over the limits: the connection is closed,
  as today.
- A malformed or contradictory wire message: the sidecar is killed and
  restarted, as the fault-model decision says (the code does not do it
  today).
- A worker completion refused for a limit: the dispatch is dead at
  once, not delivered three times.
- A Zig handler's page too large after its commit: 500, with a log line
  saying the writes committed. **This conflicts with a recorded
  decision** (`decision-sidecar-fault-model.md`: a render failure after
  the commit gets 200 with a degraded page, because a refusal "would be
  a lie"); the owner chooses.

## Recorded decisions it changes

To be updated by name when approved: `decision-always-200.md` (503 for a
refused frame and for a handler's throw), `docs/guide/sidecar-protocol.md`
(the same, and an over-limit dispatch section), `decision-worker-api.md`
(native and sidecar "give the same answers", untrue today),
`decision-sidecar-fault-model.md` (above). `decision-send-buffer-size.md`
stands: the pool replaces raising every connection's buffer.

## Open until measured

- The response pool's size, benchmarked with ordinary, large and mixed
  traffic and slow clients.
- The route result's capacity: the route body plus its encoding.
