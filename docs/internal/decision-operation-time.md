# Decision: every operation is given its time (`now`)

Owner, 2026-12-10.

## What was wrong

A TypeScript handler had no time from the framework: the example's
login code read `Date.now()` in `handle`, so `route`, `prefetch`,
`handle` and `render` each saw a different clock, and nothing that
replays an operation could give it the same one. A Zig handler had
`ctx.fw.now`, seconds, from `StateMachine.now`, but the server read its
clock only while no pipeline slot was active. Under steady load some
slot is always active, and the clock stopped: every request got the
time of the last idle moment.

## The decisions

1. **Every phase gets `now`.** `req.now` in `route`, `msg.now` in
   `prefetch`, `ctx.now` in `handle` and `render`, and in the
   operation a worker names or its failure operation. Unix time in
   milliseconds. Worker
   functions are not given it: they run outside any operation, and
   may read the clock.
2. **One value per operation, fixed at dispatch.** The operation takes
   the server's reading when it takes its pipeline slot
   (`PipelineSlot.now_ms`), and keeps it across both round trips and
   any wait for the mutation turn. The log entry's timestamp and a
   dispatch's `dispatched_at` come from it, in the log's unit (seconds,
   rounded down; the log format is unchanged). The operation submitted
   for a worker's end is a new operation, with its own value.
3. **The clock always moves.** `update_time` reads the clock every tick
   (10 ms), whatever is in flight. A Zig handler keeps `ctx.fw.now` in
   seconds, per operation. `StateMachine.now_ms` is now the server's
   clock as of the last tick and nothing else; the one reader left is
   the entries the server writes on its own account about a dispatch
   (`run_named_none`: `dispatch_end`; `run_ended`: `run_ended_append`;
   `dead_dispatch` until 2026-12-23), stamped with the server's time.
4. **Not clamped.** Asserted only positive and within the wire type
   (the SDK refuses 0 and past 2^53, which a JS number cannot hold
   exactly). Stable within an operation; not an ordering.

On the wire: `route_prefetch`, both `handle_render` CALLs and
`submitted_prefetch` (`worker_completion` until protocol 16) begin
their args with `[now_ms: u64 BE]`, protocol version 10. Since version 11 the visitor and user follow it, 40 bytes
in all (`protocol.operation_context_size`;
`docs/internal/decision-sessions.md`); since version 13 the
operation's random seed, 72 (`decision-handler-random.md`).
`docs/guide/sidecar-protocol.md` has the layouts.

A prefetch may pass `msg.now` to a query. The scanner maps exactly
`msg.now` to a parameter source of its own, `.now`, which the server
writes from the slot's time, so the query still runs in one round trip.
Arithmetic on it is not read and the operation takes two: the sidecar's
prefetch computes the value and declares the query. The other choice,
every prefetch that names `msg.now` taking two trips, costs a second
round trip on every request of such an operation (a `send_at <= now`
query is the usual case); `.now` costs one enum value read in four
places (scanner, generated tables, `prefetch_params.zig`, the SDK's
check of the server's parameters).

## Why

- **TigerBeetle gives its state machine a timestamp with each
  operation and never reads a clock there.** The primary stamps each
  prepare (`prepare.header.timestamp`), and `StateMachine.commit` is
  given it. Every replica, and every replay, commits with the same
  time. Ours is the same shape for one server: the time is part of the
  operation, taken once by the server, and the code that decides is
  given it. TB's timestamps are also an ordering (strictly increasing,
  `@max` with the cluster's commit timestamp) because TB uses them as
  identities. Ours are not used that way (see 4).
- **Milliseconds** because that is what TypeScript's clock returns
  (`Date.now()`, `new Date(ms)`), so a handler moved off `Date.now()`
  keeps its arithmetic, and because the unit of a value handlers store
  in their tables is hard to change later. Seconds would have lost
  precision for every TS handler; microseconds would not fit a JS
  number past 2255 and match nothing a handler already does.
- **Not clamped** because the timestamps are not an ordering: the log
  is ordered by its op numbers and hash chain, the database by its
  transactions, and no code compares two operations' times. Clamping a
  clock to never go back keeps it wrong after a bad jump forward is
  corrected: every operation until the real clock catches up would be
  stamped with the bad time. The wall clock as it is, is what a handler
  that shows a time or computes an expiry wants.

## What is not done here

- A handler can still call `Date.now()`; refusing it at build time is
  the first phase of `docs/plans/developer-primitives.md`
  (`docs/plans/todo.md`).
- Cron, and a worker function's context.
