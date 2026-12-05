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
