# Decision: every operation is given its time (`now`)

Owner, 2026-12-10. Decision 4 was overruled for mutations on
2026-12-16 (`docs/plans/syntax-audit.md`, piece 8, ruling 2), built
2026-12-25: a mutation's time is the wall clock's, or one millisecond
after the last mutation's, whichever is later. A read keeps the wall
clock.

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
2. **One value per operation, fixed before any of it runs.** A read
   takes the server's reading when it takes its pipeline slot
   (`PipelineSlot.now_ms`). A mutation takes its own right after, with
   the mutation turn (`Mutations.turn_take`), before its first phase
   and its first CALL. Either keeps it to its end, across both round
   trips. The log entry's timestamp and a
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
4. **A mutation's only goes forward; a read's is the clock's.** A
   mutation's `now` is `max(wall clock, the last mutation's now + 1)`:
   the times of the mutations that commit are strictly increasing, in
   the order they commit in. A read's is the wall clock, not clamped,
   and can be earlier than a time an earlier mutation recorded. Both
   are positive and within the wire type (the SDK refuses 0 and past
   2^53, which a JS number cannot hold exactly).

## How a mutation's time is taken

**With the turn, before anything runs.** The value has to be unique, in
commit order, and the one time every phase and every CALL of the
operation sees. Only one mutation is between reading its rows and
committing at a time (`decision-mutation-turn.md`), so a time taken
while holding the turn is after every mutation that committed, and none
can commit in between. Until 2026-12-25 a mutation of two trips took
the turn between its two CALLs, after its `route` and `prefetch` had
been given a time: a later one could commit first, and its time would
then be wrong or would change between the CALLs. So the turn moved, and
not the time: every operation that may write now takes both in one
place, `Mutations.turn_take` (`server_mutations.zig`), before its first
CALL goes out, on one trip and on two. A request that finds the turn
taken gives its slot back and waits on its connection. No phase of it
has run, and it takes its time when it is dispatched again.

What was considered for two trips instead: sending the first CALL at
the clock's time and asking `route` and `prefetch` again when another
mutation committed meanwhile (they would see two times, and could be
asked again without end); and handing out times as tickets at the first
CALL and committing in ticket order, as TigerBeetle's pipeline does
(one slow first trip then holds every ticket behind it, and a failed
one has to give its place back). Neither is worth it for the road that
only queries the build cannot read take. The cost is in
`decision-mutation-turn.md`, "Cost".

**What a mutation is.** Whatever takes the turn: a request whose
operation writes, on the sidecar or with a Zig handle; the operation
submitted for a worker's end, named or failure; a cron that writes. The
entries the server writes on its own account (`run_named_none`,
`run_ended`) are not one, and keep the server's clock.

**A request whose path names a read and a write.** Two routes can share
a method and a path, and the handlers' `route` functions decide. Such a
request takes the turn if any of them writes
(`Mutations.request_may_write`, from the route table, at no cost for a
GET, which no write may have). If it turns out to be the read, the turn
is given back at once and the read keeps the time it was given: one
operation, one time. This is the one read whose `now` can be ahead of
the clock. A route result that names a write when no route of the
request does is refused as a violation: its phases ran at a read's
time, without the turn.

**The last mutation is the last that committed.**
`StateMachine.mutation_last_ms` moves after the COMMIT
(`mutation_committed`). One that failed or was rolled back recorded
nothing, and its time is given to the next. The pair is asserted where
the entry is written: its time is after the last committed one's
(`server.zig`), and in the log's seconds not before the last entry's
(`wal.zig`).

## After a restart

No format changed. The log's entries hold the operation's time in whole
seconds. The start takes the latest timestamp among the mutations'
entries it keeps (`Wal.mutation_timestamp_s`) and treats the last
millisecond of that second as the last mutation's time
(`StateMachine.mutations_resume`). The first mutation is then in the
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

Nothing caps the lead. After a clock that was an hour ahead is set
right, each mutation's `now` is one millisecond after the last one's
until an hour has passed. A developer sees new rows with times in the
future, almost equal to each other, while a read's `now` is right: "3
minutes ago" computed in a read comes out negative, and an expiry set
by a mutation is late by the lead. What a mutation compares with times
other mutations recorded stays right in order.

The same lead builds up when more than 1,000 mutations a second commit
for long: each takes a millisecond at least. A burst falls back to the
clock when it ends; a server that writes 2,000 a second without a pause
runs ahead by a second each second. Finer units would raise the rate
and break decision 1's reason for milliseconds.

Past `constants.mutation_ahead_log_ms` (60 s) the server says so once,
with a mark, and again only after the clock has caught up.

## What keeps the clock

- **Reads and streams' re-renders**: the clock when they take their
  slot.
- **Sessions.** A cookie is judged by the clock (`resolve_identity`),
  so a sign-in's stamp and a revoke's cutoff are taken from the clock at
  the commit, not from the operation's time: a sign-in while the time
  is a minute ahead would otherwise be refused as stamped in the future
  (`decision-sessions.md`).
- **The failure record** keeps the operation's time, the one its CALL
  carries. **Replay** gives a CALL back as it was: the time is in it.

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
  `@max` with the cluster's commit timestamp). A mutation's are too
  (decision 4), by the same rule.
- **Milliseconds** because that is what TypeScript's clock returns
  (`Date.now()`, `new Date(ms)`), so a handler moved off `Date.now()`
  keeps its arithmetic, and because the unit of a value handlers store
  in their tables is hard to change later. Seconds would have lost
  precision for every TS handler; microseconds would not fit a JS
  number past 2255 and match nothing a handler already does.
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
restart; one that fails; sign-ins; the warning.
`wal_recovery_test.zig` and `wal_recovery_fuzz.zig`: what a start takes
from the log, against what the log holds, with the clock stepping
either way. `mutation_turn_fuzz.zig`: the clock steps back and ahead
under mutations in flight on every road, and each committed one's time
is after the last, the same in all its CALLs, and its entry's.

## What is not done here

- A handler can still call `Date.now()`; refusing it at build time is
  the first phase of `docs/plans/developer-primitives.md`
  (`docs/plans/todo.md`).
- Cron, and a worker function's context.
