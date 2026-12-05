# Decision: WAL dispatch crash semantics

**Status:** accepted 2026-04-09; facts corrected and decision reconfirmed
by the owner on 2026-12-04. The earlier version said SQLite is fsynced and
that the WAL is written after the commit. Both were wrong.

## Context

Worker dispatches are recorded in the WAL, in the same entry as the
handler's SQL writes. The WAL is the only record of an unfinished
dispatch: the pending index is rebuilt from it at startup.

Neither file is synced per commit:

- The WAL has no fsync. The kernel writes it back on its own schedule
  (up to about 30 s).
- SQLite runs with `journal_mode=WAL` and `synchronous=NORMAL`
  (`src/storage.zig`), so it syncs at its checkpoints, not at each
  commit. This was measured at +21% throughput over `FULL`
  (`load-findings.md`).

The commit order is BEGIN → SQL → WAL write → COMMIT → update the
in-memory pending index (`commit_execute_writes` in
`src/framework/server.zig`).

## What a crash can do

**The process dies and the machine stays up** (panic, `kill -9`, OOM):

- No dispatch is lost. Once COMMIT returns, the WAL entry is already in
  the kernel's page cache and survives the process.
- A phantom dispatch is possible: a crash between the WAL write and
  COMMIT leaves a dispatch for an order that rolled back. The window is
  one syscall. The worker must tolerate a missing row.
- Every dispatch in flight (at most `in_flight_workers_max`) runs again
  after restart.

**The machine dies** (power, kernel, VM host):

- The two files reach disk on separate schedules, so any combination is
  possible: the order without its dispatch, the dispatch without its
  order, or both lost after the client was told success.
- A lost completion entry means a finished worker runs again.

## Decision: accept the gap

The framework does not guarantee that every dispatch survives a machine
failure. No fsync, and no dispatch table in SQLite.

**Why not fsync?** With SQLite at `NORMAL`, syncing the WAL alone does
not make an order and its dispatch agree, and it costs a sync per
dispatching mutation. Hardening the whole WAL means owning its
integrity, replaying all of history and handling schema changes, which
is the job we chose not to take on (owner, 2026-03-17).

**Why not a SQLite table?** A dispatch row written in the handler's own
transaction is the one option that makes a dispatch exactly as durable
as its order, and it would return the WAL to a pure diagnostic log. It
was rejected on 2026-03-30 because a table is mutable state a user can
edit with `sqlite3`. That is a tamper argument, not a durability one,
and the WAL file is just as deletable. It stays rejected (owner, 2026-12-04);
revisit it when dispatch reliability is the thing blocking a user, or
when the input log in `roadmap_v1.md` is designed, whichever comes
first.

**Why this is acceptable now:** a process crash, the common failure,
loses nothing. Workers and completion handlers must already be
idempotent, because a restart re-runs anything in flight.

## What the developer must do

- Make workers safe to run twice, and safe to run for a row that does
  not exist.
- Make completion handlers idempotent
  (`WHERE payment_status != 'paid'`).
- Give stuck states a column that makes them findable, for example an
  order in `processing` with an old `updated_at`.

The framework does not yet give the developer a way to act on a stuck
row: there is no scheduler (`docs/plans/cron.md` is unbuilt) and no way
to tell a lost dispatch from one still running. Until then, recovery
after a machine failure is manual.

## When the log cannot be written

A write to the log can fail (the disk is full, the device returns an
error). TigerBeetle stops there: a replica that cannot write its
journal is not a replica, and the cluster carries on without it. This
server is the only one, so it keeps running (owner, 2026-12-05) and
writes nothing more to the log until it is started again
(`Wal.disabled`).

Workers are not held back by that. Every entry still takes its place
in the log's numbering, written or not, because a dispatch is known by
the place of its entry: before 2026-12-05 the numbering stopped with
the writing, every later dispatch had the identity of an earlier one,
and whether a worker ran depended on whether that earlier one had
finished.

What running without the log costs, until the next start:

| | With the log | Without it |
|---|---|---|
| A dispatch runs and its completion handler commits | yes | yes |
| A result is delivered to its handler again when the handler did not commit | yes | yes (it is kept in memory) |
| A dispatch that is unfinished when the server stops runs after the restart | yes | **no**: it was never recorded, and its row stays as its first handler left it |
| A worker that finished does not run again after a restart | yes | **no**, for a dispatch that was logged before the failure: its end could not be recorded |
| The log holds every committed write | yes | **no**: everything from the failure on is missing |

The server says so when it happens (one warning with all of the above)
and at every metrics interval while it lasts, with counts: entries not
written, dispatches not recorded, recorded dispatches that ended
unrecorded.

**Still open: the log does not say that it has a hole.** After the
restart the log continues at the place where the writing stopped, and
the places the unwritten entries took are given out again. Nothing in
memory outlives the process, so no dispatch can meet another with its
identity; but the file reads as a complete history and is not one.
`replay verify` would notice a jump in the numbering, and there is
none. The same is true, and always was, of a machine failure that
loses the log's tail. Telling a log with a hole from a whole one after
a crash needs something that was written while the log could not be:
see the owner's review of 2026-12-05 in `docs/plans/worker-sdk.md`.

## What the framework guarantees

1. If the WAL entry survives, the dispatch resolves: success, failure
   or dead.
2. The pending index is rebuilt from the WAL at startup.
3. A completion handler runs for every resolved dispatch.
4. The scanner checks at build time that a completion handler reads
   `ctx.worker_failed`.

Guarantee 3 has one limit. The handler runs for a worker that answered,
one that failed, and one that missed its deadline (`outcome = dead`).
What ends a dispatch without its handler's writes is that handler
itself: one whose write is refused, or that does not commit in
`worker_completion_deliveries_max` deliveries. Running it again would
fail the same way, so the dispatch's end is written to the log as dead
and a warning names it.
