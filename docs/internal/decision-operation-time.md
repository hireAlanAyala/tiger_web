# Decision: every operation is given its time (`now`)

Owner, 2026-12-10. Decision 4 was overruled for mutations on
2026-12-16 (`docs/plans/syntax-audit.md`, piece 8, ruling 2), and that
ruling was changed by the owner on 2026-12-25, before it was released:

> Every action has one time, fixed before any of its code runs. Writes
> commit in the order of their times, which are strictly increasing in
> microseconds. `now` in milliseconds never goes back from one write to
> the next, and may repeat.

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

1. **Every phase gets `now` and `now_us`.** `req.now` in `route`,
   `ctx.now` in `prefetch`, `handle` and `render`, and in the operation
   a worker names or its failure operation: Unix time in whole
   milliseconds. `now_us` beside it is the exact value, in whole
   microseconds; `now` is it divided by 1,000 and rounded down. Worker
   functions are given neither: they run outside any operation, and
   may read the clock.
2. **One value per operation, fixed before any of it runs.** The server
   takes its reading when the operation takes its pipeline slot
   (`PipelineSlot.now_us`); a mutation is given its own right after, with
   its place in the queue (`Mutations.join`), before its first phase
   and its first CALL. Either keeps it to its end, across both round
   trips and any wait. The log entry's timestamp and a dispatch's
   `dispatched_at` come from it, in the log's unit (seconds, rounded
   down; the log format is unchanged). The operation submitted for a
   worker's end is a new operation, with its own value.
3. **The clock always moves.** `update_time` reads the clock every tick
   (10 ms), whatever is in flight. A Zig handler keeps `ctx.fw.now` in
   seconds, per operation. `StateMachine.now_us` (and `now_ms`) is the server's
   clock as of the last tick and nothing else; the one reader left is
   the entries the server writes on its own account about a dispatch
   (`run_named_none`: `dispatch_end`; `run_ended`: `run_ended_append`;
   `dead_dispatch` until 2026-12-23), stamped with the server's time.
4. **A mutation's only goes forward; a read's is the clock's.** A
   mutation's `now_us` is `max(the clock, the last one issued + 1)`: the
   times of mutations are strictly increasing, and they commit in that
   order. Their `now` never goes back, and two may have the same. A
   read's is the wall clock, not clamped, and can be earlier than a time
   an earlier mutation recorded. All are positive and within the wire
   type (the SDK refuses 0 and past 2^53, which a JS number cannot hold
   exactly; microseconds reach it in 2255).

## How a mutation's time is taken

**Before anything runs, and the order kept until the commit.** The value
has to be unique, in commit order, and the one time every phase and
every CALL of the operation sees. So it is issued before the first CALL
(`StateMachine.mutation_issue`), the operation joins the mutations'
queue in that order, and only the first in the queue reads its rows and
commits (`decision-mutation-turn.md`). Several can be in flight, each on
its first trip, as TigerBeetle has several prepares in flight.

**Two counters, as TigerBeetle's.** `mutation_issued_us` is the last
time given, `mutation_committed_us` the last that committed. A time is
issued after the last *issued*, not the last committed: with several in
flight two would otherwise get the same one. One that fails, or turns
out to be a read, leaves a gap. The pair is asserted where a mutation
commits (`mutation_committed`: after the last committed, not after the
last issued), where the entry is written, and in the log's seconds in
`wal.zig`.

**Why microseconds.** The ruling first said one millisecond after the
last mutation's. A server commits far more than 1,000 mutations a second
(a refused one commits an empty transaction and takes a time too), so
`now` ran ahead of the clock by tens of seconds in every second of a
load, through no fault of the clock's. A microsecond leaves room for a
million a second.

**What a mutation is.** Whatever may write: a request whose path names
an operation that writes, on the sidecar or with a Zig handle; the
operation submitted for a worker's end, named or failure; a cron that
writes. The entries the server writes on its own account
(`run_named_none`, `run_ended`) are not one, and keep the server's clock.
A request that is given a mutation's time and turns out to be a read
keeps it: one operation, one time. It is the one read whose time can be
ahead of the clock.

## After a restart

No format changed. The log's entries hold the operation's time in whole
seconds. The start takes the latest timestamp among the mutations'
entries it keeps (`Wal.mutation_timestamp_s`) and treats the last
microsecond of that second as the last mutation's time, issued and
committed (`StateMachine.mutations_resume`). The first mutation is then in the
next second or later: a server restarted within the second it last
wrote in runs up to a second ahead of its clock, and no more. The
latest and not the last entry's, because a log from before this
decision may hold times that went back.

What that guarantees, for each case the start tells apart
(`decision-wal-dispatch-crash.md`):

| The start finds | The first mutation's time is after |
|---|---|
| the log whole, after a stop or a dead process | every mutation in the database |
| entries that did not commit, set aside | every mutation in the database; the ones set aside are not in it and do not count |
| a log that lost its tail (the machine failed) | every mutation the log still holds, and the clock |
| a log that had stopped taking writes, or a new log beside a database that had one | what the log holds, which may be nothing, and the clock |
| an older copy of the database | every mutation of the log it keeps, so at least every one in the copy |
| another database's log | refused, as before |

In the third and fourth rows a time the database holds can be later
than a new one only if the clock was also set back across that restart,
by more than the time that passed. The database does not say what its
newest time is: times are in the project's own columns. A row of the
server's for it, written by every mutation, would close that at the
price of a write to each; the start already says what the log lost
(`marker_missing`). A mutation that changed nothing has no entry; it
recorded no time either.

## A clock that was ahead

Nothing caps the lead: a cap would either break the order or refuse good
writes. After a clock that was an hour ahead is set right, each
mutation's `now_us` is one microsecond after the last one's until an
hour has passed. A developer sees new rows with times in the
future, with almost all the same `now`, while a read's `now` is right: "3
minutes ago" computed in a read comes out negative, and an expiry set
by a mutation is late by the lead. What a mutation compares with times
other mutations recorded stays right in order.

Load does not build a lead up. The server reads its clock every 10 ms,
so within a tick each mutation is a microsecond after the last, and the
next reading is past them all below a million a second. Measured under
load, 100 s into a run at 64 connections (31,000 one-trip writes a
second, and 40,000 of both kinds): 0.

The gauge `mutation_time_ahead_us` is the lead. Past
`constants.mutation_ahead_log_ms` (60 s) the server says so once, with a
mark, and again only after the clock has caught up. A lead that grows
means a clock that was set back.

## What keeps the clock

- **Reads and streams' re-renders**: the clock when they take their
  slot.
- **Sessions.** A cookie is judged by the clock (`resolve_identity`),
  so a sign-in's stamp and a revoke's cutoff are taken from the clock at
  the commit, not from the operation's time: a sign-in while the time
  is a minute ahead would otherwise be refused as stamped in the future
  (`decision-sessions.md`).
- **The failure record** keeps the operation's time, the one its CALL
  carries: in milliseconds in its header, whose format is unchanged, and
  exactly in the CALL it keeps. **Replay** gives a CALL back as it was,
  so a handler sees the `now` and the `now_us` it saw.

On the wire: `route_prefetch`, both `handle_render` CALLs and
`submitted_prefetch` (`worker_completion` until protocol 16) begin
their args with `[now_us: u64 BE]`; it was `now_ms` from protocol version
10 to 25, and is microseconds since 26. One value is sent, and the SDK
works `now` out from it, so that the two cannot disagree. Since version
11 the visitor and user follow it, 40 bytes in all (`protocol.operation_context_size`;
`docs/internal/decision-sessions.md`); since version 13 the
operation's random seed, 72 (`decision-handler-random.md`).
`docs/guide/sidecar-protocol.md` has the layouts.

A prefetch may pass `ctx.now` to a query. The scanner maps exactly
`ctx.now` to a parameter source of its own, `.now`, which the server
writes from the slot's time, so the query still runs in one round trip.
Arithmetic on it is not read and the operation takes two: the sidecar's
prefetch computes the value and declares the query. The other choice,
every prefetch that names `ctx.now` taking two trips, costs a second
round trip on every request of such an operation (a `send_at <= now`
query is the usual case); `.now` costs one enum value read in four
places (scanner, generated tables, `prefetch_params.zig`, the SDK's
check of the server's parameters). `ctx.now_us` has no such source: a
prefetch that passes it to a query takes two trips, and a cron's is
refused, as with arithmetic.

## Why

- **TigerBeetle gives its state machine a timestamp with each
  operation and never reads a clock there.** The primary stamps each
  prepare (`prepare.header.timestamp`), and `StateMachine.commit` is
  given it. Every replica, and every replay, commits with the same
  time. Ours is the same shape for one server: the time is part of the
  operation, taken once by the server, and the code that decides is
  given it. TB's timestamps are also an ordering (strictly increasing,
  `@max` with the cluster's commit timestamp). A mutation's are too
  (decision 4), by the same rule, at the same place: the prepare.
- **`now` in milliseconds** because that is what TypeScript's clock
  returns (`Date.now()`, `new Date(ms)`), so a handler moved off
  `Date.now()` keeps its arithmetic, and because the unit of a value
  handlers store in their tables is hard to change later. A fraction of
  a millisecond in it would turn an integer column into a float.
- **`now_us` beside it** because milliseconds repeat and an order needs
  a value that does not. `WHERE updated_at > last_seen` on `now` misses a
  row written in the millisecond last seen, silently: "newest" and
  "changed since" are `now_us`'s, and the guide says so.
- **A mutation's goes forward** because handlers do compare the times
  other mutations recorded: the newest row, "changed since", an expiry.
  With a clock that steps back, a later write sorts before an earlier
  one, and the wrong row is the newest, silently and for good. This
  first said "not clamped", because a clamped clock stays wrong after a
  bad jump forward is corrected. It does, and the ruling takes that
  side: a time that is late is seen and passes, and the server says it
  (`mutation_ahead_log_ms`); an order that is wrong stays in the rows.
- **A read's does not** because nothing it does is recorded. A page
  that shows the time wants the clock's.

## How it is held

`sim_sidecar_mutation_time.zig`: the clock set back under each kind of
mutation, in flight and waiting, between two trips, and across a
restart; one that fails and leaves a gap; sign-ins; the warning.
`sim_sidecar_concurrency.zig`: the queue
(`decision-mutation-turn.md`, "Tests").
`wal_recovery_test.zig` and `wal_recovery_fuzz.zig`: what a start takes
from the log, against what the log holds, with the clock stepping
either way. `mutation_turn_fuzz.zig`: the clock steps back and ahead
under mutations in flight on every road, first trips end in any order,
and each committed one's time is after the last, the same in all its
CALLs, and its entry's.

## What is not done here

- A handler can still call `Date.now()`; refusing it at build time is
  the first phase of `docs/plans/developer-primitives.md`
  (`docs/plans/todo.md`).
- Cron, and a worker function's context.
