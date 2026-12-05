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
a crash needs something that was written while the log could not be.

## Investigated, not adopted: a commit marker in SQLite (2026-12-05)

The idea: one framework-owned integer in the database, the place in
the log the database has committed through, written in each mutation's
own transaction. Comparing it with the log at startup would tell a
dispatch whose COMMIT failed from one that committed, and a log with a
hole from a whole one.

**Not adopted (owner, 2026-12-05).** It taxes every mutation to improve
recovery from rare failures, and it makes SQLite take part in the life
of every log entry.

What was measured (create_product only, 64 connections, 200,000
requests, ReleaseSafe, ext4 on NVMe, a machine with other load;
medians of 6 to 7 alternating runs):

| | req/s |
|---|---|
| As it is | about 21,300 |
| Marker in every mutation | about 15,500 (-27%) |
| The same, `wal_autocheckpoint` 1500 instead of 1000 | about 17,150 (-20%) |

The statement itself is about 3 µs. The rest is volume: a one-row
insert writes 1.2 pages to SQLite's journal, and with the marker 2.2,
so there is more to write and checkpoints, with their syncs, come
sooner.

What SQLite offers instead (3.49, `src/vendor/sqlite3`):

- **No page that is written anyway.** The database header (page 1:
  `user_version`, `application_id`, the change counter) is not written
  by an ordinary transaction in WAL mode. `PRAGMA user_version` in the
  transaction costs the same extra page as a row (2.3 pages measured),
  and holds 32 bits.
- **No counter of commits that survives.** The change counter is not
  maintained in WAL mode (documented). `PRAGMA data_version` is in
  memory. The journal marks each commit (a commit frame) but is
  emptied at a checkpoint; what identifies a generation of it (its
  salts) changes then.
- **A second database file is not atomic with the first** in WAL mode
  (documented), so the marker cannot live in a small file of its own.
- **The journal's position can be read after a commit**
  (`sqlite3_wal_hook`, documented), and the journal's file format is
  documented. A log entry could record the position before its own
  commit, and startup could read the journal file to see whether it
  moved. This costs no page. It depends on when SQLite begins a new
  journal generation, which is behaviour and not interface, on reading
  the journal before SQLite recovers it, and on nobody having opened
  the database in between (the `sqlite3` shell empties the journal on
  exit). Not something to build on without owning those risks.

What remains possible, for the owner to weigh, in order of cost:

1. **Nothing in SQLite.** Keep the gap as documented above.
2. **A marker only in transactions that dispatch a worker or complete
   one.** Those are the only entries whose correctness hangs on the
   commit: a dispatch that is logged and not committed runs a worker
   for a row that does not exist, and a completion that is logged and
   not committed drops a worker's result. A plain mutation and a
   `dead` entry need none, and stay as they are. The cost falls on the
   requests that start background work and on nothing else. It decides
   the two cases above exactly; it does not detect a hole in the log
   unless the hole takes a worker's entry with it.
3. **A marker in every mutation**: the table above.

Two things any marker needs that the first sketch lacked. It must hold
the entry's checksum beside its number: the log is a hash chain, so a
database that names an entry the log holds with another checksum
belongs to another history (a restored backup of another deployment, a
log from another machine), and equal numbers alone would call that
consistent. And it settles nothing about work done outside: a worker
whose entry the database lost may already have charged the card.

## Investigated, not implemented: the selective marker (2026-12-05)

Option 2 above, looked at closely. The guarantee asked of it is narrow:
worker execution agrees with committed transactions. Not a complete
log, and not recovery of lost writes.

**The marker alone is not enough.** After a COMMIT fails, the marker
says rightly that the logged dispatch did not commit. But the entry is
still in the log, and once a later worker transaction moves the marker
past its number, the next start reads it as committed. The decision
has to be made permanent at the start that makes it.

The recovery that was checked, before the server accepts work:

1. Scan the log (its hash chain, as now). L is its last entry.
2. Read the marker: the number and checksum of the last entry that
   dispatched or completed a worker and whose transaction committed.
3. If the log holds an entry at the marker's number with another
   checksum: these are not one history. Refuse to start.
4. If the log does not hold the marker's entry (it is past L, or in a
   gap): the database committed worker work the log does not have.
   Report it. Nothing can be rebuilt: what the dispatch was is only in
   the entry that is missing.
5. The first entry after the marker that dispatches or completes a
   worker did not commit, and neither did anything after it (the
   database keeps a prefix of its commits). That tail is copied to a
   file beside the log and cut from the log. After a process crash it
   is one entry, the last.
6. Numbering goes on after the larger of L and the marker, so a gap
   stays visible in the file as a jump.

Nothing is written to the database during recovery, and step 5 is a
copy and a truncation, so a crash at any point of it is followed by
the same recovery.

What this rests on, none of it verified at startup: transactions are
serial, an entry is logged only after its SQL succeeded, a failed
COMMIT stops the process, and SQLite and the log each keep a prefix of
what they were given. What is verified is one thing: that the marker's
entry is in this log with this checksum. That shows the two files
agree on that entry and, by the chain, on the entries the log holds
before it. It does not show the database holds every plain mutation
before it, and it cannot recognise another deployment's log that has
no entry at the marker's number (then it reports a hole).

Checked with a model (`selective-marker-model.py`, beside this file):
the log, the database, workers and this recovery, under process
crashes at each point of a mutation, failed commits, a log that stops
being written, machine failures that cut both files, a restored older
database, another deployment's log, and crashes inside recovery.
100,000 schedules each:

| | A worker runs for a transaction not in the database | A completion held as done whose writes are not in the database |
|---|---|---|
| As the server is | 70,824 schedules | 26,590 |
| Marker, entries past it skipped, log left alone | 55,573 | 23,086 |
| Marker, tail set aside at startup | 0 | 0 |

In the last, a committed worker transaction missing from the log was
reported at the next start every time, and no start on files of one
history was refused. Not prevented, and not preventable here: 444,721
workers had already run for a transaction a machine failure then took
from the database, and 3,876 schedules ended with a foreign log not
recognised.

Cost, measured with a prototype that was then removed. A share of the
create_product requests also write an order row and the marker, and a
second transaction (the completion) updates that row and writes the
marker; the baseline does the same without the marker. 64 connections,
200,000 requests, ReleaseSafe, ext4 on NVMe, a machine with other load
(runs differ by 5 to 10%):

| Requests that dispatch a worker | req/s without | with the selective marker | pages journalled per request |
|---|---|---|---|
| 0% | 21,400 | 21,800 | 1.29, 1.29 |
| 1% | 20,600 | 21,100 | 1.30, 1.32 |
| 5% | 19,700 | 19,200 (-2.5%) | 1.33, 1.43 |
| 10% | 18,900 and 18,300 | 18,800 and 18,900 (within noise) | 1.38, 1.58 |
| 25% | 17,200 and 17,500 | 13,700 and 15,300 (-20% and -13%) | 1.53, 2.04 |
| 100% | 12,300 | 8,700 (-29%) | 2.28, 4.28 |

p99 was 18 to 22 ms in every row but one (47 ms in the first 25% run)
and the slowest request 70 to 110 ms, with and without. Checkpoints
come once per thousand pages, so their frequency follows the last
column. Not measured: a real sidecar's dispatch and completion, whose
own cost (two trips to the sidecar, the worker's run) is far larger
than a page and is paid today.

Open, the owner's: whether to build it; whether a start on mismatched
files refuses or warns; whether the tail is set aside or only cut; and
that the framework would keep a one-row table of its own in the
project's database.

**Replay at startup is a separate decision, and not taken.** Applying
a logged entry whose commit failed would make the log the record of
what was accepted, where today it is a record of what ran: an order
whose transaction failed would be created by the restart and its
payment worker run. It also cannot live with "keep running when the
log cannot be written": operations accepted in that time are in the
database and not in the log, so the log is not the whole history and
nothing can be rebuilt from it alone.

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
